//! Per-connection sequence → tick mapping ring — Phase 8 Pass 8.5.
//!
//! Pass 8.4 shipped the wire format for delta-encoded snapshots
//! (`net/snapshot_delta.zig`) with an explicit baseline parameter:
//! the caller picks which previously-sent snapshot the receiver
//! still has cached, and the encoder emits only the field-level
//! changes since then. The mechanism that joins "what the peer
//! has acked" to "which snapshot to delta against" is this module.
//!
//! Why a ring per connection
//! -------------------------
//! Every outgoing snapshot packet to peer P carries a sequence
//! number S (assigned by `Connection.outgoing_sequence`) and refers
//! to a sim tick T (the tick of the snapshot the encoder produced).
//! When peer P later acks sequence S' via the rolling ack pair, we
//! need to recover the corresponding T' so the next encode can
//! pick that snapshot as its baseline.
//!
//! A single direction-of-travel observation makes this trivial:
//! the (S, T) pairs we observe on the *send* path are written in
//! strictly increasing S order, and the peer's ack S' is monotone
//! non-decreasing under the wrap-aware compare. So a tiny ring
//! buffer holding the last `BASELINE_RING_CAPACITY` pairs is
//! enough — by the time the peer's ack reaches the cap, we'd
//! either have a fresher one already or the connection has
//! degraded enough that a full snapshot is the right answer.
//!
//! Why ring (not hash, not history-list)
//! -------------------------------------
//! * **Hash**: too much overhead for 64 entries; the linear scan
//!   beats a hash on a cache line.
//! * **History list**: same algorithm as a ring without the wrap;
//!   the wrap discipline forces the eviction policy explicit.
//! * **Ring**: 64 × 8 B = 512 B fits one cache line per pair
//!   (8 pairs/line); the lookup walks at most `CAPACITY / 8 = 8`
//!   cache lines, which is below the L1d miss threshold even for
//!   the worst-case scan.
//!
//! Sizing rationale (CLAUDE rule 7, back-of-envelope)
//! --------------------------------------------------
//! * Server sends snapshots at 64 Hz (PLAN §7 Phase 8). A ring of
//!   64 covers exactly 1 second of outgoing snapshots — long
//!   enough that an ack from a 500 ms-RTT peer (worst plausible
//!   LAN+NAT scenario) still hits a cached pair.
//! * 64 connections × 64 entries × 8 B = 32 KiB total across all
//!   peers. Heap-allocated alongside the engine's own connection
//!   table; cheap.
//! * The lookup is one linear scan of 64 entries, called once per
//!   peer per outgoing snapshot tick. At 64 Hz × 32 peers that's
//!   ~131 k lookups/sec. Each lookup is < 100 cycles (16 cmp/jmp
//!   pairs at 64-bit fan-in). Negligible.
//!
//! Allocator: zero. The ring is a fixed-cap inline struct, init'd
//! in place via `baselineRingInit`. CLAUDE rule 2.
//!
//! Threading: not thread-safe. Each ring belongs to one connection,
//! which in turn belongs to one transport, which is owned by the
//! sim driver. Pass 8.6's engine wiring inherits this discipline.
//!
//! Wire-format independence
//! ------------------------
//! This module deliberately knows nothing about the snapshot delta
//! wire format. It pairs a `u32 sequence` with a `u32 tick` —
//! that's it. The composition into "look up the right
//! `*const WorldSnapshot` for the encoder" lives in
//! `net/snapshot_delta.zig` (`pickBaseline`), where the two rings
//! and the snapshot-by-tick history meet. CLAUDE rule 9: each file
//! owns one concept.

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

// =============================================================================
// Capacity
// =============================================================================

/// Number of (sequence, tick) pairs we retain per peer. Power-of-two
/// so the ring's wrap is `index & MASK` rather than `index % CAP`.
///
/// 64 covers ~1 second of outgoing snapshots at the server's 64 Hz
/// send cadence — sufficient for any plausible LAN/NAT RTT
/// (typical 1–100 ms; worst-case ≤500 ms). Pinned via the
/// power-of-two assertion below.
pub const BASELINE_RING_CAPACITY: u32 = 64;

/// Bit mask for index wrap. Equals `BASELINE_RING_CAPACITY - 1`
/// because the capacity is a power of two. Computed once and pinned
/// so a cap bump that breaks the invariant lights up at compile time.
pub const BASELINE_RING_MASK: u32 = BASELINE_RING_CAPACITY - 1;

comptime {
    // Power-of-two: enables the `index & MASK` wrap.
    assert(BASELINE_RING_CAPACITY > 0);
    assert((BASELINE_RING_CAPACITY & BASELINE_RING_MASK) == 0);
    // Cap must be at least the typical send cadence (8 ticks =
    // 125 ms at 64 Hz) — anything smaller would routinely miss
    // legitimate acks. Asserted positively per CLAUDE rule 11.
    assert(BASELINE_RING_CAPACITY >= 8);
}

// =============================================================================
// Entry + ring
// =============================================================================

/// One (sequence, tick) record. Eight bytes; eight per cache line.
///
/// `extern struct` (not `packed`) because both fields are already
/// 4-byte aligned and we want a stable layout for any future
/// debug serialisation. CLAUDE rule 21: no implicit padding —
/// asserted below.
///
/// The "empty slot" sentinel is `tick == 0`: sim ticks start at 1
/// (the first `simPublish` produces tick 1 in `sim/tick.zig`), so
/// a zero `tick` is unambiguously "never recorded". Mirrors the
/// `slot_ticks[i] == 0` sentinel in `snapshot_history.zig`.
pub const BaselineEntry = extern struct {
    sequence: u32,
    tick: u32,
};

comptime {
    // Pinned size — 8 entries per cache line is the sizing
    // rationale for the ring, asserted positively (CLAUDE rule 11)
    // so a future field addition that would inflate the entry
    // lights up at compile time.
    assert(@sizeOf(BaselineEntry) == 8);
    assert(@alignOf(BaselineEntry) == 4);
}

/// Per-connection ring of recently-sent (sequence, tick) pairs.
///
/// Field ordering: hot-path data first (the entries array), then
/// the hot-path counter (`write_index`), then the cold counter
/// (`total_writes`). CLAUDE rule 9: fields-then-types-then-methods,
/// methods live as free functions for the same reason as in
/// `connection.zig` (the `*BaselineRing` plus extra-arg shape
/// doesn't benefit from method sugar).
///
/// Total size: 64 entries × 8 B + 4 + 8 = 524 B per connection.
pub const BaselineRing = extern struct {
    /// (sequence, tick) pairs in insertion order, modulo wrap.
    /// `entries[i].tick == 0` means slot is empty.
    entries: [BASELINE_RING_CAPACITY]BaselineEntry,

    /// Index of the slot the next `record` call will write to.
    /// Wraps via `& BASELINE_RING_MASK`. Range: 0..CAPACITY.
    write_index: u32,

    /// Monotonic count of total `record` calls. Diagnostic only —
    /// used by tests to verify the ring saw N writes after a
    /// known-N producer loop. Wraps at 2^64 (~hundreds of years
    /// at the v1 send cadence — not a concern).
    total_writes: u64,
};

comptime {
    // Sized for the per-connection memory budget. 64 connections ×
    // 524 B ≈ 33 KiB total — well under any stack budget we care
    // about, and a comfortable fit alongside the existing
    // `Transport` struct (≈ 1.5 KiB).
    assert(@sizeOf(BaselineRing) == BASELINE_RING_CAPACITY * 8 + 16);
    // Alignment is 8: the trailing `total_writes: u64` forces the
    // whole struct to 8-byte alignment under Zig's auto-layout.
    // Pinned positively (CLAUDE rule 11) so a future field
    // reorder that drops back to 4-byte alignment lights up here.
    assert(@alignOf(BaselineRing) == 8);
}

// =============================================================================
// Init / reset
// =============================================================================

/// Initialise a ring to the empty state. Idempotent — safe to call
/// on an already-initialised ring (semantics: every entry's
/// `tick = 0`, so every lookup misses).
///
/// Called once during transport init for each pre-allocated ring;
/// also called by `connectionReset` (Pass 8.6 wiring) when a slot
/// gets recycled, so a new peer at the same conn_index doesn't
/// inherit the previous peer's pairs.
///
/// CLAUDE rule 5: 8 lines.
pub fn baselineRingInit(self: *BaselineRing) void {
    var i: u32 = 0;
    while (i < BASELINE_RING_CAPACITY) : (i += 1) {
        self.entries[i] = .{ .sequence = 0, .tick = 0 };
    }
    self.write_index = 0;
    self.total_writes = 0;
    // Two assertions per CLAUDE rule 3: ring is empty, write
    // cursor is at the origin.
    assert(self.write_index == 0);
    assert(self.total_writes == 0);
}

/// Alias for `baselineRingInit`. Provided so call sites can use
/// the verb that fits their context (CLAUDE rule 9: nouns/verbs
/// read as English): `init` reads cleanly during transport setup,
/// `reset` reads cleanly during connection recycling.
pub fn baselineRingReset(self: *BaselineRing) void {
    baselineRingInit(self);
}

// =============================================================================
// Record (write side)
// =============================================================================

/// Record a (sequence, tick) pair. Caller invokes this immediately
/// after a successful `transportSendTo` with the just-assigned
/// `outgoing_sequence` and the snapshot tick the payload referred
/// to.
///
/// `tick == 0` is rejected with a debug assertion: the empty-slot
/// sentinel must remain unambiguous. Sim ticks always start at 1
/// (`sim/tick.zig`); a caller that hands us 0 has a state-
/// machine bug.
///
/// Wraparound: when the ring is full, the oldest entry is
/// overwritten. The peer's ack tracker is the safety net — if an
/// ack lands on an evicted sequence, the lookup returns null and
/// the encoder falls back to a full snapshot. CLAUDE rule 17:
/// the negative outcome is handled, not silently ignored.
///
/// CLAUDE rule 5: 12 lines.
pub fn baselineRingRecord(
    self: *BaselineRing,
    sequence: u32,
    tick: u32,
) void {
    // Pre: the empty-slot sentinel is reserved.
    assert(tick != 0);
    // Pre: write cursor is in range. Loadable invariant — caller
    // can mutate it directly via re-init, but never out of range.
    assert(self.write_index < BASELINE_RING_CAPACITY);

    self.entries[self.write_index] = .{
        .sequence = sequence,
        .tick = tick,
    };
    self.write_index = (self.write_index + 1) & BASELINE_RING_MASK;
    self.total_writes += 1;

    // Post: write_index still in range; total_writes monotone.
    assert(self.write_index < BASELINE_RING_CAPACITY);
    assert(self.total_writes >= 1);
}

// =============================================================================
// Lookup (read side)
// =============================================================================

/// Find the tick associated with `sequence`, or `null` if the
/// sequence isn't (any longer) in the ring.
///
/// Linear scan over all `BASELINE_RING_CAPACITY` entries. Misses
/// (entries where `tick == 0`) are skipped — they exist only
/// during the warm-up period before the first wraparound. After
/// `total_writes >= CAPACITY` the ring is fully populated and
/// every entry is a real pair.
///
/// CLAUDE rule 20: hot-loop helper takes only the ring pointer
/// and a u32; no per-iteration access to other state.
///
/// CLAUDE rule 5: 14 lines.
pub fn baselineRingLookup(
    self: *const BaselineRing,
    sequence: u32,
) ?u32 {
    var i: u32 = 0;
    while (i < BASELINE_RING_CAPACITY) : (i += 1) {
        const e = self.entries[i];
        // tick == 0 → empty slot; sequence comparison is
        // bit-equality, not the wrap-aware compare. We're asking
        // "did we ever record exactly this sequence?", not
        // "what's the most recent sequence ≤ this one?"
        if (e.tick != 0 and e.sequence == sequence) {
            return e.tick;
        }
    }
    return null;
}

// =============================================================================
// Diagnostics
// =============================================================================

/// Number of populated (`tick != 0`) entries. O(N) walk; intended
/// for tests and a future debug HUD, not for the hot path.
///
/// Provided as a separate helper so the read-only test surface
/// doesn't depend on `total_writes`, which can grow past
/// `CAPACITY` and stop reflecting populated-slot count after the
/// first wraparound.
pub fn baselineRingPopulatedCount(self: *const BaselineRing) u32 {
    var n: u32 = 0;
    var i: u32 = 0;
    while (i < BASELINE_RING_CAPACITY) : (i += 1) {
        if (self.entries[i].tick != 0) n += 1;
    }
    assert(n <= BASELINE_RING_CAPACITY);
    return n;
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "BaselineRing size pinned at CAPACITY*8 + 16 bytes" {
    // Exposed at runtime so a future field addition (or a layout
    // surprise from a Zig-version upgrade) is visible in test
    // output rather than only at compile time.
    try testing.expectEqual(
        @as(usize, BASELINE_RING_CAPACITY * 8 + 16),
        @sizeOf(BaselineRing),
    );
}

test "baselineRingInit zeros every slot and resets the write cursor" {
    var ring: BaselineRing = undefined;
    // Seed with garbage to make the zero check meaningful.
    @memset(std.mem.asBytes(&ring), 0xAA);

    baselineRingInit(&ring);

    try testing.expectEqual(@as(u32, 0), ring.write_index);
    try testing.expectEqual(@as(u64, 0), ring.total_writes);
    try testing.expectEqual(@as(u32, 0), baselineRingPopulatedCount(&ring));

    var i: u32 = 0;
    while (i < BASELINE_RING_CAPACITY) : (i += 1) {
        try testing.expectEqual(@as(u32, 0), ring.entries[i].sequence);
        try testing.expectEqual(@as(u32, 0), ring.entries[i].tick);
    }
}

test "baselineRingReset is an alias for init (idempotent on a fresh ring)" {
    var ring: BaselineRing = undefined;
    baselineRingInit(&ring);
    const before = ring;
    baselineRingReset(&ring);
    try testing.expectEqualSlices(
        u8,
        std.mem.asBytes(&before),
        std.mem.asBytes(&ring),
    );
}

test "record + lookup: single insert is found by the same sequence" {
    var ring: BaselineRing = undefined;
    baselineRingInit(&ring);

    baselineRingRecord(&ring, 42, 100);

    try testing.expectEqual(@as(?u32, 100), baselineRingLookup(&ring, 42));
    try testing.expectEqual(@as(u64, 1), ring.total_writes);
    try testing.expectEqual(@as(u32, 1), baselineRingPopulatedCount(&ring));
}

test "lookup miss returns null on a fresh ring and on unknown sequences" {
    var ring: BaselineRing = undefined;
    baselineRingInit(&ring);

    try testing.expectEqual(@as(?u32, null), baselineRingLookup(&ring, 0));
    try testing.expectEqual(@as(?u32, null), baselineRingLookup(&ring, 999));

    baselineRingRecord(&ring, 5, 50);
    try testing.expectEqual(@as(?u32, null), baselineRingLookup(&ring, 6));
}

test "record fills ring in order and lookup finds every entry until wrap" {
    var ring: BaselineRing = undefined;
    baselineRingInit(&ring);

    var i: u32 = 0;
    while (i < BASELINE_RING_CAPACITY) : (i += 1) {
        // sequence and tick are both i+1; using i+1 (not i) lets us
        // assert lookup(0) is unambiguously a miss.
        baselineRingRecord(&ring, i + 1, i + 1);
    }

    try testing.expectEqual(@as(u64, BASELINE_RING_CAPACITY), ring.total_writes);
    try testing.expectEqual(BASELINE_RING_CAPACITY, baselineRingPopulatedCount(&ring));
    try testing.expectEqual(@as(u32, 0), ring.write_index); // wrapped to 0

    i = 0;
    while (i < BASELINE_RING_CAPACITY) : (i += 1) {
        try testing.expectEqual(@as(?u32, i + 1), baselineRingLookup(&ring, i + 1));
    }
    // Nothing else exists.
    try testing.expectEqual(@as(?u32, null), baselineRingLookup(&ring, 0));
    try testing.expectEqual(@as(?u32, null), baselineRingLookup(&ring, BASELINE_RING_CAPACITY + 1));
}

test "wraparound: oldest entry is evicted when capacity is exceeded" {
    var ring: BaselineRing = undefined;
    baselineRingInit(&ring);

    // Fill the ring exactly.
    var i: u32 = 0;
    while (i < BASELINE_RING_CAPACITY) : (i += 1) {
        baselineRingRecord(&ring, i + 1, i + 1);
    }
    // Confirm sequence=1 is present before the eviction.
    try testing.expectEqual(@as(?u32, 1), baselineRingLookup(&ring, 1));

    // One more write evicts entry 0 (sequence=1) and replaces it
    // with the new pair.
    baselineRingRecord(&ring, 999, 2000);
    try testing.expectEqual(@as(?u32, null), baselineRingLookup(&ring, 1));
    try testing.expectEqual(@as(?u32, 2000), baselineRingLookup(&ring, 999));
    // Other entries still present.
    try testing.expectEqual(@as(?u32, 2), baselineRingLookup(&ring, 2));
    try testing.expectEqual(
        @as(?u32, BASELINE_RING_CAPACITY),
        baselineRingLookup(&ring, BASELINE_RING_CAPACITY),
    );
    try testing.expectEqual(@as(u64, BASELINE_RING_CAPACITY + 1), ring.total_writes);
    try testing.expectEqual(@as(u32, 1), ring.write_index); // wrapped, advanced once
    try testing.expectEqual(BASELINE_RING_CAPACITY, baselineRingPopulatedCount(&ring));
}

test "long run: 4× capacity of inserts keeps only the most recent CAPACITY" {
    var ring: BaselineRing = undefined;
    baselineRingInit(&ring);

    const total: u32 = BASELINE_RING_CAPACITY * 4;
    var i: u32 = 0;
    while (i < total) : (i += 1) {
        // sequence = tick = i+1 again, so the most recent entries
        // have the highest values.
        baselineRingRecord(&ring, i + 1, i + 1);
    }

    try testing.expectEqual(@as(u64, total), ring.total_writes);
    // Recent CAPACITY entries are present; older ones are evicted.
    var seq: u32 = total - BASELINE_RING_CAPACITY + 1;
    while (seq <= total) : (seq += 1) {
        try testing.expectEqual(@as(?u32, seq), baselineRingLookup(&ring, seq));
    }
    // The first non-recent sequence is gone.
    try testing.expectEqual(
        @as(?u32, null),
        baselineRingLookup(&ring, total - BASELINE_RING_CAPACITY),
    );
    // sequence=1 long gone.
    try testing.expectEqual(@as(?u32, null), baselineRingLookup(&ring, 1));
}

test "duplicate sequence (which shouldn't happen in practice) is not specially-cased" {
    // The ring is mechanism — it doesn't dedupe. If a caller
    // somehow sends the same sequence twice (a bug in the transport
    // sequence counter), both entries land in the ring; the lookup
    // returns whichever is found first by the linear scan. We
    // pin this behaviour so a future "dedupe in record" change
    // is a code-review event, not a silent regression.
    var ring: BaselineRing = undefined;
    baselineRingInit(&ring);

    baselineRingRecord(&ring, 7, 100);
    baselineRingRecord(&ring, 7, 200); // same sequence, different tick

    // Both entries exist; the linear scan finds the first one
    // (slot 0) before the second (slot 1).
    try testing.expectEqual(@as(?u32, 100), baselineRingLookup(&ring, 7));
    try testing.expectEqual(@as(u64, 2), ring.total_writes);
    try testing.expectEqual(@as(u32, 2), baselineRingPopulatedCount(&ring));
}

test "sequence value 0 (legitimate after u32 wrap) is recorded and found" {
    // PLAN.md: sequence is u32 and wraps modulo 2^32. After a
    // ~7-month run at 64 Hz the sender's outgoing_sequence will
    // wrap to 0 — the ring must handle that. Only `tick == 0` is
    // the empty sentinel; `sequence == 0` is a legal value.
    var ring: BaselineRing = undefined;
    baselineRingInit(&ring);

    baselineRingRecord(&ring, 0, 42);
    try testing.expectEqual(@as(?u32, 42), baselineRingLookup(&ring, 0));
}

test "populated count reflects insertions while ring is warming up" {
    var ring: BaselineRing = undefined;
    baselineRingInit(&ring);
    try testing.expectEqual(@as(u32, 0), baselineRingPopulatedCount(&ring));

    var i: u32 = 0;
    while (i < BASELINE_RING_CAPACITY / 2) : (i += 1) {
        baselineRingRecord(&ring, i + 1, i + 1);
    }
    try testing.expectEqual(BASELINE_RING_CAPACITY / 2, baselineRingPopulatedCount(&ring));

    // Saturate.
    while (i < BASELINE_RING_CAPACITY) : (i += 1) {
        baselineRingRecord(&ring, i + 1, i + 1);
    }
    try testing.expectEqual(BASELINE_RING_CAPACITY, baselineRingPopulatedCount(&ring));

    // After wrap, populated count saturates at CAPACITY (every
    // slot has a real entry; the wraparound just overwrites the
    // tick value, never makes a slot "less populated").
    baselineRingRecord(&ring, 999, 999);
    try testing.expectEqual(BASELINE_RING_CAPACITY, baselineRingPopulatedCount(&ring));
}

// Force `builtin` to be referenced in test builds where its only
// use would be a compile-time check we don't currently need;
// keeping it imported avoids an "unused import" lint when a future
// Zig-version assertion lands here.
comptime {
    _ = builtin;
}
