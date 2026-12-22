//! Sim system — capsule-hit damage application (Pass 8.7.10).
//!
//! Extracted from `sim/tick.zig`: the
//! single function that turns a resolved `.capsule` shot into an HP
//! deduction on the target's health-table slot. Called from both
//! fire paths — `tickOnce` (host fire) and
//! `peer_input.applyOnePeerInput` (peer fire) — with the firer's
//! stable wire id so the self-hit assertion can fire. Melee joins at
//! `strike`, below the part that is about bullets.

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../../limits.zig");
const combat_log = @import("../combat_log.zig");
const pawn = @import("../../game/player.zig");
const snapshot = @import("../../core/snapshot.zig");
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
/// The damage amount is keyed off the hit region: a `.body` hit is
/// the standard `DAMAGE_PER_HIT`; a `.head` hit is the same until the
/// shield is down, then lethal (`headshotDamage`). Both volumes carry
/// the same target id, so attribution is identical — only the
/// magnitude differs.
pub fn applyDamageFromCapsuleHit(
    self: *SimState,
    firer_id: u8,
    weapon_out: *const weapons.UpdateOutputs,
) void {
    if (weapon_out.last_shot_kind != .capsule) return;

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
    const damage: u16 = switch (weapon_out.last_shot_region) {
        .head => vitals.headshotDamage(&self.health, target_id),
        .body => vitals.DAMAGE_PER_HIT,
    };

    _ = strike(self, firer_id, target_id, damage, if (weapon_out.last_shot_region == .head) .head else .body);
}

/// Hurt `target_id`, tell the combat log, and score a kill. Every hit in
/// the game ends here, by bullet or by melee.
///
/// Scoring is frozen in warmup and after the victory (`phase != .live`): a
/// kill then still takes the target down, but moves no score.
pub fn strike(self: *SimState, attacker_id: u8, target_id: u8, damage: u16, kind: combat_log.Kind) vitals.DamageOutcome {
    assert(attacker_id != target_id);
    const attacker_slot = vitals.healthIndexForId(attacker_id);
    const target_slot = vitals.healthIndexForId(target_id);
    assert(!teams.allied(self.teams, attacker_slot, target_slot));
    const outcome = vitals.applyDamage(&self.health, target_id, damage, @truncate(self.tick_index));
    if (outcome == .already_dead) return outcome;
    self.combat.push(.{
        .from = playerOf(self, attacker_id).position,
        .attacker = @intCast(attacker_slot),
        .victim = @intCast(target_slot),
        .kind = kind,
        .killed = outcome == .killed,
    });
    if (outcome == .killed and self.match.phase == .live) self.match.recordFrag(attacker_slot, target_slot);
    return outcome;
}

pub fn playerOf(self: *SimState, id: u8) *pawn.Player {
    if (id == snapshot.PLAYER_ID_HOST) return &self.player;
    assert(self.peer_players.?.state[id] == .active);
    return &self.peer_players.?.players[id];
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
