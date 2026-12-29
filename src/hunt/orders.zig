//! What the herd does together, and who says so.
//!
//! Hogs start out naive: they forage, and now and then one rams what it
//! happens to find. Every hog the hunter kills teaches the rest something:
//! first to hide behind the bales, then to raid the farm together, then to
//! band together out of sight and rush the hunter. What a herd learned on one
//! level it still knows on the next (`memory.zig`).
//!
//! `Leader` holds the order in force. A language model may choose it
//! (`counsel.zig`), but only from what the herd has learned, and the rules here
//! choose when the model is slow or missing.

const std = @import("std");
const assert = std.debug.assert;

const farms = @import("farm.zig");
const limits = @import("../limits.zig");
const memories = @import("memory.zig");
const plans = @import("plan.zig");
const vitals = @import("../sim/health.zig");

const HZ = limits.SIM_HZ;
/// Lessons before the herd hides, raids, and bands together.
const LESSONS_TO_HIDE: u32 = 1;
const LESSONS_TO_RAID: u32 = 2;
const LESSONS_TO_BAND: u32 = 3;
/// Fewer than this do not dare to raid, or to charge.
const RAID_MIN: u32 = 2;
pub const BAND_MIN: u32 = 3;
/// Alone, a hog can neither raid nor band together. It goes for the hunter,
/// or he would search for it for minutes.
const LAST_STAND: u32 = RAID_MIN - 1;
/// A raid breaks off after this many losses or wrecks, or this long. Without
/// a limit on wrecks one good raid would end a level in half a minute.
const RAID_LOSSES: u32 = 3;
const RAID_WRECKS: u32 = 2;
const RAID_TICKS: u32 = 35 * HZ;
/// A charge goes on until its last hog falls, but not for longer than this.
const CHARGE_TICKS: u32 = 25 * HZ;
/// Between two attacks the hunter gets time to reload and heal.
const REST_TICKS: u32 = 20 * HZ;
/// On foot the hunter sees little of the farm, so a raid follows this soon
/// after he has left the stand and the herd has rested.
const ABSENT_TICKS: u32 = 4 * HZ;
/// How long a band waits for its last hogs, and how long for enough.
const LATE_TICKS: u32 = 15 * HZ;
const GATHER_TICKS: u32 = 45 * HZ;
/// A shot this recent keeps the herd in cover. After the longer time without
/// one it goes back to eating.
const ALARM_S: f32 = 10;
const CALM_S: f32 = 25;
/// The rules take over when the model has said nothing for this long.
const SILENCE_TICKS: u32 = 15 * HZ;
/// The model may wait this long for a good moment to attack, and no longer. A
/// hog that is shot stays dead, so it likes to hide the last ones for good.
const STALL_TICKS: u32 = 90 * HZ;
/// A side has to be this many times better than the one the hunter leaves
/// open before the herd attacks under his eyes.
const MUCH_BETTER: f32 = 2;

pub const Kind = enum { forage, hide, raid, gather, charge };
/// Which side of the field to gather or raid on, as the hunter sees it from
/// the stand.
pub const Side = enum {
    west,
    east,
    both,

    pub fn flanks(self: Side) []const plans.Flank {
        return switch (self) {
            .west => &.{.west},
            .east => &.{.east},
            .both => &.{ .west, .east },
        };
    }

    pub fn covers(self: Side, flank: plans.Flank) bool {
        return std.mem.findScalar(plans.Flank, self.flanks(), flank) != null;
    }
};
pub const Order = struct { kind: Kind, side: Side };
pub const Kinds = std.EnumSet(Kind);

/// What the herd knows when it decides.
pub const Sight = struct {
    tick: u32,
    living: u32,
    /// In their place behind a bale.
    ready: u32,
    charging: u32,
    /// What the herd has learned, on this level and before it.
    lessons: u32,
    /// Hogs killed on this level.
    kills: u32,
    /// Goods that still stand, by flank.
    standing: [2]u32,
    wrecked: u32,
    /// Since the hunter's last shot.
    quiet_s: f32,
    hunter_hp: u16,
    hunter_on_stand: bool,
    /// Zero is east, a quarter turn is north.
    hunter_yaw: f32,
    night: f32,
    memory: *const memories.Memory,

    /// Whether so few are left that they have nothing to wait for.
    fn lastStand(self: *const Sight) bool {
        assert(self.living <= limits.MAX_HOGS);
        return self.living > 0 and self.living <= LAST_STAND and self.lessons >= LESSONS_TO_BAND;
    }

    /// Whether the herd knows how to raid, and has whom and what for.
    fn mayRaid(self: *const Sight) bool {
        assert(self.standing[0] + self.standing[1] <= plans.GOODS);
        return self.lessons >= LESSONS_TO_RAID and self.living >= RAID_MIN and self.standing[0] + self.standing[1] > 0;
    }
};

pub const Leader = struct {
    order: Order,
    /// The tick of the order, and the kills and wrecks up to then.
    since: u32,
    kills: u32,
    wrecked: u32,
    /// The herd does not attack before this tick.
    rested: u32,
    /// The attack before, so that the next one can be of the other kind.
    last: memories.Attack,
    /// The tick of the model's last order, or null without one.
    guided: ?u32,
    /// The last one charges from wherever it is, and does not gather first.
    desperate: bool,

    pub fn initInPlace(self: *Leader, tick: u32) void {
        self.order = .{ .kind = .forage, .side = .both };
        self.since = tick;
        self.kills = 0;
        self.wrecked = 0;
        self.rested = tick;
        self.last = .charge;
        self.guided = null;
        self.desperate = false;
        assert(self.order.kind == .forage);
    }

    /// The orders that make sense now. The model picks from the same ones.
    pub fn allowed(self: *const Leader, sight: *const Sight) Kinds {
        assert(sight.ready <= sight.living);
        var kinds = Kinds.initOne(.forage);
        const down = sight.hunter_hp == 0;
        const rested = sight.tick >= self.rested;
        // With the hunter down nobody guards the farm.
        if (sight.mayRaid() and (rested or down)) kinds.insert(.raid);
        if (down) return kinds;
        if (sight.lessons >= LESSONS_TO_HIDE) kinds.insert(.hide);
        if (sight.lessons >= LESSONS_TO_BAND and sight.living >= BAND_MIN and rested) kinds.insert(.gather);
        if (self.order.kind == .gather and sight.ready >= BAND_MIN) kinds.insert(.charge);
        assert(kinds.contains(.forage));
        return kinds;
    }

    pub fn attacking(self: *const Leader) bool {
        return self.order.kind == .raid or self.order.kind == .charge;
    }

    /// Settle the order for now. `advice` is a fresh one from the model.
    /// Returns whether the order changed.
    pub fn decide(self: *Leader, sight: *const Sight, advice: ?Order) bool {
        assert(sight.tick >= self.since);
        const before = self.order;
        self.desperate = sight.lastStand();
        if (self.desperate) {
            self.give(.{ .kind = if (sight.hunter_hp == 0) .raid else .charge, .side = .both }, sight);
            return !std.meta.eql(before, self.order);
        }
        if (self.attacking()) {
            // Nobody calls off an attack halfway but the hogs themselves.
            if (!self.spent(sight)) return false;
            const down = sight.hunter_hp == 0;
            self.rested = if (down) sight.tick else sight.tick + REST_TICKS;
            const next: Kind = if (!down) .hide else if (sight.mayRaid()) .raid else .forage;
            self.give(.{ .kind = next, .side = if (next == .raid) .both else self.order.side }, sight);
            return !std.meta.eql(before, self.order);
        }
        const kinds = self.allowed(sight);
        const overdue = kinds.contains(.raid) and sight.tick -| self.rested >= STALL_TICKS;
        if (advice) |wanted| if (kinds.contains(wanted.kind) and !(overdue and (wanted.kind == .hide or wanted.kind == .forage))) {
            self.guided = sight.tick;
            self.give(wanted, sight);
        };
        const guided = if (self.guided) |tick| !overdue and sight.tick - tick < SILENCE_TICKS else false;
        if (!guided or !kinds.contains(self.order.kind)) self.give(self.plan(sight, kinds), sight);
        assert(kinds.contains(self.order.kind));
        return !std.meta.eql(before, self.order);
    }

    /// Whether the attack has run its course.
    fn spent(self: *const Leader, sight: *const Sight) bool {
        assert(self.attacking());
        assert(sight.kills >= self.kills);
        const held = sight.tick - self.since;
        const down = sight.hunter_hp == 0;
        if (self.order.kind == .charge) return down or sight.charging == 0 or held >= CHARGE_TICKS;
        if (sight.living == 0 or sight.standing[0] + sight.standing[1] == 0) return true;
        assert(sight.wrecked >= self.wrecked);
        return !down and (sight.kills - self.kills >= RAID_LOSSES or sight.wrecked - self.wrecked >= RAID_WRECKS or held >= RAID_TICKS);
    }

    fn give(self: *Leader, order: Order, sight: *const Sight) void {
        assert(sight.tick >= self.since);
        if (std.meta.eql(order, self.order)) return;
        // The same order for another side starts over, except that a charge
        // comes from wherever the band is.
        self.order = order;
        self.since = sight.tick;
        self.kills = sight.kills;
        self.wrecked = sight.wrecked;
        if (order.kind == .raid) self.last = .raid;
        if (order.kind == .charge) self.last = .charge;
    }

    /// The order without a model.
    fn plan(self: *Leader, sight: *const Sight, kinds: Kinds) Order {
        assert(!self.attacking());
        const side = self.order.side;
        const held = sight.tick - self.since;
        if (self.order.kind == .gather and kinds.contains(.gather)) {
            const complete = sight.ready == sight.living or held >= LATE_TICKS;
            if (complete and kinds.contains(.charge)) return .{ .kind = .charge, .side = side };
            if (held < GATHER_TICKS) return self.order;
            self.rested = sight.tick + REST_TICKS;
            return .{ .kind = .hide, .side = side };
        }
        if (self.nextAttack(sight, kinds)) |attack| return attack;
        if (!kinds.contains(.hide)) return .{ .kind = .forage, .side = side };
        if (sight.quiet_s < ALARM_S) return .{ .kind = .hide, .side = side };
        if (self.order.kind == .hide and sight.quiet_s < CALM_S) return self.order;
        return .{ .kind = .forage, .side = side };
    }

    /// Raids and charges take turns, so that the hunter can neither only
    /// watch the farm nor only the ramp. Null while it is no time for either.
    fn nextAttack(self: *const Leader, sight: *const Sight, kinds: Kinds) ?Order {
        const raids = kinds.contains(.raid);
        if (sight.hunter_hp == 0) return if (raids) .{ .kind = .raid, .side = .both } else null;
        const gathers = kinds.contains(.gather);
        if (!raids and !gathers) return null;
        assert(sight.tick >= self.rested);
        // Nor is there anybody on the stand to charge.
        if (raids and !sight.hunter_on_stand) {
            if (sight.tick - self.rested < ABSENT_TICKS) return null;
            return .{ .kind = .raid, .side = chooseSide(sight, &sight.memory.raids) };
        }
        const charges = gathers and (!raids or (self.last == .raid and !sight.memory.chargesFail()));
        // A charge follows a raid sooner than a raid follows a charge, while
        // enough hogs live for one.
        const wait = patience(sight.memory.skill());
        if (sight.tick - self.rested < if (charges) wait / 2 else wait) return null;
        if (charges) return .{ .kind = .gather, .side = chooseSide(sight, &sight.memory.charges) };
        return .{ .kind = .raid, .side = chooseSide(sight, &sight.memory.raids) };
    }
};

/// The more the herd learned on earlier levels, the sooner it attacks again.
/// Kills on this one do not count, or every level would soon play alike.
fn patience(skill: u32) u32 {
    assert(skill <= memories.SKILL_MAX);
    const seconds = 50 - 6 * skill;
    assert(seconds >= 26);
    return seconds * HZ;
}

/// Where the hunter is not looking, unless the other side has always paid
/// off far better.
fn chooseSide(sight: *const Sight, tallies: *const [2]memories.Tally) Side {
    const west = tallies[@backingInt(plans.Flank.west)].worth();
    const east = tallies[@backingInt(plans.Flank.east)].worth();
    assert(west > 0);
    assert(east > 0);
    if (west >= MUCH_BETTER * east) return .west;
    if (east >= MUCH_BETTER * west) return .east;
    return blindSide(sight);
}

/// Where the hunter is not looking. Both sides when they look straight ahead.
fn blindSide(sight: *const Sight) Side {
    assert(std.math.isFinite(sight.hunter_yaw));
    const east = @cos(sight.hunter_yaw);
    if (@abs(east) < 0.25) return .both;
    return if (east > 0) .west else .east;
}

/// Tell the model how things stand.
pub fn describe(self: *const Leader, sight: *const Sight, writer: *std.Io.Writer) !void {
    assert(sight.ready <= sight.living);
    assert(sight.night >= -1);
    try remember(sight.memory, writer);
    try writer.print("Now: {d} hogs live, {d} of them in cover. The hunter has killed {d} on this level, and those stay dead. ", .{ sight.living, sight.ready, sight.kills });
    try writer.print("You have wrecked {d} of the {d} farm goods you need. Still standing: {d} in the west, {d} in the east. ", .{ sight.wrecked, farms.WRECKS_TO_WIN, sight.standing[0], sight.standing[1] });
    // "For the last 0 seconds" read as a countdown to the model, which then hid.
    try writer.print("Your current order is {s}, side {s}, given {d} seconds ago. ", .{ @tagName(self.order.kind), @tagName(self.order.side), (sight.tick - self.since) / HZ });
    const compass = [_][]const u8{ "east", "north-east", "north", "north-west", "west", "south-west", "south", "south-east" };
    const turn: i32 = @intFromFloat(@round(sight.hunter_yaw / (std.math.pi / 4.0)));
    try writer.print("The hunter is {s}, looks {s}, ", .{ if (sight.hunter_on_stand) "up on the stand" else "down in the field", compass[@intCast(@mod(turn, 8))] });
    try writer.print("{s} and last shot {d:.0} seconds ago. ", .{ if (sight.hunter_hp == 0) "is down" else if (sight.hunter_hp == vitals.MAX_HP) "is unhurt" else "is wounded", @min(sight.quiet_s, 999) });
    try writer.print("It is {s}.", .{if (sight.night < -0.3) "day" else if (sight.night < 0.3) "dusk" else if (sight.night < 0.9) "getting dark" else "night"});
    // The schema holds the model to these, but it cannot read the schema.
    try writer.writeAll(" Possible now:");
    var kinds = self.allowed(sight).iterator();
    while (kinds.next()) |kind| try writer.print(" {s}", .{@tagName(kind)});
}

/// What earlier levels taught, for the model. Nothing on the first.
pub fn remember(memory: *const memories.Memory, writer: *std.Io.Writer) !void {
    assert(memory.wins <= memory.levels);
    if (memory.levels > 0) try writer.print("You have played {d} levels against this hunter and won {d}. ", .{ memory.levels, memory.wins });
    const Row = struct { name: []const u8, gain: []const u8, tallies: *const [2]memories.Tally };
    for ([_]Row{ .{ .name = "Raids", .gain = "goods wrecked", .tallies = &memory.raids }, .{ .name = "Charges", .gain = "times gored", .tallies = &memory.charges } }) |row| {
        for (row.tallies, std.enums.values(plans.Flank)) |*tally, flank| {
            if (tally.tried == 0) continue;
            try writer.print("{s} in the {s} so far: {d} tried, {d} {s}, {d} hogs lost. ", .{ row.name, @tagName(flank), tally.tried, tally.gained, row.gain, tally.lost });
        }
    }
    if (memory.plan_len > 0) try writer.print("Your plan from the last level: {s} ", .{memory.planText()});
}

const testing = std.testing;
const blank: memories.Memory = .{};

/// Nothing going on: a hunter who looks north and has just shot.
const quiet_sight: Sight = .{ .tick = 100 * HZ, .living = 5, .ready = 0, .charging = 0, .lessons = 0, .kills = 0, .standing = .{ 4, 4 }, .wrecked = 0, .quiet_s = 1, .hunter_hp = vitals.MAX_HP, .hunter_on_stand = true, .hunter_yaw = std.math.pi / 2.0, .night = 0, .memory = &blank };

test "herd: it learns to hide from the first loss, to raid from the second, and the model cannot skip a lesson" {
    const Case = struct { lessons: u32, living: u32, wanted: Kind };
    for ([_]Case{
        .{ .lessons = 0, .living = 5, .wanted = .forage },
        .{ .lessons = 1, .living = 5, .wanted = .hide },
        .{ .lessons = 2, .living = 5, .wanted = .raid },
        .{ .lessons = 2, .living = 1, .wanted = .hide },
        // Too few to wait for a better moment.
        .{ .lessons = 3, .living = 1, .wanted = .charge },
    }) |case| {
        var leader: Leader = undefined;
        leader.initInPlace(0);
        var sight = quiet_sight;
        sight.lessons = case.lessons;
        sight.living = case.living;
        _ = leader.decide(&sight, .{ .kind = .charge, .side = .west });
        try testing.expectEqual(case.wanted, leader.order.kind);
    }
}

test "herd: raids and charges take turns, and a raid breaks off after three losses" {
    var leader: Leader = undefined;
    leader.initInPlace(0);
    var sight = quiet_sight;
    sight.lessons = 3;
    // The hunter looks east, so they come from the west.
    sight.hunter_yaw = 0.3;
    try testing.expect(leader.decide(&sight, null));
    try testing.expectEqual(Order{ .kind = .raid, .side = .west }, leader.order);
    sight.kills = 1;
    try testing.expect(!leader.decide(&sight, .{ .kind = .hide, .side = .both }));
    sight.kills = 3;
    try testing.expect(leader.decide(&sight, null));
    try testing.expectEqual(.hide, leader.order.kind);
    sight.tick += REST_TICKS - 1;
    try testing.expect(!leader.allowed(&sight).contains(.raid));
    sight.tick += 1 + 50 * HZ;
    try testing.expect(leader.decide(&sight, null));
    try testing.expectEqual(.gather, leader.order.kind);
}

test "herd: it raids at once while the hunter is off the stand, and does not gather to charge it" {
    for ([_]bool{ true, false }) |on_stand| {
        var leader: Leader = undefined;
        leader.initInPlace(100 * HZ);
        leader.last = .raid;
        var sight = quiet_sight;
        sight.lessons = 6;
        sight.hunter_on_stand = on_stand;
        sight.tick += ABSENT_TICKS - 1;
        _ = leader.decide(&sight, null);
        try testing.expectEqual(.hide, leader.order.kind);
        sight.tick += 1;
        _ = leader.decide(&sight, null);
        try testing.expectEqual(@as(Kind, if (on_stand) .hide else .raid), leader.order.kind);
    }
}

test "herd: a raid makes off after two wrecks, but not while nobody guards the farm" {
    for ([_]u16{ vitals.MAX_HP, 0 }) |hunter_hp| {
        var leader: Leader = undefined;
        leader.initInPlace(0);
        var sight = quiet_sight;
        sight.lessons = 2;
        sight.wrecked = 1;
        try testing.expect(leader.decide(&sight, null));
        try testing.expectEqual(.raid, leader.order.kind);
        sight.wrecked = 2;
        sight.hunter_hp = hunter_hp;
        try testing.expect(!leader.decide(&sight, null));
        sight.wrecked = 3;
        _ = leader.decide(&sight, null);
        try testing.expectEqual(@as(Kind, if (hunter_hp == 0) .raid else .hide), leader.order.kind);
    }
}

test "herd: the last one charges until it falls, and plunders while the hunter is down" {
    var leader: Leader = undefined;
    leader.initInPlace(50 * HZ);
    var sight = quiet_sight;
    sight.lessons = 6;
    sight.living = 2;
    try testing.expect(leader.decide(&sight, .{ .kind = .hide, .side = .both }));
    try testing.expectEqual(.hide, leader.order.kind);
    sight.living = 1;
    try testing.expect(leader.decide(&sight, .{ .kind = .hide, .side = .both }));
    try testing.expectEqual(.charge, leader.order.kind);
    // A charge of more would have ended long ago.
    sight.tick += 3 * CHARGE_TICKS;
    try testing.expect(!leader.decide(&sight, null));
    sight.hunter_hp = 0;
    try testing.expect(leader.decide(&sight, null));
    try testing.expectEqual(.raid, leader.order.kind);
    sight.hunter_hp = vitals.MAX_HP;
    try testing.expect(leader.decide(&sight, null));
    try testing.expectEqual(.charge, leader.order.kind);
}

test "herd: a band charges together, breaks off when it is spent, and plunders once the hunter is down" {
    var leader: Leader = undefined;
    leader.initInPlace(0);
    leader.last = .raid;
    var sight = quiet_sight;
    sight.lessons = 3;
    sight.hunter_yaw = 0.3;
    _ = leader.decide(&sight, null);
    try testing.expectEqual(Order{ .kind = .gather, .side = .west }, leader.order);
    // Three of five are there. The others get some time.
    sight.ready = 3;
    sight.tick += LATE_TICKS - 1;
    try testing.expect(!leader.decide(&sight, null));
    sight.tick += 1;
    try testing.expect(leader.decide(&sight, null));
    try testing.expectEqual(.charge, leader.order.kind);
    sight.ready = 0;
    sight.charging = 2;
    try testing.expect(!leader.decide(&sight, .{ .kind = .forage, .side = .both }));
    sight.charging = 1;
    try testing.expect(!leader.decide(&sight, null));
    sight.charging = 0;
    try testing.expect(leader.decide(&sight, null));
    try testing.expectEqual(.hide, leader.order.kind);
    try testing.expect(!leader.allowed(&sight).contains(.gather));

    leader.order.kind = .charge;
    sight.charging = 5;
    sight.hunter_hp = 0;
    try testing.expect(leader.decide(&sight, null));
    try testing.expectEqual(Order{ .kind = .raid, .side = .both }, leader.order);
}

test "herd: it goes where attacks paid off, and gives up charges that never do" {
    var memory: memories.Memory = .{};
    var sight = quiet_sight;
    sight.memory = &memory;
    sight.lessons = 3;
    // He looks east, but the west has been a slaughter.
    sight.hunter_yaw = 0.3;
    memory.note(.raid, &.{.west}, .{ .gained = 0, .lost = 4 });
    memory.note(.raid, &.{.east}, .{ .gained = 2, .lost = 1 });
    var leader: Leader = undefined;
    leader.initInPlace(0);
    _ = leader.decide(&sight, null);
    try testing.expectEqual(Order{ .kind = .raid, .side = .east }, leader.order);
    leader.initInPlace(0);
    leader.last = .raid;
    for (0..4) |_| memory.note(.charge, &.{.west}, .{ .gained = 0, .lost = 3 });
    _ = leader.decide(&sight, null);
    try testing.expectEqual(.raid, leader.order.kind);
}

test "herd: a model that only hides is overruled in the end" {
    var leader: Leader = undefined;
    leader.initInPlace(0);
    var sight = quiet_sight;
    sight.lessons = 6;
    sight.living = 2;
    sight.tick = STALL_TICKS - 1;
    try testing.expect(leader.decide(&sight, .{ .kind = .hide, .side = .west }));
    try testing.expectEqual(.hide, leader.order.kind);
    sight.tick += 1;
    try testing.expect(leader.decide(&sight, .{ .kind = .hide, .side = .west }));
    try testing.expectEqual(.raid, leader.order.kind);
}

test "herd: the model's order stands until it falls silent" {
    var leader: Leader = undefined;
    leader.initInPlace(50 * HZ);
    var sight = quiet_sight;
    sight.lessons = 3;
    // The rules would raid.
    try testing.expect(!leader.decide(&sight, .{ .kind = .forage, .side = .both }));
    sight.tick += SILENCE_TICKS - 1;
    try testing.expect(!leader.decide(&sight, null));
    sight.tick += 1;
    try testing.expect(leader.decide(&sight, null));
    try testing.expectEqual(.raid, leader.order.kind);
}
