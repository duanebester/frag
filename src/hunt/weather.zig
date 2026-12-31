//! The weather over a level: clear, clouded, rain or fog.
//!
//! The level's seed says what it will do, and its clock how far it has got. So it
//! differs from level to level, and may come up or pass in the middle of one.
//! A guest hears the forecast once (`terrain.zig`), and has the same clock.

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

/// What the weather does on one level.
pub const Forecast = struct {
    /// At its height, between `from` and `to`, in shares of the level's time.
    most: Weather,
    from: f32,
    to: f32,

    /// Whether it can be shown, for one that may have come from anybody.
    pub fn isSane(self: *const Forecast) bool {
        // Written this way round, it refuses a NaN as well.
        for ([_]f32{ self.most.cloud, self.most.rain, self.most.mist }) |share| if (!(share >= 0 and share <= 1)) return false;
        for ([_]f32{ self.from, self.to }) |moment| if (!(@abs(moment) <= 10)) return false;
        return true;
    }

    /// The weather after `spent` of the level's time.
    pub fn at(self: *const Forecast, spent: f32) Weather {
        assert(spent >= 0);
        assert(spent <= 1);
        const share = std.math.clamp((spent - self.from) / TURN, 0, 1) * std.math.clamp((self.to - spent) / TURN, 0, 1);
        return .{ .cloud = self.most.cloud * share, .rain = self.most.rain * share, .mist = self.most.mist * share };
    }
};

/// What the weather does on the level of `seed`. The first level, whose seed is
/// 0, is always clear, as its field is always the same.
pub fn forecastFor(seed: u64) Forecast {
    if (seed == 0) return .{ .most = none, .from = 0, .to = 0 };
    // Not the numbers that the field is made of.
    var state = seed ^ 0x5EA_50ED;
    var random = rng.init(rng.splitMix64(&state));
    const kind = kindFor(rng.next_f32(&random));
    const from = rng.next_range_f32(&random, STARTS[0], STARTS[1]);
    const to = from + rng.next_range_f32(&random, LASTS[0], LASTS[1]);
    return .{ .most = heightOf(kind), .from = from, .to = to };
}

/// The night on which the dead come back: mist over the field from beginning to
/// end, and enough of a moon left to see them come.
pub const haunted: Forecast = .{ .most = .{ .cloud = 0.35, .rain = 0, .mist = 0.8 }, .from = -1, .to = 2 };

fn kindFor(luck: f32) Kind {
    assert(luck >= 0);
    assert(luck <= 1);
    var sum: f32 = 0;
    for (SHARES, 0..) |share, index| {
        sum += share;
        if (luck < sum) return @fromBackingInt(@intCast(index));
    }
    return .fog;
}

const testing = std.testing;

test "hunt weather: the first level is clear, and later ones see all of it, come up slowly" {
    for (0..11) |step| try testing.expectEqual(none, forecastFor(0).at(@as(f32, @floatFromInt(step)) / 10));
    const Seen = struct { rain: u32 = 0, fog: u32 = 0, clear: u32 = 0, passed: u32 = 0 };
    var seen: Seen = .{};
    for (1..1001) |seed| {
        var most = none;
        const forecast = forecastFor(seed);
        var last = forecast.at(0);
        for (1..1001) |step| {
            const now = forecast.at(@as(f32, @floatFromInt(step)) / 1000);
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
