//! Tracer ring buffer — Phase 7 Pass 7.4.
//!
//! Each fired shot pushes one tracer onto this ring; the FX render
//! pass reads the live tracers from `WorldSnapshot.tracers[]` and
//! fades them out over `FX_TRACER_LIFETIME_TICKS` ticks (~3 ticks
//! at 128 Hz, ≈23 ms). Across the lifetime, the producer keeps
//! every emitted tracer in the ring; once the ring saturates at
//! `MAX_TRACERS = 128`, the oldest entry is overwritten.
//!
//! Why a separate ring (parallels `decal_ring.zig`)
//! ------------------------------------------------
//! `WorldSnapshot.tracers[]` is overwritten every tick. A tracer
//! emitted on tick 100 must still be visible on tick 102 (its
//! 3-tick lifetime). The ring lives in `SimState`, accumulates
//! across ticks, and is copied into the snapshot every tick \u2014 the
//! same lifetime-vs-handover split that decals use.
//!
//! Capacity policy
//! ---------------
//! Fixed-capacity, oldest-overwritten-first. Pinned at `MAX_TRACERS
//! = 128` (PLAN.md §5). At 600 RPM = 10 RPS, a single shooter fills
//! the ring in ~13 seconds; with 32 players in a CS-class arena
//! the ring saturates in <1 second of sustained fire. Wraparound
//! is correct \u2014 the FX producer skips entries whose `tick_spawned`
//! is older than `FX_TRACER_LIFETIME_TICKS`, so post-wraparound
//! "stale" entries are silently filtered out at the consumer side.
//!
//! Heap-allocated by the engine
//! ----------------------------
//! `TracerRing` is `MAX_TRACERS * sizeof(TracerSnapshot) = 128 * 48
//! = 6 KiB`. Below the inline-OK threshold for SimState (CLAUDE
//! rule 14), but heap-allocating it for consistency with the decal
//! ring keeps `SimState` at "few pointers + counters" and removes
//! one source of "is this in cache?" reasoning during the per-tick
//! hot path. CLAUDE rule 22: allocation + matching free are
//! visually grouped in `engine.zig`.
//!
//! Determinism (PLAN decision 11)
//! ------------------------------
//! `push` is a pure function of `(ring, tracer)`. The replay
//! determinism harness emits zero shots (replay's `cmd.fire == 0`),
//! so the ring stays at `count = 0, head = 0` across the entire
//! 7680-tick replay.

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");
const snapshot = @import("../core/snapshot.zig");

// =============================================================================
// TracerRing
// =============================================================================

/// Fixed-capacity FIFO ring of tracers. CLAUDE rule 4 — every loop
/// over tracers is bounded by `MAX_TRACERS`, every push is O(1).
///
/// Layout: `tracers[head]` is the next slot to write (and also the
/// oldest entry once `count == MAX_TRACERS`). The `copyLive` helper
/// hands the live entries to the snapshot writer, oldest-first.
///
/// Heap-allocated (~6 KiB). CLAUDE rule 14 says heap above ~50 KB,
/// but consistency with `decal_ring.zig` wins here.
pub const TracerRing = struct {
    /// The tracer pool. `tracers[0..MAX_TRACERS]` covers the full
    /// ring; only `count` of them are live.
    tracers: [limits.MAX_TRACERS]snapshot.TracerSnapshot,

    /// Number of live entries, in `[0, MAX_TRACERS]`. Saturates at
    /// `MAX_TRACERS` (push overwrites the oldest entry without
    /// changing `count`).
    count: u32,

    /// Index of the next write slot. Wraps modulo `MAX_TRACERS`.
    head: u32,
};

comptime {
    // ~6 KiB. Sized so it sits comfortably inside the engine's
    // heap-allocated block without breaching the per-engine memory
    // envelope.
    assert(@sizeOf(TracerRing) >= 4 * 1024);
    assert(@sizeOf(TracerRing) <= 16 * 1024);
}

// =============================================================================
// Init
// =============================================================================

/// Initialise an empty ring in place. Out-pointer per CLAUDE rule
/// 13. `tracers` is left undefined; the first `push` overwrites a
/// slot before any reader can observe it (`count = 0` means
/// readers don't dare touch `tracers[]`).
pub noinline fn initInPlace(self: *TracerRing) void {
    self.count = 0;
    self.head = 0;
}

// =============================================================================
// Push
// =============================================================================

/// Push one tracer onto the ring. O(1); on overflow (`count ==
/// MAX_TRACERS`), the oldest entry at `head` is overwritten and
/// `count` stays put.
///
/// CLAUDE rule 20: primitive-ish args. `tracer` is by value (48 B
/// is small enough to copy); `*self` is the only non-primitive.
pub fn push(self: *TracerRing, tracer: snapshot.TracerSnapshot) void {
    assert(self.head < limits.MAX_TRACERS);
    assert(self.count <= limits.MAX_TRACERS);

    self.tracers[self.head] = tracer;
    self.head = (self.head + 1) % limits.MAX_TRACERS;
    if (self.count < limits.MAX_TRACERS) self.count += 1;

    // Two assertions per CLAUDE rule 3.
    assert(self.head < limits.MAX_TRACERS);
    assert(self.count <= limits.MAX_TRACERS);
}

// =============================================================================
// Read
// =============================================================================

/// Number of live tracers in the ring, in `[0, MAX_TRACERS]`. Pure
/// accessor; cheap.
pub fn liveCount(self: *const TracerRing) u32 {
    assert(self.count <= limits.MAX_TRACERS);
    return self.count;
}

/// Reset the ring to empty. Used by tests + a future map-change
/// path.
pub fn clear(self: *TracerRing) void {
    self.count = 0;
    self.head = 0;
}

/// Copy live tracers into `out[0..count]`, oldest first. Returns
/// the number copied (`min(count, out.len)`); the caller trims to
/// the snapshot's `tracers[]` capacity at the call site.
///
/// Two-segment copy with modular arithmetic, identical structure
/// to `decal_ring.copyLive` so a future visitor only has to learn
/// the pattern once.
pub fn copyLive(self: *const TracerRing, out: []snapshot.TracerSnapshot) u32 {
    assert(self.count <= limits.MAX_TRACERS);
    const n: u32 = @min(self.count, @as(u32, @intCast(out.len)));
    if (n == 0) return 0;

    const cap: u32 = limits.MAX_TRACERS;
    // CLAUDE rule 18 \u2014 distinguish index from count from cap.
    const start: u32 = (self.head + cap - self.count) % cap;

    var written: u32 = 0;
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const src_idx: u32 = (start + i) % cap;
        out[written] = self.tracers[src_idx];
        written += 1;
    }
    assert(written == n);
    return n;
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;
const math = @import("../core/math.zig");

fn makeTracer(seed: f32) snapshot.TracerSnapshot {
    return .{
        .origin = math.Vec3.init(seed, 0, 0),
        .end = math.Vec3.init(seed, 1, 0),
        .color = 0xFFFFFF_FF,
        .radius_metres = 0.02,
        .tick_spawned = @as(u32, @intFromFloat(seed)),
    };
}

test "initInPlace produces an empty ring" {
    const ring = try testing.allocator.create(TracerRing);
    defer testing.allocator.destroy(ring);
    initInPlace(ring);
    try testing.expectEqual(@as(u32, 0), ring.count);
    try testing.expectEqual(@as(u32, 0), ring.head);
    try testing.expectEqual(@as(u32, 0), liveCount(ring));
}

test "push: count grows with the head until MAX_TRACERS" {
    const ring = try testing.allocator.create(TracerRing);
    defer testing.allocator.destroy(ring);
    initInPlace(ring);

    var i: u32 = 0;
    while (i < 7) : (i += 1) push(ring, makeTracer(@floatFromInt(i)));
    try testing.expectEqual(@as(u32, 7), ring.count);
    try testing.expectEqual(@as(u32, 7), ring.head);
    try testing.expectEqual(@as(u32, 7), liveCount(ring));
}

test "push: at MAX_TRACERS, count saturates and head wraps" {
    const ring = try testing.allocator.create(TracerRing);
    defer testing.allocator.destroy(ring);
    initInPlace(ring);

    var i: u32 = 0;
    while (i < limits.MAX_TRACERS) : (i += 1) push(ring, makeTracer(@floatFromInt(i)));
    try testing.expectEqual(@as(u32, limits.MAX_TRACERS), ring.count);
    try testing.expectEqual(@as(u32, 0), ring.head);

    // One more push: count stays put, head wraps to 1, oldest entry
    // gets overwritten.
    push(ring, makeTracer(9999));
    try testing.expectEqual(@as(u32, limits.MAX_TRACERS), ring.count);
    try testing.expectEqual(@as(u32, 1), ring.head);
}

test "copyLive: oldest-first order on a partially-filled ring" {
    const ring = try testing.allocator.create(TracerRing);
    defer testing.allocator.destroy(ring);
    initInPlace(ring);

    push(ring, makeTracer(1.0));
    push(ring, makeTracer(2.0));
    push(ring, makeTracer(3.0));

    var out: [8]snapshot.TracerSnapshot = undefined;
    const n = copyLive(ring, out[0..]);
    try testing.expectEqual(@as(u32, 3), n);
    try testing.expectEqual(@as(u32, 1), out[0].tick_spawned);
    try testing.expectEqual(@as(u32, 2), out[1].tick_spawned);
    try testing.expectEqual(@as(u32, 3), out[2].tick_spawned);
}

test "copyLive: oldest-first survives the wraparound" {
    const ring = try testing.allocator.create(TracerRing);
    defer testing.allocator.destroy(ring);
    initInPlace(ring);

    var i: u32 = 0;
    while (i < limits.MAX_TRACERS + 5) : (i += 1) push(ring, makeTracer(@floatFromInt(i)));

    var out: [limits.MAX_TRACERS]snapshot.TracerSnapshot = undefined;
    const n = copyLive(ring, out[0..]);
    try testing.expectEqual(@as(u32, limits.MAX_TRACERS), n);
    // Oldest live entry was pushed at i = 5 (i=0..4 were overwritten).
    try testing.expectEqual(@as(u32, 5), out[0].tick_spawned);
    try testing.expectEqual(@as(u32, limits.MAX_TRACERS + 4), out[limits.MAX_TRACERS - 1].tick_spawned);
}

test "clear: resets count + head" {
    const ring = try testing.allocator.create(TracerRing);
    defer testing.allocator.destroy(ring);
    initInPlace(ring);
    push(ring, makeTracer(7.0));
    push(ring, makeTracer(8.0));
    clear(ring);
    try testing.expectEqual(@as(u32, 0), ring.count);
    try testing.expectEqual(@as(u32, 0), ring.head);
}
