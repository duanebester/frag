//! Sim system: enemies are solid to each other.
//!
//! Without this a runner went straight through an enemy, and a melee dash
//! ended behind the very person it was aimed at. Teammates still pass
//! through each other, as their shots do, so a squad cannot jam a doorway.
//!
//! Only the one who moves gives way, and nobody is ever pushed. A step may
//! not end deeper inside an enemy than it began, and that is the whole rule.
//! Two people whom a respawn or a moving map put into one place can
//! therefore always walk apart.
//!
//! An online client applies the same rule to the people it shows, or it
//! would run into them and be set back by every snapshot.

const std = @import("std");
const assert = std.debug.assert;

const accel = @import("../../core/bvh.zig");
const capsule = @import("../../core/capsule.zig");
const damage = @import("damage.zig");
const input_state = @import("../../game/input_state.zig");
const limits = @import("../../limits.zig");
const math = @import("../../core/math.zig");
const pawn = @import("../../game/player.zig");
const snapshot = @import("../../core/snapshot.zig");
const teams = @import("../teams.zig");
const tick = @import("../tick.zig");
const vitals = @import("../health.zig");

/// Between the axes of two bodies that touch.
pub const TOUCH_M: f32 = 2 * pawn.PLAYER_RADIUS;

/// Arithmetic leaves this much of a step undone, and that is no reason to
/// take back the rest. It is less than the skin that the sweep keeps off
/// walls, so it needs no sweep of its own.
const ROUNDING_M: f32 = 2e-5;
/// Up a ramp the floor gives back part of the way out, at most half, so one
/// try is not enough there. Neither is it between two enemies.
const TRIES_MAX: u32 = 4;
/// Whoever slips off a ledge onto somebody has the edge at their back, which
/// gives back more than a ramp does, and they cannot stop where they are.
const AIR_TRIES_MAX: u32 = 12;

comptime {
    assert(ROUNDING_M < capsule.SKIN_M);
    assert(TRIES_MAX < AIR_TRIES_MAX);
}

/// Somebody in the way.
pub const Body = struct {
    position: math.Vec3,
    /// How close the axis of whoever moves may come.
    touch_m: f32 = TOUCH_M,
};

pub const Room = [limits.MAX_PLAYERS]Body;

/// Where the living enemies of `slot` stand. The dead block nobody and are
/// blocked by nobody. The result points into `room`.
pub fn enemiesOf(self: *const tick.SimState, slot: u32, room: *Room) []const Body {
    assert(slot < vitals.HEALTH_TABLE_SIZE);
    if (!vitals.isAlive(&self.health, slot)) return room[0..0];
    var count: u32 = 0;
    if (self.shown) |shown| {
        // A client simulates nobody but its own player.
        assert(slot == vitals.HOST_INDEX);
        for (shown.stances[0..shown.count], shown.ids[0..shown.count]) |*stance, id| {
            const other = vitals.healthIndexForId(id);
            if (other == slot or teams.allied(self.teams, slot, other)) continue;
            room[count] = .{ .position = stance.position };
            count += 1;
        }
        return room[0..count];
    }
    for (0..vitals.HEALTH_TABLE_SIZE) |index| {
        const other: u32 = @intCast(index);
        if (other == slot or teams.allied(self.teams, slot, other)) continue;
        const id = damage.fighterId(self, other) orelse continue;
        const hosted = id == snapshot.PLAYER_ID_HOST;
        room[count] = .{
            .position = if (hosted) self.player.position else self.peer_players.?.players[id].position,
            .touch_m = if (self.rules.isBeast(slot) and self.rules.isBeast(other)) self.rules.beast_touch_m else TOUCH_M,
        };
        count += 1;
    }
    assert(count <= room.len);
    return room[0..count];
}

/// Take back whatever part of the step from `before` went into `enemies`.
/// Sideways motion stays, so a runner slides around them.
pub fn block(player: *pawn.Player, before: math.Vec3, enemies: []const Body, bvh: *const accel.Bvh) void {
    assert(before.isFinite());
    assert(enemies.len <= limits.MAX_PLAYERS);
    const tries_max = if (player.on_ground) TRIES_MAX else AIR_TRIES_MAX;
    for (0..tries_max) |_| {
        var clear = true;
        for (enemies) |*enemy| {
            const back = wayOut(player.position, before, enemy) orelse continue;
            if (back.length() <= ROUNDING_M) {
                // Beside a ledge a sweep would make millimetres of it.
                player.position = player.position.add(back);
                continue;
            }
            clear = false;
            shove(player, back, bvh);
        }
        if (clear) return;
    }
    // Between two enemies there may be no way around, so the whole step is
    // off. A walker goes back to the very spot, without a sweep: whoever is
    // wedged beside a ledge would be pushed off it, a little deeper into the
    // enemy each tick.
    if (player.on_ground) {
        player.position = before;
        return;
    }
    // Whoever is in the air keeps falling, or they would hang there. Lower
    // down, a ledge may push them in deeper than the tries left them.
    const tried = player.position;
    shove(player, flatten(before.sub(tried)), bvh);
    if (depth(player.position, before, enemies) > depth(tried, before, enemies)) player.position = tried;
    assert(player.position.isFinite());
}

/// How far a step from `before` to `position` went into the enemy it went
/// into the most.
fn depth(position: math.Vec3, before: math.Vec3, enemies: []const Body) f32 {
    assert(position.isFinite());
    var deepest: f32 = 0;
    for (enemies) |*enemy| {
        const back = wayOut(position, before, enemy) orelse continue;
        deepest = @max(deepest, back.length());
    }
    assert(deepest >= 0);
    return deepest;
}

/// How to get back out to where a step may end, or null if it already does.
fn wayOut(position: math.Vec3, before: math.Vec3, enemy: *const Body) ?math.Vec3 {
    assert(enemy.touch_m > 0);
    const way = flatten(position.sub(enemy.position));
    const distance = way.length();
    assert(std.math.isFinite(distance));
    if (distance >= enemy.touch_m) return null;
    if (@abs(position.z() - enemy.position.z()) >= pawn.PLAYER_HEIGHT) return null;
    const allowed = @min(flatten(before.sub(enemy.position)).length(), enemy.touch_m);
    assert(allowed <= enemy.touch_m);
    // On the same spot every direction leads out, so none is taken.
    if (distance >= allowed or distance < 1e-4) return null;
    return way.scale((allowed - distance) / distance);
}

/// Through the sweep, because there may be a wall behind the player.
fn shove(player: *pawn.Player, way: math.Vec3, bvh: *const accel.Bvh) void {
    assert(way.isFinite());
    assert(player.position.isFinite());
    player.position = capsule.moveAndSlide(player.position, way, pawn.PLAYER_HEIGHT, pawn.PLAYER_RADIUS, bvh).position;
}

fn flatten(way: math.Vec3) math.Vec3 {
    assert(way.isFinite());
    return math.Vec3.init(way.x(), way.y(), 0);
}

test "bodies: out of one enemy is not into the next" {
    const testing = std.testing;
    const test_arena = @import("../../maps/test_arena.zig");
    const bvh = try testing.allocator.create(accel.Bvh);
    defer testing.allocator.destroy(bvh);
    accel.initInPlace(bvh);
    accel.buildFromMesh(bvh, test_arena.map.vertices, test_arena.map.indices);

    // Two enemies with a gap too narrow for a body, and a runner who pushes
    // into it off centre from where they touch both.
    const enemies = [_]Body{ .{ .position = math.Vec3.init(-0.6, -4, 0.9) }, .{ .position = math.Vec3.init(0.6, -4, 0.9) } };
    var player: pawn.Player = undefined;
    pawn.initInPlace(&player, math.Vec3.init(0, -4.6, 0.9), 0);
    for (0..64) |_| {
        const before = player.position;
        player.position = before.add(math.Vec3.init(0.02, 0.05, 0));
        block(&player, before, &enemies, bvh);
        for (enemies) |enemy| try testing.expect(player.position.sub(enemy.position).length() > TOUCH_M - 0.01);
    }
    // They may still walk away.
    const before = player.position;
    player.position = before.add(math.Vec3.init(0, -0.05, 0));
    block(&player, before, &enemies, bvh);
    try testing.expectApproxEqAbs(before.y() - 0.05, player.position.y(), 1e-4);
}

test "bodies: nobody sinks into an enemy by pushing down a ramp" {
    const testing = std.testing;
    const bvh = try testing.allocator.create(accel.Bvh);
    defer testing.allocator.destroy(bvh);
    accel.initInPlace(bvh);
    // One slope of 30 degrees, down along +X.
    const drop = @tan(std.math.degreesToRadians(30.0));
    const up = math.Vec3.init(@sin(std.math.degreesToRadians(30.0)), 0, @cos(std.math.degreesToRadians(30.0)));
    accel.buildFromMesh(bvh, &.{
        .{ .position = math.Vec3.init(-9, -9, 9 * drop), .normal = up },
        .{ .position = math.Vec3.init(9, -9, -9 * drop), .normal = up },
        .{ .position = math.Vec3.init(9, 9, -9 * drop), .normal = up },
        .{ .position = math.Vec3.init(-9, 9, 9 * drop), .normal = up },
    }, &.{ 0, 1, 2, 0, 2, 3 });

    const enemy = math.Vec3.init(0, 0, 1);
    var player: pawn.Player = undefined;
    pawn.initInPlace(&player, math.Vec3.init(-2, 0, 2 * drop + 1), 0);
    var command = input_state.zero_command;
    command.move_forward = 1;
    // Three seconds: long enough to arrive and then keep pushing.
    for (0..3 * limits.SIM_HZ) |_| {
        const before = player.position;
        pawn.update(&player, &command, tick.TICK_PERIOD_S, bvh);
        block(&player, before, &.{.{ .position = enemy }}, bvh);
    }
    const distance = flatten(player.position.sub(enemy)).length();
    try testing.expect(player.position.x() < 0);
    try testing.expectApproxEqAbs(TOUCH_M, distance, 0.005);
}

test "bodies: a step beside an enemy does not press anybody into them" {
    // Whoever fought beside a low step was swept back into it each tick, and
    // it pushed them out again on the enemy's side: 15 cm deep in a second.
    // Everyone here starts pressed against the step at another height of its
    // edge, and runs at an enemy who stands a little to one side.
    const testing = std.testing;
    const bvh = try testing.allocator.create(accel.Bvh);
    defer testing.allocator.destroy(bvh);
    accel.initInPlace(bvh);
    const at = math.Vec3.init;
    const up = math.Vec3.z_axis;
    // 20 cm high up to y = 0, and the floor beyond it.
    accel.buildFromMesh(bvh, &.{
        .{ .position = at(-9, -9, 0.2), .normal = up }, .{ .position = at(9, -9, 0.2), .normal = up },
        .{ .position = at(9, 0, 0.2), .normal = up },   .{ .position = at(-9, 0, 0.2), .normal = up },
        .{ .position = at(-9, 0, 0), .normal = up },    .{ .position = at(9, 0, 0), .normal = up },
        .{ .position = at(9, 9, 0), .normal = up },     .{ .position = at(-9, 9, 0), .normal = up },
    }, &.{ 0, 1, 2, 0, 2, 3, 4, 5, 2, 4, 2, 3, 4, 5, 6, 4, 6, 7 });

    var command = input_state.zero_command;
    command.move_forward = 1;
    // From the floor and from on top of the step, and once almost head on, where
    // it takes the most tries to get around.
    for ([_]f32{ 0.1, 0.3 }) |aside| for ([_]f32{ 0.9, 1.1 }) |height| for (0..20) |start| {
        const enemy = at(aside, 0.9, 0.9);
        var player: pawn.Player = undefined;
        pawn.initInPlace(&player, at(0, 0.02 * @as(f32, @floatFromInt(start)), height), std.math.pi / 2.0);
        // The first tick only lifts them clear of the step.
        pawn.update(&player, &command, tick.TICK_PERIOD_S, bvh);
        for (0..limits.SIM_HZ) |_| {
            const before = player.position;
            pawn.update(&player, &command, tick.TICK_PERIOD_S, bvh);
            block(&player, before, &.{.{ .position = enemy }}, bvh);
            const allowed = @min(flatten(before.sub(enemy)).length(), TOUCH_M);
            const now = flatten(player.position.sub(enemy)).length();
            try testing.expect(now > allowed - 0.001);
        }
    };
}
