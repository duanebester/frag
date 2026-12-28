//! Sim system — respawn loop (Pass 8.7.10).
//!
//! Extracted from `sim/tick.zig`: the
//! top-of-tick walk that revives every dead slot whose death-tick +
//! delay has elapsed. `applyRespawns` is the public entry point
//! `tickOnce` calls *first* each tick, so this tick's input applies
//! to the freshly-respawned pose. The two leaf helpers reset a peer
//! slot or the host respectively.
//!
//! A round starts with everyone on a spot of their own. Whoever returns
//! during one gets the safest spot (`safestSpot`), because a fixed order
//! puts people in front of whoever waits for them.
//!
//! A network client never runs that walk: the server decides when its
//! player dies and returns, and `adoptOwnPlayer` takes that in.

const std = @import("std");
const assert = std.debug.assert;

const accel = @import("../../core/bvh.zig");
const vitals = @import("../health.zig");
const damage = @import("damage.zig");
const grenade = @import("grenade.zig");
const limits = @import("../../limits.zig");
const maps = @import("../../maps/maps.zig");
const math = @import("../../core/math.zig");
const peers = @import("../peer_players.zig");
const pawn = @import("../../game/player.zig");
const snapshot = @import("../../core/snapshot.zig");
const tick = @import("../tick.zig");
const teams = @import("../teams.zig");
const weapons = @import("../weapons.zig");

const SimState = tick.SimState;

/// Walk the health table at the top of `tickOnce` and respawn
/// every dead slot whose death-tick + delay has elapsed. The
/// pose reset goes through `peerActivate` (peers) or
/// `player.initInPlace` (host) so the respawned player starts
/// at full HP, zero velocity, on the ground.
///
/// One after another, so that two who return in the same tick see each
/// other's spots taken.
pub fn applyRespawns(self: *SimState) void {
    assert(damage.mayHurt(self));
    const tick_u32: u32 = @intCast(self.tick_index & 0xFFFF_FFFF);
    if (self.teams) |table| grantWishes(self, table, tick_u32);

    // Walk peer slots first, then the host slot. Order matters
    // only for the diagnostic counter — every respawn that fires
    // bumps `respawns_total` once.
    var i: u32 = 0;
    while (i < limits.MAX_NET_PLAYERS) : (i += 1) {
        const ready = vitals.isRespawnReadyWithDelay(
            &self.health,
            i,
            tick_u32,
            self.peer_respawn_delay_ticks,
        );
        if (!ready) continue;
        respawnPeerSlot(self, i, .mid_round);
        vitals.completeRespawn(&self.health, i);
        assert(vitals.isAlive(&self.health, i));
    }

    // Host slot.
    if (self.host_plays and vitals.isRespawnReady(&self.health, vitals.HOST_INDEX, tick_u32)) {
        respawnHost(self, .mid_round);
        vitals.completeRespawn(&self.health, vitals.HOST_INDEX);
        assert(vitals.isAlive(&self.health, vitals.HOST_INDEX));
    }
}

/// Move everybody who wishes for the other side, has room there and is about
/// to come back to life. A move in mid-life would be a way out of any fight.
/// It is allowed while nobody is on the other side, because then there is no
/// fight, and nobody to end the life either.
fn grantWishes(self: *SimState, table: *teams.Teams, tick_u32: u32) void {
    assert(self.teams == table);
    assert(damage.mayHurt(self));
    // The final score stands. The next round grants every wish it can.
    if (self.match.phase != .live) return;
    const here = playing(self);
    for (table.wishes, 0..) |wish, index| {
        const slot: u32 = @intCast(index);
        const side = wish orelse continue;
        if (!here[slot] or side == table.sides[slot]) continue;
        const delay = if (slot == vitals.HOST_INDEX) vitals.RESPAWN_DELAY_TICKS else self.peer_respawn_delay_ticks;
        const returning = vitals.isRespawnReadyWithDelay(&self.health, slot, tick_u32, delay);
        const alone = table.countOthers(slot, &here)[@backingInt(side)] == 0;
        if (!returning and !alone) continue;
        if (!table.roomFor(slot, side, &here)) continue;
        // As if they left and joined: their kills stay where they were made.
        clearScore(self, slot);
        table.sit(slot, side, &here);
        if (vitals.isAlive(&self.health, slot)) {
            if (slot == vitals.HOST_INDEX) respawnHost(self, .mid_round) else respawnPeerSlot(self, slot, .mid_round);
            vitals.healthResetSlot(&self.health, slot);
        }
        assert(table.sides[slot] == side);
    }
}

/// Who is in the match, dead or alive.
pub fn playing(self: *const SimState) teams.Playing {
    var here: teams.Playing = @splat(false);
    if (self.peer_players) |pp| {
        for (pp.state, here[0..limits.MAX_NET_PLAYERS]) |state, *one| one.* = state == .active;
    }
    here[vitals.HOST_INDEX] = self.host_plays;
    assert(here.len == vitals.HEALTH_TABLE_SIZE);
    return here;
}

/// Take over what the server says about this client's own player: health,
/// death, return, grenades and rounds. Death goes into the health table,
/// where the simulation and the screen look for it, so a client's death
/// works like one offline. Where the player stands is the reconciler's job.
/// `server_tick` is the tick of the snapshot that `player` comes from.
pub fn adoptOwnPlayer(self: *SimState, player: *const snapshot.PlayerSnapshot, server_tick: u32) void {
    assert(server_tick >= 1);
    assert(!damage.mayHurt(self));
    const health = &self.health;
    const was_alive = vitals.isAlive(health, vitals.HOST_INDEX);
    // The packet decides this number, so it is bounded and not asserted.
    const hp = @min(player.health, vitals.MAX_HP);
    // The server revives after a fixed wait. Whoever is still dead then was
    // killed on the spot, by a grenade say, before any snapshot showed them
    // alive. That is a new death with a new wait.
    const died_again = !was_alive and hp == 0 and
        vitals.isRespawnReady(health, vitals.HOST_INDEX, server_tick);
    if (died_again or (was_alive and hp == 0)) {
        health.death_tick[vitals.HOST_INDEX] = server_tick;
        health.deaths_total += 1;
    }
    if (!was_alive and hp > 0) {
        vitals.completeRespawn(health, vitals.HOST_INDEX);
        // The server handed out a fresh weapon. Keep the chosen kind, or the
        // rifle would show until the next tick.
        const kind = self.weapon.kind;
        weapons.initInPlace(&self.weapon);
        weapons.equip(&self.weapon, kind);
    }
    health.hp[vitals.HOST_INDEX] = hp;
    grenade.adoptCount(&self.weapon, player);
    weapons.adoptRounds(&self.weapon, player);
    if (hp == 0) assert(health.death_tick[vitals.HOST_INDEX] >= 1);
}

/// Milestone 1 round reset — unconditionally re-pose + re-arm every
/// slot and restore full HP, regardless of current alive/dead state.
/// The match referee calls this on the `.over → .live` edge to start
/// a fresh round; it is the same per-slot machinery `applyRespawns`
/// uses, applied to *all* slots at once instead of only the
/// delay-elapsed dead ones.
///
/// Why `healthResetSlot`, not `completeRespawn`: a round reset revives
/// the *living* too (they're mid-fight when the limit is hit), and
/// `completeRespawn` asserts the slot is dead and bumps the monotonic
/// `respawns_total` counter — neither of which should fire for a
/// player who never died. `healthResetSlot` restores full HP and
/// clears the death tick without touching the counters.
///
/// CLAUDE rule 5: 20 lines.
pub fn respawnAllSlots(self: *SimState) void {
    if (self.teams) |table| {
        const here = playing(self);
        for (table.wishes, 0..) |wish, index| {
            const slot: u32 = @intCast(index);
            const side = wish orelse continue;
            if (!here[slot] or side == table.sides[slot]) continue;
            if (table.roomFor(slot, side, &here)) table.sit(slot, side, &here);
        }
    }
    var i: u32 = 0;
    while (i < limits.MAX_NET_PLAYERS) : (i += 1) {
        respawnPeerSlot(self, i, .round_start); // no-op for inactive / no-peers slots.
        vitals.healthResetSlot(&self.health, i);
    }
    if (self.host_plays) {
        respawnHost(self, .round_start);
        vitals.healthResetSlot(&self.health, vitals.HOST_INDEX);
    }

    // Post: full HP at both ends of the table (CLAUDE rule 3 — sample
    // a peer slot and the host slot, the two distinct index regions).
    assert(self.health.hp[0] == vitals.MAX_HP);
    if (self.host_plays) assert(self.health.hp[vitals.HOST_INDEX] == vitals.MAX_HP);
}

/// Take the host out of the match for good. Nobody plays it on a dedicated
/// server, and an idle body would be free kills for one side.
pub fn benchHost(self: *SimState) void {
    assert(self.host_plays);
    assert(damage.mayHurt(self));
    self.host_plays = false;
    self.health.hp[vitals.HOST_INDEX] = 0;
    // 0 would mean alive.
    self.health.death_tick[vitals.HOST_INDEX] = 1;
    assert(!vitals.isAlive(&self.health, vitals.HOST_INDEX));
}

/// Bring somebody who just connected into the match: on the side they wish
/// for or the smaller one, at full health, with no kills or deaths.
pub fn admitPeer(self: *SimState, slot: u32) void {
    const pp = self.peer_players.?;
    assert(slot < limits.MAX_NET_PLAYERS);
    assert(pp.state[slot] != .active);
    clearScore(self, slot);
    if (self.teams) |table| table.join(slot, &playing(self));
    pp.state[slot] = .active;
    respawnPeerSlot(self, slot, .mid_round);
    vitals.healthResetSlot(&self.health, slot);
    assert(pp.state[slot] == .active);
}

/// Take somebody who left out of the match.
pub fn retirePeer(self: *SimState, slot: u32) void {
    const pp = self.peer_players.?;
    assert(pp.state[slot] == .active);
    peers.peerDeactivate(pp, slot);
    // The final score stands until the next round.
    if (self.match.phase == .live) clearScore(self, slot);
    assert(pp.state[slot] != .active);
}

/// Empty a slot's row for the next player. The kills stay with the side.
fn clearScore(self: *SimState, slot: u32) void {
    assert(slot < vitals.HEALTH_TABLE_SIZE);
    if (self.teams) |table| table.kills_left[@backingInt(table.sides[slot])] +|= self.match.frags[slot];
    self.match.frags[slot] = 0;
    self.match.deaths[slot] = 0;
    vitals.forgetAttacker(&self.health, slot);
    assert(self.match.frags[slot] == 0);
}

const Moment = enum { round_start, mid_round };

/// Put an active peer at a new spot with a fresh weapon. A slot whose player
/// left while dead is left alone.
fn respawnPeerSlot(self: *SimState, slot: u32, moment: Moment) void {
    assert(slot < limits.MAX_NET_PLAYERS);
    const pp = self.peer_players orelse return;
    if (pp.state[slot] != .active) return;
    const spot = switch (moment) {
        .round_start => spotInTurn(self, slot, 0),
        .mid_round => safestSpot(self, slot),
    };
    peers.peerActivate(pp, slot, spot.position, spot.yaw);

    // Post: peer is alive at the new spawn with a fresh weapon.
    assert(pp.state[slot] == .active);
    assert(pp.weapons[slot].shots_fired == 0);
}

/// The same for the player at this machine, who has no peer slot.
fn respawnHost(self: *SimState, moment: Moment) void {
    const spot = switch (moment) {
        .round_start => spotInTurn(self, vitals.HOST_INDEX, 0),
        .mid_round => safestSpot(self, vitals.HOST_INDEX),
    };
    pawn.initInPlace(&self.player, spot.position, spot.yaw);
    weapons.initInPlace(&self.weapon);

    // Post: local player is alive at the new spawn with a fresh weapon.
    assert(self.weapon.shots_fired == 0);
    assert(self.player.on_ground);
}

/// The spots `who` may use, in an order that starts at their own seat.
fn spotInTurn(self: *const SimState, who: u32, turn: u32) teams.Spot {
    assert(who < vitals.HEALTH_TABLE_SIZE);
    if (self.hunt) return huntSpot(who, turn);
    if (self.teams) |table| return table.spotFor(who, turn);
    // Without sides the host counts as slot 0.
    const spot = peers.peerSpawnForSlot((if (who == vitals.HOST_INDEX) 0 else who) +% turn);
    assert(spot.position.isFinite());
    return spot;
}

/// The hunter always returns to the stand, the map's first spawn. Boars take
/// turns at the others.
pub fn huntSpot(who: u32, turn: u32) teams.Spot {
    assert(who < vitals.HEALTH_TABLE_SIZE);
    const herd: u32 = @intCast(maps.active.spawns.len - 1);
    assert(herd > 0);
    return peers.peerSpawnForSlot(if (who == vitals.HOST_INDEX) 0 else 1 + (who +% turn) % herd);
}

/// An enemy at least this far away is no worse than one at the other end.
const SAFE_DISTANCE_M: f32 = 20;

/// Where `who` returns. The turn moves on with every life, and the first of
/// several equally good spots wins, so nobody returns to one place each time.
fn safestSpot(self: *const SimState, who: u32) teams.Spot {
    assert(who < vitals.HEALTH_TABLE_SIZE);
    const count: u32 = if (self.teams) |table| table.spot_counts[@backingInt(table.sides[who])] else @intCast(maps.active.spawns.len);
    assert(count > 0);
    const first = self.health.respawn_count[who];
    // How far or hidden a spot is matters to people. A hunt is no duel.
    if (self.hunt) return huntSpot(who, first +% 1);
    var best = spotInTurn(self, who, first);
    var best_score = spotScore(self, who, best.position);
    for (1..count) |step| {
        const spot = spotInTurn(self, who, first +% @as(u32, @intCast(step)));
        const score = spotScore(self, who, spot.position);
        if (score <= best_score) continue;
        best = spot;
        best_score = score;
    }
    return best;
}

/// The distance to the nearest enemy, up to where it stops mattering. A spot
/// that an enemy sees is worse than any that none does, and one that is taken
/// is worse still.
fn spotScore(self: *const SimState, who: u32, spawn: math.Vec3) f32 {
    assert(spawn.isFinite());
    var nearest = SAFE_DISTANCE_M;
    var seen = false;
    var taken = false;
    const centre = pawn.standingAt(spawn);
    const eye = centre.add(math.Vec3.init(0, 0, pawn.EYE_HEIGHT_FROM_CENTER));
    for (playing(self), 0..) |here, index| {
        const other: u32 = @intCast(index);
        if (!here or other == who or !vitals.isAlive(&self.health, other)) continue;
        const them = if (other == vitals.HOST_INDEX) &self.player else &self.peer_players.?.players[other];
        const aside = them.position.sub(centre);
        const near = aside.x() * aside.x() + aside.y() * aside.y() < 4 * pawn.PLAYER_RADIUS * pawn.PLAYER_RADIUS;
        // Someone on the floor above or below is not in the way.
        if (near and @abs(aside.z()) < pawn.PLAYER_HEIGHT) taken = true;
        if (teams.allied(self.teams, who, other)) continue;
        const way = eye.sub(pawn.eyePosition(them));
        const distance = way.length();
        nearest = @min(nearest, distance);
        if (seen or distance < 0.1) continue;
        seen = !accel.traceRay(self.bvh, math.Ray.init(pawn.eyePosition(them), way.scale(1 / distance)), distance).hit;
    }
    assert(nearest <= SAFE_DISTANCE_M);
    return nearest - (if (seen) 2 * SAFE_DISTANCE_M else 0) - (if (taken) 4 * SAFE_DISTANCE_M else 0);
}
