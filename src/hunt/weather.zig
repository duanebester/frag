//! The weather over a level: clear, clouded, rain or fog.
//!
//! It comes from the level's seed and its clock, like the field and the time of
//! day. So it differs from level to level, may come up or pass in the middle of
//! one, and is the same for everybody in a game without a byte sent about it.

const std = @import("std");
const assert = std.debug.assert;

const rng = @import("../core/rng.zig");

/// Each from 0 for none to 1.
pub const Weather = struct {
    /// Hides the sun or the moon, and with it all shadows.
    cloud: f32,
    rain: f32,
    mist: f32,
};

const Kind = enum { clear, clouds, rain, fog };

const none: Weather = .{ .cloud = 0, .rain = 0, .mist = 0 };

/// What each kind is like at its height.
fn heightOf(kind: Kind) Weather {
    return switch (kind) {
        .clear => none,
        .clouds => .{ .cloud = 0.9, .rain = 0, .mist = 0.1 },
        .rain => .{ .cloud = 1, .rain = 1, .mist = 0.3 },
        .fog => .{ .cloud = 0.6, .rain = 0, .mist = 1 },
    };
}

/// Share of the levels that each kind gets, in the order of `Kind`. The rest
/// is fog.
const SHARES = [_]f32{ 0.30, 0.15, 0.35 };
/// Shares of a level's time, 12 minutes. Weather comes up early, because most
/// levels end long before their time does, or it was there from the start.
const STARTS: [2]f32 = .{ -0.08, 0.10 };
const LASTS: [2]f32 = .{ 0.20, 0.80 };
/// About 20 seconds to come up, and as long to pass.
const TURN: f32 = 0.03;

/// The weather on the level of `seed` after `spent` of its time. The first
/// level, whose seed is 0, is always clear, as its field is always the same.
pub fn over(seed: u64, spent: f32) Weather {
    assert(spent >= 0);
    assert(spent <= 1);
    if (seed == 0) return none;
    // Not the numbers that the field is made of.
    var state = seed ^ 0x5EA_50ED;
    var random = rng.init(rng.splitMix64(&state));
    const kind = kindFor(rng.next_f32(&random));
    const from = rng.next_range_f32(&random, STARTS[0], STARTS[1]);
    const to = from + rng.next_range_f32(&random, LASTS[0], LASTS[1]);
    const share = std.math.clamp((spent - from) / TURN, 0, 1) * std.math.clamp((to - spent) / TURN, 0, 1);
    const most = heightOf(kind);
    return .{ .cloud = most.cloud * share, .rain = most.rain * share, .mist = most.mist * share };
}

fn kindFor(luck: f32) Kind {
    assert(luck >= 0);
    assert(luck <= 1);
    var sum: f32 = 0;
    for (SHARES, 0..) |share, index| {
        sum += share;
        if (luck < sum) return @enumFromInt(index);
    }
    return .fog;
}

const testing = std.testing;

test "hunt weather: the first level is clear, and later ones see all of it, come up slowly" {
    for (0..11) |step| try testing.expectEqual(none, over(0, @as(f32, @floatFromInt(step)) / 10));
    const Seen = struct { rain: u32 = 0, fog: u32 = 0, clear: u32 = 0, passed: u32 = 0 };
    var seen: Seen = .{};
    for (1..1001) |seed| {
        var most = none;
        var last = over(seed, 0);
        for (1..1001) |step| {
            const now = over(seed, @as(f32, @floatFromInt(step)) / 1000);
            // Nobody sees it jump: this step is 0.7 seconds.
            try testing.expect(@abs(now.rain - last.rain) < 0.05);
            try testing.expect(@abs(now.mist - last.mist) < 0.05);
            // It never rains out of a clear sky.
            try testing.expect(now.cloud >= now.rain);
            most = .{ .cloud = @max(most.cloud, now.cloud), .rain = @max(most.rain, now.rain), .mist = @max(most.mist, now.mist) };
            last = now;
        }
        seen.rain += @intFromBool(most.rain == 1);
        seen.fog += @intFromBool(most.mist == 1);
        seen.clear += @intFromBool(most.cloud == 0);
        seen.passed += @intFromBool(most.cloud > 0 and last.cloud == 0);
    }
    try testing.expect(seen.rain > 280 and seen.rain < 420);
    try testing.expect(seen.fog > 140 and seen.fog < 260);
    try testing.expect(seen.clear > 230 and seen.clear < 370);
    // Some of it passes before the level is over.
    try testing.expect(seen.passed > 200);
}
