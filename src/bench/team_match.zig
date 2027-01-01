//! The VOPR for the game people play: two teams of bots, the director and a
//! map that moves.
//!
//! `vopr.run` tests the network, so its players are simple and fight
//! everyone. Here there is no network. The squad, the director, the moving
//! map, the scores and the round reset are the game's own code, put together
//! the way the engine does it. The seed picks the team sizes, the score that
//! wins, how the person at the machine behaves, and how badly the commander
//! does its job.
//!
//! The commander stands in for the language model. It gives orders at odd
//! moments, some too old and some naming places that do not exist, because
//! a real model does all of that. The director also skips beats at random,
//! as it would when its thread is slow. In the game it runs on that thread;
//! here it answers in place, so the same seed gives the same match.
//!
//! In half of the matches someone builds: they add pieces all over the map
//! and take them away again, sensibly placed or not.
//!
//! The checks keep their own score, clock and list of sides, and compare
//! them with the game's after every tick.

const std = @import("std");
const assert = std.debug.assert;

const accel = @import("../core/bvh.zig");
const ai_bot = @import("../frag/ai/bot.zig");
const team_spots = @import("../sim/team_spots.zig");
const additions = @import("../geom/addition.zig");
const architects = @import("../frag/ai/architect.zig");
const body_check = @import("body_check.zig");
const geom = @import("../geom/comptime.zig");
const damage = @import("../sim/systems/damage.zig");
const directors = @import("../frag/ai/director.zig");
const dispatches = @import("../frag/ai/dispatch.zig");
const hit_check = @import("hit_check.zig");
const input_state = @import("../game/input_state.zig");
const limits = @import("../limits.zig");
const map_bake = @import("../geom/bake.zig");
const masons = @import("../frag/ai/mason.zig");
const maps = @import("../maps/maps.zig");
const math = @import("../core/math.zig");
const pathing = @import("../frag/ai/routes.zig");
const pawn = @import("../game/player.zig");
const peers = @import("../sim/peer_players.zig");
const plays = @import("../frag/ai/plays.zig");
const rng = @import("../core/rng.zig");
const sim_network = @import("../net/sim_network.zig");
const snapshot = @import("../core/snapshot.zig");
const soak_peer = @import("soak_peer.zig");
const socket = @import("../platform/socket.zig");
const squads = @import("../frag/ai/squad.zig");
const stages = @import("../sim/stage.zig");
const tactics = @import("../frag/ai/tactics.zig");
const teams = @import("../sim/teams.zig");
const tick = @import("../sim/tick.zig");
const vitals = @import("../sim/health.zig");
const vopr = @import("vopr.zig");

const HZ = limits.SIM_HZ;
const HOST = vitals.HOST_INDEX;
const SLOTS = vitals.HEALTH_TABLE_SIZE;
const ENEMIES_MAX: u32 = 4;
const TEAMMATES_MAX: u32 = 3;
/// Few enough that a match of two minutes sees a win and the next round.
const FRAG_LIMIT_MIN: u32 = 3;
const FRAG_LIMIT_MAX: u32 = 12;
/// A respawn puts someone exactly on a spot, then they move for one tick.
const SPOT_TOLERANCE_M: f32 = 0.5;
/// A bot that wants to be elsewhere but stays within a step of one place
/// this long is stuck. Longer than any play waits for its last bot.
const STUCK_TICKS: u32 = 20 * HZ;
const STUCK_M: f32 = 0.5;
/// The map waits for people in its way, but it may not hang for good.
const BLOCKED_TICKS_MAX: u32 = 20 * HZ;
/// Someone standing farther than this from every place the explorer reached
/// is where it said nobody could be. Places are half a metre apart.
const STRANDED_M: f32 = 1.5;
/// Spots a builder looks at before settling for whatever comes next.
const LOOKS_MAX: u32 = 24;

const REFUSALS = std.meta.tags(additions.Refusal).len;
pub const PLAY_KINDS = std.meta.tags(plays.Kind).len;

comptime {
    assert(ENEMIES_MAX + TEAMMATES_MAX + 1 <= vopr.MAX_SEATS);
    assert(FRAG_LIMIT_MIN > 0);
    assert(STUCK_TICKS > 14 * HZ);
}

/// What team matches need of a map beyond the course: what bots know of it,
/// and how to change it.
pub const Yard = struct {
    course: *vopr.Course,
    parts: []const map_bake.Part,
    ground: *tactics.Ground,
    /// Both null on a map that stays still.
    stage: ?*stages.Stage,
    architect: ?*architects.Architect,

    /// Lives as long as the course, so nothing frees it.
    pub fn init(gpa: std.mem.Allocator, course: *vopr.Course, desc: *const map_bake.MapDesc) !Yard {
        assert(maps.active == course.map);
        const ground = try gpa.create(tactics.Ground);
        ground.* = try tactics.Ground.init(gpa, course.map, course.bvh);
        var self: Yard = .{ .course = course, .parts = desc.parts, .ground = ground, .stage = null, .architect = null };
        if (desc.parts.len == 0) return self;

        const stage = try gpa.create(stages.Stage);
        stage.initInPlace(course.map, course.pool.vertices[0..course.map.vertices.len], course.pool.pieces[0..course.map.pieces.len], course.bvh);
        const architect = try gpa.create(architects.Architect);
        try architect.initInPlace(gpa, ground);
        // Nobody is playing meanwhile, so it may use every core.
        architect.workers = limits.EXPLORE_WORKERS;
        self.stage = stage;
        self.architect = architect;
        return self;
    }

    /// The ground bots would use now.
    fn known(self: *const Yard) *const tactics.Ground {
        const architect = self.architect orelse return self.ground;
        assert(self.stage != null);
        return architect.ground();
    }
};

pub const Person = enum {
    /// Goes everywhere, half the time to a named zone.
    roamer,
    /// Stays in one zone, which is what makes the director move the map.
    camper,
};

/// What the seed picks for a match.
pub const Conditions = struct {
    enemies: u32,
    /// Without any there are no teams, and the bots hunt the person.
    teammates: u32,
    frag_limit: u16,
    /// Often shorter than the kills take, so that both ends are played.
    time_limit_ticks: u32,
    person: Person,
    /// A zone for the camper.
    zone: u32,
    /// Whether anyone gives the director orders.
    commander: bool,
    /// Beats out of 100 that find the director still thinking.
    late_percent: u32,
    /// Whether someone adds pieces to the map and takes them away.
    builder: bool,
    /// Whether something uses the mason's tools, as a language model would.
    mason: bool,
};

pub fn conditionsFrom(yard: *const Yard, seed: u64) Conditions {
    var random: rng.Rng = undefined;
    rng.initInPlace(&random, seed ^ 0x7EA3_5EED_7EA3_5EED);
    const ground = yard.ground;
    assert(ground.lane_count > 0);
    var conditions: Conditions = .{
        .enemies = 1 + rng.next_u32_below(&random, ENEMIES_MAX),
        .teammates = rng.next_u32_below(&random, TEAMMATES_MAX + 1),
        .frag_limit = @intCast(FRAG_LIMIT_MIN + rng.next_u32_below(&random, FRAG_LIMIT_MAX - FRAG_LIMIT_MIN + 1)),
        .time_limit_ticks = 0,
        .person = if (rng.next_u32_below(&random, 2) == 0) .roamer else .camper,
        .zone = ground.lanes[rng.next_u32_below(&random, ground.lane_count)],
        .commander = rng.next_u32_below(&random, 2) == 0,
        .late_percent = if (rng.next_u32_below(&random, 3) == 0) 60 else 5,
        .builder = false,
        .mason = false,
    };
    // Half of all matches are the ones people play: four against four.
    if (rng.next_u32_below(&random, 2) == 0) {
        conditions.enemies = ENEMIES_MAX;
        conditions.teammates = TEAMMATES_MAX;
    }
    conditions.time_limit_ticks = (15 + rng.next_u32_below(&random, 60)) * HZ;
    conditions.builder = ground.map.slots().len > 0 and rng.next_u32_below(&random, 2) == 0;
    conditions.mason = ground.map.slots().len > 0 and rng.next_u32_below(&random, 2) == 0;
    assert(conditions.zone < ground.map.zones.len);
    return conditions;
}

pub const Outcome = struct {
    fingerprint: u64 = 0,
    hits: vopr.HitTally = .{ .checked = 0, .invalid = 0, .swings = 0, .blasts = 0 },
    places: vopr.PlaceTally = .{ .off_map = 0, .in_wall = 0, .first = null },
    /// Hits between two people on the same side.
    betrayals: u32 = 0,
    deaths: u32 = 0,
    /// Ticks on which the game's score was not the checker's.
    wrong_scores: u32 = 0,
    /// Ticks on which a round was over, or not, when it should not be.
    wrong_phases: u32 = 0,
    /// People who began a life somewhere other than their side's spots, or
    /// a round without full health.
    wrong_starts: u32 = 0,
    /// Rounds played to the end and followed by a new one.
    rounds: u32 = 0,
    /// Rounds that ended on time, and those that went on because of a tie.
    timed_out: u32 = 0,
    overtimes: u32 = 0,
    calls: [PLAY_KINDS]u32 = @splat(0),
    /// Times the map moved, and layouts the trial refused.
    moves: u32 = 0,
    refused: u32 = 0,
    /// Most parts of the map that changed in one move.
    changes_max: u32 = 0,
    /// Bit s of entry p is set once part p has been sent to state s.
    states: geom.Layout = @splat(0),
    /// Pieces added and taken away, and edits refused for each reason.
    added: u32 = 0,
    removed: u32 = 0,
    edits_refused: [REFUSALS]u32 = @splat(0),
    /// Changes the mason made, and those nobody had told it to commit.
    committed: u32 = 0,
    uncommitted: u32 = 0,
    /// Most additions that stood at once.
    standing_max: u32 = 0,
    /// Times a shot did not meet an addition that stands, or met one that
    /// was taken away.
    phantoms: u32 = 0,
    phantom_at: ?math.Vec3 = null,
    /// Seconds on which someone stood where the bots' map has no place.
    stranded: u32 = 0,
    stranded_at: ?math.Vec3 = null,
    /// Orders the commander gave, and those the director refused.
    orders: u32 = 0,
    orders_refused: u32 = 0,
    /// Nonsense the director took for an order.
    nonsense_taken: u32 = 0,
    /// Times the match did not fit in the commander's question.
    questions_cut: u32 = 0,
    /// Longest a bot tried to get somewhere without moving, and where.
    stuck_ticks: u32 = 0,
    stuck_at: ?math.Vec3 = null,
    /// Longest the map waited for someone in its way.
    blocked_ticks: u32 = 0,
    bodies: body_check.Tally = .{},
};

/// The checker's own idea of the match.
const Book = struct {
    seen: u64,
    frags: [SLOTS]u16,
    deaths: [SLOTS]u16,
    alive: [SLOTS]bool,
    live: bool,
    /// Ticks left in the round.
    clock: u32,
    /// When the round now on the result screen ended.
    ended: u32,
    positions: [vopr.MAX_SEATS]?math.Vec3,
    /// Where each bot last got anywhere, and when.
    anchors: [limits.MAX_NET_PLAYERS]math.Vec3,
    anchored: [limits.MAX_NET_PLAYERS]u32,
};

/// One match. Heap-allocate it.
const Match = struct {
    yard: *Yard,
    conditions: Conditions,
    server: *soak_peer.SoakPeer,
    squad: squads.Squad,
    dispatch: dispatches.Dispatch,
    table: teams.Teams,
    hit_log: damage.HitLog,
    before: hit_check.Before,
    walker: pathing.Walker,
    planner: pathing.Planner,
    /// What the person walks on: the squad's ground, whichever that is.
    ground: *const tactics.Ground,
    /// The person's choices, the commander's, the builder's and the
    /// mason's.
    randoms: [4]rng.Rng,
    /// The last tool used.
    last_tool: ?masons.Tool,
    /// What the builder has standing in each slot.
    additions: [limits.MAX_ADDITIONS]?additions.Addition,
    /// What they are taking away.
    removing: ?additions.Addition,
    book: Book,
    bodies: body_check.BodyCheck,
    outcome: Outcome,

    fn bots(self: *const Match) u32 {
        const count = self.conditions.enemies + self.conditions.teammates;
        assert(count > 0);
        assert(count < vopr.MAX_SEATS);
        return count;
    }

    /// The checker's own list of sides, in the order the engine seats them.
    fn west(self: *const Match, slot: u32) bool {
        assert(slot < SLOTS);
        assert(slot == HOST or slot < self.bots());
        return slot >= self.conditions.enemies;
    }

    fn player(self: *const Match, slot: u32) math.Vec3 {
        assert(slot == HOST or slot < self.bots());
        const seat = if (slot == HOST) 0 else slot + 1;
        return hit_check.seatPlayer(&self.server.sim, seat).?.position;
    }
};

/// Play one match of `ticks`. Same arguments, same outcome.
pub fn run(gpa: std.mem.Allocator, yard: *Yard, seed: u64, ticks: u32) !Outcome {
    assert(ticks > 0);
    assert(maps.active == yard.course.map);
    // The last match may have left the map anywhere.
    if (yard.stage) |stage| {
        stage.restore();
        yard.architect.?.reset();
    }

    // A server without clients. Nothing is ever sent, but it brings every
    // table the simulation needs.
    const sim_net = try gpa.create(sim_network.SimNetwork);
    defer gpa.destroy(sim_net);
    sim_network.initInPlace(sim_net, seed, sim_network.FAULTS_NONE);
    const server = try gpa.create(soak_peer.SoakPeer);
    defer gpa.destroy(server);
    try soak_peer.soakPeerInitInPlaceSimulated(server, gpa, yard.course.bvh, .{
        .mode = .server,
        .listen_endpoint = .{ .host_addr = 0, .host_port = 0, ._pad = 0 },
        .connect_endpoint = std.mem.zeroes(socket.Endpoint),
    }, 0, seed, sim_net, 0);
    defer soak_peer.soakPeerDeinit(server);

    const self = try gpa.create(Match);
    defer gpa.destroy(self);
    matchInitInPlace(self, yard, server, seed);
    for (0..ticks) |_| {
        const command = beginTick(self);
        const reset = expectPhase(self);
        tick.tickOnce(&server.sim, tick.TICK_PERIOD_S, &command);
        _ = soak_peer.soakPeerDrainAudio(server);
        readHits(self, reset);
        checkBook(self, reset);
        self.bodies.look(&server.sim);
        _ = vopr.checkPlaces(yard.course, &self.book.positions, &server.sim, &self.outcome.places);
        watchProgress(self);
        findStranded(self);
        findPhantoms(self);
        if (soak_peer.soakPeerLatestPublished(server)) |snap| {
            self.outcome.fingerprint = std.hash.XxHash3.hash(self.outcome.fingerprint, std.mem.asBytes(snap));
        }
    }
    self.outcome.bodies = self.bodies.tally;
    return self.outcome;
}

noinline fn matchInitInPlace(self: *Match, yard: *Yard, server: *soak_peer.SoakPeer, seed: u64) void {
    const conditions = conditionsFrom(yard, seed);
    self.yard = yard;
    self.conditions = conditions;
    self.server = server;
    self.bodies = .{};
    self.outcome = .{ .fingerprint = seed };
    self.ground = yard.known();
    self.walker.initInPlace();
    self.planner.initInPlace(limits.MAX_ROUTE_PLACES);
    self.additions = @splat(null);
    self.last_tool = null;
    self.removing = null;
    var state = seed ^ 0x3A57_3A57;
    for (&self.randoms) |*random| rng.initInPlace(random, rng.splitMix64(&state));

    const sim = &server.sim;
    // Offline there is no lag to make up for.
    tick.simAttachPlayerHistory(sim, null);
    self.hit_log.count = 0;
    tick.simAttachHitLog(sim, &self.hit_log);
    sim.match.initInPlace(conditions.frag_limit, 0);
    sim.match.time_limit_ticks = conditions.time_limit_ticks;
    sim.match.time_left_ticks = conditions.time_limit_ticks;
    sim.peer_respawn_delay_ticks = vitals.BOT_RESPAWN_DELAY_TICKS;
    sim.stage = yard.stage;
    if (conditions.teammates > 0) {
        self.table.initInPlace(.{ .first_slot = 0, .enemies = conditions.enemies, .teammates = conditions.teammates });
        team_spots.findTeamSpots(&self.table, yard.course.bvh);
        sim.teams = &self.table;
    }
    for (0..self.bots()) |index| {
        const slot: u32 = @intCast(index);
        if (sim.teams) |table| {
            const spot = table.spotFor(slot, 0);
            peers.peerActivate(server.peer_players, slot, spot.position, spot.yaw);
        } else {
            const spawn = ai_bot.botSpawnPose(seed, slot, maps.active.spawns[0], yard.course.bvh);
            peers.peerActivate(server.peer_players, slot, spawn.position, spawn.yaw);
        }
        vitals.healthResetSlot(&sim.health, slot);
    }
    self.squad.initInPlace(&.{
        .ground = yard.known(),
        .peer_players = server.peer_players,
        .host = &sim.player,
        .host_weapon = &sim.weapon,
        .health = &sim.health,
        .grenades = &sim.grenades,
        .first_slot = 0,
        .count = self.bots(),
        .teams = sim.teams,
        .enemy_count = conditions.enemies,
        .seed = seed,
    });
    tick.simAttachPeerPlayers(sim, server.peer_players, self, lookupBot);
    self.dispatch.initInPlace(&.{
        .squad = &self.squad,
        .match = &sim.match,
        .ground = yard.known(),
        .stage = yard.stage,
        .architect = yard.architect,
        .parts = yard.parts,
        .seed = seed ^ 0xD1CE_D1CE,
        .adviser = null,
        .mason = conditions.mason,
        .drill = null,
    });
    self.book = emptyBook(&conditions);
}

fn emptyBook(conditions: *const Conditions) Book {
    assert(conditions.time_limit_ticks > 0);
    assert(conditions.frag_limit > 0);
    return .{
        .seen = 0,
        .frags = @splat(0),
        .deaths = @splat(0),
        .alive = @splat(false),
        .live = true,
        .clock = conditions.time_limit_ticks,
        .ended = 0,
        .positions = @splat(null),
        .anchors = @splat(math.Vec3.zero),
        .anchored = @splat(0),
    };
}

/// The squad answers, as in the engine. Sim asks just before it moves the
/// slot, which is the last moment to see where everyone before it shot at.
fn lookupBot(context: *anyopaque, slot: u32, tick_index: u64) ?input_state.FrameCommand {
    const self: *Match = @ptrCast(@alignCast(context));
    assert(slot < self.bots());
    assert(self.server.peer_players.state[slot] == .active);
    self.before[slot] = self.server.peer_players.players[slot].position;
    return squads.lookup(&self.squad, slot, tick_index);
}

// =============================================================================
// Playing
// =============================================================================

fn beginTick(self: *Match) input_state.FrameCommand {
    const t: u32 = @intCast(self.server.sim.tick_index);
    if (t % directors.THINK_TICKS == 0) direct(self, t);
    if (self.ground != self.squad.ground) {
        // Places are numbered per ground, so an old goal means nothing.
        self.ground = self.squad.ground;
        self.walker.initInPlace();
    }
    assert(self.ground == self.yard.known());
    return personCommand(self);
}

/// One beat: the director thinks, unless it is late, and the game carries
/// out what it came up with.
fn direct(self: *Match, t: u32) void {
    const dispatch = &self.dispatch;
    const random = &self.randoms[1];
    assert(dispatch.thread == null);
    const late = rng.next_u32_below(random, 100) < self.conditions.late_percent;
    if (dispatch.turn.load(.acquire) == .director and !late) {
        if (self.conditions.commander and rng.next_u32_below(random, 8) == 0) commandDirector(self);
        if (self.conditions.mason) useTools(self);
        dispatch.work();
    }
    // The trial ends when it ends: now and then after the map was due.
    if (self.yard.architect) |architect| {
        const asked = architect.turn.load(.acquire) == .asked;
        if (asked and rng.next_u32_below(random, 8) == 0) architect.work();
    }
    if (self.conditions.builder) build(self, t);
    const beat = dispatch.exchange(t);
    if (beat.trial != .none and beat.asker != .director) noteEdit(self, &beat);
    switch (beat.trial) {
        .none => {},
        .refused => if (beat.asker == .director) {
            self.outcome.refused += 1;
        },
        .moves => if (beat.asker == .director) {
            const stage = self.yard.stage.?;
            self.outcome.moves += 1;
            for (&self.outcome.states, stage.target) |*seen, state| seen.* |= @as(u8, 1) << @intCast(state);
            var changed: u32 = 0;
            for (stage.source, stage.target) |before, after| changed += @intFromBool(before != after);
            self.outcome.changes_max = @max(self.outcome.changes_max, changed);
        },
    }
    switch (beat.action orelse return) {
        .play => |*orders| self.outcome.calls[@backingInt(orders.plan.kind)] += 1,
        .reshape => assert(!self.yard.architect.?.idle()),
        .march => unreachable, // Only a drill marches.
    }
    assert(dispatch.turn.load(.acquire) == .director);
}

/// Now and then, ask for something new or for something to go.
fn build(self: *Match, t: u32) void {
    const dispatch = &self.dispatch;
    const random = &self.randoms[2];
    const stage = self.yard.stage.?;
    assert(stage.slot_count > 0);
    if (!dispatch.free() or rng.next_u32_below(random, 10) != 0) return;
    // Sometimes the slot is empty, which has to be refused.
    var slot = rng.next_u32_below(random, stage.slot_count);
    if (rng.next_u32_below(random, 4) != 0) for (0..stage.slot_count) |_| {
        if (self.additions[slot] != null) break;
        slot = (slot + 1) % stage.slot_count;
    };
    var edit: architects.Edit = .{ .remove = slot };
    if (rng.next_u32_below(random, 3) != 0) {
        edit = .{ .add = anyShape(self) };
        // Most builders look first. A few do not, which has to be refused.
        const map = self.yard.course.map;
        if (rng.next_u32_below(random, 6) != 0) for (0..LOOKS_MAX) |_| {
            if (edit.add.misfit(map, stage.corners[0..map.pieces.len], &stage.target) == null) break;
            edit.add = anyShape(self);
        };
    }
    if (dispatch.request(&edit, t)) |why| {
        assert(why == .slots);
        self.outcome.edits_refused[@backingInt(why)] += 1;
    }
}

/// One tool call from a model that mostly follows the steps, and sometimes
/// does not.
fn useTools(self: *Match) void {
    const dispatch = &self.dispatch;
    const mason = &dispatch.mason;
    const random = &self.randoms[3];
    assert(self.conditions.mason);
    // It hears of the last job first, as in `Dispatch.work`.
    mason.follow(&dispatch.site.report, dispatch.state.tick);
    if (!mason.listening(&dispatch.director, &dispatch.state, &dispatch.site)) return;
    // A model takes a while, and now and then has seen enough.
    if (rng.next_u32_below(random, 3) == 0) return;
    if (rng.next_u32_below(random, 32) == 0) return mason.close(dispatch.state.tick);
    var tool: masons.Tool = if (mason.proposal == null) .propose else if (mason.sound) .commit else .check;
    if (rng.next_u32_below(random, 6) == 0) tool = @fromBackingInt(@intCast(rng.next_u32_below(random, std.meta.tags(masons.Tool).len)));
    const place = rng.next_u32_below(random, mason.place_count);
    const call: masons.Call = switch (tool) {
        .look => .{ .look = place },
        .propose => .{ .propose = .{
            .what = @fromBackingInt(@intCast(rng.next_u32_below(random, std.meta.tags(masons.What).len))),
            .place = place,
            .side = @fromBackingInt(@intCast(rng.next_u32_below(random, std.meta.tags(masons.Side).len))),
            .facing = @fromBackingInt(@intCast(rng.next_u32_below(random, std.meta.tags(masons.Way).len))),
        } },
        .check => .check,
        .commit => .commit,
    };
    self.last_tool = tool;
    mason.hear(&call, &dispatch.director, &dispatch.state, &dispatch.site);
    assert(mason.place_count > 0);
}

fn anyShape(self: *Match) additions.Addition {
    const map = self.yard.course.map;
    const random = &self.randoms[2];
    assert(map.bounds_min.x() < map.bounds_max.x());
    const x = rng.next_range_f32(random, map.bounds_min.x(), map.bounds_max.x());
    const y = rng.next_range_f32(random, map.bounds_min.y(), map.bounds_max.y());
    const shapes = std.enums.values(additions.Shape);
    const shape = shapes[rng.next_u32_below(random, shapes.len)];
    const facing = std.enums.values(geom.RisingAxis)[rng.next_u32_below(random, 4)];
    assert(shapes.len > 1);
    return shape.at(math.Vec3.init(x, y, 0), facing);
}

/// Enter the end of a trial the builder or the mason asked for.
fn noteEdit(self: *Match, beat: *const dispatches.Beat) void {
    const plan = &beat.plan.?;
    const outcome = &self.outcome;
    assert(self.conditions.builder or self.conditions.mason);
    if (plan.refusal) |why| {
        outcome.edits_refused[@backingInt(why)] += 1;
        return;
    }
    if (beat.asker == .mason) {
        outcome.committed += 1;
        outcome.uncommitted += @intFromBool(self.last_tool != .commit);
    }
    if (plan.added) |*new| {
        assert(self.additions[new.slot] == null);
        self.additions[new.slot] = new.what;
        outcome.added += 1;
    } else {
        var gone: ?u32 = null;
        for (self.additions, plan.layout[limits.MAX_MAP_PARTS..], 0..) |known, state, slot| {
            if (known != null and state == 0) gone = @intCast(slot);
        }
        self.removing = self.additions[gone.?];
        self.additions[gone.?] = null;
        outcome.removed += 1;
    }
    var standing: u32 = 0;
    for (self.additions) |known| standing += @intFromBool(known != null);
    outcome.standing_max = @max(outcome.standing_max, standing);
}

/// One order from a commander that knows little, about the state the
/// director is about to look at.
fn commandDirector(self: *Match) void {
    const director = &self.dispatch.director;
    const state = &self.dispatch.state;
    const random = &self.randoms[1];
    assert(self.conditions.commander);
    // A model is asked first, so the question has to fit.
    var text: [limits.MAX_ADVISER_QUESTION_BYTES]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&text);
    _ = director.describe(state, &writer) catch {
        self.outcome.questions_cut += 1;
    };
    const lanes = self.ground.lane_count;
    // Every eighth lane or so does not exist, and a slow model answers a
    // question from up to half a minute ago.
    const age = rng.next_u32_below(random, 30 * HZ);
    var advice: directors.Advice = .{
        .plan = .{
            .kind = @fromBackingInt(@intCast(rng.next_u32_below(random, PLAY_KINDS))),
            .place = rng.next_u32_below(random, lanes + 1),
            .by_lane = rng.next_u32_below(random, lanes + 1),
        },
        .made = state.tick -| age,
    };
    const parts: u32 = @intCast(self.yard.parts.len);
    var nonsense = advice.plan.place >= lanes or advice.plan.by_lane >= lanes;
    if (rng.next_u32_below(random, 2) == 0) {
        advice.change_count = 1 + rng.next_u32_below(random, limits.MAX_PART_CHANGES);
        for (advice.changes[0..advice.change_count]) |*change| {
            // Now and then a part or a state that does not exist.
            const part = rng.next_u32_below(random, parts + @intFromBool(rng.next_u32_below(random, 8) == 0 or parts == 0));
            const states: u32 = if (part < parts) @intCast(self.yard.parts[part].states.len) else 1;
            change.* = .{ .part = part, .state = rng.next_u32_below(random, states + @intFromBool(rng.next_u32_below(random, 8) == 0)) };
            nonsense = nonsense or part >= parts or change.state >= states;
        }
    }
    const taken = director.advise(advice, state.tick);
    self.outcome.orders += 1;
    self.outcome.orders_refused += @intFromBool(!taken);
    self.outcome.nonsense_taken += @intFromBool(taken and nonsense);
}

/// What the person at the machine presses.
fn personCommand(self: *Match) input_state.FrameCommand {
    const sim = &self.server.sim;
    const random = &self.randoms[0];
    if (!vitals.isAlive(&sim.health, HOST)) {
        self.walker.goal = null;
        return input_state.zero_command;
    }
    if (self.walker.goal == null) {
        const zone: ?u32 = switch (self.conditions.person) {
            .camper => self.conditions.zone,
            .roamer => if (rng.next_u32_below(random, 2) == 0) null else rng.next_u32_below(random, @intCast(self.ground.map.zones.len)),
        };
        if (pathing.pickPlace(self.ground.routes, self.ground.map, zone, random)) |goal| self.walker.setGoal(goal, random);
    }
    const push = pathing.steer(&self.walker, &self.planner, self.ground.routes, &sim.player);
    if (push.arrived) self.walker.goal = null;

    var target: ?math.Vec3 = null;
    if (soak_peer.soakPeerLatestPublished(self.server)) |world| {
        target = vopr.nearestTarget(world, snapshot.PLAYER_ID_HOST, sim.player.position, sim.teams);
    }
    var command = vopr.fightCommand(&sim.player, target);
    if (self.conditions.zone % 3 == 1) command.weapon = .sniper;
    pathing.steerCommand(&command, &sim.player, push);
    return command;
}

// =============================================================================
// Checking
// =============================================================================

/// Work out what this tick should do to the round before it runs. Returns
/// whether a new round starts, which puts everyone somewhere else.
fn expectPhase(self: *Match) bool {
    const t: u32 = @intCast(self.server.sim.tick_index);
    const book = &self.book;
    assert(t >= book.ended);
    return !book.live and t - book.ended >= limits.MATCH_OVER_TICKS;
}

/// Judge the tick's hits and enter its kills in the book.
fn readHits(self: *Match, reset: bool) void {
    const sim = &self.server.sim;
    const outcome = &self.outcome;
    outcome.hits.checked += self.hit_log.count;
    // A new round has already moved everyone away from where they were hit.
    if (!reset) outcome.hits.invalid += hit_check.countInvalid(sim, &self.hit_log, &self.before);
    self.hit_log.count = 0;
    while (sim.combat.next(&self.book.seen)) |hit| {
        switch (hit.kind) {
            .body, .head => {},
            .melee => {
                outcome.hits.swings += 1;
                if (!reset) outcome.hits.invalid += @intFromBool(!hit_check.swingCouldLand(sim, &hit));
            },
            .grenade => {
                outcome.hits.blasts += 1;
                if (!reset) outcome.hits.invalid += @intFromBool(!hit_check.blastCouldLand(sim, &hit));
            },
            .fall => {
                outcome.hits.falls += 1;
                outcome.hits.falls_alone += @intFromBool(hit.attacker == hit.victim);
                if (!reset) outcome.hits.invalid += @intFromBool(!hit_check.fallCouldKill(sim, &hit));
            },
        }
        const same_side = self.west(hit.attacker) == self.west(hit.victim);
        const teamed = self.conditions.teammates > 0;
        outcome.betrayals += @intFromBool(teamed and same_side and hit.attacker != hit.victim);
        if (!hit.killed) continue;
        outcome.deaths += 1;
        // Kills on the result screen count for nothing.
        if (!self.book.live) continue;
        self.book.deaths[hit.victim] += 1;
        if (hit.attacker == hit.victim) {
            self.book.frags[hit.victim] -|= 1;
        } else self.book.frags[hit.attacker] += 1;
    }
    assert(self.book.seen == sim.combat.total);
}

/// Compare the game's score, round and starting places with the book.
fn checkBook(self: *Match, reset: bool) void {
    const sim = &self.server.sim;
    const book = &self.book;
    const t: u32 = @intCast(sim.tick_index - 1);
    if (reset) {
        book.live = true;
        book.frags = @splat(0);
        book.deaths = @splat(0);
        self.outcome.rounds += 1;
        book.clock = self.conditions.time_limit_ticks;
    } else if (book.live) {
        // Nobody ever leaves, so there is always a fight.
        const running = book.clock > 0;
        book.clock -|= 1;
        if (won(self)) |reason| {
            book.live = false;
            book.ended = t;
            self.outcome.timed_out += @intFromBool(reason == .time);
        } else if (running and book.clock == 0) self.outcome.overtimes += 1;
    }
    self.outcome.wrong_phases += @intFromBool((sim.match.phase == .live) != book.live);
    const scores_agree = std.mem.eql(u16, &book.frags, &sim.match.frags) and std.mem.eql(u16, &book.deaths, &sim.match.deaths);
    self.outcome.wrong_scores += @intFromBool(!scores_agree);

    for (0..SLOTS) |index| {
        const slot: u32 = @intCast(index);
        if (slot != HOST and slot >= self.bots()) continue;
        const alive = vitals.isAlive(&sim.health, slot);
        const began = reset or (alive and !book.alive[slot] and t > 0);
        book.alive[slot] = alive;
        if (reset) self.outcome.wrong_starts += @intFromBool(sim.health.hp[slot] != vitals.MAX_HP);
        if (began) self.outcome.wrong_starts += @intFromBool(!atOwnEnd(self, slot));
    }
}

/// Why the book has a winner, or null: a side with teams, one person without.
/// Either has to lead. At the kill limit someone alone need not, because the
/// first there wins.
fn won(self: *const Match) ?enum { kills, time } {
    const limit = self.conditions.frag_limit;
    assert(limit > 0);
    var scores: [SLOTS]u32 = @splat(0);
    for (self.book.frags, 0..) |frags, index| {
        const slot: u32 = @intCast(index);
        if (slot != HOST and slot >= self.bots()) continue;
        const row = if (self.conditions.teammates == 0) slot else @intFromBool(self.west(slot));
        scores[row] += frags;
    }
    std.mem.sort(u32, &scores, {}, std.sort.desc(u32));
    const ahead = scores[0] > scores[1];
    if (scores[0] >= limit and (ahead or self.conditions.teammates == 0)) return .kills;
    return if (ahead and self.book.clock == 0) .time else null;
}

/// Whether someone who just came to life stands by one of the map's spawns
/// for their side. Teams line up beside a spawn, up to eight places along.
fn atOwnEnd(self: *const Match, slot: u32) bool {
    const position = self.player(slot);
    const map = self.yard.course.map;
    assert(position.isFinite());
    assert(map.spawns.len % 2 == 0);
    const teamed = self.conditions.teammates > 0;
    for (map.spawns, 0..) |spawn, index| {
        // Spawns alternate, west first.
        if (teamed and (index % 2 == 0) != self.west(slot)) continue;
        const way = position.sub(pawn.standingAt(spawn));
        // On another floor, or put there without one.
        if (@abs(way.z()) > SPOT_TOLERANCE_M) continue;
        const reach = if (teamed) 8 * team_spots.TEAM_GAP_M + SPOT_TOLERANCE_M else SPOT_TOLERANCE_M;
        if (@sqrt(way.x() * way.x() + way.y() * way.y()) <= reach) return true;
    }
    return false;
}

/// Notice bots that walk against something, and a map that never gets to
/// finish its move.
fn watchProgress(self: *Match) void {
    const t: u32 = @intCast(self.server.sim.tick_index);
    const book = &self.book;
    assert(t > 0);
    if (self.yard.stage) |stage| {
        if (stage.moving()) self.outcome.blocked_ticks = @max(self.outcome.blocked_ticks, stage.waited);
    }
    for (0..self.bots()) |index| {
        const position = self.player(@intCast(index));
        assert(position.isFinite());
        const walking = self.squad.members[index].mind.walker.goal != null and book.alive[index] and book.live;
        if (!walking or position.sub(book.anchors[index]).length() > STUCK_M) {
            book.anchors[index] = position;
            book.anchored[index] = t;
        }
        const waited = t - book.anchored[index];
        if (waited <= self.outcome.stuck_ticks) continue;
        self.outcome.stuck_ticks = waited;
        self.outcome.stuck_at = position;
    }
}

/// Once a second, with the map at rest, check that everyone who stands on
/// something stands where the trial of this layout said they could be, and
/// so could get back from.
fn findStranded(self: *Match) void {
    const t: u32 = @intCast(self.server.sim.tick_index);
    const stage = self.yard.stage orelse return;
    if (t % HZ != 0 or stage.moving()) return;
    const routes = self.yard.known().routes;
    assert(routes.count > 0);
    for (0..self.bots() + 1) |seat| {
        const slot: u32 = if (seat == 0) HOST else @intCast(seat - 1);
        if (!vitals.isAlive(&self.server.sim.health, slot)) continue;
        const player = hit_check.seatPlayer(&self.server.sim, @intCast(seat)).?;
        if (!player.on_ground) continue;
        assert(player.position.isFinite());
        const nearest = routes.positions[pathing.nearestPlace(routes, player.position)];
        if (nearest.sub(player.position).length() <= STRANDED_M) continue;
        self.outcome.stranded += 1;
        if (self.outcome.stranded_at == null) self.outcome.stranded_at = player.position;
    }
}

/// Once a second, with the map at rest, shoot down at every box the builder
/// has standing. Then shoot where the last one taken away stood.
fn findPhantoms(self: *Match) void {
    const t: u32 = @intCast(self.server.sim.tick_index);
    const stage = self.yard.stage orelse return;
    if (t % HZ != 0 or stage.moving()) return;
    for (&self.additions) |*known| if (known.*) |*what| {
        assert(what.count > 0);
        for (what.blocks[0..what.count]) |*block| if (block.* == .box and !hitsTop(self, block)) notePhantom(self, block);
    };
    if (self.removing) |*what| {
        // Its first box is the lowest, so nothing else of it hides that.
        for (what.blocks[0..what.count]) |*block| if (block.* == .box and hitsTop(self, block)) notePhantom(self, block);
        self.removing = null;
    }
}

fn hitsTop(self: *const Match, block: *const map_bake.BrushDesc) bool {
    const box = block.box;
    const middle = box.min.add(box.max).scale(0.5);
    const from = math.Vec3.init(middle.x(), middle.y(), box.max.z() + 0.05);
    assert(from.isFinite());
    assert(box.max.z() > 0.2);
    return accel.traceRay(self.yard.course.bvh, math.Ray.init(from, math.Vec3.z_axis.neg()), 0.1).hit;
}

fn notePhantom(self: *Match, block: *const map_bake.BrushDesc) void {
    assert(block.* == .box);
    self.outcome.phantoms += 1;
    if (self.outcome.phantom_at == null) self.outcome.phantom_at = block.box.max;
    assert(self.outcome.phantoms > 0);
}

/// The first invariant `outcome` breaks, or null when it holds them all.
pub fn violation(outcome: *const Outcome) ?[]const u8 {
    assert(outcome.orders_refused <= outcome.orders);
    assert(outcome.hits.invalid <= 3 * (outcome.hits.checked + outcome.hits.swings + outcome.hits.blasts + outcome.hits.falls));
    if (outcome.places.off_map != 0) return "a player left the map";
    if (outcome.places.in_wall != 0) return "a player was inside something solid";
    if (outcome.bodies.entered != 0) return "a player went into an enemy";
    if (outcome.hits.invalid != 0) return "a hit landed that could not have";
    if (outcome.betrayals != 0) return "someone hurt a teammate";
    if (outcome.wrong_scores != 0) return "the score does not match the kills";
    if (outcome.wrong_phases != 0) return "a round ended or began at the wrong moment";
    if (outcome.wrong_starts != 0) return "someone began a life at the wrong end, or a round already hurt";
    if (outcome.nonsense_taken != 0) return "the director took an order for a place that does not exist";
    if (outcome.questions_cut != 0) return "the match did not fit in the commander's question";
    if (outcome.stuck_ticks > STUCK_TICKS) return "a bot got stuck on its way somewhere";
    if (outcome.stranded != 0) return "someone stood where the map has no way back";
    if (outcome.uncommitted != 0) return "a piece was built that nobody committed";
    if (outcome.phantoms != 0) return "an added piece was missing, or one taken away was still there";
    if (outcome.edits_refused[@backingInt(additions.Refusal.shape)] != 0) return "a ready-made shape could not be built";
    if (outcome.changes_max > limits.MAX_PART_CHANGES) return "too much of the map changed at once";
    if (outcome.blocked_ticks > BLOCKED_TICKS_MAX) return "the map never finished its move";
    return null;
}
