//! Decal ring buffer — Phase 7 Pass 7.3.
//!
//! Each tick, `weapons.update` may push one decal onto this ring.
//! `tick.writeSnapshot` then copies the live decals into the
//! `WorldSnapshot.decals[]` array so the (Pass 7.4) FX render pass
//! can draw them.
//!
//! Why a separate ring (not just `WorldSnapshot.decals[]`)
//! ------------------------------------------------------
//! `WorldSnapshot` is the per-tick render handover. Its `decals`
//! array is sized at `MAX_DECALS = 512` — but each tick the snapshot
//! is *overwritten*, not accumulated. The decal needs to outlive the
//! tick that emitted it (CS-class decals fade over seconds, ~2000
//! ticks at 128 Hz). The ring lives in `SimState`, accumulates
//! across ticks, and is copied into the snapshot every tick.
//!
//! Capacity policy
//! ---------------
//! Fixed-capacity, oldest-overwritten-first. Pinned at `MAX_DECALS =
//! 512` (PLAN.md §5). When full, a new push replaces the oldest
//! entry — a future "fade based on distance from camera" might add
//! a different eviction policy, but FIFO matches CS conventions and
//! is the cheapest correct policy.
//!
//! Heap-allocated by the engine
//! ----------------------------
//! `DecalRing` is `MAX_DECALS * sizeof(DecalSnapshot) = 512 * 48 =
//! 24 KB`. That's well past the inline-OK threshold for SimState
//! (CLAUDE rule 14), so the engine heap-allocates it once and
//! threads the pointer into `simInitInPlace`. CLAUDE rule 22:
//! allocation + matching free are visually grouped in `engine.zig`.
//!
//! Determinism (PLAN decision 11)
//! ------------------------------
//! `push` is a pure function of `(ring, decal)`. The replay
//! determinism harness emits zero shots (replay's `cmd.fire == 0`),
//! so the ring stays at `count = 0, head = 0` for the whole run.

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");
const snapshot = @import("../core/snapshot.zig");

// =============================================================================
// DecalRing
// =============================================================================

/// Fixed-capacity FIFO ring of decals. CLAUDE rule 4 — every loop
/// over decals is bounded by `MAX_DECALS`, every push is O(1).
///
/// Layout: `decals[head]` is the *next slot to write* (also the
/// oldest entry once `count == MAX_DECALS`). Reading the live entries
/// is `decals[(head - count) mod MAX_DECALS .. (head - 1) mod
/// MAX_DECALS]`, oldest first. The `copyLive` helper handles the
/// modular arithmetic so callers don't have to.
///
/// Heap-allocated (24 KB). CLAUDE rule 14.
pub const DecalRing = struct {
    /// The decal pool. `decals[0..MAX_DECALS]` covers the full ring;
    /// only `count` of them are live.
    decals: [limits.MAX_DECALS]snapshot.DecalSnapshot,

    /// Number of live entries, in `[0, MAX_DECALS]`. Saturates at
    /// `MAX_DECALS` (push overwrites the oldest entry without
    /// changing `count`).
    count: u32,

    /// Index of the next write slot. Wraps modulo `MAX_DECALS`.
    head: u32,
};

comptime {
    // ~24 KB. CLAUDE rule 14: anything past ~50 KB must be
    // heap-allocated; 24 KB is technically inline-safe but
    // the engine still heap-allocates it because SimState's
    // "few pointers + counters" budget would balloon otherwise.
    assert(@sizeOf(DecalRing) >= 20 * 1024);
    assert(@sizeOf(DecalRing) <= 32 * 1024);
}

// =============================================================================
// Init
// =============================================================================

/// Initialise an empty ring in place. Out-pointer per CLAUDE rule
/// 13. `decals` is left undefined — `push` overwrites every slot
/// it uses before `count` reads it back.
pub noinline fn initInPlace(self: *DecalRing) void {
    self.count = 0;
    self.head = 0;
    // `decals` left undefined. The first `push` writes a slot
    // before any reader can observe it (count = 0 → no readers
    // dare touch decals[]).
}

// =============================================================================
// Push
// =============================================================================

/// Push one decal onto the ring. O(1); on overflow (`count ==
/// MAX_DECALS`), the oldest entry at `head` is overwritten and
/// `count` stays put.
///
/// CLAUDE rule 20: primitive args. `decal` is by value (48 B is
/// small enough to copy); `*self` is the only non-primitive.
pub fn push(self: *DecalRing, decal: snapshot.DecalSnapshot) void {
    assert(self.head < limits.MAX_DECALS);
    assert(self.count <= limits.MAX_DECALS);

    self.decals[self.head] = decal;
    self.head = (self.head + 1) % limits.MAX_DECALS;
    if (self.count < limits.MAX_DECALS) self.count += 1;

    // Two assertions per CLAUDE rule 3.
    assert(self.head < limits.MAX_DECALS);
    assert(self.count <= limits.MAX_DECALS);
}

// =============================================================================
// Read
// =============================================================================

/// Number of live decals in the ring, in `[0, MAX_DECALS]`. Pure
/// accessor; cheap.
pub fn liveCount(self: *const DecalRing) u32 {
    assert(self.count <= limits.MAX_DECALS);
    return self.count;
}

/// Reset the ring to empty. Used by tests + a future map-change
/// path. Equivalent to `initInPlace` but keeps the existing
/// `decals[]` storage rather than re-initialising it.
pub fn clear(self: *DecalRing) void {
    self.count = 0;
    self.head = 0;
}

/// Copy live decals into `out[0..count]`, oldest first. Returns the
/// number of decals copied (`min(count, out.len)`); the caller
/// trims to the snapshot's `decals[]` capacity at the call site.
///
/// CLAUDE rule 5 (70-line limit): the modular arithmetic is the
/// only logic; no helpers needed.
pub fn copyLive(self: *const DecalRing, out: []snapshot.DecalSnapshot) u32 {
    assert(self.count <= limits.MAX_DECALS);
    const n: u32 = @min(self.count, @as(u32, @intCast(out.len)));
    if (n == 0) return 0;

    // Oldest live entry is at `(head - count) mod MAX_DECALS`. We
    // walk forward from there, wrapping at the ring boundary.
    // Two-segment copy: `[start..MAX_DECALS]` then `[0..remaining]`.
    const cap: u32 = limits.MAX_DECALS;
    // CLAUDE rule 18 — index/count distinction. `start` is an
    // index; `count` is a count; `cap` is a count.
    const start: u32 = (self.head + cap - self.count) % cap;

    var written: u32 = 0;
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const src_idx: u32 = (start + i) % cap;
        out[written] = self.decals[src_idx];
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

fn makeDecal(x: f32) snapshot.DecalSnapshot {
    return .{
        .position = math.Vec3.init(x, 0, 0),
        .normal = math.Vec3.z_axis,
        .color = 0xFFFFFF_FF,
        .radius_metres = 0.05,
        .tick_spawned = @as(u32, @intFromFloat(x)),
    };
}

test "initInPlace produces an empty ring" {
    const ring = try testing.allocator.create(DecalRing);
    defer testing.allocator.destroy(ring);
    initInPlace(ring);
    try testing.expectEqual(@as(u32, 0), ring.count);
    try testing.expectEqual(@as(u32, 0), ring.head);
    try testing.expectEqual(@as(u32, 0), liveCount(ring));
}

test "push: count grows with the head until MAX_DECALS" {
    const ring = try testing.allocator.create(DecalRing);
    defer testing.allocator.destroy(ring);
    initInPlace(ring);

    var i: u32 = 0;
    while (i < 10) : (i += 1) push(ring, makeDecal(@floatFromInt(i)));
    try testing.expectEqual(@as(u32, 10), ring.count);
    try testing.expectEqual(@as(u32, 10), ring.head);
    try testing.expectEqual(@as(u32, 10), liveCount(ring));
}

test "push: at MAX_DECALS, count saturates and head wraps" {
    const ring = try testing.allocator.create(DecalRing);
    defer testing.allocator.destroy(ring);
    initInPlace(ring);

    var i: u32 = 0;
    while (i < limits.MAX_DECALS) : (i += 1) push(ring, makeDecal(@floatFromInt(i)));
    try testing.expectEqual(@as(u32, limits.MAX_DECALS), ring.count);
    try testing.expectEqual(@as(u32, 0), ring.head);

    // One more push: count stays put, head wraps to 1, oldest entry
    // (the one we pushed at i=0) gets overwritten.
    push(ring, makeDecal(9999));
    try testing.expectEqual(@as(u32, limits.MAX_DECALS), ring.count);
    try testing.expectEqual(@as(u32, 1), ring.head);
}

test "copyLive: returns oldest-first order on a partially-filled ring" {
    const ring = try testing.allocator.create(DecalRing);
    defer testing.allocator.destroy(ring);
    initInPlace(ring);

    push(ring, makeDecal(1.0));
    push(ring, makeDecal(2.0));
    push(ring, makeDecal(3.0));

    var out: [8]snapshot.DecalSnapshot = undefined;
    const n = copyLive(ring, out[0..]);
    try testing.expectEqual(@as(u32, 3), n);
    try testing.expectEqual(@as(u32, 1), out[0].tick_spawned);
    try testing.expectEqual(@as(u32, 2), out[1].tick_spawned);
    try testing.expectEqual(@as(u32, 3), out[2].tick_spawned);
}

test "copyLive: oldest-first order survives the wraparound" {
    const ring = try testing.allocator.create(DecalRing);
    defer testing.allocator.destroy(ring);
    initInPlace(ring);

    // Fill the ring + 3 extra pushes so head = 3, count = MAX_DECALS,
    // oldest live entry is at index 3 (tick_spawned = 3), newest at
    // index 2 (tick_spawned = MAX_DECALS + 2).
    var i: u32 = 0;
    while (i < limits.MAX_DECALS + 3) : (i += 1) push(ring, makeDecal(@floatFromInt(i)));

    var out: [limits.MAX_DECALS]snapshot.DecalSnapshot = undefined;
    const n = copyLive(ring, out[0..]);
    try testing.expectEqual(@as(u32, limits.MAX_DECALS), n);
    // Oldest live entry was pushed at i = 3 (because i=0/1/2 were
    // overwritten by the wraparound).
    try testing.expectEqual(@as(u32, 3), out[0].tick_spawned);
    // Newest at the back.
    try testing.expectEqual(@as(u32, limits.MAX_DECALS + 2), out[limits.MAX_DECALS - 1].tick_spawned);
}

test "copyLive: out buffer smaller than count truncates to oldest-N" {
    const ring = try testing.allocator.create(DecalRing);
    defer testing.allocator.destroy(ring);
    initInPlace(ring);

    push(ring, makeDecal(1.0));
    push(ring, makeDecal(2.0));
    push(ring, makeDecal(3.0));
    push(ring, makeDecal(4.0));

    var out: [2]snapshot.DecalSnapshot = undefined;
    const n = copyLive(ring, out[0..]);
    try testing.expectEqual(@as(u32, 2), n);
    // Oldest two: 1 and 2.
    try testing.expectEqual(@as(u32, 1), out[0].tick_spawned);
    try testing.expectEqual(@as(u32, 2), out[1].tick_spawned);
}

test "clear: resets count + head without touching decals storage" {
    const ring = try testing.allocator.create(DecalRing);
    defer testing.allocator.destroy(ring);
    initInPlace(ring);
    push(ring, makeDecal(7.0));
    push(ring, makeDecal(8.0));
    clear(ring);
    try testing.expectEqual(@as(u32, 0), ring.count);
    try testing.expectEqual(@as(u32, 0), ring.head);
}
