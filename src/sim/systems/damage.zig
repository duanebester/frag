//! Sim system — capsule-hit damage application (Pass 8.7.10).
//!
//! Extracted from `sim/tick.zig`: the
//! single function that turns a resolved `.capsule` shot into an HP
//! deduction on the target's health-table slot. Called from both
//! fire paths — `tickOnce` (host fire) and
//! `peer_input.applyOnePeerInput` (peer fire) — with the firer's
//! stable wire id so the self-hit assertion can fire.

const std = @import("std");
const assert = std.debug.assert;

const vitals = @import("../health.zig");
const tick = @import("../tick.zig");
const weapons = @import("../weapons.zig");

const SimState = tick.SimState;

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
/// The damage amount is keyed off the hit region: a `.head` hit is
/// the headshot one-tap (`HEADSHOT_DAMAGE`); a `.body` hit is the
/// standard `DAMAGE_PER_HIT` (4 shots to kill). Both volumes carry
/// the same target id, so attribution is identical — only the
/// magnitude differs.
///
/// CLAUDE rule 5: 22 lines.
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

    // Region selects the damage magnitude. The switch is total over
    // `HitRegion` (CLAUDE rule 11: every case handled), so adding a
    // future region (e.g. `.limb`) lights up here.
    const damage: u16 = switch (weapon_out.last_shot_region) {
        .head => vitals.HEADSHOT_DAMAGE,
        .body => vitals.DAMAGE_PER_HIT,
    };

    const tick_u32: u32 = @intCast(self.tick_index & 0xFFFF_FFFF);
    const outcome = vitals.applyDamage(
        &self.health,
        target_id,
        damage,
        tick_u32,
    );

    // Milestone 1 — kill attribution. This single chokepoint covers
    // host, peer, and bot fire (all three converge here), so capturing
    // the outcome once credits every kill in the game. Two nested gates
    // (CLAUDE rule 6: split compound conditions):
    //
    //   * `.killed` — the deterministic kill *event*; `.alive` and
    //     `.already_dead` never score.
    //   * `phase == .live` — scoring is frozen during the warmup
    //     countdown and the post-victory scoreboard (`.over`). A kill
    //     in those phases still deducts HP and triggers a respawn (the
    //     `applyDamage` above already ran), it just never moves the
    //     frag table. Gating here rather than at the fire paths keeps
    //     the freeze uniform across host / peer / bot (rule 8: assert
    //     and decide on the control plane).
    if (outcome == .killed) {
        if (self.match.phase == .live) {
            const firer_slot = vitals.healthIndexForId(firer_id);
            const victim_slot = vitals.healthIndexForId(target_id);
            self.match.recordFrag(firer_slot, victim_slot);
        }
    }
}
