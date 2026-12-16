//! Frozen test fixture — the deliberately-stable arena the test suite
//! and bench harnesses target (docs/MILESTONE_MAPS.md §6.2).
//!
//! Why this exists, separately from `box_map.zig`
//! -----------------------------------------------
//! `core/capsule.zig`, `game/player.zig`, `sim/tick_test.zig`,
//! `net/net_test.zig`, `sim/weapons.zig`, `net/reconcile.zig`,
//! `ai/bot.zig`, and both bench harnesses (`bench/soak_peer.zig`,
//! `bot_soak.zig`) all build a fixture BVH from a known arena and
//! assert exact numbers against it (wall positions, spawn points,
//! triangle/node counts). Before this file existed, that fixture
//! *was* the shipping map (`box_map.zig`) — so changing production
//! geometry risked breaking grounding/wall/corner assertions across
//! the whole suite, and a generated map has no fixed dimensions to
//! assert against at all.
//!
//! This file is that fixture, decoupled from whatever the live map
//! is. It is intentionally a byte-for-byte copy of the v1 box arena's
//! geometry (same brushes, same spawns, same sun direction) so this
//! change is pure decoupling with no behavior change — but unlike
//! `box_map.zig`, **nothing about this file should ever change**
//! without auditing every assertion in every file listed above.
//! Production geometry (`box_map.zig`, and later a seeded generator)
//! is free to change; this file is not.
//!
//! Everything below mirrors `box_map.zig`'s rationale verbatim — see
//! that file for the comments this one intentionally repeats.

const std = @import("std");
const assert = std.debug.assert;

const geom = @import("../geom/comptime.zig");
const math = @import("../core/math.zig");

/// Half-extent of the fixture arena along X and Y (full extent = 64 m).
/// Test-only convenience constant — fixture geometry is frozen, so a
/// named scalar here carries none of `box_map.ARENA_HALF`'s risk (that
/// risk was a *production* map assuming square/centred; see
/// docs/MILESTONE_MAPS.md §2.4). Prefer `map.bounds_min`/`.bounds_max`
/// in new test code; this stays for tests migrated verbatim from
/// `box_map.zig`.
pub const ARENA_HALF: f32 = 32.0;

const ARENA_HEIGHT: f32 = 8.0;
const WALL_THICK: f32 = 0.5;

/// The frozen fixture map. `map.vertices`, `map.indices`, and
/// `map.spawns` all live in `.rodata`.
pub const map = geom.bake(.{
    .brushes = &.{
        geom.box(
            math.Vec3.init(-ARENA_HALF, -ARENA_HALF, -WALL_THICK),
            math.Vec3.init(ARENA_HALF, ARENA_HALF, 0),
        ),
        geom.box(
            math.Vec3.init(-ARENA_HALF, -ARENA_HALF, ARENA_HEIGHT),
            math.Vec3.init(ARENA_HALF, ARENA_HALF, ARENA_HEIGHT + WALL_THICK),
        ),
        geom.box(
            math.Vec3.init(-ARENA_HALF - WALL_THICK, -ARENA_HALF, 0),
            math.Vec3.init(-ARENA_HALF, ARENA_HALF, ARENA_HEIGHT),
        ),
        geom.box(
            math.Vec3.init(ARENA_HALF, -ARENA_HALF, 0),
            math.Vec3.init(ARENA_HALF + WALL_THICK, ARENA_HALF, ARENA_HEIGHT),
        ),
        geom.box(
            math.Vec3.init(-ARENA_HALF, -ARENA_HALF - WALL_THICK, 0),
            math.Vec3.init(ARENA_HALF, -ARENA_HALF, ARENA_HEIGHT),
        ),
        geom.box(
            math.Vec3.init(-ARENA_HALF, ARENA_HALF, 0),
            math.Vec3.init(ARENA_HALF, ARENA_HALF + WALL_THICK, ARENA_HEIGHT),
        ),
    },
    .spawns = &.{
        math.Vec3.init(-10, 0, 1),
        math.Vec3.init(10, 0, 1),
    },
    .sun_dir = math.Vec3.init(0.3, 0.4, -0.866),
});

comptime {
    assert(map.vertices.len == 6 * 24);
    assert(map.indices.len == 6 * 36);
    assert(map.spawns.len == 2);
}

const testing = std.testing;

test "test_arena: vertex / index / spawn counts match the brushwork" {
    try testing.expectEqual(@as(usize, 144), map.vertices.len);
    try testing.expectEqual(@as(usize, 216), map.indices.len);
    try testing.expectEqual(@as(usize, 2), map.spawns.len);
}

test "test_arena: every spawn is inside the playable volume" {
    for (map.spawns) |s| {
        try testing.expect(s.x() > -ARENA_HALF and s.x() < ARENA_HALF);
        try testing.expect(s.y() > -ARENA_HALF and s.y() < ARENA_HALF);
        try testing.expect(s.z() > 0 and s.z() < ARENA_HEIGHT);
    }
}

test "test_arena: every index is in range for the merged vertex blob" {
    for (map.indices) |idx| {
        try testing.expect(idx < map.vertices.len);
    }
}

test "test_arena: sun_dir is a unit vector" {
    const len_sq = map.sun_dir.lengthSquared();
    try testing.expect(@abs(len_sq - 1.0) < 1e-3);
}

test "test_arena: bounds_min/bounds_max match the walled-in footprint" {
    // Walls are WALL_THICK past the inner ARENA_HALF surface on X/Y;
    // floor/ceiling are WALL_THICK past [0, ARENA_HEIGHT] on Z.
    try testing.expectApproxEqAbs(-ARENA_HALF - WALL_THICK, map.bounds_min.x(), 1e-6);
    try testing.expectApproxEqAbs(-ARENA_HALF - WALL_THICK, map.bounds_min.y(), 1e-6);
    try testing.expectApproxEqAbs(-WALL_THICK, map.bounds_min.z(), 1e-6);
    try testing.expectApproxEqAbs(ARENA_HALF + WALL_THICK, map.bounds_max.x(), 1e-6);
    try testing.expectApproxEqAbs(ARENA_HALF + WALL_THICK, map.bounds_max.y(), 1e-6);
    try testing.expectApproxEqAbs(ARENA_HEIGHT + WALL_THICK, map.bounds_max.z(), 1e-6);
}

test "test_arena: the BVH builds without overflowing MAX_BVH_NODES" {
    const accel = @import("../core/bvh.zig");
    const bvh = try testing.allocator.create(accel.Bvh);
    defer testing.allocator.destroy(bvh);

    accel.initInPlace(bvh);
    accel.buildFromMesh(bvh, map.vertices, map.indices);

    try testing.expectEqual(@as(u32, 72), bvh.tri_count);
    try testing.expect(bvh.node_count > 0);
    try testing.expect(bvh.node_count < 144);

    const ray = math.Ray.init(map.spawns[0], math.Vec3.init(0, 0, 1));
    const hit = accel.traceRay(bvh, ray, 100.0);
    try testing.expect(hit.hit);
    try testing.expect(@abs(hit.t - 7.0) < 1e-3);
}

test "test_arena: AO bakes successfully and produces values in [0, 1]" {
    const accel = @import("../core/bvh.zig");
    const occlusion = @import("../geom/ao.zig");

    const bvh = try testing.allocator.create(accel.Bvh);
    defer testing.allocator.destroy(bvh);
    accel.initInPlace(bvh);
    accel.buildFromMesh(bvh, map.vertices, map.indices);

    const ao = try testing.allocator.create(occlusion.AoPool);
    defer testing.allocator.destroy(ao);
    occlusion.initInPlace(ao);
    occlusion.bakeFromMesh(ao, bvh, map.vertices);

    try testing.expectEqual(@as(u32, 144), ao.count);
    for (ao.slice()) |v| {
        try testing.expect(v >= 0.0);
        try testing.expect(v <= 1.0);
    }
}
