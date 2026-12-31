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
//! target, so its hits depend on lag-comp rewinding to that view. Every
//! third player instead runs people down and swings at them, so that bodies
//! meet (`bench/body_check.zig`).
//!
//! In a messy scenario people also come and go, lines go dead and packets
//! arrive damaged (`bench/crowd.zig`).
//!
//! After the last step comes a settle phase: the network heals, everyone
//! who is missing comes back, and every bot stands still for
//! `SETTLE_TICKS`, longer than a last grenade and a respawn. Then each
//! client's prediction must match its own entry in the server's latest
//! snapshot, tick for tick.

const std = @import("std");
const assert = std.debug.assert;

const accel = @import("../core/bvh.zig");
const ai_bot = @import("../frag/ai/bot.zig");
const bodies = @import("../sim/systems/bodies.zig");
const body_check = @import("body_check.zig");
const combat_log = @import("../sim/combat_log.zig");
const crowds = @import("crowd.zig");
const damage = @import("../sim/systems/damage.zig");
const geom = @import("../geom/comptime.zig");
const grenade = @import("../sim/systems/grenade.zig");
const hit_check = @import("hit_check.zig");
const input_log = @import("../sim/input_history.zig");
const input_state = @import("../game/input_state.zig");
const limits = @import("../limits.zig");
const map_bake = @import("../geom/bake.zig");
const catalog = @import("../frag/maps/catalog.zig");
const maps = @import("../maps/maps.zig");
const math = @import("../core/math.zig");
const network = @import("../net/net.zig");
const pathing = @import("../frag/ai/routes.zig");
const peers = @import("../sim/peer_players.zig");
const pawn = @import("../game/player.zig");
const referee = @import("../sim/systems/match.zig");
const respawn = @import("../sim/systems/respawn.zig");
const rng = @import("../core/rng.zig");
const script = @import("scenario.zig");
const sim_network = @import("../net/sim_network.zig");
const side_check = @import("side_check.zig");
const snapshot = @import("../core/snapshot.zig");
const soak_peer = @import("soak_peer.zig");
const socket = @import("../platform/socket.zig");
const team_match = @import("team_match.zig");
const teams = @import("../sim/teams.zig");
const tick = @import("../sim/tick.zig");
const vitals = @import("../sim/health.zig");

const MAX_CLIENTS = script.MAX_CLIENTS;
/// The host, and every slot a connection can hold. People who left hold
/// theirs until the server gives up on them.
pub const MAX_SEATS = limits.MAX_NET_PLAYERS + 1;

/// Settle phase length: 9 s. A grenade thrown at the bell can kill someone
/// 4 s later, who then takes 4 s to respawn and must be reconciled before the
/// check.
const SETTLE_TICKS: u32 = 9 * limits.SIM_HZ;
/// After a messy match it also covers a cut line found out late (6 s) and
/// waiting for a server still full of people who left (5 s).
const MESSY_SETTLE_TICKS: u32 = 24 * limits.SIM_HZ;
/// The end of the settle phase, when every input must arrive on time.
const CALM_TICKS: u32 = 3 * limits.SIM_HZ;

/// How far a settled client's prediction may sit from the server's
/// position. 1 cm is 40 wire quanta (1/4096 m), far above rounding
/// noise; a standing client with an idle network has no other excuse.
/// It matches reconcile's own "in sync" band (`reconcile.zig`); when
/// that band was ~22 cm, this check caught clients parked 10-22 cm off.
pub const PREDICTION_TOLERANCE_M: f32 = 0.01;

/// Longest a `go_to` step may take: respawning (4 s) and then crossing
/// the longest route on either map (about 12 s), with room to spare.
const GO_TO_TICKS_MAX: u32 = 45 * limits.SIM_HZ;

/// Solid closer than this to a player's axis means they are inside it.
/// The capsule is 0.4 m wide and is pushed out of walls every tick, so
/// being squeezed this far in is never normal contact.
const WALL_CLEARANCE_M: f32 = 0.2;

/// From here a chaser leaves its route and runs straight at somebody.
const CHARGE_M: f32 = 4;

comptime {
    assert(SETTLE_TICKS > limits.SIM_HZ * 4 + vitals.RESPAWN_DELAY_TICKS);
    assert(MESSY_SETTLE_TICKS > SETTLE_TICKS);
    assert(CALM_TICKS < SETTLE_TICKS);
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
    /// See `catalog.hasTwoEnds`. Online matches here have teams then.
    two_ends: bool,

    pub fn init(gpa: std.mem.Allocator, desc: *const map_bake.MapDesc) !Course {
        const pool = try gpa.create(map_bake.MapPool);
        errdefer gpa.destroy(pool);
        const map = try map_bake.bake(pool, desc);

        const bvh = try gpa.create(accel.Bvh);
        errdefer gpa.destroy(bvh);
        geom.buildTree(bvh, map);

        const routes = try gpa.create(pathing.Routes);
        errdefer gpa.destroy(routes);
        try pathing.explore(routes, map, bvh, .{});

        const visited = try gpa.alloc(bool, routes.count);
        @memset(visited, false);
        // Last, because nothing can undo it.
        maps.activate(map);
        assert(maps.active == map);
        assert(visited.len > 0);
        return .{ .pool = pool, .map = map, .bvh = bvh, .routes = routes, .visited = visited, .two_ends = catalog.hasTwoEnds(desc) };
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
    messy: bool,
    /// Someone sends the server forged packets.
    vandal: bool,
    /// Kills that win a round. Few, so that most matches see one end.
    frag_limit: u16,
    /// Short enough that some rounds end on the clock.
    time_limit_ticks: u32,
};

pub const Outcome = struct {
    fingerprint: u64,
    clients_connected: u32,
    server_peers_connected: u32,
    /// Clients' players standing in the server's world.
    server_bodies: u32,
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
    /// Clients whose hits, dealt and taken, differ from the server's.
    clients_misled: u32,
    /// Clients whose own deaths, or being alive now, differ from the server's.
    clients_undead: u32,
    /// Client-ticks with other sides, phase or leader than the server had,
    /// and clients with another score table at the end.
    boards_wrong: u64,
    boards_checked: u64,
    /// Rounds that somebody won.
    rounds_won: u64,
    /// Hits compared for that.
    hits_heard: u64,
    /// See `Judge`.
    blasts_felt: u64,
    blasts_unseen: u64,
    /// Accepted hits the checker rebuilt, and those it could not
    /// justify from the firer's eye and the target's rewound pose.
    hits: HitTally,
    /// Peer-ticks the server simulated with that tick's own input, and
    /// those it had to carry the last command forward for.
    input_lookups_hit: u64,
    input_lookups_missed: u64,
    /// The same at the end of the settle phase, on a perfect network.
    calm_hit: u64,
    calm_missed: u64,
    corrupted: u64,
    /// Inputs the server could not read.
    refused_inputs: u64,
    crowd: crowds.Tally,
    sides: side_check.Tally,
    bodies: body_check.Tally,
    /// Player-ticks spent off the map or inside something solid.
    places: PlaceTally,
    /// Bit i is set when someone entered the map's zone i.
    zones_visited: u64,
    /// The `go_to` step that somebody never finished.
    step_unfinished: ?u32,
};

pub const HitTally = struct {
    checked: u64,
    invalid: u64,
    swings: u64,
    blasts: u64,
    /// Deaths by falling off the map, and those nobody else was to blame for.
    falls: u64 = 0,
    falls_alone: u64 = 0,
};
/// `unseen` counts ticks with more players than a snapshot can show.
pub const PlaceTally = struct { off_map: u64, in_wall: u64, unseen: u64 = 0, first: ?math.Vec3 };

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
    arrived: u64,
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
    const messy = scenario.connections == .messy;
    var extra = rng.next_u32_below(&random, spread + 1);
    // Big matches are slow to play, so a second draw makes messy ones rarer.
    // One in eight fills the server, which is where people get turned away.
    if (messy) extra = if (rng.next_u32_below(&random, 8) == 0) spread else rng.next_u32_below(&random, extra + 1);
    const client_count = scenario.clients.min + extra;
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
            .corrupt_u16 = if (messy) @intCast(rng.next_u32_below(&random, 3277)) else 0, // < 5%
        },
        .messy = messy,
        .vandal = messy and rng.next_u32_below(&random, 2) == 0,
        .frag_limit = @intCast(2 + rng.next_u32_below(&random, 6)),
        .time_limit_ticks = (10 + rng.next_u32_below(&random, 50)) * limits.SIM_HZ,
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
        .has_teams = course.two_ends,
    }, 0, seed, sim_net, 0);
    defer soak_peer.soakPeerDeinit(server);
    server.sim.match.frag_limit = conditions.frag_limit;
    server.sim.match.time_limit_ticks = conditions.time_limit_ticks;
    server.sim.match.time_left_ticks = conditions.time_limit_ticks;

    const crowd = try gpa.create(crowds.Crowd);
    defer gpa.destroy(crowd);
    crowd.initInPlace(gpa, server, sim_net, conditions.client_count, seed);
    defer crowd.deinit();
    if (conditions.messy) {
        try crowd.arrive(conditions.vandal);
    } else {
        for (0..crowd.count) |index| try crowd.join(@intCast(index), 0);
    }

    const cast = try gpa.create(Cast);
    defer gpa.destroy(cast);
    castInitInPlace(cast, seed);
    return play(course, scenario, cast, crowd, seed);
}

noinline fn castInitInPlace(self: *Cast, seed: u64) void {
    // Its own stream, so routes do not shift the network's rolls.
    var state = seed ^ 0x2007_E5_2007_E5;
    self.planner.initInPlace(limits.MAX_ROUTE_PLACES);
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
    crowd: *crowds.Crowd,
    seed: u64,
) !Outcome {
    assert(scenario.steps.len > 0);
    assert(crowd.count > 0);
    const server = crowd.server;
    const messy = scenario.connections == .messy;
    const settle_ticks: u32 = if (messy) MESSY_SETTLE_TICKS else SETTLE_TICKS;
    var calm_from: [2]u64 = undefined;
    var judge: Judge = .{ .log = undefined, .combat_seen = 0, .dealt = @splat(.{}), .heard = @splat(.{}), .tally = .{ .checked = 0, .invalid = 0, .swings = 0, .blasts = 0 } };
    judge.log.count = 0;
    tick.simAttachHitLog(&server.sim, &judge.log);
    var places: PlaceTally = .{ .off_map = 0, .in_wall = 0, .first = null };
    var zones_visited: u64 = 0;
    var director: Director = .{ .steps = scenario.steps, .index = 0, .step_ticks = 0, .arrived = 0, .failed = null };

    var fingerprint: u64 = seed;
    var settled: u32 = 0;
    var t: u32 = 1;
    while (settled < settle_ticks) : (t += 1) {
        const playing = director.playing();
        if (!playing) {
            if (settled == 0) sim_network.setFaults(crowd.sim_net, sim_network.FAULTS_NONE);
            if (settled == settle_ticks - CALM_TICKS) calm_from = inputLookups(server);
            settled += 1;
        }
        sim_network.advance(crowd.sim_net, @as(u64, t) * tick.TICK_PERIOD_NS);
        if (messy) {
            if (playing) try crowd.step(t) else try crowd.settle(t);
        }
        if (playing) crowd.wish();
        stepTick(course, cast, crowd, &judge, t, if (playing) &director else null);
        const seen = checkPlaces(course, &cast.positions, &server.sim, &places);
        zones_visited |= seen.zones;
        if (playing) advance(course, cast, &director, seen.seats_by_zone[0..], crowd.count + 1);
        if (soak_peer.soakPeerLatestPublished(server)) |snap| {
            fingerprint = std.hash.XxHash3.hash(fingerprint, std.mem.asBytes(snap));
        }
    }
    var outcome = outcomeOf(crowd, fingerprint);
    const calm_to = inputLookups(server);
    outcome.calm_hit = calm_to[0] - calm_from[0];
    outcome.calm_missed = calm_to[1] - calm_from[1];
    outcome.hits = judge.tally;
    judge.compare(crowd, messy, &outcome);
    outcome.places = places;
    outcome.zones_visited = zones_visited;
    outcome.step_unfinished = director.failed;
    return outcome;
}

/// The hits one player dealt or took, from two sides. The sum does not
/// depend on their order, and one hit more, less or twice changes it.
const Account = struct {
    count: u64 = 0,
    sum: u64 = 0,
    /// Reconnects of the client when it began.
    reconnects: u64 = 0,
    /// How often the player died, by the hits.
    deaths: u64 = 0,
    /// How often the client's simulation had died when this began.
    deaths_before: u64 = 0,

    /// `own` is the player's slot in the numbering that `hit` uses.
    fn add(self: *Account, hit: *const combat_log.Hit, own: u32) void {
        assert(own < vitals.HEALTH_TABLE_SIZE);
        const dealt = hit.attacker == own;
        const taken = hit.victim == own;
        if (!dealt and !taken) return;
        const what = [_]u8{ @intFromBool(dealt), @intFromBool(taken), @backingInt(hit.kind), @intFromBool(hit.killed) };
        self.sum +%= std.hash.XxHash3.hash(1, &what);
        self.count += 1;
        self.deaths += @intFromBool(taken and hit.killed);
        assert(self.deaths <= self.count);
    }
};

/// Checks every hit the server accepts, and that the clients hear of it.
const Judge = struct {
    log: damage.HitLog,
    combat_seen: u64,
    tally: HitTally,
    sides: side_check.SideCheck = .{},
    bodies: body_check.BodyCheck = .{},
    /// The server's side by slot, since that slot's player joined.
    dealt: [limits.MAX_NET_PLAYERS]Account,
    /// The clients' side by crowd seat, since the client last joined.
    heard: [MAX_CLIENTS]Account,
    /// Blasts that hurt a client's player, and those of them that the client
    /// had no grenade for in that place.
    blasts_felt: u64 = 0,
    blasts_unseen: u64 = 0,
    /// The heads of the server's last boards, by tick.
    posted: [BOARDS_KEPT]u64 = @splat(0),
    boards_wrong: u64 = 0,
    boards_checked: u64 = 0,
    rounds_won: u64 = 0,
    was_over: bool = false,

    /// Keep what the server says about the match in the snapshot of `t`.
    fn post(self: *Judge, board: *const teams.Board, t: u64) void {
        assert(board.state.frag_limit > 0);
        self.posted[t % BOARDS_KEPT] = headOf(board);
        const over = board.state.phase == .over;
        self.rounds_won += @intFromBool(over and !self.was_over);
        self.was_over = over;
    }

    /// Hold the match in each client's simulation against the server's in
    /// the snapshot the client has it from.
    fn readBoards(self: *Judge, crowd: *const crowds.Crowd) void {
        assert(crowd.count <= self.heard.len);
        const newest = crowd.server.sim.tick_index;
        for (crowd.seats[0..crowd.count]) |*person| {
            const client = person.client orelse continue;
            const tick_index = client.net.board_tick;
            if (tick_index == 0 or tick_index + BOARDS_KEPT <= newest) continue;
            if (!client.net.client_handshake.response_received) continue;
            const shown = serversView(client);
            self.boards_checked += 1;
            self.boards_wrong += @intFromBool(headOf(&shown) != self.posted[tick_index % BOARDS_KEPT]);
        }
    }

    /// Take in what the clients heard this tick.
    fn listen(self: *Judge, crowd: *const crowds.Crowd) void {
        assert(crowd.count <= self.heard.len);
        for (crowd.seats[0..crowd.count], self.heard[0..crowd.count]) |*person, *account| {
            const client = person.client orelse {
                account.* = .{};
                continue;
            };
            const reconnects = client.net.counters.reconnects_total;
            if (account.reconnects != reconnects) account.* = .{ .reconnects = reconnects, .deaths_before = client.sim.health.deaths_total };
            while (network.clientNextHit(client.net)) |hit| {
                account.add(&hit, vitals.HOST_INDEX);
                // Its own grenades it predicts, from where it thinks it is.
                if (hit.kind != .grenade or hit.victim != vitals.HOST_INDEX or hit.attacker == vitals.HOST_INDEX) continue;
                self.blasts_felt += 1;
                self.blasts_unseen += @intFromBool(!hit_check.blastIsShown(&client.sim, hit.from));
            }
        }
    }

    /// At the end, when nothing is under way any more.
    fn compare(self: *Judge, crowd: *const crowds.Crowd, messy: bool, outcome: *Outcome) void {
        assert(crowd.server.is_host);
        for (crowd.seats[0..crowd.count], self.heard[0..crowd.count]) |*person, *heard| {
            const id = clientPlayerId(person.client orelse continue);
            if (id == snapshot.PLAYER_ID_NONE) continue;
            // The server gives up on hits a long outage kept back.
            if (crowd.server.net.hit_feeds[id].dropped_total > 0) continue;
            // Throws are in no account, but every event has a number.
            const missed = person.client.?.net.hit_next != crowd.server.net.hit_feeds[id].next;
            const wish = crowd.server.net.peer_wishes[id].side;
            self.sides.tally.unheard += @intFromBool(wish != person.client.?.net.side_wish);
            const dealt = &self.dealt[id];
            const health = &person.client.?.sim.health;
            const died = health.deaths_total - heard.deaths_before;
            // A cut line can hide a whole death, return included. Nothing
            // may ever invent one.
            const agrees = if (messy) died <= dealt.deaths else died == dealt.deaths;
            const alive = vitals.isAlive(health, vitals.HOST_INDEX);
            const alive_there = vitals.isAlive(&crowd.server.sim.health, id);
            outcome.clients_undead += @intFromBool(!agrees or alive != alive_there);
            const shown = serversView(person.client.?);
            const state = &crowd.server.sim.match;
            const same_kills = std.mem.eql(u16, &shown.state.frags, &state.frags);
            const same_deaths = std.mem.eql(u16, &shown.state.deaths, &state.deaths);
            // A round that began just now is still news on its way.
            const known = crowd.server.sim.tick_index - state.phase_started_tick >= BOARD_NEWS_TICKS;
            self.boards_wrong += @intFromBool(known and (!same_kills or !same_deaths));
            outcome.hits_heard += heard.count;
            outcome.clients_misled += @intFromBool(missed or dealt.count != heard.count or dealt.sum != heard.sum);
        }
        outcome.blasts_felt = self.blasts_felt;
        outcome.blasts_unseen = self.blasts_unseen;
        outcome.boards_wrong = self.boards_wrong;
        outcome.boards_checked = self.boards_checked;
        outcome.rounds_won = self.rounds_won;
        outcome.sides = self.sides.tally;
        outcome.bodies = self.bodies.tally;
        assert(outcome.clients_misled <= crowd.count);
    }

    /// Call between the server's tick and its network poll, which may
    /// remove somebody who was hit in that very tick.
    fn look(self: *Judge, sim: *const tick.SimState) void {
        assert(self.log.count <= self.log.records.len);
        assert(self.combat_seen <= sim.combat.total);
        self.sides.look(sim);
        self.bodies.look(sim);
        self.tally.checked += self.log.count;
        self.tally.invalid += hit_check.countInvalid(sim, &self.log, null);
        self.log.count = 0;
        for (&self.dealt, sim.peer_players.?.state) |*account, state| {
            if (state != .active) account.* = .{};
        }
        while (sim.combat.next(&self.combat_seen)) |hit| {
            self.tally.invalid += @intFromBool(teams.allied(sim.teams, hit.attacker, hit.victim));
            for (&self.dealt, 0..) |*account, slot| account.add(&hit, @intCast(slot));
            switch (hit.kind) {
                .body, .head => {},
                .melee => {
                    self.tally.swings += 1;
                    self.tally.invalid += @intFromBool(!hit_check.swingCouldLand(sim, &hit));
                },
                .grenade => {
                    self.tally.blasts += 1;
                    self.tally.invalid += @intFromBool(!hit_check.blastCouldLand(sim, &hit));
                },
                .fall => {
                    self.tally.falls += 1;
                    self.tally.falls_alone += @intFromBool(hit.attacker == hit.victim);
                    self.tally.invalid += @intFromBool(!hit_check.fallCouldKill(sim, &hit));
                },
            }
        }
    }
};

/// Longer than any snapshot is on its way.
const BOARDS_KEPT = 256;
/// The whole score table goes around in nine snapshots, and the network is
/// perfect when this counts.
const BOARD_NEWS_TICKS = 10 * limits.SNAPSHOT_SEND_INTERVAL_TICKS + 4;

/// Everything a board says at once, unlike the score table.
fn headOf(board: *const teams.Board) u64 {
    var hash: std.hash.XxHash3 = .init(1);
    std.hash.autoHash(&hash, board.sides);
    std.hash.autoHash(&hash, board.kills_left);
    std.hash.autoHash(&hash, board.state.phase);
    std.hash.autoHash(&hash, board.state.phase_started_tick);
    std.hash.autoHash(&hash, board.state.leader_slot);
    std.hash.autoHash(&hash, board.state.frag_limit);
    std.hash.autoHash(&hash, board.state.time_left_ticks);
    return hash.final();
}

/// The match in a client's simulation, with its own player and the server's
/// back in the slots they have on the server.
fn serversView(client: *const soak_peer.SoakPeer) teams.Board {
    const own = clientPlayerId(client);
    assert(own < limits.MAX_NET_PLAYERS);
    const sim = &client.sim;
    var board: teams.Board = .{ .state = sim.match, .sides = null, .kills_left = .{ 0, 0 } };
    for (&board.state.frags, &board.state.deaths, 0..) |*kills, *deaths, index| {
        const slot: u32 = @intCast(index);
        const from = if (slot == own) vitals.HOST_INDEX else if (slot == vitals.HOST_INDEX) own else slot;
        kills.* = sim.match.frags[from];
        deaths.* = sim.match.deaths[from];
        if (from == sim.match.leader_slot) board.state.leader_slot = slot;
    }
    if (sim.teams) |table| {
        var sides = table.sides;
        sides[own] = table.sides[vitals.HOST_INDEX];
        sides[vitals.HOST_INDEX] = table.sides[own];
        board.sides = sides;
        board.kills_left = table.kills_left;
    }
    return board;
}

/// Peer-ticks simulated with their own input, and without it.
fn inputLookups(server: *const soak_peer.SoakPeer) [2]u64 {
    assert(server.is_host);
    return .{ server.net.counters.input_lookups_hit_total, server.net.counters.input_lookups_missed_total };
}

/// Count a tick against the current step and move on when it is done.
fn advance(course: *const Course, cast: *Cast, director: *Director, seats_by_zone: []const u64, seat_count: u32) void {
    assert(director.playing());
    assert(seat_count <= MAX_SEATS);
    director.step_ticks += 1;
    const done = switch (director.steps[director.index]) {
        .go_to => |name| done: {
            // Validated against this map, so the zone exists.
            director.arrived |= seats_by_zone[script.zoneIndex(course.map, name).?];
            const all = (@as(u64, 1) << @intCast(seat_count)) - 1;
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

const Seen = struct { zones: u64, seats_by_zone: [limits.MAX_MAP_ZONES]u64 };

/// Where the server says everyone is. Tallies players who are somewhere
/// they cannot be and marks the places and zones they reached.
pub fn checkPlaces(course: *Course, positions: *[MAX_SEATS]?math.Vec3, sim: *const tick.SimState, tally: *PlaceTally) Seen {
    assert(sim.bvh == course.bvh);
    comptime assert(MAX_SEATS < 64);
    var seen: Seen = .{ .zones = 0, .seats_by_zone = @splat(0) };
    var present: u32 = 0;
    for (0..MAX_SEATS) |seat| {
        const player = hit_check.seatPlayer(sim, @intCast(seat)) orelse {
            positions[seat] = null;
            continue;
        };
        present += 1;
        const position = player.position;
        const off_map = !pathing.insideMap(course.map, position);
        // Falling to death is part of such a map, and so is the body that
        // falls on. Somebody down there alive is a mistake.
        const dead = !vitals.isAlive(&sim.health, if (seat == 0) vitals.HOST_INDEX else @intCast(seat - 1));
        if (off_map and dead and course.map.death_below != null) {
            positions[seat] = null;
            continue;
        }
        const in_wall = !off_map and insideSolid(course.bvh, positions[seat], position);
        positions[seat] = position;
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
            if ((zones >> @intCast(zone)) & 1 == 1) seen.seats_by_zone[zone] |= @as(u64, 1) << @intCast(seat);
        }
    }
    tally.unseen += @intFromBool(present > limits.MAX_PLAYERS);
    return seen;
}

/// Whether a player's axis is buried in, or just passed through, geometry.
pub fn insideSolid(bvh: *const accel.Bvh, previous: ?math.Vec3, position: math.Vec3) bool {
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

/// One tick for every peer, in the order the engine runs it: clients
/// simulate, poll, send input, and reconcile; then the server simulates,
/// polls, publishes, and admits or retires peers. No director means the
/// settle phase: everyone stands still.
fn stepTick(
    course: *const Course,
    cast: *Cast,
    crowd: *crowds.Crowd,
    judge: *Judge,
    t: u32,
    director: ?*const Director,
) void {
    const server = crowd.server;
    assert(server.is_host);
    assert(t > 0);
    for (crowd.seats[0..crowd.count], 1..) |*person, seat| {
        const client = person.client orelse {
            // Whoever comes back starts at a spawn.
            cast.walkers[seat].goal = null;
            continue;
        };
        const command = commandFor(course, cast, @intCast(seat), director, .{
            .me = &client.sim.player,
            .world = client.net.latest_decoded,
            .my_id = clientPlayerId(client),
            .teams = server.sim.teams,
        });
        stepClient(client, &command, &judge.bodies, t);
    }

    judge.listen(crowd);
    judge.readBoards(crowd);

    const command = commandFor(course, cast, 0, director, .{
        .me = &server.sim.player,
        .world = soak_peer.soakPeerLatestPublished(server),
        .my_id = snapshot.PLAYER_ID_HOST,
        .teams = server.sim.teams,
    });
    tick.tickOnce(&server.sim, tick.TICK_PERIOD_S, &command);
    judge.look(&server.sim);
    network.netTick(server.net, t, null);
    network.serverNoteFight(server.net, &server.sim.combat, &server.sim.grenades.throws);
    network.serverNoteMatch(server.net, &server.sim.match, server.sim.teams);
    judge.post(&server.net.board, server.sim.tick_index - 1);
    if (soak_peer.soakPeerLatestPublished(server)) |snap| network.serverPublishToPeers(server.net, snap, t);
    soak_peer.reconcilePeerPlayersHarness(server);
    _ = soak_peer.soakPeerDrainAudio(server);
}

/// One tick of a client, in the engine's order: move, hear from the server,
/// correct the move, and only then show people where they are by now.
fn stepClient(client: *soak_peer.SoakPeer, command: *const input_state.FrameCommand, watch: *body_check.BodyCheck, t: u32) void {
    assert(!client.is_host);
    assert(t > 0);
    const from = client.sim.player.position;
    soak_peer.soakPeerClientStep(client, command);
    watch.lookAtShown(&client.sim, from);

    // The bot soak skips this; the VOPR runs it, because client
    // prediction under loss and reordering is what it is here to test.
    var room: bodies.Room = undefined;
    const outcome = network.netReconcileLocal(
        client.net,
        client.input_history.?,
        &client.sim.player,
        client.sim.tick_index,
        client.bvh,
        bodies.enemiesOf(&client.sim, vitals.HOST_INDEX, &room),
    );
    // A replay sets out from where the server says the player was.
    if (outcome == .snapped_and_replayed) watch.lookAtShown(&client.sim, network.clientPlayer(client.net).?.transform.position);
    const view_tick = client.net.counters.latest_decoded_tick;
    while (network.clientNextThrow(client.net, view_tick)) |throw| grenade.showThrow(&client.sim, &throw, view_tick - throw.tick);
    if (network.clientPlayer(client.net)) |player| respawn.adoptOwnPlayer(&client.sim, player, client.net.counters.latest_decoded_tick);
    if (network.clientBoard(client.net)) |board| referee.adopt(&client.sim, &client.teams, &board);
    soak_peer.soakPeerShowOthers(client, @as(u64, t) * tick.TICK_PERIOD_NS);
    _ = soak_peer.soakPeerDrainAudio(client);
}

/// What a bot knows: itself, and the last world it was told about.
const View = struct {
    me: *const pawn.Player,
    world: ?*const snapshot.WorldSnapshot,
    my_id: u8,
    /// By the server's slots, like `my_id`.
    teams: ?*const teams.Teams,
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
    const target = if (fighting) nearestTarget(world, view.my_id, view.me.position, view.teams) else null;
    // Every third player runs people down and only swings. Left to roam,
    // hardly anybody ever gets near enough to touch.
    if (seat % 3 == 2) if (target) |point| return chaseCommand(course, cast, seat, view.me, point);
    if (walker.goal == null) pickGoal(course, walker, zone, &cast.randoms[seat]);
    const push = pathing.steer(walker, &cast.planner, course.routes, view.me);
    // Never settle: a goal on a zone's edge can leave a player a hair
    // outside it, so a `go_to` keeps roaming the zone until all are in.
    if (push.arrived) walker.goal = null;

    var command = fightCommand(view.me, target);
    // Every third player brings the sniper, so both weapons meet the network.
    if (seat % 3 == 1) command.weapon = .sniper;
    pathing.steerCommand(&command, view.me, push);
    assert(command.fire == 0.0 or command.fire == 1.0);
    return command;
}

/// Follow a route to `target`, and run straight at them for the last bit.
fn chaseCommand(course: *const Course, cast: *Cast, seat: u32, me: *const pawn.Player, target: math.Vec3) input_state.FrameCommand {
    assert(target.isFinite());
    const walker = &cast.walkers[seat];
    const way = target.sub(me.position);
    const flat = @sqrt(way.x() * way.x() + way.y() * way.y());
    var command = fightCommand(me, target);
    command.fire = 0;
    command.grenade = 0;
    const same_floor = @abs(way.z()) < pawn.PLAYER_HEIGHT;
    if (same_floor and flat > 0.1 and flat < CHARGE_M) {
        // Whatever route there was ends somewhere else by now.
        walker.goal = null;
        pathing.steerCommand(&command, me, .{ .x = way.x() / flat, .y = way.y() / flat, .jump = false, .arrived = false });
        return command;
    }
    const lost = if (walker.goal) |goal| course.routes.positions[goal].sub(target).length() > 2 * CHARGE_M else true;
    if (lost) walker.setGoal(pathing.nearestPlace(course.routes, target), &cast.randoms[seat]);
    const push = pathing.steer(walker, &cast.planner, course.routes, me);
    if (push.arrived) walker.goal = null;
    pathing.steerCommand(&command, me, push);
    assert(command.fire == 0);
    return command;
}

/// Turn to `target` and use whatever reaches it, or reload without one.
pub fn fightCommand(me: *const pawn.Player, target: ?math.Vec3) input_state.FrameCommand {
    assert(me.position.isFinite());
    var command = input_state.zero_command;
    const point = target orelse {
        command.handling.reload = true;
        return command;
    };
    const aim = ai_bot.aimAt(me, point);
    command.mouse_delta_x = aim.dx;
    command.mouse_delta_y = aim.dy;
    command.fire = aim.fire;
    // From where a swing's dash just about reaches.
    const way = point.sub(me.position);
    const flat = @sqrt(way.x() * way.x() + way.y() * way.y());
    if (flat < 2.5) command.melee = 1;
    // Near enough to land by the target, far enough to live.
    if (flat > 6 and flat < 17 and aim.fire > 0.5) command.grenade = 1;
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

/// Body centre of the nearest live player in `world` other than `my_id`
/// and its teammates.
pub fn nearestTarget(world: *const snapshot.WorldSnapshot, my_id: u8, from: math.Vec3, table: ?*const teams.Teams) ?math.Vec3 {
    assert(world.player_count <= limits.MAX_PLAYERS);
    assert(from.isFinite());
    var best: ?math.Vec3 = null;
    var best_distance_squared: f32 = std.math.inf(f32);
    for (0..world.player_count) |index| {
        if (world.player_ids[index] == my_id) continue;
        if (world.players[index].health == 0) continue;
        if (teams.allied(table, vitals.healthIndexForId(my_id), vitals.healthIndexForId(world.player_ids[index]))) continue;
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

fn outcomeOf(crowd: *const crowds.Crowd, server_fingerprint: u64) Outcome {
    const server = crowd.server;
    const sim_net = crowd.sim_net;
    assert(server.is_host);
    var outcome: Outcome = .{
        .fingerprint = server_fingerprint,
        .clients_connected = 0,
        .server_peers_connected = network.connectedPeerCount(server.net),
        .server_bodies = peers.peerCount(server.peer_players),
        .decode_errors = crowd.tally.decode_errors,
        .refused_inputs = server.net.counters.input_decode_errors_total,
        .corrupted = sim_net.counters.corrupted_total,
        .crowd = crowd.tally,
        .sides = .{},
        .bodies = .{},
        .calm_hit = 0,
        .calm_missed = 0,
        .queue_full = sim_net.counters.queue_full_total,
        .damage_total = server.sim.health.damage_applied_total,
        .deaths_total = server.sim.health.deaths_total,
        .delivered = sim_net.counters.delivered_total,
        .dropped = sim_net.counters.dropped_total,
        .prediction_error_m_max = 0,
        .clients_unseen = 0,
        .clients_misled = 0,
        .clients_undead = 0,
        .boards_wrong = 0,
        .boards_checked = 0,
        .rounds_won = 0,
        .hits_heard = 0,
        .blasts_felt = 0,
        .blasts_unseen = 0,
        .hits = .{ .checked = 0, .invalid = 0, .swings = 0, .blasts = 0 },
        .places = .{ .off_map = 0, .in_wall = 0, .first = null },
        .zones_visited = 0,
        .step_unfinished = null,
        .input_lookups_hit = server.net.counters.input_lookups_hit_total,
        .input_lookups_missed = server.net.counters.input_lookups_missed_total,
    };
    for (crowd.seats[0..crowd.count]) |*person| {
        const client = person.client orelse {
            outcome.clients_unseen += 1;
            continue;
        };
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
pub fn predictionErrorM(client: *const soak_peer.SoakPeer) ?f32 {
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

/// The first invariant `outcome` breaks, or null when it holds them all.
pub fn violation(outcome: *const Outcome, conditions: *const Conditions) ?[]const u8 {
    const client_count = conditions.client_count;
    assert(client_count >= 1);
    assert(client_count <= MAX_CLIENTS);
    if (outcome.clients_connected != client_count) return "a client did not get back to the server";
    if (outcome.clients_unseen != 0) return "a client never found itself in a decoded snapshot";
    if (outcome.prediction_error_m_max > PREDICTION_TOLERANCE_M) {
        return "a settled client's prediction did not converge on the server's position";
    }
    if (outcome.server_peers_connected != client_count) return "the server lost a client";
    if (outcome.server_bodies != client_count) return "someone who left is still standing in the match";
    if (outcome.decode_errors != 0) return "a snapshot delta failed to decode";
    if (outcome.refused_inputs != 0 and !conditions.vandal) return "the server refused an input packet";
    if (outcome.queue_full != 0) return "the simulated network ran out of datagram slots";
    if (outcome.crowd.losses_unexplained != 0) return "a client lost its connection without a long outage";
    // Loss (< 10%) and the timing loop's settling cost a few percent;
    // a client running behind the server costs all of it. The server also
    // waits for people who have left, so a messy match has no such share.
    if (!conditions.messy and outcome.input_lookups_hit < outcome.input_lookups_missed * 4) {
        return "the server simulated over a fifth of peer ticks without that tick's input";
    }
    if (outcome.calm_missed * 50 > outcome.calm_hit) return "a settled client's input did not reach the server in time";
    if (outcome.places.unseen != 0) return "the server let in more players than a snapshot can show";
    if (outcome.places.off_map != 0) return "a player left the map";
    if (outcome.places.in_wall != 0) return "a player was inside something solid";
    if (outcome.bodies.entered != 0) return "a player went into an enemy";
    if (outcome.bodies.shown_entered != 0) return "a client let its player into an enemy it shows";
    if (outcome.step_unfinished != null) return "a player never reached the zone it was sent to";
    if (outcome.clients_misled != 0) return "a client did not hear of exactly the hits it dealt and took";
    if (outcome.boards_wrong != 0) return "a client disagrees with the server about the sides, the round or the score";
    if (outcome.sides.wrong() != 0) return "somebody changed sides, or was kept from it, against the rules";
    if (outcome.clients_undead != 0) return "a client disagrees with the server about its own death";
    // News of a grenade can come after its blast when the line was cut, and
    // whoever joins hears nothing of those already in the air.
    if (!conditions.messy and outcome.blasts_unseen != 0) return "a client was hurt by a grenade it did not show";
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
    try testing.expectEqual(@as(?[]const u8, null), violation(&first, &conditions));
    try testing.expect(first.dropped > 0);
    try testing.expect(first.hits.checked > 0);
    try testing.expect(first.hits_heard > 0);
    try testing.expect(course.zoneShare(script.zoneIndex(course.map, "catwalk").?) > 0);

    // The same map with people coming and going. In this seed somebody
    // crashes, somebody loses the server and finds it again, somebody was
    // there before the server, and there is a vandal.
    const messy: script.Scenario = .{ .steps = &.{.{ .fight = .{ .seconds = 12 } }}, .clients = .{ .min = 2, .max = 3 }, .connections = .messy };
    const messy_seed: u64 = 30;
    const chaos = conditionsFrom(&messy, messy_seed);
    try testing.expect(chaos.vandal);
    const wild = try run(testing.allocator, &course, &messy, messy_seed);
    const rerun = try run(testing.allocator, &course, &messy, messy_seed);
    try testing.expectEqual(wild.fingerprint, rerun.fingerprint);
    try testing.expectEqual(@as(?[]const u8, null), violation(&wild, &chaos));
    try testing.expect(wild.crowd.crashes > 0);
    try testing.expect(wild.crowd.losses > 0);
    try testing.expect(wild.crowd.early > 0);
    try testing.expect(wild.crowd.joins > chaos.client_count);
    // People met, so that nobody going into an enemy means something.
    try testing.expect(wild.bodies.touches > 0);
    try testing.expect(wild.bodies.shown_touches > 0);

    // The same map played by two teams of bots with a director.
    var yard = try team_match.Yard.init(std.heap.page_allocator, &course, &@import("../maps/arena.zig").desc);
    const once = try team_match.run(testing.allocator, &yard, seed, 20 * limits.SIM_HZ);
    const again = try team_match.run(testing.allocator, &yard, seed, 20 * limits.SIM_HZ);
    try testing.expectEqual(once.fingerprint, again.fingerprint);
    try testing.expectEqual(@as(?[]const u8, null), team_match.violation(&once));
    try testing.expect(once.hits.checked > 0);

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
