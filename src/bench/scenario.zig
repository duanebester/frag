//! What must happen in a VOPR match, as data.
//!
//! A scenario is a short list of steps that every player performs
//! together. The seed decides the rest: how many players, their routes,
//! and what the network does to them. There are no loops or conditions on
//! purpose, so a failing match reads top to bottom. As a ZON file:
//!
//!     .{
//!         .map = "skyline",
//!         .clients = .{ .min = 2, .max = 7 },
//!         .steps = .{
//!             .{ .go_to = "bridge" },
//!             .{ .fight = .{ .seconds = 10 } },
//!         },
//!         .must_visit = .{ "bridge", "underpass" },
//!     }

const std = @import("std");
const assert = std.debug.assert;

const geom = @import("../geom/comptime.zig");
const limits = @import("../limits.zig");

/// Most clients one match can run: a snapshot holds them and the host.
pub const MAX_CLIENTS: u32 = limits.MAX_PLAYERS - 1;
/// Most a match runs unless told otherwise: with the host, the bot soak's
/// 8 players. Enough to exercise per-peer state without making a seed slow.
const DEFAULT_CLIENTS_MAX: u32 = 7;
pub const MAX_STEPS: u32 = 16;
const MAX_FIGHT_SECONDS: f32 = 3600;

pub const Step = union(enum) {
    /// Hold fire and walk to a zone. Ends when every player has been
    /// there, and fails the match if someone never makes it.
    go_to: []const u8,
    /// Roam the whole map, shooting at whoever is nearest.
    fight: struct { seconds: f32 },
};

pub const Scenario = struct {
    /// Built-in map name or path to a map file. Null plays the caller's.
    map: ?[]const u8 = null,
    clients: struct { min: u32, max: u32 } = .{ .min = 1, .max = DEFAULT_CLIENTS_MAX },
    /// `messy` lets people come late, crash, drop out and return, on a
    /// network that also damages packets (`bench/crowd.zig`).
    connections: enum { steady, messy } = .steady,
    steps: []const Step,
    /// Zones somebody must enter during a batch. Null means all of them.
    must_visit: ?[]const []const u8 = null,

    /// Check everything the file could get wrong against the map it plays
    /// on, so a misspelt zone fails here and not halfway through a match.
    pub fn validate(self: *const Scenario, map: *const geom.BakedMap) error{
        BadClientCount,
        BadStepCount,
        BadFightLength,
        UnknownZone,
        MessyGoTo,
    }!void {
        if (self.clients.min < 1 or self.clients.max > MAX_CLIENTS) return error.BadClientCount;
        if (self.clients.min > self.clients.max) return error.BadClientCount;
        if (self.steps.len == 0 or self.steps.len > MAX_STEPS) return error.BadStepCount;
        for (self.steps) |step| switch (step) {
            .go_to => |name| {
                if (zoneIndex(map, name) == null) return error.UnknownZone;
                // It waits for everyone, and somebody is always missing.
                if (self.connections == .messy) return error.MessyGoTo;
            },
            .fight => |fight| {
                // Written so that NaN fails too.
                if (fight.seconds > 0 and fight.seconds <= MAX_FIGHT_SECONDS) {} else return error.BadFightLength;
            },
        };
        for (self.must_visit orelse &.{}) |name| {
            if (zoneIndex(map, name) == null) return error.UnknownZone;
        }
        assert(self.clients.min <= self.clients.max);
        assert(self.steps.len <= MAX_STEPS);
    }
};

/// Read a scenario. Strings and steps live in `arena`. On
/// `error.ParseZon`, `diagnostics` says which line is wrong and why.
pub fn parse(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    source: [:0]const u8,
    diagnostics: *std.zon.parse.Diagnostics,
) !Scenario {
    return std.zon.parse.fromSlice(Scenario, .{
        .gpa = gpa,
        .arena = arena,
        .source = source,
        .diagnostics = diagnostics,
    });
}

pub fn zoneIndex(map: *const geom.BakedMap, name: []const u8) ?u32 {
    assert(map.zones.len <= limits.MAX_MAP_ZONES);
    for (map.zones, 0..) |zone, index| {
        if (std.mem.eql(u8, zone.name, name)) return @intCast(index);
    }
    return null;
}

test "scenario: parses the documented form and rejects what a map cannot play" {
    const testing = std.testing;
    const map = &@import("../maps/arena.zig").map;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const scenario = try parse(testing.allocator, arena.allocator(),
        \\.{
        \\    .map = "arena",
        \\    .clients = .{ .min = 2, .max = 5 },
        \\    .steps = .{ .{ .go_to = "catwalk" }, .{ .fight = .{ .seconds = 10 } } },
        \\    .must_visit = .{ "catwalk", "south" },
        \\}
    , &diagnostics);
    try scenario.validate(map);
    try testing.expectEqualStrings("catwalk", scenario.steps[0].go_to);
    try testing.expectEqual(@as(f32, 10), scenario.steps[1].fight.seconds);
    try testing.expectEqual(@as(u32, 5), scenario.clients.max);

    const fight = [_]Step{.{ .fight = .{ .seconds = 1 } }};
    const Case = struct { anyerror, Scenario };
    const cases = [_]Case{
        .{ error.UnknownZone, Scenario{ .steps = &.{.{ .go_to = "catwolk" }} } },
        .{ error.MessyGoTo, Scenario{ .steps = &.{.{ .go_to = "catwalk" }}, .connections = .messy } },
        .{ error.UnknownZone, Scenario{ .steps = &fight, .must_visit = &.{"nowhere"} } },
        .{ error.BadStepCount, Scenario{ .steps = &.{} } },
        .{ error.BadFightLength, Scenario{ .steps = &.{.{ .fight = .{ .seconds = 0 } }} } },
        .{ error.BadFightLength, Scenario{ .steps = &.{.{ .fight = .{ .seconds = std.math.nan(f32) } }} } },
        .{ error.BadClientCount, Scenario{ .steps = &fight, .clients = .{ .min = 0, .max = 2 } } },
        .{ error.BadClientCount, Scenario{ .steps = &fight, .clients = .{ .min = 3, .max = 2 } } },
        .{ error.BadClientCount, Scenario{ .steps = &fight, .clients = .{ .min = 1, .max = MAX_CLIENTS + 1 } } },
    };
    for (cases) |case| try testing.expectError(case[0], case[1].validate(map));
}
