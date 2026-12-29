//! Lets a language model build on the map during play, with four tools:
//! look at a place, propose a piece, have it checked, and commit it.
//!
//! The model never sees a coordinate. It asks for "a wall on the west side
//! of the plaza, facing east" and the architect finds the nearest spot with
//! room. It cannot skip a step either: only a proposal that passed the same
//! trial as every other change of the map can be committed.
//!
//! One conversation is about one change. It runs on the director's thread,
//! which answers a look itself and hands the rest to the game as a `Job`.
//! What the model says travels through `adviser.zig`; a test can call the
//! tools directly.

const std = @import("std");
const assert = std.debug.assert;
const log = @import("../../core/log.zig");

const additions = @import("../../geom/addition.zig");
const architects = @import("architect.zig");
const directors = @import("director.zig");
const geom = @import("../../geom/comptime.zig");
const limits = @import("../../limits.zig");
const math = @import("../../core/math.zig");

const HZ = limits.SIM_HZ;
/// From the start to the first change, and between two. The fight needs
/// time to use what is there.
const FIRST_TICKS: u32 = 10 * HZ;
const REST_TICKS: u32 = 25 * HZ;
/// A zone that starts higher than this has no floor to build on.
const FLOOR_M: f32 = 0.5;
/// Words for one result.
const RESULT_BYTES: u32 = 1024;

const RULES =
    "You shape the map of an arena shooter while the red bots, your team, fight blue. " ++
    "Make one change that helps red's plan or breaks up a stale fight. Both teams can use what you build, so keep it fair and varied. " ++
    "Work in this order: look at a place, propose a piece, check it, commit it. When a check is refused, propose another spot or shape. " ++
    "Pieces: cover is 1.1 m high, to shoot over; wall is 3 m high and blocks the view; steps are 2.2 m high; ramp is 1.4 m high; bridge is a deck 3.6 m up. " ++
    "Up to eight added pieces stand at once; remove one that no longer helps. " ++
    "Say in one short sentence why before each tool call. If the map suits you as it is, answer 'leave it' without a tool.";

pub const Tool = enum { look, propose, check, commit };
pub const What = enum { cover, wall, steps, ramp, bridge, remove };
/// Thirds of a place, from west to east.
pub const Side = enum { west, middle, east };
pub const Way = enum {
    west,
    east,
    north,
    south,

    fn axis(self: Way) geom.RisingAxis {
        const along: geom.RisingAxis = switch (self) {
            .west => .minus_x,
            .east => .x,
            .north => .y,
            .south => .minus_y,
        };
        assert(additions.wayOf(along).z() == 0);
        assert(additions.wayOf(along).length() == 1);
        return along;
    }
};

/// One use of a tool, already checked for words. `place` counts in
/// `Mason.places`.
pub const Call = union(Tool) {
    look: u32,
    propose: struct { what: What, place: u32, side: Side, facing: Way },
    check,
    commit,
};

/// What only the game can do. It runs each job once, by its number.
pub const Job = struct {
    serial: u32,
    errand: union(enum) {
        find: additions.Wish,
        /// Try it out, and keep the result until it is built or dropped.
        try_out: architects.Edit,
        build,
    },
};

/// How the last job ended.
pub const Report = struct {
    serial: u32 = 0,
    ending: union(enum) {
        none,
        found: additions.Addition,
        refused: additions.Refusal,
        /// It passed, and waits to be built.
        sound,
        built,
        /// The trial was dropped before it was built.
        lost,
    } = .none,
};

/// An added piece that stands.
pub const Standing = struct { shape: ?additions.Shape, middle: math.Vec3 };

/// What the game tells of its building site.
pub const Site = struct {
    report: Report = .{},
    standing: [limits.MAX_ADDITIONS]?Standing = @splat(null),
};

/// ~12 KiB. Part of `Dispatch`.
pub const Mason = struct {
    /// Lanes with a floor to build on, and what they are called.
    places: [limits.MAX_LANES]u32,
    names: [limits.MAX_LANES][]const u8,
    place_count: u32,
    /// Whether a conversation is under way.
    open: bool,
    /// When the next one may begin.
    due: u32,
    turns: u32,
    /// Whether it was told to use a tool, which happens once.
    reminded: bool,
    /// The messages so far, as the inside of a JSON list.
    talk: [limits.MAX_ADVISER_TALK_BYTES]u8,
    talk_length: u32,
    proposal: ?architects.Edit,
    /// Whether the proposal passed its trial.
    sound: bool,
    /// What the game is doing for the model right now.
    job: ?Job,
    serial: u32,
    failed: [limits.MAX_WISH_AVOIDED]struct { shape: additions.Shape, middle: math.Vec3 },
    failed_count: u32,
    /// Whether to print what happens.
    loud: bool,

    /// `enabled` is false where nobody may build, or nobody would.
    pub fn initInPlace(self: *Mason, director: *const directors.Director, options: struct { enabled: bool, loud: bool }) void {
        const ground = director.ground;
        assert(ground.lane_count > 0);
        self.place_count = 0;
        if (options.enabled) for (ground.lanes[0..ground.lane_count], 0..) |zone, lane| {
            if (ground.map.zones[zone].bounds_min.z() > FLOOR_M) continue;
            self.places[self.place_count] = @intCast(lane);
            self.names[self.place_count] = ground.map.zones[zone].name;
            self.place_count += 1;
        };
        self.open = false;
        self.due = FIRST_TICKS;
        self.turns = 0;
        self.reminded = false;
        self.talk_length = 0;
        self.proposal = null;
        self.sound = false;
        self.job = null;
        self.serial = 0;
        self.failed_count = 0;
        self.loud = options.loud;
        assert(self.place_count <= ground.lane_count);
    }

    /// Whether the model has the word. Begins a conversation when it is
    /// time for one.
    pub fn listening(self: *Mason, director: *const directors.Director, state: *const directors.State, site: *const Site) bool {
        if (self.open) return self.job == null;
        if (self.place_count == 0 or state.tick < self.due or !state.live) return false;
        assert(self.job == null);
        self.open = true;
        self.turns = 0;
        self.reminded = false;
        self.talk_length = 0;
        self.proposal = null;
        self.sound = false;
        self.failed_count = 0;
        self.greet(director, state, site) catch self.close(state.tick);
        return self.open;
    }

    /// The conversation is over, whether or not it changed anything.
    pub fn close(self: *Mason, t: u32) void {
        assert(self.open);
        assert(self.job == null);
        self.open = false;
        self.due = t + REST_TICKS;
    }

    /// The model answered without a tool. Either it is content, or it said
    /// what it would do and forgot to do it.
    pub fn hearWords(self: *Mason, words: []const u8, t: u32) void {
        assert(self.open);
        assert(self.job == null);
        if (self.reminded or words.len == 0 or std.ascii.findIgnoreCase(words, "leave it") != null) return self.close(t);
        self.reminded = true;
        self.remind(words) catch self.close(t);
    }

    fn remind(self: *Mason, words: []const u8) !void {
        assert(self.reminded);
        assert(words.len > 0);
        try self.add(.{ .role = "assistant", .content = words });
        try self.add(.{ .role = "user", .content = @as([]const u8, "Call the tool for that now, or answer 'leave it'.") });
    }

    pub fn messages(self: *const Mason) []const u8 {
        assert(self.open);
        assert(self.talk_length > 0);
        return self.talk[0..self.talk_length];
    }

    fn greet(self: *Mason, director: *const directors.Director, state: *const directors.State, site: *const Site) !void {
        assert(self.talk_length == 0);
        var text: [limits.MAX_ADVISER_QUESTION_BYTES]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&text);
        try director.describeFight(state, &writer);
        try writer.writeAll("\nAdded pieces:");
        const count = try self.listStanding(director, site, null, &writer);
        if (count == 0) try writer.writeAll(" none.");
        try self.add(.{ .role = "system", .content = @as([]const u8, RULES) });
        try self.add(.{ .role = "user", .content = @as([]const u8, writer.buffered()) });
        assert(self.talk_length > 0);
    }

    /// Append one message. An error means the conversation got too long.
    fn add(self: *Mason, message: anytype) !void {
        assert(self.open);
        var writer: std.Io.Writer = .fixed(self.talk[self.talk_length..]);
        if (self.talk_length > 0) try writer.writeByte(',');
        try std.json.Stringify.value(message, .{}, &writer);
        self.talk_length += @intCast(writer.buffered().len);
        assert(self.talk_length <= self.talk.len);
    }

    /// Carry out one tool call, or hand the game a job for it. Only while
    /// `listening`.
    pub fn hear(self: *Mason, call: *const Call, director: *const directors.Director, state: *const directors.State, site: *const Site) void {
        assert(self.open);
        assert(self.job == null);
        self.turns += 1;
        self.take(call, director, state, site) catch self.close(state.tick);
        assert(self.open or self.job == null);
    }

    fn take(self: *Mason, call: *const Call, director: *const directors.Director, state: *const directors.State, site: *const Site) !void {
        assert(self.turns > 0);
        assert(self.turns <= limits.MAX_ADVISER_TURNS);
        try self.recordCall(call);
        switch (call.*) {
            .look => |place| {
                var text: [RESULT_BYTES]u8 = undefined;
                var writer: std.Io.Writer = .fixed(&text);
                try director.describePlace(state, self.places[place], &writer);
                try writer.writeAll("\nAdded pieces here:");
                const count = try self.listStanding(director, site, place, &writer);
                if (count == 0) try writer.writeAll(" none.");
                try self.answer(writer.buffered(), state.tick);
            },
            .propose => |wish| {
                self.proposal = null;
                self.sound = false;
                const area = self.floorOf(director, wish.place, wish.side);
                if (wish.what == .remove) {
                    const slot = nearestStanding(site, area) orelse return self.answer("Refused: no added piece stands there.", state.tick);
                    self.proposal = .{ .remove = slot };
                    return self.answer("That piece can go. Check it next.", state.tick);
                }
                self.give(.{ .find = self.wishFor(wish.what, wish.facing, area) });
            },
            .check => {
                const edit = self.proposal orelse return self.answer("Refused: propose something first.", state.tick);
                if (self.sound) return self.answer("It already passed. Commit it.", state.tick);
                self.give(.{ .try_out = edit });
            },
            .commit => {
                if (!self.sound) return self.answer("Refused: only a proposal that passed a check can be built.", state.tick);
                assert(self.proposal != null);
                self.give(.build);
            },
        }
    }

    /// The model's own words are not repeated to it, only what it did.
    fn recordCall(self: *Mason, call: *const Call) !void {
        var text: [256]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&text);
        switch (call.*) {
            .look => |place| try std.json.Stringify.value(.{ .place = self.names[place] }, .{}, &writer),
            .propose => |wish| try std.json.Stringify.value(.{ .what = wish.what, .place = self.names[wish.place], .side = wish.side, .facing = wish.facing }, .{}, &writer),
            .check, .commit => try writer.writeAll("{}"),
        }
        const arguments: []const u8 = writer.buffered();
        assert(arguments.len >= 2);
        assert(self.turns > 0);
        if (self.loud) log.note("[mason] {s} {s}\n", .{ @tagName(call.*), arguments });
        var name: [16]u8 = undefined;
        try self.add(.{ .role = "assistant", .content = "", .tool_calls = .{.{
            .id = self.callName(&name),
            .type = "function",
            .function = .{ .name = @as([]const u8, @tagName(call.*)), .arguments = arguments },
        }} });
    }

    fn callName(self: *const Mason, buffer: *[16]u8) []const u8 {
        assert(self.turns > 0);
        assert(self.turns <= limits.MAX_ADVISER_TURNS);
        return std.fmt.bufPrint(buffer, "call{d}", .{self.turns}) catch unreachable; // Turns are capped.
    }

    /// Tell the model how its last call ended.
    fn answer(self: *Mason, text: []const u8, t: u32) !void {
        assert(text.len > 0);
        assert(self.job == null);
        if (self.loud) log.note("[mason]   {s}\n", .{text});
        var name: [16]u8 = undefined;
        try self.add(.{ .role = "tool", .tool_call_id = self.callName(&name), .content = text });
        if (self.turns == limits.MAX_ADVISER_TURNS) self.close(t);
    }

    fn give(self: *Mason, errand: @FieldType(Job, "errand")) void {
        assert(self.job == null);
        assert(self.open);
        self.serial += 1;
        self.job = .{ .serial = self.serial, .errand = errand };
    }

    /// The job for the game, if it is time for it. A trial waits until the
    /// map has rested, like the director's own.
    pub fn work(self: *const Mason, director: *const directors.Director, state: *const directors.State) ?Job {
        const job = self.job orelse return null;
        assert(self.open);
        assert(job.serial == self.serial);
        if (job.errand == .try_out and (state.busy or state.tick < director.shift_after)) return null;
        return job;
    }

    /// Hear from the game how the job went, if it is done.
    pub fn follow(self: *Mason, report: *const Report, t: u32) void {
        const job = self.job orelse return;
        assert(self.open);
        if (report.serial != job.serial) return;
        self.job = null;
        self.conclude(&job, report, t) catch if (self.open) self.close(t);
        assert(self.job == null);
    }

    fn conclude(self: *Mason, job: *const Job, report: *const Report, t: u32) !void {
        var text: [RESULT_BYTES]u8 = undefined;
        self.sound = false;
        switch (report.ending) {
            .none => unreachable, // A numbered report has an ending.
            .found => |what| {
                assert(job.errand == .find);
                self.proposal = .{ .add = what };
                try self.answer("There is room for it. Check it next.", t);
            },
            .refused => |why| {
                if (job.errand == .try_out) self.noteFailure();
                self.proposal = null;
                try self.answer(try std.fmt.bufPrint(&text, "Refused: {s}.", .{wordsFor(why, job)}), t);
            },
            .sound => {
                assert(job.errand == .try_out);
                self.sound = true;
                try self.answer("It works: nobody can leave the map or get stuck. Commit it to build it.", t);
            },
            .built => {
                assert(job.errand == .build);
                self.close(t);
            },
            .lost => try self.answer("The map changed meanwhile, so check it again.", t),
        }
    }

    /// Remember where a piece failed, so that the next search looks
    /// elsewhere.
    fn noteFailure(self: *Mason) void {
        assert(self.proposal != null);
        const what = switch (self.proposal.?) {
            .add => |*what| what,
            .remove => return,
        };
        // There are more places in the list than turns in a conversation.
        comptime assert(limits.MAX_WISH_AVOIDED > limits.MAX_ADVISER_TURNS);
        assert(self.failed_count < self.failed.len);
        self.failed[self.failed_count] = .{ .shape = what.shape.?, .middle = what.middle() };
        self.failed_count += 1;
    }

    fn wishFor(self: *const Mason, what: What, facing: Way, area: Area) additions.Wish {
        var wish: additions.Wish = .{
            .shape = switch (what) {
                .cover => .cover,
                .wall => .wall,
                .steps => .steps,
                .ramp => .ramp,
                .bridge => .bridge,
                .remove => unreachable, // `take` handles it.
            },
            .facing = facing.axis(),
            .low = area.low,
            .high = area.high,
        };
        for (self.failed[0..self.failed_count]) |*failure| {
            if (failure.shape != wish.shape) continue;
            wish.avoid[wish.avoid_count] = failure.middle;
            wish.avoid_count += 1;
        }
        assert(wish.avoid_count <= self.failed_count);
        assert(wish.low.x() < wish.high.x());
        return wish;
    }

    const Area = struct { low: math.Vec3, high: math.Vec3 };

    /// One third of a place's floor.
    fn floorOf(self: *const Mason, director: *const directors.Director, place: u32, side: Side) Area {
        assert(place < self.place_count);
        const ground = director.ground;
        const zone = &ground.map.zones[ground.lanes[self.places[place]]];
        const third = (zone.bounds_max.x() - zone.bounds_min.x()) / 3;
        assert(third > 0);
        const west = zone.bounds_min.x() + third * @as(f32, @floatFromInt(@backingInt(side)));
        return .{ .low = math.Vec3.init(west, zone.bounds_min.y(), 0), .high = math.Vec3.init(west + third, zone.bounds_max.y(), 0) };
    }

    /// Write down the added pieces, all of them or those in one place.
    fn listStanding(self: *const Mason, director: *const directors.Director, site: *const Site, only: ?u32, writer: *std.Io.Writer) !u32 {
        assert(self.place_count > 0);
        var count: u32 = 0;
        for (self.places[0..self.place_count], 0..) |_, place| {
            if (only) |wanted| if (wanted != place) continue;
            for (std.enums.values(Side)) |side| for (site.standing) |standing| {
                const piece = standing orelse continue;
                if (!within(piece.middle, self.floorOf(director, @intCast(place), side))) continue;
                try writer.print(" {s} in {s}, {s};", .{ if (piece.shape) |shape| @tagName(shape) else "block", self.names[place], @tagName(side) });
                count += 1;
            };
        }
        // Places may overlap, and then a piece is named in both.
        assert(count <= limits.MAX_ADDITIONS * limits.MAX_LANES);
        return count;
    }
};

/// The slot of the piece nearest to the middle of `area`, among those in it.
fn nearestStanding(site: *const Site, area: Mason.Area) ?u32 {
    const goal = area.low.add(area.high).scale(0.5);
    assert(goal.isFinite());
    var best: ?u32 = null;
    var best_distance = std.math.inf(f32);
    for (site.standing, 0..) |standing, slot| {
        const piece = standing orelse continue;
        const distance = piece.middle.sub(goal).length();
        if (!within(piece.middle, area) or distance >= best_distance) continue;
        best = @intCast(slot);
        best_distance = distance;
    }
    if (best) |slot| assert(slot < limits.MAX_ADDITIONS);
    return best;
}

fn within(spot: math.Vec3, area: Mason.Area) bool {
    assert(spot.isFinite());
    assert(area.low.x() < area.high.x());
    if (spot.x() < area.low.x() or spot.x() >= area.high.x()) return false;
    return spot.y() >= area.low.y() and spot.y() < area.high.y();
}

fn wordsFor(why: additions.Refusal, job: *const Job) []const u8 {
    const words = switch (why) {
        .shape => "that cannot be built",
        .outside => "that is outside the map",
        .base => "that is too close to a base",
        .blocked => if (job.errand == .find) "there is no room left for it there" else "something is in the way there now",
        .slots => "all eight pieces are in use, or that one is gone",
        .escape => "someone could leave the map from there",
        .trap => "someone could get stuck there",
    };
    assert(words.len > 0);
    assert(words.len < RESULT_BYTES / 2);
    return words;
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;
const v = math.Vec3.init;

test "mason: a side of a place is its own third, and removal takes the piece in it" {
    // Two pieces lie closer to the middle of the asked side than the right
    // one, but in other sides. Distance alone would pick the wrong slot.
    var site: Site = .{};
    site.standing[1] = .{ .shape = .cover, .middle = v(-3.4, 0, 0) };
    site.standing[4] = .{ .shape = .wall, .middle = v(3.2, 2.9, 0) };
    site.standing[6] = .{ .shape = .steps, .middle = v(9, 0, 0) };
    const middle: Mason.Area = .{ .low = v(-3.3, -3, 0), .high = v(3.3, 3, 0) };
    try testing.expectEqual(4, nearestStanding(&site, middle));
    site.standing[4] = null;
    try testing.expectEqual(null, nearestStanding(&site, middle));
}
