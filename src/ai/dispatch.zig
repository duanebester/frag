//! Runs the director on a thread of its own.
//!
//! It belongs to whoever decides the match: a server, or an offline game. A
//! client only ever sees what the bots do.
//!
//! Twice a second the game calls `exchange`: it carries out the orders made
//! from the last state and hands over a new one. The director then has the
//! whole half second to think. If it needs longer the game plays on and
//! asks again at the next beat, so no frame ever waits for it.
//!
//! Orders always land on a beat, never the moment they are ready. The same
//! match therefore gets them on the same ticks every time, as long as the
//! director keeps up and no language model is involved.

const std = @import("std");
const assert = std.debug.assert;

const advisers = @import("adviser.zig");
const directors = @import("director.zig");
const drills = @import("drill.zig");
const map_bake = @import("../geom/bake.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const match = @import("../game/match.zig");
const plays = @import("plays.zig");
const squads = @import("squad.zig");
const stages = @import("../sim/stage.zig");
const tactics = @import("tactics.zig");

pub const nap = advisers.nap;
/// How often the thread looks for a new state, in milliseconds.
const POLL_MS: u32 = 10;
/// Orders older than this describe a fight that has moved on.
const STALE_TICKS: u32 = 2 * limits.SIM_HZ;
/// Between two questions to the commander, and the least of it after a run
/// of deaths.
const QUESTION_TICKS: u32 = 15 * limits.SIM_HZ;
const URGENT_TICKS: u32 = 6 * limits.SIM_HZ;

/// Who may touch `state` and `orders`.
const Turn = enum(u8) { game, director };

const Orders = struct {
    action: ?directors.Action,
    /// Tick of the state they answer.
    made: u32,
};

/// Heap-allocate it: the thread keeps a pointer.
pub const Dispatch = struct {
    turn: std.atomic.Value(Turn),
    state: directors.State,
    orders: Orders,

    // The thread's.
    director: directors.Director,
    adviser: ?*advisers.Adviser,
    /// Tick of the last question, or null before the first.
    asked: ?u32,
    stopping: std.atomic.Value(bool),
    thread: ?std.Thread,

    // The game's.
    squad: *squads.Squad,
    match: *const match.MatchState,
    /// Null on a map that stays still.
    stage: ?*stages.Stage,
    /// What bots know with the pieces at rest, and slid out.
    grounds: [2]*const tactics.Ground,
    /// Beats that found the director still thinking.
    late: u32,

    pub const Options = struct {
        squad: *squads.Squad,
        match: *const match.MatchState,
        stage: ?*stages.Stage,
        grounds: [2]*const tactics.Ground,
        /// Null without a stage.
        shift: ?map_bake.Shift,
        adviser: ?*advisers.Adviser,
        /// A path to walk instead of fighting.
        drill: ?drills.Drill,
    };

    pub fn initInPlace(self: *Dispatch, options: *const Options) void {
        assert(options.squad.enemy_count > 0);
        assert(options.grounds[0].lane_count == options.grounds[1].lane_count);
        assert((options.stage == null) == (options.shift == null));
        self.turn = .init(.game);
        self.orders = .{ .action = null, .made = 0 };
        self.director.initInPlace(options.grounds[0], options.shift);
        self.director.drill = options.drill;
        options.squad.peaceful = options.drill != null;
        self.adviser = options.adviser;
        self.asked = null;
        self.stopping = .init(false);
        self.thread = null;
        self.squad = options.squad;
        self.match = options.match;
        self.stage = options.stage;
        self.grounds = options.grounds;
        self.late = 0;
        self.state = self.observe(0);
    }

    pub fn start(self: *Dispatch) !void {
        assert(self.thread == null);
        assert(!self.stopping.raw);
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    pub fn stop(self: *Dispatch) void {
        assert(!self.stopping.raw);
        self.stopping.store(true, .release);
        self.thread.?.join();
        self.thread = null;
        assert(self.stopping.raw);
    }

    /// The game's side, every `THINK_TICKS`, between two ticks. Returns
    /// what was carried out.
    pub fn exchange(self: *Dispatch, t: u32) ?directors.Action {
        assert(t % directors.THINK_TICKS == 0);
        assert(self.squad.count > 0);
        self.briefSquad();
        if (self.turn.load(.acquire) != .game) {
            self.late += 1;
            return null;
        }
        const orders = self.orders;
        assert(orders.made <= t);
        const done = if (t - orders.made <= STALE_TICKS) self.carryOut(orders.action, t) else null;
        self.state = self.observe(t);
        self.turn.store(.director, .release);
        return done;
    }

    /// While the pieces slide, only what holds at the far end is safe for
    /// the bots to plan on.
    fn briefSquad(self: *Dispatch) void {
        const stage = self.stage orelse return;
        assert(self.squad.ground == self.grounds[0] or self.squad.ground == self.grounds[1]);
        assert(self.grounds[0] != self.grounds[1]);
        self.squad.moveTo(self.grounds[@intFromBool(stage.out or stage.moving())]);
    }

    fn carryOut(self: *Dispatch, action: ?directors.Action, t: u32) ?directors.Action {
        const squad = self.squad;
        assert(squad.count > 0);
        switch (action orelse return null) {
            .shift => |move| {
                const stage = self.stage.?;
                if (stage.moving() or stage.out == move.out) return null;
                stage.send(move.out);
                self.briefSquad();
                assert(stage.moving());
            },
            .play => |*orders| self.assignAll(orders, t),
            .march => |march| for (0..squad.enemy_count) |index| {
                _ = squad.assign(@intCast(index), .{ .duty = .march, .lane = march.leg.lane }, march.target, &.{}, t + plays.ORDER_TICKS);
            },
        }
        return action;
    }

    /// Give every bot its part. Each hears where the others stand, so that
    /// posts are spread out.
    fn assignAll(self: *Dispatch, orders: *const plays.Orders, t: u32) void {
        const squad = self.squad;
        assert(orders.count <= squad.enemy_count);
        assert(orders.count > 0);
        var taken: [squads.MAX_MEMBERS]math.Vec3 = undefined;
        var count: u32 = 0;
        for (orders.tasks[0..orders.count], 0..) |task, index| {
            const spot = squad.assign(@intCast(index), task, orders.target, taken[0..count], t + plays.ORDER_TICKS) orelse continue;
            if (task.duty != .post) continue;
            taken[count] = spot;
            count += 1;
        }
    }

    fn observe(self: *const Dispatch, t: u32) directors.State {
        const squad = self.squad;
        assert(squad.count <= squads.MAX_MEMBERS);
        var state: directors.State = .{
            .tick = t,
            .foes = @splat(.{ .position = math.Vec3.zero, .hp = 0, .here = false, .person = false, .seen = false }),
            .bots = undefined,
            .bot_count = squad.enemy_count,
            .score = .{ 0, 0 },
            .score_limit = self.match.frag_limit,
            .live = self.match.phase == .live,
            .out = if (self.stage) |stage| stage.out else false,
            .moving = if (self.stage) |stage| stage.moving() else false,
        };
        for (&state.foes, self.match.frags, 0..) |*foe, frags, index| {
            const who: u32 = @intCast(index);
            const ours = who >= squad.first_slot and who < squad.first_slot + squad.enemy_count;
            state.score[@intFromBool(!ours)] += frags;
            if (ours) continue;
            const player = squad.fighter(who) orelse continue;
            foe.* = .{ .position = player.position, .hp = squad.health.hp[index], .here = true, .person = squad.person(who) != null, .seen = squad.spotted(who) };
        }
        for (state.bots[0..squad.enemy_count], 0..) |*bot, index| {
            const slot: u32 = @intCast(index);
            bot.* = .{ .position = squad.bot(slot).position, .hp = squad.botHealth(slot), .ready = squad.inPlace(slot) };
        }
        return state;
    }

    /// The director's side: answer the state that was handed over.
    pub fn work(self: *Dispatch) void {
        assert(self.turn.load(.acquire) == .director);
        assert(self.state.bot_count > 0);
        self.consultAdviser();
        self.orders = .{ .action = self.director.think(&self.state), .made = self.state.tick };
        self.turn.store(.game, .release);
    }

    /// Pass a finished order to the director and ask for the next one. It
    /// never waits for an answer.
    fn consultAdviser(self: *Dispatch) void {
        const adviser = self.adviser orelse return;
        const t = self.state.tick;
        assert(self.stopping.raw or self.thread != null);
        if (adviser.take()) |finished| {
            if (finished) |*answer| logAdvice(answer, self.pass(answer, t), t);
        } else |_| std.debug.print("[commander] no answer; the director carries on alone\n", .{});
        const pause = if (self.director.turned) URGENT_TICKS else QUESTION_TICKS;
        if (self.asked) |last| if (t - last < pause) return;
        if (!adviser.ready()) return;
        var text: [limits.MAX_ADVISER_QUESTION_BYTES]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&text);
        // A question too long to fit is one not worth asking.
        if (!(self.director.describe(&self.state, &writer) catch false)) return;
        var names: [limits.MAX_LANES][]const u8 = undefined;
        const lanes = self.grounds[0].lane_count;
        for (names[0..lanes], 0..) |*name, lane| name.* = self.director.laneName(@intCast(lane));
        adviser.ask(writer.buffered(), names[0..lanes], t);
        self.asked = t;
        assert(!adviser.ready());
    }

    /// Whether the director took the order. Unknown places are refused.
    fn pass(self: *Dispatch, answer: *const advisers.Answer, t: u32) bool {
        assert(answer.asked <= t);
        assert(self.adviser != null);
        const place = self.director.laneNamed(answer.place.text()) orelse return false;
        const by_lane = self.director.laneNamed(answer.by.text()) orelse return false;
        return self.director.advise(.{
            .plan = .{ .kind = answer.kind, .place = place, .by_lane = by_lane },
            .shift = answer.move_map,
            .made = answer.asked,
        }, t);
    }
};

fn run(self: *Dispatch) void {
    assert(self.squad.count > 0);
    assert(self.grounds[0].lane_count > 0);
    while (!self.stopping.load(.acquire)) {
        if (self.turn.load(.acquire) == .director) self.work();
        nap(POLL_MS);
    }
}

fn logAdvice(answer: *const advisers.Answer, taken: bool, t: u32) void {
    assert(t >= answer.asked);
    assert(limits.SIM_HZ > 0);
    std.debug.print("[commander] {s} after {d:.1} s: {s} at {s} by {s}{s} ({s})\n", .{
        if (taken) "taken" else "refused",
        @as(f32, @floatFromInt(t - answer.asked)) / limits.SIM_HZ,
        @tagName(answer.kind),
        answer.place.text(),
        answer.by.text(),
        if (answer.move_map) ", move the map" else "",
        answer.why(),
    });
}
