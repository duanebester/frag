//! Sim system — peer-input apply (Pass 8.7.2–8.7.10).
//!
//! Extracted from `sim/tick.zig` (Architecture Cleanup item 3): the
//! per-tick walk that advances every active peer player from its
//! looked-up (or carried-forward) input, fires its weapon against
//! the shared rings, and applies any resulting damage. `tickOnce`
//! calls `applyPeerInputs` once per tick, after the local player
//! update and before the ECS integration.
//!
//! This is the most coupled of the sim systems: `applyOnePeerInput`
//! runs a mini fire pipeline that reaches into `lagcomp` (capsule
//! build), `damage` (HP deduction), and `tick.pushAudioEvents`
//! (audio drain). The per-slot ordering is connection-slot ascending
//! and is determinism-critical for the replay gate (PLAN decision 11).

const std = @import("std");
const assert = std.debug.assert;

const damage = @import("damage.zig");
const vitals = @import("../health.zig");
const lagcomp = @import("lagcomp.zig");
const limits = @import("../../limits.zig");
const peers = @import("../peer_players.zig");
const pawn = @import("../../game/player.zig");
const snapshot = @import("../../core/snapshot.zig");
const tick = @import("../tick.zig");
const weapons = @import("../weapons.zig");

const SimState = tick.SimState;

/// Walk every active peer slot and advance its `Player` for this
/// tick. No-op when sim isn't attached to a `PeerPlayers` (offline,
/// client, tests). The two `?` checks (`peer_players`,
/// `peer_input_lookup`) are independent: a future test that wants to
/// run peer-players with synthetic inputs could attach the
/// `PeerPlayers` pointer without the lookup callback and pre-populate
/// `last_input_cmd[]` directly — the loop then drives each peer with
/// its carry-forward command every tick.
///
/// CLAUDE rule 5: 22 lines.
pub fn applyPeerInputs(self: *SimState, dt_seconds: f32) void {
    const pp = self.peer_players orelse return;
    assert(dt_seconds > 0.0);

    var slot: u32 = 0;
    while (slot < limits.MAX_NET_PLAYERS) : (slot += 1) {
        if (pp.state[slot] != .active) continue;
        applyOnePeerInput(self, pp, slot, dt_seconds);
    }
}

/// Apply one tick of input + integration to peer slot `slot`. Split
/// out from `applyPeerInputs` so the parent stays a flat dispatch
/// (CLAUDE rule 5 / rule 6 — "push ifs up, fors down").
///
/// Lookup contract: a fresh ring entry refreshes the peer's cached
/// command and updates `last_input_tick`. A null lookup result
/// (UDP drop, out-of-order arrival, ring window exceeded) replays
/// the previous tick's command — the standard FPS netcode policy
/// for missing inputs. CLAUDE rule 17: every error / missing-data
/// path has an explicit fallback rather than a silent fail.
///
/// Pass 8.7.5 — the peer's weapon is driven from the same command
/// via `weapons.update` against the *shared* decal / tracer / audio
/// rings. Order against the local player's weapon update (in the
/// caller's parent `tickOnce`): peers fire *first*, local player
/// last. The ordering is deterministic (locked by connection-slot
/// ascending) and bit-for-bit reproducible — critical for the
/// Phase 4 Pass 3 replay gate that the eventual lag-comp pass
/// inherits.
///
/// CLAUDE rule 5: 38 lines.
fn applyOnePeerInput(
    self: *SimState,
    pp: *peers.PeerPlayers,
    slot: u32,
    dt_seconds: f32,
) void {
    assert(slot < limits.MAX_NET_PLAYERS);
    assert(pp.state[slot] == .active);

    // Refresh the cached input if the lookup callback is wired and
    // has an entry for this tick. The lookup callback is null on
    // attach paths that pre-populate `last_input_cmd` directly
    // (test path); in that case we use whatever the caller seeded.
    //
    // Pass 8.7.7 — on a fresh hit, also record the firer's
    // reported `view_tick` (the tick the peer believed the server
    // was at when the input was produced). The lag-comp rewind
    // (Pass 8.7.8) reads `pp.last_input_view_tick[slot]` to pick
    // the player-history slot to replay the peer's hitscan
    // against. On a carry-forward (lookup returned null) we leave
    // the field alone because the underlying input — and the
    // peer's intent at that tick — hasn't changed.
    if (self.peer_input_lookup) |lookup| {
        const ctx = self.peer_input_ctx.?; // attach invariant
        if (lookup(ctx, slot, self.tick_index)) |fresh| {
            pp.last_input_cmd[slot] = fresh;
            pp.last_input_tick[slot] = @intCast(self.tick_index);
            pp.last_input_view_tick[slot] = fresh.view_tick;
        }
        // else: keep `last_input_cmd[slot]` as-is (carry-forward).
    }

    // Apply whichever command is live for this tick. `pawn.update`
    // is the same code path the local player runs through, so the
    // peer's motion is bit-for-bit identical to the local player
    // given the same input — the basis for client-side prediction
    // in Pass 8.7.3.
    //
    // Pass 7.7 follow-up — alive-gate symmetric to the host's
    // gate in `tickOnce`: when the peer is dead, override
    // `cmd.fire = 0` before `weapons.update`. Movement still
    // runs (last input carries the peer through whatever motion
    // they were committing on the tick of death, then friction /
    // gravity settles them), but no shots fire, no audio, no
    // tracer / decal, `shots_fired` stops climbing. Same
    // rationale block as the host gate — see the longer comment
    // there for why the override sits at the call site rather
    // than inside `weapons.update`. CLAUDE rule 11: positive form.
    const peer_alive = vitals.isAlive(&self.health, slot);
    var cmd = pp.last_input_cmd[slot];
    if (!peer_alive) cmd.fire = 0;
    pawn.update(&pp.players[slot], &cmd, dt_seconds, self.bvh);

    // Pass 8.7.9 — build the lag-comp capsule target array
    // *before* invoking `weapons.update`. The array is
    // stack-allocated and lives only for the duration of this
    // call; on the no-rewind path (no history attached, peer
    // hasn't reported a view_tick yet, out-of-window drop) the
    // slice is empty and `weapons.update` falls through to the
    // Pass 7.3 world-only hitscan. The build is gated on "may
    // fire this tick" so peers walking around without firing
    // pay zero per-tick rewind cost. CLAUDE rule 8: control
    // plane (the gate) sits at the boundary; the data plane
    // (the capsule array build) is amortised over the tick.
    var capsules: [limits.MAX_HIT_CAPSULES]weapons.CapsuleTarget = undefined;
    var capsule_count: u32 = 0;
    // Pass 8.7.10 — the `<= 1` bound (not `== 0`) matches
    // exactly what `weapons.update` will resolve to `cooldown == 0`
    // POST its in-function decrement. Entry cooldown = 0 means
    // a fresh weapon (decrement skipped, gate fires); entry
    // cooldown = 1 means the cooldown just elapsed this tick
    // (decrement applies, gate fires). Pre-8.7.10 the gate read
    // `== 0` and the second case routed through the world-only
    // path — invisible to 8.7.9's `>= 1` assertions but a
    // silent damage-loss bug under held fire. CLAUDE rule 18:
    // explicit comparison against the post-decrement value.
    // Pass 7.7 follow-up: the alive-gate above zeroed `cmd.fire`
    // for dead peers, so `may_fire` resolves to false through
    // the existing `cmd.fire > 0.5` check — no extra branch
    // needed here.
    const may_fire = cmd.fire > 0.5 and pp.weapons[slot].fire_cooldown_ticks <= 1;
    if (may_fire) {
        capsule_count = lagcomp.buildLagcompCapsules(self, pp, slot, &capsules);
    }

    // Pass 8.7.5 — fire the peer's weapon against the same
    // command. The eye position + look direction inside
    // `weapons.update` are read from `&pp.players[slot]`, which
    // we just advanced; ordering here matches the local-player
    // sequence (`pawn.update` → `weapons.update`) in
    // `tickOnce`. Tracers, decals, and audio events flow into
    // the shared rings owned by sim — every connected client
    // sees the peer's shot through the same render and audio
    // paths that surface the host's own fire.
    //
    // Pass 8.7.9 — `capsules` is the rewound target array (or
    // empty when there's nothing to rewind to). `weapons.update`
    // chooses between `traceShot` and `traceShotWithCapsules`
    // based on the slice length; the world-only path stays
    // bit-for-bit identical to Pass 7.3 for the empty case.
    var weapon_out: weapons.UpdateOutputs = undefined;
    weapons.update(
        &pp.weapons[slot],
        .{
            .player = &pp.players[slot],
            .cmd = &cmd,
            .bvh = self.bvh,
            .tick_index = self.tick_index,
            .capsules = capsules[0..capsule_count],
        },
        .{
            .decals = self.decal_ring,
            .tracers = self.tracer_ring,
        },
        &weapon_out,
    );
    tick.pushAudioEvents(self.audio_events, &weapon_out);

    // Pass 8.7.9 — capsule-hit counter. The fire gate inside
    // `weapons.update` may have suppressed the shot (cooldown
    // not yet zero, or `cmd.fire == 0`); in that case the
    // initialised `last_shot_kind == .miss` from
    // `weapons.update`'s entry is what we read. CLAUDE rule 11:
    // positive form ("this fire resolved on a capsule").
    if (weapon_out.last_shot_kind == .capsule) {
        if (self.player_history) |hist| {
            assert(weapon_out.last_shot_capsule_id != weapons.HIT_ID_NONE);
            hist.capsule_hits_total += 1;
        }
    }

    // Pass 8.7.10 — apply damage on a capsule hit. The firer's
    // id is the peer's connection-slot index (fits in u8 because
    // `slot < MAX_NET_PLAYERS = 32 < PLAYER_ID_HOST = 0xFE`).
    // No-op when `last_shot_kind != .capsule` (the function's
    // first branch).
    assert(slot < snapshot.PLAYER_ID_HOST);
    const firer_id_u8: u8 = @intCast(slot);
    damage.applyDamageFromCapsuleHit(self, firer_id_u8, &weapon_out);
}
