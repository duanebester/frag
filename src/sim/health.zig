//! Per-player HP table + respawn timing — Phase 8 Pass 8.7.10.
//!
//! The plumbing for shield-based deathmatch:
//!
//!   1. Apply N damage to a target on every capsule-hit shot
//!      (`weapon_out.last_shot_kind == .capsule`).
//!   2. When HP hits 0 the target enters "dead" state — record
//!      the death tick.
//!   3. After the per-player respawn delay (`RESPAWN_DELAY_TICKS`
//!      for humans, `BOT_RESPAWN_DELAY_TICKS` for bots) the dead
//!      slot is ready to respawn. Caller (sim's `tickOnce`) resets
//!      the matching `Player` pose at a fresh spawn and calls
//!      `completeRespawn` to flip HP back to `MAX_HP`.
//!
//! What this module deliberately does NOT do
//! -----------------------------------------
//!   * Picks a spawn point. Sim owns the spawn-picker because the
//!     box-map module is a sim dependency, not a health-table
//!     dependency. The `respawn_count[slot]` field is the only
//!     hook this module exposes for deterministic per-slot
//!     rotation — sim reads it as the picker offset.
//!   * Mutates `Player` or `Weapon` state. Pose / weapon reset
//!     belongs to `peer_players.peerActivate` (peers) or
//!     `player.initInPlace` (host); the two-step API leaves the
//!     state-machine ordering visible at the call site.
//!   * Wires to the wire format. `PlayerSnapshot.health` is filled
//!     by sim's snapshot writer reading from this table; the
//!     wire encoder treats `health: u16` as opaque.
//!
//! Indexing
//! --------
//! The HP table is sized `MAX_NET_PLAYERS + 1`. Index `i` in
//! `[0, MAX_NET_PLAYERS)` corresponds to peer connection slot `i`;
//! index `MAX_NET_PLAYERS` ("HOST_INDEX") corresponds to the
//! server's local player. `healthIndexForId` translates a wire
//! `player_ids[]` byte (peer slot or `PLAYER_ID_HOST = 0xFE`) into
//! the table index — pick a flat-array layout over two separate
//! buffers because the damage path is "look up by id" and the
//! single-table form keeps that as a single lookup.
//!
//! Why inline in `SimState` (not heap-allocated like
//! `PlayerHistory`)
//! -----------------------------------------------------------
//! Total size is under 512 B — under the CLAUDE rule 14 inline
//! threshold, in the same size class as `Weapon` (16 B) which is
//! also inlined. The heap-allocated rings (decal, tracer, audio
//! event, player history) are heap because they're > 50 KiB. A
//! small struct that lives on every sim instance has no good
//! reason to be optional or boxed — it's just state.
//!
//! Allocator: zero. Out-pointer init only (CLAUDE rule 13).
//!
//! Threading: sim-thread only. Damage application happens inside
//! `tickOnce` (which is single-threaded by contract); the snapshot
//! writer reads HP from the same thread that just wrote it. No
//! atomics, no locks.
//!
//! Determinism (Phase 4 Pass 3 replay gate)
//! ----------------------------------------
//! The replay harness builds a sim without any peers — the local
//! player runs through `weapons.update` with `capsules = &.{}`, so
//! `last_shot_kind` is never `.capsule`, so `applyDamage` is never
//! invoked. The HP table sits at `MAX_HP` across all 33 slots for
//! the entire replay, so health cannot cause drift between runs.

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");
const snapshot = @import("../core/snapshot.zig");

// =============================================================================
// Constants
// =============================================================================

/// Halo 2 vitals as one pool: the top `SHIELD_HP` points are the
/// shield, the bottom `BODY_HP` points are the body. One `u16` per
/// player keeps the snapshot field, the wire format, and every
/// `hp == 0` liveness check unchanged; "shields down" is just
/// `hp <= BODY_HP`.
pub const SHIELD_HP: u16 = 70;
pub const BODY_HP: u16 = 45;

/// Starting HP for every player on init / respawn / new connection.
pub const MAX_HP: u16 = SHIELD_HP + BODY_HP;

/// Nine rounds (three clean bursts) strip shields. The next headshot
/// finishes; a body-only kill needs 15 rounds.
pub const DAMAGE_PER_HIT: u16 = 8;

/// The same for a rifle on a hunt. Two bursts into a boar's body kill it, with
/// one round to spare. With a player's numbers it would take five, and it bolts
/// at the first.
pub const HUNT_DAMAGE_PER_HIT: u16 = 24;

/// Ticks after the last damage before vitals start regenerating.
/// 4 s: long enough that breaking line of sight is a commitment, short
/// enough that a won fight leaves you full for the next one.
pub const REGEN_DELAY_TICKS: u32 = limits.SIM_HZ * 4;

/// Ticks per regenerated HP point once regeneration starts. 2 refills
/// an empty pool in 230 ticks (1.8 s). Halo 2 regenerates body health
/// as well as shields, so the whole pool refills.
pub const REGEN_INTERVAL_TICKS: u32 = 2;

/// Ticks between a *human* player's death and respawn-ready.
/// `SIM_HZ * 4 = 512` → 4 seconds at 128 Hz. v1 has no kill-cam,
/// no scoreboard, and no death animation, so this delay is the
/// only beat the player gets to register the death and reorient
/// before a fresh spawn. An earlier pass ran it at 8 s, which
/// felt sluggish once bots populated the arena — you spent more
/// time waiting than playing; 4 s keeps the reorientation beat
/// without stalling the match. Applies to the host and to
/// networked peers (both are humans); AI bots use the shorter
/// `BOT_RESPAWN_DELAY_TICKS` below. No code path depends on the
/// exact value — tests use the symbol, sim's `applyRespawns`
/// gates on it, both scale automatically. The `comptime` block
/// below pins the lower bound (>= 1) so an accidental zero would
/// light up here.
pub const RESPAWN_DELAY_TICKS: u32 = limits.SIM_HZ * 4;

/// Respawn delay for AI bots, distinct from the human
/// `RESPAWN_DELAY_TICKS`. `SIM_HZ * 3 = 384` → 3 seconds at
/// 128 Hz. Bots have no camera to disorient and no scoreboard to
/// read, so they don't need the human reorientation beat — a
/// shorter delay keeps the open box arena populated. It was
/// briefly 2 s, which made a freshly-killed bot pop back almost
/// before its corpse registered; 3 s reads as a deliberate
/// respawn while still keeping pressure on the host. Held at or
/// below the human delay (asserted below) so a bot never lingers
/// dead longer than the player it's fighting.
///
/// Only sim's offline `--bots` path overrides to this value via
/// `SimState.peer_respawn_delay_ticks`; networked peers and the
/// host use `RESPAWN_DELAY_TICKS`. The determinism replay drives
/// sim with no-fire input, so no player ever dies and neither
/// delay affects its byte-for-byte golden output.
pub const BOT_RESPAWN_DELAY_TICKS: u32 = limits.SIM_HZ * 3;

/// Total entries in the HP table: one per peer slot plus one for
/// the server's local player (the "host" slot).
pub const HEALTH_TABLE_SIZE: u32 = limits.MAX_NET_PLAYERS + 1;

/// Index into the HP table for the local player. Picked as
/// `MAX_NET_PLAYERS` (the slot just past the peer range) so peer
/// slot indices map to themselves — no off-by-one for the common
/// case. CLAUDE rule 18: index → count → size conversions are
/// explicit at the call site (this is the "index" form).
pub const HOST_INDEX: u32 = limits.MAX_NET_PLAYERS;

/// In `HealthState.last_attacker`.
const NOBODY: u8 = HEALTH_TABLE_SIZE;

comptime {
    // The host index must lie strictly past every legal peer
    // slot — a peer with index `HOST_INDEX` would shadow the
    // host's HP. CLAUDE rule 11 (positive form).
    assert(HOST_INDEX >= limits.MAX_NET_PLAYERS);
    // And the table must accommodate it.
    assert(HOST_INDEX < HEALTH_TABLE_SIZE);
    // Respawn delay must be at least one tick — a 0-tick delay
    // would let a dead player re-spawn on the same tick they
    // died, racing the snapshot writer.
    assert(RESPAWN_DELAY_TICKS >= 1);
    // Same lower bound for the bot delay, for the same reason.
    assert(BOT_RESPAWN_DELAY_TICKS >= 1);
    // Bots come back at least as fast as humans — the whole point
    // of the separate constant. CLAUDE rule 11: positive form.
    assert(BOT_RESPAWN_DELAY_TICKS <= RESPAWN_DELAY_TICKS);
    // Damage must be positive — `applyDamage(0)` would be a no-op
    // that still bumps the counter.
    assert(DAMAGE_PER_HIT > 0);
    assert(9 * @as(u32, DAMAGE_PER_HIT) >= SHIELD_HP);
    assert(8 * @as(u32, DAMAGE_PER_HIT) < SHIELD_HP);
    assert(14 * @as(u32, DAMAGE_PER_HIT) < MAX_HP);
    assert(15 * @as(u32, DAMAGE_PER_HIT) >= MAX_HP);
    assert(4 * @as(u32, HUNT_DAMAGE_PER_HIT) < MAX_HP);
    assert(5 * @as(u32, HUNT_DAMAGE_PER_HIT) >= MAX_HP);
    // Regeneration must wait at least one tick and must advance.
    assert(REGEN_DELAY_TICKS >= 1);
    assert(REGEN_INTERVAL_TICKS >= 1);
}

// =============================================================================
// DamageOutcome
// =============================================================================

/// Result of one `applyDamage` call. Surfaced as an enum (not a
/// bool) so the caller's `switch` enumerates every state — CLAUDE
/// rule 11 (positive form for every case).
pub const DamageOutcome = enum(u8) {
    /// Target took damage but is still alive (HP > 0).
    alive = 0,
    /// Target's HP transitioned from > 0 to 0 on this hit. The
    /// `death_tick[slot]` field is set; `deaths_total` is bumped.
    killed = 1,
    /// Target was already dead at the start of the call. No HP
    /// change; no counter bumped. Surfaced as a distinct outcome
    /// so the caller can record "wasted shot on a corpse" in a
    /// future diagnostic.
    already_dead = 2,
};

// =============================================================================
// HealthState — flat parallel arrays
// =============================================================================

/// Per-player HP + death-tick + respawn-counter table, plus
/// monotonic damage / death / respawn counters. Inlined into
/// `SimState`; total size under 544 B.
///
/// Field ordering (CLAUDE rule 9): the four parallel arrays
/// first (touched together in the damage path), then the three
/// counters (touched together in the diagnostic line).
pub const HealthState = struct {
    /// Current HP per slot. `0` ↔ "dead". Init at `MAX_HP` for
    /// every slot. Surfaces in `PlayerSnapshot.health` via the
    /// snapshot writer; downstream consumers (HUD, scoreboard)
    /// read the snapshot field, not this array directly.
    hp: [HEALTH_TABLE_SIZE]u16,

    /// The sim tick at which `hp[slot]` last transitioned to 0.
    /// Read by `isRespawnReady` to gate respawn against the
    /// `RESPAWN_DELAY_TICKS` interval. Cleared back to 0 on
    /// `completeRespawn`. The `tick == 0` value is only valid
    /// while `hp != 0` (the alive state); on death, sim
    /// guarantees `tick_index >= 1` (the first published tick is
    /// 1; tick 0 is the empty-snapshot sentinel).
    death_tick: [HEALTH_TABLE_SIZE]u32,
    /// The sim tick of the last damage that left `hp[slot]` alive.
    /// `regenerate` waits `REGEN_DELAY_TICKS` past it before refilling.
    last_damage_tick: [HEALTH_TABLE_SIZE]u32,

    /// Who did that damage, by slot. Nobody (`HEALTH_TABLE_SIZE`) before any,
    /// and once they have left the match or changed sides.
    last_attacker: [HEALTH_TABLE_SIZE]u8,

    /// Per-slot count of completed respawns since init. Among
    /// equally safe spots, `systems/respawn.zig` takes turns by
    /// this count. Wraps at 2^32 — way past v1's session
    /// length.
    respawn_count: [HEALTH_TABLE_SIZE]u32,

    /// Total successful `applyDamage` calls (target was alive at
    /// call time). Surfaced as `[net] dmg=N`. Monotonic; never
    /// reset. Wraps at 2^64 — unreachable in any realistic
    /// session.
    damage_applied_total: u64,

    /// Total `applyDamage` calls that drove HP to 0. Equal to the
    /// number of distinct kills across the table. Surfaced as
    /// `[net] deaths=N`.
    deaths_total: u64,

    /// Total `completeRespawn` calls. Should track
    /// `deaths_total` with a delay of `RESPAWN_DELAY_TICKS` per
    /// kill. Surfaced as `[net] respawns=N`.
    respawns_total: u64,
};

comptime {
    // Algebraic minimum: 33 * 2 + 33 * 4 * 3 + 33 + 24 = 519.
    // Zig field reordering can inflate by a few bytes; bound the
    // size between the minimum and 544 B so a future field add
    // lights up here, not somewhere downstream.
    assert(@sizeOf(HealthState) >= 519);
    assert(@sizeOf(HealthState) < 544);
}

// =============================================================================
// Init
// =============================================================================

/// Reset every slot to a fresh-spawn state: full HP, no death,
/// zero respawns. Out-pointer per CLAUDE rule 13.
///
/// Field-by-field so a future field addition with a non-zero
/// default is a code-review event rather than a silent miss via
/// `@memset`. CLAUDE rule 5: 18 lines.
pub fn healthInitInPlace(self: *HealthState) void {
    var i: u32 = 0;
    while (i < HEALTH_TABLE_SIZE) : (i += 1) {
        self.hp[i] = MAX_HP;
        self.death_tick[i] = 0;
        self.last_damage_tick[i] = 0;
        self.last_attacker[i] = NOBODY;
        self.respawn_count[i] = 0;
    }
    self.damage_applied_total = 0;
    self.deaths_total = 0;
    self.respawns_total = 0;

    // Two assertions per CLAUDE rule 3 — one at each end of the
    // array, plus the counters.
    assert(self.hp[0] == MAX_HP);
    assert(self.hp[HEALTH_TABLE_SIZE - 1] == MAX_HP);
    assert(self.damage_applied_total == 0);
}

// =============================================================================
// Indexing
// =============================================================================

/// Translate a wire `player_ids[]` byte into a `HealthState` table
/// index. `PLAYER_ID_HOST` (0xFE) → `HOST_INDEX`; every other
/// value must be a legal peer slot (< `MAX_NET_PLAYERS`). The
/// `PLAYER_ID_NONE` sentinel (0xFF) is never a valid input — the
/// damage path filters non-capsule shots before reaching here.
///
/// CLAUDE rule 20: primitive args; no `self`.
pub inline fn healthIndexForId(id: u8) u32 {
    if (id == snapshot.PLAYER_ID_HOST) return HOST_INDEX;
    // Two assertions per CLAUDE rule 3: positive bound on
    // peer-slot input, and negation of the no-occupant sentinel.
    assert(id < limits.MAX_NET_PLAYERS);
    assert(id != snapshot.PLAYER_ID_NONE);
    return @as(u32, id);
}

// =============================================================================
// Lifecycle: damage + death
// =============================================================================

/// Apply `damage` HP to the slot identified by `target_id`. Bumps
/// `damage_applied_total`; on transition-to-0 also stamps
/// `death_tick[slot] = tick` and bumps `deaths_total`. Returns
/// the post-call state (`alive` / `killed` / `already_dead`).
///
/// A shot on an `already_dead` target is a no-op — no counter
/// bump, no HP change. The caller (sim's damage application
/// path) treats this as the steady-state case for "trigger held
/// while target is mid-respawn"; the diagnostic counters track
/// "actual hits," not "trigger pulls."
///
/// `tick` is the sim's current tick index (truncated to u32 —
/// `death_tick` is u32-sized because the wire protocol carries
/// tick numbers as u32 anyway, and at 128 Hz u32 wraps after
/// ~388 days).
///
/// CLAUDE rule 5: 22 lines.
pub fn applyDamage(
    self: *HealthState,
    target_id: u8,
    damage: u16,
    tick: u32,
) DamageOutcome {
    // Two preconditions per CLAUDE rule 3.
    assert(damage > 0);
    assert(damage <= MAX_HP);

    const idx = healthIndexForId(target_id);

    // Already-dead branch first — a corpse can't accumulate
    // damage. CLAUDE rule 11: positive form ("if the target is
    // dead").
    if (self.hp[idx] == 0) return DamageOutcome.already_dead;

    self.damage_applied_total += 1;

    // Kill check. Saturating subtract — `damage >= hp[idx]` is
    // the "lethal hit" case.
    if (damage >= self.hp[idx]) {
        self.hp[idx] = 0;
        self.death_tick[idx] = tick;
        self.deaths_total += 1;
        // Post: target is in the dead state with a stamped tick.
        assert(self.hp[idx] == 0);
        assert(self.death_tick[idx] == tick);
        return DamageOutcome.killed;
    }
    self.hp[idx] -= damage;
    self.last_damage_tick[idx] = tick;
    assert(self.hp[idx] > 0);
    return DamageOutcome.alive;
}

/// A fall counts for whoever hurt the victim at most this long before. It
/// covers being thrown over an edge and the way down, and no more.
const FALL_BLAME_TICKS: u32 = 3 * limits.SIM_HZ;

/// Whose doing it is that `slot_index` falls to death at `tick`: whoever hurt
/// them just before, or else their own.
pub fn blameForFall(self: *const HealthState, slot_index: u32, tick: u32) u32 {
    assert(slot_index < HEALTH_TABLE_SIZE);
    assert(isAlive(self, slot_index));
    const attacker = self.last_attacker[slot_index];
    if (attacker == NOBODY) return slot_index;
    if (tick -% self.last_damage_tick[slot_index] > FALL_BLAME_TICKS) return slot_index;
    return attacker;
}

/// `slot_index` is somebody else from now on, or on the other side. What they
/// did before is not held against the new one.
pub fn forgetAttacker(self: *HealthState, slot_index: u32) void {
    assert(slot_index < HEALTH_TABLE_SIZE);
    for (&self.last_attacker) |*attacker| {
        if (attacker.* == slot_index) attacker.* = NOBODY;
    }
    assert(self.last_attacker[slot_index] != slot_index);
}

/// Damage for a headshot on `target_id`: Halo's rule. While the shield
/// holds, a headshot is just a hit; once it is down (`hp <= BODY_HP`),
/// a headshot kills. That makes the fourth burst a precision check.
pub fn headshotDamage(self: *const HealthState, target_id: u8) u16 {
    const idx = healthIndexForId(target_id);
    assert(self.hp[idx] <= MAX_HP);
    const damage: u16 = if (self.hp[idx] <= BODY_HP) MAX_HP else DAMAGE_PER_HIT;
    assert(damage > 0);
    return damage;
}

/// Refill every living slot by one HP every `REGEN_INTERVAL_TICKS`
/// once `REGEN_DELAY_TICKS` have passed since its last damage. Called
/// once per sim tick; 33 slots of integer math, so it costs nothing
/// and stays deterministic. Wrapping subtraction keeps the elapsed
/// count right across a u32 tick wrap.
///
/// Slots before `first_slot` keep their wounds, as boars do.
pub fn regenerate(self: *HealthState, tick: u32, first_slot: u32) void {
    assert(self.hp.len == HEALTH_TABLE_SIZE);
    assert(first_slot <= HOST_INDEX);
    var idx: u32 = first_slot;
    while (idx < HEALTH_TABLE_SIZE) : (idx += 1) {
        const hp = self.hp[idx];
        assert(hp <= MAX_HP);
        if (hp == 0) continue; // Dead: respawn owns the refill.
        if (hp == MAX_HP) continue;
        const elapsed = tick -% self.last_damage_tick[idx];
        if (elapsed < REGEN_DELAY_TICKS) continue;
        if (elapsed % REGEN_INTERVAL_TICKS == 0) self.hp[idx] = hp + 1;
    }
    assert(idx == HEALTH_TABLE_SIZE);
}

// =============================================================================
// Lifecycle: respawn
// =============================================================================

/// Returns `true` iff `slot_index` is currently dead AND the
/// respawn delay has elapsed. Read-only — the caller does the
/// pose reset and then calls `completeRespawn` to commit. CLAUDE
/// rule 11: the two-step API keeps the "ready to respawn" signal
/// and the "respawn committed" mutation distinct.
///
/// The `tick >= death_tick + RESPAWN_DELAY_TICKS` form is
/// safe against tick wraparound: at 128 Hz u32 ticks wrap after
/// ~388 days; we'd see the wraparound only on a never-restarted
/// server, which is not a v1 concern. A future "long-running
/// server" pass would gate on the wrap-aware
/// `(tick - death_tick) >= DELAY` form.
///
/// CLAUDE rule 5: 12 lines.
pub fn isRespawnReady(self: *const HealthState, slot_index: u32, tick: u32) bool {
    return isRespawnReadyWithDelay(self, slot_index, tick, RESPAWN_DELAY_TICKS);
}

/// As `isRespawnReady`, but with an explicit `delay_ticks` so the
/// caller can apply a per-slot respawn cadence. Sim's
/// `applyRespawns` passes `BOT_RESPAWN_DELAY_TICKS` for bot peer
/// slots in offline mode and `RESPAWN_DELAY_TICKS` for the host
/// and networked peers. CLAUDE rule 19 — the delay is explicit at
/// the call site rather than hidden behind a mode flag here.
pub fn isRespawnReadyWithDelay(
    self: *const HealthState,
    slot_index: u32,
    tick: u32,
    delay_ticks: u32,
) bool {
    assert(slot_index < HEALTH_TABLE_SIZE);
    // Three preconditions per CLAUDE rule 3.
    assert(self.hp[slot_index] <= MAX_HP);
    assert(delay_ticks >= 1);
    if (self.hp[slot_index] != 0) return false;
    // hp == 0 → death_tick must have been stamped (and is non-
    // zero because sim's first publishable tick is 1, so death
    // can't happen before tick 1). CLAUDE rule 11 (positive form).
    assert(self.death_tick[slot_index] >= 1);
    return tick >= self.death_tick[slot_index] + delay_ticks;
}

/// Returns `true` iff the slot is currently alive (`hp > 0`).
/// Sim's `tickOnce` and `applyOnePeerInput` gate `weapons.update`
/// on this so a dead player can't fire, emit tracers, or accumulate
/// `shots_fired` during the 8-second respawn window. Without the
/// gate, holding LMB while dead pumps the monotonic counter and
/// confuses render's `last_observed_shots_fired` muzzle-flash
/// watcher across the respawn boundary; with it, the counter
/// stays put at the at-death value and respawn's `weapons.initInPlace`
/// is the only mutation render sees while dead.
///
/// `slot_index` is the `HealthState`-table index, not a wire id;
/// callers translate via `healthIndexForId` first when starting
/// from a `PlayerSnapshot.player_ids[]` byte.
///
/// CLAUDE rule 11: positive form ("is alive") over negated
/// `isDead`. CLAUDE rule 20: primitive `*const self`, no
/// allocation.
pub inline fn isAlive(self: *const HealthState, slot_index: u32) bool {
    assert(slot_index < HEALTH_TABLE_SIZE);
    // Pair of asserts (rule 3): bounds + value-range invariant.
    assert(self.hp[slot_index] <= MAX_HP);
    return self.hp[slot_index] > 0;
}

/// Commit a respawn: flip HP back to `MAX_HP`, clear the death
/// tick, bump the per-slot and global respawn counters. Caller
/// MUST have already reset the matching `Player` pose (peer or
/// host) — this function only manages the HP-table state.
///
/// CLAUDE rule 5: 14 lines.
pub fn completeRespawn(self: *HealthState, slot_index: u32) void {
    assert(slot_index < HEALTH_TABLE_SIZE);
    // Pre: caller must have observed the dead state via
    // `isRespawnReady` immediately before. Asserting positively
    // here makes that contract a single-call invariant.
    assert(self.hp[slot_index] == 0);

    self.hp[slot_index] = MAX_HP;
    self.death_tick[slot_index] = 0;
    self.last_damage_tick[slot_index] = 0;
    self.last_attacker[slot_index] = NOBODY;
    self.respawn_count[slot_index] += 1;
    self.respawns_total += 1;

    // Post: target is alive with a fresh death-tick sentinel.
    assert(self.hp[slot_index] == MAX_HP);
    assert(self.death_tick[slot_index] == 0);
}

/// Reset one slot to a fresh-spawn state without touching the
/// counters. Used by the engine in `reconcilePeerPlayers`: a
/// peer that newly connects starts at full HP regardless of
/// what the slot held from a prior session. Also used in tests.
///
/// Distinct from `completeRespawn`:
///   * `healthResetSlot` is the "new connection / first init"
///     path. No counter bumps.
///   * `completeRespawn` is the "post-death respawn" path. Bumps
///     `respawns_total` and the per-slot counter.
///
/// CLAUDE rule 5: 8 lines.
pub fn healthResetSlot(self: *HealthState, slot_index: u32) void {
    assert(slot_index < HEALTH_TABLE_SIZE);
    self.hp[slot_index] = MAX_HP;
    self.death_tick[slot_index] = 0;
    self.last_damage_tick[slot_index] = 0;
    self.last_attacker[slot_index] = NOBODY;
    // respawn_count[slot] is intentionally NOT reset — keeping
    // the per-slot counter monotonic across connect/disconnect
    // cycles ensures the spawn-picker keeps rotating even after
    // a slot reuse, which avoids a peer always coming back at
    // the same spawn point after a reconnect.
    assert(self.hp[slot_index] == MAX_HP);
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "init: every slot starts at MAX_HP with zero counters" {
    var h: HealthState = undefined;
    healthInitInPlace(&h);
    var i: u32 = 0;
    while (i < HEALTH_TABLE_SIZE) : (i += 1) {
        try testing.expectEqual(MAX_HP, h.hp[i]);
        try testing.expectEqual(@as(u32, 0), h.death_tick[i]);
        try testing.expectEqual(@as(u32, 0), h.respawn_count[i]);
    }
    try testing.expectEqual(@as(u64, 0), h.damage_applied_total);
    try testing.expectEqual(@as(u64, 0), h.deaths_total);
    try testing.expectEqual(@as(u64, 0), h.respawns_total);
}

test "headshotDamage: a hit while shielded, a kill once the shield is down" {
    // Eight rounds leave 6 shield points; the ninth breaks the shield
    // but does not get the headshot bonus. The tenth can kill.
    var h: HealthState = undefined;
    healthInitInPlace(&h);
    for (1..9) |tick| _ = applyDamage(&h, 0, DAMAGE_PER_HIT, @intCast(tick));
    try testing.expectEqual(DamageOutcome.alive, applyDamage(&h, 0, headshotDamage(&h, 0), 9));
    try testing.expectEqual(@as(u16, 43), h.hp[0]);
    const outcome = applyDamage(&h, 0, headshotDamage(&h, 0), 10);
    try testing.expectEqual(DamageOutcome.killed, outcome);
}

test "regenerate: waits the delay, refills one HP per interval, stops at full" {
    // Goal: pin the regen timing. Methodology: damage at tick 10, then
    // check one tick before the delay ends (no change), the first
    // regen tick (+1), and a tick far past the refill (exactly
    // MAX_HP, never over). Dead slots must not regenerate.
    var h: HealthState = undefined;
    healthInitInPlace(&h);
    _ = applyDamage(&h, 0, DAMAGE_PER_HIT, 10);
    _ = applyDamage(&h, 1, MAX_HP, 10);
    const damaged = MAX_HP - DAMAGE_PER_HIT;
    var tick: u32 = 11;
    while (tick < 10 + REGEN_DELAY_TICKS) : (tick += 1) regenerate(&h, tick, 0);
    try testing.expectEqual(damaged, h.hp[0]);
    // Another hit just before recovery pushes the start back a full delay.
    _ = applyDamage(&h, 0, DAMAGE_PER_HIT, tick - 1);
    regenerate(&h, tick, 0);
    const twice_damaged = damaged - DAMAGE_PER_HIT;
    try testing.expectEqual(twice_damaged, h.hp[0]);
    const restart_tick = tick - 1 + REGEN_DELAY_TICKS;
    while (tick < restart_tick) : (tick += 1) regenerate(&h, tick, 0);
    regenerate(&h, tick, 0);
    try testing.expectEqual(twice_damaged + 1, h.hp[0]);
    regenerate(&h, tick + 1, 0);
    try testing.expectEqual(twice_damaged + 1, h.hp[0]);
    tick += 2;
    const refill_end = restart_tick + 2 * DAMAGE_PER_HIT * REGEN_INTERVAL_TICKS + 64;
    while (tick < refill_end) : (tick += 1) regenerate(&h, tick, 0);
    try testing.expectEqual(MAX_HP, h.hp[0]);
    try testing.expectEqual(@as(u16, 0), h.hp[1]);
}

test "healthIndexForId: peer slot maps to itself; HOST maps to HOST_INDEX" {
    try testing.expectEqual(@as(u32, 0), healthIndexForId(0));
    try testing.expectEqual(@as(u32, 1), healthIndexForId(1));
    try testing.expectEqual(@as(u32, limits.MAX_NET_PLAYERS - 1), healthIndexForId(@intCast(limits.MAX_NET_PLAYERS - 1)));
    try testing.expectEqual(HOST_INDEX, healthIndexForId(snapshot.PLAYER_ID_HOST));
}

test "applyDamage: a sub-lethal hit reduces HP and returns .alive" {
    var h: HealthState = undefined;
    healthInitInPlace(&h);

    const outcome = applyDamage(&h, 0, DAMAGE_PER_HIT, 1);
    try testing.expectEqual(DamageOutcome.alive, outcome);
    try testing.expectEqual(MAX_HP - DAMAGE_PER_HIT, h.hp[0]);
    try testing.expectEqual(@as(u32, 0), h.death_tick[0]);
    try testing.expectEqual(@as(u64, 1), h.damage_applied_total);
    try testing.expectEqual(@as(u64, 0), h.deaths_total);
}

test "applyDamage: lethal hit zeroes HP, stamps death_tick, returns .killed" {
    var h: HealthState = undefined;
    healthInitInPlace(&h);

    // Fourteen body hits leave 3 HP; the fifteenth is lethal.
    for (1..15) |tick| _ = applyDamage(&h, 0, DAMAGE_PER_HIT, @intCast(tick));
    try testing.expectEqual(@as(u16, 3), h.hp[0]);

    const outcome = applyDamage(&h, 0, DAMAGE_PER_HIT, 15);
    try testing.expectEqual(DamageOutcome.killed, outcome);
    try testing.expectEqual(@as(u16, 0), h.hp[0]);
    try testing.expectEqual(@as(u32, 15), h.death_tick[0]);
    try testing.expectEqual(@as(u64, 15), h.damage_applied_total);
    try testing.expectEqual(@as(u64, 1), h.deaths_total);
}

test "applyDamage: damage exceeding remaining HP still saturates to 0 (no underflow)" {
    var h: HealthState = undefined;
    healthInitInPlace(&h);

    // Damage value equal to MAX_HP kills outright on the first hit.
    const outcome = applyDamage(&h, 0, MAX_HP, 7);
    try testing.expectEqual(DamageOutcome.killed, outcome);
    try testing.expectEqual(@as(u16, 0), h.hp[0]);
    try testing.expectEqual(@as(u32, 7), h.death_tick[0]);
}

test "applyDamage: already-dead target returns .already_dead and bumps no counter" {
    var h: HealthState = undefined;
    healthInitInPlace(&h);

    _ = applyDamage(&h, 0, MAX_HP, 10);
    const before_dmg = h.damage_applied_total;
    const before_deaths = h.deaths_total;
    const before_death_tick = h.death_tick[0];

    const outcome = applyDamage(&h, 0, DAMAGE_PER_HIT, 11);
    try testing.expectEqual(DamageOutcome.already_dead, outcome);
    try testing.expectEqual(@as(u16, 0), h.hp[0]);
    try testing.expectEqual(before_dmg, h.damage_applied_total);
    try testing.expectEqual(before_deaths, h.deaths_total);
    // death_tick must not move on a wasted shot on a corpse.
    try testing.expectEqual(before_death_tick, h.death_tick[0]);
}

test "applyDamage: HOST slot routes through HOST_INDEX (separate from peer 0)" {
    var h: HealthState = undefined;
    healthInitInPlace(&h);

    _ = applyDamage(&h, 0, DAMAGE_PER_HIT, 1); // peer 0
    _ = applyDamage(&h, snapshot.PLAYER_ID_HOST, DAMAGE_PER_HIT * 2, 1); // host

    try testing.expectEqual(@as(u16, MAX_HP - DAMAGE_PER_HIT), h.hp[0]);
    try testing.expectEqual(@as(u16, MAX_HP - 2 * DAMAGE_PER_HIT), h.hp[HOST_INDEX]);
    // Other peer slots untouched.
    try testing.expectEqual(MAX_HP, h.hp[1]);
}

test "isRespawnReady: alive slot returns false regardless of tick" {
    var h: HealthState = undefined;
    healthInitInPlace(&h);
    try testing.expect(!isRespawnReady(&h, 0, 0));
    try testing.expect(!isRespawnReady(&h, 0, 1_000_000));
}

test "isRespawnReady: false on the death tick; true after the delay; true forever after" {
    var h: HealthState = undefined;
    healthInitInPlace(&h);
    _ = applyDamage(&h, 0, MAX_HP, 100);
    // Same tick — not ready.
    try testing.expect(!isRespawnReady(&h, 0, 100));
    // One tick after death — not yet.
    try testing.expect(!isRespawnReady(&h, 0, 101));
    // delay - 1 tick after — not yet.
    try testing.expect(!isRespawnReady(&h, 0, 100 + RESPAWN_DELAY_TICKS - 1));
    // Exactly the delay — ready (inclusive).
    try testing.expect(isRespawnReady(&h, 0, 100 + RESPAWN_DELAY_TICKS));
    // Far future — still ready (never times out without commit).
    try testing.expect(isRespawnReady(&h, 0, 100 + RESPAWN_DELAY_TICKS + 10_000));
}

test "completeRespawn: restores HP, clears death_tick, bumps counters" {
    var h: HealthState = undefined;
    healthInitInPlace(&h);
    _ = applyDamage(&h, 0, MAX_HP, 100);

    completeRespawn(&h, 0);
    try testing.expectEqual(MAX_HP, h.hp[0]);
    try testing.expectEqual(@as(u32, 0), h.death_tick[0]);
    try testing.expectEqual(@as(u32, 1), h.respawn_count[0]);
    try testing.expectEqual(@as(u64, 1), h.respawns_total);
}

test "respawn cycle: die → wait → respawn → die again rotates respawn_count" {
    var h: HealthState = undefined;
    healthInitInPlace(&h);

    // First death.
    _ = applyDamage(&h, 0, MAX_HP, 100);
    try testing.expect(isRespawnReady(&h, 0, 100 + RESPAWN_DELAY_TICKS));
    completeRespawn(&h, 0);
    try testing.expectEqual(@as(u32, 1), h.respawn_count[0]);

    // Now take normal damage — back to the alive state.
    _ = applyDamage(&h, 0, DAMAGE_PER_HIT, 200);
    try testing.expectEqual(@as(u16, MAX_HP - DAMAGE_PER_HIT), h.hp[0]);

    // Second death.
    _ = applyDamage(&h, 0, MAX_HP, 300);
    completeRespawn(&h, 0);
    try testing.expectEqual(@as(u32, 2), h.respawn_count[0]);
    try testing.expectEqual(@as(u64, 2), h.respawns_total);
    try testing.expectEqual(@as(u64, 2), h.deaths_total);
}

test "healthResetSlot: resets HP/death_tick but preserves respawn_count" {
    var h: HealthState = undefined;
    healthInitInPlace(&h);
    _ = applyDamage(&h, 0, MAX_HP, 100);
    completeRespawn(&h, 0);
    // After one death+respawn cycle, respawn_count[0] == 1.
    try testing.expectEqual(@as(u32, 1), h.respawn_count[0]);

    // Simulate a peer disconnect+reconnect — engine calls
    // healthResetSlot on the new connection.
    _ = applyDamage(&h, 0, DAMAGE_PER_HIT, 200); // some damage mid-session
    healthResetSlot(&h, 0);

    try testing.expectEqual(MAX_HP, h.hp[0]);
    try testing.expectEqual(@as(u32, 0), h.death_tick[0]);
    // respawn_count carries forward across reconnects — that's
    // the documented behaviour (keeps the spawn picker rotating
    // across slot reuse).
    try testing.expectEqual(@as(u32, 1), h.respawn_count[0]);
}

test "damage on every slot is independent" {
    var h: HealthState = undefined;
    healthInitInPlace(&h);

    // Damage each peer slot once with a unique amount; verify
    // none of the unrelated slots move.
    var slot: u32 = 0;
    while (slot < limits.MAX_NET_PLAYERS) : (slot += 1) {
        _ = applyDamage(&h, @intCast(slot), DAMAGE_PER_HIT, 1);
    }
    // Every peer slot should now be at MAX_HP - DAMAGE_PER_HIT.
    slot = 0;
    while (slot < limits.MAX_NET_PLAYERS) : (slot += 1) {
        try testing.expectEqual(@as(u16, MAX_HP - DAMAGE_PER_HIT), h.hp[slot]);
    }
    // Host slot untouched.
    try testing.expectEqual(MAX_HP, h.hp[HOST_INDEX]);
    try testing.expectEqual(@as(u64, limits.MAX_NET_PLAYERS), h.damage_applied_total);
}
