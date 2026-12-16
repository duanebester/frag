//! v1 box-arena map (PLAN.md §7).
//!
//! A 64×64×8 m enclosed arena built from six axis-aligned brushes
//! (floor, ceiling, four walls), with two opposing spawn points and
//! a fixed sun direction. Every byte of vertex/index data is
//! `comptime`-baked into `.rodata`; the runtime cost of "loading"
//! the map is zero.
//!
//! Coordinate convention
//! ---------------------
//!   * X: right (-32 .. +32 m)
//!   * Y: depth (-32 .. +32 m)
//!   * Z: up    (0 .. +8 m)
//! Spawns sit 1 m above the floor, on opposite sides of the arena.
//!
//! Brushes are 0.5 m thick — thin enough that the player can shoot
//! tracers into the wall without burying them inside, thick enough
//! that the BVH never collapses opposing wall faces into a single
//! degenerate slab.
//!
//! Sun direction
//! -------------
//! Roughly north-east overhead, pointing down-and-toward the world.
//! The lit shader does `lambert = max(dot(normal, -sun_dir), 0)`,
//! so this gives a left-leaning back-light on north-facing walls
//! and a near-vertical lighting on the floor.
//!
//! Brush thickness rationale (CLAUDE rule 7 — back-of-envelope):
//! at 60 fps with the player moving at 7 m/s, a single frame's
//! worth of motion is 117 mm. A 50 mm wall would let the player
//! tunnel through under packet loss; 500 mm gives 4× safety margin
//! without changing the visible footprint.

const std = @import("std");
const assert = std.debug.assert;

const map_bake = @import("../geom/bake.zig");
const math = @import("../core/math.zig");

// =============================================================================
// Arena dimensions — internal to this file's brush construction only.
//
// `ARENA_HALF` used to be `pub` so spawn/patrol/camera code elsewhere
// could read it directly. docs/MILESTONE_MAPS.md §6.1 retired that:
// a single scalar silently assumes a square arena centred at the
// origin, which breaks for any non-square or off-centre map. External
// consumers now read `maps.active.bounds_min`/`.bounds_max` (computed
// by `bake()` from the actual brush geometry) via `maps/maps.zig`
// instead — see `ai/bot.zig` for the migration. This constant stays
// private: it's just this file's own convenience for laying out six
// symmetric brushes.
// =============================================================================

/// Half-extent of the arena along X and Y (full extent = 64 m).
const ARENA_HALF: f32 = 32.0;

/// Total height of the arena (floor at z=0, ceiling at z=8).
const ARENA_HEIGHT: f32 = 8.0;

/// Wall / floor / ceiling thickness in metres.
const WALL_THICK: f32 = 0.5;

// =============================================================================
// Description + comptime bake
// =============================================================================

/// The box arena as data (docs/MILESTONE_MAPS.md §7 step 4). The engine
/// bakes this at init through `map_bake.bake`, the same path every
/// future producer uses; `map` below is its comptime twin.
pub const desc: map_bake.MapDesc = .{
    .brushes = &.{
        // Floor, ceiling, then the four walls (-X, +X, -Y, +Y).
        .{ .box = .{ .min = math.Vec3.init(-ARENA_HALF, -ARENA_HALF, -WALL_THICK), .max = math.Vec3.init(ARENA_HALF, ARENA_HALF, 0) } },
        .{ .box = .{ .min = math.Vec3.init(-ARENA_HALF, -ARENA_HALF, ARENA_HEIGHT), .max = math.Vec3.init(ARENA_HALF, ARENA_HALF, ARENA_HEIGHT + WALL_THICK) } },
        .{ .box = .{ .min = math.Vec3.init(-ARENA_HALF - WALL_THICK, -ARENA_HALF, 0), .max = math.Vec3.init(-ARENA_HALF, ARENA_HALF, ARENA_HEIGHT) } },
        .{ .box = .{ .min = math.Vec3.init(ARENA_HALF, -ARENA_HALF, 0), .max = math.Vec3.init(ARENA_HALF + WALL_THICK, ARENA_HALF, ARENA_HEIGHT) } },
        .{ .box = .{ .min = math.Vec3.init(-ARENA_HALF, -ARENA_HALF - WALL_THICK, 0), .max = math.Vec3.init(ARENA_HALF, -ARENA_HALF, ARENA_HEIGHT) } },
        .{ .box = .{ .min = math.Vec3.init(-ARENA_HALF, ARENA_HALF, 0), .max = math.Vec3.init(ARENA_HALF, ARENA_HALF + WALL_THICK, ARENA_HEIGHT) } },
    },
    .spawns = &.{
        math.Vec3.init(-10, 0, 1),
        math.Vec3.init(10, 0, 1),
    },
    .sun_dir = math.Vec3.init(0.3, 0.4, -0.866),
    // Three lanes across X: one per spawn side plus the middle. These
    // are the names bot orders will use ("hold mid").
    .zones = &.{
        .{ .name = "west", .bounds_min = math.Vec3.init(-ARENA_HALF, -ARENA_HALF, 0), .bounds_max = math.Vec3.init(-ZONE_MID_HALF, ARENA_HALF, ARENA_HEIGHT) },
        .{ .name = "mid", .bounds_min = math.Vec3.init(-ZONE_MID_HALF, -ARENA_HALF, 0), .bounds_max = math.Vec3.init(ZONE_MID_HALF, ARENA_HALF, ARENA_HEIGHT) },
        .{ .name = "east", .bounds_min = math.Vec3.init(ZONE_MID_HALF, -ARENA_HALF, 0), .bounds_max = math.Vec3.init(ARENA_HALF, ARENA_HALF, ARENA_HEIGHT) },
    },
};

/// Half-width of the `mid` zone along X. The spawns sit at x = ±10, so
/// each spawn lands in its own side zone, not in `mid`.
const ZONE_MID_HALF: f32 = 8.0;

/// Comptime bake of `desc`: `.rodata` geometry for `maps.active` before
/// the engine's startup bake replaces it, and for unit tests.
pub const map = map_bake.comptimeBake(desc);

// =============================================================================
// Comptime sanity asserts
// =============================================================================

comptime {
    // 6 boxes × 24 verts/box = 144 verts.
    assert(map.vertices.len == 6 * 24);
    // 6 boxes × 36 indices/box = 216 indices.
    assert(map.indices.len == 6 * 36);
    // Two spawn points.
    assert(map.spawns.len == 2);
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "box_map: vertex / index / spawn counts match the brushwork" {
    try testing.expectEqual(@as(usize, 144), map.vertices.len);
    try testing.expectEqual(@as(usize, 216), map.indices.len);
    try testing.expectEqual(@as(usize, 2), map.spawns.len);
}

test "box_map: every spawn is inside the playable volume" {
    // The playable volume is `[-ARENA_HALF, +ARENA_HALF] x same x [0, ARENA_HEIGHT]`.
    // Spawns must be strictly inside on all axes — touching a wall
    // would mean the player's capsule starts intersecting it.
    for (map.spawns) |s| {
        try testing.expect(s.x() > -ARENA_HALF and s.x() < ARENA_HALF);
        try testing.expect(s.y() > -ARENA_HALF and s.y() < ARENA_HALF);
        try testing.expect(s.z() > 0 and s.z() < ARENA_HEIGHT);
    }
}

test "box_map: every index is in range for the merged vertex blob" {
    // Catches bake-time off-by-ones in the index-shift logic.
    for (map.indices) |idx| {
        try testing.expect(idx < map.vertices.len);
    }
}

test "box_map: sun_dir is a unit vector" {
    const len_sq = map.sun_dir.lengthSquared();
    // bake() asserts < 1e-3; this test re-verifies in case the
    // assertion is stripped under ReleaseFast.
    try testing.expect(@abs(len_sq - 1.0) < 1e-3);
}

test "box_map: the BVH builds without overflowing MAX_BVH_NODES" {
    const accel = @import("../core/bvh.zig");
    const bvh = try testing.allocator.create(accel.Bvh);
    defer testing.allocator.destroy(bvh);

    accel.initInPlace(bvh);
    accel.buildFromMesh(bvh, map.vertices, map.indices);

    // 72 tris → at most 2*72 - 1 = 143 nodes.
    try testing.expectEqual(@as(u32, 72), bvh.tri_count);
    try testing.expect(bvh.node_count > 0);
    try testing.expect(bvh.node_count < 144);

    // Sanity: shoot a ray straight up from a spawn — must hit the
    // ceiling, not miss into the void.
    const ray = math.Ray.init(map.spawns[0], math.Vec3.init(0, 0, 1));
    const hit = accel.traceRay(bvh, ray, 100.0);
    try testing.expect(hit.hit);
    // Spawn is at z=1, ceiling at z=8 → t ≈ 7.
    try testing.expect(@abs(hit.t - 7.0) < 1e-3);
}

test "box_map: AO bakes successfully and produces values in [0, 1]" {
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

test "box_map: the startup bake reproduces the comptime map byte-for-byte" {
    // The engine plays the startup bake of `desc`; tests and tools read the
    // comptime `map`. Boxes involve no trig, so the two must be identical,
    // and each spawn must sit in its own side zone, not in `mid`.
    const pool = try testing.allocator.create(map_bake.MapPool);
    defer testing.allocator.destroy(pool);
    const baked = try map_bake.bake(pool, &desc);

    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(map.vertices), std.mem.sliceAsBytes(baked.vertices));
    try testing.expectEqualSlices(u32, map.indices, baked.indices);
    try testing.expectEqual(@as(usize, 3), baked.zones.len);
    try testing.expectEqualStrings("mid", baked.zones[1].name);
    try testing.expect(baked.spawns[0].x() < baked.zones[1].bounds_min.x());
    try testing.expect(baked.spawns[1].x() > baked.zones[1].bounds_max.x());
}
