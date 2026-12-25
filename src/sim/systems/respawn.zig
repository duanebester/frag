//! Sim system — respawn loop (Pass 8.7.10).
//!
//! Extracted from `sim/tick.zig`: the
//! top-of-tick walk that revives every dead slot whose death-tick +
//! delay has elapsed. `applyRespawns` is the public entry point
//! `tickOnce` calls *first* each tick, so this tick's input applies
//! to the freshly-respawned pose. The two leaf helpers reset a peer
//! slot or the host respectively.
//!
//! Spawn picker: round-robins over `maps.active.spawns` keyed by
//! `slot + respawn_count[slot]` so two players dying at the same
//! instant don't pile up on one spawn (CLAUDE rule 16: say why).
//!
//! A network client never runs that walk: the server decides when its
//! player dies and returns, and `adoptOwnPlayer` takes that in.

const std = @import("std");
const assert = std.debug.assert;

const vitals = @import("../health.zig");
const damage = @import("damage.zig");
const grenade = @import("grenade.zig");
const limits = @import("../../limits.zig");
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
/// Spawn picker: round-robins over `maps.active.spawns` keyed
/// by `slot + respawn_count[slot]`, so a peer that dies twice
/// alternates between the two box-map spawns. CLAUDE rule 16:
/// the rotation matters because two peers respawning at the
/// same instant would otherwise pile up at the same spawn.
///
/// CLAUDE rule 5: 32 lines.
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
        respawnPeerSlot(self, i);
        vitals.completeRespawn(&self.health, i);
        assert(vitals.isAlive(&self.health, i));
    }

    // Host slot.
    if (self.host_plays and vitals.isRespawnReady(&self.health, vitals.HOST_INDEX, tick_u32)) {
        respawnHost(self);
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
            if (slot == vitals.HOST_INDEX) respawnHost(self) else respawnPeerSlot(self, slot);
            vitals.healthResetSlot(&self.health, slot);
        }
        assert(table.sides[slot] == side);
    }
}

/// Who is in the match, dead or alive.
fn playing(self: *const SimState) teams.Playing {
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
/// clears the death tick without touching the counters, and it
/// preserves each slot's `respawn_count` so the spawn-picker rotation
/// carries across rounds (no two-round spawn-camp).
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
        respawnPeerSlot(self, i); // no-op for inactive / no-peers slots.
        vitals.healthResetSlot(&self.health, i);
    }
    if (self.host_plays) {
        respawnHost(self);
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
    // `healthResetSlot` keeps the slot's respawn count, so that the spawns
    // keep rotating when a slot changes hands.
    pp.state[slot] = .active;
    respawnPeerSlot(self, slot);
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
    assert(self.match.frags[slot] == 0);
}

/// Reset peer slot `slot` to a fresh spawn pose + weapon. Only
/// the active-slot branch does work; an inactive slot (peer
/// disconnected while dead) is left alone — a future
/// `peerActivate` will reset the pose on reconnect, and the
/// matching `healthResetSlot` (in `engine.reconcilePeerPlayers`)
/// will reset HP.
///
/// CLAUDE rule 5: 18 lines.
fn respawnPeerSlot(self: *SimState, slot: u32) void {
    assert(slot < limits.MAX_NET_PLAYERS);
    const pp = self.peer_players orelse return;
    if (pp.state[slot] != .active) return;

    // Spawn-picker offset: per-slot respawn count provides
    // deterministic rotation across deaths. Wrap into the
    // box-map's spawn array length via the picker.
    const offset = self.health.respawn_count[slot];
    if (self.teams) |table| {
        const spot = table.spotFor(slot, offset);
        peers.peerActivate(pp, slot, spot.position, spot.yaw);
    } else {
        const spawn = peers.peerSpawnForSlot(slot +% offset);
        peers.peerActivate(pp, slot, spawn.xy, spawn.yaw);
    }

    // Post: peer is alive at the new spawn with a fresh weapon.
    assert(pp.state[slot] == .active);
    assert(pp.weapons[slot].shots_fired == 0);
}

/// Reset the host's pose + weapon to a fresh spawn. Mirrors
/// `respawnPeerSlot` but for the local player: writes to
/// `self.player` and `self.weapon` directly (the host has no
/// `PeerPlayers` row — the local player IS the engine's primary
/// player capsule).
///
/// CLAUDE rule 5: 12 lines.
fn respawnHost(self: *SimState) void {
    // Same picker logic as `respawnPeerSlot` — the host gets a
    // deterministic spawn rotation based on its own respawn
    // count. The host conceptually owns "slot 0" of the spawn
    // round-robin; `respawn_count[HOST_INDEX]` increments on
    // each commit.
    const offset = self.health.respawn_count[vitals.HOST_INDEX];
    if (self.teams) |table| {
        const spot = table.spotFor(vitals.HOST_INDEX, offset);
        pawn.initInPlace(&self.player, spot.position, spot.yaw);
    } else {
        const spawn = peers.peerSpawnForSlot(offset);
        pawn.initInPlace(&self.player, spawn.xy, spawn.yaw);
    }
    weapons.initInPlace(&self.weapon);

    // Post: local player is alive at the new spawn with a fresh weapon.
    assert(self.weapon.shots_fired == 0);
    assert(self.player.on_ground);
}
