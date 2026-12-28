//! Judges the hits a simulation accepted, for every kind of VOPR match.
//!
//! Each check rebuilds the hit from where people stood, without the code
//! that accepted it, so one mistake cannot hide in both.

const std = @import("std");
const assert = std.debug.assert;

const accel = @import("../core/bvh.zig");
const combat_log = @import("../sim/combat_log.zig");
const damage = @import("../sim/systems/damage.zig");
const grenade = @import("../sim/systems/grenade.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const melee = @import("../sim/systems/melee.zig");
const pawn = @import("../game/player.zig");
const pose_history = @import("../sim/player_history.zig");
const snapshot = @import("../core/snapshot.zig");
const tick = @import("../sim/tick.zig");
const weapons = @import("../sim/weapons.zig");

/// Slack when checking an accepted hit's contact point against the
/// target's hitbox, and the wall distance against the hit distance.
/// The ray tests work in f32 relative to the target's axis; at 60 m a
/// grazing hit's entry point is only good to a few millimetres. A pose
/// one tick off moves the surface about 5 cm, still ten times this.
const HIT_TOLERANCE_M: f32 = 0.005;

/// Half the width of a swing, and of one at somebody within arm's length.
const SWING_DEGREES: f32 = 50;
const CLOSE_SWING_DEGREES: f32 = 85;
const CLOSE_SWING_M: f32 = 1.1;
const SWING_TOLERANCE_DEGREES: f32 = 0.5;

/// Where each slot stood just before its own move this tick. Only a match
/// without lag history needs it.
pub const Before = [limits.MAX_NET_PLAYERS]math.Vec3;

/// The server's player in `seat`. Peer slots follow connection order,
/// which need not be client order, but each seat is one player all match.
pub fn seatPlayer(sim: *const tick.SimState, seat: u32) ?*const pawn.Player {
    assert(seat <= limits.MAX_NET_PLAYERS);
    const peer_players = sim.peer_players.?;
    if (seat == 0) return &sim.player;
    if (peer_players.state[seat - 1] != .active) return null;
    return &peer_players.players[seat - 1];
}

/// Hits in `log`, from the server tick just run, that the checker
/// cannot justify. It rebuilds each shot without the capsule packing or
/// ray test that accepted it: the ray from the firer's eye along its
/// look direction, the target's pose (live for the host's fire, else
/// the history slot the firer's view tick selects), and the hitbox from
/// the player model's constants. A valid hit rewound within the history
/// window, its contact point is where the ray enters the target's
/// hitbox, and no wall comes first.
pub fn countInvalid(sim: *const tick.SimState, log: *const damage.HitLog, before: ?*const Before) u64 {
    assert(log.count <= log.records.len);
    var invalid: u64 = 0;
    for (log.records[0..log.count]) |*record| {
        const firer = firerOf(sim, record.firer_id);
        const target = targetPositionAtFire(sim, record, before) orelse {
            invalid += 1;
            continue;
        };
        const ray = math.Ray.init(pawn.eyePosition(firer), pawn.lookDirection(firer));
        if (!insideHitbox(ray.at(record.distance_m), target, record.region)) invalid += 1;
        if (!isEntryPoint(ray, record.distance_m, target, record.region)) invalid += 1;
        // A zero-distance hit (eye inside the target) has no ray for a
        // wall to block, and `traceRay` requires a positive length.
        if (record.distance_m > HIT_TOLERANCE_M) {
            const wall = accel.traceRay(sim.bvh, ray, record.distance_m);
            if (wall.hit and wall.t < record.distance_m - HIT_TOLERANCE_M) invalid += 1;
        }
    }
    return invalid;
}

/// Whether a melee hit from the tick just run was close enough and in front
/// of the attacker, with no wall between. Nobody has moved since, not even the dead.
pub fn swingCouldLand(sim: *const tick.SimState, hit: *const combat_log.Hit) bool {
    assert(hit.kind == .melee);
    const seat = if (hit.victim == limits.MAX_NET_PLAYERS) 0 else hit.victim + 1;
    const victim = seatPlayer(sim, seat) orelse return false;
    const way = victim.position.sub(hit.from);
    const distance = way.length();
    assert(std.math.isFinite(distance));
    const flat = @sqrt(way.x() * way.x() + way.y() * way.y());
    if (flat > melee.REACH_M + HIT_TOLERANCE_M) return false;
    const attacker = seatPlayer(sim, if (hit.attacker == limits.MAX_NET_PLAYERS) 0 else hit.attacker + 1) orelse return false;
    if (flat > 0.1) {
        const turn = std.math.atan2(way.y(), way.x()) - attacker.yaw;
        const off_degrees = std.math.radiansToDegrees(@abs(std.math.atan2(@sin(turn), @cos(turn))));
        const width = if (flat < CLOSE_SWING_M + HIT_TOLERANCE_M) CLOSE_SWING_DEGREES else SWING_DEGREES;
        if (off_degrees > width + SWING_TOLERANCE_DEGREES) return false;
    }
    if (distance < 0.1) return true;
    return !accel.traceRay(sim.bvh, math.Ray.init(hit.from, way.scale(1 / distance)), distance).hit;
}

/// Whether the victim of a fall really is below the height of death.
pub fn fallCouldKill(sim: *const tick.SimState, hit: *const combat_log.Hit) bool {
    assert(hit.kind == .fall);
    if (!hit.killed) return false;
    const height = sim.bvh.death_below orelse return false;
    assert(std.math.isFinite(height));
    const seat = if (hit.victim == limits.MAX_NET_PLAYERS) 0 else hit.victim + 1;
    const victim = seatPlayer(sim, seat) orelse return false;
    return victim.position.z() < height;
}

/// Whether a blast from the tick just run was near enough, with the
/// victim's head or chest in the open.
pub fn blastCouldLand(sim: *const tick.SimState, hit: *const combat_log.Hit) bool {
    assert(hit.kind == .grenade);
    assert(hit.from.isFinite());
    const seat = if (hit.victim == limits.MAX_NET_PLAYERS) 0 else hit.victim + 1;
    const victim = seatPlayer(sim, seat) orelse return false;
    const furthest = grenade.BLAST_RADIUS_M + pawn.PLAYER_HEIGHT * 0.5 + pawn.PLAYER_RADIUS;
    if (victim.position.sub(hit.from).length() > furthest) return false;
    for ([_]math.Vec3{ pawn.bodyCenterPosition(victim), pawn.eyePosition(victim) }) |point| {
        const way = point.sub(hit.from);
        const distance = way.length();
        if (distance < 0.1) return true;
        if (!accel.traceRay(sim.bvh, math.Ray.init(hit.from, way.scale(1 / distance)), distance).hit) return true;
    }
    return false;
}

/// Whether a client shows a blast at `at`, or has a grenade about to go off
/// there. Its copy can trail the news by the unevenness of the network.
pub fn blastIsShown(client: *const tick.SimState, at: math.Vec3) bool {
    assert(!damage.mayHurt(client));
    assert(at.isFinite());
    const trail_ticks_max: u32 = limits.SIM_HZ / 4;
    for (client.grenades.live[0..client.grenades.count]) |copy| {
        if (!copy.burst and copy.left > trail_ticks_max) continue;
        var ahead = copy;
        // `left` counts the tick of the blast, in which it still flies.
        if (!copy.burst) for (0..copy.left) |_| {
            _ = grenade.fly(&ahead, client.bvh, tick.TICK_PERIOD_S);
        };
        // The report rounds to 1/64 m on each axis.
        if (ahead.position.sub(at).length() < 0.02) return true;
    }
    return false;
}

/// Whether `distance_m` is where `ray` enters the target's `region`
/// volume: the contact lies on that cylinder's surface and the ray is
/// moving inward there. Checked in position space on purpose: along a
/// grazing ray a millimetre of radial error is centimetres of distance,
/// but moving along the ray barely moves the point off the surface.
/// A pose a tick stale puts the contact ~5 cm off the true surface.
/// Distance 0 is an eye already inside the target (players can overlap
/// at a shared spawn), which the ray test reports as entry at 0.
fn isEntryPoint(ray: math.Ray, distance_m: f32, target: math.Vec3, region: weapons.HitRegion) bool {
    assert(distance_m >= 0);
    assert(std.math.isFinite(distance_m));
    if (distance_m <= HIT_TOLERANCE_M) {
        return insideHitbox(ray.origin, target, .body) or insideHitbox(ray.origin, target, .head);
    }
    const volume = hitboxVolume(region);
    const point = ray.at(distance_m);
    const offset_x = point.x() - target.x();
    const offset_y = point.y() - target.y();
    const radial_m = @sqrt(offset_x * offset_x + offset_y * offset_y);
    const offset_z = point.z() - (target.z() + volume.centre_z_offset_m);
    const half_height_m = volume.height_m * 0.5;
    // Side wall: on the radius, within the height, moving inward.
    const on_side = @abs(radial_m - volume.radius_m) <= HIT_TOLERANCE_M and
        @abs(offset_z) <= half_height_m + HIT_TOLERANCE_M;
    if (on_side) {
        const inward = offset_x * ray.direction.x() + offset_y * ray.direction.y();
        if (inward <= HIT_TOLERANCE_M) return true;
    }
    // Cap: on an end plane, within the radius, moving toward the middle.
    const on_cap = @abs(@abs(offset_z) - half_height_m) <= HIT_TOLERANCE_M and
        radial_m <= volume.radius_m + HIT_TOLERANCE_M;
    if (on_cap) {
        if (offset_z * ray.direction.z() <= 0) return true;
    }
    return false;
}

fn firerOf(sim: *const tick.SimState, firer_id: u8) *const pawn.Player {
    if (firer_id == snapshot.PLAYER_ID_HOST) return &sim.player;
    assert(firer_id < limits.MAX_NET_PLAYERS);
    return &sim.peer_players.?.players[firer_id];
}

/// The target's position the shot should have been tested against, or
/// null when the rewind was out of bounds. The host fires at live
/// poses, which nothing has moved since. A peer fires at its view tick,
/// but neither before the rewind cap nor after the newest recorded tick,
/// which during the fire was the previous one: sim records each tick's
/// poses after its shots.
fn targetPositionAtFire(sim: *const tick.SimState, record: *const damage.HitRecord, before: ?*const Before) ?math.Vec3 {
    assert(record.target_id != record.firer_id);
    if (record.firer_id == snapshot.PLAYER_ID_HOST) {
        assert(record.target_id < limits.MAX_NET_PLAYERS);
        return sim.peer_players.?.players[record.target_id].position;
    }
    const history = sim.player_history orelse {
        // Offline, bots fire one after another at everyone as they stand.
        // The host has moved by then, and so have the bots before this one.
        if (record.target_id == snapshot.PLAYER_ID_HOST) return sim.player.position;
        assert(record.target_id < limits.MAX_NET_PLAYERS);
        if (record.target_id > record.firer_id) return before.?[record.target_id];
        return sim.peer_players.?.players[record.target_id].position;
    };
    if (record.view_tick == 0) return null;
    if (record.tick < 2) return null;
    const latest_tick: u32 = @intCast(record.tick - 1);
    // Never older than a fifth of a second, whatever the client claimed.
    const pose_tick = @min(@max(record.view_tick, latest_tick -| limits.SIM_HZ / 5), latest_tick);
    const slot = pose_history.playerHistoryLookup(history, pose_tick) orelse return null;
    assert(slot.player_count <= limits.MAX_PLAYERS);
    for (0..slot.player_count) |index| {
        if (slot.player_ids[index] == record.target_id) return slot.players[index].position;
    }
    return null;
}

/// Whether `point` lies inside the region's cylinder for a player
/// standing at `position`.
fn insideHitbox(point: math.Vec3, position: math.Vec3, region: weapons.HitRegion) bool {
    const volume = hitboxVolume(region);
    const offset_x = point.x() - position.x();
    const offset_y = point.y() - position.y();
    const radial_m = @sqrt(offset_x * offset_x + offset_y * offset_y);
    const vertical_m = @abs(point.z() - (position.z() + volume.centre_z_offset_m));
    return radial_m <= volume.radius_m + HIT_TOLERANCE_M and vertical_m <= volume.height_m * 0.5 + HIT_TOLERANCE_M;
}

const HitboxVolume = struct { centre_z_offset_m: f32, height_m: f32, radius_m: f32 };

/// The region's cylinder, from the player model the server's hitboxes
/// are also built from.
fn hitboxVolume(region: weapons.HitRegion) HitboxVolume {
    const volume: HitboxVolume = switch (region) {
        .body => .{ .centre_z_offset_m = pawn.BODY_CENTER_Z_OFFSET_M, .height_m = pawn.BODY_HEIGHT_M, .radius_m = pawn.BODY_RADIUS_M },
        .head => .{ .centre_z_offset_m = pawn.HEAD_CENTER_Z_OFFSET_M, .height_m = pawn.HEAD_HEIGHT_M, .radius_m = pawn.HEAD_RADIUS_M },
    };
    assert(volume.radius_m > 0);
    assert(volume.height_m > 0);
    return volume;
}
