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
const map_bake = @import("../geom/bake.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const pathing = @import("routes.zig");
const squads = @import("squad.zig");
const stages = @import("../sim/stage.zig");
const tactics = @import("tactics.zig");
const vitals = @import("../sim/health.zig");

pub const nap = advisers.nap;
/// How often the thread looks for a new state, in milliseconds.
const POLL_MS: u32 = 10;
/// Orders older than this describe a fight that has moved on.
const STALE_TICKS: u32 = 2 * limits.SIM_HZ;
/// Between two questions to the adviser.
const QUESTION_TICKS: u32 = 4 * limits.SIM_HZ;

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
    next_question: u32,
    stopping: std.atomic.Value(bool),
    thread: ?std.Thread,

    // The game's.
    squad: *squads.Squad,
    /// Null on a map that stays still.
    stage: ?*stages.Stage,
    /// What bots know with the pieces at rest, and slid out.
    grounds: [2]*const tactics.Ground,
    /// Beats that found the director still thinking.
    late: u32,

    pub const Options = struct {
        squad: *squads.Squad,
        stage: ?*stages.Stage,
        grounds: [2]*const tactics.Ground,
        /// Null without a stage.
        shift: ?map_bake.Shift,
        adviser: ?*advisers.Adviser,
    };

    pub fn initInPlace(self: *Dispatch, options: *const Options) void {
        assert(options.squad.enemy_count > 0);
        assert(options.grounds[0].lane_count == options.grounds[1].lane_count);
        assert((options.stage == null) == (options.shift == null));
        self.turn = .init(.game);
        self.orders = .{ .action = null, .made = 0 };
        self.director.initInPlace(options.grounds[0], options.shift);
        self.adviser = options.adviser;
        self.next_question = 0;
        self.stopping = .init(false);
        self.thread = null;
        self.squad = options.squad;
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
            .squeeze => |plan| {
                if (!squad.living(plan.person)) return null;
                const target = squad.person(plan.person).?;
                const until = t + directors.ORDER_TICKS;
                const spot = pathing.placeAt(squad.ground.routes, target.position);
                squad.command(plan.flank, .{ .style = .rusher, .lane = plan.by_lane, .foe = plan.person, .spot = spot, .until = until });
                if (plan.pin) |pin| squad.command(pin, .{ .style = .holder, .lane = plan.by_lane, .foe = plan.person, .spot = squad.pinSpot(pin, target), .until = until });
            },
        }
        return action;
    }

    fn observe(self: *const Dispatch, t: u32) directors.State {
        const squad = self.squad;
        assert(squad.count <= squads.MAX_MEMBERS);
        var state: directors.State = .{
            .tick = t,
            .people = @splat(.{ .position = math.Vec3.zero, .hp = 0, .here = false }),
            .bots = undefined,
            .bot_count = squad.enemy_count,
            .teammates = squad.count - squad.enemy_count,
            .out = if (self.stage) |stage| stage.out else false,
            .moving = if (self.stage) |stage| stage.moving() else false,
        };
        for (&state.people, 0..) |*person, index| if (squad.person(@intCast(index))) |player| {
            person.* = .{ .position = player.position, .hp = squad.health.hp[index], .here = true };
        };
        for (state.bots[0..squad.enemy_count], 0..) |*bot, index| {
            bot.* = .{ .position = squad.bot(@intCast(index)).position, .hp = squad.botHealth(@intCast(index)), .here = true };
        }
        assert(state.people[vitals.HOST_INDEX].here);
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

    /// Pass finished advice to the director and ask for more. It never
    /// waits for an answer.
    fn consultAdviser(self: *Dispatch) void {
        const adviser = self.adviser orelse return;
        const t = self.state.tick;
        assert(self.stopping.raw or self.thread != null);
        if (adviser.take()) |finished| {
            if (finished) |*answer| {
                const lane = self.director.laneNamed(answer.flank());
                const taken = if (lane) |index| self.director.advise(.{ .flank_lane = index, .shift = answer.shift, .made = answer.asked }, t) else false;
                logAdvice(answer, taken, t);
            }
        } else |_| std.debug.print("[adviser] no answer; the director carries on alone\n", .{});
        if (t < self.next_question or !adviser.ready()) return;
        var text: [advisers.MAX_QUESTION_BYTES]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&text);
        // A question too long to fit is one not worth asking.
        if (!(self.director.describe(&self.state, &writer) catch false)) return;
        adviser.ask(writer.buffered(), t);
        self.next_question = t + QUESTION_TICKS;
        assert(!adviser.ready());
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
    std.debug.print("[adviser] {s} after {d:.1} s: flank by {s}{s} ({s})\n", .{
        if (taken) "taken" else "refused",
        @as(f32, @floatFromInt(t - answer.asked)) / limits.SIM_HZ,
        answer.flank(),
        if (answer.shift) ", move the map" else "",
        answer.why(),
    });
}
