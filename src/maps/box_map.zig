//! v1 box-arena map — Phase 5 (PLAN.md §7).
//!
//! A 64×64×8 m enclosed arena built from six axis-aligned brushes
//! (floor, ceiling, four walls), with two opposing spawn points and
//! a fixed sun direction. Every byte of vertex/index/plane data is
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
//! Phase 6's shader does `lambert = max(dot(normal, -sun_dir), 0)`,
//! so this gives a left-leaning back-light on north-facing walls
//! and a near-vertical lighting on the floor.
//!
//! Brush thickness rationale (CLAUDE rule 7 — back-of-envelope):
//! at 60 fps with the player moving at 7 m/s, a single frame's
//! worth of motion is 117 mm. A 50 mm wall would let the player
//! tunnel through under packet loss in Phase 8; 500 mm gives 4×
//! safety margin without changing the visible footprint.

const std = @import("std");
const assert = std.debug.assert;

const geom = @import("../geom/comptime.zig");
const math = @import("../core/math.zig");

// =============================================================================
// Constants — exposed so Phase 7's spawn / camera code can read
// them without re-deriving from the bake.
// =============================================================================

/// Half-extent of the arena along X and Y (full extent = 64 m).
pub const ARENA_HALF: f32 = 32.0;

/// Total height of the arena (floor at z=0, ceiling at z=8).
pub const ARENA_HEIGHT: f32 = 8.0;

/// Wall / floor / ceiling thickness in metres.
pub const WALL_THICK: f32 = 0.5;

// =============================================================================
// Comptime bake
// =============================================================================

/// The baked map. `map.vertices`, `map.indices`, `map.brush_planes`,
/// and `map.spawns` all live in `.rodata`. Phase 6's renderer reads
/// vertices/indices; Phase 5's BVH and AO build off vertices/indices
/// at init.
// `pub const` initialisers run at comptime by default in Zig 0.16,
// so the `comptime` keyword is redundant here — dropping it suppresses
// the "redundant comptime keyword" warning. The bake itself still
// runs entirely at comptime; this changes nothing about the output.
pub const map = geom.bake(.{
    .brushes = &.{
        // Floor — full footprint, 0.5 m thick, top surface at z = 0.
        geom.box(
            math.Vec3.init(-ARENA_HALF, -ARENA_HALF, -WALL_THICK),
            math.Vec3.init(ARENA_HALF, ARENA_HALF, 0),
        ),
        // Ceiling — full footprint, 0.5 m thick, bottom surface at z = 8.
        geom.box(
            math.Vec3.init(-ARENA_HALF, -ARENA_HALF, ARENA_HEIGHT),
            math.Vec3.init(ARENA_HALF, ARENA_HALF, ARENA_HEIGHT + WALL_THICK),
        ),
        // -X wall — between floor and ceiling, inside surface at x = -32.
        geom.box(
            math.Vec3.init(-ARENA_HALF - WALL_THICK, -ARENA_HALF, 0),
            math.Vec3.init(-ARENA_HALF, ARENA_HALF, ARENA_HEIGHT),
        ),
        // +X wall — inside surface at x = +32.
        geom.box(
            math.Vec3.init(ARENA_HALF, -ARENA_HALF, 0),
            math.Vec3.init(ARENA_HALF + WALL_THICK, ARENA_HALF, ARENA_HEIGHT),
        ),
        // -Y wall — inside surface at y = -32. Slightly inset in X so the
        // four walls don't double-cover the corner columns (the floor and
        // ceiling already span the full -X..+X range).
        geom.box(
            math.Vec3.init(-ARENA_HALF, -ARENA_HALF - WALL_THICK, 0),
            math.Vec3.init(ARENA_HALF, -ARENA_HALF, ARENA_HEIGHT),
        ),
        // +Y wall — inside surface at y = +32.
        geom.box(
            math.Vec3.init(-ARENA_HALF, ARENA_HALF, 0),
            math.Vec3.init(ARENA_HALF, ARENA_HALF + WALL_THICK, ARENA_HEIGHT),
        ),
    },
    .spawns = &.{
        // Two CS-class opposing spawns, 20 m apart along X. 1 m above
        // the floor — enough headroom that the player capsule (Phase 7
        // = 1.8 m tall, 0.4 m radius) never starts intersecting the
        // floor brush.
        math.Vec3.init(-10, 0, 1),
        math.Vec3.init(10, 0, 1),
    },
    // Sun direction: down-and-slightly-forward, normalised.
    // (0.3, 0.4, -0.866) where 0.866 = sqrt(3)/2. Length-checks:
    //   0.3² + 0.4² + 0.866² = 0.09 + 0.16 + 0.749956 ≈ 0.999956
    // → comptime assert in `bake()` accepts it (tolerance 1e-3).
    .sun_dir = math.Vec3.init(0.3, 0.4, -0.866),
});

// =============================================================================
// Comptime sanity asserts
// =============================================================================

comptime {
    // 6 boxes × 24 verts/box = 144 verts.
    assert(map.vertices.len == 6 * 24);
    // 6 boxes × 36 indices/box = 216 indices.
    assert(map.indices.len == 6 * 36);
    // 6 boxes × 6 planes/box = 36 planes.
    assert(map.brush_planes.len == 6 * 6);
    // Two spawn points.
    assert(map.spawns.len == 2);
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "box_map: vertex / index / plane / spawn counts match the brushwork" {
    try testing.expectEqual(@as(usize, 144), map.vertices.len);
    try testing.expectEqual(@as(usize, 216), map.indices.len);
    try testing.expectEqual(@as(usize, 36), map.brush_planes.len);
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
    const bvh_mod = @import("../core/bvh.zig");
    const bvh = try testing.allocator.create(bvh_mod.Bvh);
    defer testing.allocator.destroy(bvh);

    bvh_mod.initInPlace(bvh);
    bvh_mod.buildFromMesh(bvh, map.vertices, map.indices);

    // 72 tris → at most 2*72 - 1 = 143 nodes.
    try testing.expectEqual(@as(u32, 72), bvh.tri_count);
    try testing.expect(bvh.node_count > 0);
    try testing.expect(bvh.node_count < 144);

    // Sanity: shoot a ray straight up from a spawn — must hit the
    // ceiling, not miss into the void.
    const ray = math.Ray.init(map.spawns[0], math.Vec3.init(0, 0, 1));
    const hit = bvh_mod.traceRay(bvh, ray, 100.0);
    try testing.expect(hit.hit);
    // Spawn is at z=1, ceiling at z=8 → t ≈ 7.
    try testing.expect(@abs(hit.t - 7.0) < 1e-3);
}

test "box_map: AO bakes successfully and produces values in [0, 1]" {
    const bvh_mod = @import("../core/bvh.zig");
    const ao_mod = @import("../geom/ao.zig");

    const bvh = try testing.allocator.create(bvh_mod.Bvh);
    defer testing.allocator.destroy(bvh);
    bvh_mod.initInPlace(bvh);
    bvh_mod.buildFromMesh(bvh, map.vertices, map.indices);

    const ao = try testing.allocator.create(ao_mod.AoPool);
    defer testing.allocator.destroy(ao);
    ao_mod.initInPlace(ao);
    ao_mod.bakeFromMesh(ao, bvh, map.vertices);

    try testing.expectEqual(@as(u32, 144), ao.count);
    for (ao.slice()) |v| {
        try testing.expect(v >= 0.0);
        try testing.expect(v <= 1.0);
    }
}
