//! Sim system — capsule-hit damage application (Pass 8.7.10).
//!
//! Extracted from `sim/tick.zig`: the
//! single function that turns a resolved `.capsule` shot into an HP
//! deduction on the target's health-table slot. Called from both
//! fire paths — `tickOnce` (host fire) and
//! `peer_input.applyOnePeerInput` (peer fire) — with the firer's
//! stable wire id so the self-hit assertion can fire. Melee and
//! grenades join at `strike`, below the part that is about bullets.

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../../limits.zig");
const audio_event_ring = @import("../../audio/event_ring.zig");
const combat_log = @import("../combat_log.zig");
const math = @import("../../core/math.zig");
const pawn = @import("../../game/player.zig");
const rulebook = @import("../rules.zig");
const snapshot = @import("../../core/snapshot.zig");
const sounds = @import("../../audio/sounds.zig");
const vitals = @import("../health.zig");
const teams = @import("../teams.zig");
const tick = @import("../tick.zig");
const weapons = @import("../weapons.zig");

const SimState = tick.SimState;

/// One accepted capsule hit, as sim resolved it. Enough for a checker
/// to rebuild the shot from the firer's eye and look direction and the
/// target's pose, without trusting the capsule packing or the ray test
/// that produced it.
pub const HitRecord = struct {
    tick: u64,
    /// Firer's view tick, the rewind target. 0 for the host, which
    /// fires against live poses.
    view_tick: u32,
    distance_m: f32,
    firer_id: u8,
    target_id: u8,
    region: weapons.HitRegion,
};

/// Every capsule hit accepted since the reader last cleared it. Only
/// a checker attaches one (the VOPR); everywhere else it is null and
/// costs one branch per hit. A player fires at most once per tick, so
/// a reader that clears it every tick never sees it fill.
pub const HitLog = struct {
    records: [limits.MAX_PLAYERS]HitRecord,
    count: u32,
};

/// Apply damage from a resolved capsule shot. No-op when
/// `last_shot_kind != .capsule` — callers don't need to wrap the
/// invocation in an extra branch; the function returns cleanly on
/// a miss / world-only hit.
///
/// `firer_id` is the stable wire-format identity of the shooter
/// (peer slot index for peer fires, `PLAYER_ID_HOST` for host
/// fire). Used for the self-hit defensive assertion; the actual
/// self-exclusion happens at the capsule-list construction site
/// (`packCapsulesFromSlot` for peer fires, `packLivePeerCapsules`
/// for host fire).
///
/// The damage amount is keyed off the firer's weapon and the hit region. A
/// rifle's `.head` hit counts as a `.body` hit until the shield is down,
/// then kills (`headshotDamage`); a sniper's always kills. A game can make
/// hits count for more (`sim/rules.zig`). Both volumes carry
/// the same target id, so attribution is identical — only the
/// magnitude differs.
pub fn applyDamageFromCapsuleHit(
    self: *SimState,
    firer_id: u8,
    weapon_out: *const weapons.UpdateOutputs,
) void {
    if (weapon_out.last_shot_kind != .capsule) return;
    if (!mayHurt(self)) return;

    // Two preconditions per CLAUDE rule 3: the capsule id must
    // be a real value (post 8.7.9's wire contract) and must fit
    // in u8 (the stable identity space).
    assert(weapon_out.last_shot_capsule_id != weapons.HIT_ID_NONE);
    assert(weapon_out.last_shot_capsule_id <= 0xFF);
    const target_id: u8 = @intCast(weapon_out.last_shot_capsule_id);
    assert(target_id != firer_id);
    if (self.hit_log) |log| recordHit(self, log, firer_id, target_id, weapon_out);

    // Region selects the damage magnitude. The switch is total over
    // `HitRegion` (CLAUDE rule 11: every case handled), so adding a
    // future region (e.g. `.limb`) lights up here.
    const gun = weaponOf(self, firer_id).kind;
    const spec = weapons.specOf(gun);
    const target_slot = vitals.healthIndexForId(target_id);
    const usual: u16 = switch (weapon_out.last_shot_region) {
        .head => if (spec.pierces_shield) vitals.MAX_HP else vitals.headshotDamage(&self.health, target_id),
        .body => spec.body_damage,
    };
    const blow: rulebook.Blow = switch (weapon_out.last_shot_region) {
        .head => .{ .head = gun },
        .body => .{ .body = gun },
    };
    const damage = if (self.rules.harm) |harm| harm(target_slot, blow, usual) else usual;

    _ = strike(self, .{
        .attacker = firer_id,
        .target = target_id,
        .damage = damage,
        .kind = if (weapon_out.last_shot_region == .head) .head else .body,
        .from = playerOf(self, firer_id).position,
    });
}

/// A sim that records its inputs is a client predicting a server. Only the
/// server decides who gets hurt.
pub fn mayHurt(self: *const SimState) bool {
    if (self.input_history != null) assert(self.peer_players == null);
    return self.input_history == null;
}

/// One hit, by wire ids.
pub const Strike = struct {
    attacker: u8,
    target: u8,
    damage: u16,
    kind: combat_log.Kind,
    /// Where the target should look to see what hurt it.
    from: math.Vec3,
};

/// Hurt the target, tell the combat log, and score a kill. Every hit in
/// the game ends here, by bullet, melee or grenade.
///
/// Scoring is frozen after the victory (`phase == .over`): a
/// kill then still takes the target down, but moves no score.
pub fn strike(self: *SimState, hit: Strike) vitals.DamageOutcome {
    const attacker_slot = vitals.healthIndexForId(hit.attacker);
    const target_slot = vitals.healthIndexForId(hit.target);
    // Only a grenade can hurt the one who used it, and whoever falls by
    // themselves has nobody else to blame.
    if (attacker_slot == target_slot) assert(hit.kind == .grenade or hit.kind == .fall);
    assert(!teams.allied(self.teams, attacker_slot, target_slot));
    const outcome = vitals.applyDamage(&self.health, hit.target, hit.damage, @truncate(self.tick_index));
    if (outcome == .already_dead) return outcome;
    self.health.last_attacker[target_slot] = @intCast(attacker_slot);
    self.combat.push(.{
        .from = hit.from,
        .attacker = @intCast(attacker_slot),
        .victim = @intCast(target_slot),
        .kind = hit.kind,
        .killed = outcome == .killed,
    });
    if (outcome == .killed and self.match.phase == .live) {
        if (attacker_slot != target_slot and self.rules.friends(attacker_slot, target_slot)) {
            self.match.recordBetrayal(attacker_slot, target_slot);
        } else self.match.recordFrag(attacker_slot, target_slot);
    }
    return outcome;
}

/// Kill everyone who has fallen off the map. Falling by oneself costs a
/// kill, like dying by one's own grenade.
pub fn killFallen(self: *SimState) void {
    assert(mayHurt(self));
    const height = self.bvh.death_below orelse return;
    assert(std.math.isFinite(height));
    for (0..vitals.HEALTH_TABLE_SIZE) |index| {
        const slot: u32 = @intCast(index);
        const id = fighterId(self, slot) orelse continue;
        const position = playerOf(self, id).position;
        if (position.z() >= height) continue;
        const blamed: u8 = @intCast(vitals.blameForFall(&self.health, slot, @truncate(self.tick_index)));
        const attacker = if (blamed == vitals.HOST_INDEX) snapshot.PLAYER_ID_HOST else blamed;
        const outcome = strike(self, .{ .attacker = attacker, .target = id, .damage = vitals.MAX_HP, .kind = .fall, .from = position });
        assert(outcome == .killed);
        if (blamed == vitals.HOST_INDEX and slot != vitals.HOST_INDEX) confirmHostHit(self, true);
    }
}

/// Tell the player at this machine that a swing or a blast of theirs
/// landed, the way a bullet does.
pub fn confirmHostHit(self: *SimState, killed: bool) void {
    assert(self.combat.total > 0);
    self.host_capsule_hits_landed +%= 1;
    self.host_last_hit_region = .body;
    self.host_last_hit_killed = killed;
    if (killed) play(self, weapons.SOUND_ID_KILL, weapons.HIT_CONFIRM_VOICE_PRIORITY, self.player.position);
    assert(self.host_last_hit_region == .body);
}

/// Take in a hit that the server reports to this client, whose own slot
/// is `HOST_INDEX` as in any simulation. The log feeds the HUD. Nobody's
/// health changes: the snapshots carry that.
pub fn hearOfHit(self: *SimState, hit: *const combat_log.Hit) void {
    assert(!mayHurt(self));
    assert(hit.attacker < vitals.HEALTH_TABLE_SIZE);
    self.combat.push(hit.*);
    const mine = hit.attacker == vitals.HOST_INDEX;
    if (hit.kind == .melee and (mine or hit.victim == vitals.HOST_INDEX)) play(self, sounds.SOUND_ID_PUNCH, weapons.FIRE_VOICE_PRIORITY, self.player.position);
    if (!mine or hit.victim == vitals.HOST_INDEX) return;
    confirmHostHit(self, hit.killed);
    if (hit.kind == .head) self.host_last_hit_region = .head;
    if (hit.killed) return; // That has a sound of its own.
    switch (hit.kind) {
        .body => play(self, weapons.SOUND_ID_HIT_BODY, weapons.HIT_CONFIRM_VOICE_PRIORITY, self.player.position),
        .head => play(self, weapons.SOUND_ID_HIT_HEAD, weapons.HIT_CONFIRM_VOICE_PRIORITY, self.player.position),
        .melee, .grenade, .fall => {},
    }
}

pub fn playerOf(self: *SimState, id: u8) *pawn.Player {
    if (id == snapshot.PLAYER_ID_HOST) return &self.player;
    assert(self.peer_players.?.state[id] == .active);
    return &self.peer_players.?.players[id];
}

pub fn weaponOf(self: *SimState, id: u8) *weapons.Weapon {
    if (id == snapshot.PLAYER_ID_HOST) return &self.weapon;
    assert(self.peer_players.?.state[id] == .active);
    return &self.peer_players.?.weapons[id];
}

/// The wire id of the living fighter in a health slot, or null.
pub fn fighterId(self: *const SimState, slot: u32) ?u8 {
    assert(slot < vitals.HEALTH_TABLE_SIZE);
    if (!vitals.isAlive(&self.health, slot)) return null;
    if (slot == vitals.HOST_INDEX) return snapshot.PLAYER_ID_HOST;
    assert(slot < limits.MAX_NET_PLAYERS);
    const peer_players = self.peer_players orelse return null;
    return if (peer_players.state[slot] == .active) @intCast(slot) else null;
}

pub fn play(self: *SimState, sound_id: u8, priority: u8, at: math.Vec3) void {
    assert(sound_id < limits.MAX_SOUND_IDS);
    assert(at.isFinite());
    // A full ring drops the sound and counts it.
    _ = audio_event_ring.push(self.audio_events, weapons.makeAudioEvent(sound_id, priority, at, self.tick_index));
}

/// Append one accepted hit to `log`. The host's view tick is 0 (live
/// fire); a peer's is the one its last input carried, which is what
/// `lagcomp.buildLagcompCapsules` rewound to.
fn recordHit(
    self: *const SimState,
    log: *HitLog,
    firer_id: u8,
    target_id: u8,
    weapon_out: *const weapons.UpdateOutputs,
) void {
    assert(weapon_out.last_shot_kind == .capsule);
    // Rule 4: a full log means the reader stopped clearing it.
    if (log.count >= log.records.len) @panic("HitLog full: its reader must clear it every tick");

    const view_tick: u32 = if (firer_id == snapshot.PLAYER_ID_HOST)
        0
    else
        self.peer_players.?.last_input_view_tick[firer_id];
    log.records[log.count] = .{
        .tick = self.tick_index,
        .view_tick = view_tick,
        .distance_m = weapon_out.last_shot_distance_m,
        .firer_id = firer_id,
        .target_id = target_id,
        .region = weapon_out.last_shot_region,
    };
    log.count += 1;
    assert(log.count <= log.records.len);
}
