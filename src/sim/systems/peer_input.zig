//! Sim system — peer-input apply (Pass 8.7.2–8.7.10).
//!
//! Extracted from `sim/tick.zig`: the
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
//! and is determinism-critical for the replay gate.

const std = @import("std");
const assert = std.debug.assert;

const bodies = @import("bodies.zig");
const damage = @import("damage.zig");
const grenade = @import("grenade.zig");
const vitals = @import("../health.zig");
const lagcomp = @import("lagcomp.zig");
const limits = @import("../../limits.zig");
const input_state = @import("../../game/input_state.zig");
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
/// CLAUDE rule 5: the parent is a flat control-flow dispatch (input
/// refresh → alive-gate + movement → fire pipeline); the fire stages
/// live in the `buildPeerFireCapsules` / `firePeerWeapon` /
/// `applyPeerHit` leaves below.
fn applyOnePeerInput(
    self: *SimState,
    pp: *peers.PeerPlayers,
    slot: u32,
    dt_seconds: f32,
) void {
    assert(slot < limits.MAX_NET_PLAYERS);
    assert(pp.state[slot] == .active);

    refreshPeerCommand(self, pp, slot);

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
    //
    // The result screen disarms everyone too. A client learns of it a
    // moment late, and may still be shooting.
    const armed = vitals.isAlive(&self.health, slot) and self.match.phase == .live;
    var cmd = pp.last_input_cmd[slot];
    if (!armed) {
        cmd.fire = 0;
        cmd.melee = 0;
        cmd.grenade = 0;
        cmd.reload = 0;
        pp.weapons[slot].burst_remaining = 0;
    }
    const before = pp.players[slot].position;
    pawn.update(&pp.players[slot], &cmd, dt_seconds, self.bvh);
    var room: bodies.Room = undefined;
    bodies.block(&pp.players[slot], before, bodies.enemiesOf(self, slot, &room), self.bvh);
    weapons.equip(&pp.weapons[slot], cmd.weapon);
    weapons.holsterForSwing(&pp.weapons[slot], &cmd, &pp.players[slot]);
    grenade.handle(self, @intCast(slot), &cmd);

    // Fire pipeline, split into leaves so this parent stays a flat
    // per-slot dispatch (CLAUDE rule 5 / rule 6 — push ifs up, fors
    // down). `capsules` is stack scratch passed by pointer (no
    // allocation, CLAUDE rule 2); it is empty on the no-rewind path
    // and `weapons.update` then falls through to world-only hitscan.
    var capsules: [limits.MAX_HIT_CAPSULES]weapons.CapsuleTarget = undefined;
    const capsule_count = buildPeerFireCapsules(self, pp, slot, &cmd, &capsules);

    var weapon_out: weapons.UpdateOutputs = undefined;
    firePeerWeapon(self, pp, slot, &cmd, capsules[0..capsule_count], &weapon_out);

    // Resolve the fire outcome (capsule-hit counter + damage) in a
    // leaf so this parent stays a flat dispatch (CLAUDE rule 5).
    applyPeerHit(self, slot, &weapon_out);
}

fn refreshPeerCommand(self: *SimState, pp: *peers.PeerPlayers, slot: u32) void {
    assert(slot < limits.MAX_NET_PLAYERS);
    // Sim attaches the lookup and its context together or not at all.
    if (self.peer_input_lookup != null) assert(self.peer_input_ctx != null);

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
}

/// Build the lag-comp capsule targets for this peer's fire this tick,
/// gated on "may fire". Returns the count written into `out`; 0 when
/// the peer can't fire (cooldown, no trigger, or dead — the caller
/// already zeroed `cmd.fire` for a dead peer), in which case `out` is
/// left untouched and `weapons.update` falls through to the Pass 7.3
/// world-only hitscan.
///
/// Use the same gate as `weapons.update` so later rounds in a burst
/// still rewind targets after the trigger is released.
fn buildPeerFireCapsules(
    self: *SimState,
    pp: *peers.PeerPlayers,
    slot: u32,
    cmd: *const input_state.FrameCommand,
    out: *[limits.MAX_HIT_CAPSULES]weapons.CapsuleTarget,
) u32 {
    assert(slot < limits.MAX_NET_PLAYERS);
    assert(pp.state[slot] == .active);

    if (!weapons.willFire(&pp.weapons[slot], cmd.fire)) return 0;

    const count = lagcomp.buildLagcompCapsules(self, pp, slot, out);
    assert(count <= limits.MAX_HIT_CAPSULES);
    return count;
}

/// Fire the peer's weapon for this tick against the shared decal /
/// tracer / audio rings, then drain its audio events. The eye + look
/// direction inside `weapons.update` read `&pp.players[slot]`, which
/// the caller just advanced, so the sequence matches the local
/// player's (`pawn.update` → `weapons.update`) in `tickOnce`. Every
/// connected client sees the peer's shot through the same render and
/// audio paths that surface the host's own fire. `capsules` is the
/// rewound target slice (empty on the no-rewind path); `weapons.update`
/// chooses `traceShot` vs `traceShotWithCapsules` by its length,
/// keeping the empty case bit-for-bit identical to Pass 7.3.
fn firePeerWeapon(
    self: *SimState,
    pp: *peers.PeerPlayers,
    slot: u32,
    cmd: *const input_state.FrameCommand,
    capsules: []const weapons.CapsuleTarget,
    out: *weapons.UpdateOutputs,
) void {
    assert(slot < limits.MAX_NET_PLAYERS);
    assert(pp.state[slot] == .active);

    weapons.update(
        &pp.weapons[slot],
        .{
            .player = &pp.players[slot],
            .cmd = cmd,
            .bvh = self.bvh,
            .tick_index = self.tick_index,
            .capsules = capsules,
        },
        .{
            .decals = self.decal_ring,
            .tracers = self.tracer_ring,
        },
        out,
    );
    tick.pushAudioEvents(self.audio_events, out);
}

/// Resolve a peer's fire outcome: bump the lag-comp capsule-hit
/// counter and apply damage when the shot landed on a capsule. The
/// fire gate inside `weapons.update` may have suppressed the shot
/// (cooldown not yet zero, or dead-peer `cmd.fire == 0`), leaving
/// `last_shot_kind == .miss`, in which case both steps are no-ops.
/// The firer id is the peer's connection-slot index, which fits in
/// u8 because `slot < MAX_NET_PLAYERS = 32 < PLAYER_ID_HOST = 0xFE`.
/// CLAUDE rule 11: positive form ("this fire resolved on a capsule").
fn applyPeerHit(
    self: *SimState,
    slot: u32,
    weapon_out: *const weapons.UpdateOutputs,
) void {
    assert(slot < limits.MAX_NET_PLAYERS);
    assert(slot < snapshot.PLAYER_ID_HOST);

    if (weapon_out.last_shot_kind == .capsule) {
        if (self.player_history) |hist| {
            assert(weapon_out.last_shot_capsule_id != weapons.HIT_ID_NONE);
            hist.capsule_hits_total += 1;
        }
    }

    const firer_id_u8: u8 = @intCast(slot);
    damage.applyDamageFromCapsuleHit(self, firer_id_u8, weapon_out);
}
