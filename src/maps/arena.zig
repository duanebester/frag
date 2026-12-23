//! The first competitive arena. Players no longer see it: Skyline replaced
//! it. It stays because unit tests run on it, and because the scoring test
//! (`bench/broken_maps.zig`) breaks it on purpose in eight ways.
//!
//! Top-down (x east, y north), 64 m × 48 m, mirror-symmetric across
//! x = 0 so neither team gets a better side:
//!
//!     y=+24 ┌──────────────────────────────────────────────┐
//!           │            ┌──── catwalk (z 2.5) ────┐        │
//!           │            │                         │        │
//!     y=+16 │        ramp└┐                       ┌┘ramp    │
//!           │  ██     ↑ramp                  ramp↑     ██   │
//!     y=+8  │  ██        ▪▪                 ▪▪         ██   │
//!       W   │  ██ spawn      ▪▪    (O)    ▪▪     spawn ██   │  E
//!     y=-8  │  ██                                      ██   │
//!           │        ( )       ▬▬▬▬▬▬▬▬        ( )          │
//!     y=-24 └──────────────────────────────────────────────┘
//!
//! * Spawn walls (2.2 m, taller than a standing player) hide each
//!   spawn from the other side; players leave around their ends.
//! * The mid pillar breaks the spawn-to-spawn sightline; four
//!   waist-high boxes give mid cover you can shoot over.
//! * The catwalk is a raised block reached by two ramps, giving the
//!   map height. Ramps rise 2.5 m over 8 m (17°), well under the 45°
//!   walkable limit in `core/capsule.zig`.
//! * The south lane has two floor-to-ceiling pillars and a low wall.
//!
//! Zones name the areas bot orders will use. Spawns alternate
//! west/east so `peerSpawnForSlot`'s round-robin alternates teams.

const std = @import("std");
const assert = std.debug.assert;

const map_bake = @import("../geom/bake.zig");
const math = @import("../core/math.zig");

const HALF_X: f32 = 32.0;
const HALF_Y: f32 = 24.0;
const HEIGHT: f32 = 8.0;
const WALL_THICK: f32 = 0.5;
/// Waist-high: below the 1.6 m eye height, so you can shoot over it.
const LOW_COVER: f32 = 1.2;
/// Taller than the 1.8 m player, so it hides a standing body.
const SPAWN_WALL: f32 = 2.2;
const CATWALK_Z: f32 = 2.5;
/// Angle off the +x axis for a west spawn looking past its wall end:
/// from (-28, ±6) toward (-23, ±9.5), atan2(3.5, 5).
const SPAWN_EXIT_YAW: f32 = 0.61;

fn v(x: f32, y: f32, z: f32) math.Vec3 {
    return math.Vec3.init(x, y, z);
}

fn box(min: math.Vec3, max: math.Vec3) map_bake.BrushDesc {
    return .{ .box = .{ .min = min, .max = max } };
}

fn pillar(x: f32, y: f32, radius: f32, height: f32) map_bake.BrushDesc {
    return .{ .cylinder = .{ .center = v(x, y, 0), .radius = radius, .height = height, .segments = 16 } };
}

pub const desc: map_bake.MapDesc = .{
    .brushes = &.{
        // Shell: floor, ceiling, west, east, south, north walls.
        box(v(-HALF_X, -HALF_Y, -WALL_THICK), v(HALF_X, HALF_Y, 0)),
        box(v(-HALF_X, -HALF_Y, HEIGHT), v(HALF_X, HALF_Y, HEIGHT + WALL_THICK)),
        box(v(-HALF_X - WALL_THICK, -HALF_Y, 0), v(-HALF_X, HALF_Y, HEIGHT)),
        box(v(HALF_X, -HALF_Y, 0), v(HALF_X + WALL_THICK, HALF_Y, HEIGHT)),
        box(v(-HALF_X, -HALF_Y - WALL_THICK, 0), v(HALF_X, -HALF_Y, HEIGHT)),
        box(v(-HALF_X, HALF_Y, 0), v(HALF_X, HALF_Y + WALL_THICK, HEIGHT)),

        // Spawn walls.
        // Team-colored, so a glance says which side you are on.
        .{ .box = .{ .min = v(-24, -8, 0), .max = v(-22, 8, SPAWN_WALL), .material = .west } },
        .{ .box = .{ .min = v(22, -8, 0), .max = v(24, 8, SPAWN_WALL), .material = .east } },

        // Mid: pillar plus four waist-high boxes.
        pillar(0, 0, 1.5, HEIGHT),
        // Mid cover takes the color of its half, so "blue box" and
        // "red box" are callouts and a glance says which side you are on.
        .{ .box = .{ .min = v(-8, 2, 0), .max = v(-6, 6, LOW_COVER), .material = .west } },
        .{ .box = .{ .min = v(6, 2, 0), .max = v(8, 6, LOW_COVER), .material = .east } },
        .{ .box = .{ .min = v(-8, -6, 0), .max = v(-6, -2, LOW_COVER), .material = .west } },
        .{ .box = .{ .min = v(6, -6, 0), .max = v(8, -2, LOW_COVER), .material = .east } },

        // Catwalk block and its two ramps, rising north onto its south edge.
        // Yellow marks the way up; every ramp gets yellow arrows.
        .{ .box = .{ .min = v(-12, 16, 0), .max = v(12, 20, CATWALK_Z), .material = .runner } },
        .{ .wedge = .{ .min = v(-12, 8, 0), .max = v(-8, 16, CATWALK_Z), .rising_axis = .y } },
        .{ .wedge = .{ .min = v(8, 8, 0), .max = v(12, 16, CATWALK_Z), .rising_axis = .y } },

        // South lane: two pillars and a low wall.
        pillar(-10, -14, 1.0, HEIGHT),
        pillar(10, -14, 1.0, HEIGHT),
        box(v(-4, -15, 0), v(4, -14, LOW_COVER)),
    },
    .spawns = &.{
        v(-28, -6, 1),
        v(28, -6, 1),
        v(-28, 6, 1),
        v(28, 6, 1),
    },
    // Each spawn faces diagonally past the end of its spawn wall toward
    // the nearer exit and the middle, not into the wall 4 m ahead.
    // Mirror pairs: x mirroring maps yaw θ to π - θ.
    .spawn_yaws = &.{ -SPAWN_EXIT_YAW, -(std.math.pi - SPAWN_EXIT_YAW), SPAWN_EXIT_YAW, std.math.pi - SPAWN_EXIT_YAW },
    .sun_dir = math.Vec3.init(0.3, 0.4, -0.866),
    .zones = &.{
        .{ .name = "west_spawn", .bounds_min = v(-HALF_X, -HALF_Y, 0), .bounds_max = v(-20, HALF_Y, HEIGHT) },
        .{ .name = "east_spawn", .bounds_min = v(20, -HALF_Y, 0), .bounds_max = v(HALF_X, HALF_Y, HEIGHT) },
        .{ .name = "mid", .bounds_min = v(-10, -8, 0), .bounds_max = v(10, 8, HEIGHT) },
        .{ .name = "catwalk", .bounds_min = v(-12, 8, 0), .bounds_max = v(12, HALF_Y, HEIGHT) },
        .{ .name = "south", .bounds_min = v(-20, -HALF_Y, 0), .bounds_max = v(20, -8, HEIGHT) },
    },
};

/// Comptime twin of `desc` for tests and the pre-init `maps.active`.
pub const map = map_bake.comptimeBake(desc);

comptime {
    // Fairness by construction: an even spawn count, alternating sides.
    assert(desc.spawns.len % 2 == 0);
    assert(desc.spawns[0].x() == -desc.spawns[1].x());
}

// =============================================================================
// Tests
// =============================================================================
//
// These exercise the map against the real collision code: they build
// the BVH from the baked mesh and run the same player movement and
// line-of-sight rays the game uses.

const testing = std.testing;
const accel = @import("../core/bvh.zig");
const capsule = @import("../core/capsule.zig");
const figure = @import("../geom/figure.zig");

fn arenaBvh() !*accel.Bvh {
    const bvh = try testing.allocator.create(accel.Bvh);
    accel.initInPlace(bvh);
    accel.buildFromMesh(bvh, map.vertices, map.indices);
    return bvh;
}

test "arena: the startup bake matches the comptime map" {
    const pool = try testing.allocator.create(map_bake.MapPool);
    defer testing.allocator.destroy(pool);
    const baked = try map_bake.bake(pool, &desc);
    try testing.expectEqual(map.vertices.len, baked.vertices.len);
    try testing.expectEqualSlices(u32, map.indices, baked.indices);
    try testing.expectEqual(@as(usize, 5), baked.zones.len);
}

test "arena: is mirror-symmetric across x = 0" {
    // Goal: neither team gets a better side. Method: every brush has a
    // mirror twin (same extent in y and z, negated x), or is its own
    // mirror. A one-sided edit breaks this.
    for (desc.brushes) |brush| {
        var found = false;
        for (desc.brushes) |other| {
            if (mirrors(brush, other)) found = true;
        }
        try testing.expect(found);
    }
}

fn mirrors(a: map_bake.BrushDesc, b: map_bake.BrushDesc) bool {
    switch (a) {
        .box => |p| switch (b) {
            .box => |q| return p.min.x() == -q.max.x() and p.max.x() == -q.min.x() and
                p.min.y() == q.min.y() and p.max.y() == q.max.y() and p.max.z() == q.max.z(),
            else => return false,
        },
        .wedge => |p| switch (b) {
            .wedge => |q| return p.min.x() == -q.max.x() and p.min.y() == q.min.y() and
                p.rising_axis == .y and q.rising_axis == .y,
            else => return false,
        },
        .cylinder => |p| switch (b) {
            .cylinder => |q| return p.center.x() == -q.center.x() and
                p.center.y() == q.center.y() and p.radius == q.radius,
            else => return false,
        },
        // The arena has none: arches bake at startup only.
        .arch, .carved => return false,
    }
}

test "arena: no spawn can see an enemy spawn" {
    // A standing player's eye (1.6 m) at each west spawn must not see
    // the eye or the chest of any east spawn, so nobody is shot on spawn.
    const bvh = try arenaBvh();
    defer testing.allocator.destroy(bvh);
    for (desc.spawns) |west| {
        if (west.x() > 0) continue;
        for (desc.spawns) |east| {
            if (east.x() < 0) continue;
            for ([_]f32{ 1.6, 1.0 }) |target_z| {
                const from = v(west.x(), west.y(), 1.6);
                const to = v(east.x(), east.y(), target_z);
                const delta = to.sub(from);
                const dist = delta.length();
                const hit = accel.traceRay(bvh, math.Ray.init(from, delta.scale(1.0 / dist)), dist);
                try testing.expect(hit.hit);
            }
        }
    }
}

test "arena: a player can walk up a ramp onto the catwalk" {
    // Drives the real capsule sweep: start at the foot of the west ramp,
    // push north each tick with gravity, and expect to end standing on
    // the catwalk top (z = 2.5 plus the capsule's half height).
    const bvh = try arenaBvh();
    defer testing.allocator.destroy(bvh);
    var position = v(-10, 6, 0.9);
    var vertical_speed: f32 = 0;
    const dt: f32 = 1.0 / 128.0;
    var tick: u32 = 0;
    // Stop mid-catwalk (y = 18), before walking off its north edge.
    while (tick < 128 * 4 and position.y() < 18.0) : (tick += 1) {
        vertical_speed -= 18.0 * dt;
        const motion = v(0, 6.0 * dt, vertical_speed * dt);
        const result = capsule.moveAndSlide(position, motion, figure.PLAYER_HEIGHT, figure.PLAYER_RADIUS, bvh);
        position = result.position;
        if (result.on_ground and vertical_speed < 0) vertical_speed = 0;
    }
    try testing.expect(position.y() > 17.0);
    try testing.expect(position.z() > CATWALK_Z + 0.8);
}

test "arena: every spawn looks at open space, not into its wall" {
    // A player spawning face-first into a wall sees one flat colour and
    // has to turn before doing anything. From each spawn's eye, along
    // its facing, the first surface must be farther than the spawn
    // wall (4 m away).
    const bvh = try arenaBvh();
    defer testing.allocator.destroy(bvh);
    for (desc.spawns, desc.spawn_yaws) |spawn, yaw| {
        const eye = v(spawn.x(), spawn.y(), 1.6);
        const facing = v(std.math.cos(yaw), std.math.sin(yaw), 0);
        const hit = accel.traceRay(bvh, math.Ray.init(eye, facing), 100);
        try testing.expect(!hit.hit or hit.t > 10.0);
    }
}
