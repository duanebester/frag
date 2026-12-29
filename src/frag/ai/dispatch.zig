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
//! A new layout for the map takes a detour: the architect tries it out
//! first, on threads of its own, and the pieces move a fixed time after the
//! director asked.
//!
//! A person may add pieces to the map and take them away. Those go through
//! the same trial, one at a time with the director's, and move at the first
//! beat after it.
//!
//! A language model may build too (`mason.zig`). Its trials wait for its
//! word before anything moves, and are dropped as soon as a person wants to
//! build, or when that word does not come.
//!
//! Orders always land on a beat, never the moment they are ready. The same
//! match therefore gets them on the same ticks every time, as long as both
//! keep up and no language model is involved.

const std = @import("std");
const assert = std.debug.assert;
const log = @import("../../core/log.zig");

const additions = @import("../../geom/addition.zig");
const advisers = @import("adviser.zig");
const couriers = @import("../../platform/courier.zig");
const architects = @import("architect.zig");
const directors = @import("director.zig");
const drills = @import("drill.zig");
const geom = @import("../../geom/comptime.zig");
const map_bake = @import("../../geom/bake.zig");
const limits = @import("../../limits.zig");
const masons = @import("mason.zig");
const math = @import("../../core/math.zig");
const match = @import("../../game/match.zig");
const plays = @import("plays.zig");
const squads = @import("squad.zig");
const stages = @import("../../sim/stage.zig");
const tactics = @import("tactics.zig");

pub const nap = couriers.nap;
/// How often the thread looks for a new state, in milliseconds.
const POLL_MS: u32 = 10;
/// Orders older than this describe a fight that has moved on.
const STALE_TICKS: u32 = 2 * limits.SIM_HZ;
/// Between two questions to the commander, and the least of it after a run
/// of deaths.
const QUESTION_TICKS: u32 = 15 * limits.SIM_HZ;
const URGENT_TICKS: u32 = 6 * limits.SIM_HZ;

/// From asking for a layout to moving there. Trying one out takes about
/// five seconds beside a running game; if it ever takes longer the map waits.
pub const TRIAL_TICKS: u32 = 6 * limits.SIM_HZ;
/// How long a trial that passed waits for the model to commit it. Until
/// then the map can do nothing else.
const HOLD_TICKS: u32 = 15 * limits.SIM_HZ;
const CHOICES_MAX: u32 = limits.MAX_MAP_PARTS * limits.MAX_PART_STATES;

/// Who may touch `state`, `site` and `orders`.
const Turn = enum(u8) { game, director };

const Orders = struct {
    action: ?directors.Action,
    /// Tick of the state they answer.
    made: u32,
    /// What the mason wants done, repeated until it is.
    job: ?masons.Job,
    /// Whether the mason still wants the trial that waits for it.
    keep: bool,
};

/// Whose change of the map it is.
pub const Asker = enum { director, person, mason };

/// What one beat did.
pub const Beat = struct {
    /// The director's order that was carried out.
    action: ?directors.Action = null,
    /// The layout tried out before is on its way, or was no good.
    trial: enum { none, moves, refused } = .none,
    /// What that trial was about.
    plan: ?architects.Plan = null,
    asker: Asker = .director,
};

/// What a commander may ask of the map, in words such as `bridge=split`.
const Choices = struct {
    text: [CHOICES_MAX][limits.MAX_ADVISER_NAME_BYTES]u8,
    names: [CHOICES_MAX][]const u8,
    count: u32,

    fn initInPlace(self: *Choices, parts: []const map_bake.Part) void {
        assert(parts.len <= limits.MAX_MAP_PARTS);
        self.count = 0;
        for (parts) |*part| for (part.states) |*state| {
            self.names[self.count] = std.fmt.bufPrint(&self.text[self.count], "{s}={s}", .{ part.name, state.name }) catch unreachable; // Names are capped.
            self.count += 1;
        };
        assert(self.count <= CHOICES_MAX);
    }
};

/// Heap-allocate it: the thread keeps a pointer.
pub const Dispatch = struct {
    turn: std.atomic.Value(Turn),
    state: directors.State,
    site: masons.Site,
    orders: Orders,

    // The thread's.
    director: directors.Director,
    mason: masons.Mason,
    adviser: ?*advisers.Adviser,
    /// Tick of the last question, or null before the first.
    asked: ?u32,
    choices: Choices,
    stopping: std.atomic.Value(bool),
    thread: ?std.Thread,

    // The game's.
    squad: *squads.Squad,
    match: *const match.MatchState,
    /// Both null on a map that stays still.
    stage: ?*stages.Stage,
    architect: ?*architects.Architect,
    /// When the architect was last asked, and the plans it had to refuse.
    trial_began: u32,
    asker: Asker,
    /// The mason's job under way, or the last one.
    serial: u32,
    /// Since when a trial that passed waits for the mason.
    held: ?u32,
    /// What the mason hears of at the next beat.
    yard: masons.Site,
    refusals: u32,
    /// Beats that found the director still thinking.
    late: u32,

    pub const Options = struct {
        squad: *squads.Squad,
        match: *const match.MatchState,
        /// Lanes and zones are the same in every layout, so any will do.
        ground: *const tactics.Ground,
        stage: ?*stages.Stage,
        architect: ?*architects.Architect,
        /// Empty without a stage.
        parts: []const map_bake.Part,
        /// For the director's choices. The same one gives the same changes.
        seed: u64,
        adviser: ?*advisers.Adviser,
        /// Whether to let something build on the map with tools.
        mason: bool,
        /// A path to walk instead of fighting.
        drill: ?drills.Drill,
    };

    pub fn initInPlace(self: *Dispatch, options: *const Options) void {
        assert(options.squad.enemy_count > 0);
        assert((options.stage == null) == (options.architect == null));
        assert((options.stage == null) == (options.parts.len == 0));
        self.turn = .init(.game);
        self.orders = .{ .action = null, .made = 0, .job = null, .keep = false };
        self.director.initInPlace(options.ground, options.parts, options.seed);
        self.director.drill = options.drill;
        options.squad.peaceful = options.drill != null;
        const slots = if (options.stage) |stage| stage.slot_count else 0;
        self.mason.initInPlace(&self.director, .{ .enabled = options.mason and slots > 0 and options.drill == null, .loud = options.adviser != null });
        self.adviser = options.adviser;
        self.asked = null;
        self.choices.initInPlace(options.parts);
        self.stopping = .init(false);
        self.thread = null;
        self.squad = options.squad;
        self.match = options.match;
        self.stage = options.stage;
        self.architect = options.architect;
        self.trial_began = 0;
        self.asker = .director;
        self.serial = 0;
        self.held = null;
        self.yard = .{};
        self.site = .{};
        self.refusals = 0;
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

    /// The game's side, every `THINK_TICKS`, between two ticks. Says what
    /// was carried out.
    pub fn exchange(self: *Dispatch, t: u32) Beat {
        assert(t % directors.THINK_TICKS == 0);
        assert(self.squad.count > 0);
        var beat: Beat = .{};
        self.finishTrial(t, &beat);
        if (self.turn.load(.acquire) != .game) {
            self.late += 1;
            return beat;
        }
        const orders = self.orders;
        assert(orders.made <= t);
        if (self.held != null and !orders.keep) self.letGo();
        if (orders.job) |*job| self.undertake(job, t, &beat);
        beat.action = if (t - orders.made <= STALE_TICKS) self.carryOut(orders.action, t) else null;
        self.state = self.observe(t);
        self.site = self.yard;
        self.turn.store(.director, .release);
        return beat;
    }

    /// Whether an edit could be tried out now.
    pub fn free(self: *const Dispatch) bool {
        const architect = self.architect orelse return false;
        return (architect.idle() or self.held != null) and !self.stage.?.moving();
    }

    /// Try out an edit and make it if it works. Only when `free`. Called by
    /// the game between two ticks. Returns why, when it is refused at once.
    pub fn request(self: *Dispatch, edit: *const architects.Edit, t: u32) ?additions.Refusal {
        assert(self.free());
        assert(t >= self.trial_began);
        // A person goes before the model.
        if (self.held != null) self.letGo();
        if (self.architect.?.askEdit(edit)) |why| return why;
        self.trial_began = t;
        self.asker = .person;
        return null;
    }

    /// Drop the trial that waits for the mason.
    fn letGo(self: *Dispatch) void {
        assert(self.held != null);
        assert(self.asker == .mason);
        self.held = null;
        self.architect.?.settle(false);
    }

    /// Begin what the mason asked for, unless it is under way already. What
    /// cannot begin yet is asked for again at the next beat.
    fn undertake(self: *Dispatch, job: *const masons.Job, t: u32, beat: *Beat) void {
        const architect = self.architect.?;
        assert(job.serial > 0);
        if (job.serial == self.serial) return;
        assert(job.serial > self.serial);
        if (job.errand == .build) {
            self.serial = job.serial;
            if (self.held == null) return self.report(.lost);
            self.held = null;
            self.moveOn(beat);
            return self.report(.built);
        }
        // A new proposal takes the place of the one that waits.
        if (self.held != null) self.letGo();
        if (!architect.idle() or self.stage.?.moving()) return;
        self.serial = job.serial;
        self.asker = .mason;
        self.trial_began = t;
        switch (job.errand) {
            .find => |*wish| architect.askRoom(wish),
            .try_out => |*edit| if (architect.askEdit(edit)) |why| self.report(.{ .refused = why }),
            .build => unreachable, // Done above.
        }
    }

    fn report(self: *Dispatch, ending: @FieldType(masons.Report, "ending")) void {
        assert(self.serial > 0);
        assert(ending != .none);
        self.yard.report = .{ .serial = self.serial, .ending = ending };
    }

    /// Hear how the mason's search or trial ended.
    fn finishJob(self: *Dispatch, plan: *const architects.Plan, t: u32, beat: *Beat) void {
        const architect = self.architect.?;
        assert(self.asker == .mason);
        if (self.held) |since| {
            if (t - since > HOLD_TICKS) self.letGo();
            return;
        }
        if (architect.found) |found| {
            architect.settle(false);
            return self.report(.{ .found = found });
        }
        if (plan.refusal) |why| {
            if (architect.errand == .trial) beat.* = .{ .trial = .refused, .plan = plan.*, .asker = .mason };
            architect.settle(false);
            return self.report(.{ .refused = why });
        }
        assert(architect.errand == .trial);
        self.held = t;
        self.report(.sound);
    }

    /// Move to the layout that was tried out, or drop it.
    fn finishTrial(self: *Dispatch, t: u32, beat: *Beat) void {
        const architect = self.architect orelse return;
        const plan = architect.answer() orelse return;
        assert(t >= self.trial_began);
        if (self.asker == .mason) return self.finishJob(plan, t, beat);
        // Nobody replays what a person did, so that need not wait.
        if (self.asker == .director and t - self.trial_began < TRIAL_TICKS) return;
        if (plan.refusal != null) {
            beat.* = .{ .trial = .refused, .plan = plan.*, .asker = self.asker };
            architect.settle(false);
            // The director takes every refusal it hears of for its own.
            if (self.asker == .director) self.refusals += 1;
            return;
        }
        self.moveOn(beat);
    }

    /// Send the map to the layout that passed its trial.
    fn moveOn(self: *Dispatch, beat: *Beat) void {
        const architect = self.architect.?;
        const plan = architect.answer().?;
        assert(plan.refusal == null);
        beat.* = .{ .trial = .moves, .plan = plan.*, .asker = self.asker };
        if (plan.added) |*new| {
            self.stage.?.adopt(&architect.stage, new.slot);
            self.yard.standing[new.slot] = .{ .shape = new.what.shape, .middle = new.what.middle() };
        }
        for (&self.yard.standing, plan.layout[limits.MAX_MAP_PARTS..][0..limits.MAX_ADDITIONS]) |*standing, up| {
            if (up == 0) standing.* = null;
        }
        self.stage.?.send(&plan.layout);
        architect.settle(true);
        // From now on the bots plan for the map as it will be. What rises is
        // in their way already, and what sinks still is for a moment.
        self.squad.moveTo(architect.ground());
        assert(self.stage.?.moving());
    }

    fn carryOut(self: *Dispatch, action: ?directors.Action, t: u32) ?directors.Action {
        const squad = self.squad;
        assert(squad.count > 0);
        switch (action orelse return null) {
            .reshape => |*layout| {
                const architect = self.architect.?;
                const same = std.meta.eql(layout.*, self.stage.?.target);
                if (self.stage.?.moving() or !architect.idle() or same) return null;
                architect.ask(layout);
                self.trial_began = t;
                self.asker = .director;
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
            .layout = if (self.stage) |stage| stage.target else geom.AS_BUILT,
            .busy = if (self.stage) |stage| stage.moving() or !self.architect.?.idle() else false,
            .refusals = self.refusals,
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
        const t = self.state.tick;
        self.mason.follow(&self.site.report, t);
        self.consultAdviser();
        const job = self.mason.work(&self.director, &self.state);
        // The architect tries one thing at a time. The director must not ask
        // for another now, or its own idea would be lost.
        if (job) |*wanted| if (wanted.errand == .try_out) {
            self.state.busy = true;
        };
        self.orders = .{ .action = self.director.think(&self.state), .made = t, .job = job, .keep = self.mason.open };
        self.turn.store(.game, .release);
    }

    /// Take in what the model answered and ask the next question. A
    /// conversation about the map keeps the model until something is being
    /// tried out. That takes seconds, enough for an order to the team, which
    /// takes the model longer than all the tool calls together. It never
    /// waits for an answer.
    fn consultAdviser(self: *Dispatch) void {
        const adviser = self.adviser orelse return;
        const t = self.state.tick;
        assert(self.stopping.raw or self.thread != null);
        if (adviser.take()) |finished| {
            if (finished) |*what| switch (what.*) {
                .order => |*answer| logAdvice(answer, self.pass(answer, t), t),
                .map => |*reply| self.passOn(reply),
            };
        } else |_| {
            std.debug.print("[commander] no answer; the director carries on alone\n", .{});
            if (adviser.subject == .map) self.mason.close(t);
        }
        if (!adviser.ready()) return;
        if (self.mason.listening(&self.director, &self.state, &self.site)) {
            return adviser.converse(self.mason.messages(), self.mason.names[0..self.mason.place_count]);
        }
        // Room is found within a beat or two, too soon to start on an order.
        if (self.mason.job) |*job| if (job.errand == .find) return;
        const pause = if (self.director.turned) URGENT_TICKS else QUESTION_TICKS;
        if (self.asked) |last| if (t - last < pause) return;
        self.askOrder(adviser, t);
    }

    /// Give the model's tool call to the mason, or what it said instead.
    fn passOn(self: *Dispatch, reply: *const advisers.Reply) void {
        assert(self.adviser != null);
        assert(self.mason.open);
        if (reply.word_count > 0) log.note("[mason] \"{s}\"\n", .{reply.said()});
        const call = if (reply.call) |*call| call else return self.mason.hearWords(reply.said(), self.state.tick);
        self.mason.hear(call, &self.director, &self.state, &self.site);
    }

    fn askOrder(self: *Dispatch, adviser: *advisers.Adviser, t: u32) void {
        assert(adviser.ready());
        assert(t == self.state.tick);
        var text: [limits.MAX_ADVISER_QUESTION_BYTES]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&text);
        // A question too long to fit is one not worth asking.
        if (!(self.director.describe(&self.state, &writer) catch false)) return;
        var names: [limits.MAX_LANES][]const u8 = undefined;
        const lanes = self.director.ground.lane_count;
        for (names[0..lanes], 0..) |*name, lane| name.* = self.director.laneName(@intCast(lane));
        adviser.ask(writer.buffered(), names[0..lanes], self.choices.names[0..self.choices.count], t);
        self.asked = t;
    }

    /// Whether the director took the order. Unknown names are refused.
    fn pass(self: *Dispatch, answer: *const advisers.Answer, t: u32) bool {
        assert(answer.asked <= t);
        assert(self.adviser != null);
        const place = self.director.laneNamed(answer.place.text()) orelse return false;
        const by_lane = self.director.laneNamed(answer.by.text()) orelse return false;
        var advice: directors.Advice = .{ .plan = .{ .kind = answer.kind, .place = place, .by_lane = by_lane }, .made = answer.asked };
        for (answer.changes[0..answer.change_count], advice.changes[0..answer.change_count]) |*wanted, *change| {
            change.* = self.director.changeNamed(wanted.text()) orelse return false;
        }
        advice.change_count = answer.change_count;
        return self.director.advise(advice, t);
    }
};

fn run(self: *Dispatch) void {
    assert(self.squad.count > 0);
    assert(self.director.ground.lane_count > 0);
    while (!self.stopping.load(.acquire)) {
        if (self.turn.load(.acquire) == .director) self.work();
        nap(POLL_MS);
    }
}

fn logAdvice(answer: *const advisers.Answer, taken: bool, t: u32) void {
    assert(t >= answer.asked);
    assert(limits.SIM_HZ > 0);
    log.note("[commander] {s} after {d:.1} s: {s} at {s} by {s}", .{
        if (taken) "taken" else "refused",
        @as(f32, @floatFromInt(t - answer.asked)) / limits.SIM_HZ,
        @tagName(answer.kind),
        answer.place.text(),
        answer.by.text(),
    });
    for (answer.changes[0..answer.change_count]) |*change| log.note(", {s}", .{change.text()});
    log.note(" ({s})\n", .{answer.why()});
}
