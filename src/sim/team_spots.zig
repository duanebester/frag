//! Where on a map there is room to stand, and where each team starts.

const std = @import("std");
const assert = std.debug.assert;

const accel = @import("../core/bvh.zig");
const figure = @import("../geom/figure.zig");
const geom = @import("../geom/comptime.zig");
const limits = @import("../limits.zig");
const maps = @import("../maps/maps.zig");
const math = @import("../core/math.zig");
const peers = @import("peer_players.zig");
const teams = @import("teams.zig");

/// Clearance used by `hasStandingRoom`, beyond the player capsule.
const STANDING_CLEARANCE_M: f32 = 0.3;

/// True when a player could stand at `spawn`, on the floor
/// `figure.SPAWN_ABOVE_FLOOR_M` below it: that floor is there, nothing
/// solid above it within a player's height (an upward ray from just
/// above the floor), and nothing within capsule radius plus
/// clearance at waist height (four horizontal rays). Rays are
/// two-sided, so a point inside a brush hits that brush from inside
/// and is rejected. Points on raised surfaces (the catwalk) also fail,
/// which only means bots never *target* them; they can still walk up.
///
/// Control plane, called a handful of times per waypoint pick — five
/// short BVH rays, a few microseconds.
pub fn hasStandingRoom(bvh: *const accel.Bvh, spawn: math.Vec3) bool {
    assert(spawn.isFinite());
    assert(bvh.tri_count > 0);
    const waist = figure.standingAt(spawn);
    // Beside a raised spawn there may be nothing to stand on.
    const floor_below = accel.traceRay(bvh, math.Ray.init(waist, math.Vec3.z_axis.neg()), figure.PLAYER_HEIGHT * 0.5 + 0.1);
    if (!floor_below.hit) return false;

    // One long upward ray answers two questions. Its first hit must be
    // above head height, and must face *down* (toward the ray). A hit
    // facing up means the ray started inside a solid and is leaving
    // through its top: a point inside a pillar or block wider than the
    // side rays below. Brush normals all point outward, so this is exact.
    const floor_point = spawn.add(math.Vec3.init(0, 0, 0.05 - figure.SPAWN_ABOVE_FLOOR_M));
    const up_length = maps.active.bounds_max.z() + 1.0;
    const up_hit = accel.traceRay(bvh, math.Ray.init(floor_point, math.Vec3.z_axis), up_length);
    if (up_hit.hit) {
        if (up_hit.t < figure.PLAYER_HEIGHT + STANDING_CLEARANCE_M) return false;
        if (faceNormal(up_hit.tri_id).z() > 0) return false;
    }

    // Four long horizontal rays at waist height, with the same facing
    // test: a wall within capsule reach rejects, and a first hit facing
    // away from the point means the point is inside that solid. The
    // upward test alone misses solids whose top is coplanar with the
    // ceiling (floor-to-ceiling pillars), so both are needed.
    const side_length = figure.PLAYER_RADIUS + STANDING_CLEARANCE_M;
    const map_span = maps.active.bounds_max.sub(maps.active.bounds_min).length();
    const directions = [_]math.Vec3{
        math.Vec3.init(1, 0, 0), math.Vec3.init(-1, 0, 0),
        math.Vec3.init(0, 1, 0), math.Vec3.init(0, -1, 0),
    };
    for (directions) |direction| {
        const hit = accel.traceRay(bvh, math.Ray.init(waist, direction), map_span);
        if (!hit.hit) continue;
        if (hit.t < side_length) return false;
        if (faceNormal(hit.tri_id).dot(direction) > 0) return false;
    }
    return true;
}

/// Sideways gap between teammates at the start.
pub const TEAM_GAP_M: f32 = 1.6;

/// Fill in where each side spawns: the map's own spawns, then places in
/// line beside them, nearest first. `maps.active` must alternate its
/// spawns west and east.
pub fn findTeamSpots(table: *teams.Teams, bvh: *const accel.Bvh) void {
    const count: u32 = @intCast(maps.active.spawns.len);
    assert(count >= 2);
    assert(count % 2 == 0);
    for (0..limits.MAX_TEAM_SPOTS) |ring| {
        // 0, 1, -1, 2, -2 and so on.
        const steps: f32 = @floatFromInt((ring + 1) / 2);
        const offset = TEAM_GAP_M * if (ring % 2 == 1) steps else -steps;
        for (0..count) |index| {
            const spawn = peers.peerSpawnForSlot(@intCast(index));
            const beside = math.Vec3.init(-@sin(spawn.yaw), @cos(spawn.yaw), 0).scale(offset);
            const position = spawn.position.add(beside);
            if (ring > 0) {
                if (!hasStandingRoom(bvh, position)) continue;
                // Not on the far side of a wall.
                const way = beside.normalize();
                const waist = figure.standingAt(spawn.position);
                if (accel.traceRay(bvh, math.Ray.init(waist, way), @abs(offset)).hit) continue;
            }
            table.addSpot(if (index % 2 == 0) .west else .east, .{ .position = position, .yaw = spawn.yaw });
        }
    }
    assert(table.spot_counts[0] > 0);
    assert(table.spot_counts[1] > 0);
}

/// Outward normal of baked triangle `tri_id` in `maps.active`. Brushes
/// emit flat per-face normals, so the first vertex's normal is the
/// face's (cylinder sides are radial, still outward).
fn faceNormal(tri_id: u32) math.Vec3 {
    const first_index = tri_id * 3;
    assert(first_index + 2 < maps.active.indices.len); // BVH built from `maps.active`.
    const normal = maps.active.vertices[maps.active.indices[first_index]].normal;
    assert(std.math.isFinite(normal.x()));
    return normal;
}

const testing = std.testing;

/// Build an empty BVH for tests that don't need wall occlusion.
/// Sweep / ray APIs short-circuit on `tri_count == 0`.
/// BVH of `maps.active` (the default arena), for tests whose sampling
/// must respect real cover.
fn activeMapBvhForTest() !*accel.Bvh {
    const bvh = try testing.allocator.create(accel.Bvh);
    geom.buildTree(bvh, maps.active);
    return bvh;
}

test "hasStandingRoom: rejects points inside or against arena geometry" {
    // Known points on the default arena. The pillar case is the one a
    // short-ray check gets wrong: it is wider than capsule reach and its
    // top is coplanar with the ceiling.
    const bvh = try activeMapBvhForTest();
    defer testing.allocator.destroy(bvh);
    try testing.expect(!hasStandingRoom(bvh, math.Vec3.init(0, 0, 1))); // inside the mid pillar
    try testing.expect(!hasStandingRoom(bvh, math.Vec3.init(-7, 4, 1))); // inside a mid cover box
    try testing.expect(!hasStandingRoom(bvh, math.Vec3.init(0, 18, 1))); // inside the catwalk block
    try testing.expect(!hasStandingRoom(bvh, math.Vec3.init(-31.8, 0, 1))); // touching the west wall
    try testing.expect(hasStandingRoom(bvh, math.Vec3.init(15, 0, 1))); // open floor
    try testing.expect(hasStandingRoom(bvh, math.Vec3.init(0, 10, 1))); // between the ramps
    for (maps.active.spawns) |spawn| try testing.expect(hasStandingRoom(bvh, spawn));
}

test "findTeamSpots: a full team starts at its own end with room between" {
    const bvh = try activeMapBvhForTest();
    defer testing.allocator.destroy(bvh);
    var table: teams.Teams = undefined;
    table.initInPlace(.{ .first_slot = 0, .enemies = 4, .teammates = 3 });
    findTeamSpots(&table, bvh);
    for (0..table.sides.len) |index| {
        const spot = table.spotFor(@intCast(index), 0);
        const west = table.sides[index] == .west;
        try testing.expect(if (west) spot.position.x() < 0 else spot.position.x() > 0);
        try testing.expect(hasStandingRoom(bvh, spot.position));
    }
    for (0..4) |a| for (0..a) |b| {
        const gap = table.spotFor(@intCast(a), 0).position.sub(table.spotFor(@intCast(b), 0).position);
        try testing.expect(gap.length() > 2 * figure.PLAYER_RADIUS);
    };
}
