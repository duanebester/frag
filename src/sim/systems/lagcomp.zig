//! Sim system — lag-compensation capsule packing (Pass 8.7.6–8.7.10).
//!
//! Extracted from `sim/tick.zig`: the
//! functions that build the `CapsuleTarget` arrays a fire is hit-
//! tested against. Two public entry points:
//!
//!   * `buildLagcompCapsules` — a *peer's* rewound fire. Resolves a
//!     `player_history` slot from the firer's reported `view_tick`,
//!     falling back to live capsules when no history is attached
//!     (offline + bots). Called from `peer_input.applyOnePeerInput`.
//!   * `packLivePeerCapsules` — the *host's* live fire. No rewind —
//!     the host's view IS the authoritative state. Called from
//!     `tickOnce`.
//!
//! `appendPlayerHitboxes` is the single place that knows the two-
//! cylinder (body + head) split; the three pack functions route
//! through it so a future pose change lands in one spot (CLAUDE
//! rule 10: don't duplicate state derivation).

const std = @import("std");
const assert = std.debug.assert;

const hog = @import("../../geom/hog.zig");
const limits = @import("../../limits.zig");
const math = @import("../../core/math.zig");
const peers = @import("../peer_players.zig");
const pose_history = @import("../player_history.zig");
const pawn = @import("../../game/player.zig");
const vitals = @import("../health.zig");
const teams = @import("../teams.zig");
const snapshot = @import("../../core/snapshot.zig");
const tick = @import("../tick.zig");
const weapons = @import("../weapons.zig");

const SimState = tick.SimState;

/// Build the capsule target array for one peer's rewound
/// hitscan. Returns the populated entry count; the caller passes
/// `out[0..count]` to `weapons.update` via `UpdateInputs.capsules`.
///
/// Resolution policy:
///   * No `player_history` attached → 0 targets (Pass 7.3
///     fall-back, world-only hit-test).
///   * `last_input_view_tick == 0` → 0 targets (peer hasn't yet
///     received its first snapshot; no rewind requested).
///   * `view_tick` more than `MAX_REWIND_TICKS` back → the oldest
///     tick allowed. The client decides that number, so the server
///     decides how far it counts.
///   * No history yet → 0 targets, bump `out_of_window_drops_total`.
///   * `view_tick` ahead of `latest_tick` → clamp to most-recent
///     recorded slot (steady-state case on sub-RTT-tick latency).
///   * Otherwise → build targets from the matched slot, skipping
///     the firer's own row (identified by `player_ids[i] == slot`).
///
/// CLAUDE rule 5: 38 lines.
pub fn buildLagcompCapsules(
    self: *SimState,
    pp: *peers.PeerPlayers,
    firer_slot: u32,
    out: *[limits.MAX_HIT_CAPSULES]weapons.CapsuleTarget,
) u32 {
    assert(firer_slot < limits.MAX_NET_PLAYERS);
    assert(pp.state[firer_slot] == .active);

    // No-history path: server hasn't attached the ring (offline
    // + bots mode — Pass 7.6) or a test rig is running peer-
    // players without lag-comp. We do **not** fall through to
    // "world only" here because that would prevent a bot from
    // ever damaging the host. Instead, pack the live host +
    // peer capsules (excluding firer) so the bot's fire goes
    // against the current authoritative pose. This is the
    // analogue of `packLivePeerCapsules` for the host's fire,
    // adapted to include the host as a *target* and exclude
    // the firer. CLAUDE rule 11: positive form — "no history
    // means live targets", not "no history means no targets".
    const hist = self.player_history orelse return packLiveCapsulesForPeerFirer(self, pp, firer_slot, out);

    const reported = pp.last_input_view_tick[firer_slot];
    const view_tick = if (reported == 0) 0 else @max(reported, hist.latest_tick -| limits.MAX_REWIND_TICKS);
    const outcome = pose_history.playerHistoryRewind(hist, view_tick);
    const rewind_slot: *const pose_history.PlayerHistorySlot = switch (outcome) {
        .slot => |s| s,
        .clamped => |s| s,
        .no_request => return 0,
        .out_of_window => {
            hist.out_of_window_drops_total += 1;
            return 0;
        },
    };

    // Made it to a valid slot — this fire goes through the rewind
    // path. Bump the counter once per fire regardless of the
    // capsule resolution outcome (a fire against world-only
    // geometry within the rewind window still consulted the
    // ring).
    hist.rewound_fires_total += 1;

    // The firer's connection-slot index fits in `u8` (cap = 32)
    // and never collides with `PLAYER_ID_HOST = 0xFE` because
    // peers can't be the host. CLAUDE rule 18: explicit cast guard.
    assert(firer_slot < snapshot.PLAYER_ID_HOST);
    const firer_id_u8: u8 = @intCast(firer_slot);

    return packCapsulesFromSlot(rewind_slot, self.teams, firer_id_u8, out);
}

/// Everybody as an online client draws them this frame, by wire id. Its
/// simulation holds nobody else, and this lets shots stop at them.
pub const Shown = struct {
    positions: [limits.MAX_PLAYERS]math.Vec3,
    ids: [limits.MAX_PLAYERS]u8,
    count: u32,
};

/// The hit volumes of everybody shown but the firer and its teammates.
pub fn packShownCapsules(shown: *const Shown, table: ?*const teams.Teams, firer_id: u8, out: *[limits.MAX_HIT_CAPSULES]weapons.CapsuleTarget) u32 {
    assert(shown.count <= limits.MAX_PLAYERS);
    assert(firer_id != snapshot.PLAYER_ID_NONE);
    var count: u32 = 0;
    for (shown.positions[0..shown.count], shown.ids[0..shown.count]) |position, id| {
        if (id == firer_id) continue;
        if (teams.allied(table, vitals.healthIndexForId(firer_id), vitals.healthIndexForId(id))) continue;
        appendPlayerHitboxes(out, &count, position, id);
    }
    return count;
}

/// Append one player's two hit volumes — a wide body cylinder and a
/// narrow head cylinder — to `out` at `count.*`, both tagged with the
/// same stable `id` but differing `region`. This is the single place
/// that knows the two-cylinder split; the three pack functions below
/// all route through it so a future pose change (crouch, prone) lands
/// in one spot (CLAUDE rule 10: don't duplicate state derivation).
///
/// Both volumes are `.cylinder`, not `.capsule`: the drawn body
/// (`geom/bot_proxy.zig`) fills the cylinders out to their rims, and an
/// inscribed capsule leaves the rim uncovered. That gap was the
/// "headshots don't always connect" report.
///
/// `centre` is the player's capsule centre (= `position`); the body
/// and head sub-volumes are offset from it by the model constants in
/// `game/player.zig`, so render and hitbox stay in lockstep.
///
/// CLAUDE rule 20: primitive args (a `Vec3` by value is 16 B, under
/// the `*const` threshold) — no `*self`.
pub fn appendPlayerHitboxes(
    out: *[limits.MAX_HIT_CAPSULES]weapons.CapsuleTarget,
    count: *u32,
    centre: math.Vec3,
    id: u32,
) void {
    // Room for both volumes. CLAUDE rule 4 — the array is sized at
    // `MAX_HIT_CAPSULES = 2 * MAX_NET_PLAYERS`, so the worst-case
    // packing (every slot occupied) lands exactly at the cap.
    assert(count.* + 2 <= limits.MAX_HIT_CAPSULES);
    // CLAUDE rule 21 — ids never collide with the no-id sentinel.
    assert(id != @as(u32, snapshot.PLAYER_ID_NONE));

    // Body — wide lower cylinder, 4 shots to kill.
    out[count.*] = .{
        .centre = math.Vec3.init(
            centre.x(),
            centre.y(),
            centre.z() + pawn.BODY_CENTER_Z_OFFSET_M,
        ),
        .height = pawn.BODY_HEIGHT_M,
        .radius = pawn.BODY_RADIUS_M,
        .id = id,
        .region = .body,
        .shape = .cylinder,
    };
    count.* += 1;

    // Head — narrow top cylinder, lethal once the shield is down.
    out[count.*] = .{
        .centre = math.Vec3.init(
            centre.x(),
            centre.y(),
            centre.z() + pawn.HEAD_CENTER_Z_OFFSET_M,
        ),
        .height = pawn.HEAD_HEIGHT_M,
        .radius = pawn.HEAD_RADIUS_M,
        .id = id,
        .region = .head,
        .shape = .cylinder,
    };
    count.* += 1;
}

/// Pass 7.6 — the no-history sister of `packCapsulesFromSlot`.
/// Packs the *live* host capsule plus every active peer
/// (excluding the firer) into `out`. Used when sim has
/// `peer_players` attached but no `player_history` ring — the
/// offline + bots configuration. The host's id is
/// `PLAYER_ID_HOST`; peer ids are their connection-slot index.
///
/// Why not collapse with `packLivePeerCapsules`: that function
/// is called from the host's fire and excludes the host
/// implicitly (the host isn't in `pp`). This function is
/// called from a peer's fire and needs the host *as a target*
/// plus the firer-exclusion. The two have opposite
/// inclusion/exclusion rules, so a shared helper would have to
/// take a discriminating flag — not worth the consolidation
/// when the two leaves are 20 lines each.
///
/// CLAUDE rule 5: 26 lines.
fn packLiveCapsulesForPeerFirer(
    self: *const SimState,
    pp: *const peers.PeerPlayers,
    firer_slot: u32,
    out: *[limits.MAX_HIT_CAPSULES]weapons.CapsuleTarget,
) u32 {
    assert(firer_slot < limits.MAX_NET_PLAYERS);
    assert(pp.state[firer_slot] == .active);

    var count: u32 = 0;
    // Host first. `PLAYER_ID_HOST = 0xFE` never collides with
    // any peer slot index (< 32) — asserted at the snapshot
    // module's comptime block. CLAUDE rule 3. Two volumes
    // (body + head) are appended per call. Only when the host is
    // alive: a dead host is culled from rendering (it stops
    // publishing a drawable pose during its respawn delay), so
    // its hit volume must be culled too. CLAUDE rule 11: positive
    // form ("alive host is a target").
    // A teammate is no target, so shots pass through instead of being
    // wasted on whoever runs in front.
    if (vitals.isAlive(&self.health, vitals.HOST_INDEX) and !teams.allied(self.teams, firer_slot, vitals.HOST_INDEX)) {
        appendPlayerHitboxes(out, &count, self.player.position, @as(u32, snapshot.PLAYER_ID_HOST));
    }

    // Active peers, firer excluded, dead peers excluded — see the
    // liveness rationale on `packLivePeerCapsules` below.
    var slot: u32 = 0;
    while (slot < limits.MAX_NET_PLAYERS) : (slot += 1) {
        if (pp.state[slot] != .active) continue;
        if (slot == firer_slot) continue;
        if (teams.allied(self.teams, firer_slot, slot)) continue;
        if (!vitals.isAlive(&self.health, slot)) continue;
        assert(slot < snapshot.PLAYER_ID_HOST);
        appendPlayerHitboxes(out, &count, pp.players[slot].position, @as(u32, slot));
    }
    return count;
}

/// Append the volumes of a boar in a player's slot. They lie in a row along
/// its body, so unlike a player's they turn with it.
fn appendHogHitboxes(out: *[limits.MAX_HIT_CAPSULES]weapons.CapsuleTarget, count: *u32, boar: *const pawn.Player, id: u32) void {
    comptime assert(limits.MAX_HOGS * hog.VOLUME_COUNT <= limits.MAX_HIT_CAPSULES);
    assert(count.* + hog.VOLUME_COUNT <= out.len);
    assert(id < snapshot.PLAYER_ID_HOST);
    const ground = boar.position.z() + hog.GROUND_Z;
    for (hog.volumes(hog.dipOf(boar.pitch))) |volume| {
        out[count.*] = .{
            .centre = math.Vec3.init(
                boar.position.x() + volume.x * @cos(boar.yaw),
                boar.position.y() + volume.x * @sin(boar.yaw),
                ground + (volume.low + volume.high) * 0.5,
            ),
            .height = volume.high - volume.low,
            .radius = volume.radius,
            .id = id,
            .region = if (volume.head) .head else .body,
            .shape = .cylinder,
        };
        count.* += 1;
    }
}

/// Walk the matched history slot and emit a body + head
/// `CapsuleTarget` pair per active player whose stable id is *not*
/// the firer's. Pure function; primitive args (CLAUDE rule 20).
/// Returns the populated entry count (≤ `2 * (MAX_PLAYERS - 1)`
/// because the firer is excluded and each player contributes two
/// volumes). The volumes' geometry comes from the two-cylinder
/// model constants in `game/player.zig` via `appendPlayerHitboxes`
/// — v1 has only the stand pose, so they're constants. A future
/// crouch pose would carry per-slot height in `PlayerHistorySlot`
/// and be read there.
///
/// CLAUDE rule 5: 22 lines.
fn packCapsulesFromSlot(
    rewind_slot: *const pose_history.PlayerHistorySlot,
    table: ?*const teams.Teams,
    firer_id: u8,
    out: *[limits.MAX_HIT_CAPSULES]weapons.CapsuleTarget,
) u32 {
    assert(rewind_slot.player_count >= 1);
    assert(rewind_slot.player_count <= limits.MAX_PLAYERS);

    var count: u32 = 0;
    var i: u32 = 0;
    while (i < rewind_slot.player_count) : (i += 1) {
        const id = rewind_slot.player_ids[i];
        // Skip the firer's own row — a peer can't shoot itself.
        // (We also defensively skip `PLAYER_ID_NONE`, which
        // should never appear inside [0..player_count) given
        // the writer's contract; the equality test makes that
        // an assertion-equivalent invariant for free.)
        if (id == firer_id) continue;
        if (id == snapshot.PLAYER_ID_NONE) continue;
        // By the sides of now, like the damage that follows.
        if (teams.allied(table, firer_id, vitals.healthIndexForId(id))) continue;

        const p = &rewind_slot.players[i];
        // Cast `id` (a u8 with `PLAYER_ID_HOST = 0xFE` sentinel)
        // up to `u32` for the `CapsuleTarget.id` field. The value
        // round-trips through the hitscan's `ShotHit.capsule_id`
        // back to sim's diagnostic and the damage application path.
        // `appendPlayerHitboxes` asserts the output cap internally.
        appendPlayerHitboxes(out, &count, p.position, @as(u32, id));
    }
    return count;
}

/// Build the capsule target array for the host's *live* fire. No
/// rewind — the host's view IS the authoritative state, so we
/// pack each active peer's current pose. The host's own row is
/// implicitly excluded because `PeerPlayers` only carries peers
/// (the host is `SimState.player`, separate state).
///
/// Returns the populated entry count. The output slice handed to
/// `weapons.update` is `out[0..count]`; empty when no peers are
/// active (single-player / no connections).
///
/// CLAUDE rule 5: 22 lines.
/// CLAUDE rule 20: primitive args bar `*SimState`, which is the
/// least-bad option here because the function reads from
/// `peer_players.{state, players}` and adding two pointer args
/// for `pp.state` / `pp.players` would only push the indirection
/// to the call site.
pub fn packLivePeerCapsules(
    self: *const SimState,
    out: *[limits.MAX_HIT_CAPSULES]weapons.CapsuleTarget,
) u32 {
    const pp = self.peer_players orelse return 0;

    var count: u32 = 0;
    var slot: u32 = 0;
    while (slot < limits.MAX_NET_PLAYERS) : (slot += 1) {
        if (pp.state[slot] != .active) continue;
        // Dead players are culled from rendering (`gfx/peers.zig`
        // skips `health == 0` for the whole respawn delay), so their
        // hit volumes must be culled too. Otherwise an invisible
        // corpse keeps absorbing shots — `applyDamage` no-ops it as
        // `already_dead` while the hit still fires the spark / hit-
        // sound — so a shot at a live bot standing behind (or on top
        // of) a corpse reads as "I'm hitting it but it won't die."
        // CLAUDE rule 10: render and hit-test share one source of
        // truth for "present == alive". `healthIndexForId(slot) ==
        // slot` for every peer, so the slot indexes the HP table
        // directly. CLAUDE rule 11: positive form ("alive peer is a
        // target").
        if (!vitals.isAlive(&self.health, slot)) continue;
        if (teams.allied(self.teams, vitals.HOST_INDEX, slot)) continue;
        // CLAUDE rule 18: explicit cast guard — slot < 32 fits
        // in u8 without alias against `PLAYER_ID_HOST = 0xFE`.
        // `appendPlayerHitboxes` asserts the output cap internally;
        // each active peer contributes a body + head pair.
        assert(slot < snapshot.PLAYER_ID_HOST);
        if (self.hunt) appendHogHitboxes(out, &count, &pp.players[slot], slot) else appendPlayerHitboxes(out, &count, pp.players[slot].position, @as(u32, slot));
    }
    return count;
}
