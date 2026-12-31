//! What the herd takes from one level to the next, and from one evening to the
//! next: how much it knows, which attacks paid off on which side, and the
//! plan its language model wrote for itself.
//!
//! It is a small ZON file in the player's home folder, written between levels
//! and not at the end, because on an iPhone there is no end. Deleting the file
//! gives a naive herd again. What a newer build added is passed over.

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");
const plans = @import("plan.zig");

/// What one kind of attack on one side has brought so far.
pub const Tally = struct {
    tried: u32 = 0,
    /// Goods wrecked by raids, or hits that charges landed on the hunter.
    gained: u32 = 0,
    /// Hogs shot meanwhile.
    lost: u32 = 0,

    /// What a hog's life buys. One of each to start with, so that a side
    /// nobody tried is worth a try.
    pub fn worth(self: *const Tally) f32 {
        assert(self.tried <= COUNT_MAX);
        return @as(f32, @floatFromInt(self.gained + 1)) / @as(f32, @floatFromInt(self.lost + 1));
    }

    fn fade(self: *Tally) void {
        const before = self.tried;
        self.* = .{ .tried = self.tried / 2, .gained = self.gained / 2, .lost = self.lost / 2 };
        assert(self.tried <= before);
    }

    fn add(self: *Tally, gained: u32, lost: u32) void {
        if (self.tried >= FADE_AFTER) self.fade();
        self.tried += 1;
        self.gained += gained;
        self.lost += lost;
        assert(self.tried <= FADE_AFTER);
    }
};
const FADE_AFTER: u32 = 12;

pub const Attack = enum { raid, charge };
const FLANKS = std.enums.values(plans.Flank).len;
/// More than a file can claim and still be believed.
const COUNT_MAX: u32 = 1_000_000;
/// All that a herd can know at the start of a level.
pub const SKILL_MAX: u32 = 4;
const ALL: u16 = (1 << limits.HUNT_LEVELS) - 1;
const KILLS_PER_SKILL: u32 = 25;
const FILE_BYTES_MAX: u32 = 4096;
const FOLDER = "Library/Application Support/frag";
const FILE = "herd.zon";

/// The same as in the file, which has no room for a length.
const Saved = struct {
    levels: u32 = 0,
    wins: u32 = 0,
    kills: u32 = 0,
    raids: [FLANKS]Tally = @splat(.{}),
    charges: [FLANKS]Tally = @splat(.{}),
    plan: []const u8 = "",
    beaten: u16 = 0,
};

pub const Memory = struct {
    /// Levels played, and those the herd won.
    levels: u32 = 0,
    wins: u32 = 0,
    /// Hogs lost in all of them.
    kills: u32 = 0,
    /// By flank.
    raids: [FLANKS]Tally = @splat(.{}),
    charges: [FLANKS]Tally = @splat(.{}),
    /// The model's advice to itself.
    plan: [limits.MAX_ADVISER_REASON_BYTES]u8 = @splat(0),
    plan_len: u32 = 0,
    /// The levels that the hunters have won, a bit for each from the first. It
    /// is kept here because a hunt is long, and a phone may end the app.
    beaten: u16 = 0,
    /// Set by every change, cleared by whoever saves it.
    changed: bool = false,

    /// Lessons that every hog of a new level has already had.
    pub fn skill(self: *const Memory) u32 {
        assert(self.wins <= self.levels);
        return @min(self.levels + self.kills / KILLS_PER_SKILL, SKILL_MAX);
    }

    pub fn planText(self: *const Memory) []const u8 {
        assert(self.plan_len <= self.plan.len);
        return self.plan[0..self.plan_len];
    }

    pub fn setPlan(self: *Memory, text: []const u8) void {
        assert(text.len <= self.plan.len);
        self.plan = @splat(0);
        @memcpy(self.plan[0..text.len], text);
        self.plan_len = @intCast(text.len);
        self.changed = true;
    }

    /// An attack is over. One from both sides counts for each.
    pub fn note(self: *Memory, attack: Attack, flanks: []const plans.Flank, result: struct { gained: u32, lost: u32 }) void {
        assert(flanks.len > 0);
        const tallies = if (attack == .raid) &self.raids else &self.charges;
        for (flanks) |flank| tallies[@backingInt(flank)].add(result.gained, result.lost);
        self.changed = true;
    }

    pub fn closeLevel(self: *Memory, result: struct { won: bool, kills: u32 }) void {
        self.levels = @min(self.levels + 1, COUNT_MAX);
        self.wins = @min(self.wins + @intFromBool(result.won), self.levels);
        self.kills = @min(self.kills + result.kills, COUNT_MAX);
        self.changed = true;
        assert(self.levels > 0);
    }

    /// The hunters have won a level. Returns whether it was the last they missed.
    pub fn beat(self: *Memory, level: u32) bool {
        assert(level >= 1);
        assert(level <= limits.HUNT_LEVELS);
        const bit = @as(u16, 1) << @intCast(level - 1);
        if (self.beaten & bit != 0) return false;
        self.beaten |= bit;
        self.changed = true;
        return self.allBeaten();
    }

    pub fn allBeaten(self: *const Memory) bool {
        assert(self.beaten & ~ALL == 0);
        return self.beaten == ALL;
    }

    /// A new level: what is long past counts for less. Without this the herd
    /// would never again try what failed once, and the hunter may have changed.
    pub fn fade(self: *Memory) void {
        for ([_]*[FLANKS]Tally{ &self.raids, &self.charges }) |tallies| for (tallies) |*tally| tally.fade();
        self.changed = true;
        assert(self.wins <= self.levels);
    }

    /// Whether charging the stand has been a waste of hogs lately.
    pub fn chargesFail(self: *const Memory) bool {
        var tried: u32 = 0;
        var gained: u32 = 0;
        for (&self.charges) |*tally| {
            tried += tally.tried;
            gained += tally.gained;
        }
        assert(tried <= FLANKS * COUNT_MAX);
        return tried >= 4 and gained == 0;
    }
};

/// What the herd remembers, or nothing if there is no file or a broken one.
pub fn load(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, home: []const u8) !Memory {
    assert(home.len > 0);
    const path = try std.fmt.allocPrint(arena, "{s}/" ++ FOLDER ++ "/" ++ FILE, .{home});
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(FILE_BYTES_MAX)) catch |err| {
        if (err != error.FileNotFound) std.debug.print("warning: cannot read {s}: {s}\n", .{ path, @errorName(err) });
        return .{};
    };
    return parse(gpa, arena, try arena.dupeSentinel(u8, bytes, 0)) catch |err| {
        std.debug.print("warning: {s}: {s}. The herd starts anew\n", .{ path, @errorName(err) });
        return .{};
    };
}

fn parse(gpa: std.mem.Allocator, arena: std.mem.Allocator, source: [:0]const u8) !Memory {
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const saved = try std.zon.parse.fromSlice(Saved, .{ .gpa = gpa, .arena = arena, .source = source, .diagnostics = &diagnostics, .ignore_unknown_fields = true });
    if (saved.levels > COUNT_MAX or saved.wins > saved.levels or saved.kills > COUNT_MAX or saved.beaten & ~ALL != 0) return error.BadCount;
    for ([_]*const [FLANKS]Tally{ &saved.raids, &saved.charges }) |tallies| for (tallies) |tally| {
        if (tally.tried > FADE_AFTER or tally.gained > COUNT_MAX or tally.lost > COUNT_MAX) return error.BadCount;
    };
    var self: Memory = .{ .levels = saved.levels, .wins = saved.wins, .kills = saved.kills, .raids = saved.raids, .charges = saved.charges, .beaten = saved.beaten };
    if (saved.plan.len > self.plan.len) return error.PlanTooLong;
    // It goes back into a prompt and onto the terminal.
    for (saved.plan) |char| if (!std.ascii.isPrint(char)) return error.BadPlan;
    self.setPlan(saved.plan);
    self.changed = false;
    return self;
}

/// Allocates nothing, because this happens while the game runs.
pub fn save(io: std.Io, home: []const u8, self: *const Memory) !void {
    assert(home.len > 0);
    const base = try std.Io.Dir.cwd().openDir(io, home, .{});
    defer base.close(io);

    var folder = try base.createDirPathOpen(io, FOLDER, .{});
    defer folder.close(io);

    var buffer: [FILE_BYTES_MAX]u8 = undefined;
    try folder.writeFile(io, .{ .sub_path = FILE, .data = try write(&buffer, self) });
}

fn write(buffer: []u8, self: *const Memory) ![]const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    const saved: Saved = .{ .levels = self.levels, .wins = self.wins, .kills = self.kills, .raids = self.raids, .charges = self.charges, .plan = self.planText(), .beaten = self.beaten };
    try std.zon.stringify.serialize(saved, .{}, &writer);
    try writer.writeByte('\n');
    assert(writer.buffered().len > 1);
    return writer.buffered();
}

const testing = std.testing;

test "hog memory: what was written is read back, quotes and all, and a broken file is refused" {
    var memory: Memory = .{};
    memory.closeLevel(.{ .won = true, .kills = 9 });
    memory.note(.raid, &.{.east}, .{ .gained = 2, .lost = 1 });
    memory.note(.charge, &.{ .west, .east }, .{ .gained = 0, .lost = 3 });
    memory.setPlan("Raid \"east\" first \\ then hide");
    try testing.expect(!memory.beat(3));
    var buffer: [FILE_BYTES_MAX]u8 = undefined;
    var storage = std.heap.ArenaAllocator.init(testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const text = try write(&buffer, &memory);
    const back = try parse(testing.allocator, arena, try arena.dupeSentinel(u8, text, 0));
    memory.changed = false;
    try testing.expectEqualDeep(memory, back);
    try testing.expectEqual(2, back.raids[@backingInt(plans.Flank.east)].gained);
    try testing.expectEqual(0, back.raids[@backingInt(plans.Flank.west)].tried);

    const newer = try parse(testing.allocator, arena, ".{ .levels = 3, .wins = 1, .ambushes = .{ 4, 5 } }");
    try testing.expectEqual(3, newer.levels);

    try testing.expectError(error.BadCount, parse(testing.allocator, arena, ".{ .levels = 1, .wins = 2 }"));
    try testing.expectError(error.BadPlan, parse(testing.allocator, arena, ".{ .plan = \"a\\nb\" }"));
    try testing.expectError(error.ParseZon, parse(testing.allocator, arena, ".{ .levels = "));
}

test "hog memory: skill grows with levels and losses up to a limit" {
    var memory: Memory = .{};
    try testing.expectEqual(0, memory.skill());
    memory.closeLevel(.{ .won = false, .kills = 3 });
    try testing.expectEqual(1, memory.skill());
    memory.closeLevel(.{ .won = false, .kills = 22 });
    try testing.expectEqual(3, memory.skill());
    for (0..40) |_| memory.closeLevel(.{ .won = true, .kills = 20 });
    try testing.expectEqual(SKILL_MAX, memory.skill());
}

test "hog memory: a herd that gave up charging tries again on the next level" {
    var memory: Memory = .{};
    for (0..4) |_| memory.note(.charge, &.{.east}, .{ .gained = 0, .lost = 3 });
    try testing.expect(memory.chargesFail());
    memory.fade();
    try testing.expect(!memory.chargesFail());
    // Two more failures are enough to give up again.
    for (0..2) |_| memory.note(.charge, &.{.west}, .{ .gained = 0, .lost = 3 });
    try testing.expect(memory.chargesFail());
}

test "hog memory: the record fades, so a side that stopped working loses its name" {
    var tally: Tally = .{};
    for (0..12) |_| tally.add(2, 0);
    try testing.expect(tally.worth() > 10);
    for (0..24) |_| tally.add(0, 2);
    try testing.expect(tally.worth() < 0.5);
}
