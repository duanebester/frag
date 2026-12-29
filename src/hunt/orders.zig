//! What the herd does together, and who says so.
//!
//! Boars start out naive and only forage. Every boar the hunter kills teaches
//! the rest something: first to hide behind the bales, then to band together
//! out of sight and rush the hunter. `Leader` holds the order in force. A
//! language model may choose it (`counsel.zig`), but only from what the herd
//! has learned, and the rules here choose when the model is slow or missing.

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");
const vitals = @import("../sim/health.zig");

const HZ = limits.SIM_HZ;
/// Boars killed before the herd hides, and before it bands together.
const LESSONS_TO_HIDE: u32 = 1;
const LESSONS_TO_BAND: u32 = 3;
/// Fewer than this do not dare to charge.
pub const BAND_MIN: u32 = 3;
/// A charge with fewer left than this breaks off, and so does a long one.
const CHARGE_LEFT_MIN: u32 = 2;
const CHARGE_TICKS: u32 = 25 * HZ;
/// Between two charges the hunter gets time to reload and heal.
const REST_TICKS: u32 = 20 * HZ;
/// How long a band waits for its last boars, and how long for enough.
const LATE_TICKS: u32 = 15 * HZ;
const GATHER_TICKS: u32 = 45 * HZ;
/// A shot this recent keeps the herd in cover. After the longer time without
/// one it goes back to eating.
const ALARM_S: f32 = 10;
const CALM_S: f32 = 25;
/// The rules take over when the model has said nothing for this long.
const SILENCE_TICKS: u32 = 15 * HZ;

pub const Kind = enum { forage, hide, gather, charge };
/// Which rows of bales to gather behind, as the hunter sees them from the
/// stand.
pub const Side = enum { west, east, both };
pub const Order = struct { kind: Kind, side: Side };
pub const Kinds = std.EnumSet(Kind);

/// What the herd knows when it decides.
pub const Sight = struct {
    tick: u32,
    living: u32,
    /// In their place behind a bale.
    ready: u32,
    charging: u32,
    /// Boars killed in this round.
    lessons: u32,
    /// Since the hunter's last shot.
    quiet_s: f32,
    hunter_hp: u16,
    hunter_on_stand: bool,
    /// Zero is east, a quarter turn is north.
    hunter_yaw: f32,
    night: f32,
};

pub const Leader = struct {
    order: Order,
    /// The tick of the order.
    since: u32,
    /// The herd does not gather before this tick.
    rested: u32,
    /// The tick of the model's last order, or null without one.
    guided: ?u32,

    pub fn initInPlace(self: *Leader, tick: u32) void {
        self.order = .{ .kind = .forage, .side = .both };
        self.since = tick;
        self.rested = tick;
        self.guided = null;
        assert(self.order.kind == .forage);
    }

    /// The orders that make sense now. The model picks from the same ones.
    pub fn allowed(self: *const Leader, sight: *const Sight) Kinds {
        assert(sight.ready <= sight.living);
        var kinds = Kinds.initOne(.forage);
        // With the hunter down there is nothing to fear.
        if (sight.hunter_hp == 0) return kinds;
        if (sight.lessons >= LESSONS_TO_HIDE) kinds.insert(.hide);
        if (sight.lessons >= LESSONS_TO_BAND and sight.living >= BAND_MIN and sight.tick >= self.rested) kinds.insert(.gather);
        if (self.order.kind == .gather and sight.ready >= BAND_MIN) kinds.insert(.charge);
        assert(kinds.contains(.forage));
        return kinds;
    }

    /// Settle the order for now. `advice` is a fresh one from the model.
    /// Returns whether the order changed.
    pub fn decide(self: *Leader, sight: *const Sight, advice: ?Order) bool {
        assert(sight.tick >= self.since);
        const before = self.order;
        if (self.order.kind == .charge) {
            // Nobody calls off a charge halfway but the boars themselves.
            const spent = sight.charging < CHARGE_LEFT_MIN or sight.tick - self.since >= CHARGE_TICKS;
            if (!spent and sight.hunter_hp > 0) return false;
            self.rested = sight.tick + REST_TICKS;
            self.give(.{ .kind = if (sight.hunter_hp > 0) .hide else .forage, .side = self.order.side }, sight.tick);
            return true;
        }
        const kinds = self.allowed(sight);
        if (advice) |wanted| if (kinds.contains(wanted.kind)) {
            self.guided = sight.tick;
            self.give(wanted, sight.tick);
        };
        const guided = if (self.guided) |tick| sight.tick - tick < SILENCE_TICKS else false;
        if (!guided or !kinds.contains(self.order.kind)) self.give(self.plan(sight, kinds), sight.tick);
        assert(kinds.contains(self.order.kind));
        return !std.meta.eql(before, self.order);
    }

    fn give(self: *Leader, order: Order, tick: u32) void {
        assert(tick >= self.since);
        if (std.meta.eql(order, self.order)) return;
        // The same order for another side starts over, except that a charge
        // comes from wherever the band is.
        self.order = order;
        self.since = tick;
    }

    /// The order without a model.
    fn plan(self: *Leader, sight: *const Sight, kinds: Kinds) Order {
        assert(self.order.kind != .charge);
        const side = self.order.side;
        const held = sight.tick - self.since;
        if (self.order.kind == .gather and kinds.contains(.gather)) {
            const complete = sight.ready == sight.living or held >= LATE_TICKS;
            if (complete and kinds.contains(.charge)) return .{ .kind = .charge, .side = side };
            if (held < GATHER_TICKS) return self.order;
            self.rested = sight.tick + REST_TICKS;
            return .{ .kind = .hide, .side = side };
        }
        if (kinds.contains(.gather) and sight.tick - self.rested >= patience(sight.lessons)) return .{ .kind = .gather, .side = blindSide(sight) };
        if (!kinds.contains(.hide)) return .{ .kind = .forage, .side = side };
        if (sight.quiet_s < ALARM_S) return .{ .kind = .hide, .side = side };
        if (self.order.kind == .hide and sight.quiet_s < CALM_S) return self.order;
        return .{ .kind = .forage, .side = side };
    }
};

/// The more of them died, the sooner they band together.
fn patience(lessons: u32) u32 {
    assert(lessons >= LESSONS_TO_BAND);
    const seconds: u32 = 25 - 4 * @as(u32, @min(lessons, 5));
    assert(seconds >= 5);
    return seconds * HZ;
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
    assert(sight.night >= 0);
    try writer.print("{d} boars live, {d} of them in cover. The hunter has killed {d}. ", .{ sight.living, sight.ready, sight.lessons });
    try writer.print("Your order for the last {d} seconds: {s}, side {s}. ", .{ (sight.tick - self.since) / HZ, @tagName(self.order.kind), @tagName(self.order.side) });
    const compass = [_][]const u8{ "east", "north-east", "north", "north-west", "west", "south-west", "south", "south-east" };
    const turn: i32 = @intFromFloat(@round(sight.hunter_yaw / (std.math.pi / 4.0)));
    try writer.print("The hunter is {s}, looks {s}, ", .{ if (sight.hunter_on_stand) "up on the stand" else "down in the field", compass[@intCast(@mod(turn, 8))] });
    try writer.print("{s} and last shot {d:.0} seconds ago. ", .{ if (sight.hunter_hp == vitals.MAX_HP) "is unhurt" else "is wounded", @min(sight.quiet_s, 999) });
    try writer.print("It is {s}.", .{if (sight.night < 0.3) "dusk" else if (sight.night < 0.9) "getting dark" else "night"});
    // The schema holds the model to these, but it cannot read the schema.
    try writer.writeAll(" Possible now:");
    var kinds = self.allowed(sight).iterator();
    while (kinds.next()) |kind| try writer.print(" {s}", .{@tagName(kind)});
}

const testing = std.testing;

/// Nothing going on: a hunter who looks north and has just shot.
const quiet_sight: Sight = .{ .tick = 100 * HZ, .living = 5, .ready = 0, .charging = 0, .lessons = 0, .quiet_s = 1, .hunter_hp = vitals.MAX_HP, .hunter_on_stand = true, .hunter_yaw = std.math.pi / 2.0, .night = 0 };

test "herd: it learns to hide from the first loss, and to band together from the third" {
    const Case = struct { lessons: u32, living: u32, wanted: Kind };
    for ([_]Case{
        .{ .lessons = 0, .living = 5, .wanted = .forage },
        .{ .lessons = 1, .living = 5, .wanted = .hide },
        .{ .lessons = 2, .living = 5, .wanted = .hide },
        .{ .lessons = 3, .living = 5, .wanted = .gather },
        .{ .lessons = 3, .living = 2, .wanted = .hide },
    }) |case| {
        var leader: Leader = undefined;
        leader.initInPlace(0);
        var sight = quiet_sight;
        sight.lessons = case.lessons;
        sight.living = case.living;
        _ = leader.decide(&sight, null);
        try testing.expectEqual(case.wanted, leader.order.kind);
        // The model cannot skip a lesson either.
        const early = leader.decide(&sight, .{ .kind = .charge, .side = .west });
        try testing.expect(!early);
    }
}

test "herd: a band charges together, breaks off when it is spent, and rests" {
    var leader: Leader = undefined;
    leader.initInPlace(0);
    var sight = quiet_sight;
    sight.lessons = 3;
    // The hunter looks east, so they come from the west.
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
    try testing.expect(leader.decide(&sight, null));
    try testing.expectEqual(.hide, leader.order.kind);
    sight.tick += REST_TICKS - 1;
    try testing.expect(!leader.allowed(&sight).contains(.gather));
    sight.tick += 1;
    try testing.expect(leader.allowed(&sight).contains(.gather));

    leader.order.kind = .charge;
    sight.charging = 5;
    sight.hunter_hp = 0;
    try testing.expect(leader.decide(&sight, null));
    try testing.expectEqual(.forage, leader.order.kind);
}

test "herd: the model's order stands until it falls silent" {
    var leader: Leader = undefined;
    leader.initInPlace(0);
    var sight = quiet_sight;
    sight.lessons = 3;
    // The rules would gather.
    try testing.expect(!leader.decide(&sight, .{ .kind = .forage, .side = .both }));
    sight.tick += SILENCE_TICKS - 1;
    try testing.expect(!leader.decide(&sight, null));
    sight.tick += 1;
    try testing.expect(leader.decide(&sight, null));
    try testing.expectEqual(.gather, leader.order.kind);
}
