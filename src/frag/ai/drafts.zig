//! Generated maps that a player can really use.
//!
//! `maps/generate.zig` lays a map out from a seed and cannot tell whether
//! someone could jump off it. This module explores each layout with the
//! real movement code and takes the first one without a fault. The check
//! gives the same answer on every machine, so a seed names one map.

const std = @import("std");
const assert = std.debug.assert;

const accel = @import("../../core/bvh.zig");
const bake = @import("../../geom/bake.zig");
const clock = @import("../../platform/clock.zig");
const aerie = @import("../maps/aerie.zig");
const generate = @import("../maps/generate.zig");
const geom = @import("../../geom/comptime.zig");
const input_state = @import("../../game/input_state.zig");
const limits = @import("../../limits.zig");
const math = @import("../../core/math.zig");
const pathing = @import("routes.zig");
const pawn = @import("../../game/player.zig");

/// Why a layout was turned down.
pub const Fault = enum { rejected_by_bake, too_big, escape, sealed_spawn, trap, unreachable_zone, spawn_in_view, leap_too_far, leap_too_easy };

/// About 66 MiB of memory for checking layouts, to free afterwards.
pub const Checker = struct {
    pool: bake.MapPool,
    bvh: accel.Bvh,
    routes: pathing.Routes,

    /// The first fault found in `desc`, or null when it is sound.
    pub fn faultIn(self: *Checker, desc: *const bake.MapDesc) ?Fault {
        assert(desc.brushes.len > 0);
        assert(desc.spawns.len > 1);
        const map = bake.bake(&self.pool, desc) catch return .rejected_by_bake;
        geom.buildTree(&self.bvh, map);
        // Cheap, so it comes before exploring.
        if (spawnsInView(map, &self.bvh)) return .spawn_in_view;
        pathing.explore(&self.routes, map, &self.bvh, .{}) catch return .too_big;
        const report = &self.routes.report;
        if (report.escapes > 0) return .escape;
        if (report.sealed_spawns > 0) return .sealed_spawn;
        if (report.traps > 0) return .trap;
        if (report.zones_reached != pathing.allZones(map)) return .unreachable_zone;
        assert(report.sound(map));
        return null;
    }
};

/// Takeoffs that must work, in metres before the edge, and one that must
/// not: a gap that forgives everything is no reason to learn a jump.
const LEAP_EARLY_M = [_]f32{ 0.3, 0.8 };
const LEAP_TOO_EARLY_M: f32 = 2;
/// Only gaps this wide are meant to be hard. Shorter ones ask for height.
const LEAP_HARD_M: f32 = 2.9;

/// Try the jumps `draft` was built around. Call it right after `faultIn`,
/// which leaves the baked map behind.
pub fn leapFault(checker: *const Checker, draft: *const generate.Draft) ?Fault {
    assert(draft.leap_count > 0);
    assert(checker.bvh.tri_count > 0);
    for (draft.leaps[0..draft.leap_count]) |*leap| {
        for (LEAP_EARLY_M) |early| if (!lands(&checker.bvh, leap, early)) return .leap_too_far;
        if (leap.gap >= LEAP_HARD_M and lands(&checker.bvh, leap, LEAP_TOO_EARLY_M)) return .leap_too_easy;
    }
    return null;
}

/// Whether a runner who jumps `early` metres before the edge gets there.
fn lands(bvh: *const accel.Bvh, leap: *const generate.Leap, early: f32) bool {
    assert(@abs(leap.way.length() - 1) < 1e-3);
    assert(early >= 0);
    const half = pawn.PLAYER_HEIGHT * 0.5;
    var player: pawn.Player = undefined;
    pawn.initInPlace(&player, leap.edge, std.math.atan2(leap.way.y(), leap.way.x()));
    player.position = leap.edge.sub(leap.way.scale(early)).add(math.Vec3.init(0, 0, half));
    player.velocity = leap.way.scale(pawn.WALK_SPEED_M_S);
    var command = input_state.zero_command;
    command.move_forward = 1;
    command.jump = 1;
    for (0..2 * limits.SIM_HZ) |_| {
        pawn.update(&player, &command, 1.0 / @as(f32, limits.SIM_HZ), bvh);
        command.jump = 0;
        if (!player.on_ground) continue;
        // Someone may touch the far edge first and then slide up over it.
        const along = player.position.sub(leap.edge).dot(leap.way);
        if (along > leap.gap - pawn.PLAYER_RADIUS and @abs(player.position.z() - half - leap.edge.z() - leap.rise) < 0.05) return true;
    }
    return false;
}

/// Whether someone who just spawned can see an enemy spawn. Spawns
/// alternate between the sides.
fn spawnsInView(map: *const geom.BakedMap, bvh: *const accel.Bvh) bool {
    assert(map.spawns.len % 2 == 0);
    assert(bvh.tri_count > 0);
    const eye = math.Vec3.init(0, 0, pawn.EYE_HEIGHT_FROM_CENTER);
    for (map.spawns, 0..) |from, index| for (map.spawns, 0..) |to, other| {
        if (index % 2 != 0 or other % 2 == 0) continue;
        const way = to.sub(from);
        const distance = way.length();
        if (!accel.traceRay(bvh, math.Ray.init(from.add(eye), way.scale(1 / distance)), distance).hit) return true;
    };
    return false;
}

/// Fill `draft` with the first layout for `seed` that is sound and whose
/// jumps work.
pub fn settle(checker: *Checker, draft: *generate.Draft, seed: u64) error{NoSoundLayout}!void {
    comptime assert(limits.MAX_MAP_ATTEMPTS > 1);
    for (0..limits.MAX_MAP_ATTEMPTS) |attempt| {
        generate.build(draft, &generate.planFrom(seed, @intCast(attempt)));
        assert(draft.desc.look.outdoors());
        if (checker.faultIn(&draft.desc) == null and leapFault(checker, draft) == null) return;
    }
    return error.NoSoundLayout;
}

/// The map that `name` asks for: a number is a seed, and `random` draws a
/// new one. Null when it is neither. The map belongs to the caller and must
/// stay where it is; the process normally keeps it to the end.
pub fn fromName(gpa: std.mem.Allocator, name: []const u8) !?*const generate.Draft {
    assert(name.len > 0);
    const random = std.mem.eql(u8, name, "random");
    // Short enough to read out to a friend.
    const seed = if (random) clock.nowNanoseconds() / 1000 % 1_000_000 else std.fmt.parseInt(u64, name, 0) catch return null;
    const draft = try gpa.create(generate.Draft);
    errdefer gpa.destroy(draft);

    // Last in, first out, so that even an arena gets its memory back.
    const checker = try gpa.create(Checker);
    defer gpa.destroy(checker);
    try settle(checker, draft, seed);
    describe(&draft.plan);
    assert(draft.plan.seed == seed);
    return draft;
}

fn describe(plan: *const generate.Plan) void {
    assert(plan.half_x > plan.half_y);
    assert(plan.attempt < limits.MAX_MAP_ATTEMPTS);
    std.debug.print("map {d}: {s}, {s} and {s}, {d:.0} x {d:.0} m, layout {d}\n", .{
        plan.seed,                    @tagName(plan.lanes[0].kind), @tagName(plan.lanes[1].kind),
        @tagName(plan.lanes[2].kind), plan.half_x * 2,              plan.half_y * 2,
        plan.attempt + 1,
    });
}

test "aerie: the jumps over open air work from the last metre, but not from anywhere" {
    const testing = std.testing;
    const checker = try testing.allocator.create(Checker);
    defer testing.allocator.destroy(checker);
    try testing.expectEqual(null, checker.faultIn(&aerie.desc));
    for (&aerie.leaps) |*leap| {
        for (LEAP_EARLY_M) |early| try testing.expect(lands(&checker.bvh, leap, early));
        // The ones that are wide for their height take timing.
        if (leap.rise == 0) try testing.expect(!lands(&checker.bvh, leap, LEAP_TOO_EARLY_M));
    }
}

test "drafts: seeds settle on sound maps, and faults are named" {
    // The explorer is the judge of a layout, so feed the checker a map that
    // is broken in a known way as well: without the first edge wall, the
    // way off the roof is open.
    const testing = std.testing;
    const checker = try testing.allocator.create(Checker);
    defer testing.allocator.destroy(checker);

    const draft = try testing.allocator.create(generate.Draft);
    defer testing.allocator.destroy(draft);

    for (0..3) |seed| {
        try settle(checker, draft, seed);
        try testing.expectEqual(seed, draft.plan.seed);
        // Its jumps hold up, and the check does notice one that would have
        // to go higher.
        try testing.expectEqual(null, leapFault(checker, draft));
        const real = draft.leaps[0];
        draft.leaps[0].rise += 0.3;
        try testing.expectEqual(Fault.leap_too_far, leapFault(checker, draft).?);
        draft.leaps[0] = real;
    }
    var open = draft.desc;
    var kept: [limits.MAX_GENERATED_BRUSHES]bake.BrushDesc = undefined;
    var count: u32 = 0;
    for (draft.desc.brushes, 0..) |brush, index| {
        const edge = index > 0 and brush == .box and brush.box.max.y() == -draft.plan.half_y + 0.5;
        if (edge) continue;
        kept[count] = brush;
        count += 1;
    }
    try testing.expect(count < draft.desc.brushes.len);
    open.brushes = kept[0..count];
    try testing.expectEqual(Fault.escape, checker.faultIn(&open).?);
    try testing.expectEqual(null, try fromName(testing.allocator, "arena"));
}
