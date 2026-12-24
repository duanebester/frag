//! The VOPR as an API: play one simulated match and judge it.
//!
//! `run(course, scenario, seed)` plays a whole match (a server plus bot
//! clients, through the real handshake, input, snapshot-delta, lag-comp
//! and reconcile code) over a simulated network, and returns what
//! happened. `violation` names the first broken invariant, if any. The
//! command line (`src/vopr.zig`), `zig build test` and later the map
//! search all go through these two calls.
//!
//!   * A `Course` is a map ready to play: baked, with its collision tree
//!     and the routes the explorer found. Building one also judges the
//!     map itself (`course.routes.report`).
//!   * A `Scenario` says what the players do (`bench/scenario.zig`).
//!   * The seed decides everything else: player count, latency, jitter,
//!     loss, duplicates, destinations and routes. Same seed, same match.
//!
//! Bots move along explored routes, so they climb and jump wherever a
//! player could. In a fight each turns toward the nearest live player in
//! its own view of the world with the gameplay bot's aim (`ai_bot.aimAt`)
//! and fires when the aim settles. A client aims at where it *sees* a
//! target, so its hits depend on lag-comp rewinding to that view.
//!
//! After the last step comes a settle phase: the network heals and every
//! bot stands still for `SETTLE_TICKS`, longer than a respawn. Then each
//! client's prediction must match its own entry in the server's latest
//! snapshot, tick for tick.

const std = @import("std");
const assert = std.debug.assert;

const accel = @import("../core/bvh.zig");
const ai_bot = @import("../ai/bot.zig");
const combat_log = @import("../sim/combat_log.zig");
const damage = @import("../sim/systems/damage.zig");
const geom = @import("../geom/comptime.zig");
const input_log = @import("../sim/input_history.zig");
const input_state = @import("../game/input_state.zig");
const limits = @import("../limits.zig");
const map_bake = @import("../geom/bake.zig");
const maps = @import("../maps/maps.zig");
const math = @import("../core/math.zig");
const melee = @import("../sim/systems/melee.zig");
const grenade = @import("../sim/systems/grenade.zig");
const network = @import("../net/net.zig");
const pathing = @import("../ai/routes.zig");
const pawn = @import("../game/player.zig");
const pose_history = @import("../sim/player_history.zig");
const rng = @import("../core/rng.zig");
const script = @import("scenario.zig");
const sim_network = @import("../net/sim_network.zig");
const snapshot = @import("../core/snapshot.zig");
const soak_peer = @import("soak_peer.zig");
const socket = @import("../platform/socket.zig");
const tick = @import("../sim/tick.zig");
const transport = @import("../net/transport.zig");
const weapons = @import("../sim/weapons.zig");

const MAX_CLIENTS = script.MAX_CLIENTS;
const MAX_SEATS = MAX_CLIENTS + 1;

/// Settle phase length: 6 s, longer than the 4 s respawn so a player who
/// died at the bell is back on its feet and reconciled before the check.
const SETTLE_TICKS: u32 = 6 * limits.SIM_HZ;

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

/// Longest a `go_to` step may take: respawning (4 s) and then crossing
/// the longest route on either map (about 12 s), with room to spare.
const GO_TO_TICKS_MAX: u32 = 45 * limits.SIM_HZ;

/// Solid closer than this to a player's axis means they are inside it.
/// The capsule is 0.4 m wide and is pushed out of walls every tick, so
/// being squeezed this far in is never normal contact.
const WALL_CLEARANCE_M: f32 = 0.2;

comptime {
    assert(SETTLE_TICKS > limits.SIM_HZ * 5);
    assert(MAX_SEATS <= limits.SIM_NETWORK_MAX_ENDPOINTS);
    assert(MAX_CLIENTS < limits.MAX_NET_PLAYERS);
    assert(WALL_CLEARANCE_M < pawn.PLAYER_RADIUS);
}

/// A map ready to play, plus what matches on it have covered so far.
/// Matches read `maps.active`, which a process sets once, so a process
/// has one course.
pub const Course = struct {
    pool: *map_bake.MapPool,
    map: *const geom.BakedMap,
    bvh: *accel.Bvh,
    routes: *pathing.Routes,
    visited: []bool,

    pub fn init(gpa: std.mem.Allocator, desc: *const map_bake.MapDesc) !Course {
        const pool = try gpa.create(map_bake.MapPool);
        errdefer gpa.destroy(pool);
        const map = try map_bake.bake(pool, desc);

        const bvh = try gpa.create(accel.Bvh);
        errdefer gpa.destroy(bvh);
        accel.initInPlace(bvh);
        accel.buildFromMesh(bvh, map.vertices, map.indices);

        const routes = try gpa.create(pathing.Routes);
        errdefer gpa.destroy(routes);
        try pathing.explore(routes, map, bvh);

        const visited = try gpa.alloc(bool, routes.count);
        @memset(visited, false);
        // Last, because nothing can undo it.
        maps.activate(map);
        assert(maps.active == map);
        assert(visited.len > 0);
        return .{ .pool = pool, .map = map, .bvh = bvh, .routes = routes, .visited = visited };
    }

    pub fn visitedCount(self: *const Course) u32 {
        assert(self.visited.len == self.routes.count);
        var count: u32 = 0;
        for (self.visited) |seen| count += @intFromBool(seen);
        assert(count <= self.routes.count);
        return count;
    }

    /// Share of zone `zone`'s places that somebody stood on.
    pub fn zoneShare(self: *const Course, zone: u32) f32 {
        assert(zone < self.map.zones.len);
        assert(self.visited.len == self.routes.count);
        var total: u32 = 0;
        var seen: u32 = 0;
        for (self.visited, self.routes.positions[0..self.routes.count]) |visited, position| {
            if ((pathing.zonesAt(self.map, position) >> @intCast(zone)) & 1 == 0) continue;
            total += 1;
            seen += @intFromBool(visited);
        }
        if (total == 0) return 0;
        return @as(f32, @floatFromInt(seen)) / @as(f32, @floatFromInt(total));
    }
};

/// What the seed picks for a match.
pub const Conditions = struct {
    client_count: u32,
    faults: sim_network.Faults,
};

pub const Outcome = struct {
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
    /// Player-ticks spent off the map or inside something solid.
    places: PlaceTally,
    /// Bit i is set when someone entered the map's zone i.
    zones_visited: u64,
    /// The `go_to` step that somebody never finished.
    step_unfinished: ?u32,
};

const HitTally = struct { checked: u64, invalid: u64, swings: u64, blasts: u64 };
const PlaceTally = struct { off_map: u64, in_wall: u64, first: ?math.Vec3 };

/// What each player is doing. Seat 0 is the host, seat i + 1 client i.
const Cast = struct {
    walkers: [MAX_SEATS]pathing.Walker,
    randoms: [MAX_SEATS]rng.Rng,
    planner: pathing.Planner,
    /// Last tick's positions, to catch a player crossing a wall.
    positions: [MAX_SEATS]?math.Vec3,
};

/// Progress through the scenario's steps.
const Director = struct {
    steps: []const script.Step,
    index: u32,
    step_ticks: u32,
    /// Seats that have reached the current `go_to` zone.
    arrived: u32,
    failed: ?u32,

    fn playing(self: *const Director) bool {
        assert(self.index <= self.steps.len);
        return self.index < self.steps.len and self.failed == null;
    }
};

/// The seed decides the conditions. A separate generator from the one the
/// network uses, so this draw cannot shift the network's rolls.
pub fn conditionsFrom(scenario: *const script.Scenario, seed: u64) Conditions {
    var random: rng.Rng = undefined;
    rng.initInPlace(&random, seed ^ 0x5CE7_A210_5CE7_A210);
    const spread = scenario.clients.max - scenario.clients.min;
    const client_count = scenario.clients.min + rng.next_u32_below(&random, spread + 1);
    const latency_ms_min: u64 = rng.next_u32_below(&random, 40);
    const jitter_ms: u64 = rng.next_u32_below(&random, 60);
    assert(client_count >= 1);
    assert(client_count <= MAX_CLIENTS);
    return .{
        .client_count = client_count,
        .faults = .{
            .latency_ns_min = latency_ms_min * std.time.ns_per_ms,
            .latency_ns_max = (latency_ms_min + jitter_ms) * std.time.ns_per_ms,
            .drop_u16 = @intCast(rng.next_u32_below(&random, 6554)), // < 10%
            .duplicate_u16 = @intCast(rng.next_u32_below(&random, 3277)), // < 5%
        },
    };
}

/// Play one match and report what happened. The scenario must have passed
/// `validate` for this course's map.
pub fn run(gpa: std.mem.Allocator, course: *Course, scenario: *const script.Scenario, seed: u64) !Outcome {
    assert(maps.active == course.map);
    const conditions = conditionsFrom(scenario, seed);

    const sim_net = try gpa.create(sim_network.SimNetwork);
    defer gpa.destroy(sim_net);
    sim_network.initInPlace(sim_net, seed, conditions.faults);

    const server = try gpa.create(soak_peer.SoakPeer);
    defer gpa.destroy(server);
    try soak_peer.soakPeerInitInPlaceSimulated(server, gpa, course.bvh, .{
        .mode = .server,
        .listen_endpoint = .{ .host_addr = 0, .host_port = 0, ._pad = 0 },
        .connect_endpoint = std.mem.zeroes(socket.Endpoint),
    }, 0, seed, sim_net);
    defer soak_peer.soakPeerDeinit(server);

    var client_slots: [MAX_CLIENTS]*soak_peer.SoakPeer = undefined;
    var built: u32 = 0;
    defer freeClients(gpa, client_slots[0..built]);
    while (built < conditions.client_count) : (built += 1) {
        const client = try gpa.create(soak_peer.SoakPeer);
        errdefer gpa.destroy(client);
        try soak_peer.soakPeerInitInPlaceSimulated(client, gpa, course.bvh, .{
            .mode = .client,
            .listen_endpoint = std.mem.zeroes(socket.Endpoint),
            .connect_endpoint = try transport.transportLocalEndpoint(&server.net.transport),
        }, built + 1, seed, sim_net);
        client_slots[built] = client;
    }

    const cast = try gpa.create(Cast);
    defer gpa.destroy(cast);
    castInitInPlace(cast, seed);
    return play(course, scenario, cast, server, client_slots[0..built], sim_net, seed);
}

noinline fn castInitInPlace(self: *Cast, seed: u64) void {
    // Its own stream, so routes do not shift the network's rolls.
    var state = seed ^ 0x2007_E5_2007_E5;
    for (&self.walkers, &self.randoms) |*walker, *random| {
        walker.initInPlace();
        rng.initInPlace(random, rng.splitMix64(&state));
    }
    self.positions = @splat(null);
    assert(self.walkers[0].goal == null);
    assert(self.positions[0] == null);
}

/// Every step of the scenario, then the settle phase.
fn play(
    course: *Course,
    scenario: *const script.Scenario,
    cast: *Cast,
    server: *soak_peer.SoakPeer,
    clients: []*soak_peer.SoakPeer,
    sim_net: *sim_network.SimNetwork,
    seed: u64,
) Outcome {
    assert(scenario.steps.len > 0);
    assert(clients.len > 0);
    var hit_log: damage.HitLog = undefined;
    hit_log.count = 0;
    tick.simAttachHitLog(&server.sim, &hit_log);
    var hits: HitTally = .{ .checked = 0, .invalid = 0, .swings = 0, .blasts = 0 };
    var combat_seen: u64 = 0;
    var places: PlaceTally = .{ .off_map = 0, .in_wall = 0, .first = null };
    var zones_visited: u64 = 0;
    var director: Director = .{ .steps = scenario.steps, .index = 0, .step_ticks = 0, .arrived = 0, .failed = null };

    var fingerprint: u64 = seed;
    var settled: u32 = 0;
    var t: u32 = 1;
    while (settled < SETTLE_TICKS) : (t += 1) {
        const playing = director.playing();
        if (!playing) {
            if (settled == 0) sim_network.setFaults(sim_net, sim_network.FAULTS_NONE);
            settled += 1;
        }
        sim_network.advance(sim_net, @as(u64, t) * tick.TICK_PERIOD_NS);
        stepTick(course, cast, server, clients, t, if (playing) &director else null);
        hits.checked += hit_log.count;
        hits.invalid += countInvalidHits(server, &hit_log);
        hit_log.count = 0;
        while (server.sim.combat.next(&combat_seen)) |hit| {
            switch (hit.kind) {
                .body, .head => {},
                .melee => {
                    hits.swings += 1;
                    hits.invalid += @intFromBool(!swingCouldLand(server, &hit));
                },
                .grenade => {
                    hits.blasts += 1;
                    hits.invalid += @intFromBool(!blastCouldLand(server, &hit));
                },
            }
        }
        const seen = checkPlaces(course, cast, server, &places);
        zones_visited |= seen.zones;
        if (playing) advance(course, cast, &director, seen.seats_by_zone[0..], @intCast(clients.len + 1));
        if (soak_peer.soakPeerLatestPublished(server)) |snap| {
            fingerprint = std.hash.XxHash3.hash(fingerprint, std.mem.asBytes(snap));
        }
    }
    var outcome = outcomeOf(server, clients, sim_net, fingerprint);
    outcome.hits = hits;
    outcome.places = places;
    outcome.zones_visited = zones_visited;
    outcome.step_unfinished = director.failed;
    return outcome;
}

/// Count a tick against the current step and move on when it is done.
fn advance(course: *const Course, cast: *Cast, director: *Director, seats_by_zone: []const u32, seat_count: u32) void {
    assert(director.playing());
    assert(seat_count <= MAX_SEATS);
    director.step_ticks += 1;
    const done = switch (director.steps[director.index]) {
        .go_to => |name| done: {
            // Validated against this map, so the zone exists.
            director.arrived |= seats_by_zone[script.zoneIndex(course.map, name).?];
            const all = (@as(u32, 1) << @intCast(seat_count)) - 1;
            if (director.arrived == all) break :done true;
            if (director.step_ticks >= GO_TO_TICKS_MAX) director.failed = director.index;
            break :done false;
        },
        .fight => |fight| director.step_ticks >= @as(u32, @intFromFloat(@ceil(fight.seconds * limits.SIM_HZ))),
    };
    if (!done) return;
    director.index += 1;
    director.step_ticks = 0;
    director.arrived = 0;
    // The next step picks its own destinations.
    for (&cast.walkers) |*walker| walker.goal = null;
}

const Seen = struct { zones: u64, seats_by_zone: [limits.MAX_MAP_ZONES]u32 };

/// Where the server says everyone is. Tallies players who are somewhere
/// they cannot be and marks the places and zones they reached.
fn checkPlaces(course: *Course, cast: *Cast, server: *const soak_peer.SoakPeer, tally: *PlaceTally) Seen {
    assert(server.is_host);
    var seen: Seen = .{ .zones = 0, .seats_by_zone = @splat(0) };
    for (0..MAX_SEATS) |seat| {
        const player = seatPlayer(server, @intCast(seat)) orelse {
            cast.positions[seat] = null;
            continue;
        };
        const position = player.position;
        const off_map = !pathing.insideMap(course.map, position);
        const in_wall = !off_map and insideSolid(course.bvh, cast.positions[seat], position);
        cast.positions[seat] = position;
        tally.off_map += @intFromBool(off_map);
        tally.in_wall += @intFromBool(in_wall);
        if (off_map or in_wall) {
            if (tally.first == null) tally.first = position;
            continue;
        }
        if (player.on_ground) {
            if (pathing.placeAt(course.routes, position)) |index| course.visited[index] = true;
        }
        const zones = pathing.zonesAt(course.map, position);
        seen.zones |= zones;
        for (course.map.zones, 0..) |_, zone| {
            if ((zones >> @intCast(zone)) & 1 == 1) seen.seats_by_zone[zone] |= @as(u32, 1) << @intCast(seat);
        }
    }
    return seen;
}

/// The server's player in `seat`. Peer slots follow connection order,
/// which need not be client order, but each seat is one player all match.
fn seatPlayer(server: *const soak_peer.SoakPeer, seat: u32) ?*const pawn.Player {
    assert(seat < MAX_SEATS);
    assert(server.is_host);
    if (seat == 0) return &server.sim.player;
    if (server.peer_players.state[seat - 1] != .active) return null;
    return &server.peer_players.players[seat - 1];
}

/// Whether a player's axis is buried in, or just passed through, geometry.
fn insideSolid(bvh: *const accel.Bvh, previous: ?math.Vec3, position: math.Vec3) bool {
    assert(position.isFinite());
    assert(bvh.tri_count > 0);
    const half_axis = pawn.PLAYER_HEIGHT * 0.5 - pawn.PLAYER_RADIUS;
    const foot = position.sub(math.Vec3.init(0, 0, half_axis));
    if (accel.traceRay(bvh, math.Ray.init(foot, math.Vec3.z_axis), half_axis * 2).hit) return true;
    for ([_]math.Vec3{
        math.Vec3.init(1, 0, 0), math.Vec3.init(-1, 0, 0),
        math.Vec3.init(0, 1, 0), math.Vec3.init(0, -1, 0),
    }) |direction| {
        if (accel.traceRay(bvh, math.Ray.init(position, direction), WALL_CLEARANCE_M).hit) return true;
    }
    const moved = position.sub(previous orelse return false);
    const distance = moved.length();
    // A respawn is a jump across the map, not a walk through its walls.
    if (distance < 1e-4 or distance > 1.0) return false;
    return accel.traceRay(bvh, math.Ray.init(previous.?, moved.scale(1.0 / distance)), distance).hit;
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
/// polls, publishes, and admits or retires peers. No director means the
/// settle phase: everyone stands still.
fn stepTick(
    course: *const Course,
    cast: *Cast,
    server: *soak_peer.SoakPeer,
    clients: []*soak_peer.SoakPeer,
    t: u32,
    director: ?*const Director,
) void {
    assert(server.is_host);
    assert(t > 0);
    for (clients, 1..) |client, seat| {
        assert(!client.is_host);
        const command = commandFor(course, cast, @intCast(seat), director, .{
            .me = &client.sim.player,
            .world = client.net.latest_decoded,
            .my_id = clientPlayerId(client),
        });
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

    const command = commandFor(course, cast, 0, director, .{
        .me = &server.sim.player,
        .world = soak_peer.soakPeerLatestPublished(server),
        .my_id = snapshot.PLAYER_ID_HOST,
    });
    tick.tickOnce(&server.sim, tick.TICK_PERIOD_S, &command);
    network.netTick(server.net, t, null);
    if (soak_peer.soakPeerLatestPublished(server)) |snap| network.serverPublishToPeers(server.net, snap, t);
    soak_peer.reconcilePeerPlayersHarness(server);
    _ = soak_peer.soakPeerDrainAudio(server);
}

/// What a bot knows: itself, and the last world it was told about.
const View = struct {
    me: *const pawn.Player,
    world: ?*const snapshot.WorldSnapshot,
    my_id: u8,
};

/// A bot's command this tick: follow its route, and in a fight aim and
/// shoot at the nearest live player while doing so.
fn commandFor(course: *const Course, cast: *Cast, seat: u32, director: ?*const Director, view: View) input_state.FrameCommand {
    assert(seat < MAX_SEATS);
    assert(view.me.position.isFinite());
    const orders = director orelse return input_state.zero_command;
    // Before the first snapshot a client has no body on the server yet.
    const world = view.world orelse return input_state.zero_command;
    const walker = &cast.walkers[seat];
    if (!isAlive(world, view.my_id)) {
        // It will wake up at a spawn, so the route is no use any more.
        walker.goal = null;
        return input_state.zero_command;
    }
    const zone: ?u32 = switch (orders.steps[orders.index]) {
        .go_to => |name| script.zoneIndex(course.map, name),
        .fight => null,
    };
    const fighting = zone == null;
    if (walker.goal == null) pickGoal(course, walker, zone, &cast.randoms[seat]);
    const push = pathing.steer(walker, &cast.planner, course.routes, view.me);
    // Never settle: a goal on a zone's edge can leave a player a hair
    // outside it, so a `go_to` keeps roaming the zone until all are in.
    if (push.arrived) walker.goal = null;

    var command = input_state.zero_command;
    // Every third player brings the sniper, so both weapons meet the network.
    if (seat % 3 == 1) command.weapon = .sniper;
    const target = if (fighting) nearestTarget(world, view.my_id, view.me.position) else null;
    if (target) |point| {
        const aim = ai_bot.aimAt(view.me, point);
        command.mouse_delta_x = aim.dx;
        command.mouse_delta_y = aim.dy;
        command.fire = aim.fire;
        // From where a swing's dash just about reaches.
        const way = point.sub(view.me.position);
        const flat = @sqrt(way.x() * way.x() + way.y() * way.y());
        if (flat < 2.5) command.melee = 1;
        // Near enough to land by the target, far enough to live.
        if (flat > 6 and flat < 17 and aim.fire > 0.5) command.grenade = 1;
    } else command.reload = 1;
    pathing.steerCommand(&command, view.me, push);
    assert(command.fire == 0.0 or command.fire == 1.0);
    return command;
}

/// In a fight, half the trips go to a named zone and half to any place, so
/// small raised zones see as much traffic as the open floor.
fn pickGoal(course: *const Course, walker: *pathing.Walker, zone: ?u32, random: *rng.Rng) void {
    assert(walker.goal == null);
    assert(course.routes.count > 0);
    const zone_count: u32 = @intCast(course.map.zones.len);
    const wanted = zone orelse wanted: {
        if (zone_count == 0 or rng.next_u32_below(random, 2) == 0) break :wanted null;
        break :wanted rng.next_u32_below(random, zone_count);
    };
    // Null when nobody can stand in the zone. The explorer has already
    // reported that, and the walker just holds still.
    const goal = pathing.pickPlace(course.routes, course.map, wanted, random) orelse return;
    walker.setGoal(goal, random);
}

fn isAlive(world: *const snapshot.WorldSnapshot, my_id: u8) bool {
    assert(world.player_count <= limits.MAX_PLAYERS);
    for (world.player_ids[0..world.player_count], world.players[0..world.player_count]) |id, *player| {
        if (id == my_id) return player.health > 0;
    }
    return false;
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
        .hits = .{ .checked = 0, .invalid = 0, .swings = 0, .blasts = 0 },
        .places = .{ .off_map = 0, .in_wall = 0, .first = null },
        .zones_visited = 0,
        .step_unfinished = null,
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

/// Distance between where the client predicted it would be at the last
/// decoded snapshot's tick and where that snapshot says it was, or null
/// when the snapshot lacks it. Same tick on both sides: a player standing
/// on a ramp creeps downhill, so the client's position now is already a
/// little past an old snapshot that agrees with it.
fn predictionErrorM(client: *const soak_peer.SoakPeer) ?f32 {
    assert(!client.is_host);
    const decoded = client.net.latest_decoded orelse return null;
    const my_id = clientPlayerId(client);
    assert(decoded.player_count <= limits.MAX_PLAYERS);
    for (0..decoded.player_count) |index| {
        if (decoded.player_ids[index] != my_id) continue;
        const predicted = input_log.inputHistoryLookup(client.input_history.?, @intCast(decoded.tick)) orelse
            return std.math.inf(f32); // Nothing left to compare: far out of step.
        return decoded.players[index].transform.position.sub(predicted.player.position).length();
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

/// Whether a melee hit from the tick just run was close enough, with no
/// wall between. Nobody has moved since, not even the dead.
fn swingCouldLand(server: *const soak_peer.SoakPeer, hit: *const combat_log.Hit) bool {
    assert(hit.kind == .melee);
    const seat = if (hit.victim == limits.MAX_NET_PLAYERS) 0 else hit.victim + 1;
    const victim = seatPlayer(server, seat) orelse return false;
    const way = victim.position.sub(hit.from);
    const distance = way.length();
    assert(std.math.isFinite(distance));
    if (@sqrt(way.x() * way.x() + way.y() * way.y()) > melee.REACH_M + HIT_TOLERANCE_M) return false;
    if (distance < 0.1) return true;
    return !accel.traceRay(server.bvh, math.Ray.init(hit.from, way.scale(1 / distance)), distance).hit;
}

/// Whether a blast from the tick just run was near enough, with the
/// victim's head or chest in the open.
fn blastCouldLand(server: *const soak_peer.SoakPeer, hit: *const combat_log.Hit) bool {
    assert(hit.kind == .grenade);
    assert(hit.from.isFinite());
    const seat = if (hit.victim == limits.MAX_NET_PLAYERS) 0 else hit.victim + 1;
    const victim = seatPlayer(server, seat) orelse return false;
    const furthest = grenade.BLAST_RADIUS_M + pawn.PLAYER_HEIGHT * 0.5 + pawn.PLAYER_RADIUS;
    if (victim.position.sub(hit.from).length() > furthest) return false;
    for ([_]math.Vec3{ pawn.bodyCenterPosition(victim), pawn.eyePosition(victim) }) |point| {
        const way = point.sub(hit.from);
        const distance = way.length();
        if (distance < 0.1) return true;
        if (!accel.traceRay(server.bvh, math.Ray.init(hit.from, way.scale(1 / distance)), distance).hit) return true;
    }
    return false;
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
pub fn violation(outcome: *const Outcome, client_count: u32) ?[]const u8 {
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
    if (outcome.places.off_map != 0) return "a player left the map";
    if (outcome.places.in_wall != 0) return "a player was inside something solid";
    if (outcome.step_unfinished != null) return "a player never reached the zone it was sent to";
    if (outcome.hits.invalid != 0) return "the server accepted a hit the target's rewound hitbox does not justify";
    return null;
}

// =============================================================================
// Tests
// =============================================================================

test "vopr: one faulty seed walks, fights, replays, and holds every invariant" {
    // One course for the whole test process, because matches read
    // `maps.active`, which can be set only once.
    const testing = std.testing;
    // Never freed: later tests read the map through that pointer.
    var course = try Course.init(std.heap.page_allocator, &@import("../maps/arena.zig").desc);
    try testing.expect(course.routes.report.sound(course.map));

    const scenario: script.Scenario = .{ .steps = &.{ .{ .go_to = "catwalk" }, .{ .fight = .{ .seconds = 4 } } } };
    try scenario.validate(course.map);
    const seed: u64 = 0xF4A6_5EED;
    const conditions = conditionsFrom(&scenario, seed);
    try testing.expect(conditions.faults.drop_u16 > 0);
    try testing.expect(conditions.faults.latency_ns_max > conditions.faults.latency_ns_min);

    const first = try run(testing.allocator, &course, &scenario, seed);
    const second = try run(testing.allocator, &course, &scenario, seed);
    try testing.expectEqual(first.fingerprint, second.fingerprint);
    try testing.expectEqual(@as(?[]const u8, null), violation(&first, conditions.client_count));
    try testing.expect(first.dropped > 0);
    try testing.expect(first.hits.checked > 0);
    try testing.expect(course.zoneShare(script.zoneIndex(course.map, "catwalk").?) > 0);

    // The wall check: quiet everywhere a player can stand, loud just under
    // the mid pillar's skin (radius 1.5) and on stepping through it.
    for (course.routes.positions[0..course.routes.count]) |place| {
        try testing.expect(!insideSolid(course.bvh, null, place));
    }
    try testing.expect(insideSolid(course.bvh, null, math.Vec3.init(1.4, 0, 0.9)));
    const deep = math.Vec3.init(1.1, 0, 0.9);
    try testing.expect(!insideSolid(course.bvh, null, deep));
    try testing.expect(insideSolid(course.bvh, math.Vec3.init(1.95, 0, 0.9), deep));
}
