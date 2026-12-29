//! Per-peer state bundle + shared helpers for the Pass 8.9 bot-
//! soak harness.
//!
//! What this is
//! ------------
//! `SoakPeer` is a *miniaturised engine* — the same set of heap
//! allocations the real `Engine` owns, minus everything Metal /
//! AppKit / CoreAudio / render-related. Each peer carries its
//! own `archetype.World`, `snapshot.Snapshots`, sim/net plumbing
//! rings, `SimState`, `NetState`, and `BotDriver`. The BVH is
//! shared across every peer via a `*const Bvh` pointer because
//! it's static geometry — building it ~150 ms once, reusing N+1
//! times.
//!
//! What this is NOT
//! ----------------
//! A full engine. There is no:
//!   * window / event pump
//!   * Metal device / drawable
//!   * CoreAudio backend (the audio-event ring is allocated and
//!     drained inline so it doesn't overrun, but no sound is
//!     produced)
//!   * AO pool / mesh upload (the soak doesn't render)
//!   * HUD / FX pipelines
//!   * frame_stats
//!
//! Why the duplication of engine init logic
//! ----------------------------------------
//! The real `Engine.initInPlace` is 400+ lines covering all of
//! the above. The soak needs the *sim+net* subset only. Forking
//! a slim copy is shorter than refactoring `Engine` to make its
//! per-subsystem inits independently callable. The fork is contained: the
//! `soakPeerInitInPlace` function below is the only place that
//! needs to track changes to the real engine's per-subsystem
//! ordering.
//!
//! Audio events: drained, not played
//! ---------------------------------
//! The bot's fire duty cycle pushes audio events onto each
//! peer's SPSC ring (sim does this unconditionally). With no
//! CoreAudio thread to consume them, the ring would overrun
//! within a few hundred ticks. The harness drains the ring
//! manually at the bottom of each soak tick (in
//! `soakPeerDrainAudio`) so producer-side overruns stay at zero
//! and the snapshot writer's "audio events are never lost"
//! invariant is preserved for the duration of the run. The
//! drained events are discarded.
//!
//! Engineering rules
//! -----------------
//! * Heap-allocated (CLAUDE rule 14): the struct is ~few MiB
//!   per peer once `SnapshotHistory` (~2.4 MiB) and
//!   `PlayerHistory` (~262 KiB) land.
//! * `noinline initInPlace` (CLAUDE rule 14): out-pointer init,
//!   no struct literals in the body.
//! * Allocator touched only at init/deinit (CLAUDE rule 2).
//! * Each function under 70 lines (CLAUDE rule 5); the init
//!   path is split into role-specific helpers.

const std = @import("std");
const assert = std.debug.assert;

const archetype = @import("../ecs/archetype.zig");
const audio_event = @import("../audio/event_ring.zig");
const geom = @import("../geom/comptime.zig");
const maps = @import("../maps/maps.zig");
const accel = @import("../core/bvh.zig");
const clock = @import("../platform/clock.zig");
const components = @import("../sim/components.zig");
const decal = @import("../sim/decal_ring.zig");
const vitals = @import("../sim/health.zig");
const input_log = @import("../sim/input_history.zig");
const limits = @import("../limits.zig");
const net_cli = @import("../net/cli.zig");
const network = @import("../net/net.zig");
const sim_network = @import("../net/sim_network.zig");
const peers = @import("../sim/peer_players.zig");
const playback = @import("../net/playback.zig");
const pose_history = @import("../sim/player_history.zig");
const snapshot = @import("../core/snapshot.zig");
const socket = @import("../platform/socket.zig");
const respawn = @import("../sim/systems/respawn.zig");
const teams = @import("../sim/teams.zig");
const tick = @import("../sim/tick.zig");
const input_state = @import("../game/input_state.zig");
const tracer = @import("../sim/tracer_ring.zig");
const transport = @import("../net/transport.zig");

const ai_bot = @import("../frag/ai/bot.zig");
const team_spots = @import("../sim/team_spots.zig");

// =============================================================================
// Constants
// =============================================================================

/// Hard cap on `driveHandshakeMultiPeer`'s step count. Matches the
/// per-test `STEP_RETRY_CAP` in `net/net.zig`'s test rig — at
/// 10,000 ticks (~78 s @ 128 Hz) any healthy handshake should
/// have completed many times over. Hitting this is a bug, not a
/// slow LAN.
pub const HANDSHAKE_STEP_CAP: u32 = 10_000;

// =============================================================================
// SoakPeer
// =============================================================================

/// One peer in the bot soak. Sized for the dynamic-allocation
/// budget (~few MiB) including `SnapshotHistory` (~2.4 MiB) and
/// optionally `PlayerHistory` (~262 KiB) on the server side.
pub const SoakPeer = struct {
    // -- Identity --------------------------------------------------------
    /// `0` for the host (server), `1..=N` for client peers in the
    /// order they were inited. The host's `slot` doubles as
    /// `health.HOST_INDEX`'s "self" reference; client `slot`
    /// values match their handshake-assigned connection-slot
    /// index on the server (cleaned up by `client_id` on the
    /// reconcile path).
    slot: u32,

    /// `true` ↔ this peer is the server. The host fires shots
    /// through its own `SimState`'s local-player path; client
    /// peers fire through the server's `applyOnePeerInput`
    /// path after their input packets land.
    is_host: bool,

    // -- ECS world + sim ------------------------------------------------
    /// Borrows `gpa` for lifetime; freed in deinit.
    world: *archetype.World,
    snapshots: *snapshot.Snapshots,
    component_ids: components.Ids,
    sim: tick.SimState,
    /// `sim.teams` points here in a match with teams.
    teams: teams.Teams,

    // -- Static geometry (borrowed; not owned) --------------------------
    /// Shared `*const Bvh` — the harness builds the box-map BVH
    /// once and hands the same pointer to every peer. ~150 ms
    /// build cost amortised across N+1 peers.
    bvh: *const accel.Bvh,

    // -- Per-peer rings -------------------------------------------------
    decal_ring: *decal.DecalRing,
    tracer_ring: *tracer.TracerRing,
    audio_event_ring: *audio_event.AudioEventRing,

    // -- Server-only state (allocated on every peer, used on host only) -
    /// Per-net-connection `Player` table. Allocated unconditionally
    /// (same shape as `Engine.peer_players`) so the per-peer field
    /// layout matches across roles; only the host's wires it into
    /// `sim` via `simAttachPeerPlayers`.
    peer_players: *peers.PeerPlayers,

    /// Server-only capsule history ring for lag-comp rewind. Null
    /// on clients; ~262 KiB per server allocation.
    player_history: ?*pose_history.PlayerHistory,

    // -- Client-only state ---------------------------------------------
    /// Client-only input + predicted-state ring for reconciliation.
    /// Null on the server; ~7 KiB per client allocation.
    input_history: ?*input_log.InputHistory,
    /// Client-only: where it shows everybody else, as in the engine.
    /// Nobody until `soakPeerShowOthers` runs.
    others: ?*playback.Playback,

    // -- Networking -----------------------------------------------------
    net: *network.NetState,

    // -- Bot input ------------------------------------------------------
    driver: ai_bot.BotDriver,

    // -- Held for `deinit` ---------------------------------------------
    gpa: std.mem.Allocator,
};

// =============================================================================
// Init / deinit
// =============================================================================

/// Build a soak peer. The `cfg` selects role and (for clients)
/// the server endpoint to connect to. `bvh` is borrowed; the
/// caller owns the allocation and the same pointer is shared by
/// every peer in the run.
///
/// Out-pointer per CLAUDE rule 13.
///
/// CLAUDE rule 5: 56 lines.
pub fn soakPeerInitInPlace(
    self: *SoakPeer,
    gpa: std.mem.Allocator,
    bvh: *const accel.Bvh,
    cfg: net_cli.Config,
    slot: u32,
    bot_seed: u64,
) !void {
    assert(cfg.mode != .offline);
    return soakPeerInitInPlaceOn(self, gpa, bvh, cfg, slot, bot_seed, null, 0);
}

/// `soakPeerInitInPlace` over a deterministic simulated network instead
/// of a UDP socket. The VOPR (`vopr.zig`) builds every peer this way.
/// `start_tick` is how long the game has already been open.
pub fn soakPeerInitInPlaceSimulated(
    self: *SoakPeer,
    gpa: std.mem.Allocator,
    bvh: *const accel.Bvh,
    cfg: net_cli.Config,
    slot: u32,
    bot_seed: u64,
    simulated: *sim_network.SimNetwork,
    start_tick: u32,
) !void {
    assert(cfg.mode != .offline);
    return soakPeerInitInPlaceOn(self, gpa, bvh, cfg, slot, bot_seed, simulated, start_tick);
}

noinline fn soakPeerInitInPlaceOn(
    self: *SoakPeer,
    gpa: std.mem.Allocator,
    bvh: *const accel.Bvh,
    cfg: net_cli.Config,
    slot: u32,
    bot_seed: u64,
    simulated: ?*sim_network.SimNetwork,
    start_tick: u32,
) !void {
    assert(cfg.mode != .offline);
    assert(slot < limits.MAX_NET_PLAYERS);

    self.gpa = gpa;
    self.slot = slot;
    self.is_host = (cfg.mode == .server);
    self.bvh = bvh;

    try soakPeerAllocRings(self, gpa);
    errdefer soakPeerFreeRings(self, gpa);

    // 4. Role-specific history allocations. The client gets
    // `input_history`; the server gets `player_history`. Each
    // is null on the other role to keep the per-peer footprint
    // honest (CLAUDE rule 10: shrink scope).
    self.input_history = null;
    self.player_history = null;
    self.others = null;
    try soakPeerAllocHistories(self, gpa, cfg.mode);

    // 5. Sim init. Spawns the local player at test-arena spawn 0
    // facing +Y — same convention as `engine.initInPlace`.
    // The host spawns like the engine's (`engine.zig` step 8.5): through
    // `peerSpawnForSlot(0)` on `maps.active`, the same map the peers
    // spawn on and the caller's BVH is built from.
    const spawn = peers.peerSpawnForSlot(0);
    tick.simInitInPlace(
        &self.sim,
        self.world,
        self.snapshots,
        self.component_ids,
        bvh,
        self.decal_ring,
        self.tracer_ring,
        self.audio_event_ring,
        spawn.position,
        spawn.yaw,
    );
    self.sim.tick_index = start_tick;
    self.teams.initInPlace(.{ .first_slot = limits.MAX_NET_PLAYERS, .enemies = 0, .teammates = 0 });
    if (cfg.has_teams) {
        assert(cfg.mode == .server);
        team_spots.findTeamSpots(&self.teams, bvh);
        self.sim.teams = &self.teams;
    }

    // 6. Net + bot driver. Driver seeding is mixed with the slot
    // so each peer in the run produces an independent command
    // stream from the same global seed (see `frag/ai/bot.zig`).
    try soakPeerInitNet(self, gpa, cfg, simulated, start_tick);
    errdefer network.deinit(self.net);

    // 7. Wire sim's peer-apply / history attaches based on role.
    // The host attaches `peer_players` + the input-lookup adapter;
    // the client attaches `input_history`. Mirrors the real
    // engine path in `initInPlace` step 9c.
    soakPeerAttachSimSurfaces(self, cfg.mode);

    ai_bot.botDriverInitInPlace(&self.driver, bot_seed, slot);
}

/// Allocate what every peer owns, whichever its role.
fn soakPeerAllocRings(self: *SoakPeer, gpa: std.mem.Allocator) !void {
    // 1. ECS world + components. Same ordering as the real engine
    // (`engine.zig` step 5): world first, then snapshots, so the
    // component IDs the snapshot writer reads exist before the
    // ring is initialised.
    self.world = try gpa.create(archetype.World);
    errdefer gpa.destroy(self.world);
    archetype.worldInitInPlace(self.world);
    self.component_ids = components.register(self.world);

    self.snapshots = try gpa.create(snapshot.Snapshots);
    errdefer gpa.destroy(self.snapshots);
    snapshot.snapshotsInitInPlace(self.snapshots);

    // 2. Per-peer rings.
    self.decal_ring = try gpa.create(decal.DecalRing);
    errdefer gpa.destroy(self.decal_ring);
    decal.initInPlace(self.decal_ring);

    self.tracer_ring = try gpa.create(tracer.TracerRing);
    errdefer gpa.destroy(self.tracer_ring);
    tracer.initInPlace(self.tracer_ring);

    self.audio_event_ring = try gpa.create(audio_event.AudioEventRing);
    errdefer gpa.destroy(self.audio_event_ring);
    audio_event.initInPlace(self.audio_event_ring);

    // 3. peer_players (allocated on every peer). Only the host
    // attaches it to sim.
    self.peer_players = try gpa.create(peers.PeerPlayers);
    errdefer gpa.destroy(self.peer_players);
    peers.peerPlayersInitInPlace(self.peer_players);
}

fn soakPeerFreeRings(self: *SoakPeer, gpa: std.mem.Allocator) void {
    gpa.destroy(self.peer_players);
    gpa.destroy(self.audio_event_ring);
    gpa.destroy(self.tracer_ring);
    gpa.destroy(self.decal_ring);
    gpa.destroy(self.snapshots);
    gpa.destroy(self.world);
}

/// Allocate the role-specific history ring. Pulled out of
/// `soakPeerInitInPlace` for CLAUDE rule 5 (parent under 70 lines).
fn soakPeerAllocHistories(
    self: *SoakPeer,
    gpa: std.mem.Allocator,
    mode: net_cli.Mode,
) !void {
    switch (mode) {
        .client => {
            const h = try gpa.create(input_log.InputHistory);
            errdefer gpa.destroy(h);
            input_log.inputHistoryInitInPlace(h);
            const others = try gpa.create(playback.Playback);
            others.initInPlace();
            self.input_history = h;
            self.others = others;
        },
        .server => {
            const h = try gpa.create(pose_history.PlayerHistory);
            errdefer gpa.destroy(h);
            pose_history.playerHistoryInitInPlace(h);
            self.player_history = h;
        },
        .offline => unreachable,
    }
}

/// Allocate + init the peer's `NetState`. Pulled out for CLAUDE
/// rule 5. Errors are surfaced unchanged so the parent's
/// `errdefer` can free the partial allocation.
fn soakPeerInitNet(
    self: *SoakPeer,
    gpa: std.mem.Allocator,
    cfg: net_cli.Config,
    simulated: ?*sim_network.SimNetwork,
    start_tick: u32,
) !void {
    self.net = try gpa.create(network.NetState);
    errdefer gpa.destroy(self.net);
    if (simulated) |sim_net| {
        try network.initInPlaceSimulated(self.net, gpa, cfg, start_tick, sim_net);
    } else {
        try network.initInPlace(self.net, gpa, cfg, start_tick);
    }
}

/// Wire sim's optional surfaces onto net + role-specific
/// histories. Host attaches peer_players + the input-lookup
/// adapter; client attaches input_history; server attaches
/// player_history. Pulled out of `soakPeerInitInPlace` for
/// CLAUDE rule 5.
fn soakPeerAttachSimSurfaces(self: *SoakPeer, mode: net_cli.Mode) void {
    switch (mode) {
        .server => {
            tick.simAttachPeerPlayers(
                &self.sim,
                self.peer_players,
                @ptrCast(self.net),
                network.netLookupInputForSim,
            );
            tick.simAttachPlayerHistory(&self.sim, self.player_history);
            tick.simAttachInputHistory(&self.sim, null);
        },
        .client => {
            tick.simAttachPeerPlayers(&self.sim, null, null, null);
            tick.simAttachInputHistory(&self.sim, self.input_history);
            tick.simAttachPlayerHistory(&self.sim, null);
            self.sim.shown = &self.others.?.gunfire.shown;
        },
        .offline => unreachable,
    }
}

/// Tear down a soak peer — reverse order of init. The `bvh`
/// pointer is *not* freed here; the harness owns it.
pub fn soakPeerDeinit(self: *SoakPeer) void {
    const gpa = self.gpa;
    network.deinit(self.net);
    gpa.destroy(self.net);

    if (self.input_history) |h| {
        gpa.destroy(h);
        self.input_history = null;
    }
    if (self.player_history) |h| {
        gpa.destroy(h);
        self.player_history = null;
    }
    if (self.others) |others| {
        gpa.destroy(others);
        self.others = null;
    }
    gpa.destroy(self.peer_players);
    gpa.destroy(self.audio_event_ring);
    gpa.destroy(self.tracer_ring);
    gpa.destroy(self.decal_ring);
    gpa.destroy(self.snapshots);
    gpa.destroy(self.world);
}

// =============================================================================
// Per-tick helpers
// =============================================================================

/// Latest published snapshot pointer, or `null` if sim hasn't
/// published yet. The render side normally consumes via
/// `renderClaim`; the soak harness uses this shortcut because
/// it's the same data and we don't care about the alpha lerp.
///
/// CLAUDE rule 5: 5 lines.
pub fn soakPeerLatestPublished(self: *const SoakPeer) ?*const snapshot.WorldSnapshot {
    if (!self.sim.initialised and self.sim.tick_index == 0) {
        // Pre-init: snapshot ring's `published_pair` is the
        // seeded `(1, 0)` pair, but neither buffer carries a
        // real publish. Mirror the engine's gate.
        return null;
    }
    return snapshot.renderClaim(self.snapshots).latest;
}

/// One client step the way the engine runs it: take the input-timing
/// correction, simulate (none, one, or two ticks), poll the network on
/// the client's own tick clock, and send every newly simulated tick's
/// input. Shared by the bot soak and the VOPR so both drive clients
/// through the same timing path as `frame_loop.zig`.
pub fn soakPeerClientStep(client: *SoakPeer, command: *const input_state.FrameCommand) void {
    assert(!client.is_host);
    assert(client.input_history != null);
    switch (network.clientTakeTickCorrection(client.net, true)) {
        .none => tick.tickOnce(&client.sim, tick.TICK_PERIOD_S, command),
        .run_extra => {
            tick.tickOnce(&client.sim, tick.TICK_PERIOD_S, command);
            tick.tickOnce(&client.sim, tick.TICK_PERIOD_S, command);
        },
        .stall => {},
        .jump => |jump_ticks| {
            client.sim.tick_index += jump_ticks;
            tick.tickOnce(&client.sim, tick.TICK_PERIOD_S, command);
        },
        .rewind => |tick_index| {
            tick.simRewind(&client.sim, tick_index);
            tick.tickOnce(&client.sim, tick.TICK_PERIOD_S, command);
        },
    }
    const now_tick: u32 = @intCast(client.sim.tick_index);
    network.netTick(client.net, now_tick, soakPeerLatestPublished(client));
    network.clientSendRecentInputs(client.net, client.input_history.?, client.sim.tick_index, client.net.counters.latest_decoded_tick);
}

/// Bring the people a client shows up to `now_ns`, as the engine does for
/// each frame it draws (`advanceOthers` in `frame_loop.zig`). The client's
/// next tick then runs into them.
pub fn soakPeerShowOthers(client: *SoakPeer, now_ns: u64) void {
    assert(!client.is_host);
    assert(now_ns > 0);
    const world = soakPeerLatestPublished(client) orelse return;
    const others = client.others.?;
    others.advance(.{
        .own = .{ .prev = world, .latest = world },
        .history = client.net.history,
        .newest_tick = client.net.counters.latest_decoded_tick,
        .own_id = client.net.client_handshake.response.client_id,
        .now_ns = now_ns,
    });
    others.gunfire.show(&others.before, &others.after, others.alpha, &.{
        .bvh = client.bvh,
        .rings = .{ .decals = client.decal_ring, .tracers = client.tracer_ring, .hit_sparks = null },
        .audio_events = client.audio_event_ring,
        .tick_index = client.sim.tick_index,
        .sides = .{ .rules = client.sim.rules, .teams = client.sim.teams },
    });
}

/// Drain the audio event ring inline so it doesn't overrun
/// during the soak. The drained events are discarded — the
/// harness doesn't play sound. Returns the count drained for
/// per-tick diagnostics.
///
/// Capped at one full ring's capacity per call so a buggy
/// producer can't spin us forever. CLAUDE rule 4.
pub fn soakPeerDrainAudio(self: *SoakPeer) u32 {
    var drained: u32 = 0;
    while (drained < audio_event.Capacity) : (drained += 1) {
        if (audio_event.tryConsume(self.audio_event_ring) == null) break;
    }
    // Bounded by the loop guard: a break leaves `drained < Capacity`,
    // a full drain leaves it exactly `== Capacity`.
    assert(drained <= audio_event.Capacity);
    return drained;
}

/// Server-only reconciliation pass — peer_players ↔ transport
/// connection table. Identical in spirit to `Engine.reconcilePeerPlayers`
/// (the production path); copied verbatim against `*SoakPeer`
/// instead of `*Engine`.
///
/// CLAUDE rule 5: 24 lines.
pub fn reconcilePeerPlayersHarness(self: *SoakPeer) void {
    assert(self.is_host);
    const ns = self.net;
    assert(ns.mode == .server);
    const pp = self.peer_players;
    if (self.sim.teams) |table| network.serverPassWishes(ns, table);

    // Beasts live below the first one, without a connection.
    var slot: u32 = ns.transport.connection_first;
    while (slot < ns.transport.connection_high_water) : (slot += 1) {
        const conn_connected = ns.transport.connections[slot].state == .connected;
        const peer_active = pp.state[slot] == .active;
        if (conn_connected and !peer_active) {
            respawn.admitPeer(&self.sim, slot);
        } else if (!conn_connected and peer_active) {
            respawn.retirePeer(&self.sim, slot);
        }
        // else: stable; no-op.
    }
    // Post: every connected peer below the high water has an
    // active slot. Same sampled-tail assertion the engine uses
    // (a full linear scan is expensive enough that we'd rather
    // rely on the per-step transitions being correct).
    if (ns.transport.connection_high_water > 0) {
        const top = ns.transport.connection_high_water - 1;
        if (ns.transport.connections[top].state == .connected) {
            assert(pp.state[top] == .active);
        }
    }
}

// =============================================================================
// Multi-peer handshake driver
// =============================================================================

/// Spin `netTick` over a `*server` peer and every client peer
/// in `clients` until **all** clients see `state == .connected`
/// AND the server sees `connectedPeerCount(server) >= clients.len`.
///
/// Returns the tick value at which the loop terminated (success
/// or cap). The caller's subsequent `netTick` calls MUST use a
/// tick value > `final_tick` so `transportTimeoutSweep` doesn't
/// see a rewind and disconnect every freshly-promoted peer.
///
/// Capped at `HANDSHAKE_STEP_CAP` ticks. Hitting the cap means a
/// genuine handshake regression; the caller asserts and exits
/// non-zero so a CI gate catches it.
///
/// CLAUDE rule 5: 30 lines.
pub fn driveHandshakeMultiPeer(
    server: *SoakPeer,
    clients: []*SoakPeer,
    start_tick: u32,
) MultiPeerDriveResult {
    assert(server.is_host);
    assert(clients.len > 0);
    assert(clients.len <= limits.MAX_NET_PLAYERS);

    var step: u32 = 0;
    while (step < HANDSHAKE_STEP_CAP) : (step += 1) {
        const now_tick = start_tick + step;

        network.netTick(server.net, now_tick, null);
        for (clients) |c| network.netTick(c.net, now_tick, null);

        if (allConnected(server, clients)) {
            alignSimTicks(server, clients, now_tick);
            return .{ .ok = true, .final_tick = now_tick };
        }
    }
    return .{ .ok = false, .final_tick = start_tick + HANDSHAKE_STEP_CAP };
}

/// Start every sim at `net_tick`, the tick the handshake left the
/// connections stamped with. In the engine sim and net share one tick
/// clock; the handshake here drives net alone, so without this the
/// first client step would poll hundreds of ticks in the past (a
/// wrapped silence that times the server out), and the server would
/// look up inputs by a tick far below the labels clients send.
fn alignSimTicks(server: *SoakPeer, clients: []*SoakPeer, net_tick: u32) void {
    assert(server.sim.tick_index <= net_tick);
    server.sim.tick_index = net_tick;
    for (clients) |c| {
        assert(c.sim.tick_index <= net_tick);
        c.sim.tick_index = net_tick;
    }
}

/// Outcome of `driveHandshakeMultiPeer`. `final_tick` is the
/// last tick value handed to `netTick`; subsequent harness
/// driving must use strictly greater tick values.
pub const MultiPeerDriveResult = struct {
    ok: bool,
    final_tick: u32,
};

/// `true` iff every client peer in `clients` has its handshake's
/// server-side slot in the `connected` state AND the server side
/// reports `connectedPeerCount >= clients.len`. CLAUDE rule 20:
/// primitive args, no hot-loop `self.field` reads in the inner
/// per-client check.
fn allConnected(server: *SoakPeer, clients: []*SoakPeer) bool {
    if (network.connectedPeerCount(server.net) < clients.len) return false;
    for (clients) |c| {
        const conn_index = c.net.client_handshake.server_conn_index;
        // Tabular bound: `transportCreateConnection` always assigns
        // a slot < `MAX_NET_CONNECTIONS`. CLAUDE rule 3.
        assert(conn_index < limits.MAX_NET_CONNECTIONS);
        if (c.net.transport.connections[conn_index].state != .connected) {
            return false;
        }
    }
    return true;
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

fn freshBvh(gpa: std.mem.Allocator) !*accel.Bvh {
    const b = try gpa.create(accel.Bvh);
    geom.buildTree(b, maps.active);
    return b;
}

test "SoakPeer: server init/deinit round-trips without leaks" {
    const gpa = testing.allocator;
    const bvh = try freshBvh(gpa);
    defer gpa.destroy(bvh);

    const server = try gpa.create(SoakPeer);
    defer gpa.destroy(server);
    try soakPeerInitInPlace(
        server,
        gpa,
        bvh,
        .{
            .mode = .server,
            .listen_endpoint = .{
                .host_addr = socket.INADDR_LOOPBACK,
                .host_port = 0,
                ._pad = 0,
            },
            .connect_endpoint = std.mem.zeroes(socket.Endpoint),
        },
        0,
        0xDEADBEEF,
    );
    defer soakPeerDeinit(server);

    try testing.expect(server.is_host);
    try testing.expectEqual(net_cli.Mode.server, server.net.mode);
    try testing.expect(server.player_history != null);
    try testing.expect(server.input_history == null);
}

test "SoakPeer: client init/deinit round-trips without leaks" {
    const gpa = testing.allocator;
    const bvh = try freshBvh(gpa);
    defer gpa.destroy(bvh);

    // Bring up a server first so the client's `initInPlace` can
    // resolve a real endpoint. (The handshake won't complete
    // because we never drive `netTick`.)
    const server = try gpa.create(SoakPeer);
    defer gpa.destroy(server);
    try soakPeerInitInPlace(
        server,
        gpa,
        bvh,
        .{
            .mode = .server,
            .listen_endpoint = .{
                .host_addr = socket.INADDR_LOOPBACK,
                .host_port = 0,
                ._pad = 0,
            },
            .connect_endpoint = std.mem.zeroes(socket.Endpoint),
        },
        0,
        1,
    );
    defer soakPeerDeinit(server);
    const server_ep = try transport.transportLocalEndpoint(&server.net.transport);

    const client = try gpa.create(SoakPeer);
    defer gpa.destroy(client);
    try soakPeerInitInPlace(
        client,
        gpa,
        bvh,
        .{
            .mode = .client,
            .listen_endpoint = std.mem.zeroes(socket.Endpoint),
            .connect_endpoint = server_ep,
        },
        1,
        2,
    );
    defer soakPeerDeinit(client);

    try testing.expect(!client.is_host);
    try testing.expectEqual(net_cli.Mode.client, client.net.mode);
    try testing.expect(client.input_history != null);
    try testing.expect(client.player_history == null);
}

test "driveHandshakeMultiPeer: 1 server + 1 client connects inside the cap" {
    const gpa = testing.allocator;
    const bvh = try freshBvh(gpa);
    defer gpa.destroy(bvh);

    const server = try gpa.create(SoakPeer);
    defer gpa.destroy(server);
    try soakPeerInitInPlace(
        server,
        gpa,
        bvh,
        .{
            .mode = .server,
            .listen_endpoint = .{
                .host_addr = socket.INADDR_LOOPBACK,
                .host_port = 0,
                ._pad = 0,
            },
            .connect_endpoint = std.mem.zeroes(socket.Endpoint),
        },
        0,
        100,
    );
    defer soakPeerDeinit(server);
    const server_ep = try transport.transportLocalEndpoint(&server.net.transport);

    const client = try gpa.create(SoakPeer);
    defer gpa.destroy(client);
    try soakPeerInitInPlace(
        client,
        gpa,
        bvh,
        .{
            .mode = .client,
            .listen_endpoint = std.mem.zeroes(socket.Endpoint),
            .connect_endpoint = server_ep,
        },
        1,
        101,
    );
    defer soakPeerDeinit(client);

    var clients = [_]*SoakPeer{client};
    const result = driveHandshakeMultiPeer(server, clients[0..], 1);
    try testing.expect(result.ok);
    try testing.expectEqual(@as(u32, 1), network.connectedPeerCount(server.net));
}

test "soakPeerDrainAudio: empties the ring even when nothing is pushed" {
    // Regression guard: the audio drain helper must return 0 on
    // an empty ring (not block, not assert). The bot-soak loop
    // calls it every tick before any sim has run on the very
    // first iteration; that path must be a no-op.
    const gpa = testing.allocator;
    const bvh = try freshBvh(gpa);
    defer gpa.destroy(bvh);

    const server = try gpa.create(SoakPeer);
    defer gpa.destroy(server);
    try soakPeerInitInPlace(
        server,
        gpa,
        bvh,
        .{
            .mode = .server,
            .listen_endpoint = .{
                .host_addr = socket.INADDR_LOOPBACK,
                .host_port = 0,
                ._pad = 0,
            },
            .connect_endpoint = std.mem.zeroes(socket.Endpoint),
        },
        0,
        7,
    );
    defer soakPeerDeinit(server);

    try testing.expectEqual(@as(u32, 0), soakPeerDrainAudio(server));
}

test "SoakPeer: 1 server + 1 client run 256 ticks of sim+net without crashing" {
    // The minimum-viable soak: build a server and a client,
    // handshake them, drive 256 ticks of (tickOnce + netTick +
    // clientSendInput + drainAudio). No verdict; success is
    // "no crash, no leak, server reports 1 connected peer at
    // the end".
    const gpa = testing.allocator;
    clock.init();

    const bvh = try freshBvh(gpa);
    defer gpa.destroy(bvh);

    const server = try gpa.create(SoakPeer);
    defer gpa.destroy(server);
    try soakPeerInitInPlace(
        server,
        gpa,
        bvh,
        .{
            .mode = .server,
            .listen_endpoint = .{
                .host_addr = socket.INADDR_LOOPBACK,
                .host_port = 0,
                ._pad = 0,
            },
            .connect_endpoint = std.mem.zeroes(socket.Endpoint),
        },
        0,
        0xC0FFEE,
    );
    defer soakPeerDeinit(server);
    const server_ep = try transport.transportLocalEndpoint(&server.net.transport);

    const client = try gpa.create(SoakPeer);
    defer gpa.destroy(client);
    try soakPeerInitInPlace(
        client,
        gpa,
        bvh,
        .{
            .mode = .client,
            .listen_endpoint = std.mem.zeroes(socket.Endpoint),
            .connect_endpoint = server_ep,
        },
        1,
        0xBADBEEF,
    );
    defer soakPeerDeinit(client);

    var clients = [_]*SoakPeer{client};
    const hand = driveHandshakeMultiPeer(server, clients[0..], 1);
    try testing.expect(hand.ok);

    // 256-tick soak. The host ticks AFTER the client so its
    // applyPeerInputs sees the same-tick input. Skip the
    // reconcile-on-every-tick optimisation for the test.
    var i: u32 = 1;
    while (i <= 256) : (i += 1) {
        const t = hand.final_tick + i;

        // Client side.
        const c_cmd = ai_bot.next(&client.driver, t);
        soakPeerClientStep(client, &c_cmd);
        _ = soakPeerDrainAudio(client);

        // Server side.
        const s_cmd = ai_bot.next(&server.driver, t);
        tick.tickOnce(&server.sim, tick.TICK_PERIOD_S, &s_cmd);
        const s_latest = soakPeerLatestPublished(server);
        network.netTick(server.net, t, s_latest);
        reconcilePeerPlayersHarness(server);
        _ = soakPeerDrainAudio(server);
    }

    try testing.expectEqual(@as(u32, 1), network.connectedPeerCount(server.net));
}
