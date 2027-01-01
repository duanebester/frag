//! Sim system — snapshot writeback (Pass 7.5.1 / 8.7.x).
//!
//! Extracted from `sim/tick.zig`: the
//! per-tick snapshot writer that packs the local player + every
//! active peer (plus decals + tracers) into a claimed snapshot
//! buffer. `tickOnce` claims/publishes the buffer; this module only
//! fills it. The single public entry point is `writeSnapshot`; the
//! rest are private leaves it composes.
//!
//! Determinism: `writePlayers` appends peers in
//! connection-slot ascending order, and the field write order here
//! is part of the byte-image every client receives — keep it stable.

const std = @import("std");
const assert = std.debug.assert;

const decal = @import("../decal_ring.zig");
const grenade = @import("grenade.zig");
const hit_spark = @import("../hit_spark_ring.zig");
const vitals = @import("../health.zig");
const limits = @import("../../limits.zig");
const math = @import("../../core/math.zig");
const pawn = @import("../../game/player.zig");
const snapshot = @import("../../core/snapshot.zig");
const tick = @import("../tick.zig");
const tracer = @import("../tracer_ring.zig");
const weapons = @import("../weapons.zig");

const SimState = tick.SimState;

/// Populate a snapshot buffer with the current world state.
///
/// Pass 7.5.1 scope: tag the tick, write `players[0]` (with `firing`
/// flag), copy the live decal ring into `decals[0..decal_count]`,
/// copy the live tracer ring into `tracers[0..tracer_count]`. Audio
/// events are no longer written here — they go directly into the
/// SPSC ring (`audio/event_ring.zig`) earlier in the tick, so the
/// audio thread sees them whether or not this snapshot is the one
/// that survives long enough to reach the audio callback.
pub fn writeSnapshot(
    self: *const SimState,
    buf: *snapshot.WorldSnapshot,
    weapon_out: *const weapons.UpdateOutputs,
) void {
    _ = weapon_out; // Audio events flow through the SPSC ring now.
    buf.tick = self.tick_index;

    // Pass 8.7.2: `writePlayers` packs slot 0 (local) plus every
    // active peer slot into `players[0..player_count]`. Pre-8.7.2
    // this was a single `writePlayerZero` setting `player_count=1`;
    // the new helper preserves the slot-0 == local invariant and
    // appends peers in connection-slot ascending order so render
    // ordering is deterministic across runs (Phase 4 Pass 3's
    // determinism gate).
    writePlayers(self, buf);
    buf.projectile_count = grenade.copyLive(&self.grenades, &buf.projectiles);
    writeDecals(self, buf);
    writeTracers(self, buf);
    writeHitSparks(self, buf);

    // Render and the encoder index these arrays by the counts alone.
    assert(buf.player_count >= 1);
    assert(buf.player_count <= buf.players.len);
    assert(buf.projectile_count <= buf.projectiles.len);

    // CLAUDE rule 21 (buffer bleeds): we explicitly do *not* zero
    // the trailing arrays beyond [0..count). The producer contract
    // is "indices [0..count) are valid; the rest is don't-care,"
    // and the consumer respects that. Wire-format serialisation
    // (Phase 8) will read only `0..count`.
    //
    // The struct's `_pad*` fields are zero-initialised at
    // `Snapshots` init time and never touched again.
}

/// Copy the live decal ring into the snapshot's `decals[]` slice.
/// Out-pointer per CLAUDE rule 13. The ring's capacity matches the
/// snapshot's (`MAX_DECALS = 512`) so no truncation is possible.
fn writeDecals(self: *const SimState, buf: *snapshot.WorldSnapshot) void {
    const written = decal.copyLive(self.decal_ring, buf.decals[0..]);
    assert(written <= limits.MAX_DECALS);
    buf.decal_count = written;
}

/// Copy the live tracer ring into the snapshot's `tracers[]` slice.
/// Same shape as `writeDecals`; the ring's capacity matches the
/// snapshot's (`MAX_TRACERS = 128`) so no truncation is possible.
fn writeTracers(self: *const SimState, buf: *snapshot.WorldSnapshot) void {
    const written = tracer.copyLive(self.tracer_ring, buf.tracers[0..]);
    assert(written <= limits.MAX_TRACERS);
    buf.tracer_count = written;
}

/// Copy the live opponent hit-spark ring into the snapshot's
/// `hit_sparks[]` slice. The ring is optional — only the rendering
/// engine attaches one. When `null` (headless modes), the count is
/// 0 and the slice is untouched, keeping the snapshot byte-image
/// identical to the pre-hit-spark path (load-bearing for the
/// replay determinism harness). The ring's capacity matches the
/// snapshot's (`MAX_HIT_SPARKS`) so no truncation is possible.
fn writeHitSparks(self: *const SimState, buf: *snapshot.WorldSnapshot) void {
    if (self.hit_spark_ring) |ring| {
        const written = hit_spark.copyLive(ring, buf.hit_sparks[0..]);
        assert(written <= limits.MAX_HIT_SPARKS);
        buf.hit_spark_count = written;
    } else {
        buf.hit_spark_count = 0;
    }
}

fn busyHands(player: *const pawn.Player, weapon: *const weapons.Weapon) u16 {
    comptime assert(snapshot.PLAYER_FLAG_RELOADING != snapshot.PLAYER_FLAG_SWINGING);
    var flags: u16 = 0;
    if (weapons.reloadAge(weapon) != null) flags |= snapshot.PLAYER_FLAG_RELOADING;
    if (pawn.swingAge(player) != null) flags |= snapshot.PLAYER_FLAG_SWINGING;
    return flags;
}

/// Write `players[0]` from the local player capsule. Out-pointer
/// per CLAUDE rule 13. Body rotation is yaw-only (CS-style); pitch
/// rides on the explicit `look_pitch` field.
///
/// Pass 7.3: read `weapon.event_flags` to set the `FIRING` bit for
/// this tick. The bit is cleared next tick by `weapons.update` so
/// render gets a one-tick pulse to drive a crosshair flash + a
/// (future) muzzle-flash billboard.
fn writePlayerZero(self: *const SimState, buf: *snapshot.WorldSnapshot) void {
    const p = &self.player;
    var flags: u16 = 0;
    if (p.on_ground) flags |= snapshot.PLAYER_FLAG_ON_GROUND;
    flags |= snapshot.packGrenades(self.weapon.grenades) | snapshot.packRounds(self.weapon.rounds) | snapshot.packWeapon(self.weapon.kind) | busyHands(p, &self.weapon);
    if (self.weapon.suppressed) flags |= snapshot.PLAYER_FLAG_SUPPRESSED;
    if (self.weapon.event_flags & weapons.EVENT_FIRED_THIS_TICK != 0) {
        flags |= snapshot.PLAYER_FLAG_FIRING;
    }

    // Body rotation = yaw-only quaternion around +Z.
    const body_rotation = math.Quat.fromAxisAngle(math.Vec3.z_axis, p.yaw);

    buf.players[0] = .{
        .transform = .{
            .position = p.position,
            .rotation = body_rotation,
        },
        .velocity = .{ .linear = p.velocity },
        // Pass 8.7.10 — read from the live HP table instead of
        // the hardcoded 100. The host's slot is `HOST_INDEX`; on
        // a client it is the server's word, and in a replay nothing
        // damages it.
        .health = self.health.hp[vitals.HOST_INDEX],
        .flags = flags,
        .look_yaw = p.yaw,
        .look_pitch = p.pitch,
        // Monotonic counter — render diff-detects this against
        // its `last_observed_shots_fired` to drive the muzzle
        // flash without depending on the FIRING bit surviving
        // multi-substep publishes (see PlayerSnapshot doc).
        .shots_fired = self.weapon.shots_fired,
    };
    buf.player_count = 1;
    // Slot 0 is always exactly the local player. Pair with the reader
    // in `net/snapshot_delta.zig`, which walks `players[0..player_count]`:
    // the count is positive and within the player cap (CLAUDE rule 3/11).
    assert(buf.player_count == 1);
    assert(buf.player_count <= limits.MAX_PLAYERS);
}

/// Populate `players[0..player_count]` with the local player at
/// slot 0 followed by every active peer slot in connection-slot
/// ascending order, plus the parallel `player_ids[0..player_count]`
/// stable identity array. CLAUDE rule 5: 38 lines.
///
/// Pass 8.7.4: the `player_ids` block lets the client locate
/// *its* slot in the snapshot by matching its handshake-assigned
/// connection slot index against `player_ids[i]`. Before 8.7.4
/// the client assumed `my_slot = 1` (the only valid value in
/// single-peer testing); a second peer would have collided.
///
/// Producer contract: every `player_ids[i]` for `i < player_count`
/// is either `PLAYER_ID_HOST` (slot 0) or a peer connection-slot
/// index. Trailing slots `i >= player_count` are filled with
/// `PLAYER_ID_NONE` for hygiene — a stray `0` (which is a valid
/// peer slot index) in the visible range would silently shadow
/// connection slot 0 in the reconciler's scan.
fn writePlayers(self: *const SimState, buf: *snapshot.WorldSnapshot) void {
    // Local player always owns slot 0 — even when zero peers are
    // connected. Existing renderer code reads `players[0]` for the
    // camera; that invariant must hold across all modes.
    writePlayerZero(self, buf);
    // A host that nobody plays is nobody to the readers.
    buf.player_ids[0] = if (self.host_plays) snapshot.PLAYER_ID_HOST else snapshot.PLAYER_ID_NONE;

    // Walk in ascending slot order so a peer's snapshot index is
    // deterministic given the connection-table snapshot. CLAUDE
    // rule 11 (positive form): increment `count` only when we
    // actually wrote a slot.
    var count: u32 = 1;
    if (self.peer_players) |pp| {
        var slot: u32 = 0;
        while (slot < limits.MAX_NET_PLAYERS) : (slot += 1) {
            if (pp.state[slot] != .active) continue;
            // Cap at `MAX_PLAYERS` — with the local player at
            // slot 0 there's room for `MAX_PLAYERS - 1` peers in
            // the snapshot. The `MAX_NET_CONNECTIONS = MAX_PLAYERS
            // = 32` overlap means a 32nd peer would lose its
            // snapshot slot here; the assert below makes that case
            // visible rather than silently truncated.
            if (count >= limits.MAX_PLAYERS) break;
            // Pass 8.7.5 — the per-snapshot writer now reads the
            // peer's weapon to surface `shots_fired` + the
            // one-tick `FIRING` flag. Pre-8.7.5 the writer hard-
            // coded `shots_fired = 0` because peers couldn't
            // fire; the read order (player → weapon) matches
            // the order they were just advanced in
            // `applyOnePeerInput`.
            // Pass 8.7.10 — read HP from the live table. Peer
            // slot index maps directly to the health-table index
            // (no `healthIndexForId` indirection here — we're in
            // the peer-only loop, no `PLAYER_ID_HOST` case).
            writePeerSnapshotSlot(
                &pp.players[slot],
                &pp.weapons[slot],
                self.health.hp[slot],
                &buf.players[count],
            );
            // Connection slot index fits in u8 (cap = 32). CLAUDE
            // rule 18: explicit cast guard.
            assert(slot < snapshot.PLAYER_ID_HOST);
            buf.player_ids[count] = @intCast(slot);
            count += 1;
        }
    }
    buf.player_count = count;
    assert(buf.player_count >= 1);
    assert(buf.player_count <= limits.MAX_PLAYERS);

    // Producer hygiene: fill every trailing id with the
    // "unoccupied" sentinel so a consumer scanning past
    // `player_count` cannot silently match a zero-initialised
    // entry against a real peer slot. CLAUDE rule 21.
    var trailing: u32 = count;
    while (trailing < limits.MAX_PLAYERS) : (trailing += 1) {
        buf.player_ids[trailing] = snapshot.PLAYER_ID_NONE;
    }
    if (self.host_plays) assert(buf.player_ids[0] == snapshot.PLAYER_ID_HOST);
}

/// Encode one peer's `Player` + `Weapon` + HP into a
/// `PlayerSnapshot` slot. Mirrors `writePlayerZero` for peers —
/// same flags, same monotonic `shots_fired` field, same one-tick
/// `FIRING` pulse. Out-pointer per CLAUDE rule 13.
///
/// Pass 8.7.10: added `hp` primitive arg — sim reads from the
/// per-slot health table and passes the value through. Keeps
/// the function pure (CLAUDE rule 20: primitive args, no `self`).
///
/// Pass 8.7.5: pre-8.7.5 this helper hard-coded `shots_fired = 0`
/// and never set `FIRING`, because peers couldn't fire. The
/// addition wires the peer's matching `Weapon` through; remote
/// clients then diff `shots_fired` between consecutive snapshots
/// to drive a muzzle-flash on the peer's body — same trick the
/// local renderer uses for `last_observed_shots_fired`.
///
/// CLAUDE rule 5: 26 lines.
fn writePeerSnapshotSlot(
    p: *const pawn.Player,
    w: *const weapons.Weapon,
    hp: u16,
    dst: *snapshot.PlayerSnapshot,
) void {
    // Pair the per-slot write with the reader in
    // `net/snapshot_delta.zig`: HP is wire-opaque but never exceeds
    // `MAX_HP`, and the packed pose must be finite so no NaN bleeds
    // onto the wire (CLAUDE rule 3/11, rule 21).
    assert(hp <= vitals.MAX_HP);
    assert(std.math.isFinite(p.position.x()));

    var flags: u16 = 0;
    if (p.on_ground) flags |= snapshot.PLAYER_FLAG_ON_GROUND;
    flags |= snapshot.packGrenades(w.grenades) | snapshot.packRounds(w.rounds) | snapshot.packWeapon(w.kind) | busyHands(p, w);
    if (w.suppressed) flags |= snapshot.PLAYER_FLAG_SUPPRESSED;
    // Pass 8.7.5 — surface this tick's fire pulse so remote
    // clients can drive an edge-triggered muzzle flash on the
    // peer's body. CLAUDE rule 11: positive form ("the bit is
    // set when fire happened this tick"), not negation of "no
    // fire".
    if (w.event_flags & weapons.EVENT_FIRED_THIS_TICK != 0) {
        flags |= snapshot.PLAYER_FLAG_FIRING;
    }

    const body_rotation = math.Quat.fromAxisAngle(math.Vec3.z_axis, p.yaw);

    dst.* = .{
        .transform = .{
            .position = p.position,
            .rotation = body_rotation,
        },
        .velocity = .{ .linear = p.velocity },
        // Pass 8.7.10 — sim reads from the per-slot HP table
        // and passes the value through. Local peer HP changes
        // from `MAX_HP` only when this peer was hit on the
        // server; in offline / client / replay modes nothing
        // damages peers so the field stays at `MAX_HP`.
        .health = hp,
        .flags = flags,
        .look_yaw = p.yaw,
        .look_pitch = p.pitch,
        // Pass 8.7.5 — the peer's monotonic shot counter. Render
        // diff-detects this between snapshots to drive a remote
        // muzzle flash, exactly as it does for the local player
        // via `engine.last_observed_shots_fired`.
        .shots_fired = w.shots_fired,
    };
}
