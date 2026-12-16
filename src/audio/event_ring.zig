//! Lock-free SPSC event ring for the sim → audio handoff.
//!
//! Why a dedicated ring (not the snapshot)
//! ---------------------------------------
//! The triple-buffered snapshot ring keeps only the latest two
//! published buffers, so any tick that produced a fire event but ran
//! on the first half of a 2-substep frame (~6–10% of frames at
//! 120 Hz) would have its events overwritten before the CoreAudio
//! callback could observe it — shots fired in quick succession would
//! occasionally produce no sound. The snapshot is the wrong data
//! structure for an event log: snapshots model *state at a point in
//! time*, audio events are *deltas across time*.
//!
//! This module is the right data structure: a fixed-capacity ring where
//! every event sim emits gets a unique slot until the audio callback
//! consumes it. No event is lost unless the consumer falls more than
//! `Capacity` events behind, which our sizing rules out under any
//! plausible OS audio scheduling jitter (see `limits.AUDIO_EVENT_RING_CAPACITY`).
//!
//! Real-time discipline (CLAUDE rule 2 + 8)
//! ----------------------------------------
//! * No allocations ever. The event slots are inline; the ring is
//!   heap-allocated *once* at engine init.
//! * No locks. The two `std.atomic.Value(u64)` counters carry all
//!   synchronisation; loads are `.acquire`, stores are `.release`,
//!   producer-side updates of its own counter use `.monotonic`.
//! * No syscalls in the consumer path. `drain` is pure user-mode
//!   atomics + memcpys.
//!
//! Topology
//! --------
//!     sim tick (producer)                CoreAudio callback (consumer)
//!     ─────────────────────              ─────────────────────────────
//!     write_seq.load(.monotonic) ───┐    ┌─── write_seq.load(.acquire)
//!     read_seq.load(.acquire)  ─────┘    └─── read_seq.load(.monotonic)
//!     events[w & MASK] = ev               for r in read..write:
//!     write_seq.store(w+1, .release)         consume(events[r & MASK])
//!                                         read_seq.store(w, .release)
//!
//! The producer touches `write_seq` and `events[w & MASK]`; the
//! consumer touches `read_seq` and reads from `events[]`. Both sides
//! load each other's counter to detect "is the ring full / empty";
//! the .release/.acquire pairs ensure that data writes are visible
//! before counter advances are visible.
//!
//! Why u64 monotonic counters and not modulo indices
//! -------------------------------------------------
//! The classic "lock-free SPSC ring" using `head` and `tail` indices
//! modulo `Capacity` requires distinguishing "empty" (head == tail)
//! from "full" (head == tail after a wrap), which usually wastes one
//! slot or needs a separate `count` field. Monotonic 64-bit counters
//! sidestep both: the difference `write_seq - read_seq` is the exact
//! pending count, the slot index is `seq & MASK`. u64 doesn't wrap
//! at any plausible event rate (a million events per second runs
//! for half a million years before overflow).
//!
//! Determinism (PLAN decision 11)
//! ------------------------------
//! Audio is *not* part of the determinism boundary. The producer
//! writes to the ring in a deterministic order (sim is single-threaded
//! at the audio-emit point); the consumer's drain order matches the
//! producer's write order. Two replays produce byte-identical
//! sequences in the ring regardless of when the audio thread polls.
//! The replay harness (`sim/replay.zig`) emits zero shots, so the
//! ring stays at `read_seq == write_seq == 0` for the whole run.
//!
//! References
//! ----------
//! * Lamport, "Specifying Concurrent Program Modules", TOPLAS 1983 —
//!   the original SPSC ring proof.
//! * Folly's `ProducerConsumerQueue` — modern reference implementation
//!   for the monotonic-counter form.

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");
const snapshot = @import("../core/snapshot.zig");

// =============================================================================
// Compile-time constants
// =============================================================================

/// Capacity in events. Must be a power of two — assertions in
/// `limits.zig` enforce this so a future bump that breaks the
/// invariant lights up at compile time.
pub const Capacity: u32 = limits.AUDIO_EVENT_RING_CAPACITY;

/// Wrap mask: `seq & Mask` is the slot index. Private — only this
/// module's producer/consumer paths index the ring; callers reason
/// about it through `Capacity` and the push/drain API.
const Mask: u32 = Capacity - 1;

comptime {
    // Power-of-two and >0 are checked in `limits.zig`; assert here
    // too so this module's invariants are visible at the use site.
    assert(Capacity > 0);
    assert((Capacity & Mask) == 0);
}

// =============================================================================
// Ring
// =============================================================================

/// Lock-free SPSC ring of `AudioEvent`s. Producer = sim thread (one
/// fixed thread); consumer = CoreAudio render callback (a different
/// fixed thread owned by the OS HAL). No third reader, no third writer.
///
/// Heap-allocated by the engine: `Capacity * @sizeOf(AudioEvent)`
/// = 1024 * 12 = 12 KiB for the events alone, plus the cache-line-
/// padded counters. CLAUDE rule 14 (large structs are heap-allocated).
///
/// Layout: events first (cold from the counters), then the two atomic
/// counters each on their own cache line to prevent false sharing
/// between producer (writes `write_seq`) and consumer (writes
/// `read_seq`). The `align(64)` on each counter is load-bearing, not
/// cosmetic — a cross-counter false-share invalidates the consumer's
/// cache every time the producer pushes, which on Apple Silicon
/// translates to ~30 ns extra per push.
pub const AudioEventRing = struct {
    /// Event slots indexed by `seq & Mask`. Cache-aligned so the
    /// per-slot writes don't pull adjacent struct fields into the
    /// producer's L1 unnecessarily.
    events: [Capacity]snapshot.AudioEvent align(64),

    /// Producer-side counter. Producer writes with `.release` after
    /// staging an event; consumer reads with `.acquire` to learn
    /// what's been published. Monotonic 64-bit; never wraps.
    write_seq: std.atomic.Value(u64) align(64),

    /// Consumer-side counter. Consumer writes with `.release` after
    /// fully consuming a contiguous run; producer reads with
    /// `.acquire` to detect "is the ring full?". Monotonic 64-bit.
    read_seq: std.atomic.Value(u64) align(64),

    /// Diagnostic: total events the producer dropped because the
    /// ring was full. Single-writer (producer); the main thread
    /// reads it for the audio diagnostic banner without
    /// synchronisation (a torn read of a u64 on AArch64 is impossible
    /// for naturally-aligned loads, and a stale-but-consistent value
    /// is fine for a debug print).
    overruns_total: std.atomic.Value(u64),
};

comptime {
    // The 12 KiB events array dominates; the counters are tiny but
    // their `align(64)` padding rounds the struct up. Pin the
    // expected size so a layout change is a code-review event.
    // 1024 * 12 = 12288 events bytes; counters add ~192 B with padding.
    assert(@sizeOf(AudioEventRing) >= Capacity * @sizeOf(snapshot.AudioEvent));
    assert(@sizeOf(AudioEventRing) <= Capacity * @sizeOf(snapshot.AudioEvent) + 1024);
    // Counter alignment is load-bearing for false-sharing avoidance.
    assert(@alignOf(AudioEventRing) >= 64);
}

// =============================================================================
// Init
// =============================================================================

/// Initialise the ring in place. Out-pointer per CLAUDE rule 13/14.
///
/// `noinline` per CLAUDE rule 14 — the events array is 12 KiB and
/// inlining a `self.* = .{ ... }` literal would balloon the caller's
/// stack frame. Field-by-field init keeps every write addressed
/// through the out-pointer, never through a stack temporary.
pub noinline fn initInPlace(self: *AudioEventRing) void {
    // Counters first — assert the resulting state explicitly so a
    // future regression in `std.atomic.Value.init` lights up here.
    self.write_seq = .init(0);
    self.read_seq = .init(0);
    self.overruns_total = .init(0);
    assert(self.write_seq.load(.monotonic) == 0);
    assert(self.read_seq.load(.monotonic) == 0);

    // Zero the event array. CLAUDE rule 21 (buffer bleeds): every
    // slot is zero-initialised so a torn read (impossible under
    // SPSC, but assert the negative space) returns the silence
    // sentinel instead of a uninitialised event.
    var i: u32 = 0;
    while (i < Capacity) : (i += 1) {
        self.events[i] = std.mem.zeroes(snapshot.AudioEvent);
    }
}

// =============================================================================
// Producer side (sim thread)
// =============================================================================

/// Append one event. Single producer only — calling from two threads
/// is undefined behaviour.
///
/// Returns `true` if the event was stored, `false` if the ring was
/// full and the event was dropped (with `overruns_total` incremented).
/// Callers may ignore the return; the diagnostic counter is the
/// canonical signal that the ring needs to grow.
///
/// CLAUDE rule 5: 12 lines of body, well under the 70-line cap.
pub fn push(self: *AudioEventRing, ev: snapshot.AudioEvent) bool {
    // Producer reads its own counter with `.monotonic` (no other
    // thread writes it), and the consumer's counter with `.acquire`
    // (pairs with consumer's `.release` after drain).
    const w = self.write_seq.load(.monotonic);
    const r = self.read_seq.load(.acquire);
    assert(w >= r); // Monotonic counters; consumer never overtakes producer.

    if (w - r >= Capacity) {
        _ = self.overruns_total.fetchAdd(1, .monotonic);
        return false;
    }

    // Paired store-side bound: `Mask == Capacity - 1` and `Capacity`
    // is a power of two, so `w & Mask` is always a valid slot index.
    assert((w & Mask) < Capacity);
    self.events[@intCast(w & Mask)] = ev;
    // `.release` ensures the slot write above is visible to the
    // consumer before the counter bump becomes visible.
    self.write_seq.store(w + 1, .release);
    return true;
}

/// Number of events the producer has staged but the consumer has
/// not yet drained. Useful for diagnostics; not used for control flow.
/// O(1) — two atomic loads.
pub fn pendingCount(self: *const AudioEventRing) u64 {
    const w = self.write_seq.load(.acquire);
    const r = self.read_seq.load(.acquire);
    assert(w >= r);
    // The producer never advances past a full ring, so the pending
    // count is bounded by capacity.
    assert(w - r <= Capacity);
    return w - r;
}

// =============================================================================
// Consumer side (audio callback)
// =============================================================================

/// Drain every event currently visible to the consumer. Single
/// consumer only — calling from two threads is undefined behaviour.
///
/// `cb` is invoked once per event in producer order. `cb` must not
/// allocate, log, or block (it runs on the real-time audio thread).
///
/// The drain is bounded by the ring capacity per call: a single
/// invocation can consume at most `Capacity` events, and the
/// producer can't outrun the consumer mid-drain (the producer
/// would see `write_seq - read_seq >= Capacity` and increment
/// `overruns_total` instead of overwriting).
///
/// Returns the number of events drained. CLAUDE rule 11: the loop
/// terminates when `r == w` (positive invariant: "we caught up").
pub fn drain(
    self: *AudioEventRing,
    ctx: anytype,
    comptime cb: fn (@TypeOf(ctx), snapshot.AudioEvent) void,
) u32 {
    // Consumer reads producer's counter with `.acquire` (pairs with
    // producer's `.release` on push), and its own with `.monotonic`.
    const w = self.write_seq.load(.acquire);
    var r = self.read_seq.load(.monotonic);
    assert(w >= r);

    var n: u32 = 0;
    while (r < w) : (r += 1) {
        // CLAUDE rule 4: bound the loop by `Capacity`. Under SPSC
        // invariants `w - r <= Capacity`, but assert the bound
        // positively so a future producer-side bug (publishing
        // `write_seq` past the ring's slot lifetime) trips here.
        assert(n < Capacity);
        cb(ctx, self.events[@intCast(r & Mask)]);
        n += 1;
    }

    // `.release` ensures the consumer's per-event reads above are
    // committed before the producer (on its next push) sees the
    // counter advance and considers the slot reusable.
    self.read_seq.store(r, .release);
    return n;
}

/// Drain one event if available, else return null. Slower per-event
/// than `drain` because it does a `.release` store on every call;
/// only used by tests where the iteration shape is more readable
/// without a callback.
pub fn tryConsume(self: *AudioEventRing) ?snapshot.AudioEvent {
    const w = self.write_seq.load(.acquire);
    const r = self.read_seq.load(.monotonic);
    assert(w >= r);
    if (r == w) return null;
    // Paired load-side bound mirroring `push`: `r & Mask` is a valid
    // slot index for any monotonic `r`.
    assert((r & Mask) < Capacity);
    const ev = self.events[@intCast(r & Mask)];
    self.read_seq.store(r + 1, .release);
    return ev;
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

fn freshRing() !*AudioEventRing {
    const r = try testing.allocator.create(AudioEventRing);
    initInPlace(r);
    return r;
}

fn destroyRing(r: *AudioEventRing) void {
    testing.allocator.destroy(r);
}

fn makeEvent(sound_id: u8, tick: u32) snapshot.AudioEvent {
    return .{
        .sound_id = sound_id,
        .voice_priority = 200,
        .position_x_q15 = 0,
        .position_y_q15 = 0,
        .position_z_q15 = 0,
        .tick_emitted = tick,
    };
}

test "initInPlace: counters start at zero, ring is empty" {
    const r = try freshRing();
    defer destroyRing(r);

    try testing.expectEqual(@as(u64, 0), r.write_seq.load(.monotonic));
    try testing.expectEqual(@as(u64, 0), r.read_seq.load(.monotonic));
    try testing.expectEqual(@as(u64, 0), r.overruns_total.load(.monotonic));
    try testing.expectEqual(@as(u64, 0), pendingCount(r));
    try testing.expect(tryConsume(r) == null);
}

test "push then tryConsume: round-trips one event" {
    const r = try freshRing();
    defer destroyRing(r);

    const ev = makeEvent(1, 42);
    try testing.expect(push(r, ev));

    try testing.expectEqual(@as(u64, 1), pendingCount(r));
    const got = tryConsume(r);
    try testing.expect(got != null);
    try testing.expectEqual(@as(u8, 1), got.?.sound_id);
    try testing.expectEqual(@as(u32, 42), got.?.tick_emitted);
    try testing.expect(tryConsume(r) == null);
}

test "push: preserves event order across many writes" {
    const r = try freshRing();
    defer destroyRing(r);

    var i: u32 = 0;
    while (i < 100) : (i += 1) {
        try testing.expect(push(r, makeEvent(@intCast(i & 0xFF), i)));
    }
    try testing.expectEqual(@as(u64, 100), pendingCount(r));

    i = 0;
    while (i < 100) : (i += 1) {
        const got = tryConsume(r) orelse return error.UnexpectedNull;
        try testing.expectEqual(@as(u32, i), got.tick_emitted);
    }
    try testing.expect(tryConsume(r) == null);
}

test "push: drops events when ring is full and increments overruns" {
    const r = try freshRing();
    defer destroyRing(r);

    // Fill the ring exactly.
    var i: u32 = 0;
    while (i < Capacity) : (i += 1) {
        try testing.expect(push(r, makeEvent(1, i)));
    }
    try testing.expectEqual(@as(u64, Capacity), pendingCount(r));

    // The next push should be dropped.
    try testing.expect(!push(r, makeEvent(1, Capacity)));
    try testing.expectEqual(@as(u64, 1), r.overruns_total.load(.monotonic));

    // Subsequent overruns also count.
    try testing.expect(!push(r, makeEvent(1, Capacity + 1)));
    try testing.expectEqual(@as(u64, 2), r.overruns_total.load(.monotonic));
}

test "push: ring becomes writable again after consumer drains" {
    const r = try freshRing();
    defer destroyRing(r);

    // Fill, then drain one slot.
    var i: u32 = 0;
    while (i < Capacity) : (i += 1) {
        try testing.expect(push(r, makeEvent(1, i)));
    }
    _ = tryConsume(r);

    // One slot was just freed. Push must succeed.
    try testing.expect(push(r, makeEvent(1, Capacity)));
    try testing.expectEqual(@as(u64, 0), r.overruns_total.load(.monotonic));
}

/// Fixed-capacity sink for `drain` callback tests. Mirrors the
/// engine's "no allocations after init" pattern even in tests, so
/// the test code looks like the production code path. CLAUDE rule 4
/// (cap everything): 32 entries is enough for every drain test below.
const TestSink = struct {
    seen: [32]u32,
    count: u32,
};

fn appendTickEmitted(sink: *TestSink, ev: snapshot.AudioEvent) void {
    assert(sink.count < sink.seen.len);
    sink.seen[sink.count] = ev.tick_emitted;
    sink.count += 1;
}

test "drain: invokes callback for every pending event in order" {
    const r = try freshRing();
    defer destroyRing(r);

    var sink: TestSink = .{ .seen = @splat(0), .count = 0 };

    var i: u32 = 0;
    while (i < 7) : (i += 1) {
        try testing.expect(push(r, makeEvent(1, i * 10)));
    }
    const drained = drain(r, &sink, appendTickEmitted);
    try testing.expectEqual(@as(u32, 7), drained);
    try testing.expectEqual(@as(u32, 7), sink.count);

    i = 0;
    while (i < 7) : (i += 1) {
        try testing.expectEqual(@as(u32, i * 10), sink.seen[i]);
    }
}

test "drain: returns 0 on empty ring without invoking callback" {
    const r = try freshRing();
    defer destroyRing(r);

    var sink: TestSink = .{ .seen = @splat(0), .count = 0 };

    const drained = drain(r, &sink, appendTickEmitted);
    try testing.expectEqual(@as(u32, 0), drained);
    try testing.expectEqual(@as(u32, 0), sink.count);
}

test "wrap: producer can fill, drain, fill again across the modulo boundary" {
    // The bug this guards against: a producer that uses `seq < Capacity`
    // instead of `& Mask` would silently miss every event past the
    // first wrap. We push enough to wrap the ring index 3×.
    const r = try freshRing();
    defer destroyRing(r);

    const total: u32 = Capacity * 3 + 17;
    var pushed: u32 = 0;
    var consumed: u32 = 0;
    while (pushed < total) {
        // Push in bursts of up to half-capacity, drain after each
        // burst — exercises both the partial-fill and full-drain paths.
        const burst: u32 = @min(Capacity / 2, total - pushed);
        var b: u32 = 0;
        while (b < burst) : (b += 1) {
            try testing.expect(push(r, makeEvent(1, pushed)));
            pushed += 1;
        }
        while (tryConsume(r)) |ev| {
            try testing.expectEqual(consumed, ev.tick_emitted);
            consumed += 1;
        }
    }
    try testing.expectEqual(total, pushed);
    try testing.expectEqual(total, consumed);
    try testing.expectEqual(@as(u64, 0), r.overruns_total.load(.monotonic));
}
