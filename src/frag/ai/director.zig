//! The director: runs the bots as one team, and the map itself.
//!
//! It works only from `State`, a copy of the match the game hands over
//! twice a second, so it can think on its own thread (`dispatch.zig`) and
//! take as long as it likes. It keeps one team play going at a time
//! (`plays.zig`): it picks one, says when to go, drops it when it falls
//! apart, and picks the next. Someone who settles in one place gets a
//! pincer.
//!
//! The map is its other tool. Where a map has parts that can change, it
//! drives out whoever holds a place too long, helps its bots where they
//! keep dying, and otherwise stirs the ground now and then. It may ask for
//! any combination; `architect.zig` tries each one out first and refuses
//! what would trap or strand someone.
//!
//! A commander, such as a language model, may pick the next play and the
//! next changes instead. The director still checks and runs it, and picks for
//! itself whenever no order has come.
//!
//! It never cheats: bots keep their aim, reactions and turns to shoot, and
//! plays only aim at enemies a bot has seen. The same states give the same
//! orders. Offline or on a server; ranked maps stay still.

const std = @import("std");
const assert = std.debug.assert;

const drills = @import("drill.zig");
const geom = @import("../../geom/comptime.zig");
const limits = @import("../../limits.zig");
const map_bake = @import("../../geom/bake.zig");
const math = @import("../../core/math.zig");
const pathing = @import("routes.zig");
const pawn = @import("../../game/player.zig");
const plays = @import("plays.zig");
const rng = @import("../../core/rng.zig");
const squads = @import("squad.zig");
const stages = @import("../../sim/stage.zig");
const tactics = @import("tactics.zig");
const vitals = @import("../../sim/health.zig");

const HZ = limits.SIM_HZ;
/// How often the game sends a state, and so how often the director thinks.
pub const THINK_TICKS: u32 = HZ / 2;
/// Thoughts spent in one zone, less those spent elsewhere, before the
/// director acts: 5 s for the squad and 9 s for the map.
const CAMP_PRESSURE: u32 = 10;
const SHIFT_PRESSURE: u32 = 18;
/// Bots dead in one zone since the map last helped them there.
const HELP_DEATHS: u32 = 4;
/// How long the map stays put after a move, and how much longer with no
/// reason to move it. Shorter, and nobody could learn a layout.
const SHIFT_REST_TICKS: u32 = 8 * HZ;
const STIR_TICKS: u32 = 10 * HZ;
/// Other ideas to try when one has been refused before.
const IDEAS_MAX: u32 = 8;
const REFUSED_MAX: u32 = 16;
/// An enemy nobody has seen for this long could be anywhere.
const MEMORY_TICKS: u32 = 8 * HZ;
/// A commander's order is about a moment, so it goes stale.
const ADVICE_TICKS: u32 = 20 * HZ;
/// Two deaths on one side within this time change the fight.
const TURN_TICKS: u32 = 4 * HZ;
const NEVER: u32 = std.math.maxInt(u32);

pub const State = plays.State;

pub const Action = union(enum) {
    play: plays.Orders,
    /// Try out this layout, and move there if it works.
    reshape: geom.Layout,
    /// Everyone walks to `target`, in the leg's lane.
    march: struct { leg: drills.Leg, target: math.Vec3 },
};

/// A commander's order, already checked for names.
pub const Advice = struct {
    plan: plays.Plan,
    changes: [limits.MAX_PART_CHANGES]Change = undefined,
    change_count: u32 = 0,
    made: u32,
};

/// Put one part of the map in one of its states.
pub const Change = struct { part: u32, state: u32 };

const Sighting = struct { at: math.Vec3, tick: u32 };
/// How a play went, for the commander.
const Outcome = struct { plan: plays.Plan, kills: u32, losses: u32 };

pub const Director = struct {
    /// Never written during a match, so any thread may read it. Lanes and
    /// zones are the same wherever the pieces are.
    ground: *const tactics.Ground,
    /// What can change on this map. Empty where it stays still.
    parts: []const map_bake.Part,
    /// Replaces plays and map moves when set.
    drill: ?drills.Drill,
    play: ?plays.Running,
    advice: ?Advice,
    /// The commander's changes to the map, until they are tried out. Kept as
    /// changes, because the map may move between the order and its turn.
    wanted: ?Advice,
    /// How long each person has stayed in each zone.
    pressure: [squads.MAX_FIGHTERS][limits.MAX_MAP_ZONES]u32,
    /// Where each enemy was last seen, while that means anything.
    known: [squads.MAX_FIGHTERS]?Sighting,
    last_contact: u32,
    /// Lanes by how little of the map looks into them, best first.
    sheltered: [limits.MAX_LANES]u32,
    /// Plays called so far. It varies the way in.
    called: u32,
    last_kind: ?plays.Kind,
    shift_after: u32,
    /// The layout bots plan on. Orders are given again when this changes,
    /// because the squad forgets its posts.
    layout: geom.Layout,
    /// The layout asked for last, and the latest ones that did not work.
    tried: geom.Layout,
    refused: [REFUSED_MAX]geom.Layout,
    refusals: u32,
    /// Picks among changes that are equally good.
    random: rng.Rng,
    /// Deaths of bots by zone since the map last helped there.
    wounds: [limits.MAX_MAP_ZONES]u32,

    // How the match is going.
    foe_deaths: u32,
    bot_deaths: u32,
    /// Deaths of bots by zone since the commander was last asked.
    losses: [limits.MAX_MAP_ZONES]u32,
    foes_alive: [squads.MAX_FIGHTERS]bool,
    bots_alive: [squads.MAX_MEMBERS]bool,
    /// The last death on each side, bots first.
    last_death: [2]u32,
    /// Something big happened that the commander has not heard about.
    turned: bool,
    /// Both death counts when the play began.
    before: [2]u32,
    outcome: ?Outcome,

    /// `seed` decides which of several good changes to the map it picks.
    pub fn initInPlace(self: *Director, ground: *const tactics.Ground, parts: []const map_bake.Part, seed: u64) void {
        assert(ground.lane_count > 0);
        assert(ground.map.zones.len <= limits.MAX_MAP_ZONES);
        self.ground = ground;
        assert(parts.len <= limits.MAX_MAP_PARTS);
        self.parts = parts;
        self.drill = null;
        self.play = null;
        self.advice = null;
        self.wanted = null;
        self.pressure = @splat(@splat(0));
        self.known = @splat(null);
        self.last_contact = 0;
        self.called = 0;
        self.last_kind = null;
        self.shift_after = 0;
        self.layout = geom.AS_BUILT;
        self.tried = geom.AS_BUILT;
        self.refused = @splat(geom.AS_BUILT);
        self.refusals = 0;
        self.random = rng.init(seed);
        self.wounds = @splat(0);
        self.foe_deaths = 0;
        self.bot_deaths = 0;
        self.losses = @splat(0);
        self.foes_alive = @splat(false);
        self.bots_alive = @splat(false);
        self.last_death = @splat(NEVER);
        self.turned = false;
        self.before = @splat(0);
        self.outcome = null;
        rankShelter(self);
    }

    /// Take a commander's order. False when it makes no sense, and nothing
    /// changes.
    pub fn advise(self: *Director, advice: Advice, t: u32) bool {
        const lanes = self.ground.lane_count;
        assert(lanes > 0);
        if (advice.plan.place >= lanes or advice.plan.by_lane >= lanes) return false;
        if (advice.made > t or t - advice.made > ADVICE_TICKS) return false;
        assert(advice.change_count <= advice.changes.len);
        for (advice.changes[0..advice.change_count]) |change| {
            if (change.part >= self.parts.len or change.state >= self.parts[change.part].states.len) return false;
        }
        if (advice.change_count > 0) self.wanted = advice;
        self.advice = advice;
        // Coming round by the place itself is not coming round.
        if (self.overlap(advice.plan.by_lane, advice.plan.place)) self.advice.?.plan.by_lane = self.wayRound(advice.plan.place);
        return true;
    }

    /// The lane called `name`, for orders that come in words.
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
        if (self.drill) |*drill| {
            const leg = drill.next(state, self.ground) orelse return null;
            return .{ .march = .{ .leg = leg, .target = floorOf(&self.ground.map.zones[self.ground.lanes[leg.lane]]) } };
        }
        self.countDeaths(state);
        self.remember(state);
        self.feelPressure(state);
        // The play may be under way while its changes still wait.
        if (self.advice) |advice| if (state.tick - advice.made > ADVICE_TICKS) {
            self.advice = null;
        };
        if (self.wanted) |wanted| if (state.tick - wanted.made > ADVICE_TICKS) {
            self.wanted = null;
        };
        const reissue = self.noteLayout(state);
        if (!reissue) if (self.reshape(state)) |layout| return .{ .reshape = layout };
        if (self.play) |*play| {
            if (!play.over(state, self.quiet(state)) and !self.overruled(state)) {
                const next = play.advance(state);
                const followed = play.follow(state, self.nearestSeen(play.target));
                if (!next and !followed and !reissue) return null;
                return .{ .play = play.orders(state, self.ground.lane_count) };
            }
            self.finish(play.plan);
        }
        const plan = self.choose(state) orelse return null;
        return self.call(plan, state);
    }

    /// Whether the commander's order should replace the play under way. A
    /// strike that has begun is seen through: half a team turning round is
    /// worse than either plan.
    fn overruled(self: *const Director, state: *const State) bool {
        const advice = self.advice orelse return false;
        const play = &self.play.?;
        assert(advice.plan.place < self.ground.lane_count);
        const striking = play.step == .go and (play.plan.kind == .push or play.plan.kind == .pincer);
        return !striking and fits(advice.plan, state);
    }

    fn finish(self: *Director, plan: plays.Plan) void {
        assert(self.play != null);
        assert(self.foe_deaths >= self.before[1]);
        self.outcome = .{ .plan = plan, .kills = self.foe_deaths - self.before[1], .losses = self.bot_deaths - self.before[0] };
        self.play = null;
    }

    fn call(self: *Director, plan: plays.Plan, state: *const State) Action {
        assert(self.play == null);
        assert(plan.place < self.ground.lane_count);
        const target = self.targetIn(plan.place, state);
        self.play = .begin(plan, state, target);
        self.before = .{ self.bot_deaths, self.foe_deaths };
        self.last_kind = plan.kind;
        self.called += 1;
        return .{ .play = self.play.?.orders(state, self.ground.lane_count) };
    }

    /// The next play: the commander's if it still makes sense, or else
    /// what the moment asks for.
    fn choose(self: *Director, state: *const State) ?plays.Plan {
        const living = state.living();
        assert(living <= state.bot_count);
        if (living == 0) return null;
        if (self.advice) |advice| if (fits(advice.plan, state)) {
            self.advice = null;
            return advice.plan;
        };
        const anywhere = self.sheltered[self.called % self.ground.lane_count];
        if (living * 2 <= state.bot_count and living < state.bot_count and self.last_kind != .regroup) {
            return .{ .kind = .regroup, .place = anywhere, .by_lane = anywhere };
        }
        const camped = self.campedLane();
        const place = camped orelse self.busiestLane(state) orelse return .{ .kind = .hunt, .place = anywhere, .by_lane = anywhere };
        const together = living < 2 or (camped == null and self.called % 2 == 0);
        return .{ .kind = if (together) .push else .pincer, .place = place, .by_lane = self.wayRound(place) };
    }

    /// Respawning takes seconds, so looking twice a second misses nobody.
    fn countDeaths(self: *Director, state: *const State) void {
        comptime assert(THINK_TICKS < vitals.BOT_RESPAWN_DELAY_TICKS);
        assert(state.bot_count <= self.bots_alive.len);
        for (&state.foes, &self.foes_alive) |*foe, *alive| {
            if (alive.* and foe.here and foe.hp == 0) {
                self.foe_deaths += 1;
                self.markDeath(1, state.tick);
            }
            alive.* = foe.here and foe.hp > 0;
        }
        for (state.bots[0..state.bot_count], self.bots_alive[0..state.bot_count]) |*bot, *alive| {
            if (alive.* and bot.hp == 0) {
                self.bot_deaths += 1;
                self.markDeath(0, state.tick);
                const here = pathing.zonesAt(self.ground.map, bot.position);
                if (here != 0) {
                    self.losses[@ctz(here)] += 1;
                    self.wounds[@ctz(here)] += 1;
                }
            }
            alive.* = bot.hp > 0;
        }
    }

    fn markDeath(self: *Director, side: u32, t: u32) void {
        assert(side < self.last_death.len);
        const last = self.last_death[side];
        if (last != NEVER) assert(last <= t);
        if (last != NEVER and t - last <= TURN_TICKS) self.turned = true;
        self.last_death[side] = t;
    }

    /// Keep what the bots have seen. Nobody tells them who hides where.
    fn remember(self: *Director, state: *const State) void {
        assert(state.tick >= self.last_contact);
        for (&self.known, &state.foes) |*known, *foe| {
            if (!foe.here or foe.hp == 0) {
                known.* = null;
            } else if (foe.seen) {
                assert(foe.position.isFinite());
                known.* = .{ .at = foe.position, .tick = state.tick };
                self.last_contact = state.tick;
            } else if (known.*) |sighting| {
                if (state.tick - sighting.tick > MEMORY_TICKS) known.* = null;
            }
        }
    }

    fn quiet(self: *const Director, state: *const State) u32 {
        assert(state.tick >= self.last_contact);
        return state.tick - self.last_contact;
    }

    /// Note where everyone is. The dead and the gone start over.
    fn feelPressure(self: *Director, state: *const State) void {
        const map = self.ground.map;
        assert(map.zones.len > 0);
        assert(map.zones.len <= limits.MAX_MAP_ZONES);
        for (&self.pressure, &state.foes) |*pressure, *foe| {
            // Bots hold posts because they are told to.
            if (!foe.here or !foe.person or foe.hp == 0) {
                pressure.* = @splat(0);
                continue;
            }
            const here = pathing.zonesAt(map, foe.position);
            for (pressure[0..map.zones.len], 0..) |*value, zone| {
                const inside = here & (@as(u64, 1) << @intCast(zone)) != 0;
                value.* = if (inside) @min(value.* + 1, 2 * SHIFT_PRESSURE) else value.* -| 1;
            }
        }
    }

    const Hold = struct { person: u32, zone: u32, pressure: u32 };

    /// Who has stayed longest in one place, and where.
    fn hottest(self: *const Director) Hold {
        const zones = self.ground.map.zones.len;
        assert(zones > 0);
        var hot: Hold = .{ .person = 0, .zone = 0, .pressure = 0 };
        for (&self.pressure, 0..) |*pressure, person| for (pressure[0..zones], 0..) |value, zone| {
            if (value > hot.pressure) hot = .{ .person = @intCast(person), .zone = @intCast(zone), .pressure = value };
        };
        assert(hot.zone < zones);
        return hot;
    }

    /// The lane someone has settled in. Null for their own end: bots hunt
    /// there one by one, and never gather on a spawn.
    fn campedLane(self: *const Director) ?u32 {
        const hot = self.hottest();
        const ground = self.ground;
        assert(hot.zone < ground.map.zones.len);
        assert(ground.lane_count > 0);
        if (hot.pressure < CAMP_PRESSURE) return null;
        return std.math.cast(u32, std.mem.indexOfScalar(u32, ground.lanes[0..ground.lane_count], hot.zone) orelse return null);
    }

    /// The lane with the most enemies seen in or near it lately.
    fn busiestLane(self: *const Director, state: *const State) ?u32 {
        assert(self.ground.lane_count <= limits.MAX_LANES);
        var counts: [limits.MAX_LANES]u32 = @splat(0);
        for (self.known) |known| {
            const sighting = known orelse continue;
            assert(sighting.tick <= state.tick);
            counts[self.laneNear(sighting.at) orelse continue] += 1;
        }
        const best: u32 = @intCast(std.mem.indexOfMax(u32, &counts));
        return if (counts[best] == 0) null else best;
    }

    /// The lane `position` is in, or the nearest one from the open. Null at
    /// either end of the map.
    fn laneNear(self: *const Director, position: math.Vec3) ?u32 {
        const ground = self.ground;
        assert(ground.lane_count > 0);
        const here = pathing.zonesAt(ground.map, position);
        var best: ?u32 = null;
        var best_distance = std.math.inf(f32);
        for (ground.lanes[0..ground.lane_count], 0..) |zone, lane| {
            if (here & (@as(u64, 1) << @intCast(zone)) != 0) return @intCast(lane);
            const distance = floorOf(&ground.map.zones[zone]).sub(position).length();
            if (distance >= best_distance) continue;
            best_distance = distance;
            best = @intCast(lane);
        }
        assert(best != null);
        return if (here == 0) best else null;
    }

    /// What to aim a play at: the enemy last seen in that lane, or its
    /// middle.
    fn targetIn(self: *const Director, lane: u32, state: *const State) math.Vec3 {
        assert(lane < self.ground.lane_count);
        var newest: ?Sighting = null;
        for (self.known) |known| {
            const sighting = known orelse continue;
            assert(sighting.tick <= state.tick);
            if (self.laneNear(sighting.at) != lane) continue;
            if (newest == null or sighting.tick > newest.?.tick) newest = sighting;
        }
        if (newest) |sighting| return sighting.at;
        return floorOf(&self.ground.map.zones[self.ground.lanes[lane]]);
    }

    /// Where the enemy nearest to `from` was last seen, or `from`.
    fn nearestSeen(self: *const Director, from: math.Vec3) math.Vec3 {
        assert(from.isFinite());
        var best = from;
        var best_distance = std.math.inf(f32);
        for (self.known) |known| {
            const sighting = known orelse continue;
            const distance = sighting.at.sub(from).length();
            assert(std.math.isFinite(distance));
            if (distance >= best_distance) continue;
            // Nobody follows an enemy into their own spawn.
            if (self.laneNear(sighting.at) == null) continue;
            best_distance = distance;
            best = sighting.at;
        }
        return best;
    }

    /// The most sheltered other lane, and not the same one every time.
    fn wayRound(self: *const Director, place: u32) u32 {
        const lanes = self.ground.lane_count;
        assert(lanes > 0);
        assert(place < lanes);
        var ways: u32 = 0;
        for (0..lanes) |lane| ways += @intFromBool(!self.overlap(@intCast(lane), place));
        if (ways == 0) return place; // No other lane leads anywhere else.
        const skip = (self.called / 2) % ways;
        var others: u32 = 0;
        for (self.sheltered[0..lanes]) |lane| {
            if (self.overlap(lane, place)) continue;
            if (others == skip) return lane;
            others += 1;
        }
        unreachable; // `skip` is less than the number of ways.
    }

    /// Whether two lanes share ground, like a tunnel and the block it runs
    /// through. Coming round by such a lane is no surprise.
    fn overlap(self: *const Director, a: u32, b: u32) bool {
        const ground = self.ground;
        assert(a < ground.lane_count);
        assert(b < ground.lane_count);
        const one = &ground.map.zones[ground.lanes[a]];
        const two = &ground.map.zones[ground.lanes[b]];
        const low = one.bounds_min.max(two.bounds_min);
        const high = one.bounds_max.min(two.bounds_max);
        return low.x() < high.x() and low.y() < high.y() and low.z() < high.z();
    }

    /// Take in where the map is now and what was refused. Whether it has
    /// moved since the last state.
    fn noteLayout(self: *Director, state: *const State) bool {
        assert(state.refusals >= self.refusals);
        if (state.refusals > self.refusals) {
            // One layout is tried at a time, so this can only be that one.
            assert(state.refusals == self.refusals + 1);
            self.refused[self.refusals % REFUSED_MAX] = self.tried;
            self.refusals = state.refusals;
        }
        if (std.meta.eql(state.layout, self.layout)) return false;
        self.layout = state.layout;
        self.shift_after = state.tick + stages.MOVE_TICKS + SHIFT_REST_TICKS;
        // Everyone starts over on new ground.
        for (&self.pressure) |*pressure| pressure.* = @splat(0);
        return true;
    }

    /// The layout to try out next, if it is time for one.
    fn reshape(self: *Director, state: *const State) ?geom.Layout {
        if (self.parts.len == 0 or state.busy or state.tick < self.shift_after) return null;
        assert(std.meta.eql(state.layout, self.layout));
        if (self.wanted) |wanted| {
            self.wanted = null;
            var layout = self.layout;
            for (wanted.changes[0..wanted.change_count]) |change| layout[change.part] = @intCast(change.state);
            if (self.fresh(&layout)) return self.attempt(&layout);
        }
        const hot = self.hottest();
        const reason: ?Change = if (hot.pressure >= SHIFT_PRESSURE) self.answerTo(hot.zone, .breaks) else self.aidWounded();
        if (reason == null and state.tick - self.shift_after < STIR_TICKS) return null;
        for (0..IDEAS_MAX) |idea| {
            var layout = self.layout;
            if (reason) |change| layout[change.part] = @intCast(change.state);
            // The last ideas are the simplest: only what there is a reason
            // for, or a single part.
            const simple = idea + 2 >= IDEAS_MAX;
            if (!simple or reason == null) self.stir(&layout, reason);
            if (!simple and reason == null) self.stir(&layout, reason);
            if (self.fresh(&layout)) return self.attempt(&layout);
        }
        return null;
    }

    fn attempt(self: *Director, layout: *const geom.Layout) geom.Layout {
        assert(self.fresh(layout));
        assert(self.parts.len > 0);
        self.tried = layout.*;
        // Not again right away, should the game drop this one.
        self.shift_after += THINK_TICKS;
        return layout.*;
    }

    /// Whether a layout is a change, and has not been refused lately.
    fn fresh(self: *const Director, layout: *const geom.Layout) bool {
        assert(self.parts.len > 0);
        if (std.meta.eql(layout.*, self.layout)) return false;
        const known = @min(self.refusals, REFUSED_MAX);
        assert(known <= self.refused.len);
        for (self.refused[0..known]) |*refused| if (std.meta.eql(refused.*, layout.*)) return false;
        return true;
    }

    /// Put some part other than `reason`'s in another of its states.
    fn stir(self: *Director, layout: *geom.Layout, reason: ?Change) void {
        assert(self.parts.len > 0);
        const part = rng.next_u32_below(&self.random, @intCast(self.parts.len));
        if (reason) |change| if (change.part == part) return;
        const states: u32 = @intCast(self.parts[part].states.len);
        assert(states > 1);
        const step = 1 + rng.next_u32_below(&self.random, states - 1);
        layout[part] = @intCast((self.layout[part] + step) % states);
    }

    /// Cover for the bots where most of them have died, once.
    fn aidWounded(self: *Director) ?Change {
        const zones = self.ground.map.zones.len;
        assert(zones > 0);
        const zone: u32 = @intCast(std.mem.indexOfMax(u32, self.wounds[0..zones]));
        if (self.wounds[zone] < HELP_DEATHS) return null;
        self.wounds[zone] = 0;
        return self.answerTo(zone, .helps);
    }

    /// A state that breaks or helps `zone` and is not in place yet.
    fn answerTo(self: *Director, zone: u32, effect: enum { breaks, helps }) ?Change {
        const name = self.ground.map.zones[zone].name;
        assert(name.len > 0);
        assert(self.parts.len <= limits.MAX_MAP_PARTS);
        var chosen: ?Change = null;
        var seen: u32 = 0;
        for (self.parts, 0..) |*part, part_index| for (part.states, 0..) |*state, state_index| {
            const about = (if (effect == .breaks) state.breaks else state.helps) orelse continue;
            if (!std.mem.eql(u8, about, name) or self.layout[part_index] == state_index) continue;
            seen += 1;
            if (rng.next_u32_below(&self.random, seen) == 0) chosen = .{ .part = @intCast(part_index), .state = @intCast(state_index) };
        };
        return chosen;
    }

    /// The change called `text`, such as `bridge=split`.
    pub fn changeNamed(self: *const Director, text: []const u8) ?Change {
        assert(self.parts.len <= limits.MAX_MAP_PARTS);
        const split = std.mem.indexOfScalar(u8, text, '=') orelse return null;
        assert(split < text.len);
        for (self.parts, 0..) |*part, part_index| {
            if (!std.mem.eql(u8, part.name, text[0..split])) continue;
            for (part.states, 0..) |*state, state_index| {
                if (std.mem.eql(u8, state.name, text[split + 1 ..])) return .{ .part = @intCast(part_index), .state = @intCast(state_index) };
            }
        }
        return null;
    }

    /// Describe the match to a commander. False while there is nothing to
    /// command: every bot is dead, or the result is on screen.
    pub fn describe(self: *Director, state: *const State, writer: *std.Io.Writer) error{WriteFailed}!bool {
        if (!state.live or state.living() == 0) return false;
        try self.describeFight(state, writer);
        if (self.parts.len > 0) try self.describeMap(state, writer);
        self.losses = @splat(0);
        self.turned = false;
        return true;
    }

    /// The score, who is where, where red dies and how its last play went.
    pub fn describeFight(self: *const Director, state: *const State, writer: *std.Io.Writer) error{WriteFailed}!void {
        const zones = self.ground.map.zones;
        assert(zones.len > 0);
        assert(state.bot_count > 0);
        try writer.print("Score: red {d}, blue {d}, first to {d} wins.\nRed bots:", .{ state.score[0], state.score[1], state.score_limit });
        for (state.bots[0..state.bot_count], 0..) |*bot, slot| {
            if (bot.hp == 0) try writer.print(" {d} dead;", .{slot}) else try writer.print(" {d} in {s} at {d}%;", .{ slot, self.placeName(bot.position), percent(bot.hp) });
        }
        try self.describeFoes(state, writer);
        try writer.writeAll("\nRed deaths since your last order:");
        for (zones, self.losses[0..zones.len]) |*zone, count| if (count > 0) try writer.print(" {d} in {s};", .{ count, zone.name });
        if (std.mem.allEqual(u32, self.losses[0..zones.len], 0)) try writer.writeAll(" none.");
        if (self.outcome) |last| try writer.print("\nThe last play was {s} at {s} by {s}: {d} kills, {d} losses.", .{
            @tagName(last.plan.kind), self.laneName(last.plan.place), self.laneName(last.plan.by_lane), last.kills, last.losses,
        });
    }

    /// One lane from close by: its size, who is in it, and the parts of the
    /// map that matter there.
    pub fn describePlace(self: *const Director, state: *const State, lane: u32, writer: *std.Io.Writer) error{WriteFailed}!void {
        assert(lane < self.ground.lane_count);
        const zone_index = self.ground.lanes[lane];
        const zone = &self.ground.map.zones[zone_index];
        const size = zone.bounds_max.sub(zone.bounds_min);
        assert(size.x() > 0);
        try writer.print("{s} is {d:.0} m from west to east and {d:.0} m from south to north.", .{ zone.name, size.x(), size.y() });
        const bit = @as(u64, 1) << @intCast(zone_index);
        var bots: u32 = 0;
        for (state.bots[0..state.bot_count]) |*bot| bots += @intFromBool(bot.hp > 0 and pathing.zonesAt(self.ground.map, bot.position) & bit != 0);
        var foes: u32 = 0;
        for (self.known) |known| if (known) |sighting| {
            foes += @intFromBool(pathing.zonesAt(self.ground.map, sighting.at) & bit != 0);
        };
        try writer.print(" {d} red bots there, {d} blue seen there lately, {d} red deaths there lately.", .{ bots, foes, self.losses[zone_index] });
        for (self.parts, state.layout[0..self.parts.len]) |*part, now| {
            if (concerns(part, zone.name)) try writer.print("\n{s} is {s} ({s}).", .{ part.name, part.states[now].name, part.states[now].note });
        }
    }

    /// Every part as it is now, and what else it could be.
    fn describeMap(self: *const Director, state: *const State, writer: *std.Io.Writer) error{WriteFailed}!void {
        assert(self.parts.len > 0);
        assert(self.parts.len <= state.layout.len);
        try writer.print("\nThe map {s}. Its parts:", .{if (state.busy or state.tick < self.shift_after) "is still settling, so changes wait" else "can change now"});
        for (self.parts, state.layout[0..self.parts.len]) |*part, now| {
            try writer.print("\n{s} is {s} ({s})", .{ part.name, part.states[now].name, part.states[now].note });
            for (part.states, 0..) |*other, index| if (index != now) try writer.print("; could be {s} ({s})", .{ other.name, other.note });
        }
    }

    /// Only what a bot has seen, and who holds on to one place.
    fn describeFoes(self: *const Director, state: *const State, writer: *std.Io.Writer) error{WriteFailed}!void {
        var hidden: u32 = 0;
        var dead: u32 = 0;
        assert(state.foes.len == self.known.len);
        try writer.writeAll("\nBlue:");
        for (&state.foes, self.known) |*foe, known| {
            if (!foe.here) continue;
            if (foe.hp == 0) {
                dead += 1;
            } else if (known) |sighting| {
                try writer.print(" one seen in {s} {d} s ago;", .{ self.placeName(sighting.at), (state.tick - sighting.tick) / HZ });
            } else hidden += 1;
        }
        try writer.print(" {d} not seen; {d} dead.", .{ hidden, dead });
        const hot = self.hottest();
        assert(hot.pressure <= 2 * SHIFT_PRESSURE);
        if (hot.pressure >= CAMP_PRESSURE) try writer.print("\nA blue player has held {s} for {d} s.", .{ self.ground.map.zones[hot.zone].name, hot.pressure * THINK_TICKS / HZ });
    }

    pub fn laneName(self: *const Director, lane: u32) []const u8 {
        assert(lane < self.ground.lane_count);
        const zone = self.ground.lanes[lane];
        assert(zone < self.ground.map.zones.len);
        return self.ground.map.zones[zone].name;
    }

    fn placeName(self: *const Director, position: math.Vec3) []const u8 {
        const zones = self.ground.map.zones;
        assert(zones.len > 0);
        const here = pathing.zonesAt(self.ground.map, position);
        assert(zones.len <= 64);
        return if (here == 0) "the open" else zones[@ctz(here)].name;
    }
};

/// Whether a part of the map changes how the zone `name` plays.
fn concerns(part: *const map_bake.Part, name: []const u8) bool {
    assert(name.len > 0);
    assert(part.states.len > 0);
    if (std.mem.eql(u8, part.name, name)) return true;
    for (part.states) |*state| for ([_]?[]const u8{ state.breaks, state.helps }) |about| {
        if (about) |zone| if (std.mem.eql(u8, zone, name)) return true;
    };
    return false;
}

/// Whether a play can be run by whoever is alive. Attacking with half a
/// team is how to lose the other half.
fn fits(plan: plays.Plan, state: *const State) bool {
    const living = state.living();
    assert(living <= state.bot_count);
    assert(state.bot_count > 0);
    if (living == 0) return false;
    return switch (plan.kind) {
        .regroup, .hold, .hunt => true,
        .push => living == state.bot_count or living * 2 > state.bot_count,
        .pincer => living >= 2 and living * 2 > state.bot_count,
    };
}

/// The middle of a zone, at the height of a player standing in it.
fn floorOf(zone: *const geom.Zone) math.Vec3 {
    const middle = zone.bounds_min.add(zone.bounds_max).scale(0.5);
    assert(middle.isFinite());
    assert(zone.bounds_min.z() <= zone.bounds_max.z());
    return math.Vec3.init(middle.x(), middle.y(), zone.bounds_min.z() + pawn.PLAYER_HEIGHT * 0.5);
}

fn percent(hp: u16) u32 {
    assert(hp <= vitals.MAX_HP);
    comptime assert(vitals.MAX_HP > 0);
    return @as(u32, hp) * 100 / vitals.MAX_HP;
}

fn rankShelter(self: *Director) void {
    const ground = self.ground;
    assert(ground.lane_count > 0);
    var exposure: [limits.MAX_LANES]f32 = @splat(0);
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
        fn before(values: *const [limits.MAX_LANES]f32, a: u32, b: u32) bool {
            return values[a] < values[b];
        }
    }.before);
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;
const TEST_SEED: u64 = 0x5EED_1DEA;
const accel = @import("../../core/bvh.zig");
const architects = @import("architect.zig");
const decal = @import("../../sim/decal_ring.zig");
const input_state = @import("../../game/input_state.zig");
const dispatches = @import("dispatch.zig");
const masons = @import("mason.zig");
const match = @import("../../game/match.zig");
const peers = @import("../../sim/peer_players.zig");
const skyline = @import("../maps/skyline.zig");
const grenade = @import("../../sim/systems/grenade.zig");
const weapons = @import("../../sim/weapons.zig");

/// The shifting Skyline with four bots that cannot shoot, stepped in the
/// order the game uses.
const Rehearsal = struct {
    pool: map_bake.MapPool,
    bvh: accel.Bvh,
    stage: stages.Stage,
    ground: tactics.Ground,
    architect: architects.Architect,
    peer_players: peers.PeerPlayers,
    health: vitals.HealthState,
    player: pawn.Player,
    player_weapon: weapons.Weapon,
    grenades: grenade.Grenades,
    decals: decal.DecalRing,
    match: match.MatchState,
    squad: squads.Squad,
    dispatch: dispatches.Dispatch,
    tick: u32,

    fn init() !*Rehearsal {
        const self = try testing.allocator.create(Rehearsal);
        errdefer testing.allocator.destroy(self);
        const map = try map_bake.bake(&self.pool, &skyline.shifting);
        geom.buildTree(&self.bvh, map);
        self.stage.initInPlace(map, self.pool.vertices[0..map.vertices.len], self.pool.pieces[0..map.pieces.len], &self.bvh);
        self.ground = try tactics.Ground.init(testing.allocator, map, &self.bvh);
        errdefer self.ground.deinit(testing.allocator);
        try self.architect.initInPlace(testing.allocator, &self.ground);
        self.architect.workers = limits.EXPLORE_WORKERS;
        peers.peerPlayersInitInPlace(&self.peer_players);
        vitals.healthInitInPlace(&self.health);
        pawn.initInPlace(&self.player, map.spawns[0], 0);
        weapons.initInPlace(&self.player_weapon);
        self.grenades.initInPlace();
        decal.initInPlace(&self.decals);
        self.match.initInPlace(30, 0);
        for (0..4) |slot| peers.peerActivate(&self.peer_players, @intCast(slot), map.spawns[slot % 2 * 2 + 1], 0);
        self.squad.initInPlace(&.{ .ground = &self.ground, .peer_players = &self.peer_players, .host = &self.player, .host_weapon = &self.player_weapon, .health = &self.health, .grenades = &self.grenades, .first_slot = 0, .count = 4, .teams = null, .enemy_count = 4, .seed = 5 });
        self.dispatch.initInPlace(&.{
            .squad = &self.squad,
            .match = &self.match,
            .ground = &self.ground,
            .stage = &self.stage,
            .architect = &self.architect,
            .parts = skyline.shifting.parts,
            .seed = TEST_SEED,
            .adviser = null,
            .mason = true,
            .drill = null,
        });
        self.tick = 0;
        return self;
    }

    fn deinit(self: *Rehearsal) void {
        self.architect.deinit(testing.allocator);
        self.ground.deinit(testing.allocator);
        testing.allocator.destroy(self);
    }

    fn step(self: *Rehearsal) ?Action {
        // The other threads' half of the work, done here so that a test
        // runs as fast as it can.
        const action = if (self.tick % THINK_TICKS == 0) self.dispatch.exchange(self.tick).action else null;
        if (self.tick % THINK_TICKS == 0) self.dispatch.work();
        if (self.architect.turn.load(.acquire) == .asked) self.architect.work();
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

test "director: a camper on the bridge gets a pincer, then the bridge splits; orders are checked" {
    const show = try Rehearsal.init();
    defer show.deinit();
    show.player.position = math.Vec3.init(2, 7.5, 4.5);
    var pincer: ?plays.Orders = null;
    var struck = false;
    var asked: ?u32 = null;
    for (0..40 * HZ) |_| {
        switch (show.step() orelse continue) {
            .march => return error.TestUnexpectedResult,
            .play => |orders| if (orders.plan.kind == .pincer and std.mem.eql(u8, "bridge", show.dispatch.director.laneName(orders.plan.place))) {
                if (orders.step == .gather and pincer == null) pincer = orders;
                if (orders.step == .go and pincer != null) struck = true;
            },
            .reshape => |layout| if (asked == null) {
                try testing.expectEqual(1, layout[0]);
                asked = show.tick;
            },
        }
        if (struck and show.stage.target[0] == 1 and !show.stage.moving()) break;
    }
    var posts: u32 = 0;
    for (pincer.?.tasks[0..4]) |task| posts += @intFromBool(task.duty == .post);
    try testing.expectEqual(2, posts);
    try testing.expect(pincer.?.plan.by_lane != pincer.?.plan.place);
    try testing.expect(struck);
    try testing.expectEqual(1, show.stage.target[0]);
    // Every bot now plans on that layout, and nobody fell off the roof.
    try testing.expectEqual(show.architect.ground(), show.squad.ground);
    try testing.expectEqual(show.stage.target, show.architect.played);
    // Carried along on the east half, still on the deck.
    try testing.expectApproxEqAbs(@as(f32, 6), show.player.position.x(), 0.05);
    try testing.expect(show.player.position.z() > 4.4);
    for (show.peer_players.players[0..4]) |*bot| try testing.expect(pathing.insideMap(show.ground.map, bot.position));

    try expectIdeas(show);
    try expectCheckedAdvice(show);
    try expectOrderSurvivesMove(show);
    try expectLossesAnswered(show);
    try expectDrillRun(show);
    try expectTools(show);
    try expectThreadAnswers(show);
}

/// With nothing else to go by the map is stirred now and then, never twice
/// into a layout that failed, and never while it is busy.
fn expectIdeas(show: *Rehearsal) !void {
    var director: Director = undefined;
    var state = quietMatch(show, &director);
    var tried: [6]geom.Layout = undefined;
    for (&tried, 0..) |*layout, count| {
        for (0..60) |_| {
            state.tick += THINK_TICKS;
            state.busy = true;
            if (director.think(&state)) |action| try testing.expect(action != .reshape);
            state.tick += THINK_TICKS;
            state.busy = false;
            switch (director.think(&state) orelse continue) {
                .reshape => |found| {
                    layout.* = found;
                    break;
                },
                else => {},
            }
        } else return error.TestUnexpectedResult;
        try testing.expect(!std.meta.eql(layout.*, geom.AS_BUILT));
        for (tried[0..count]) |*earlier| try testing.expect(!std.meta.eql(earlier.*, layout.*));
        state.refusals += 1;
    }
    // Once the map has moved it rests, however long someone camps.
    state.layout = tried[0];
    state.foes[vitals.HOST_INDEX].position = math.Vec3.init(2, 7.5, 4.5);
    const moved = state.tick + THINK_TICKS;
    while (state.tick < moved + stages.MOVE_TICKS + SHIFT_REST_TICKS) {
        state.tick += THINK_TICKS;
        const action = director.think(&state) orelse continue;
        if (action == .reshape) try testing.expect(state.tick >= moved + stages.MOVE_TICKS + SHIFT_REST_TICKS);
    }
}

/// A fresh director over the rehearsal's ground, with nobody in sight.
fn quietMatch(show: *Rehearsal, director: *Director) State {
    director.initInPlace(&show.ground, skyline.shifting.parts, TEST_SEED);
    var state = show.dispatch.state;
    assert(state.bot_count == 4);
    state.tick = 0;
    state.layout = geom.AS_BUILT;
    state.busy = false;
    state.refusals = 0;
    for (&state.foes) |*foe| foe.seen = false;
    // Running about, so that nobody counts as camping.
    state.foes[vitals.HOST_INDEX].position = math.Vec3.init(0, 30, 1);
    for (state.bots[0..4]) |*bot| bot.* = .{ .position = show.ground.map.spawns[1], .hp = vitals.MAX_HP, .ready = false };
    return state;
}

/// Orders that name no lane or come too late are refused. Good ones
/// replace a waiting play but not a strike, may move the map with nobody
/// camping, and wait while the team is too small.
fn expectCheckedAdvice(show: *Rehearsal) !void {
    var director: Director = undefined;
    var state = quietMatch(show, &director);
    const push: plays.Plan = .{ .kind = .push, .place = 1, .by_lane = 2 };
    const split = director.changeNamed("bridge=split").?;
    try testing.expectEqual(Change{ .part = 0, .state = 1 }, split);
    for ([_][]const u8{ "bridge", "bridge=", "bridge=gone", "moon=split", "=split" }) |text| try testing.expectEqual(null, director.changeNamed(text));
    try testing.expect(!director.advise(.{ .plan = .{ .kind = .push, .place = 99, .by_lane = 0 }, .made = 0 }, 0));
    try testing.expect(!director.advise(.{ .plan = push, .made = 0 }, ADVICE_TICKS + 1));
    try testing.expect(!director.advise(.{ .plan = push, .made = 9 }, 8));
    for ([_]Change{ .{ .part = 99, .state = 0 }, .{ .part = 0, .state = 2 } }) |change| {
        try testing.expect(!director.advise(.{ .plan = push, .changes = .{ split, change, split }, .change_count = 2, .made = 0 }, 0));
    }
    try testing.expectEqual(null, director.advice);
    try testing.expectEqual(null, director.wanted);

    // Nobody has been seen, so on its own it searches.
    try testing.expectEqual(.hunt, director.think(&state).?.play.plan.kind);
    const pier = director.changeNamed("pier=up").?;
    try testing.expect(director.advise(.{ .plan = push, .changes = .{ split, pier, split }, .change_count = 2, .made = 0 }, 0));
    state.tick += THINK_TICKS;
    var wanted = geom.AS_BUILT;
    wanted[split.part] = 1;
    wanted[pier.part] = 1;
    try testing.expectEqual(wanted, director.think(&state).?.reshape);
    state.tick += THINK_TICKS;
    try testing.expectEqual(push, director.think(&state).?.play.plan);
    for (state.bots[0..4]) |*bot| bot.ready = true;
    state.tick += HZ;
    try testing.expectEqual(plays.Step.go, director.think(&state).?.play.step);
    // The same place both ways makes no pincer, so the way in changes.
    try testing.expect(director.advise(.{ .plan = .{ .kind = .pincer, .place = 1, .by_lane = 1 }, .made = state.tick }, state.tick));
    try testing.expect(director.advice.?.plan.by_lane != 1);
    state.tick += THINK_TICKS;
    try testing.expectEqual(null, director.think(&state));
    // Half the team falls: first regroup, whatever the order says.
    for (state.bots[0..2]) |*bot| bot.hp = 0;
    state.tick += THINK_TICKS;
    try testing.expectEqual(.regroup, director.think(&state).?.play.plan.kind);
    for (state.bots[0..2]) |*bot| bot.hp = vitals.MAX_HP;
    state.tick += THINK_TICKS;
    try testing.expectEqual(.pincer, director.think(&state).?.play.plan.kind);
}

/// An order that comes while another layout is on its way adds to that one
/// and does not undo it. One that has waited too long is forgotten.
fn expectOrderSurvivesMove(show: *Rehearsal) !void {
    var director: Director = undefined;
    var state = quietMatch(show, &director);
    const push: plays.Plan = .{ .kind = .push, .place = 1, .by_lane = 2 };
    const split = director.changeNamed("bridge=split").?;
    const low = director.changeNamed("plaza=low").?;
    for ([_]bool{ true, false }) |timely| {
        director.initInPlace(&show.ground, skyline.shifting.parts, TEST_SEED);
        state.tick = 0;
        state.layout = geom.AS_BUILT;
        _ = director.think(&state);
        try testing.expect(director.advise(.{ .plan = push, .changes = .{ low, low, low }, .change_count = 1, .made = 0 }, 0));
        state.layout[split.part] = @intCast(split.state);
        var both = state.layout;
        both[low.part] = @intCast(low.state);
        state.busy = true;
        state.tick = if (timely) THINK_TICKS else ADVICE_TICKS;
        _ = director.think(&state);
        state.busy = false;
        state.tick += stages.MOVE_TICKS + SHIFT_REST_TICKS;
        const action = director.think(&state);
        const asked = action != null and action.? == .reshape;
        try testing.expectEqual(timely, asked);
        if (asked) try testing.expectEqual(both, action.?.reshape);
    }
}

/// A commander hears where red dies, how its last play went and where blue
/// was seen, but not where blue hides.
fn expectLossesAnswered(show: *Rehearsal) !void {
    var director: Director = undefined;
    var state = quietMatch(show, &director);
    var text: [limits.MAX_ADVISER_QUESTION_BYTES]u8 = undefined;
    _ = director.think(&state);
    for (state.bots[0..2]) |*bot| {
        bot.position = math.Vec3.init(2, 7.5, 4.5);
        bot.hp = 0;
    }
    state.tick += THINK_TICKS;
    try testing.expectEqual(.regroup, director.think(&state).?.play.plan.kind);
    try testing.expect(director.turned);
    var writer: std.Io.Writer = .fixed(&text);
    try testing.expect(try director.describe(&state, &writer));
    try testing.expect(std.mem.indexOf(u8, writer.buffered(), "2 in bridge") != null);
    try testing.expect(std.mem.indexOf(u8, writer.buffered(), "0 kills, 2 losses") != null);
    try testing.expect(std.mem.indexOf(u8, writer.buffered(), "1 not seen") != null);
    try testing.expect(!director.turned);

    state.foes[vitals.HOST_INDEX].position = math.Vec3.init(2, 7.5, 4.5);
    state.foes[vitals.HOST_INDEX].seen = true;
    state.tick += THINK_TICKS;
    _ = director.think(&state);
    writer = .fixed(&text);
    try testing.expect(try director.describe(&state, &writer));
    try testing.expect(std.mem.indexOf(u8, writer.buffered(), "one seen in bridge 0 s ago") != null);
    state.live = false;
    try testing.expect(!try director.describe(&state, &writer));
}

/// Every bot really walks the ordered path, in order, and shoots at nobody
/// on the way, though the player stands in the middle of it.
fn expectDrillRun(show: *Rehearsal) !void {
    // Nothing moves during a drill, so it always runs on the map as built.
    show.stage.jump(&geom.AS_BUILT);
    show.architect.reset();
    const ground = show.architect.ground();
    show.squad.moveTo(ground);
    const director = &show.dispatch.director;
    assert(show.squad.ground == ground);
    try testing.expectError(error.UnknownPlace, drills.Drill.parse("bridge,moon", ground));
    const names = [_][]const u8{ "bridge", "tunnel", "underpass" };
    director.initInPlace(&show.ground, &.{}, TEST_SEED);
    director.drill = try .parse("bridge, tunnel,underpass", ground);
    show.squad.peaceful = true;
    defer show.squad.peaceful = false;
    defer director.initInPlace(&show.ground, skyline.shifting.parts, TEST_SEED);
    var legs: u32 = 0;
    for (0..90 * HZ) |_| {
        const action = show.step();
        for (show.squad.members[0..4]) |*member| try testing.expectEqual(null, member.mind.seen_since);
        // The first beat may still carry out an order from before.
        const march = switch (action orelse continue) {
            .march => |march| march,
            else => continue,
        };
        try testing.expectEqualStrings(names[legs % names.len], director.laneName(march.leg.lane));
        if (march.leg.done) |report| for (report.ticks[0..4]) |ticks| try testing.expect(ticks != null);
        legs += 1;
        if (legs == 5) break;
    }
    try testing.expectEqual(5, legs);
    // The next check hands over a state, which happens only on a beat.
    while (show.tick % THINK_TICKS != 0) _ = show.step();
}

/// Use one tool and play on until the game has answered.
fn useTool(show: *Rehearsal, call: masons.Call) !void {
    const dispatch = &show.dispatch;
    const mason = &dispatch.mason;
    for (0..60 * HZ) |_| {
        if (mason.listening(&dispatch.director, &dispatch.state, &dispatch.site)) break;
        _ = show.step();
    } else return error.TestUnexpectedResult;
    mason.hear(&call, &dispatch.director, &dispatch.state, &dispatch.site);
    for (0..60 * HZ) |_| {
        if (mason.job == null) return;
        _ = show.step();
    }
    return error.TestUnexpectedResult;
}

fn expectAnswer(show: *Rehearsal, words: []const u8) !void {
    const messages = show.dispatch.mason.messages();
    const last = std.mem.lastIndexOf(u8, messages, "\"role\":\"tool\"").?;
    try testing.expect(std.mem.indexOf(u8, messages[last..], words) != null);
}

/// A model can neither skip the check nor build what it no longer holds,
/// and a person's wish goes before its own. What it commits stands.
fn expectTools(show: *Rehearsal) !void {
    const dispatch = &show.dispatch;
    const mason = &dispatch.mason;
    // A map that only the mason changes.
    dispatch.director.initInPlace(&show.ground, &.{}, TEST_SEED);
    defer dispatch.director.initInPlace(&show.ground, skyline.shifting.parts, TEST_SEED);
    const before = show.stage.target;

    try useTool(show, .commit);
    try expectAnswer(show, "only a proposal that passed");
    // Talk instead of a tool is forgiven once.
    mason.hearWords("I will build a wall.", show.tick);
    try testing.expect(mason.open);
    try testing.expect(std.mem.endsWith(u8, mason.messages(), "'leave it'.\"}"));
    try useTool(show, .check);
    try expectAnswer(show, "propose something first");
    const plaza: u32 = for (mason.names[0..mason.place_count], 0..) |name, index| {
        if (std.mem.eql(u8, name, "plaza")) break @intCast(index);
    } else return error.TestUnexpectedResult;
    for (mason.names[0..mason.place_count]) |name| try testing.expect(!std.mem.eql(u8, name, "bridge"));
    try useTool(show, .{ .look = plaza });
    try expectAnswer(show, "Added pieces here: none.");
    for (0..4) |_| {
        try useTool(show, .{ .propose = .{ .what = .cover, .place = plaza, .side = .west, .facing = .east } });
        try expectAnswer(show, "There is room");
        try useTool(show, .commit);
        try expectAnswer(show, "only a proposal that passed");
        try useTool(show, .check);
        if (mason.sound) break;
    }
    try testing.expect(mason.sound);
    try testing.expectEqual(before, show.stage.target);

    // Someone else gets the architect, so the trial is worth nothing now.
    try testing.expect(dispatch.free());
    try testing.expectEqual(.slots, dispatch.request(&.{ .remove = 0 }, show.tick));
    try useTool(show, .commit);
    try expectAnswer(show, "check it again");
    try testing.expectEqual(before, show.stage.target);
    try useTool(show, .check);
    try testing.expect(mason.sound);
    try useTool(show, .commit);
    try testing.expect(!mason.open);
    try testing.expectEqual(1, show.stage.target[limits.MAX_MAP_PARTS]);
    const piece = dispatch.yard.standing[0].?;
    try testing.expect(piece.middle.x() < -3 and piece.middle.x() > -10.1);
    while (show.stage.moving()) _ = show.step();
    const top = 6 - accel.traceRay(&show.bvh, math.Ray.init(piece.middle.add(math.Vec3.init(0, 0, 6)), math.Vec3.z_axis.neg()), 9).t;
    try testing.expectApproxEqAbs(@as(f32, 1.1), top, 1e-3);
    try expectRemoval(show, plaza);
}

/// A piece goes the same way it came, but not once the model has dawdled.
fn expectRemoval(show: *Rehearsal, plaza: u32) !void {
    const dispatch = &show.dispatch;
    const mason = &dispatch.mason;
    assert(dispatch.yard.standing[0] != null);
    assert(!mason.open);
    try useTool(show, .{ .propose = .{ .what = .remove, .place = plaza, .side = .east, .facing = .east } });
    try expectAnswer(show, "no added piece");
    try useTool(show, .{ .propose = .{ .what = .remove, .place = plaza, .side = .west, .facing = .east } });
    try useTool(show, .check);
    try testing.expect(mason.sound);
    for (0..16 * HZ) |_| _ = show.step();
    try testing.expect(show.architect.idle());
    try useTool(show, .commit);
    try expectAnswer(show, "check it again");
    try useTool(show, .check);
    try useTool(show, .commit);
    try testing.expectEqual(0, show.stage.target[limits.MAX_MAP_PARTS]);
    try testing.expectEqual(null, dispatch.yard.standing[0]);
    try useTool(show, .check);
    mason.hearWords("Leave it.", show.tick);
    try testing.expect(!mason.open);
    try useTool(show, .check);
    mason.hearWords("I will build a wall.", show.tick);
    mason.hearWords("I will build a wall.", show.tick);
    try testing.expect(!mason.open);
    while (show.stage.moving() or show.tick % THINK_TICKS != 0) _ = show.step();
}

/// A thread takes the state and hands the turn back. Until it does, the
/// game carries on without orders.
fn expectThreadAnswers(show: *Rehearsal) !void {
    const dispatch = &show.dispatch;
    assert(dispatch.thread == null);
    _ = dispatch.exchange(show.tick);
    try testing.expectEqual(null, dispatch.exchange(show.tick + THINK_TICKS).action);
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
