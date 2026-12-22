//! The director: watches how the player plays and answers with the squad
//! and the map itself.
//!
//! It works only from `State`, a copy of the match the game hands over
//! twice a second, so it can think on its own thread (`dispatch.zig`) and
//! take as long as it likes. Someone who settles in one place gets pinned
//! by one bot while another comes round the most sheltered way. If the map
//! can shift from there and they still stay, the ground moves.
//!
//! It decides who does what and by which lane. The squad works out where
//! exactly to stand, on the map as it is when the order arrives.
//!
//! It never cheats: bots keep their aim, reactions and turns to shoot, and
//! it knows only what the zones say. The same states give the same orders.
//! Offline only; ranked maps stay still.

const std = @import("std");
const assert = std.debug.assert;

const geom = @import("../geom/comptime.zig");
const limits = @import("../limits.zig");
const map_bake = @import("../geom/bake.zig");
const math = @import("../core/math.zig");
const pathing = @import("routes.zig");
const pawn = @import("../game/player.zig");
const squads = @import("squad.zig");
const stages = @import("../sim/stage.zig");
const tactics = @import("tactics.zig");
const vitals = @import("../sim/health.zig");

const HZ = limits.SIM_HZ;
/// How often the game sends a state, and so how often the director thinks.
pub const THINK_TICKS: u32 = HZ / 2;
/// Thoughts spent in one zone, less those spent elsewhere, before the
/// director acts: 5 s for the squad and 9 s for the map.
const SQUEEZE_PRESSURE: u32 = 10;
const SHIFT_PRESSURE: u32 = 18;
/// Good advice may bring the shift forward, but only this far.
const ADVISED_PRESSURE: u32 = 12;
/// Ask for advice this early, since an answer takes a second or two.
const ADVICE_PRESSURE: u32 = 5;
/// How long an order lasts, and the calm after each kind of move.
pub const ORDER_TICKS: u32 = 12 * HZ;
const SQUEEZE_REST_TICKS: u32 = 14 * HZ;
const SHIFT_REST_TICKS: u32 = 16 * HZ;
const ADVICE_TICKS: u32 = 15 * HZ;

pub const Fighter = struct {
    position: math.Vec3,
    /// 0 while dead.
    hp: u16,
    /// Whether anyone holds this number.
    here: bool,
};

/// The match at one moment, copied so that nothing in it moves while the
/// director reads it.
pub const State = struct {
    tick: u32,
    /// Everyone who is not a bot; see `squads.MAX_FIGHTERS`.
    people: [squads.MAX_FIGHTERS]Fighter,
    bots: [squads.MAX_MEMBERS]Fighter,
    /// Only the bots the director leads.
    bot_count: u32,
    /// Bots on the people's side.
    teammates: u32,
    /// Where the map's pieces are or are heading, and whether they still
    /// slide. Both false on a map that stays still.
    out: bool,
    moving: bool,
};

pub const Action = union(enum) {
    squeeze: struct { person: u32, zone: u32, pin: ?u32, flank: u32, by_lane: u32 },
    shift: struct { out: bool },
};

/// Outside help, such as a language model. Indexes are the ground's lanes.
pub const Advice = struct {
    flank_lane: u32,
    shift: bool,
    /// Advice is about a moment, so it goes stale.
    made: u32,
};

pub const Director = struct {
    /// Never written during a match, so any thread may read it. Lanes and
    /// zones are the same wherever the pieces are.
    ground: *const tactics.Ground,
    /// Zones that send the pieces out and back. Null on a map that stays
    /// still.
    triggers: ?[2]u32,
    /// How long each person has stayed in each zone.
    pressure: [squads.MAX_FIGHTERS][limits.MAX_MAP_ZONES]u32,
    /// Lanes by how little of the map looks into them, best first.
    sheltered: [tactics.MAX_LANES]u32,
    advice: ?Advice,
    /// The lane the last flank took, so an adviser can vary it.
    last_flank: ?u32,
    squeeze_after: u32,
    shift_after: u32,
    /// How the match is going, for an adviser.
    bot_deaths: u32,
    people_deaths: u32,
    bots_alive: [squads.MAX_MEMBERS]bool,
    people_alive: [squads.MAX_FIGHTERS]bool,

    pub fn initInPlace(self: *Director, ground: *const tactics.Ground, map_shift: ?map_bake.Shift) void {
        assert(ground.lane_count > 0);
        assert(ground.map.zones.len <= limits.MAX_MAP_ZONES);
        self.ground = ground;
        self.triggers = if (map_shift) |names| .{ zoneNamed(ground.map, names.out_from), zoneNamed(ground.map, names.back_from) } else null;
        self.pressure = @splat(@splat(0));
        self.advice = null;
        self.last_flank = null;
        self.squeeze_after = 0;
        self.shift_after = 0;
        self.bot_deaths = 0;
        self.people_deaths = 0;
        self.bots_alive = @splat(false);
        self.people_alive = @splat(false);
        rankShelter(self);
    }

    /// Offer advice. False when it makes no sense, and nothing changes.
    pub fn advise(self: *Director, advice: Advice, t: u32) bool {
        assert(self.ground.lane_count > 0);
        if (advice.flank_lane >= self.ground.lane_count) return false;
        if (advice.made > t or t - advice.made > ADVICE_TICKS) return false;
        self.advice = advice;
        return true;
    }

    /// Describe the moment to an adviser. False while nothing is brewing:
    /// the player is dead, on the move, or already being dealt with.
    pub fn describe(self: *const Director, state: *const State, writer: *std.Io.Writer) error{WriteFailed}!bool {
        const ground = self.ground;
        const zones = ground.map.zones;
        assert(zones.len > 0);
        const hot = self.hottest();
        const pressure = self.pressure[hot.person][hot.zone];
        if (pressure < ADVICE_PRESSURE or self.advice != null) return false;
        if (state.tick + ADVICE_TICKS / 2 < self.squeeze_after) return false;
        try writer.print("The player has held {s} for {d} seconds.\nLanes:", .{ zones[hot.zone].name, pressure * THINK_TICKS / HZ });
        for (ground.lanes[0..ground.lane_count]) |zone| try writer.print(" {s}", .{zones[zone].name});
        if (self.last_flank) |lane| try writer.print(".\nThe last flank came by {s}", .{zones[ground.lanes[lane]].name});
        var others: u32 = state.teammates;
        for (&state.people, 0..) |*person, index| others += @intFromBool(person.here and index != hot.person);
        try writer.print(".\nThe player has {d}% health and {d} teammates. People have died {d} times and bots {d} times.\nBots:", .{
            percent(state.people[hot.person].hp), others, self.people_deaths, self.bot_deaths,
        });
        for (state.bots[0..state.bot_count], 0..) |*bot, slot| {
            const here = pathing.zonesAt(ground.map, bot.position);
            const name = if (here == 0) "the open" else zones[@ctz(here)].name;
            if (bot.hp == 0) try writer.print(" {d} dead;", .{slot}) else try writer.print(" {d} in {s} at {d}% health;", .{ slot, name, percent(bot.hp) });
        }
        if (self.triggers != null) try writer.print("\nThe map is {s}.", .{if (state.out) "split open: the bridge has a gap and the plaza has cover" else "closed: the bridge is whole and the plaza is bare"});
        return true;
    }

    /// The lane called `name`, for advice that comes in words.
    pub fn laneNamed(self: *const Director, name: []const u8) ?u32 {
        const ground = self.ground;
        assert(ground.lane_count > 0);
        for (ground.lanes[0..ground.lane_count], 0..) |zone, lane| {
            assert(zone < ground.map.zones.len);
            if (std.mem.eql(u8, ground.map.zones[zone].name, name)) return @intCast(lane);
        }
        return null;
    }

    /// Look at the match and decide what to do about it, if anything. Call
    /// once per state, in order.
    pub fn think(self: *Director, state: *const State) ?Action {
        assert(state.bot_count > 0);
        assert(state.bot_count <= squads.MAX_MEMBERS);
        self.countDeaths(state);
        const t = state.tick;
        if (self.advice) |advice| if (t - advice.made > ADVICE_TICKS) {
            self.advice = null;
        };
        self.feelPressure(state);
        if (self.shift(state)) |action| return action;
        const hot = self.hottest();
        if (self.pressure[hot.person][hot.zone] < SQUEEZE_PRESSURE or t < self.squeeze_after) return null;
        return self.squeeze(hot, state);
    }

    /// Respawning takes seconds, so looking twice a second misses nobody.
    fn countDeaths(self: *Director, state: *const State) void {
        comptime assert(THINK_TICKS < vitals.BOT_RESPAWN_DELAY_TICKS);
        assert(state.bot_count <= self.bots_alive.len);
        for (&state.people, &self.people_alive) |*person, *alive| {
            if (alive.* and person.here and person.hp == 0) self.people_deaths += 1;
            alive.* = person.here and person.hp > 0;
        }
        for (state.bots[0..state.bot_count], self.bots_alive[0..state.bot_count]) |*bot, *alive| {
            if (alive.* and bot.hp == 0) self.bot_deaths += 1;
            alive.* = bot.hp > 0;
        }
    }

    /// Note where everyone is. The dead and the gone start over.
    fn feelPressure(self: *Director, state: *const State) void {
        const map = self.ground.map;
        assert(map.zones.len > 0);
        assert(map.zones.len <= limits.MAX_MAP_ZONES);
        for (&self.pressure, &state.people) |*pressure, *person| {
            if (!person.here or person.hp == 0) {
                pressure.* = @splat(0);
                continue;
            }
            const here = pathing.zonesAt(map, person.position);
            for (pressure[0..map.zones.len], 0..) |*value, zone| {
                const inside = here & (@as(u64, 1) << @intCast(zone)) != 0;
                value.* = if (inside) @min(value.* + 1, 2 * SHIFT_PRESSURE) else value.* -| 1;
            }
        }
    }

    const Hold = struct { person: u32, zone: u32 };

    /// Who has stayed longest in one place, and where.
    fn hottest(self: *const Director) Hold {
        const zones = self.ground.map.zones.len;
        assert(zones > 0);
        var hot: Hold = .{ .person = 0, .zone = 0 };
        for (&self.pressure, 0..) |*pressure, person| for (pressure[0..zones], 0..) |value, zone| {
            if (value > self.pressure[hot.person][hot.zone]) hot = .{ .person = @intCast(person), .zone = @intCast(zone) };
        };
        assert(hot.zone < zones);
        return hot;
    }

    fn shift(self: *Director, state: *const State) ?Action {
        const triggers = self.triggers orelse return null;
        if (state.moving or state.tick < self.shift_after) return null;
        const advised = if (self.advice) |advice| advice.shift else false;
        const needed: u32 = if (advised) ADVISED_PRESSURE else SHIFT_PRESSURE;
        const trigger = triggers[@intFromBool(state.out)];
        assert(trigger < self.ground.map.zones.len);
        var longest: u32 = 0;
        for (&self.pressure) |*pressure| longest = @max(longest, pressure[trigger]);
        if (longest < needed) return null;
        self.shift_after = state.tick + stages.MOVE_TICKS + SHIFT_REST_TICKS;
        for (&self.pressure) |*pressure| pressure[trigger] = 0;
        self.advice = null;
        assert(self.shift_after > state.tick);
        return .{ .shift = .{ .out = !state.out } };
    }

    /// One bot keeps the person's head down, another comes round.
    fn squeeze(self: *Director, hot: Hold, state: *const State) ?Action {
        const target = state.people[hot.person].position;
        const flank = pickBot(state, target, null, .farthest) orelse return null;
        const pin = pickBot(state, target, flank, .nearest);
        const lane = self.flankLane(hot.zone);
        assert(lane < self.ground.lane_count);
        self.last_flank = lane;
        self.squeeze_after = state.tick + SQUEEZE_REST_TICKS;
        assert(pin != flank);
        return .{ .squeeze = .{ .person = hot.person, .zone = hot.zone, .pin = pin, .flank = flank, .by_lane = lane } };
    }

    /// The advised lane, or the most sheltered one that is not where the
    /// player already looks.
    fn flankLane(self: *const Director, zone: u32) u32 {
        const ground = self.ground;
        assert(ground.lane_count > 0);
        if (self.advice) |advice| if (ground.lanes[advice.flank_lane] != zone) return advice.flank_lane;
        for (self.sheltered[0..ground.lane_count]) |lane| {
            if (ground.lanes[lane] != zone) return lane;
        }
        return 0; // The map has a single lane.
    }
};

fn pickBot(state: *const State, target: math.Vec3, except: ?u32, want: enum { nearest, farthest }) ?u32 {
    assert(state.bot_count <= squads.MAX_MEMBERS);
    var best: ?u32 = null;
    var best_distance: f32 = 0;
    for (state.bots[0..state.bot_count], 0..) |*bot, index| {
        const slot: u32 = @intCast(index);
        if (slot == except or bot.hp == 0) continue;
        const distance = bot.position.sub(target).length();
        assert(std.math.isFinite(distance));
        const better = if (want == .nearest) distance < best_distance else distance > best_distance;
        if (best != null and !better) continue;
        best = slot;
        best_distance = distance;
    }
    return best;
}

fn percent(hp: u16) u32 {
    assert(hp <= vitals.MAX_HP);
    comptime assert(vitals.MAX_HP > 0);
    return @as(u32, hp) * 100 / vitals.MAX_HP;
}

fn zoneNamed(map: *const geom.BakedMap, name: []const u8) u32 {
    assert(name.len > 0);
    assert(map.zones.len > 0);
    for (map.zones, 0..) |zone, index| if (std.mem.eql(u8, zone.name, name)) return @intCast(index);
    unreachable; // `bake.validate` checked the names.
}

fn rankShelter(self: *Director) void {
    const ground = self.ground;
    assert(ground.lane_count > 0);
    var exposure: [tactics.MAX_LANES]f32 = @splat(0);
    for (ground.lanes[0..ground.lane_count], 0..) |zone, lane| {
        var total: f32 = 0;
        var count: f32 = 0;
        for (ground.routes.positions[0..ground.routes.count], ground.views) |position, view| {
            if (pathing.zonesAt(ground.map, position) & (@as(u64, 1) << @intCast(zone)) == 0) continue;
            total += view;
            count += 1;
        }
        assert(count > 0); // `sound` proved every zone reachable.
        exposure[lane] = total / count;
        self.sheltered[lane] = @intCast(lane);
    }
    std.mem.sort(u32, self.sheltered[0..ground.lane_count], &exposure, struct {
        fn before(values: *const [tactics.MAX_LANES]f32, a: u32, b: u32) bool {
            return values[a] < values[b];
        }
    }.before);
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;
const accel = @import("../core/bvh.zig");
const decal = @import("../sim/decal_ring.zig");
const input_state = @import("../game/input_state.zig");
const dispatches = @import("dispatch.zig");
const peers = @import("../sim/peer_players.zig");
const skyline = @import("../maps/skyline.zig");

/// The shifting Skyline with four bots that cannot shoot, stepped in the
/// order the game uses.
const Rehearsal = struct {
    pool: map_bake.MapPool,
    bvh: accel.Bvh,
    stage: stages.Stage,
    grounds: [2]tactics.Ground,
    peer_players: peers.PeerPlayers,
    health: vitals.HealthState,
    player: pawn.Player,
    decals: decal.DecalRing,
    squad: squads.Squad,
    dispatch: dispatches.Dispatch,
    tick: u32,

    fn init() !*Rehearsal {
        const self = try testing.allocator.create(Rehearsal);
        errdefer testing.allocator.destroy(self);
        const map = try map_bake.bake(&self.pool, &skyline.shifting);
        accel.initInPlace(&self.bvh);
        accel.buildFromMesh(&self.bvh, map.vertices, map.indices);
        self.stage.initInPlace(map, self.pool.vertices[0..map.vertices.len], &self.bvh);
        self.grounds[0] = try tactics.Ground.init(testing.allocator, map, &self.bvh);
        errdefer self.grounds[0].deinit(testing.allocator);
        self.stage.place(1);
        self.grounds[1] = try tactics.Ground.init(testing.allocator, map, &self.bvh);
        self.stage.place(0);
        peers.peerPlayersInitInPlace(&self.peer_players);
        vitals.healthInitInPlace(&self.health);
        pawn.initInPlace(&self.player, map.spawns[0], 0);
        decal.initInPlace(&self.decals);
        for (0..4) |slot| peers.peerActivate(&self.peer_players, @intCast(slot), map.spawns[slot % 2 * 2 + 1], 0);
        self.squad.initInPlace(&.{ .ground = &self.grounds[0], .peer_players = &self.peer_players, .host = &self.player, .health = &self.health, .first_slot = 0, .count = 4, .teams = null, .enemy_count = 4, .seed = 5 });
        self.dispatch.initInPlace(&.{
            .squad = &self.squad,
            .stage = &self.stage,
            .grounds = .{ &self.grounds[0], &self.grounds[1] },
            .shift = skyline.shifting.shift,
            .adviser = null,
        });
        self.tick = 0;
        return self;
    }

    fn deinit(self: *Rehearsal) void {
        for (&self.grounds) |*ground| ground.deinit(testing.allocator);
        testing.allocator.destroy(self);
    }

    fn step(self: *Rehearsal) ?Action {
        // The director's half of the work, done here instead of on its
        // thread so that a test runs as fast as it can.
        const action = if (self.tick % THINK_TICKS == 0) self.dispatch.exchange(self.tick) else null;
        if (self.tick % THINK_TICKS == 0) self.dispatch.work();
        _ = self.stage.step(&.{ .host = &self.player, .peer_players = &self.peer_players, .decals = &self.decals });
        const dt = 1.0 / @as(f32, HZ);
        pawn.update(&self.player, &input_state.zero_command, dt, &self.bvh);
        for (0..self.squad.count) |slot| {
            const command = squads.lookup(&self.squad, @intCast(slot), self.tick).?;
            pawn.update(&self.peer_players.players[slot], &command, dt, &self.bvh);
        }
        self.tick += 1;
        return action;
    }
};

test "director: camping the bridge brings a squeeze, then the bridge splits; camping the plaza closes it; advice is checked" {
    const show = try Rehearsal.init();
    defer show.deinit();
    const map = show.grounds[0].map;
    show.player.position = math.Vec3.init(2, 7.5, 4.5);
    var squeezed: ?u32 = null;
    var split: ?u32 = null;
    var held_beam: f32 = 0;
    for (0..20 * HZ) |_| {
        const action = show.step() orelse continue;
        switch (action) {
            .squeeze => |plan| if (squeezed == null) {
                try testing.expectEqual(vitals.HOST_INDEX, plan.person);
                squeezed = show.tick;
                try testing.expectEqualStrings("bridge", map.zones[plan.zone].name);
                try testing.expect(plan.pin != null);
                try testing.expect(!std.mem.eql(u8, "bridge", map.zones[show.grounds[0].lanes[plan.by_lane]].name));
            },
            .shift => |move| {
                try testing.expect(move.out);
                split = show.tick;
                held_beam = show.player.position.x();
            },
        }
    }
    try testing.expect(squeezed.? < split.?);
    try testing.expect(show.stage.out and !show.stage.moving());
    // Carried along on the east half, still on the deck.
    try testing.expectApproxEqAbs(held_beam + 4, show.player.position.x(), 0.05);
    try testing.expect(show.player.position.z() > 4.4);
    for (show.peer_players.players[0..4]) |*bot| try testing.expect(pathing.insideMap(map, bot.position));

    show.player.position = math.Vec3.init(0, 3, 0.95);
    for (0..40 * HZ) |_| {
        _ = show.step();
        if (!show.stage.out and !show.stage.moving()) break;
    }
    try testing.expectEqual(@as(f32, 0), show.stage.phase);
    for (0..THINK_TICKS) |_| _ = show.step();
    try testing.expectEqual(&show.grounds[0], show.squad.ground);
    try expectCheckedAdvice(show);
    try expectClientSqueezed(show);
    try expectThreadAnswers(show);
}

/// On a server the one who camps is the one who gets squeezed, whoever
/// else is around.
fn expectClientSqueezed(show: *Rehearsal) !void {
    const map = show.grounds[0].map;
    var director: Director = undefined;
    director.initInPlace(&show.grounds[0], null);
    var state = show.dispatch.state;
    assert(state.people[vitals.HOST_INDEX].here);
    state.people[3] = .{ .position = math.Vec3.init(2, 7.5, 4.5), .hp = vitals.MAX_HP, .here = true };
    for (0..2 * SQUEEZE_PRESSURE) |beat| {
        // The host keeps running between the two ends.
        state.people[vitals.HOST_INDEX].position = map.spawns[beat / 2 % map.spawns.len];
        state.tick = @intCast(beat * THINK_TICKS);
        const plan = (director.think(&state) orelse continue).squeeze;
        try testing.expectEqual(3, plan.person);
        return testing.expectEqualStrings("bridge", map.zones[plan.zone].name);
    }
    return error.TestUnexpectedResult;
}

/// A thread takes the state and hands the turn back. Until it does, the
/// game carries on without orders.
fn expectThreadAnswers(show: *Rehearsal) !void {
    const dispatch = &show.dispatch;
    assert(dispatch.thread == null);
    _ = dispatch.exchange(show.tick);
    try testing.expectEqual(null, dispatch.exchange(show.tick + THINK_TICKS));
    try testing.expectEqual(1, dispatch.late);
    try testing.expectEqual(show.tick, dispatch.state.tick);
    try dispatch.start();
    defer dispatch.stop();
    for (0..500) |_| {
        if (dispatch.turn.load(.acquire) == .game) break;
        dispatches.nap(10);
    }
    try testing.expectEqual(.game, dispatch.turn.load(.acquire));
    try testing.expectEqual(show.tick, dispatch.orders.made);
}

/// Senseless or stale advice is refused and good advice picks the lane.
/// It shares the rehearsal above because exploring the map takes most of
/// the time.
fn expectCheckedAdvice(show: *Rehearsal) !void {
    const director = &show.dispatch.director;
    assert(director.advice == null);
    assert(show.squad.ground == &show.grounds[0]);
    try testing.expect(!director.advise(.{ .flank_lane = 99, .shift = true, .made = 0 }, 0));
    try testing.expect(!director.advise(.{ .flank_lane = 0, .shift = true, .made = 0 }, ADVICE_TICKS + 1));
    try testing.expect(!director.advise(.{ .flank_lane = 0, .shift = true, .made = 9 }, 8));
    try testing.expectEqual(null, director.advice);
    // The least sheltered lane is one the director would not pick itself.
    const lanes = show.grounds[0].lane_count;
    const lane = director.sheltered[lanes - 1];
    const elsewhere = show.grounds[0].lanes[director.sheltered[0]];
    try testing.expect(director.advise(.{ .flank_lane = lane, .shift = false, .made = 0 }, 0));
    try testing.expectEqual(lane, director.flankLane(elsewhere));
}
