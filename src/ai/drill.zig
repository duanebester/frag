//! A drill: the bots run a fixed path together, over and over, and nobody
//! shoots.
//!
//! It shows whether bots do what the director tells them. The orders take
//! the same way as in a match, from the director through the squad to each
//! bot. A bot counts as arrived only when it stands in the place itself, so
//! the times do not rest on the bot's word.

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");
const pathing = @import("routes.zig");
const plays = @import("plays.zig");
const squads = @import("squad.zig");
const tactics = @import("tactics.zig");

const HZ = limits.SIM_HZ;
pub const MAX_LEGS: u32 = 16;
/// Whoever is not there by now is reported missing and the rest move on.
/// Orders must outlive it, or bots would wander off before the next one.
const LEG_TICKS: u32 = 14 * HZ;

comptime {
    assert(LEG_TICKS + 2 * HZ <= plays.ORDER_TICKS);
}

/// How long each bot took over a leg, or null if it never got there.
pub const Report = struct {
    lane: u32,
    ticks: [squads.MAX_MEMBERS]?u32,
    count: u32,
};

pub const Leg = struct {
    lane: u32,
    /// The leg before this one. Null at the very start.
    done: ?Report,
};

pub const Drill = struct {
    /// Indexes into `tactics.Ground.lanes`.
    path: [MAX_LEGS]u32,
    count: u32,
    index: u32,
    /// Tick the current leg was ordered, or null before the first.
    began: ?u32,
    arrived: [squads.MAX_MEMBERS]?u32,

    /// Read a path such as "bridge,tunnel,plaza".
    pub fn parse(text: []const u8, ground: *const tactics.Ground) error{ UnknownPlace, TooManyPlaces }!Drill {
        assert(ground.lane_count > 0);
        var self: Drill = .{ .path = @splat(0), .count = 0, .index = 0, .began = null, .arrived = @splat(null) };
        var names = std.mem.splitScalar(u8, text, ',');
        while (names.next()) |name| {
            if (self.count == MAX_LEGS) return error.TooManyPlaces;
            self.path[self.count] = laneNamed(ground, std.mem.trim(u8, name, " ")) orelse return error.UnknownPlace;
            self.count += 1;
        }
        assert(self.count > 0); // Splitting gives at least one name.
        return self;
    }

    /// Call once per state. Returns the next leg when it is time for one.
    pub fn next(self: *Drill, state: *const plays.State, ground: *const tactics.Ground) ?Leg {
        assert(self.count > 0);
        assert(self.index < self.count);
        const began = self.began orelse {
            self.began = state.tick;
            return .{ .lane = self.path[0], .done = null };
        };
        const lane = self.path[self.index];
        const zone = @as(u64, 1) << @intCast(ground.lanes[lane]);
        var missing: u32 = 0;
        for (state.bots[0..state.bot_count], self.arrived[0..state.bot_count]) |*bot, *arrived| {
            const there = bot.hp > 0 and bot.ready and pathing.zonesAt(ground.map, bot.position) & zone != 0;
            if (arrived.* == null and there) arrived.* = state.tick - began;
            missing += @intFromBool(arrived.* == null);
        }
        if (missing > 0 and state.tick - began < LEG_TICKS) return null;
        const report: Report = .{ .lane = lane, .ticks = self.arrived, .count = state.bot_count };
        self.arrived = @splat(null);
        self.index = (self.index + 1) % self.count;
        self.began = state.tick;
        return .{ .lane = self.path[self.index], .done = report };
    }
};

fn laneNamed(ground: *const tactics.Ground, name: []const u8) ?u32 {
    assert(ground.lane_count <= tactics.MAX_LANES);
    for (ground.lanes[0..ground.lane_count], 0..) |zone, lane| {
        assert(zone < ground.map.zones.len);
        if (std.mem.eql(u8, ground.map.zones[zone].name, name)) return @intCast(lane);
    }
    return null;
}
