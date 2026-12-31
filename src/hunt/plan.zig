//! Where everything on a field stands: its lanes, bales, trees, brush and the
//! farm's goods that the herd wants to wreck.
//!
//! The first level is always the same field, `harvest`. Every later one comes
//! from a seed, so a level can be made on the fly and made again. What the
//! numbers may be is bounded here, so that each field can be played: lanes do
//! not touch, a band can hide behind each row of bales, and the hunter sees
//! all the goods from the stand.
//!
//! This only says where things are. `hog_field.zig` builds them. Every number
//! is a whole count of steps, so a server can tell a guest exactly where
//! everything stands (`terrain.zig`).

const std = @import("std");
const assert = std.debug.assert;

const rng = @import("../core/rng.zig");

/// Finer than anyone can see. An i16 of them reaches 128 m.
pub const STEP_M: f32 = 1.0 / 256.0;

fn stepped(value: f32) f32 {
    assert(@abs(value) < 128);
    return @round(value / STEP_M) * STEP_M;
}

/// Which map a field is on. The numbers go over the wire and to the shader.
pub const Land = enum(u8) {
    /// Wheat, with mown lanes through it.
    farm = 0,
    /// Reeds, with shallow creeks for lanes. They wind more, so less of one is
    /// in view from its end.
    marsh = 1,
    /// Frosted grass, with lanes of snow. They are the straightest, so shots
    /// are longer here.
    snow = 2,

    /// How far a lane swings to either side, in metres, and how fast.
    pub fn sway(self: Land) f32 {
        return switch (self) {
            .farm => 2.2,
            .marsh => 3.2,
            .snow => 1.5,
        };
    }
    pub fn bend(self: Land) f32 {
        return switch (self) {
            .farm => 0.06,
            .marsh => 0.09,
            .snow => 0.05,
        };
    }
};

/// What a field is for. The numbers go over the wire. Only the first has the
/// hunter's stand. The others are stretches of a trail (`trail.zig`), which the
/// hunters cross on foot from the gate in the south to the one in the north.
pub const Site = enum(u8) {
    stand = 0,
    /// Hogs wait in the wheat on both sides of the track.
    ambush = 1,
    /// Hogs are wrecking the farm.
    yard = 2,
    /// Hogs feed in the lanes across the track.
    crossing = 3,
};

/// The middle of the cart track at `y`. `field.metal` paints the same line.
pub fn trackX(y: f32) f32 {
    assert(std.math.isFinite(y));
    return 3.5 * @sin(y * 0.05 + 0.6) - 2;
}

/// Where a lane's middle runs, and half its width. It winds, so that nobody
/// sees all of one from its end.
pub const Lane = struct { y: f32, half: f32, turn: f32, sway: f32 = Land.farm.sway(), bend: f32 = Land.farm.bend() };

/// The middle of a lane at `x`. `field.metal` paints the same line.
pub fn laneY(lane: *const Lane, x: f32) f32 {
    assert(std.math.isFinite(x));
    assert(lane.half > 0);
    return lane.y + lane.sway * @sin(x * lane.bend + lane.turn);
}

/// As seen from the stand, which looks north.
pub const Flank = enum { west, east };

/// A round bale on its end. Low enough to shoot over, and high enough to hide
/// a hog from the stand.
pub const Bale = struct {
    x: f32,
    y: f32,
    /// The row it belongs to, or null if it stands alone.
    row: ?Flank,
};

/// What a farm leaves in the lanes, and hogs like to break.
pub const Ware = enum { crates, trough, hives, pumpkins };
pub const Good = struct { x: f32, y: f32, ware: Ware };

pub const Spot = struct { x: f32, y: f32 };
/// A bush in the wheat. It hides a hog, and stops neither it nor a shot.
pub const Shrub = struct { x: f32, y: f32, radius: f32 };
/// The lane a hog comes from, and how far along. The first and the last graze
/// in plain view. The others come in from the ends of a lane.
const Entry = struct { lane: u32, x: f32 };
pub const entries = [_]Entry{
    .{ .lane = 0, .x = -4.5 },
    .{ .lane = 1, .x = 45 },
    .{ .lane = 0, .x = -44 },
    .{ .lane = 2, .x = 44 },
    .{ .lane = 1, .x = -45 },
    .{ .lane = 0, .x = 43 },
    .{ .lane = 2, .x = -44 },
    .{ .lane = 2, .x = 11 },
};
/// How many hogs a trail puts next to its track. The rest come as on a farm.
const BESIDE_TRACK: u32 = 4;
/// Out of sight in the wheat, and near enough that whoever passes has to fight.
const AMBUSH_M: f32 = 5.5;

pub const LANES: u32 = 3;
pub const ROW: u32 = 3;
const LOOSE: u32 = 6;
pub const BALES: u32 = LOOSE + 2 * ROW;
pub const TREES: u32 = 6;
pub const SHRUBS: u32 = 40;
pub const GOODS: u32 = 8;

/// Where the hunter's eye is.
const STAND: Spot = .{ .x = 0, .y = -0.6 };
/// Between the middles of two things that a hog has to pass between.
const PASS_M: f32 = 3.4;
/// Around a good, so that a hog can get at it from any side.
const REACH_M: f32 = 4;
/// Two goods closer than this would fall to one visit.
const APART_M: f32 = 7;
/// How far the line of sight to a good stays clear of the middle of whatever
/// stands before it. Bales and crates are the widest, at 0.8.
const SIGHT_M: f32 = 1.2;
/// The same for a bush, past its leaves. A good is up to a metre wide each way.
const SHRUB_SIGHT_M: f32 = 1;
/// Between the middles of two bushes, or they would grow into a wall.
const SHRUB_APART_M: f32 = 2.6;
/// Between two bales of a row. A hog behind them shows in no gap.
const ROW_STEP_M: f32 = 1.72;
/// Tries for a single thing, and for a whole field.
const PLACE_TRIES: u32 = 24;
const FIELD_TRIES: u32 = 64;

pub const Plan = struct {
    land: Land,
    site: Site,
    lanes: [LANES]Lane,
    /// The loose ones, then the row in the west, then the one in the east.
    bales: [BALES]Bale,
    trees: [TREES]Spot,
    goods: [GOODS]Good,
    shrubs: [SHRUBS]Shrub,

    /// Whether a field can be made of this, which may have come from anybody.
    /// It need not be a good one.
    pub fn canBeBuilt(self: *const Plan) bool {
        for (&self.lanes) |*lane| if (lane.half < 2 or lane.half > 6 or lane.y < 8 or lane.y > 66) return false;
        // Two lanes in one would leave more wheat than there is room for.
        for (self.lanes[0 .. LANES - 1], self.lanes[1..]) |*near, *far| {
            if (far.y - near.y < far.half + near.half + far.sway + near.sway) return false;
        }
        for (&self.bales) |*bale| if (!isInside(bale.x, bale.y)) return false;
        for (&self.trees) |*tree| if (!isInside(tree.x, tree.y)) return false;
        for (&self.goods) |*good| if (!isInside(good.x, good.y)) return false;
        for (&self.shrubs) |*shrub| if (!isInside(shrub.x, shrub.y) or shrub.radius < 0.25 or shrub.radius > 4) return false;
        return true;
    }

    pub fn entry(self: *const Plan, index: usize) Spot {
        assert(index < entries.len);
        if (index < BESIDE_TRACK) switch (self.site) {
            .stand, .yard => {},
            .ambush => return self.lair(index),
            .crossing => {
                const lane = &self.lanes[1 + index / 2];
                const aside = [BESIDE_TRACK]f32{ -6, 5, -3, 6.5 };
                const x = trackX(lane.y) + aside[index];
                return .{ .x = x, .y = laneY(lane, x) };
            },
        };
        const at = entries[index];
        return .{ .x = at.x, .y = laneY(&self.lanes[at.lane], at.x) };
    }

    /// Where a hog lies in wait: halfway between two lanes, where the wheat is
    /// widest, on one side of the track and then on the other.
    fn lair(self: *const Plan, index: usize) Spot {
        assert(index < BESIDE_TRACK);
        const near = &self.lanes[index / 2];
        const far = &self.lanes[index / 2 + 1];
        const side: f32 = if (index % 2 == 0) -1 else 1;
        const x = trackX((near.y + far.y) / 2) + side * AMBUSH_M;
        return .{ .x = x, .y = (laneY(near, x) + laneY(far, x)) / 2 };
    }
};

/// Between the hedges, and off the stand.
fn isInside(x: f32, y: f32) bool {
    return @abs(x) <= 47 and y >= 4 and y <= 72;
}

/// The row that bale number `index` belongs to, if any.
pub fn rowOf(index: u32) ?Flank {
    assert(index < BALES);
    return if (index < LOOSE) null else @fromBackingInt(@intCast((index - LOOSE) / ROW));
}

/// The field of the first level.
pub fn harvest() Plan {
    var plan: Plan = undefined;
    plan.land = .farm;
    plan.site = .stand;
    plan.lanes = .{
        .{ .y = 16, .half = stepped(2.7), .turn = 0 },
        .{ .y = 34, .half = stepped(3.4), .turn = 2 },
        .{ .y = 58, .half = stepped(4.6), .turn = 4 },
    };
    const Place = struct { lane: u32, x: f32, aside: f32 };
    for (plan.bales[0..LOOSE], [LOOSE]Place{
        .{ .lane = 0, .x = -10, .aside = 0.9 },
        .{ .lane = 1, .x = 10.5, .aside = -1.2 },
        .{ .lane = 1, .x = -13, .aside = 1.4 },
        .{ .lane = 2, .x = 17, .aside = 0.5 },
        .{ .lane = 2, .x = -22, .aside = -1 },
        .{ .lane = 2, .x = 4.2, .aside = 2.2 },
    }) |*bale, at| bale.* = .{ .x = stepped(at.x), .y = stepped(laneY(&plan.lanes[at.lane], at.x) + at.aside), .row = null };
    setRow(&plan, .west, .{ .x = -20, .y = 14 });
    setRow(&plan, .east, .{ .x = 20, .y = 18 });
    plan.trees = .{ .{ .x = -17, .y = 45 }, .{ .x = 21, .y = 25 }, .{ .x = -24, .y = 22 }, .{ .x = 33, .y = 47 }, .{ .x = -37, .y = 26 }, .{ .x = 13, .y = 68 } };
    for (&plan.goods, [GOODS]Place{
        .{ .lane = 0, .x = -30, .aside = 0 },
        .{ .lane = 0, .x = 9, .aside = 0 },
        .{ .lane = 0, .x = 31, .aside = 0 },
        .{ .lane = 1, .x = -26, .aside = 0 },
        .{ .lane = 1, .x = 1, .aside = 0 },
        .{ .lane = 1, .x = 25, .aside = 0 },
        .{ .lane = 2, .x = -9, .aside = 0 },
        .{ .lane = 2, .x = 30, .aside = 0 },
    }, 0..) |*good, at, index| good.* = .{ .x = stepped(at.x), .y = stepped(laneY(&plan.lanes[at.lane], at.x) + at.aside), .ware = wareOf(index) };
    var random = rng.init(HARVEST_BRUSH);
    // Always the same bushes, so a test sees that they fit.
    if (!growShrubs(&plan, &random)) unreachable;
    return plan;
}

/// Where the first field's brush stands comes from this.
const HARVEST_BRUSH: u64 = 0xB2054;

/// The field on `land` that belongs to `seed`, with a stand.
pub fn fromSeed(land: Land, seed: u64) Plan {
    return forSite(land, .stand, seed);
}

pub fn forSite(land: Land, site: Site, seed: u64) Plan {
    var state = seed;
    for (0..FIELD_TRIES) |_| {
        var random = rng.init(rng.splitMix64(&state));
        if (attempt(land, site, &random)) |plan| return plan;
    }
    // More than half of all attempts work, which a test holds them to.
    @panic("no field for this seed");
}

/// One field, or null if something found no place.
fn attempt(land: Land, site: Site, random: *rng.Rng) ?Plan {
    var plan: Plan = undefined;
    plan.land = land;
    plan.site = site;
    // Even at their widest, these leave wheat between the lanes.
    const dry = [LANES][4]f32{ .{ 14.5, 17.5, 2.6, 3.2 }, .{ 31, 38, 2.8, 4 }, .{ 54, 62, 3.8, 5 } };
    const marsh = [LANES][4]f32{ .{ 16, 18, 2.6, 3 }, .{ 35, 39, 2.8, 3.6 }, .{ 57, 61, 3.8, 4.4 } };
    for (&plan.lanes, if (land == .marsh) marsh else dry) |*lane, most| {
        lane.* = .{ .y = stepped(rng.next_range_f32(random, most[0], most[1])), .half = stepped(rng.next_range_f32(random, most[2], most[3])), .turn = stepped(rng.next_range_f32(random, 0, 2 * std.math.pi)), .sway = land.sway(), .bend = land.bend() };
    }
    for ([_]Flank{ .west, .east }) |flank| {
        const side: f32 = if (flank == .west) -1 else 1;
        const x = side * rng.next_range_f32(random, 18, 24);
        setRow(&plan, flank, .{ .x = x, .y = laneY(&plan.lanes[0], x) + rng.next_range_f32(random, -0.6, 0.6) });
    }
    // Each step only looks at what stands already: the rows, then the loose
    // bales, the trees and the goods.
    for (plan.bales[0..LOOSE], 0..) |*bale, index| {
        const at = findPlace(&plan, random, .{ .loose = @intCast(index), .trees = 0, .goods = 0 }, .bale) orelse return null;
        bale.* = .{ .x = at.x, .y = at.y, .row = null };
    }
    for (&plan.trees, 0..) |*tree, index| {
        tree.* = findPlace(&plan, random, .{ .loose = LOOSE, .trees = @intCast(index), .goods = 0 }, .tree) orelse return null;
    }
    for (&plan.goods, 0..) |*good, index| {
        const at = findPlace(&plan, random, .{ .loose = LOOSE, .trees = TREES, .goods = @intCast(index) }, .good) orelse return null;
        good.* = .{ .x = at.x, .y = at.y, .ware = wareOf(index) };
    }
    return if (growShrubs(&plan, random)) plan else null;
}

/// Bushes go where everything else has left room. Returns whether all did.
fn growShrubs(plan: *Plan, random: *rng.Rng) bool {
    for (0..SHRUBS) |index| {
        plan.shrubs[index] = for (0..PLACE_TRIES) |_| {
            const side: f32 = if (rng.next_f32(random) < 0.5) -1 else 1;
            // The cart track winds through the middle.
            const shrub: Shrub = .{ .x = side * stepped(rng.next_range_f32(random, 8, 46)), .y = stepped(rng.next_range_f32(random, 12, 71)), .radius = stepped(rng.next_range_f32(random, 1.0, 1.7)) };
            if (growsAt(plan, plan.shrubs[0..index], &shrub)) break shrub;
        } else return false;
    }
    return true;
}

/// Whether a bush here leaves the lanes open, and hides neither a good nor the
/// two hogs that graze in plain view.
fn growsAt(plan: *const Plan, others: []const Shrub, shrub: *const Shrub) bool {
    assert(shrub.radius > 0);
    assert(others.len < SHRUBS);
    const at: Spot = .{ .x = shrub.x, .y = shrub.y };
    for (&plan.lanes) |*lane| if (@abs(at.y - laneY(lane, at.x)) < lane.half + shrub.radius) return false;
    for (others) |other| if (distance(at, .{ .x = other.x, .y = other.y }) < SHRUB_APART_M) return false;
    for (&plan.goods) |good| if (besideSight(at, .{ .x = good.x, .y = good.y }) < shrub.radius + SHRUB_SIGHT_M) return false;
    for ([_]usize{ 0, entries.len - 1 }) |index| if (besideSight(at, plan.entry(index)) < shrub.radius + SHRUB_SIGHT_M) return false;
    return true;
}

/// Two of each kind.
fn wareOf(index: usize) Ware {
    assert(index < GOODS);
    const wares = std.enums.values(Ware);
    comptime assert(GOODS % wares.len == 0);
    return wares[index % wares.len];
}

/// Broadside to the stand, so that a whole band is hidden from it.
fn setRow(plan: *Plan, flank: Flank, middle: Spot) void {
    const away = distance(STAND, middle);
    assert(away > 20);
    const along: Spot = .{ .x = -(middle.y - STAND.y) / away, .y = (middle.x - STAND.x) / away };
    const first = LOOSE + ROW * @as(u32, @backingInt(flank));
    for (plan.bales[first..][0..ROW], 0..) |*bale, index| {
        const step = (@as(f32, @floatFromInt(index)) - (ROW - 1) / 2) * ROW_STEP_M;
        bale.* = .{ .x = stepped(middle.x + along.x * step), .y = stepped(middle.y + along.y * step), .row = flank };
        assert(rowOf(@intCast(first + index)) == flank);
    }
}

/// How much of a plan is settled. Its rows always are.
const Placed = struct { loose: u32, trees: u32, goods: u32 };
const Thing = enum { bale, tree, good };

fn findPlace(plan: *const Plan, random: *rng.Rng, placed: Placed, thing: Thing) ?Spot {
    for (0..PLACE_TRIES) |_| {
        const wish: Spot = switch (thing) {
            // In the wheat or beside a lane, but not over the middle of the
            // field, where it would stand in the hunter's view of everything.
            .tree => tree: {
                const side: f32 = if (rng.next_f32(random) < 0.5) -1 else 1;
                break :tree .{ .x = side * rng.next_range_f32(random, 12, 38), .y = rng.next_range_f32(random, 21, 68) };
            },
            .bale, .good => lane: {
                const lane = &plan.lanes[rng.next_u32_below(random, LANES)];
                const x = rng.next_range_f32(random, -38, 38);
                // The rest of the lane has to stay open on one side.
                const aside = rng.next_range_f32(random, -0.4, 0.4) * lane.half;
                break :lane .{ .x = x, .y = laneY(lane, x) + aside };
            },
        };
        const at: Spot = .{ .x = stepped(wish.x), .y = stepped(wish.y) };
        if (fits(plan, placed, thing, at)) return at;
    }
    return null;
}

/// Whether `thing` can stand at `at` among what is placed already.
fn fits(plan: *const Plan, placed: Placed, thing: Thing, at: Spot) bool {
    assert(placed.loose <= LOOSE);
    assert(placed.trees <= TREES);
    const room: f32 = if (thing == .good) REACH_M else PASS_M;
    for (0..entries.len) |index| if (distance(at, plan.entry(index)) < room) return false;
    for (plan.bales[0..placed.loose]) |bale| if (distance(at, .{ .x = bale.x, .y = bale.y }) < room) return false;
    for (plan.bales[LOOSE..]) |bale| if (distance(at, .{ .x = bale.x, .y = bale.y }) < room + 1) return false;
    for (plan.trees[0..placed.trees]) |tree| if (distance(at, tree) < room) return false;
    for (plan.goods[0..placed.goods]) |good| if (distance(at, .{ .x = good.x, .y = good.y }) < APART_M) return false;
    return thing != .good or inSight(plan, placed, at);
}

/// Whether nothing hides a good at `at` from the stand, and it hides no other.
fn inSight(plan: *const Plan, placed: Placed, at: Spot) bool {
    assert(placed.loose == LOOSE);
    assert(placed.trees == TREES);
    for (plan.bales) |bale| if (besideSight(.{ .x = bale.x, .y = bale.y }, at) < SIGHT_M) return false;
    for (plan.trees) |tree| if (besideSight(tree, at) < SIGHT_M) return false;
    for (plan.goods[0..placed.goods]) |good| {
        const other: Spot = .{ .x = good.x, .y = good.y };
        if (besideSight(other, at) < SIGHT_M or besideSight(at, other) < SIGHT_M) return false;
    }
    return true;
}

/// How far `spot` is from the line between the stand and `target`.
fn besideSight(spot: Spot, target: Spot) f32 {
    const way: Spot = .{ .x = target.x - STAND.x, .y = target.y - STAND.y };
    const long = way.x * way.x + way.y * way.y;
    assert(long > 0);
    const share = std.math.clamp(((spot.x - STAND.x) * way.x + (spot.y - STAND.y) * way.y) / long, 0, 1);
    return distance(spot, .{ .x = STAND.x + share * way.x, .y = STAND.y + share * way.y });
}

pub fn distance(a: Spot, b: Spot) f32 {
    const x = b.x - a.x;
    const y = b.y - a.y;
    assert(std.math.isFinite(x));
    assert(std.math.isFinite(y));
    return @sqrt(x * x + y * y);
}

const testing = std.testing;

/// What has to hold on every field, read off the finished plan.
fn expectPlayable(plan: *const Plan) !void {
    try testing.expect(plan.canBeBuilt());
    for (0..401) |step| {
        const x = @as(f32, @floatFromInt(step)) * 0.25 - 50;
        for (plan.lanes[0 .. LANES - 1], plan.lanes[1..]) |*near, *far| {
            try testing.expect(laneY(far, x) - far.half - laneY(near, x) - near.half > 1);
        }
        try testing.expect(laneY(&plan.lanes[LANES - 1], x) + plan.lanes[LANES - 1].half < 72);
    }
    for (&plan.goods, 0..) |good, index| {
        const at: Spot = .{ .x = good.x, .y = good.y };
        // In a lane, where the wheat does not hide it.
        var mown = false;
        for (&plan.lanes) |*lane| mown = mown or @abs(good.y - laneY(lane, good.x)) < 0.5 * lane.half;
        try testing.expect(mown);
        for (plan.goods[index + 1 ..]) |other| try testing.expect(distance(at, .{ .x = other.x, .y = other.y }) >= 7);
        for (plan.bales) |bale| try testing.expect(distance(at, .{ .x = bale.x, .y = bale.y }) >= 3.9);
        for (plan.trees) |tree| try testing.expect(besideSight(tree, at) >= 1);
        // Clear of the good's own width as well.
        for (plan.shrubs) |shrub| try testing.expect(besideSight(.{ .x = shrub.x, .y = shrub.y }, at) >= shrub.radius + 1);
    }
    // Hogs in a lane can be seen whole, and brush does not grow over it.
    for (plan.shrubs) |shrub| for (&plan.lanes) |*lane| {
        try testing.expect(@abs(shrub.y - laneY(lane, shrub.x)) >= lane.half + shrub.radius);
    };
    var rows = [2]u32{ 0, 0 };
    for (plan.bales) |bale| if (bale.row) |flank| {
        rows[@backingInt(flank)] += 1;
        try testing.expect(if (flank == .west) bale.x < -15 else bale.x > 15);
    };
    try testing.expectEqual([2]u32{ 3, 3 }, rows);
}

test "hog plan: the first field and those of many seeds can all be played" {
    try expectPlayable(&harvest());
    var state: u64 = 5;
    for (0..1300) |_| for (std.enums.values(Land)) |land| for (std.enums.values(Site)) |site| try expectPlayable(&forSite(land, site, rng.splitMix64(&state)));
}

test "hog plan: a seed gives the same field again, another seed another, and most attempts work" {
    try testing.expectEqualDeep(fromSeed(.farm, 7), fromSeed(.farm, 7));
    const one = fromSeed(.farm, 7);
    const two = fromSeed(.farm, 8);
    try testing.expect(one.lanes[1].y != two.lanes[1].y);
    try testing.expect(one.goods[0].x != two.goods[0].x);
    for (std.enums.values(Land)) |land| for (std.enums.values(Site)) |site| {
        var worked: u32 = 0;
        for (0..2000) |seed| {
            var random = rng.init(seed);
            worked += @intFromBool(attempt(land, site, &random) != null);
        }
        // At this rate 64 failures in a row never happen.
        try testing.expect(worked > 1000);
    };
}
