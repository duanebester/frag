//! Per-peer Player simulation state — Phase 8 Pass 8.7.2.
//!
//! Holds one `Player` capsule per net connection slot, plus a cached
//! "last seen input" so a single dropped UDP packet doesn't freeze a
//! peer mid-stride. Sim's tick loop walks the active slots after the
//! local player update; the input lookup is delegated to a callback
//! that the engine wires to `net.netLookupInputForSim` in server mode.
//!
//! Why a separate struct (and not "ECS entities with a Player component")
//! ----------------------------------------------------------------------
//! Three reasons:
//!
//!   * `Player` is a wire-format-stable 64 B `extern struct`. Stuffing
//!     it into an ECS chunk would force the snapshot writer to
//!     resolve a per-archetype chunk base every tick, buying us
//!     nothing because we already have an O(1) connection-slot index.
//!
//!   * Connection slot ↔ peer player is an identity mapping owned by
//!     the net layer. The ECS doesn't know about connection slots and
//!     would need an auxiliary map; this module *is* that map, kept
//!     trivially flat.
//!
//!   * Lifecycle (`active` / `inactive`) tracks transport connection
//!     state. The transport already has its own four-state lifecycle
//!     machine (`net/connection.zig`); mirroring just the
//!     "sim should be running this peer" bit inline keeps the two in
//!     lock-step without an indirection.
//!
//! Per-slot storage:
//!   * 64 B `Player` capsule (position, velocity, yaw/pitch, on_ground)
//!   *  1 B `PeerSlotState`
//!   * 32 B `last_input_cmd` (`FrameCommand`)
//!   *  4 B `last_input_tick`
//!   *  4 B `last_input_view_tick` (Pass 8.7.7; rewind target tick)
//!   * 16 B `Weapon` state (Pass 8.7.5; cooldown + shots_fired +
//!         per-tick event flags)
//!
//! Total per slot ≈ 124 B; × 32 slots ≈ 3.9 KiB. Under the CLAUDE
//! rule 14 inline threshold, but the engine still heap-allocates one
//! for two reasons: (a) symmetric with how every other "few-KiB"
//! sim-state ring is owned (DecalRing, TracerRing, AudioEventRing);
//! (b) makes the `?*PeerPlayers` lifetime story trivial for sim's
//! test rigs that don't need it at all.
//!
//! Allocator: zero. The struct is value-typed; callers handle
//! allocation. Both `peerPlayersInitInPlace` and the activate /
//! deactivate paths are pure.
//!
//! Threading: same as sim — main thread only. The input lookup
//! callback reads from `net.input_rings` which the same thread also
//! writes (via `serverHandler` in `netTick`). No locks.
//!
//! Snapshot slot mapping (consumer-side note)
//! -----------------------------------------
//! The local (host) player owns snapshot slot 0. Active peer slots
//! are packed *compactly* into `players[1..player_count]` in
//! connection-slot ascending order — not into slot `connection +1`.
//! Compact packing keeps `player_count` matching the count actually
//! written, which is what `snapshot_delta.zig` and downstream
//! consumers expect.
//!
//! The trade-off (slot index not stable across connect / disconnect)
//! is resolved in Pass 8.7.4 by the parallel `player_ids[]` array on
//! `WorldSnapshot` — each entry's stable identity is its server-side
//! connection slot index (or `PLAYER_ID_HOST` for slot 0). The
//! client's reconciler scans `player_ids[]` per snapshot to find
//! *its* slot, so a peer with a lower connection slot disconnecting
//! mid-session doesn't silently shift the client's reconcile target.
//! `writePlayers` in `sim/tick.zig` is the producer; the consumer
//! is `net/client.zig`'s file-private `findMySlotByClientId`. CLAUDE
//! rule 16: stating
//! the seam closure so a reader doesn't go hunting for the
//! deferred TODO.
//!
//! Spawn policy
//! ------------
//! Peers spawn at one of the box-map's spawn points, chosen by
//! `slot % maps.active.spawns.len`. With two spawns this round-robins
//! peers between (-10, 0, 1) and (+10, 0, 1). The yaw is picked to
//! face roughly toward the centre of the arena from each spawn. A
//! future pass with gameplay state (teams, deathmatch loadouts) will
//! replace `peerSpawnForSlot` with a `gameMode.choosePeerSpawn(...)`
//! call.

const std = @import("std");
const assert = std.debug.assert;

const maps = @import("../maps/maps.zig");
const input_state = @import("../game/input_state.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const pawn = @import("../game/player.zig");
const guns = @import("weapons.zig");

// =============================================================================
// Lifecycle enum
// =============================================================================

/// Per-slot lifecycle. Two states only — peers that disconnect
/// transition `active → inactive` and their slot becomes reusable on
/// the next `peerActivate`. Net's `Connection.state` carries the
/// four-state transport lifecycle (`invalid` / `pending` /
/// `connected` / `disconnected`); we only mirror the
/// "sim should be running this peer" bit here.
pub const PeerSlotState = enum(u8) {
    inactive = 0,
    active = 1,
};

// =============================================================================
// PeerPlayers — flat parallel arrays keyed by connection slot
// =============================================================================

pub const PeerPlayers = struct {
    /// One `Player` per connection slot. Layout pinned at 64 B per
    /// slot (the `Player`'s padding is wire-stable; see
    /// `game/player.zig`). Slots whose `state[i] == inactive` carry
    /// stale or zero-init data — readers must check `state[i]`
    /// first.
    players: [limits.MAX_NET_PLAYERS]pawn.Player,

    /// Lifecycle per slot. Parallel to `players` — entry `i` is the
    /// state of `players[i]`. Initialised to `inactive` for every
    /// slot.
    state: [limits.MAX_NET_PLAYERS]PeerSlotState,

    /// Most recently *applied* `FrameCommand` per slot. When the
    /// input lookup callback returns `null` (the input ring has no
    /// entry for the requested tick — UDP drop, out-of-order
    /// arrival, peer briefly stalled), sim re-applies this command
    /// instead of zero. One dropped datagram should not freeze the
    /// peer's motion. Reset to `zero_command` on activate.
    last_input_cmd: [limits.MAX_NET_PLAYERS]input_state.FrameCommand,

    /// The tick at which `last_input_cmd[i]` was last refreshed
    /// from a fresh ring entry (i.e. the most recent tick the
    /// peer's input was applied directly rather than carried
    /// forward). 0 = no input ever applied. Surfaces in the
    /// diagnostic line so a peer's "carry-forward streak" is
    /// visible from `[net]` output.
    last_input_tick: [limits.MAX_NET_PLAYERS]u32,

    /// Pass 8.7.7 — the `view_tick` reported in the most recent
    /// fresh `FrameCommand` for this peer. This is the tick the
    /// peer believed the server was at when it produced the
    /// input, *not* the tick the server received it on; the lag-
    /// comp rewind (Pass 8.7.8) will look up
    /// `player_history[last_input_view_tick]` to find the capsule
    /// poses the peer was shooting at when it pulled the
    /// trigger.
    ///
    /// `0` is the "peer never reported a view tick" sentinel —
    /// matches the `FrameCommand.view_tick == 0` default that
    /// the client sends pre-connection or before its first
    /// snapshot decode. The rewind path treats this as "no
    /// rewind requested" and falls back to the current-tick
    /// hit-test (the pre-8.7.7 behaviour).
    ///
    /// Updated *only* when a fresh input lookup hit (i.e.
    /// `pp.last_input_tick[slot]` got bumped in the same step);
    /// a carry-forward tick reuses the last view_tick because
    /// the underlying input did. Reset to 0 on `peerActivate`.
    last_input_view_tick: [limits.MAX_NET_PLAYERS]u32,

    /// Per-peer weapon state (Pass 8.7.5). Mirrors `SimState.weapon`
    /// for the local player. Driven by the same `weapons.update`
    /// path against each peer's `last_input_cmd[slot].fire` bit
    /// inside sim's per-peer apply loop. The peer's
    /// `shots_fired` counter is the source of the matching
    /// `PlayerSnapshot.shots_fired` field — propagating peer fires
    /// to remote clients so their crosshair / muzzle-flash code
    /// can react to other players' shots.
    ///
    /// Reset to a freshly-initialised weapon on `peerActivate` —
    /// respawn semantics: a peer reconnecting after death (or
    /// disconnect) starts with a zero cooldown and a zero
    /// `shots_fired` counter. Without the reset, `shots_fired`
    /// would carry across a reconnect — visually odd for the
    /// engine's `last_observed_shots_fired` muzzle-flash trigger,
    /// which expects the counter to never "jump backwards".
    /// Resetting on activate is the correct policy for v1.
    weapons: [limits.MAX_NET_PLAYERS]guns.Weapon,
};

comptime {
    // Per-slot algebra (post Pass 8.7.7):
    //   64 (Player) + 1 (state) + 32 (FrameCommand) + 4 (u32) +
    //   4 (u32 view_tick) + 16 (Weapon) = 121 B; ×32 = 3872 B
    //   before any inter-array alignment.
    // The struct's actual size depends on Zig's field reordering,
    // which inflates by up to ~16 B for `Player`'s 16-byte align.
    // Bound the size between the algebraic minimum and 8 KiB so a
    // future field add lights up here, not somewhere downstream.
    assert(@sizeOf(PeerPlayers) >= 3872);
    assert(@sizeOf(PeerPlayers) < 8 * 1024);
    // Player has 16-byte alignment, so the struct must too.
    assert(@alignOf(PeerPlayers) >= 16);
}

// =============================================================================
// Init / lifecycle
// =============================================================================

/// Reset every slot to `inactive`, zero every cached input. Out-pointer
/// per CLAUDE rule 13. Idempotent — safe to call on an already-init
/// struct.
///
/// Field-by-field over `MAX_NET_PLAYERS` so a future field addition
/// with a non-zero default is a code-review event rather than a
/// silent miss via `@memset`.
///
/// CLAUDE rule 5: 14 lines.
pub fn peerPlayersInitInPlace(self: *PeerPlayers) void {
    var i: u32 = 0;
    while (i < limits.MAX_NET_PLAYERS) : (i += 1) {
        // `Player.initInPlace` zeroes pads and sets a unit body
        // rotation — without it a freshly-init `Player` would have
        // an unset on_ground bit and non-unit pads that downstream
        // assertions would trip on activation.
        pawn.initInPlace(&self.players[i], math.Vec3.zero, 0);
        self.state[i] = .inactive;
        self.last_input_cmd[i] = input_state.zero_command;
        self.last_input_tick[i] = 0;
        // Pass 8.7.7 — zero the per-slot view_tick so a peer
        // that connects but never sends a non-zero view_tick
        // (e.g. a client that disconnects before its first
        // snapshot decode) lands on the rewind path's "no
        // rewind requested" branch.
        self.last_input_view_tick[i] = 0;
        // Pass 8.7.5 — a freshly-init weapon is at "ready to
        // fire" with zero shots fired. Symmetric with the local
        // player's `weapons.initInPlace(&sim.weapon)` in
        // `tick.simInitInPlace`.
        guns.initInPlace(&self.weapons[i]);
    }
    // Two assertions per CLAUDE rule 3 — one at each end of the array.
    assert(self.state[0] == .inactive);
    assert(self.state[limits.MAX_NET_PLAYERS - 1] == .inactive);
    // Pass 8.7.5 — pin weapon defaults at both ends too. A future
    // field added to `Weapon` with a non-zero default would light
    // up here before silently leaking into a peer's snapshot.
    assert(self.weapons[0].shots_fired == 0);
    assert(self.weapons[limits.MAX_NET_PLAYERS - 1].shots_fired == 0);
    // Pass 8.7.7 — pin the view_tick defaults too; a future
    // field added before the array would silently shift the
    // initial zeroing into another slot.
    assert(self.last_input_view_tick[0] == 0);
    assert(self.last_input_view_tick[limits.MAX_NET_PLAYERS - 1] == 0);
}

/// Bring slot `slot` up at the given spawn pose. Idempotent — safe
/// to call on an already-active slot (acts as a respawn). The
/// engine's per-frame state reconciliation uses that property: it
/// blindly activates every connected peer's slot every frame, and
/// only the first call per (re)connect cycle does real work.
///
/// `spawn_xy.z` is ignored — `Player.initInPlace` lifts the capsule
/// centre to `PLAYER_HEIGHT/2` above z=0 regardless. Callers should
/// pass `maps.active.spawns[i]` directly.
///
/// CLAUDE rule 5: 16 lines.
pub fn peerActivate(
    self: *PeerPlayers,
    slot: u32,
    spawn_xy: math.Vec3,
    spawn_yaw: f32,
) void {
    // Two preconditions per CLAUDE rule 3.
    assert(slot < limits.MAX_NET_PLAYERS);
    assert(std.math.isFinite(spawn_yaw));

    pawn.initInPlace(&self.players[slot], spawn_xy, spawn_yaw);
    self.state[slot] = .active;
    self.last_input_cmd[slot] = input_state.zero_command;
    self.last_input_tick[slot] = 0;
    // Pass 8.7.7 — respawn: zero the per-slot view_tick so a
    // reconnect that re-uses a slot doesn't carry the previous
    // session's last-reported view tick (which would be far
    // outside the new session's rewind window).
    self.last_input_view_tick[slot] = 0;
    // Pass 8.7.5 — respawn: reset the weapon so a reconnected
    // peer starts at cooldown=0 / shots_fired=0. The local
    // player gets the same reset via `weapons.initInPlace` at
    // `tick.simInitInPlace`; this mirrors that for peers.
    guns.initInPlace(&self.weapons[slot]);

    // Post: the slot is observable to subsequent reads.
    assert(self.state[slot] == .active);
    assert(self.weapons[slot].shots_fired == 0);
    assert(self.last_input_view_tick[slot] == 0);
}

/// Mark slot `slot` inactive. The `Player` data is left in place —
/// a subsequent `peerActivate` overwrites it, so callers don't need
/// to zero between cycles. This also means a transient
/// `active → inactive → active` flip (e.g. brief disconnect on
/// flaky LAN) keeps the last-known pose visible to the snapshot
/// writer until the re-activate runs — *not* desirable behaviour
/// in v1, but the time window is bounded by `netTick` running once
/// per frame.
///
/// CLAUDE rule 5: 7 lines.
pub fn peerDeactivate(self: *PeerPlayers, slot: u32) void {
    assert(slot < limits.MAX_NET_PLAYERS);
    self.state[slot] = .inactive;
    assert(self.state[slot] == .inactive);
}

/// Count active slots. Linear scan over the fixed-cap array; cap is
/// 32, so the cost is one cache line touched.
///
/// CLAUDE rule 20: hot-loop extraction would only matter if this ran
/// per-entity; it runs once per frame at most. Inline is fine.
pub fn peerCount(self: *const PeerPlayers) u32 {
    var n: u32 = 0;
    var i: u32 = 0;
    while (i < limits.MAX_NET_PLAYERS) : (i += 1) {
        if (self.state[i] == .active) n += 1;
    }
    assert(n <= limits.MAX_NET_PLAYERS);
    return n;
}

/// `true` iff slot `slot` is `active`. Convenience for callers that
/// just want a bool without dereferencing the array.
pub inline fn peerSlotActive(self: *const PeerPlayers, slot: u32) bool {
    assert(slot < limits.MAX_NET_PLAYERS);
    return self.state[slot] == .active;
}

// =============================================================================
// Spawn pose helper
// =============================================================================

/// Spawn pose for a freshly-activated peer slot. Round-robins over
/// `maps.active.spawns` so two peers connecting in close succession
/// land at opposite ends of the arena. Yaw is picked to face the
/// map centre, so every spawn looks into the arena.
///
/// CLAUDE rule 5: 14 lines.
pub fn peerSpawnForSlot(slot: u32) struct { xy: math.Vec3, yaw: f32 } {
    const spawns = maps.active.spawns;
    // `spawns.len` is comptime-known (2 in the box map); the modulo
    // collapses to an AND at compile time for power-of-two len, or
    // a real divide otherwise. Either way it's cheap and the intent
    // is explicit (CLAUDE rule 18).
    const idx: u32 = slot % @as(u32, @intCast(spawns.len));
    // Face the map centre from the spawn, which works for any number
    // and layout of spawns. For two spawns on the X axis (the box map)
    // this reproduces the old rule: yaw 0 at x < 0, π at x > 0.
    const center = maps.active.bounds_min.add(maps.active.bounds_max).scale(0.5);
    // A map may set an explicit facing per spawn (e.g. toward the exit
    // of a spawn wall); otherwise face the centre.
    const yaw: f32 = if (maps.active.spawn_yaws.len > 0)
        maps.active.spawn_yaws[idx]
    else
        std.math.atan2(center.y() - spawns[idx].y(), center.x() - spawns[idx].x());
    assert(std.math.isFinite(yaw));
    return .{ .xy = spawns[idx], .yaw = yaw };
}

// =============================================================================
// Tests
// =============================================================================
//
// These tests build a `PeerPlayers` on the test allocator's stack
// (~3.3 KiB — comfortably under the test runner's stack budget) and
// drive it directly. No sim, no net — just the data structure.

const testing = std.testing;

test "init: every slot is inactive and last_input is zero_command" {
    var pp: PeerPlayers = undefined;
    peerPlayersInitInPlace(&pp);
    var i: u32 = 0;
    while (i < limits.MAX_NET_PLAYERS) : (i += 1) {
        try testing.expectEqual(PeerSlotState.inactive, pp.state[i]);
        try testing.expectEqual(@as(u32, 0), pp.last_input_tick[i]);
        try testing.expectEqual(input_state.zero_command, pp.last_input_cmd[i]);
        // Pass 8.7.7 — the rewind sentinel is 0 on every slot.
        try testing.expectEqual(@as(u32, 0), pp.last_input_view_tick[i]);
    }
    try testing.expectEqual(@as(u32, 0), peerCount(&pp));
}

test "init: Player slots have unit rotation and a sane pose" {
    // `Player.initInPlace(zero, 0)` puts the capsule centre at
    // (0, 0, PLAYER_HEIGHT/2) facing +X. Verifying for one slot is
    // enough — the init loop calls it for every slot.
    var pp: PeerPlayers = undefined;
    peerPlayersInitInPlace(&pp);
    const p = &pp.players[0];
    try testing.expectEqual(@as(f32, 0), p.position.x());
    try testing.expectEqual(@as(f32, 0), p.position.y());
    try testing.expectEqual(pawn.PLAYER_HEIGHT * 0.5, p.position.z());
    try testing.expectEqual(@as(f32, 0), p.yaw);
    try testing.expectEqual(@as(f32, 0), p.pitch);
    try testing.expect(p.on_ground);
}

test "peerActivate: flips state to active, places player at spawn, resets last_input" {
    var pp: PeerPlayers = undefined;
    peerPlayersInitInPlace(&pp);

    // Pre-state: scribble a non-zero last_input_cmd so we can see
    // that activate resets it. Pass 8.7.7: also scribble
    // `last_input_view_tick` to verify the per-slot view-tick is
    // zeroed across a respawn (no stale rewind target carried
    // forward from a previous session in this slot).
    pp.last_input_cmd[3].move_forward = 0.5;
    pp.last_input_tick[3] = 999;
    pp.last_input_view_tick[3] = 12345;

    const spawn = math.Vec3.init(10, 0, 1);
    peerActivate(&pp, 3, spawn, std.math.pi);

    try testing.expectEqual(PeerSlotState.active, pp.state[3]);
    try testing.expectEqual(@as(f32, 10), pp.players[3].position.x());
    try testing.expectEqual(std.math.pi, pp.players[3].yaw);
    try testing.expectEqual(@as(f32, 0), pp.last_input_cmd[3].move_forward);
    try testing.expectEqual(@as(u32, 0), pp.last_input_tick[3]);
    try testing.expectEqual(@as(u32, 0), pp.last_input_view_tick[3]);
}

test "peerActivate is idempotent: calling twice respawns to the second pose" {
    var pp: PeerPlayers = undefined;
    peerPlayersInitInPlace(&pp);

    peerActivate(&pp, 5, math.Vec3.init(-10, 0, 1), 0);
    // Pretend sim moved the player.
    pp.players[5].position = math.Vec3.init(-5, 2, 1);
    pp.players[5].yaw = 1.0;
    pp.last_input_tick[5] = 42;

    // Second activate with a different spawn → respawn semantics.
    peerActivate(&pp, 5, math.Vec3.init(10, 0, 1), std.math.pi);
    try testing.expectEqual(@as(f32, 10), pp.players[5].position.x());
    try testing.expectEqual(@as(f32, 0), pp.players[5].position.y());
    try testing.expectEqual(std.math.pi, pp.players[5].yaw);
    try testing.expectEqual(@as(u32, 0), pp.last_input_tick[5]);
}

test "peerDeactivate: flips state to inactive but leaves player data intact" {
    var pp: PeerPlayers = undefined;
    peerPlayersInitInPlace(&pp);

    peerActivate(&pp, 1, math.Vec3.init(-10, 0, 1), 0);
    pp.players[1].position = math.Vec3.init(-5, 2, 0.9);

    peerDeactivate(&pp, 1);

    try testing.expectEqual(PeerSlotState.inactive, pp.state[1]);
    // Position is preserved by design — see deactivate's doc.
    try testing.expectEqual(@as(f32, -5), pp.players[1].position.x());
}

test "peerDeactivate is idempotent on an already-inactive slot" {
    var pp: PeerPlayers = undefined;
    peerPlayersInitInPlace(&pp);
    peerDeactivate(&pp, 7);
    try testing.expectEqual(PeerSlotState.inactive, pp.state[7]);
    // No assertion fired; counter still zero.
    try testing.expectEqual(@as(u32, 0), peerCount(&pp));
}

test "peerCount: tracks active slots as they flip" {
    var pp: PeerPlayers = undefined;
    peerPlayersInitInPlace(&pp);
    try testing.expectEqual(@as(u32, 0), peerCount(&pp));

    peerActivate(&pp, 0, math.Vec3.zero, 0);
    try testing.expectEqual(@as(u32, 1), peerCount(&pp));

    peerActivate(&pp, 7, math.Vec3.zero, 0);
    peerActivate(&pp, 30, math.Vec3.zero, 0);
    try testing.expectEqual(@as(u32, 3), peerCount(&pp));

    peerDeactivate(&pp, 7);
    try testing.expectEqual(@as(u32, 2), peerCount(&pp));

    peerDeactivate(&pp, 0);
    peerDeactivate(&pp, 30);
    try testing.expectEqual(@as(u32, 0), peerCount(&pp));
}

test "peerSlotActive: matches state[slot]" {
    var pp: PeerPlayers = undefined;
    peerPlayersInitInPlace(&pp);
    try testing.expect(!peerSlotActive(&pp, 4));
    peerActivate(&pp, 4, math.Vec3.zero, 0);
    try testing.expect(peerSlotActive(&pp, 4));
    peerDeactivate(&pp, 4);
    try testing.expect(!peerSlotActive(&pp, 4));
}

test "peerSpawnForSlot: wraps over the map spawns and faces the centre" {
    // Slot i and slot i + spawns.len share a spawn; consecutive slots
    // alternate sides (the arena lists spawns west, east, west, east);
    // and each spawn looks toward the map centre, so its facing vector
    // points from the spawn toward x = 0.
    const count: u32 = @intCast(maps.active.spawns.len);
    var slot: u32 = 0;
    while (slot < count) : (slot += 1) {
        const a = peerSpawnForSlot(slot);
        const wrapped = peerSpawnForSlot(slot + count);
        try testing.expectEqual(a.xy.x(), wrapped.xy.x());
        try testing.expectEqual(a.yaw, wrapped.yaw);
        const next = peerSpawnForSlot(slot + 1);
        try testing.expect((a.xy.x() < 0) != (next.xy.x() < 0));
        try testing.expect(std.math.cos(a.yaw) * a.xy.x() < 0);
    }
}

test "peerSpawnForSlot: yaw is always finite" {
    var slot: u32 = 0;
    while (slot < limits.MAX_NET_PLAYERS) : (slot += 1) {
        const s = peerSpawnForSlot(slot);
        try testing.expect(std.math.isFinite(s.yaw));
        try testing.expect(std.math.isFinite(s.xy.x()));
        try testing.expect(std.math.isFinite(s.xy.y()));
        try testing.expect(std.math.isFinite(s.xy.z()));
    }
}

test "PeerPlayers size pin: under 8 KiB, above 3744 B algebraic minimum" {
    // Pass 8.7.5 raised the per-slot algebraic minimum from 101 B
    // to 117 B by adding a 16 B `Weapon`. The struct-level
    // minimum follows: 117 × 32 = 3744 B.
    try testing.expect(@sizeOf(PeerPlayers) >= 3744);
    try testing.expect(@sizeOf(PeerPlayers) < 8 * 1024);
    try testing.expect(@alignOf(PeerPlayers) >= 16);
}

test "PeerSlotState size pin: u8" {
    try testing.expectEqual(@as(usize, 1), @sizeOf(PeerSlotState));
}

// ============================================================================
// Pass 8.7.5 — per-peer weapon state
// ============================================================================
//
// These tests pin the new `weapons[]` array's lifecycle: every slot
// boots up at "ready to fire / zero shots" both on `init` and on
// `activate`. The behaviour gives Pass 8.7.5's snapshot writer the
// invariant it relies on — a freshly-respawned peer's
// `shots_fired` cannot leak from a previous session into the next
// snapshot.

test "init: every weapon slot is at cooldown=0, shots_fired=0, no events" {
    var pp: PeerPlayers = undefined;
    peerPlayersInitInPlace(&pp);
    var i: u32 = 0;
    while (i < limits.MAX_NET_PLAYERS) : (i += 1) {
        try testing.expectEqual(@as(u32, 0), pp.weapons[i].fire_cooldown_ticks);
        try testing.expectEqual(@as(u32, 0), pp.weapons[i].shots_fired);
        try testing.expectEqual(@as(u32, 0), pp.weapons[i].event_flags);
    }
}

test "peerActivate resets the weapon: cooldown + shots_fired + events all zero" {
    var pp: PeerPlayers = undefined;
    peerPlayersInitInPlace(&pp);

    // Scribble non-zero state to prove the activate path clears it.
    pp.weapons[2].fire_cooldown_ticks = 7;
    pp.weapons[2].shots_fired = 99;
    pp.weapons[2].event_flags = 0x3;

    peerActivate(&pp, 2, math.Vec3.init(5, 0, 1), 0);

    try testing.expectEqual(@as(u32, 0), pp.weapons[2].fire_cooldown_ticks);
    try testing.expectEqual(@as(u32, 0), pp.weapons[2].shots_fired);
    try testing.expectEqual(@as(u32, 0), pp.weapons[2].event_flags);
}

test "peerActivate is idempotent: re-activate clears mid-session fire state" {
    // Simulates the disconnect / reconnect case: the peer fires a
    // few shots, drops, and reconnects. The second activate must
    // reset `shots_fired` so the new connection starts at 0 —
    // otherwise the engine's `last_observed_shots_fired` muzzle-
    // flash trigger on remote clients would see a counter jump.
    var pp: PeerPlayers = undefined;
    peerPlayersInitInPlace(&pp);

    peerActivate(&pp, 5, math.Vec3.init(-10, 0, 1), 0);
    pp.weapons[5].shots_fired = 42;
    pp.weapons[5].fire_cooldown_ticks = 13;

    peerActivate(&pp, 5, math.Vec3.init(10, 0, 1), std.math.pi);

    try testing.expectEqual(@as(u32, 0), pp.weapons[5].shots_fired);
    try testing.expectEqual(@as(u32, 0), pp.weapons[5].fire_cooldown_ticks);
}

test "peerDeactivate leaves the weapon intact (cleared by the next activate)" {
    // Deactivate is non-destructive on the player; it must be
    // non-destructive on the weapon too, so transient flicker
    // doesn't disturb mid-session counters. The next activate is
    // the canonical reset point.
    var pp: PeerPlayers = undefined;
    peerPlayersInitInPlace(&pp);

    peerActivate(&pp, 1, math.Vec3.init(-10, 0, 1), 0);
    pp.weapons[1].shots_fired = 7;

    peerDeactivate(&pp, 1);

    try testing.expectEqual(@as(u32, 7), pp.weapons[1].shots_fired);
}
