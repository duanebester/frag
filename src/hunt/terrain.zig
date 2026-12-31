//! The field of a level and its weather, as a server tells its guests.
//!
//! A guest could make both from the level's seed, but only as long as its
//! build makes the same field from it as the server's does. So the server says
//! where everything stands. It does so once per level (`NetState.terrain`).
//!
//! Layout, little-endian, with places in steps of `plan.STEP_M` as i16:
//!
//!   field  : u32               (a hash of the finished field, as in the news)
//!   sky    : 5 x f32           (cloud, rain, mist, from, to)
//!   lanes  : 3 x (y, half, turn)
//!   bales  : 12 x (x, y)
//!   trees  : 6 x (x, y)
//!   goods  : 8 x (x, y)
//!   wares  : 8 x u8
//!   shrubs : 40 x (x, y, radius)
//!   land   : u8                (`plan.Land`)
//!   site   : u8                (`plan.Site`)

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");
const plans = @import("plan.zig");
const rng = @import("../core/rng.zig");
const skies = @import("weather.zig");

const SKY_FLOATS: u32 = 5;
const NUMBERS: u32 = 3 * plans.LANES + 2 * plans.BALES + 2 * plans.TREES + 2 * plans.GOODS + 3 * plans.SHRUBS;
pub const BYTES: u32 = 4 + 4 * SKY_FLOATS + 2 * NUMBERS + plans.GOODS + 2;

comptime {
    assert(BYTES <= limits.MAX_TERRAIN_BYTES);
}

pub const Terrain = struct { field: u32, forecast: skies.Forecast, plan: plans.Plan };

pub fn write(terrain: *const Terrain) [BYTES]u8 {
    var wire: [BYTES]u8 = undefined;
    std.mem.writeInt(u32, wire[0..4], terrain.field, .little);
    const sky = &terrain.forecast;
    for ([SKY_FLOATS]f32{ sky.most.cloud, sky.most.rain, sky.most.mist, sky.from, sky.to }, 0..) |value, index| {
        std.mem.writeInt(u32, wire[4 + 4 * index ..][0..4], @bitCast(value), .little);
    }
    var pen: Pen = .{ .wire = &wire, .at = 4 + 4 * SKY_FLOATS };
    const plan = &terrain.plan;
    for (plan.lanes) |lane| pen.put(&.{ lane.y, lane.half, lane.turn });
    for (plan.bales) |bale| pen.put(&.{ bale.x, bale.y });
    for (plan.trees) |tree| pen.put(&.{ tree.x, tree.y });
    for (plan.goods) |good| pen.put(&.{ good.x, good.y });
    for (plan.goods) |good| {
        wire[pen.at] = @backingInt(good.ware);
        pen.at += 1;
    }
    for (plan.shrubs) |shrub| pen.put(&.{ shrub.x, shrub.y, shrub.radius });
    wire[pen.at..][0..2].* = .{ @backingInt(plan.land), @backingInt(plan.site) };
    assert(pen.at + 2 == BYTES);
    return wire;
}

const Pen = struct {
    wire: *[BYTES]u8,
    at: u32,

    fn put(self: *Pen, numbers: []const f32) void {
        for (numbers) |number| {
            const steps = number / plans.STEP_M;
            // Or a guest would build another field than the server has.
            assert(steps == @round(steps));
            std.mem.writeInt(i16, self.wire[self.at..][0..2], @intFromFloat(steps), .little);
            self.at += 2;
        }
    }
};

/// Null for a field that this build cannot build. The packet decides every
/// byte, so nothing in it is asserted. A newer server may add to the end.
pub fn read(wire: []const u8) ?Terrain {
    if (wire.len < BYTES) return null;
    var terrain: Terrain = undefined;
    terrain.field = std.mem.readInt(u32, wire[0..4], .little);
    var sky: [SKY_FLOATS]f32 = undefined;
    for (&sky, 0..) |*value, index| value.* = @bitCast(std.mem.readInt(u32, wire[4 + 4 * index ..][0..4], .little));
    terrain.forecast = .{ .most = .{ .cloud = sky[0], .rain = sky[1], .mist = sky[2] }, .from = sky[3], .to = sky[4] };
    if (!terrain.forecast.isSane()) return null;
    var eye: Eye = .{ .wire = wire, .at = 4 + 4 * SKY_FLOATS };
    const plan = &terrain.plan;
    plan.land = std.enums.fromInt(plans.Land, wire[BYTES - 2]) orelse return null;
    plan.site = std.enums.fromInt(plans.Site, wire[BYTES - 1]) orelse return null;
    for (&plan.lanes) |*lane| lane.* = .{ .y = eye.next(), .half = eye.next(), .turn = eye.next(), .sway = plan.land.sway(), .bend = plan.land.bend() };
    for (&plan.bales, 0..) |*bale, index| bale.* = .{ .x = eye.next(), .y = eye.next(), .row = plans.rowOf(@intCast(index)) };
    for (&plan.trees) |*tree| tree.* = .{ .x = eye.next(), .y = eye.next() };
    for (&plan.goods) |*good| good.* = .{ .x = eye.next(), .y = eye.next(), .ware = undefined };
    for (&plan.goods) |*good| {
        good.ware = std.enums.fromInt(plans.Ware, wire[eye.at]) orelse return null;
        eye.at += 1;
    }
    for (&plan.shrubs) |*shrub| shrub.* = .{ .x = eye.next(), .y = eye.next(), .radius = eye.next() };
    assert(eye.at + 2 == BYTES);
    return if (plan.canBeBuilt()) terrain else null;
}

const Eye = struct {
    wire: []const u8,
    at: u32,

    fn next(self: *Eye) f32 {
        const steps = std.mem.readInt(i16, self.wire[self.at..][0..2], .little);
        self.at += 2;
        return @as(f32, @floatFromInt(steps)) * plans.STEP_M;
    }
};

const testing = std.testing;

test "hunt terrain: a guest gets the very same field and sky, whatever the seed" {
    var state: u64 = 3;
    for (0..2000) |round| {
        const seed = if (round == 0) 0 else rng.splitMix64(&state);
        const sent: Terrain = .{ .field = @truncate(seed), .forecast = skies.forecastFor(seed), .plan = if (seed == 0) plans.harvest() else plans.forSite(@fromBackingInt(@intCast(round % 3)), @fromBackingInt(@intCast(round % 4)), seed) };
        const wire = write(&sent);
        try testing.expectEqualDeep(sent, read(&wire).?);
        try testing.expectEqual(null, read(wire[0 .. BYTES - 1]));
    }
    var longer: [BYTES + 5]u8 = @splat(0xAA);
    longer[0..BYTES].* = write(&.{ .field = 7, .forecast = skies.forecastFor(9), .plan = plans.fromSeed(.marsh, 9) });
    try testing.expectEqualDeep(plans.fromSeed(.marsh, 9), read(&longer).?.plan);
}

/// Everything anywhere that `canBeBuilt` allows, so also in each other, where
/// `plans.fromSeed` would never put it.
fn scatter(random: *rng.Rng) plans.Plan {
    const Dice = struct {
        fn between(source: *rng.Rng, low: f32, high: f32) f32 {
            return @round(rng.next_range_f32(source, low, high) / plans.STEP_M) * plans.STEP_M;
        }
    };
    var plan = plans.forSite(.marsh, @fromBackingInt(@intCast(rng.next_u32_below(random, 4))), rng.next_u64(random));
    var y: f32 = 0;
    for (&plan.lanes) |*lane| {
        lane.* = .{ .y = Dice.between(random, y + 8, y + 26), .half = Dice.between(random, 2, 6), .turn = Dice.between(random, -120, 120), .sway = plan.land.sway(), .bend = plan.land.bend() };
        y = lane.y;
    }
    inline for (.{ &plan.bales, &plan.trees, &plan.goods, &plan.shrubs }) |things| for (things) |*thing| {
        thing.x = Dice.between(random, -47, 47);
        thing.y = Dice.between(random, 4, 72);
    };
    for (&plan.shrubs) |*shrub| shrub.radius = Dice.between(random, 0.25, 4);
    return plan;
}

test "hunt terrain: whatever a packet says, a guest refuses it or can build it" {
    const accel = @import("../core/bvh.zig");
    const bake = @import("../geom/bake.zig");
    const geom = @import("../geom/comptime.zig");
    const hog_field = @import("hog_field.zig");
    const occlusion = @import("../geom/ao.zig");
    const Ground = struct { level: hog_field.Level, pool: bake.MapPool, tree: accel.Bvh, ambient: occlusion.AoPool, tufts: [limits.MAX_CROP_TUFTS]hog_field.Tuft };
    const ground = try testing.allocator.create(Ground);
    defer testing.allocator.destroy(ground);

    var random: rng.Rng = undefined;
    rng.initInPlace(&random, 11);
    var noise: [BYTES]u8 = undefined;
    for (0..20_000) |_| {
        for (&noise) |*byte| byte.* = @truncate(rng.next_u32(&random));
        _ = read(&noise);
    }
    var built: u32 = 0;
    for (0..600) |_| {
        const wire = write(&.{ .field = 1, .forecast = skies.forecastFor(3), .plan = scatter(&random) });
        const terrain = read(&wire) orelse continue;
        ground.level.initInPlace(&terrain.plan);
        geom.buildTree(&ground.tree, try bake.bake(&ground.pool, &ground.level.desc));
        _ = hog_field.finish(&ground.level, &ground.pool, &ground.ambient);
        _ = hog_field.plant(&terrain.plan, &ground.tufts);
        for (0..plans.GOODS) |good| hog_field.clear(&ground.pool, &ground.tree, @intCast(good));
        built += 1;
    }
    try testing.expect(built > 100);
}
