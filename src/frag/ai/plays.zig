//! Team plays: what makes four bots a team instead of four attackers.
//!
//! A play is one plan for everyone. First they gather: each goes to its
//! post and waits. Once all are there, or time runs out, they go at the
//! same moment. Whoever dies waits at home for the next play instead of
//! running back in alone.
//!
//! Who picks the play does not matter here: the built-in director, a
//! language model or, one day, a small decision model all pick from the
//! same short list. This file only says who does what, and when a step is
//! over. It works on a copy of the match and touches nothing in the game.

const std = @import("std");
const assert = std.debug.assert;

const geom = @import("../../geom/comptime.zig");
const limits = @import("../../limits.zig");
const math = @import("../../core/math.zig");
const squads = @import("squad.zig");
const vitals = @import("../../sim/health.zig");

const HZ = limits.SIM_HZ;
/// Waiting longer than this for a late bot gives the plan away.
const GATHER_TICKS: u32 = 7 * HZ;
const REGROUP_TICKS: u32 = 6 * HZ;
/// How long a play runs once everyone goes.
const STRIKE_TICKS: u32 = 11 * HZ;
const PATIENT_TICKS: u32 = 14 * HZ;
/// A strike that finds nobody ends this early.
const EMPTY_TICKS: u32 = 5 * HZ;
/// A bot this low while the team gathers is in a fight, and needs the others.
const PRESSED_HP: u16 = vitals.MAX_HP / 2;
/// A strike follows an enemy who moved this far, but not every moment.
const FOLLOW_M: f32 = 4;
const FOLLOW_TICKS: u32 = 3 * HZ / 2;
/// Orders outlive the longest step a little, so that bots go back to their
/// own ideas if the director ever stops.
pub const ORDER_TICKS: u32 = PATIENT_TICKS + 2 * HZ;

pub const Kind = enum {
    /// Everyone falls back home and waits for the dead.
    regroup,
    /// All go through one lane together.
    push,
    /// Half keep the enemy's heads down, half come round another way.
    pincer,
    /// Spread out over posts that look at the same place.
    hold,
    /// One bot per lane, to find someone nobody has seen.
    hunt,
};

/// Both are indexes into `tactics.Ground.lanes`. The enemy's own end is no
/// lane, so no play can camp their spawn.
pub const Plan = struct {
    kind: Kind,
    place: u32,
    by_lane: u32,
};

pub const Fighter = struct {
    position: math.Vec3,
    /// 0 while dead.
    hp: u16,
    /// Whether anyone holds this number.
    here: bool,
    /// Not a bot.
    person: bool,
    /// Whether a bot of the director's has them in view.
    seen: bool,
};

pub const Bot = struct {
    position: math.Vec3,
    hp: u16,
    /// Has reached the post it was sent to.
    ready: bool,
};

/// The match at one moment, copied so that nothing in it moves while the
/// director reads it.
pub const State = struct {
    tick: u32,
    /// Everyone the bots fight, numbered like the health table.
    foes: [squads.MAX_FIGHTERS]Fighter,
    bots: [squads.MAX_MEMBERS]Bot,
    /// Only the bots the director leads.
    bot_count: u32,
    /// Kills of the bots, kills of the others, and how many win.
    score: [2]u32,
    score_limit: u32,
    /// False while the result is on screen.
    live: bool,
    /// The state of each part of the map, or where it is heading.
    layout: geom.Layout,
    /// The map moves, or its next layout is still being tried out.
    busy: bool,
    /// Layouts that failed the trial so far.
    refusals: u32,

    pub fn living(self: *const State) u32 {
        assert(self.bot_count <= self.bots.len);
        var count: u32 = 0;
        for (self.bots[0..self.bot_count]) |*bot| count += @intFromBool(bot.hp > 0);
        assert(count <= self.bot_count);
        return count;
    }
};

pub const Duty = enum {
    /// Wait at the bots' own end.
    home,
    /// Wait at the near end of the lane, with the others.
    gather,
    /// Take a post with a clear shot at the place.
    post,
    /// Run at the place.
    strike,
    /// Go through the lane and look for someone.
    roam,
    /// Walk to the place and wait there. Only for drills.
    march,
};

pub const Task = struct { duty: Duty, lane: u32 };

/// One step of a play. The squad works out where exactly to stand, on the
/// map as it is when the orders arrive.
pub const Orders = struct {
    plan: Plan,
    step: Step,
    tasks: [squads.MAX_MEMBERS]Task,
    count: u32,
    /// The middle of the place, or whoever was last seen there.
    target: math.Vec3,
};

pub const Step = enum { gather, go };

pub const Running = struct {
    plan: Plan,
    step: Step,
    step_began: u32,
    /// Alive when it was called. The rest wait at home.
    starters: [squads.MAX_MEMBERS]bool,
    /// Order among the starters, nearest to the place first. Fixed at the
    /// start, so that nobody changes roles halfway.
    ranks: [squads.MAX_MEMBERS]u32,
    /// Where the last orders pointed, and when they were given.
    target: math.Vec3,
    aimed: u32,

    pub fn begin(plan: Plan, state: *const State, target: math.Vec3) Running {
        assert(state.living() > 0);
        assert(target.isFinite());
        var self: Running = .{
            .plan = plan,
            .step = if (plan.kind == .push or plan.kind == .pincer) .gather else .go,
            .step_began = state.tick,
            .starters = @splat(false),
            .ranks = @splat(0),
            .target = target,
            .aimed = state.tick,
        };
        for (state.bots[0..state.bot_count], self.starters[0..state.bot_count]) |*bot, *starter| starter.* = bot.hp > 0;
        for (self.ranks[0..state.bot_count], 0..) |*rank, slot| {
            if (self.starters[slot]) rank.* = rankOf(&self, @intCast(slot), state, target);
        }
        return self;
    }

    /// Half the bots that started are gone, so the rest would only follow
    /// them.
    pub fn broken(self: *const Running, state: *const State) bool {
        assert(state.bot_count <= self.starters.len);
        var started: u32 = 0;
        var left: u32 = 0;
        for (self.starters[0..state.bot_count], state.bots[0..state.bot_count]) |starter, *bot| {
            started += @intFromBool(starter);
            left += @intFromBool(starter and bot.hp > 0);
        }
        assert(started > 0);
        return left * 2 <= started and left < started;
    }

    /// Whether every living starter stands where it was sent.
    fn assembled(self: *const Running, state: *const State) bool {
        assert(state.bot_count <= self.starters.len);
        assert(state.bot_count > 0);
        for (self.starters[0..state.bot_count], state.bots[0..state.bot_count]) |starter, *bot| {
            if (starter and bot.hp > 0 and !bot.ready) return false;
        }
        return true;
    }

    /// Whether someone is already in trouble. Waiting for the last bot would
    /// leave this one to fight alone.
    fn pressed(self: *const Running, state: *const State) bool {
        assert(state.bot_count <= self.starters.len);
        comptime assert(PRESSED_HP > 0);
        for (self.starters[0..state.bot_count], state.bots[0..state.bot_count]) |starter, *bot| {
            if (starter and bot.hp > 0 and bot.hp <= PRESSED_HP) return true;
        }
        return false;
    }

    /// Whether to point a strike at `target`, where the enemy is now.
    pub fn follow(self: *Running, state: *const State, target: math.Vec3) bool {
        assert(state.tick >= self.aimed);
        assert(target.isFinite());
        if (self.step != .go or (self.plan.kind != .push and self.plan.kind != .pincer)) return false;
        if (state.tick - self.aimed < FOLLOW_TICKS or target.sub(self.target).length() < FOLLOW_M) return false;
        self.target = target;
        self.aimed = state.tick;
        return true;
    }

    /// Move on to the next step when it is time. True when there are new
    /// orders to give.
    pub fn advance(self: *Running, state: *const State) bool {
        assert(state.tick >= self.step_began);
        if (self.step == .go) return false;
        assert(self.plan.kind == .push or self.plan.kind == .pincer);
        if (self.join(state)) return true;
        // A beat at least, so that the bots have heard the orders.
        const waited = state.tick - self.step_began;
        if (waited < HZ or (waited < GATHER_TICKS and !self.assembled(state) and !self.pressed(state))) return false;
        self.step = .go;
        self.step_began = state.tick;
        return true;
    }

    /// While the others still gather, whoever comes back to life goes there
    /// too. Whether anyone did.
    fn join(self: *Running, state: *const State) bool {
        assert(self.step == .gather);
        assert(state.bot_count <= self.starters.len);
        var joined = false;
        for (state.bots[0..state.bot_count], self.starters[0..state.bot_count], 0..) |*bot, *starter, slot| {
            if (starter.* or bot.hp == 0) continue;
            // The last rank: it has the longest way to go.
            self.ranks[slot] = self.countStarters(state);
            starter.* = true;
            joined = true;
        }
        return joined;
    }

    /// Whether the play has run its course. `quiet_ticks` is how long
    /// nobody has seen an enemy.
    pub fn over(self: *const Running, state: *const State, quiet_ticks: u32) bool {
        assert(state.tick >= self.step_began);
        const spent = state.tick - self.step_began;
        switch (self.plan.kind) {
            .regroup => {
                const everyone = state.living() == state.bot_count and spent >= HZ and self.assembled(state);
                return everyone or spent >= REGROUP_TICKS;
            },
            .push, .pincer => {
                if (self.broken(state)) return true;
                if (self.step == .gather) return false;
                return spent >= STRIKE_TICKS or (spent >= EMPTY_TICKS and quiet_ticks >= EMPTY_TICKS / 2);
            },
            .hold => return self.broken(state) or spent >= PATIENT_TICKS,
            // Finding someone is what it was for.
            .hunt => return self.broken(state) or spent >= PATIENT_TICKS or (spent >= HZ and quiet_ticks == 0),
        }
    }

    /// Who does what in this step. The bots nearest to the place keep it
    /// busy, and the others have the time to go round.
    pub fn orders(self: *const Running, state: *const State, lane_count: u32) Orders {
        assert(lane_count > 0);
        assert(self.target.isFinite());
        var result: Orders = .{ .plan = self.plan, .step = self.step, .tasks = undefined, .count = state.bot_count, .target = self.target };
        const starters = self.countStarters(state);
        for (result.tasks[0..state.bot_count], 0..) |*task, index| {
            const slot: u32 = @intCast(index);
            if (!self.starters[slot]) {
                task.* = .{ .duty = .home, .lane = self.plan.by_lane };
                continue;
            }
            const rank = self.ranks[slot];
            assert(rank < starters);
            const forward: Task = .{ .duty = if (self.step == .gather) .gather else .strike, .lane = self.plan.by_lane };
            const post: Task = .{ .duty = .post, .lane = self.plan.place };
            task.* = switch (self.plan.kind) {
                .regroup => .{ .duty = .home, .lane = self.plan.by_lane },
                .push => forward,
                .pincer => if (rank < starters / 2) post else forward,
                .hold => post,
                .hunt => .{ .duty = .roam, .lane = (self.plan.by_lane + rank) % lane_count },
            };
        }
        return result;
    }

    fn countStarters(self: *const Running, state: *const State) u32 {
        assert(state.bot_count <= self.starters.len);
        var count: u32 = 0;
        for (self.starters[0..state.bot_count]) |starter| count += @intFromBool(starter);
        assert(count > 0);
        return count;
    }

    /// How many starters are nearer to `target`.
    fn rankOf(self: *const Running, slot: u32, state: *const State, target: math.Vec3) u32 {
        assert(slot < state.bot_count);
        assert(self.starters[slot]);
        const mine = state.bots[slot].position.sub(target).lengthSquared();
        var rank: u32 = 0;
        for (self.starters[0..state.bot_count], state.bots[0..state.bot_count], 0..) |starter, *bot, other| {
            if (!starter or other == slot) continue;
            const theirs = bot.position.sub(target).lengthSquared();
            rank += @intFromBool(theirs < mine or (theirs == mine and other < slot));
        }
        return rank;
    }
};

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

fn lineUp(count: u32) State {
    var state: State = .{
        .tick = 0,
        .foes = @splat(.{ .position = math.Vec3.zero, .hp = 0, .here = false, .person = false, .seen = false }),
        .bots = undefined,
        .bot_count = count,
        .score = .{ 0, 0 },
        .score_limit = 30,
        .live = true,
        .layout = geom.AS_BUILT,
        .busy = false,
        .refusals = 0,
    };
    for (state.bots[0..count], 0..) |*bot, index| bot.* = .{ .position = math.Vec3.init(20 + @as(f32, @floatFromInt(index)), 0, 1), .hp = 1, .ready = false };
    return state;
}

test "plays: a pincer waits for its last bot, then all go at once, and whoever died stays home" {
    var state = lineUp(4);
    for (state.bots[0..4]) |*bot| bot.hp = vitals.MAX_HP;
    state.bots[2].hp = 0;
    const target = math.Vec3.zero;
    var play: Running = .begin(.{ .kind = .pincer, .place = 1, .by_lane = 2 }, &state, target);
    const first = play.orders(&state, 4);
    // Of three starters the nearest one shoots and two come round.
    try testing.expectEqual(Task{ .duty = .post, .lane = 1 }, first.tasks[0]);
    try testing.expectEqual(Task{ .duty = .gather, .lane = 2 }, first.tasks[1]);
    try testing.expectEqual(Duty.home, first.tasks[2].duty);
    try testing.expectEqual(Task{ .duty = .gather, .lane = 2 }, first.tasks[3]);

    state.tick = 2 * HZ;
    state.bots[0].ready = true;
    state.bots[1].ready = true;
    try testing.expect(!play.advance(&state));
    state.bots[3].ready = true;
    try testing.expect(play.advance(&state));
    try testing.expect(!play.advance(&state));
    state.bots[2].hp = vitals.MAX_HP; // Back, but too late to catch up.
    // Now the nearest of all, and still coming round.
    state.bots[3].position = target;
    const second = play.orders(&state, 4);
    try testing.expectEqual(Duty.strike, second.tasks[1].duty);
    try testing.expectEqual(Duty.strike, second.tasks[3].duty);
    try testing.expectEqual(Duty.home, second.tasks[2].duty);
}

test "plays: whoever comes back joins the gathering, and a bot in trouble sets everyone off" {
    var state = lineUp(4);
    for (state.bots[0..4]) |*bot| bot.hp = vitals.MAX_HP;
    state.bots[0].hp = 0;
    var play: Running = .begin(.{ .kind = .push, .place = 1, .by_lane = 2 }, &state, math.Vec3.zero);
    state.tick = HZ;
    try testing.expect(!play.advance(&state));
    state.bots[0].hp = vitals.MAX_HP;
    try testing.expect(play.advance(&state));
    try testing.expectEqual(Step.gather, play.step);
    try testing.expectEqual(Duty.gather, play.orders(&state, 4).tasks[0].duty);
    state.bots[3].hp = PRESSED_HP + 1;
    try testing.expect(!play.advance(&state));
    state.bots[3].hp = PRESSED_HP;
    try testing.expect(play.advance(&state));
    try testing.expectEqual(Step.go, play.step);
    // The strike follows an enemy who runs, not one who sidesteps.
    state.tick += FOLLOW_TICKS;
    try testing.expect(!play.follow(&state, math.Vec3.init(FOLLOW_M - 0.1, 0, 0)));
    try testing.expect(play.follow(&state, math.Vec3.init(FOLLOW_M, 0, 0)));
    try testing.expectEqual(math.Vec3.init(FOLLOW_M, 0, 0), play.orders(&state, 4).target);
    try testing.expect(!play.follow(&state, math.Vec3.zero));
}

test "plays: a late bot is not waited for forever, and a team that lost half stops" {
    var state = lineUp(4);
    for (state.bots[0..4]) |*bot| bot.hp = vitals.MAX_HP;
    var play: Running = .begin(.{ .kind = .push, .place = 0, .by_lane = 1 }, &state, math.Vec3.zero);
    state.tick = GATHER_TICKS - 1;
    try testing.expect(!play.advance(&state));
    state.tick = GATHER_TICKS;
    try testing.expect(play.advance(&state));
    state.bots[0].hp = 0;
    try testing.expect(!play.over(&state, 0));
    state.bots[1].hp = 0;
    try testing.expect(play.over(&state, 0));
    // A bot on its own is not broken by being few.
    var alone = lineUp(1);
    play = .begin(.{ .kind = .push, .place = 0, .by_lane = 1 }, &alone, math.Vec3.zero);
    try testing.expect(!play.broken(&alone));
    alone.bots[0].hp = 0;
    try testing.expect(play.broken(&alone));
}
