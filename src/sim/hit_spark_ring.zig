//! Hit-spark ring buffer — opponent impact FX (the body-hit
//! complement to `decal_ring.zig`).
//!
//! When the local player's hitscan lands on a body/head hit volume
//! (`weapons.traceShotWithCapsules` returns `kind == .capsule`),
//! `weapons.update` pushes one hit spark onto this ring. Each tick
//! `tick.writeSnapshot` copies the live sparks into
//! `WorldSnapshot.hit_sparks[]`, and the FX render pass draws each
//! as a short-lived camera-facing flash that fades over
//! `fx.FX_HIT_SPARK_LIFETIME_TICKS` (~100 ms).
//!
//! Why a separate ring (parallels `tracer_ring.zig`)
//! -------------------------------------------------
//! `WorldSnapshot.hit_sparks[]` is overwritten every tick, but a
//! spark emitted on tick 100 must stay visible across its ~13-tick
//! lifetime. The ring lives in `SimState`, accumulates across
//! ticks, and is copied into the snapshot each tick — the same
//! lifetime-vs-handover split decals and tracers use.
//!
//! Capacity policy
//! ---------------
//! Fixed-capacity, oldest-overwritten-first. Pinned at
//! `MAX_HIT_SPARKS = 64` (PLAN.md §5 sibling). Sparks are emitted
//! only on *connecting* shots (not every shot), so 64 covers a full
//! burst of fast fire well past the spark lifetime; the FX producer
//! skips entries older than the lifetime, so post-wraparound stale
//! entries are filtered out consumer-side.
//!
//! Heap-allocated by the engine
//! ----------------------------
//! `HitSparkRing` is `MAX_HIT_SPARKS * sizeof(HitSparkSnapshot) =
//! 64 * 48 = 3 KiB`. Below the inline-OK threshold (CLAUDE rule
//! 14), but heap-allocated for consistency with the decal/tracer
//! rings so `SimState` stays "few pointers + counters". CLAUDE
//! rule 22: allocation + matching free are grouped in `engine.zig`.
//!
//! Local-only FX (determinism note, PLAN decision 11)
//! --------------------------------------------------
//! Only the *local* player's fire feeds this ring — the peer/bot
//! fire path leaves it untouched, so a bot shooting the host never
//! parks a flash in front of the host camera. The ring is never
//! serialised over the wire, and the replay determinism harness
//! emits zero shots, so it stays at `count = 0, head = 0` for the
//! whole replay.

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");
const snapshot = @import("../core/snapshot.zig");

// =============================================================================
// HitSparkRing
// =============================================================================

/// Fixed-capacity FIFO ring of hit sparks. CLAUDE rule 4 — every
/// loop over sparks is bounded by `MAX_HIT_SPARKS`, every push is
/// O(1).
///
/// Layout mirrors `TracerRing`: `sparks[head]` is the next slot to
/// write (and the oldest entry once `count == MAX_HIT_SPARKS`).
/// `copyLive` hands the live entries to the snapshot writer,
/// oldest-first.
///
/// Heap-allocated (~3 KiB). CLAUDE rule 14.
pub const HitSparkRing = struct {
    /// The spark pool. `sparks[0..MAX_HIT_SPARKS]` covers the full
    /// ring; only `count` of them are live.
    sparks: [limits.MAX_HIT_SPARKS]snapshot.HitSparkSnapshot,

    /// Number of live entries, in `[0, MAX_HIT_SPARKS]`. Saturates
    /// at `MAX_HIT_SPARKS` (push overwrites the oldest entry
    /// without changing `count`).
    count: u32,

    /// Index of the next write slot. Wraps modulo `MAX_HIT_SPARKS`.
    head: u32,
};

comptime {
    // ~3 KiB. Heap-allocated for ring-family consistency, not
    // because the size demands it.
    assert(@sizeOf(HitSparkRing) >= 2 * 1024);
    assert(@sizeOf(HitSparkRing) <= 8 * 1024);
}

// =============================================================================
// Init
// =============================================================================

/// Initialise an empty ring in place. Out-pointer per CLAUDE rule
/// 13. `sparks` is left undefined; the first `push` overwrites a
/// slot before any reader can observe it (`count = 0` means readers
/// don't dare touch `sparks[]`).
pub noinline fn initInPlace(self: *HitSparkRing) void {
    self.count = 0;
    self.head = 0;
}

// =============================================================================
// Push
// =============================================================================

/// Push one hit spark onto the ring. O(1); on overflow (`count ==
/// MAX_HIT_SPARKS`), the oldest entry at `head` is overwritten and
/// `count` stays put.
///
/// CLAUDE rule 20: `spark` is by value (48 B, cheap to copy);
/// `*self` is the only non-primitive.
pub fn push(self: *HitSparkRing, spark: snapshot.HitSparkSnapshot) void {
    assert(self.head < limits.MAX_HIT_SPARKS);
    assert(self.count <= limits.MAX_HIT_SPARKS);

    self.sparks[self.head] = spark;
    self.head = (self.head + 1) % limits.MAX_HIT_SPARKS;
    if (self.count < limits.MAX_HIT_SPARKS) self.count += 1;

    // Two assertions per CLAUDE rule 3.
    assert(self.head < limits.MAX_HIT_SPARKS);
    assert(self.count <= limits.MAX_HIT_SPARKS);
}

// =============================================================================
// Read
// =============================================================================

/// Number of live sparks in the ring, in `[0, MAX_HIT_SPARKS]`.
/// Pure accessor; cheap.
pub fn liveCount(self: *const HitSparkRing) u32 {
    assert(self.count <= limits.MAX_HIT_SPARKS);
    return self.count;
}

/// Reset the ring to empty. Used by tests + a future map-change
/// path.
pub fn clear(self: *HitSparkRing) void {
    self.count = 0;
    self.head = 0;
}

/// Copy live sparks into `out[0..count]`, oldest first. Returns the
/// number copied (`min(count, out.len)`); the caller trims to the
/// snapshot's `hit_sparks[]` capacity at the call site.
///
/// Two-segment copy with modular arithmetic, identical structure to
/// `tracer_ring.copyLive` so a future visitor only learns the
/// pattern once.
pub fn copyLive(self: *const HitSparkRing, out: []snapshot.HitSparkSnapshot) u32 {
    assert(self.count <= limits.MAX_HIT_SPARKS);
    const n: u32 = @min(self.count, @as(u32, @intCast(out.len)));
    if (n == 0) return 0;

    const cap: u32 = limits.MAX_HIT_SPARKS;
    // CLAUDE rule 18 — distinguish index from count from cap.
    const start: u32 = (self.head + cap - self.count) % cap;

    var written: u32 = 0;
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const src_idx: u32 = (start + i) % cap;
        out[written] = self.sparks[src_idx];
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

fn makeSpark(seed: f32) snapshot.HitSparkSnapshot {
    return .{
        .position = math.Vec3.init(seed, 0, 0),
        .normal = math.Vec3.x_axis,
        .color = 0xFFFFFF_FF,
        .radius_metres = 0.1,
        .tick_spawned = @as(u32, @intFromFloat(seed)),
    };
}

test "initInPlace produces an empty ring" {
    const ring = try testing.allocator.create(HitSparkRing);
    defer testing.allocator.destroy(ring);
    initInPlace(ring);
    try testing.expectEqual(@as(u32, 0), ring.count);
    try testing.expectEqual(@as(u32, 0), ring.head);
    try testing.expectEqual(@as(u32, 0), liveCount(ring));
}

test "push: count grows with the head until MAX_HIT_SPARKS" {
    const ring = try testing.allocator.create(HitSparkRing);
    defer testing.allocator.destroy(ring);
    initInPlace(ring);

    var i: u32 = 0;
    while (i < 5) : (i += 1) push(ring, makeSpark(@floatFromInt(i)));
    try testing.expectEqual(@as(u32, 5), ring.count);
    try testing.expectEqual(@as(u32, 5), ring.head);
    try testing.expectEqual(@as(u32, 5), liveCount(ring));
}

test "push: at MAX_HIT_SPARKS, count saturates and head wraps" {
    const ring = try testing.allocator.create(HitSparkRing);
    defer testing.allocator.destroy(ring);
    initInPlace(ring);

    var i: u32 = 0;
    while (i < limits.MAX_HIT_SPARKS) : (i += 1) push(ring, makeSpark(@floatFromInt(i)));
    try testing.expectEqual(@as(u32, limits.MAX_HIT_SPARKS), ring.count);
    try testing.expectEqual(@as(u32, 0), ring.head);

    // One more push: count stays put, head wraps to 1, oldest entry
    // gets overwritten.
    push(ring, makeSpark(9999));
    try testing.expectEqual(@as(u32, limits.MAX_HIT_SPARKS), ring.count);
    try testing.expectEqual(@as(u32, 1), ring.head);
}

test "copyLive: oldest-first order on a partially-filled ring" {
    const ring = try testing.allocator.create(HitSparkRing);
    defer testing.allocator.destroy(ring);
    initInPlace(ring);

    push(ring, makeSpark(1.0));
    push(ring, makeSpark(2.0));
    push(ring, makeSpark(3.0));

    var out: [8]snapshot.HitSparkSnapshot = undefined;
    const n = copyLive(ring, out[0..]);
    try testing.expectEqual(@as(u32, 3), n);
    try testing.expectEqual(@as(u32, 1), out[0].tick_spawned);
    try testing.expectEqual(@as(u32, 2), out[1].tick_spawned);
    try testing.expectEqual(@as(u32, 3), out[2].tick_spawned);
}

test "copyLive: oldest-first survives the wraparound" {
    const ring = try testing.allocator.create(HitSparkRing);
    defer testing.allocator.destroy(ring);
    initInPlace(ring);

    var i: u32 = 0;
    while (i < limits.MAX_HIT_SPARKS + 5) : (i += 1) push(ring, makeSpark(@floatFromInt(i)));

    var out: [limits.MAX_HIT_SPARKS]snapshot.HitSparkSnapshot = undefined;
    const n = copyLive(ring, out[0..]);
    try testing.expectEqual(@as(u32, limits.MAX_HIT_SPARKS), n);
    // Oldest live entry was pushed at i = 5 (i=0..4 were overwritten).
    try testing.expectEqual(@as(u32, 5), out[0].tick_spawned);
    try testing.expectEqual(@as(u32, limits.MAX_HIT_SPARKS + 4), out[limits.MAX_HIT_SPARKS - 1].tick_spawned);
}

test "clear: resets count + head" {
    const ring = try testing.allocator.create(HitSparkRing);
    defer testing.allocator.destroy(ring);
    initInPlace(ring);
    push(ring, makeSpark(7.0));
    push(ring, makeSpark(8.0));
    clear(ring);
    try testing.expectEqual(@as(u32, 0), ring.count);
    try testing.expectEqual(@as(u32, 0), ring.head);
}
