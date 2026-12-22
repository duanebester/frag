//! VOPR: the deterministic simulation tester for frag's netcode.
//!
//! Why it exists
//! -------------
//! Unit tests check the cases someone thought of. The VOPR checks the
//! ones nobody did: it plays whole matches (a server plus bot clients,
//! through the real handshake, input, snapshot-delta, lag-comp, and
//! reconcile code) over a simulated network whose latency, jitter,
//! loss, and duplication all come from one seed. Every engine assert is
//! a check, and on top of those it checks invariants at the end of each
//! run. Because the seed decides everything, a failing seed replays
//! exactly: `zig build vopr -- --seed 0x...`.
//!
//! What one seed does
//! ------------------
//! The seed picks a scenario (1–7 clients, 0–39 ms base latency, 0–59 ms
//! jitter, up to 10% loss, up to 5% duplicates), then runs it twice. The
//! two runs must end with the same fingerprint: a fold of the server's
//! published snapshot every tick, each client's last snapshot, and the
//! network's delivery trace. A mismatch means something outside the seed
//! (an uninitialised byte, an address, a clock read) leaked into the
//! simulation, which would also break client/server agreement.
//!
//! Bots fight: each one walks the soak driver's random path, but turns
//! toward the nearest live player in its own view of the world (the
//! server's sim, or the snapshot a client last decoded) with the gameplay
//! bot's aim (`ai_bot.aimAt`), and fires when the aim settles. A client
//! aims at where it *sees* a target, so its hits depend on lag-comp
//! rewinding to that view, which is the path worth stressing.
//!
//! After the fight comes a settle phase: the network heals and every bot
//! stands still, with no look or fire, for `SETTLE_TICKS`, longer than a
//! respawn. Then each client's predicted position must match its own
//! entry in the server's latest snapshot: once inputs stop and packets
//! flow, prediction has to converge, whatever happened during the fight.
//!
//! Invariants checked after each run:
//!   * every client's prediction converged on the server's position;
//!   * every client is still connected, on both ends;
//!   * no snapshot delta or input packet failed to decode;
//!   * the simulated network never ran out of datagram slots.
//!
//! Usage
//! -----
//!   zig build vopr                       16 random seeds
//!   zig build vopr -- --seeds 200        200 random seeds
//!   zig build vopr -- --seed 0x1234      replay one seed
//!   zig build vopr -- --ticks 4096       longer matches (default 2048)
//!   zig build vopr -- --base-seed 0x7    a fixed batch (perf-gate uses one)
//!   zig build vopr -- --skyline          play Skyline, not the default arena

const std = @import("std");
const assert = std.debug.assert;

const ai_bot = @import("ai/bot.zig");
const accel = @import("core/bvh.zig");
const map_bake = @import("geom/bake.zig");
const rng = @import("core/rng.zig");
const limits = @import("limits.zig");
const maps = @import("maps/maps.zig");
const skyline = @import("maps/skyline.zig");
const network = @import("net/net.zig");
const sim_network = @import("net/sim_network.zig");
const transport = @import("net/transport.zig");
const clock = @import("platform/clock.zig");
const socket = @import("platform/socket.zig");
const soak_peer = @import("bench/soak_peer.zig");
const tick = @import("sim/tick.zig");
const damage = @import("sim/systems/damage.zig");
const weapons = @import("sim/weapons.zig");
const pose_history = @import("sim/player_history.zig");
const math = @import("core/math.zig");
const snapshot = @import("core/snapshot.zig");
const pawn = @import("game/player.zig");
const input_state = @import("game/input_state.zig");

/// Most clients one scenario runs. Same as the bot soak's 8-player match;
/// enough peers to exercise per-peer state without making a seed slow.
const MAX_CLIENTS: u32 = 7;
/// Default match length: 16 s of sim time at 128 Hz.
const DEFAULT_TICKS: u32 = 2048;
/// Default random seeds per invocation.
const DEFAULT_SEED_COUNT: u32 = 16;
/// Hard cap on `--ticks` and `--seeds` (CLAUDE rule 4).
const MAX_TICKS: u32 = 1 << 20;
const MAX_SEED_COUNT: u32 = 1 << 20;

/// Settle phase length: 6 s, longer than the 4 s respawn so a player who
/// died at the bell is back on its feet and reconciled before the check.
const SETTLE_TICKS: u32 = 6 * limits.SIM_HZ;

const Phase = enum { fight, settle };

/// How far a settled client's prediction may sit from the server's
/// position. 1 cm is 40 wire quanta (1/4096 m), far above rounding
/// noise; a standing client with an idle network has no other excuse.
/// It matches reconcile's own "in sync" band (`reconcile.zig`); when
/// that band was ~22 cm, this check caught clients parked 10-22 cm off.
const PREDICTION_TOLERANCE_M: f32 = 0.01;

/// Slack when checking an accepted hit's contact point against the
/// target's hitbox, and the wall distance against the hit distance.
/// The ray tests work in f32 relative to the target's axis; at 60 m a
/// grazing hit's entry point is only good to a few millimetres. A pose
/// one tick off moves the surface about 5 cm, still ten times this.
const HIT_TOLERANCE_M: f32 = 0.005;

comptime {
    assert(SETTLE_TICKS > limits.SIM_HZ * 5);
    assert(MAX_CLIENTS + 1 <= limits.SIM_NETWORK_MAX_ENDPOINTS);
    assert(MAX_CLIENTS < limits.MAX_NET_PLAYERS);
}

const Scenario = struct {
    client_count: u32,
    faults: sim_network.Faults,
};

const Outcome = struct {
    fingerprint: u64,
    clients_connected: u32,
    server_peers_connected: u32,
    decode_errors: u64,
    queue_full: u64,
    damage_total: u64,
    deaths_total: u64,
    delivered: u64,
    dropped: u64,
    /// Worst distance between a client's predicted position and its
    /// entry in the server's latest snapshot, after the settle phase.
    prediction_error_m_max: f32,
    /// Clients that never found themselves in a decoded snapshot.
    clients_unseen: u32,
    /// Accepted hits the checker rebuilt, and those it could not
    /// justify from the firer's eye and the target's rewound pose.
    hits: HitTally,
    /// Peer-ticks the server simulated with that tick's own input, and
    /// those it had to carry the last command forward for.
    input_lookups_hit: u64,
    input_lookups_missed: u64,
};

const HitTally = struct {
    checked: u64,
    invalid: u64,
};

const Options = struct {
    seed: ?u64,
    /// Base the batch's seeds derive from. Null draws one from the clock;
    /// a fixed value makes the batch reproducible, as a gate needs.
    base_seed: ?u64,
    seed_count: u32,
    ticks: u32,
    /// Play on Skyline instead of the default arena.
    skyline: bool,
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const options = parseOptions(args) catch |err| {
        std.debug.print(
            "vopr: {s}\nusage: vopr [--seed N] [--base-seed N] [--seeds COUNT] [--ticks N] [--skyline]\n",
            .{@errorName(err)},
        );
        std.process.exit(2);
    };
    clock.init();

    // `maps.active` points into the pool, so it outlives every match.
    const map_pool = try gpa.create(map_bake.MapPool);
    defer gpa.destroy(map_pool);
    if (options.skyline) maps.activate(try map_bake.bake(map_pool, &skyline.desc));

    const bvh = try buildBvh(gpa);
    defer gpa.destroy(bvh);

    if (options.seed) |seed| {
        if (!try runAndCheck(gpa, bvh, seed, options)) std.process.exit(1);
        return;
    }

    // Random seeds, derived from one printed base so a whole batch can be
    // regenerated; each failing seed also prints its own replay line.
    var state: u64 = options.base_seed orelse clock.nowNanoseconds();
    std.debug.print("vopr: {d} seeds from base 0x{X}, {d} ticks each, on {s}\n", .{
        options.seed_count,
        state,
        options.ticks,
        if (options.skyline) "Skyline" else "the arena",
    });
    var index: u32 = 0;
    while (index < options.seed_count) : (index += 1) {
        const seed = rng.splitMix64(&state);
        if (!try runAndCheck(gpa, bvh, seed, options)) std.process.exit(1);
    }
    std.debug.print("vopr: all {d} seeds passed\n", .{options.seed_count});
}

fn parseOptions(args: []const []const u8) !Options {
    var options: Options = .{ .seed = null, .base_seed = null, .seed_count = DEFAULT_SEED_COUNT, .ticks = DEFAULT_TICKS, .skyline = false };
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const flag = args[index];
        if (std.mem.eql(u8, flag, "--skyline")) {
            options.skyline = true;
            continue;
        }
        if (index + 1 >= args.len) return error.MissingArgument;
        index += 1;
        const value = args[index];
        if (std.mem.eql(u8, flag, "--seed")) {
            options.seed = try std.fmt.parseInt(u64, value, 0);
        } else if (std.mem.eql(u8, flag, "--base-seed")) {
            options.base_seed = try std.fmt.parseInt(u64, value, 0);
        } else if (std.mem.eql(u8, flag, "--seeds")) {
            options.seed_count = try std.fmt.parseInt(u32, value, 0);
        } else if (std.mem.eql(u8, flag, "--ticks")) {
            options.ticks = try std.fmt.parseInt(u32, value, 0);
        } else {
            return error.UnknownFlag;
        }
    }
    if (options.ticks == 0 or options.ticks > MAX_TICKS) return error.BadTickCount;
    if (options.seed_count == 0 or options.seed_count > MAX_SEED_COUNT) return error.BadSeedCount;
    return options;
}

fn buildBvh(gpa: std.mem.Allocator) !*accel.Bvh {
    const bvh = try gpa.create(accel.Bvh);
    accel.initInPlace(bvh);
    // The active map, the one players spawn and respawn on.
    accel.buildFromMesh(bvh, maps.active.vertices, maps.active.indices);
    assert(maps.active.indices.len > 0);
    return bvh;
}

/// Run `seed` twice, compare fingerprints, check invariants, and print
/// one line. Returns false on any failure, after printing the replay
/// command.
fn runAndCheck(gpa: std.mem.Allocator, bvh: *const accel.Bvh, seed: u64, options: Options) !bool {
    const ticks = options.ticks;
    assert(ticks > 0);
    const scenario = scenarioFromSeed(seed);
    // Printed before running, so an assert that kills the process still
    // leaves the seed on screen.
    std.debug.print(
        "seed 0x{X:0>16}  clients={d} latency={d}-{d}ms drop={d:.1}% dup={d:.1}%  ",
        .{
            seed,
            scenario.client_count,
            scenario.faults.latency_ns_min / std.time.ns_per_ms,
            scenario.faults.latency_ns_max / std.time.ns_per_ms,
            @as(f64, @floatFromInt(scenario.faults.drop_u16)) / 655.36,
            @as(f64, @floatFromInt(scenario.faults.duplicate_u16)) / 655.36,
        },
    );

    const first = try runSeed(gpa, bvh, seed, ticks);
    const second = try runSeed(gpa, bvh, seed, ticks);
    const failure: ?[]const u8 = if (first.fingerprint != second.fingerprint)
        "the same seed produced two different fingerprints"
    else
        violation(&first, scenario.client_count);

    if (failure) |reason| {
        std.debug.print("FAIL\n  {s}\n  replay: zig build vopr -- --seed 0x{X} --ticks {d}{s}\n", .{
            reason,
            seed,
            ticks,
            // A seed only replays on the map it failed on.
            if (options.skyline) " --skyline" else "",
        });
        return false;
    }
    std.debug.print(
        "ok  delivered={d} dropped={d} hits={d} deaths={d} prediction_error={d:.4}m\n",
        .{ first.delivered, first.dropped, first.hits.checked, first.deaths_total, first.prediction_error_m_max },
    );
    return true;
}

/// The seed decides the scenario. A separate generator from the one the
/// network uses, so the scenario draw cannot shift the network's rolls.
fn scenarioFromSeed(seed: u64) Scenario {
    var random: rng.Rng = undefined;
    rng.initInPlace(&random, seed ^ 0x5CE7_A210_5CE7_A210);
    const client_count = 1 + rng.next_u32_below(&random, MAX_CLIENTS);
    const latency_ms_min: u64 = rng.next_u32_below(&random, 40);
    const jitter_ms: u64 = rng.next_u32_below(&random, 60);
    const scenario: Scenario = .{
        .client_count = client_count,
        .faults = .{
            .latency_ns_min = latency_ms_min * std.time.ns_per_ms,
            .latency_ns_max = (latency_ms_min + jitter_ms) * std.time.ns_per_ms,
            .drop_u16 = @intCast(rng.next_u32_below(&random, 6554)), // < 10%
            .duplicate_u16 = @intCast(rng.next_u32_below(&random, 3277)), // < 5%
        },
    };
    assert(scenario.client_count >= 1);
    assert(scenario.client_count <= MAX_CLIENTS);
    return scenario;
}

/// Play one match of `ticks` ticks from `seed` and report what happened.
fn runSeed(gpa: std.mem.Allocator, bvh: *const accel.Bvh, seed: u64, ticks: u32) !Outcome {
    assert(ticks > 0);
    const scenario = scenarioFromSeed(seed);

    const sim_net = try gpa.create(sim_network.SimNetwork);
    defer gpa.destroy(sim_net);
    sim_network.initInPlace(sim_net, seed, scenario.faults);

    const server = try gpa.create(soak_peer.SoakPeer);
    defer gpa.destroy(server);
    try soak_peer.soakPeerInitInPlaceSimulated(server, gpa, bvh, .{
        .mode = .server,
        .listen_endpoint = .{ .host_addr = 0, .host_port = 0, ._pad = 0 },
        .connect_endpoint = std.mem.zeroes(socket.Endpoint),
    }, 0, seed, sim_net);
    defer soak_peer.soakPeerDeinit(server);
    const server_endpoint = try transport.transportLocalEndpoint(&server.net.transport);

    var client_slots: [MAX_CLIENTS]*soak_peer.SoakPeer = undefined;
    var built: u32 = 0;
    defer freeClients(gpa, client_slots[0..built]);
    while (built < scenario.client_count) : (built += 1) {
        const client = try gpa.create(soak_peer.SoakPeer);
        errdefer gpa.destroy(client);
        try soak_peer.soakPeerInitInPlaceSimulated(client, gpa, bvh, .{
            .mode = .client,
            .listen_endpoint = std.mem.zeroes(socket.Endpoint),
            .connect_endpoint = server_endpoint,
        }, built + 1, seed, sim_net);
        client_slots[built] = client;
    }
    const clients = client_slots[0..built];

    var hit_log: damage.HitLog = undefined;
    hit_log.count = 0;
    tick.simAttachHitLog(&server.sim, &hit_log);
    var hits: HitTally = .{ .checked = 0, .invalid = 0 };

    var fingerprint: u64 = seed;
    var t: u32 = 1;
    while (t <= ticks + SETTLE_TICKS) : (t += 1) {
        const phase: Phase = if (t <= ticks) .fight else .settle;
        if (t == ticks + 1) sim_network.setFaults(sim_net, sim_network.FAULTS_NONE);
        sim_network.advance(sim_net, @as(u64, t) * tick.TICK_PERIOD_NS);
        stepTick(server, clients, t, phase);
        hits.checked += hit_log.count;
        hits.invalid += countInvalidHits(server, &hit_log);
        hit_log.count = 0;
        if (soak_peer.soakPeerLatestPublished(server)) |snap| {
            fingerprint = std.hash.XxHash3.hash(fingerprint, std.mem.asBytes(snap));
        }
    }
    var outcome = outcomeOf(server, clients, sim_net, fingerprint);
    outcome.hits = hits;
    return outcome;
}

fn freeClients(gpa: std.mem.Allocator, clients: []*soak_peer.SoakPeer) void {
    assert(clients.len <= MAX_CLIENTS);
    for (clients) |client| {
        soak_peer.soakPeerDeinit(client);
        gpa.destroy(client);
    }
}

/// One tick for every peer, in the order the engine runs it: clients
/// simulate, poll, send input, and reconcile; then the server simulates,
/// polls, publishes, and admits or retires peers.
fn stepTick(server: *soak_peer.SoakPeer, clients: []*soak_peer.SoakPeer, t: u32, phase: Phase) void {
    assert(server.is_host);
    assert(t > 0);
    for (clients) |client| {
        assert(!client.is_host);
        const command = commandFor(client, t, phase, client.net.latest_decoded, clientPlayerId(client));
        soak_peer.soakPeerClientStep(client, &command);

        // The bot soak skips this; the VOPR runs it, because client
        // prediction under loss and reordering is what it is here to test.
        _ = network.netReconcileLocal(
            client.net,
            client.input_history.?,
            &client.sim.player,
            client.sim.tick_index,
            client.bvh,
        );
        _ = soak_peer.soakPeerDrainAudio(client);
    }

    const command = commandFor(server, t, phase, soak_peer.soakPeerLatestPublished(server), snapshot.PLAYER_ID_HOST);
    tick.tickOnce(&server.sim, tick.TICK_PERIOD_S, &command);
    network.netTick(server.net, t, null);
    if (soak_peer.soakPeerLatestPublished(server)) |snap| network.serverPublishToPeers(server.net, snap, t);
    soak_peer.reconcilePeerPlayersHarness(server);
    _ = soak_peer.soakPeerDrainAudio(server);
}

/// A bot's command this tick: aimed fighting, or standing still during
/// the settle phase. The driver still advances while settling, so its
/// random stream does not depend on which phase a tick falls in.
fn commandFor(
    peer: *soak_peer.SoakPeer,
    t: u32,
    phase: Phase,
    view: ?*const snapshot.WorldSnapshot,
    my_id: u8,
) input_state.FrameCommand {
    assert(t > 0);
    const driver_command = ai_bot.next(&peer.driver, t);
    switch (phase) {
        .fight => return aimedCommand(driver_command, &peer.sim.player, view, my_id),
        .settle => {
            const still: input_state.FrameCommand = .{
                .move_forward = 0,
                .move_right = 0,
                .jump = 0,
                .fire = 0,
                .mouse_delta_x = 0,
                .mouse_delta_y = 0,
            };
            assert(still.fire == 0.0);
            return still;
        },
    }
}

/// The driver's command with its look and trigger replaced by aim at the
/// nearest live player in `view`. Movement stays the driver's, so bots
/// keep wandering the map. Without a view or a target (before the first
/// snapshot, or when everyone else is dead) the driver's command stands.
fn aimedCommand(
    driver_command: input_state.FrameCommand,
    me: *const pawn.Player,
    view: ?*const snapshot.WorldSnapshot,
    my_id: u8,
) input_state.FrameCommand {
    assert(me.position.isFinite());
    var command = driver_command;
    const world = view orelse return command;
    const target = nearestTarget(world, my_id, me.position) orelse return command;
    const aim = ai_bot.aimAt(me, target);
    command.mouse_delta_x = aim.dx;
    command.mouse_delta_y = aim.dy;
    command.fire = aim.fire;
    assert(command.fire == 0.0 or command.fire == 1.0);
    return command;
}

/// Body centre of the nearest live player in `world` other than `my_id`.
fn nearestTarget(world: *const snapshot.WorldSnapshot, my_id: u8, from: math.Vec3) ?math.Vec3 {
    assert(world.player_count <= limits.MAX_PLAYERS);
    assert(from.isFinite());
    var best: ?math.Vec3 = null;
    var best_distance_squared: f32 = std.math.inf(f32);
    for (0..world.player_count) |index| {
        if (world.player_ids[index] == my_id) continue;
        if (world.players[index].health == 0) continue;
        const position = world.players[index].transform.position;
        const distance_squared = position.sub(from).lengthSquared();
        if (distance_squared < best_distance_squared) {
            best_distance_squared = distance_squared;
            best = math.Vec3.init(position.x(), position.y(), position.z() + pawn.BODY_CENTER_Z_OFFSET_M);
        }
    }
    return best;
}

/// The client's id in `player_ids`, or `PLAYER_ID_NONE` before the
/// handshake response (when it has no decoded snapshot to aim from).
fn clientPlayerId(client: *const soak_peer.SoakPeer) u8 {
    assert(!client.is_host);
    const handshake = &client.net.client_handshake;
    if (!handshake.response_received) return snapshot.PLAYER_ID_NONE;
    assert(handshake.response.client_id < limits.MAX_NET_PLAYERS);
    return @intCast(handshake.response.client_id);
}

fn outcomeOf(
    server: *const soak_peer.SoakPeer,
    clients: []const *soak_peer.SoakPeer,
    sim_net: *const sim_network.SimNetwork,
    server_fingerprint: u64,
) Outcome {
    assert(server.is_host);
    var outcome: Outcome = .{
        .fingerprint = server_fingerprint,
        .clients_connected = 0,
        .server_peers_connected = network.connectedPeerCount(server.net),
        .decode_errors = server.net.counters.input_decode_errors_total,
        .queue_full = sim_net.counters.queue_full_total,
        .damage_total = server.sim.health.damage_applied_total,
        .deaths_total = server.sim.health.deaths_total,
        .delivered = sim_net.counters.delivered_total,
        .dropped = sim_net.counters.dropped_total,
        .prediction_error_m_max = 0,
        .clients_unseen = 0,
        .hits = .{ .checked = 0, .invalid = 0 },
        .input_lookups_hit = server.net.counters.input_lookups_hit_total,
        .input_lookups_missed = server.net.counters.input_lookups_missed_total,
    };
    for (clients) |client| {
        const slot = client.net.client_handshake.server_conn_index;
        assert(slot < limits.MAX_NET_CONNECTIONS);
        if (client.net.transport.connections[slot].state == .connected) outcome.clients_connected += 1;
        outcome.decode_errors += client.net.counters.delta_decode_errors_total;
        if (predictionErrorM(client)) |error_m| {
            outcome.prediction_error_m_max = @max(outcome.prediction_error_m_max, error_m);
        } else {
            outcome.clients_unseen += 1;
        }
        if (soak_peer.soakPeerLatestPublished(client)) |snap| {
            outcome.fingerprint = std.hash.XxHash3.hash(outcome.fingerprint, std.mem.asBytes(snap));
        }
    }
    outcome.fingerprint ^= sim_net.trace_hash;
    return outcome;
}

/// Distance between the client's predicted position and its own entry in
/// the last snapshot it decoded, or null when that snapshot lacks it.
fn predictionErrorM(client: *const soak_peer.SoakPeer) ?f32 {
    assert(!client.is_host);
    const decoded = client.net.latest_decoded orelse return null;
    const my_id = clientPlayerId(client);
    assert(decoded.player_count <= limits.MAX_PLAYERS);
    for (0..decoded.player_count) |index| {
        if (decoded.player_ids[index] != my_id) continue;
        const authoritative = decoded.players[index].transform.position;
        return authoritative.sub(client.sim.player.position).length();
    }
    return null;
}

/// Hits in `log`, from the server tick just run, that the checker
/// cannot justify. It rebuilds each shot without the capsule packing or
/// ray test that accepted it: the ray from the firer's eye along its
/// look direction, the target's pose (live for the host's fire, else
/// the history slot the firer's view tick selects), and the hitbox from
/// the player model's constants. A valid hit rewound within the history
/// window, its contact point is where the ray enters the target's
/// hitbox, and no wall comes first.
fn countInvalidHits(server: *const soak_peer.SoakPeer, log: *const damage.HitLog) u64 {
    assert(server.is_host);
    assert(log.count <= log.records.len);
    var invalid: u64 = 0;
    for (log.records[0..log.count]) |*record| {
        const firer = firerOf(server, record.firer_id);
        const target = targetPositionAtFire(server, record) orelse {
            invalid += 1;
            continue;
        };
        const ray = math.Ray.init(pawn.eyePosition(firer), pawn.lookDirection(firer));
        if (!insideHitbox(ray.at(record.distance_m), target, record.region)) invalid += 1;
        if (!isEntryPoint(ray, record.distance_m, target, record.region)) invalid += 1;
        // A zero-distance hit (eye inside the target) has no ray for a
        // wall to block, and `traceRay` requires a positive length.
        if (record.distance_m > HIT_TOLERANCE_M) {
            const wall = accel.traceRay(server.bvh, ray, record.distance_m);
            if (wall.hit and wall.t < record.distance_m - HIT_TOLERANCE_M) invalid += 1;
        }
    }
    return invalid;
}

/// Whether `distance_m` is where `ray` enters the target's `region`
/// volume: the contact lies on that cylinder's surface and the ray is
/// moving inward there. Checked in position space on purpose: along a
/// grazing ray a millimetre of radial error is centimetres of distance,
/// but moving along the ray barely moves the point off the surface.
/// A pose a tick stale puts the contact ~5 cm off the true surface.
/// Distance 0 is an eye already inside the target (players can overlap
/// at a shared spawn), which the ray test reports as entry at 0.
fn isEntryPoint(ray: math.Ray, distance_m: f32, target: math.Vec3, region: weapons.HitRegion) bool {
    assert(distance_m >= 0);
    assert(std.math.isFinite(distance_m));
    if (distance_m <= HIT_TOLERANCE_M) {
        return insideHitbox(ray.origin, target, .body) or insideHitbox(ray.origin, target, .head);
    }
    const volume = hitboxVolume(region);
    const point = ray.at(distance_m);
    const offset_x = point.x() - target.x();
    const offset_y = point.y() - target.y();
    const radial_m = @sqrt(offset_x * offset_x + offset_y * offset_y);
    const offset_z = point.z() - (target.z() + volume.centre_z_offset_m);
    const half_height_m = volume.height_m * 0.5;
    // Side wall: on the radius, within the height, moving inward.
    const on_side = @abs(radial_m - volume.radius_m) <= HIT_TOLERANCE_M and
        @abs(offset_z) <= half_height_m + HIT_TOLERANCE_M;
    if (on_side) {
        const inward = offset_x * ray.direction.x() + offset_y * ray.direction.y();
        if (inward <= HIT_TOLERANCE_M) return true;
    }
    // Cap: on an end plane, within the radius, moving toward the middle.
    const on_cap = @abs(@abs(offset_z) - half_height_m) <= HIT_TOLERANCE_M and
        radial_m <= volume.radius_m + HIT_TOLERANCE_M;
    if (on_cap) {
        if (offset_z * ray.direction.z() <= 0) return true;
    }
    return false;
}

fn firerOf(server: *const soak_peer.SoakPeer, firer_id: u8) *const pawn.Player {
    if (firer_id == snapshot.PLAYER_ID_HOST) return &server.sim.player;
    assert(firer_id < limits.MAX_NET_PLAYERS);
    return &server.peer_players.players[firer_id];
}

/// The target's position the shot should have been tested against, or
/// null when the rewind was out of bounds. The host fires at live
/// poses, which nothing has moved since. A peer fires at its view tick,
/// clamped to the newest recorded tick, which during the fire was the
/// previous one: sim records each tick's poses after its shots.
fn targetPositionAtFire(server: *const soak_peer.SoakPeer, record: *const damage.HitRecord) ?math.Vec3 {
    assert(record.target_id != record.firer_id);
    if (record.firer_id == snapshot.PLAYER_ID_HOST) {
        assert(record.target_id < limits.MAX_NET_PLAYERS);
        return server.peer_players.players[record.target_id].position;
    }
    const history = server.player_history.?;
    if (record.view_tick == 0) return null;
    if (record.tick < 2) return null;
    const latest_tick: u32 = @intCast(record.tick - 1);
    const pose_tick = @min(record.view_tick, latest_tick);
    if (latest_tick - pose_tick > limits.SNAPSHOT_HISTORY_TICKS - 1) return null;
    const slot = pose_history.playerHistoryLookup(history, pose_tick) orelse return null;
    assert(slot.player_count <= limits.MAX_PLAYERS);
    for (0..slot.player_count) |index| {
        if (slot.player_ids[index] == record.target_id) return slot.players[index].position;
    }
    return null;
}

/// Whether `point` lies inside the region's cylinder for a player
/// standing at `position`.
fn insideHitbox(point: math.Vec3, position: math.Vec3, region: weapons.HitRegion) bool {
    const volume = hitboxVolume(region);
    const offset_x = point.x() - position.x();
    const offset_y = point.y() - position.y();
    const radial_m = @sqrt(offset_x * offset_x + offset_y * offset_y);
    const vertical_m = @abs(point.z() - (position.z() + volume.centre_z_offset_m));
    return radial_m <= volume.radius_m + HIT_TOLERANCE_M and vertical_m <= volume.height_m * 0.5 + HIT_TOLERANCE_M;
}

const HitboxVolume = struct { centre_z_offset_m: f32, height_m: f32, radius_m: f32 };

/// The region's cylinder, from the player model the server's hitboxes
/// are also built from.
fn hitboxVolume(region: weapons.HitRegion) HitboxVolume {
    const volume: HitboxVolume = switch (region) {
        .body => .{ .centre_z_offset_m = pawn.BODY_CENTER_Z_OFFSET_M, .height_m = pawn.BODY_HEIGHT_M, .radius_m = pawn.BODY_RADIUS_M },
        .head => .{ .centre_z_offset_m = pawn.HEAD_CENTER_Z_OFFSET_M, .height_m = pawn.HEAD_HEIGHT_M, .radius_m = pawn.HEAD_RADIUS_M },
    };
    assert(volume.radius_m > 0);
    assert(volume.height_m > 0);
    return volume;
}

/// The first invariant `outcome` breaks, or null when it holds them all.
fn violation(outcome: *const Outcome, client_count: u32) ?[]const u8 {
    assert(client_count >= 1);
    assert(client_count <= MAX_CLIENTS);
    if (outcome.clients_connected != client_count) return "a client lost its connection to the server";
    if (outcome.clients_unseen != 0) return "a client never found itself in a decoded snapshot";
    if (outcome.prediction_error_m_max > PREDICTION_TOLERANCE_M) {
        return "a settled client's prediction did not converge on the server's position";
    }
    if (outcome.server_peers_connected != client_count) return "the server lost a client";
    if (outcome.decode_errors != 0) return "a snapshot delta or input packet failed to decode";
    if (outcome.queue_full != 0) return "the simulated network ran out of datagram slots";
    // Loss (< 10%) and the timing loop's settling cost a few percent;
    // a client running behind the server costs all of it.
    if (outcome.input_lookups_hit < outcome.input_lookups_missed * 4) {
        return "the server simulated over a fifth of peer ticks without that tick's input";
    }
    if (outcome.hits.invalid != 0) return "the server accepted a hit the target's rewound hitbox does not justify";
    return null;
}

// =============================================================================
// Tests
// =============================================================================
//
// One short fixed seed through the whole VOPR path, so `zig build test`
// catches a determinism leak or a broken invariant without anyone running
// `zig build vopr`. The seed is arbitrary; the test asserts the scenario
// it draws has faults switched on, so it keeps covering loss and jitter.

test "vopr: a faulty seed replays to the same fingerprint and holds every invariant" {
    const gpa = std.testing.allocator;
    const bvh = try buildBvh(gpa);
    defer gpa.destroy(bvh);

    const seed: u64 = 0xF4A6_5EED;
    const scenario = scenarioFromSeed(seed);
    try std.testing.expect(scenario.faults.drop_u16 > 0);
    try std.testing.expect(scenario.faults.latency_ns_max > scenario.faults.latency_ns_min);

    const first = try runSeed(gpa, bvh, seed, 512);
    const second = try runSeed(gpa, bvh, seed, 512);
    try std.testing.expectEqual(first.fingerprint, second.fingerprint);
    try std.testing.expectEqual(@as(?[]const u8, null), violation(&first, scenario.client_count));
    try std.testing.expect(first.dropped > 0);
    try std.testing.expect(first.hits.checked > 0);
}

test "vopr: parseOptions reads every flag and rejects bad input" {
    const options = try parseOptions(&.{ "vopr", "--skyline", "--seed", "0x10", "--ticks", "64" });
    try std.testing.expect(options.skyline);
    try std.testing.expectEqual(@as(?u64, 16), options.seed);
    try std.testing.expectEqual(@as(u32, 64), options.ticks);
    const batch = try parseOptions(&.{ "vopr", "--base-seed", "7", "--seeds", "3" });
    try std.testing.expectEqual(@as(?u64, 7), batch.base_seed);
    try std.testing.expect(!batch.skyline);
    try std.testing.expectEqual(@as(u32, 3), batch.seed_count);
    try std.testing.expectError(error.UnknownFlag, parseOptions(&.{ "vopr", "--sed", "1" }));
    try std.testing.expectError(error.MissingArgument, parseOptions(&.{ "vopr", "--seed" }));
    try std.testing.expectError(error.BadTickCount, parseOptions(&.{ "vopr", "--ticks", "0" }));
}
