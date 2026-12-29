//! Watches that enemies stay solid to each other in every VOPR match.
//!
//! The rule, written here a second time without the code that enforces it
//! (`sim/systems/bodies.zig`): from one tick to the next, two living
//! enemies who overlap may not come any closer. They can start out inside
//! each other, because a respawn or a moving map puts them there, and from
//! then on they may only stay or walk apart. Walls are stronger: whoever
//! slips off a ledge onto somebody right beside it goes where the ledge
//! pushes them, and no further.
//!
//! It is checked twice: on the server for everybody, and on each online
//! client for its own player against the people it shows. A client that
//! forgets the rule runs into somebody and is set back by the server.

const std = @import("std");
const assert = std.debug.assert;

const accel = @import("../core/bvh.zig");
const capsule = @import("../core/capsule.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const pawn = @import("../game/player.zig");
const teams = @import("../sim/teams.zig");
const tick = @import("../sim/tick.zig");
const vitals = @import("../sim/health.zig");

const SLOTS = vitals.HEALTH_TABLE_SIZE;
/// Between the axes of two bodies that touch.
const CONTACT_M: f32 = 2 * pawn.PLAYER_RADIUS;
/// Bodies this near count as touching, so a clean match can show that it
/// put the rule to the test.
const NEAR_M: f32 = CONTACT_M + 0.05;
/// A runner covers about 5 cm in a tick, so one step into somebody is far
/// above this, and rounding is far below.
const TOLERANCE_M: f32 = 0.001;
/// Nobody walks this far in a tick. It was a respawn.
const JUMP_M: f32 = 1.0;

comptime {
    assert(TOLERANCE_M < NEAR_M - CONTACT_M);
    assert(JUMP_M > CONTACT_M);
}

pub const Tally = struct {
    /// Pairs of enemies in contact, summed over ticks.
    touches: u64 = 0,
    /// Those of them that came closer than they may.
    entered: u64 = 0,
    /// Those that a wall or a ledge pushed closer, here and on clients.
    squeezed: u64 = 0,
    /// The same between a client's player and the people it shows.
    shown_touches: u64 = 0,
    shown_entered: u64 = 0,
    /// The first who entered somebody.
    first: ?math.Vec3 = null,
};

pub const BodyCheck = struct {
    /// Where the living stood after the last tick, by slot.
    before: [SLOTS]?math.Vec3 = @splat(null),
    tally: Tally = .{},

    /// Call after each tick of the server.
    pub fn look(self: *BodyCheck, sim: *const tick.SimState) void {
        assert(sim.shown == null);
        assert(self.tally.entered <= self.tally.touches);
        const now = standing(sim);
        for (0..SLOTS) |one| {
            const one_before = self.before[one] orelse continue;
            const one_now = now[one] orelse continue;
            if (one_now.sub(one_before).length() > JUMP_M) continue;
            for (one + 1..SLOTS) |other| {
                const other_before = self.before[other] orelse continue;
                const other_now = now[other] orelse continue;
                if (other_now.sub(other_before).length() > JUMP_M) continue;
                if (sameSide(sim.teams, one, other)) continue;
                const before = one_before.sub(other_before);
                const after = one_now.sub(other_now);
                const verdict = judge(before, after);
                self.tally.touches += @intFromBool(verdict != .apart);
                if (verdict != .entered) continue;
                const loss_m = lossOf(before, after);
                const walled = isWalled(sim.bvh, one_before, one_now, other_now, loss_m) or
                    isWalled(sim.bvh, other_before, other_now, one_now, loss_m);
                self.note(&self.tally.entered, one_now, walled);
            }
        }
        self.before = now;
    }

    /// Call after a client moved its own player from `from`, before it
    /// shows people anywhere else.
    pub fn lookAtShown(self: *BodyCheck, client: *const tick.SimState, from: math.Vec3) void {
        assert(client.peer_players == null);
        assert(from.isFinite());
        if (client.health.hp[vitals.HOST_INDEX] == 0) return;
        const shown = client.shown.?;
        const position = client.player.position;
        for (shown.stances[0..shown.count], shown.ids[0..shown.count]) |stance, id| {
            const person = stance.position;
            // The player at this machine is in the list too, without a slot.
            if (id >= limits.MAX_NET_PLAYERS) continue;
            if (sameSide(client.teams, vitals.HOST_INDEX, id)) continue;
            const verdict = judge(from.sub(person), position.sub(person));
            self.tally.shown_touches += @intFromBool(verdict != .apart);
            if (verdict != .entered) continue;
            const loss_m = lossOf(from.sub(person), position.sub(person));
            self.note(&self.tally.shown_entered, position, isWalled(client.bvh, from, position, person, loss_m));
        }
        assert(self.tally.shown_entered <= self.tally.shown_touches);
    }

    /// Somebody came too close, and `walled` says that they had to.
    fn note(self: *BodyCheck, count: *u64, at: math.Vec3, walled: bool) void {
        assert(at.isFinite());
        if (walled) {
            self.tally.squeezed += 1;
            return;
        }
        count.* += 1;
        if (self.tally.first == null) self.tally.first = at;
        assert(count.* > 0);
    }
};

const Verdict = enum { apart, touching, entered };

/// What became of two enemies whose offset went from `before` to `now`.
fn judge(before: math.Vec3, now: math.Vec3) Verdict {
    assert(before.isFinite());
    assert(now.isFinite());
    const distance = flatLength(now);
    // One stands on the other's head, or on another floor.
    if (distance >= NEAR_M or @abs(now.z()) >= pawn.PLAYER_HEIGHT) return .apart;
    // Whoever began above the other's head may have crossed it, or been
    // walked under, before they fell.
    if (@abs(before.z()) >= pawn.PLAYER_HEIGHT) return .touching;
    return if (lossOf(before, now) > TOLERANCE_M) .entered else .touching;
}

/// How much closer than allowed two enemies came.
fn lossOf(before: math.Vec3, now: math.Vec3) f32 {
    const allowed = @min(flatLength(before), CONTACT_M);
    assert(allowed <= CONTACT_M);
    return allowed - flatLength(now);
}

/// Whether whoever went from `before` to `now` is the one who came `loss_m`
/// too close to `enemy`, and a wall fills the spot where they should have
/// stopped. A slope that people can walk on is no wall.
fn isWalled(bvh: *const accel.Bvh, before: math.Vec3, now: math.Vec3, enemy: math.Vec3, loss_m: f32) bool {
    assert(loss_m > 0);
    const distance = flatLength(now.sub(enemy));
    if (distance < 1e-3) return false;
    // Someone with their back to a wall does not excuse who ran into them.
    if (flatLength(before.sub(enemy)) - distance < loss_m - TOLERANCE_M) return false;
    const away = now.sub(enemy).scale(loss_m / distance);
    const spot = now.add(math.Vec3.init(away.x(), away.y(), 0));
    const pushed = capsule.moveAndSlide(spot, math.Vec3.zero, pawn.PLAYER_HEIGHT, pawn.PLAYER_RADIUS, bvh);
    // Ground at 45 degrees gives back half of a step into it.
    comptime assert(capsule.GROUND_SLOPE_MAX <= 1.03);
    assert(pushed.position.isFinite());
    return flatLength(pushed.position.sub(spot)) > loss_m * 0.55;
}

fn flatLength(way: math.Vec3) f32 {
    const length = @sqrt(way.x() * way.x() + way.y() * way.y());
    assert(length >= 0);
    assert(std.math.isFinite(length));
    return length;
}

/// The living by slot, null for the dead and for empty slots.
fn standing(sim: *const tick.SimState) [SLOTS]?math.Vec3 {
    const peer_players = sim.peer_players.?;
    comptime assert(vitals.HOST_INDEX == SLOTS - 1);
    var positions: [SLOTS]?math.Vec3 = @splat(null);
    for (peer_players.state, 0..) |state, slot| {
        if (state == .active and sim.health.hp[slot] > 0) positions[slot] = peer_players.players[slot].position;
    }
    if (sim.host_plays and sim.health.hp[vitals.HOST_INDEX] > 0) positions[vitals.HOST_INDEX] = sim.player.position;
    assert(positions.len == peer_players.state.len + 1);
    return positions;
}

fn sameSide(table: ?*const teams.Teams, one: usize, other: usize) bool {
    assert(one < SLOTS);
    assert(other < SLOTS);
    const sides = (table orelse return false).sides;
    return sides[one] == sides[other];
}

test "body check: only coming closer inside somebody is entering them" {
    const at = math.Vec3.init;
    try std.testing.expectEqual(.apart, judge(at(1, 0, 0), at(0.9, 0, 0)));
    try std.testing.expectEqual(.touching, judge(at(0.86, 0, 0), at(0, 0.8, 0)));
    try std.testing.expectEqual(.entered, judge(at(0.86, 0, 0), at(0, 0.78, 0)));
    // Two people who came to life in one place may stay or part.
    try std.testing.expectEqual(.touching, judge(at(0.3, 0, 0), at(0.3, 0, 0)));
    try std.testing.expectEqual(.touching, judge(at(0.3, 0, 0), at(0.35, 0, 0)));
    try std.testing.expectEqual(.entered, judge(at(0.3, 0, 0), at(0.25, 0, 0)));
    try std.testing.expectEqual(.apart, judge(at(0.3, 0, pawn.PLAYER_HEIGHT), at(0, 0, pawn.PLAYER_HEIGHT)));
    // Falling past a head begins an overlap, and from then on it counts.
    try std.testing.expectEqual(.touching, judge(at(0.5, 0, 1.84), at(0.47, 0, 1.76)));
    try std.testing.expectEqual(.entered, judge(at(0.5, 0, 1.76), at(0.47, 0, 1.7)));
}
