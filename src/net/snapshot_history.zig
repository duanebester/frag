//! Engine-level snapshot history ring keyed by tick — Phase 8 Pass 8.5.
//!
//! Stores recent `WorldSnapshot`s so the snapshot delta encoder
//! can fetch a previously-sent baseline by tick. Pairs with
//! `net/baseline_ring.zig` (which maps an acked sequence number
//! back to the tick we sent that sequence for); the join lives in
//! `pickBaseline` over in `net/snapshot_delta.zig`.
//!
//! Why a separate ring (vs. extending `Snapshots`)
//! ----------------------------------------------
//! `core/snapshot.zig`'s triple-buffer ring (`Snapshots`) holds at
//! most three snapshots at any instant: the buffer sim is writing
//! into, the published `latest`, and the published `prev`. Render
//! interpolates between `prev` and `latest` and never extrapolates
//! (PLAN §7 Phase 4 "Done when"). Three slots is the *minimum*
//! that lets sim keep writing while render holds both.
//!
//! Network deltas have a different lifetime: a peer's ack tells us
//! "I have your snapshot at tick T_acked", and we want to delta the
//! next outgoing snapshot against T_acked. The latency between
//! "we sent this snapshot" and "the peer's ack reaches us" can be
//! tens of milliseconds, during which sim has published several
//! more snapshots and rotated the triple-buffer past T_acked.
//! So we need a separate, longer history.
//!
//! Why a copy-on-record ring (vs. pointers into `Snapshots`)
//! --------------------------------------------------------
//! Storing `*WorldSnapshot` into the triple-buffer wouldn't work:
//! the sim writer reuses each slot every three publishes, so a
//! pointer into `buffers[i]` would be invalidated within a few
//! ticks. We have to make our own copy at the moment the snapshot
//! is published, before sim overwrites it.
//!
//! Sizing rationale (CLAUDE rule 7, back-of-envelope)
//! --------------------------------------------------
//! * `WorldSnapshot` is ~75 KiB. 32 copies = ~2.4 MiB inline.
//! * 32 slots at the server's 64 Hz send cadence = 500 ms of
//!   history. Sufficient for any plausible LAN/NAT RTT
//!   (typical 1–100 ms; worst-case ≤500 ms before the
//!   `BaselineRing` lookup also misses and we fall back to a
//!   full-snapshot encode anyway).
//! * Memory cost is on par with the existing engine state
//!   (`World` ≈ 2 MiB, three `WorldSnapshot`s ≈ 225 KiB). Heap-
//!   allocated; CLAUDE rule 14 (no >50 KiB structs on the stack).
//! * Record cost: one `@memcpy` of 75 KiB per published snapshot
//!   = ~1.6 GiB/s sustained over 1k record/s. NEON memcpy on
//!   Apple M-class hits ~30+ GiB/s; well within budget.
//!
//! Allocator: zero post-init. The ring itself is heap-allocated by
//! the engine at startup; everything after that is in-place. CLAUDE
//! rule 2.
//!
//! Threading: not thread-safe. Pass 8.6 will call `record` from the
//! sim driver after each publish, and `lookup` from the same
//! driver when encoding deltas just before send. Both happen on
//! the same thread.
//!
//! Why u32 tick (vs. u64 like `WorldSnapshot.tick`)
//! ------------------------------------------------
//! The wire format truncates `WorldSnapshot.tick` to u32 anyway
//! (`net/snapshot_delta.zig` writes `@intCast(latest.tick)`). The
//! peer's ack-side header carries u32 ticks. Keeping the history's
//! key u32 means lookup callers don't have to widen-and-compare —
//! the sim's own clock would only saturate u32 after ~7 months at
//! 128 Hz, far longer than any session's lifetime. Asserted
//! defensively at record time.

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

const limits = @import("../limits.zig");
const snapshot = @import("../core/snapshot.zig");

// =============================================================================
// Capacity
// =============================================================================

/// Number of snapshot copies retained. Power-of-two so the wrap is
/// `index & MASK`. 32 covers ~500 ms at 64 Hz (PLAN §7 Phase 8's
/// authoritative server tick cadence) — long enough to find any
/// baseline a healthy peer would ack.
///
/// Sized to balance memory cost (~2.4 MiB at 32 × 75 KiB) against
/// the maximum useful history (any peer with > 500 ms RTT is
/// going to lose the ack lookup half the time anyway, and the
/// full-snapshot fallback is correct for that case). Bumping the
/// cap is a code-review event because the memory footprint grows
/// linearly.
pub const SNAPSHOT_HISTORY_CAPACITY: u32 = 32;

/// Wrap mask. Computed once and pinned via the power-of-two
/// assertion below.
pub const SNAPSHOT_HISTORY_MASK: u32 = SNAPSHOT_HISTORY_CAPACITY - 1;

comptime {
    assert(SNAPSHOT_HISTORY_CAPACITY > 0);
    assert((SNAPSHOT_HISTORY_CAPACITY & SNAPSHOT_HISTORY_MASK) == 0);
    // History must be at least as large as the triple-buffer ring
    // (3 slots) — anything smaller would risk missing baselines
    // for snapshots still live in `Snapshots`. Asserted positively
    // per CLAUDE rule 11.
    assert(SNAPSHOT_HISTORY_CAPACITY >= snapshot.N_SNAPSHOTS);
    // Protect the ~2.4 MiB upper bound: 64 slots would push us to
    // ~4.8 MiB, which crosses an arbitrary line we'd want a code
    // review to cross.
    assert(SNAPSHOT_HISTORY_CAPACITY <= 64);
}

// =============================================================================
// Ring
// =============================================================================

/// Engine-level ring of recent published snapshots, keyed by tick.
///
/// Field ordering: hot-path data first (the snapshot copies
/// themselves), then the per-slot tick keys, then the cursor and
/// counter. CLAUDE rule 9: methods live as free functions because
/// the `*SnapshotHistory` plus extra-arg shape doesn't benefit
/// from method sugar.
///
/// Total size (32 slots): 32 × 75 KiB + 32 × 4 + 4 + 8 ≈ 2.4 MiB.
/// CLAUDE rule 14: must be heap-allocated by the engine, never
/// stack-allocated.
pub const SnapshotHistory = struct {
    /// Snapshot copies in insertion order, modulo wrap. Aligned to
    /// 64 bytes per slot so the per-slot writes don't false-share
    /// with the surrounding metadata or with adjacent slots'
    /// trailing bytes.
    slots: [SNAPSHOT_HISTORY_CAPACITY]snapshot.WorldSnapshot align(64),

    /// Tick stored in `slots[i]`. 0 means slot is empty (sim ticks
    /// start at 1). Mirrors the same sentinel convention as
    /// `BaselineRing`.
    slot_ticks: [SNAPSHOT_HISTORY_CAPACITY]u32,

    /// Index of the slot the next `record` call will write to.
    /// Wraps via `& SNAPSHOT_HISTORY_MASK`.
    write_index: u32,

    /// Monotonic count of total `record` calls. Diagnostic only.
    total_writes: u64,
};

// =============================================================================
// Init
// =============================================================================

/// Initialise the history in place. Out-pointer per CLAUDE rule 13
/// — the struct is multi-megabyte, never copied through registers.
/// `noinline` to prevent ReleaseFast from combining the per-slot
/// memset frames into the caller's stack (CLAUDE rule 14).
///
/// Field-by-field init avoids creating a multi-MiB struct literal
/// on the stack. Each `slots[i]` is zeroed via `std.mem.zeroes`,
/// which the compiler lowers to a single `@memset` per slot.
///
/// CLAUDE rule 5: 16 lines.
pub noinline fn snapshotHistoryInitInPlace(self: *SnapshotHistory) void {
    var i: u32 = 0;
    while (i < SNAPSHOT_HISTORY_CAPACITY) : (i += 1) {
        // Zero the snapshot. Cheap (~75 KiB memset) and only
        // happens at startup. Picking `zeroes` over `undefined` so
        // a debug session that reads an empty slot sees clean
        // zeroes rather than stack garbage (CLAUDE rule 21:
        // buffer bleeds — even though `slot_ticks[i] == 0`
        // already gates access, defensive zeroing here costs
        // nothing).
        self.slots[i] = std.mem.zeroes(snapshot.WorldSnapshot);
        self.slot_ticks[i] = 0;
    }
    self.write_index = 0;
    self.total_writes = 0;

    // Two assertions per CLAUDE rule 3.
    assert(self.write_index == 0);
    assert(self.total_writes == 0);
}

// =============================================================================
// Record (write side)
// =============================================================================

/// Copy `src` into the next slot, keyed by `src.tick`.
///
/// Pre: `src.tick > 0` (the empty-slot sentinel must remain
/// unambiguous) and `src.tick <= maxInt(u32)` (we truncate to u32
/// for the slot key — see module doc).
///
/// Wraparound: the oldest slot is overwritten. The lookup-miss
/// path in `pickBaseline` handles the eviction correctly — caller
/// just falls back to a full-snapshot encode.
///
/// Cost: one ~75 KiB memcpy per call. Caller invokes this from the
/// sim driver immediately after `simPublish`, so the cost lands
/// exactly once per published tick.
///
/// CLAUDE rule 5: 18 lines.
pub fn snapshotHistoryRecord(
    self: *SnapshotHistory,
    src: *const snapshot.WorldSnapshot,
) void {
    // Pre: tick is in the legal range. Source ticks > maxInt(u32)
    // would silently truncate; sim's own monotonic clock would
    // saturate u32 after ~7 months at 128 Hz, well past any
    // session lifetime, so we assert defensively rather than
    // adding a wider key.
    assert(src.tick != 0);
    assert(src.tick <= std.math.maxInt(u32));
    assert(self.write_index < SNAPSHOT_HISTORY_CAPACITY);

    const slot = self.write_index;
    self.slots[slot] = src.*;
    self.slot_ticks[slot] = @intCast(src.tick);

    self.write_index = (slot + 1) & SNAPSHOT_HISTORY_MASK;
    self.total_writes += 1;

    // Post: slot now records the source's tick; cursor advanced.
    assert(self.slot_ticks[slot] != 0);
    assert(self.write_index < SNAPSHOT_HISTORY_CAPACITY);
}

// =============================================================================
// Lookup (read side)
// =============================================================================

/// Fetch the cached snapshot for `tick`, or `null` if the tick
/// isn't (any longer) in the history.
///
/// Linear scan over `slot_ticks`. Returns the in-ring pointer (no
/// copy). Caller treats the pointer as valid until the next
/// `snapshotHistoryRecord` call that would overwrite this slot —
/// at the engine level, the contract is "look up + encode + send,
/// all on the same tick", so the pointer is stable for the
/// duration of one tick's send pass.
///
/// CLAUDE rule 20: hot-loop helper takes only the history pointer
/// and the tick.
///
/// CLAUDE rule 5: 14 lines.
pub fn snapshotHistoryLookup(
    self: *const SnapshotHistory,
    tick: u32,
) ?*const snapshot.WorldSnapshot {
    if (tick == 0) return null; // empty-slot sentinel
    var i: u32 = 0;
    while (i < SNAPSHOT_HISTORY_CAPACITY) : (i += 1) {
        if (self.slot_ticks[i] == tick) {
            return &self.slots[i];
        }
    }
    return null;
}

// =============================================================================
// Diagnostics
// =============================================================================

/// Number of populated slots. O(N) walk; intended for tests and
/// a future debug HUD.
pub fn snapshotHistoryPopulatedCount(self: *const SnapshotHistory) u32 {
    var n: u32 = 0;
    var i: u32 = 0;
    while (i < SNAPSHOT_HISTORY_CAPACITY) : (i += 1) {
        if (self.slot_ticks[i] != 0) n += 1;
    }
    assert(n <= SNAPSHOT_HISTORY_CAPACITY);
    return n;
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

/// Heap-allocate a `SnapshotHistory` zeroed-out. The struct is
/// ~2.4 MiB which is too big for any test stack frame (CLAUDE
/// rule 14). Tests pair this with a `defer destroy` per CLAUDE
/// rule 22.
fn freshHistory(allocator: std.mem.Allocator) !*SnapshotHistory {
    const h = try allocator.create(SnapshotHistory);
    snapshotHistoryInitInPlace(h);
    return h;
}

/// Build a snapshot with an obviously-distinct fingerprint at the
/// given `tick`. Used to verify that lookup returns the right
/// per-tick payload after a wrap.
fn makeSnapshotWithTick(allocator: std.mem.Allocator, tick: u64) !*snapshot.WorldSnapshot {
    const s = try allocator.create(snapshot.WorldSnapshot);
    s.* = std.mem.zeroes(snapshot.WorldSnapshot);
    s.tick = tick;
    // Stamp player_count with a pattern derivable from tick so
    // copy-correctness tests can verify field-by-field.
    s.player_count = @intCast(tick & 0x7);
    return s;
}

test "SnapshotHistory size is bounded — heap-allocation enforced" {
    // CLAUDE rule 14 sanity. The exact size depends on
    // `WorldSnapshot` (which can grow as we add wire-payload
    // fields), so we don't pin it; just assert the order of
    // magnitude that justifies heap allocation.
    try testing.expect(@sizeOf(SnapshotHistory) > 1 * 1024 * 1024);
    try testing.expect(@sizeOf(SnapshotHistory) < 8 * 1024 * 1024);
}

test "snapshotHistoryInitInPlace zeroes ticks and resets the cursor" {
    const gpa = testing.allocator;
    const h = try freshHistory(gpa);
    defer gpa.destroy(h);

    try testing.expectEqual(@as(u32, 0), h.write_index);
    try testing.expectEqual(@as(u64, 0), h.total_writes);
    try testing.expectEqual(@as(u32, 0), snapshotHistoryPopulatedCount(h));

    var i: u32 = 0;
    while (i < SNAPSHOT_HISTORY_CAPACITY) : (i += 1) {
        try testing.expectEqual(@as(u32, 0), h.slot_ticks[i]);
        try testing.expectEqual(@as(u64, 0), h.slots[i].tick);
    }
}

test "lookup on a fresh history misses every tick (including 0)" {
    const gpa = testing.allocator;
    const h = try freshHistory(gpa);
    defer gpa.destroy(h);

    try testing.expect(snapshotHistoryLookup(h, 0) == null);
    try testing.expect(snapshotHistoryLookup(h, 1) == null);
    try testing.expect(snapshotHistoryLookup(h, 12345) == null);
}

test "record + lookup: single insert is found by its tick" {
    const gpa = testing.allocator;
    const h = try freshHistory(gpa);
    defer gpa.destroy(h);
    const src = try makeSnapshotWithTick(gpa, 7);
    defer gpa.destroy(src);

    snapshotHistoryRecord(h, src);

    const found = snapshotHistoryLookup(h, 7);
    try testing.expect(found != null);
    try testing.expectEqual(@as(u64, 7), found.?.tick);
    try testing.expectEqual(@as(u32, 7), found.?.player_count); // tick & 0x7

    try testing.expectEqual(@as(u64, 1), h.total_writes);
    try testing.expectEqual(@as(u32, 1), snapshotHistoryPopulatedCount(h));
}

test "record copies the payload (mutating src after record does not change history)" {
    // Pin the copy-vs-reference semantic. The history must own
    // its data so a future sim tick that reuses the source slot
    // doesn't corrupt the cached baseline.
    const gpa = testing.allocator;
    const h = try freshHistory(gpa);
    defer gpa.destroy(h);
    const src = try makeSnapshotWithTick(gpa, 100);
    defer gpa.destroy(src);

    snapshotHistoryRecord(h, src);

    // Mutate src after the record. A reference-style history
    // would now show the mutated value at lookup; a copy-style
    // history is unchanged.
    src.tick = 999;
    src.player_count = 99;

    const found = snapshotHistoryLookup(h, 100);
    try testing.expect(found != null);
    try testing.expectEqual(@as(u64, 100), found.?.tick);
    // player_count was tick & 0x7 = 4 at record time; not 99.
    try testing.expectEqual(@as(u32, 4), found.?.player_count);

    // Lookup of the post-mutation tick (999) misses — it was
    // never recorded.
    try testing.expect(snapshotHistoryLookup(h, 999) == null);
}

test "record fills history in order; lookup finds every tick until wrap" {
    const gpa = testing.allocator;
    const h = try freshHistory(gpa);
    defer gpa.destroy(h);
    const src = try gpa.create(snapshot.WorldSnapshot);
    defer gpa.destroy(src);

    var i: u32 = 0;
    while (i < SNAPSHOT_HISTORY_CAPACITY) : (i += 1) {
        src.* = std.mem.zeroes(snapshot.WorldSnapshot);
        src.tick = i + 1; // 1..CAPACITY
        snapshotHistoryRecord(h, src);
    }

    try testing.expectEqual(@as(u64, SNAPSHOT_HISTORY_CAPACITY), h.total_writes);
    try testing.expectEqual(SNAPSHOT_HISTORY_CAPACITY, snapshotHistoryPopulatedCount(h));
    try testing.expectEqual(@as(u32, 0), h.write_index); // wrapped to 0

    i = 0;
    while (i < SNAPSHOT_HISTORY_CAPACITY) : (i += 1) {
        const found = snapshotHistoryLookup(h, i + 1);
        try testing.expect(found != null);
        try testing.expectEqual(@as(u64, i + 1), found.?.tick);
    }
    try testing.expect(snapshotHistoryLookup(h, 0) == null);
    try testing.expect(snapshotHistoryLookup(h, SNAPSHOT_HISTORY_CAPACITY + 1) == null);
}

test "wraparound: oldest tick is evicted when capacity is exceeded" {
    const gpa = testing.allocator;
    const h = try freshHistory(gpa);
    defer gpa.destroy(h);
    const src = try gpa.create(snapshot.WorldSnapshot);
    defer gpa.destroy(src);

    var i: u32 = 0;
    while (i < SNAPSHOT_HISTORY_CAPACITY) : (i += 1) {
        src.* = std.mem.zeroes(snapshot.WorldSnapshot);
        src.tick = i + 1;
        snapshotHistoryRecord(h, src);
    }
    try testing.expect(snapshotHistoryLookup(h, 1) != null);

    // One more record evicts tick=1 and replaces it with tick=999.
    src.* = std.mem.zeroes(snapshot.WorldSnapshot);
    src.tick = 999;
    snapshotHistoryRecord(h, src);

    try testing.expect(snapshotHistoryLookup(h, 1) == null);
    try testing.expect(snapshotHistoryLookup(h, 999) != null);
    // Other ticks still present.
    try testing.expect(snapshotHistoryLookup(h, 2) != null);
    try testing.expect(snapshotHistoryLookup(h, SNAPSHOT_HISTORY_CAPACITY) != null);

    try testing.expectEqual(@as(u64, SNAPSHOT_HISTORY_CAPACITY + 1), h.total_writes);
    try testing.expectEqual(@as(u32, 1), h.write_index);
    try testing.expectEqual(SNAPSHOT_HISTORY_CAPACITY, snapshotHistoryPopulatedCount(h));
}

test "long run: 4× capacity of inserts keeps the most-recent CAPACITY ticks" {
    const gpa = testing.allocator;
    const h = try freshHistory(gpa);
    defer gpa.destroy(h);
    const src = try gpa.create(snapshot.WorldSnapshot);
    defer gpa.destroy(src);

    const total: u32 = SNAPSHOT_HISTORY_CAPACITY * 4;
    var i: u32 = 0;
    while (i < total) : (i += 1) {
        src.* = std.mem.zeroes(snapshot.WorldSnapshot);
        src.tick = i + 1;
        snapshotHistoryRecord(h, src);
    }

    try testing.expectEqual(@as(u64, total), h.total_writes);

    // Recent CAPACITY ticks are present; older ones are gone.
    var t: u32 = total - SNAPSHOT_HISTORY_CAPACITY + 1;
    while (t <= total) : (t += 1) {
        try testing.expect(snapshotHistoryLookup(h, t) != null);
    }
    try testing.expect(snapshotHistoryLookup(h, total - SNAPSHOT_HISTORY_CAPACITY) == null);
    try testing.expect(snapshotHistoryLookup(h, 1) == null);
}

test "lookup returns the right copy after wrap (tick uniqueness)" {
    // Distinct fingerprints at every tick. Verifies the wrap
    // doesn't accidentally return the wrong slot's payload.
    const gpa = testing.allocator;
    const h = try freshHistory(gpa);
    defer gpa.destroy(h);
    const src = try gpa.create(snapshot.WorldSnapshot);
    defer gpa.destroy(src);

    var i: u32 = 0;
    while (i < SNAPSHOT_HISTORY_CAPACITY * 2) : (i += 1) {
        src.* = std.mem.zeroes(snapshot.WorldSnapshot);
        src.tick = i + 1;
        // Stamp player_count with the same value so we can
        // verify lookup returns the right per-tick copy.
        src.player_count = @intCast((i + 1) & 0xF);
        snapshotHistoryRecord(h, src);
    }

    // Walk the recent CAPACITY ticks and verify the stamped
    // player_count is still the value from the corresponding
    // record call (not from a stale slot).
    var t: u32 = SNAPSHOT_HISTORY_CAPACITY + 1;
    while (t <= SNAPSHOT_HISTORY_CAPACITY * 2) : (t += 1) {
        const found = snapshotHistoryLookup(h, t);
        try testing.expect(found != null);
        try testing.expectEqual(@as(u64, t), found.?.tick);
        try testing.expectEqual(@as(u32, t & 0xF), found.?.player_count);
    }
}

test "populated count tracks insertions during warm-up" {
    const gpa = testing.allocator;
    const h = try freshHistory(gpa);
    defer gpa.destroy(h);
    const src = try gpa.create(snapshot.WorldSnapshot);
    defer gpa.destroy(src);

    try testing.expectEqual(@as(u32, 0), snapshotHistoryPopulatedCount(h));

    var i: u32 = 0;
    while (i < SNAPSHOT_HISTORY_CAPACITY / 2) : (i += 1) {
        src.* = std.mem.zeroes(snapshot.WorldSnapshot);
        src.tick = i + 1;
        snapshotHistoryRecord(h, src);
    }
    try testing.expectEqual(SNAPSHOT_HISTORY_CAPACITY / 2, snapshotHistoryPopulatedCount(h));

    while (i < SNAPSHOT_HISTORY_CAPACITY) : (i += 1) {
        src.* = std.mem.zeroes(snapshot.WorldSnapshot);
        src.tick = i + 1;
        snapshotHistoryRecord(h, src);
    }
    try testing.expectEqual(SNAPSHOT_HISTORY_CAPACITY, snapshotHistoryPopulatedCount(h));

    // Saturates at CAPACITY after wrap.
    src.* = std.mem.zeroes(snapshot.WorldSnapshot);
    src.tick = 999;
    snapshotHistoryRecord(h, src);
    try testing.expectEqual(SNAPSHOT_HISTORY_CAPACITY, snapshotHistoryPopulatedCount(h));
}

test "duplicate-tick records: lookup finds the earliest matching slot" {
    // Sim never publishes the same tick twice (the monotonic
    // clock guarantees strict increase), but the ring is
    // mechanism — it doesn't dedupe. Pin the linear-scan order
    // so a future "dedupe in record" change is a code-review
    // event, not a silent regression.
    const gpa = testing.allocator;
    const h = try freshHistory(gpa);
    defer gpa.destroy(h);
    const src = try gpa.create(snapshot.WorldSnapshot);
    defer gpa.destroy(src);

    src.* = std.mem.zeroes(snapshot.WorldSnapshot);
    src.tick = 5;
    src.player_count = 1;
    snapshotHistoryRecord(h, src);

    src.player_count = 2;
    snapshotHistoryRecord(h, src);

    const found = snapshotHistoryLookup(h, 5);
    try testing.expect(found != null);
    // First matching slot (slot 0, recorded first) wins.
    try testing.expectEqual(@as(u32, 1), found.?.player_count);
    try testing.expectEqual(@as(u64, 2), h.total_writes);
}

// Force `builtin` and `limits` to be referenced — they're imported
// for the comptime asserts above and a future Zig-version edit
// might need them in test code too.
comptime {
    _ = builtin;
    _ = limits;
}
