//! Rooftop maps made from a seed.
//!
//! A seed becomes a `Plan`: three lanes that run side by side from the west
//! spawn to the east one, with their kinds, sizes and heights. `build` turns
//! a plan into brushes, zones and spawns. Keeping the two apart lets a
//! search or a person change a plan without touching the geometry.
//!
//! Rules that make a layout playable before anyone has tested it:
//!
//!   * Everything is mirrored across x = 0, so neither side has a better map.
//!   * One lane is always the bridge, so every map has a fast high route.
//!     The other two are of different kinds.
//!   * One landmark with a yellow top stands in the middle: in the plaza, or
//!     else on the roof of the tunnel block. `docs/MAP_DESIGN.md` has the
//!     rules for colour and height, and a test below checks them.
//!   * Nobody climbs out. A jump gains about 1.65 m when the body slides up
//!     over an edge, so tall things stand `CLIMB_M` above low ones. From the
//!     bridge players can hop along the tops of the cover, so every wall and
//!     the long edges stand that far above the deck.
//!
//! They do not prove a map sound. `ai/drafts.zig` explores each layout and
//! asks for the next attempt when a player could leave it or get stuck.
//!
//! Top-down (x east, y north), gates marked with #:
//!
//!     +-----------------------------------+
//!     | w  #   lane 2 (say, a bridge)  # e |
//!     | e  #   lane 1 (say, a plaza)   # a |
//!     | s  #   lane 0 (say, a tunnel)  # s |
//!     +-----------------------------------+

const std = @import("std");
const assert = std.debug.assert;

const bake = @import("../geom/bake.zig");
const carve = @import("../geom/carve.zig");
const geom = @import("../geom/comptime.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const rng = @import("../core/rng.zig");

const Vec3 = math.Vec3;
const v = Vec3.init;
const Brush = bake.BrushDesc;

/// Part of every map's identity. Raise it with any change that gives an old
/// seed a different map.
pub const VERSION: u32 = 2;

pub const LANES: u32 = 3;
const SPAWNS: u32 = 4;

/// The spawn area behind the gates, and the open strip in front of them.
const SPAWN_DEPTH_M: f32 = 9;
const APPROACH_M: f32 = 2.5;
const SLAB_M: f32 = 0.55;
/// Climb per metre of ramp, about 23 degrees.
const RAMP_SLOPE: f32 = 0.42;
const RAMP_WIDTH_M: f32 = 3;
/// Height nobody can gain in one jump, with some to spare.
const CLIMB_M: f32 = 1.9;
/// Low enough to shoot over, and high enough to hide behind when hurt.
const LOW_COVER_M: f32 = 1.1;
const TALL_COVER_M: f32 = LOW_COVER_M + CLIMB_M;
/// Solid part of a long edge, below its posts.
const RAIL_M: f32 = 1;

pub const Kind = enum {
    /// Open ground around a landmark, with scattered cover.
    plaza,
    /// A raised deck with ramps at its ends and a passage below.
    bridge,
    /// A solid block with a tunnel through it, doorways and windows.
    tunnel,
    /// A walk behind a long wall of archways.
    arcade,
};
const KINDS = @typeInfo(Kind).@"enum".field_names.len;

/// What stands between two lanes.
pub const Divider = enum { open, planters, fins };

pub const Place = enum { south, middle, north };

pub const Lane = struct {
    kind: Kind,
    place: Place,
    low_y: f32,
    high_y: f32,
    /// Half the length of what fills the lane.
    half_length: f32,
    /// Height of the bridge deck, block or wall.
    height: f32,
    /// Picks between versions of the same kind.
    variant: u32,

    fn middle(self: *const Lane) f32 {
        assert(self.low_y < self.high_y);
        return (self.low_y + self.high_y) / 2;
    }
};

pub const Plan = struct {
    seed: u64,
    attempt: u32,
    half_x: f32,
    half_y: f32,
    lanes: [LANES]Lane,
    dividers: [LANES - 1]Divider,
    /// Height that nobody on this map can climb onto.
    safe_height: f32,
    /// Direction the sunlight travels, as an angle around z.
    sun_angle: f32,

    fn gate(self: *const Plan) f32 {
        assert(self.half_x > SPAWN_DEPTH_M);
        return self.half_x - SPAWN_DEPTH_M;
    }

    /// How far the lanes reach from the middle.
    fn reach(self: *const Plan) f32 {
        return self.gate() - APPROACH_M;
    }

    fn spawnY(self: *const Plan) f32 {
        assert(self.half_y > 10);
        return self.half_y * 0.5;
    }
};

/// The layout of attempt number `attempt` for `seed`.
pub fn planFrom(seed: u64, attempt: u32) Plan {
    assert(attempt < limits.MAX_MAP_ATTEMPTS);
    var state = seed ^ (@as(u64, VERSION) << 56) ^ (@as(u64, attempt) << 40);
    var random = rng.init(rng.splitMix64(&state));
    const kinds = pickKinds(&random);
    const deck = pick(&random, 3.25, 3.75);
    var plan: Plan = .{
        .seed = seed,
        .attempt = attempt,
        .half_x = pick(&random, 27, 33),
        .half_y = 0,
        .lanes = undefined,
        .dividers = undefined,
        .safe_height = deck + CLIMB_M,
        .sun_angle = rng.next_range_f32(&random, 0, 2 * std.math.pi),
    };
    var y: f32 = 0;
    for (&plan.lanes, 0..) |*lane, index| {
        const kind = kinds[index];
        const outer = index != 1;
        // An outer tunnel can also be passed on its far side.
        const outside: f32 = if (kind == .tunnel and outer) pick(&random, 2.25, 3) else 0;
        if (index == 0) y += outside;
        const width = switch (kind) {
            .plaza => pick(&random, 9.5, 13),
            .bridge => pick(&random, 5.5, 6.75),
            .tunnel => pick(&random, 3.75, 5),
            .arcade => pick(&random, 5, 6.5),
        };
        lane.* = .{ .kind = kind, .place = @fromBackingInt(@intCast(index)), .low_y = y, .high_y = y + width, .half_length = 0, .height = 0, .variant = rng.next_u32_below(&random, 12) };
        y += width + if (index + 1 < LANES) pick(&random, 3, 4.5) else outside;
    }
    // Lane content is short in y, and spawns need room behind the gates.
    const spare = @max(0, 31 - y);
    plan.half_y = (y + spare) / 2;
    for (&plan.lanes, 0..) |*lane, index| {
        const shift = spare * @as(f32, @floatFromInt(index)) / (LANES - 1) - plan.half_y;
        lane.low_y += shift;
        lane.high_y += shift;
        setSize(lane, &random, plan.reach(), plan.safe_height);
    }
    for (&plan.dividers) |*divider| divider.* = @fromBackingInt(@intCast(rng.next_u32_below(&random, 3)));
    assert(plan.lanes[LANES - 1].high_y <= plan.half_y + 1e-3);
    return plan;
}

/// The bridge and two of the other kinds, in any order.
fn pickKinds(random: *rng.Rng) [LANES]Kind {
    comptime assert(KINDS == LANES + 1);
    var kinds = [LANES]Kind{ .plaza, .tunnel, .arcade };
    kinds[rng.next_u32_below(random, LANES)] = .bridge;
    for (0..LANES) |index| {
        const other = index + rng.next_u32_below(random, @intCast(LANES - index));
        std.mem.swap(Kind, &kinds[index], &kinds[other]);
    }
    assert(std.mem.findScalar(Kind, &kinds, .bridge) != null);
    return kinds;
}

/// Quarter metres keep edges lined up and numbers readable in a map file.
fn pick(random: *rng.Rng, low: f32, high: f32) f32 {
    assert(low < high);
    const steps: u32 = @intFromFloat(@round((high - low) * 4));
    assert(steps > 0);
    return low + @as(f32, @floatFromInt(rng.next_u32_below(random, steps + 1))) / 4;
}

fn setSize(lane: *Lane, random: *rng.Rng, reach: f32, safe_height: f32) void {
    assert(reach > 12);
    assert(safe_height > TALL_COVER_M);
    lane.height = safe_height;
    switch (lane.kind) {
        .plaza => lane.half_length = reach,
        .bridge => {
            lane.height = safe_height - CLIMB_M;
            lane.half_length = reach - lane.height / RAMP_SLOPE;
        },
        .tunnel => lane.half_length = pick(random, 6, @min(9.5, reach - 4.5)),
        .arcade => lane.half_length = pick(random, 10, reach - 1.5),
    }
    assert(lane.half_length > 5);
}

// =============================================================================
// Building
// =============================================================================

/// A generated map and the memory its description points into, so it must
/// not move. About 33 KiB: heap-allocate it.
pub const Draft = struct {
    plan: Plan,
    desc: bake.MapDesc,
    brush_count: u32,
    cut_count: u32,
    zone_count: u32,
    brushes: [limits.MAX_GENERATED_BRUSHES]Brush,
    cuts: [limits.MAX_GENERATED_CUTS]carve.Cut,
    zones: [LANES + 3]geom.Zone,
    spawns: [SPAWNS]Vec3,
    spawn_yaws: [SPAWNS]f32,

    fn add(self: *Draft, brush: Brush) void {
        assert(self.brush_count < self.brushes.len);
        self.brushes[self.brush_count] = brush;
        self.brush_count += 1;
    }

    fn box(self: *Draft, low: Vec3, high: Vec3, material: bake.Material) void {
        assert(low.x() < high.x());
        assert(low.y() < high.y());
        assert(low.z() < high.z());
        self.add(.{ .box = .{ .min = low, .max = high, .material = material } });
    }

    /// A box and its mirror image. `low.x` and `high.x` count from the
    /// middle, on the east side.
    fn pair(self: *Draft, low: Vec3, high: Vec3, material: ?bake.Material) void {
        assert(low.x() >= 0);
        self.box(v(-high.x(), low.y(), low.z()), v(-low.x(), high.y(), high.z()), material orelse .west);
        self.box(low, high, material orelse .east);
    }

    fn column(self: *Draft, center: Vec3, radius: f32, height: f32, material: bake.Material) void {
        assert(radius > 0);
        assert(height > 0);
        const segments: u32 = if (radius > 1) 40 else 20;
        self.add(.{ .cylinder = .{ .center = center, .radius = radius, .height = height, .segments = segments, .material = material } });
    }

    fn wall(self: *Draft, low: Vec3, high: Vec3, first_cut: u32) void {
        assert(first_cut <= self.cut_count);
        assert(self.cut_count - first_cut <= limits.MAX_WALL_CUTS);
        self.add(.{ .carved = .{ .min = low, .max = high, .cuts = self.cuts[first_cut..self.cut_count] } });
    }

    fn cut(self: *Draft, opening: carve.Cut) void {
        assert(self.cut_count < self.cuts.len);
        assert(opening.min.z() < opening.max.z());
        self.cuts[self.cut_count] = opening;
        self.cut_count += 1;
    }

    fn zone(self: *Draft, name: []const u8, low: Vec3, high: Vec3) void {
        assert(self.zone_count < self.zones.len);
        assert(name.len > 0);
        self.zones[self.zone_count] = .{ .name = name, .bounds_min = low, .bounds_max = high };
        self.zone_count += 1;
    }
};

/// Turn `plan` into the map `self.desc`.
pub noinline fn build(self: *Draft, plan: *const Plan) void {
    self.plan = plan.*;
    self.brush_count = 0;
    self.cut_count = 0;
    self.zone_count = 0;
    placeSpawns(self);
    // The roof comes first: `skyline.finish` paves the first brush.
    self.box(v(-plan.half_x, -plan.half_y, -0.5), v(plan.half_x, plan.half_y, 0), .plain);
    addEdges(self);
    addGates(self);
    for (&self.plan.lanes) |*lane| switch (lane.kind) {
        .plaza => addPlaza(self, lane),
        .bridge => addBridge(self, lane),
        .tunnel => addTunnel(self, lane),
        .arcade => addArcade(self, lane),
    };
    for (plan.dividers, 0..) |divider, index| addDivider(self, divider, @intCast(index));
    self.desc = .{
        .brushes = self.brushes[0..self.brush_count],
        .spawns = &self.spawns,
        .spawn_yaws = &self.spawn_yaws,
        .sun_dir = v(0.8 * @cos(plan.sun_angle), 0.8 * @sin(plan.sun_angle), -0.6),
        .zones = self.zones[0..self.zone_count],
        .look = .rooftop,
    };
    assert(self.brush_count > 0);
    assert(self.zone_count >= 2 + LANES);
}

fn placeSpawns(self: *Draft) void {
    const plan = &self.plan;
    const x = plan.half_x - 4;
    const y = plan.spawnY();
    assert(y > GATE_HALF_M);
    // Face the gap between the gate wall and the tower.
    const gap = (TOWER_HALF_M + y - GATE_HALF_M) / 2;
    const turn = std.math.atan2(y - gap, x - plan.gate());
    self.spawns = .{ v(-x, -y, 1), v(x, -y, 1), v(-x, y, 1), v(x, y, 1) };
    self.spawn_yaws = .{ turn, std.math.pi - turn, -turn, turn - std.math.pi };
    self.zone("west", v(-plan.half_x, -plan.half_y, 0), v(-plan.reach(), plan.half_y, 6));
    self.zone("east", v(plan.reach(), -plan.half_y, 0), v(plan.half_x, plan.half_y, 6));
    assert(std.math.isFinite(turn));
}

/// Edges of the roof. The long ones pass close to everything a player can
/// climb, so they go up to the safe height.
fn addEdges(self: *Draft) void {
    const x = self.plan.half_x;
    const y = self.plan.half_y;
    assert(x > y);
    const top = self.plan.safe_height;
    for ([_]f32{ -1, 1 }) |side| {
        const inner = side * (y - 0.5);
        const outer = side * y;
        const low = @min(inner, outer);
        const high = @max(inner, outer);
        const lip = side * (y - 0.62);
        self.box(v(-x, low, 0), v(x, high, RAIL_M), .plain);
        self.box(v(-x, @min(lip, outer), top), v(x, @max(lip, outer), top + 0.18), .plain);
        addPosts(self, .{ side * (y - 0.5), side * (y - 0.1) }, RAIL_M);
    }
    // Players can wedge themselves between two posts, so next to those the
    // short edges must clear a jump from the rail.
    const end = RAIL_M + CLIMB_M;
    self.pair(v(x - 0.5, 0.5 - y, 0), v(x, y - 0.5, end), .plain);
    self.pair(v(x - 0.62, 0.62 - y, end), v(x, y - 0.62, end + 0.18), .plain);
}

/// Posts too close together for a body, so that a long edge still shows the
/// city.
fn addPosts(self: *Draft, faces: [2]f32, from: f32) void {
    const pitch = 1.1;
    const half = 0.2;
    comptime assert(pitch - 2 * half < 0.8); // A player is 0.8 m wide.
    assert(from < self.plan.safe_height);
    for (0..40) |index| {
        const x = pitch * (@as(f32, @floatFromInt(index)) + 0.5);
        if (x + half > self.plan.half_x) break;
        self.pair(v(x - half, @min(faces[0], faces[1]), from), v(x + half, @max(faces[0], faces[1]), self.plan.safe_height), .plain);
    }
}

const GATE_HALF_M: f32 = 2.6;
const TOWER_HALF_M: f32 = 2;

/// Walls that hide each spawn from the lanes, and a tower between them.
fn addGates(self: *Draft) void {
    const x = self.plan.gate();
    const y = self.plan.spawnY();
    assert(y - GATE_HALF_M > TOWER_HALF_M + 1);
    for ([_]f32{ -y, y }) |center| {
        self.pair(v(x - 0.6, center - GATE_HALF_M, 0), v(x + 0.6, center + GATE_HALF_M, TALL_COVER_M), null);
    }
    const tower: f32 = 5.8;
    self.pair(v(x - 1.8, -TOWER_HALF_M, 0), v(x + 1.8, TOWER_HALF_M, tower), .plain);
    self.pair(v(x - 2.4, -2.6, tower), v(x + 2.4, 2.6, tower + 0.4), .plain);
    self.pair(v(x - 1.25, -1.4, tower + 0.4), v(x + 1.25, 1.4, tower + 1.9), null);
    for (0..7) |index| {
        const slat = -1.65 + 0.55 * @as(f32, @floatFromInt(index));
        self.pair(v(x - 2.05, slat - 0.06, 2.6), v(x - 1.8, slat + 0.06, tower), .plain);
    }
}

/// Low planters or tall fins between two lanes. Both leave room to change
/// lanes everywhere else.
fn addDivider(self: *Draft, divider: Divider, index: u32) void {
    assert(index + 1 < LANES);
    const below = &self.plan.lanes[index];
    const above = &self.plan.lanes[index + 1];
    const y = (below.high_y + above.low_y) / 2;
    assert(above.low_y - below.high_y > 2.5);
    const far = self.plan.reach() * 0.72;
    switch (divider) {
        .open => {},
        .planters => {
            self.pair(v(3, y - 0.4, 0), v(5.75, y + 0.4, LOW_COVER_M), .plain);
            self.pair(v(far - 1.25, y - 0.4, 0), v(far + 1.25, y + 0.4, LOW_COVER_M), null);
        },
        .fins => for ([_]f32{ 2.25, 6.5, far + 1 }) |x| {
            self.pair(v(x - 0.3, y - 0.6, 0), v(x + 0.3, y + 0.6, TALL_COVER_M), .plain);
        },
    }
}

/// Open ground. The landmark breaks the view from gate to gate, and every
/// piece of cover has a gap around it.
fn addPlaza(self: *Draft, lane: *const Lane) void {
    const y = lane.middle();
    const spread = (lane.high_y - lane.low_y) / 2;
    assert(spread > 4);
    assert(lane.half_length > 11);
    addLandmark(self, y, lane.variant % 4);
    const near: f32 = if (lane.variant < 6) 1 else -1;
    const inside = spread - 2.1;
    const tall: f32 = if (lane.variant % 3 == 0) TALL_COVER_M else LOW_COVER_M;
    addCover(self, lane.half_length * 0.42, y + near * inside, .{ .half_x = 1.3, .half_y = 0.55, .height = LOW_COVER_M, .colored = true });
    addCover(self, lane.half_length * 0.55, y - near * inside * 0.8, .{ .half_x = 0.6, .half_y = 1.2, .height = tall, .colored = false });
    addCover(self, lane.half_length * 0.86, y + near * inside * 0.45, .{ .half_x = 0.6, .half_y = 1.3, .height = TALL_COVER_M, .colored = false });
    self.zone("plaza", v(-lane.half_length * 0.7, lane.low_y, 0), v(lane.half_length * 0.7, lane.high_y, 3));
}

/// What people name when they say where they are. Nobody can climb it, and it
/// is the only thing in the middle with a yellow top.
fn addLandmark(self: *Draft, y: f32, style: u32) void {
    const top = self.plan.safe_height;
    const under = top - 0.2;
    assert(top > TALL_COVER_M + 1);
    assert(style < 4);
    switch (style) {
        0 => {
            self.column(v(0, y, 0), 2.25, under, .plain);
            self.column(v(0, y, under), 2.45, 0.2, .runner);
        },
        1 => {
            // Two overlapping slabs, offset so neither end shows the other.
            self.box(v(-0.4, y - 2.75, 0), v(0.4, y + 2.75, under), .plain);
            self.box(v(-2.5, y - 0.4, 0), v(2.5, y + 0.4, under), .plain);
            self.box(v(-2.7, y - 0.6, under), v(2.7, y + 0.6, top), .runner);
        },
        2 => {
            const first = self.cut_count;
            self.cut(.{ .min = v(-4, y - 1.3, -1), .max = v(4, y + 1.3, 3.6), .along = .x, .rise = 1.3 });
            self.wall(v(-1.1, y - 3, 0), v(1.1, y + 3, under), first);
            self.box(v(-1.4, y - 3.3, under), v(1.4, y + 3.3, top), .runner);
        },
        else => {
            for ([_]f32{ -1.9, 1.9 }) |x| for ([_]f32{ -1.9, 1.9 }) |offset| self.column(v(x, y + offset, 0), 0.6, under, .plain);
            self.box(v(-2.7, y - 2.7, under), v(2.7, y + 2.7, top), .runner);
            self.box(v(-0.9, y - 0.9, 0), v(0.9, y + 0.9, LOW_COVER_M), .plain);
        },
    }
}

/// The landmark of a map without a plaza: a water tower on the block's roof.
/// It stands on legs, so light still falls through the shaft below.
fn addWaterTower(self: *Draft, y: f32, roof: f32) void {
    assert(roof > self.plan.safe_height);
    assert(std.math.isFinite(y));
    for ([_]f32{ -1, 1 }) |side| {
        self.pair(v(1.1, y + side - 0.1, roof), v(1.3, y + side + 0.1, roof + 1.5), .plain);
    }
    self.column(v(0, y, roof + 1.5), 1.7, 1.6, .plain);
    self.column(v(0, y, roof + 3.1), 1.85, 0.2, .runner);
}

fn addCover(self: *Draft, x: f32, y: f32, size: struct { half_x: f32, half_y: f32, height: f32, colored: bool }) void {
    assert(x > size.half_x);
    assert(size.height > 0.5);
    const cap: f32 = if (size.height > 2) 0.16 else 0;
    self.pair(v(x - size.half_x, y - size.half_y, 0), v(x + size.half_x, y + size.half_y, size.height - cap), if (size.colored) null else .plain);
    if (cap > 0) self.pair(v(x - size.half_x - 0.1, y - size.half_y - 0.1, size.height - cap), v(x + size.half_x + 0.1, y + size.half_y + 0.1, size.height), .plain);
}

/// The high route, and under it a dark low one entered beside the ramps.
fn addBridge(self: *Draft, lane: *const Lane) void {
    const deck = lane.height;
    const end = lane.half_length;
    const low = lane.low_y;
    const high = lane.high_y;
    const below = deck - SLAB_M;
    assert(below > 2.3);
    assert(high - low > RAMP_WIDTH_M + 2);
    // The arch and the ramps keep to the side of the parapet, or to either
    // side when the bridge runs down the middle.
    const north = switch (lane.place) {
        .south => false,
        .middle => lane.variant % 2 == 0,
        .north => true,
    };
    const ledge = if (north) high - 0.3 else low + 0.3;
    const ramp_low = if (north) high - 0.6 - RAMP_WIDTH_M else low + 0.6;

    self.box(v(-end, low, below), v(end, high, deck), .plain);
    const foot = end + deck / RAMP_SLOPE;
    self.add(.{ .wedge = .{ .min = v(-foot, ramp_low, 0), .max = v(-end, ramp_low + RAMP_WIDTH_M, deck), .rising_axis = .x } });
    self.add(.{ .wedge = .{ .min = v(end, ramp_low, 0), .max = v(foot, ramp_low + RAMP_WIDTH_M, deck), .rising_axis = .minus_x } });

    // Portals give the deck cover and mark it from afar.
    const mast = end * 0.55;
    const top = deck + 5.4;
    for ([_][2]f32{ .{ low + 0.6, low + 1.3 }, .{ high - 1.3, high - 0.6 } }) |side| {
        self.pair(v(mast - 0.6, side[0], 0), v(mast + 0.6, side[1], below), .plain);
        self.pair(v(mast - 0.6, side[0], deck), v(mast + 0.6, side[1], top), .plain);
    }
    self.pair(v(mast - 0.6, low + 0.3, top), v(mast + 0.6, high - 0.3, top + 0.5), .plain);
    const rail = if (north) low else high - 0.3;
    self.box(v(-2.5, rail, deck), v(2.5, rail + 0.3, deck + 0.65), .runner);

    addArch(self, end - 0.6, deck, ledge, 0.5 * @as(f32, @floatFromInt(lane.variant % 4)));
    for (0..6) |index| {
        const rib = 0.9 + 1.5 * @as(f32, @floatFromInt(index));
        if (rib + 0.2 > end) break;
        self.pair(v(rib - 0.12, low + 0.05, below - 0.25), v(rib + 0.12, high - 0.05, below), .plain);
    }
    self.zone("bridge", v(-end, low, deck), v(end, high, deck + 3));
    self.zone("underpass", v(-end, low, 0), v(end, high, below));
}

/// A tied arch along the deck's edge, with its hangers. It must be steep
/// wherever a jump from the deck reaches, or players run up it and over the
/// edge of the roof.
fn addArch(self: *Draft, radius: f32, deck: f32, y: f32, extra: f32) void {
    assert(radius > 4);
    assert(extra >= 0);
    const rise = 2 + 0.42 * radius + extra;
    // Where the ellipse gets flatter than 45 degrees, the steepest walk.
    assert(rise * rise / @sqrt(radius * radius + rise * rise) > CLIMB_M + 0.4);
    self.add(.{ .arch = .{ .center = v(0, y, deck), .radius_x = radius, .radius_z = rise, .thickness = 0.5, .width = 0.5, .segments = 48 } });
    for (1..6) |index| {
        const x = radius * @as(f32, @floatFromInt(index)) / 6;
        const top = deck + 0.1 + rise * @sqrt(1 - (x / radius) * (x / radius));
        self.pair(v(x - 0.04, y - 0.04, deck), v(x + 0.04, y + 0.04, top), .plain);
    }
}

/// A solid block with a vaulted tunnel along it and doorways across it.
fn addTunnel(self: *Draft, lane: *const Lane) void {
    const y = lane.middle();
    const end = lane.half_length;
    const low = lane.low_y;
    const high = lane.high_y;
    assert(end >= 6);
    assert(high - low > 3);
    const first = self.cut_count;
    self.cut(.{ .min = v(-end - 1, y - 0.95, -1), .max = v(end + 1, y + 0.95, 2.5), .along = .x, .rise = 0.95 });
    const two_doors = lane.variant % 2 == 1;
    const door: f32 = if (two_doors) @round(end * 2) / 4 else 0;
    for ([_]f32{ -door, door }) |x| {
        self.cut(.{ .min = v(x - 0.95, low - 1, -1), .max = v(x + 0.95, high + 1, 2.5), .rise = 0.95 });
        if (!two_doors) break;
    }
    // Windows wherever half a metre of wall is left on both sides.
    for (0..5) |index| {
        const x = 2.1 * @as(f32, @floatFromInt(index));
        if (@abs(x - door) < 1.95 or x + 1 > end) continue;
        for ([_]f32{ -x, x }) |center| {
            self.cut(.{ .min = v(center - 0.5, low - 1, 1), .max = v(center + 0.5, high + 1, 1.95) });
            if (x == 0) break;
        }
    }
    const shaft: carve.Cut = .{ .min = v(-0.5, y - 0.5, 2), .max = v(0.5, y + 0.5, lane.height + 1) };
    if (!two_doors) self.cut(shaft);
    self.wall(v(-end, low, 0), v(end, high, lane.height), first);

    const roof = self.cut_count;
    if (!two_doors) self.cut(shaft);
    self.wall(v(-end - 0.4, low - 0.4, lane.height), v(end + 0.4, high + 0.4, lane.height + 0.25), roof);
    self.pair(v(1.5, y - 0.9, lane.height + 0.25), v(2.7, y + 0.9, lane.height + 1), .plain);
    for ([_]f32{ -1, 1 }) |side| self.column(v(side * 3.9, y, lane.height + 0.25), 0.45, 1.4, .plain);
    const has_plaza = for (self.plan.lanes) |other| {
        if (other.kind == .plaza) break true;
    } else false;
    if (!has_plaza) addWaterTower(self, y, lane.height + 0.25);

    // Something to fight around between the block and the gate.
    const kiosk = (end + self.plan.reach()) / 2 + 0.5;
    addCover(self, kiosk, y, .{ .half_x = 1.1, .half_y = 1.2, .height = TALL_COVER_M, .colored = false });
    self.zone("tunnel", v(-end, y - 0.95, 0), v(end, y + 0.95, 2.4));
}

/// A long wall of archways. In an outer lane the parapet is the other side
/// of the walk; in the middle a second wall is.
fn addArcade(self: *Draft, lane: *const Lane) void {
    const low = lane.low_y;
    const high = lane.high_y;
    const end = lane.half_length;
    assert(end > 8);
    const thick = 0.7;
    const middle = lane.place == .middle;
    const south = lane.place == .south;
    if (middle or !south) addArchways(self, lane, low, low + thick);
    if (middle or south) addArchways(self, lane, high - thick, high);

    // Stubs out of the outer side break the view along the walk. They stand
    // between the archways, never in one.
    const walk_low = if (middle or !south) low + thick else low + 0.5;
    const walk_high = if (middle or south) high - thick else high - 0.5;
    const half_walk = (walk_high - walk_low) / 2;
    assert(half_walk > 1.5);
    const stub = if (south) .{ walk_low, walk_low + half_walk } else .{ walk_high - half_walk, walk_high };
    self.pair(v(ARCHWAY_M - 0.3, stub[0], 0), v(ARCHWAY_M + 0.3, stub[1], TALL_COVER_M), null);
    const box_y = (walk_low + walk_high) / 2;
    self.pair(v(2 * ARCHWAY_M - 0.6, box_y - 0.6, 0), v(2 * ARCHWAY_M + 0.6, box_y + 0.6, LOW_COVER_M), .plain);

    // Slats overhead, for stripes of sun.
    if (lane.variant % 2 == 0) for (0..12) |index| {
        const x = 0.5 + 1.0 * @as(f32, @floatFromInt(index));
        if (x > end - 0.3) break;
        self.pair(v(x - 0.07, walk_low, lane.height - 0.3), v(x + 0.07, walk_high, lane.height - 0.05), .plain);
    };
    self.zone("arcade", v(-end, walk_low, 0), v(end, walk_high, 2.8));
}

/// From the middle of one archway to the pillar after it.
const ARCHWAY_M: f32 = 4.6;

fn addArchways(self: *Draft, lane: *const Lane, low: f32, high: f32) void {
    assert(low < high);
    const end = lane.half_length;
    assert(end > 8);
    const first = self.cut_count;
    // Openings sit half way between the stubs, from the middle outwards.
    for (0..3) |index| {
        const x = ARCHWAY_M * (@as(f32, @floatFromInt(index)) + 0.5);
        if (x + 1.6 > end) break;
        for ([_]f32{ -x, x }) |center| self.cut(.{ .min = v(center - 1.1, low - 1, -1), .max = v(center + 1.1, high + 1, 2.6), .rise = 1.1 });
    }
    // A window between the two middle archways.
    self.cut(.{ .min = v(-0.6, low - 1, 1), .max = v(0.6, high + 1, 1.95) });
    self.wall(v(-end, low, 0), v(end, high, lane.height), first);
    self.box(v(-end - 0.12, low - 0.12, lane.height), v(end + 0.12, high + 0.12, lane.height + 0.18), .plain);
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "generate: a seed always gives the same valid, mirrored map" {
    // Every seed must pass the bake's checks, and each brush must have its
    // mirror image. Only a mirrored map is fair without playing it.
    const first = try testing.allocator.create(Draft);
    defer testing.allocator.destroy(first);

    const second = try testing.allocator.create(Draft);
    defer testing.allocator.destroy(second);

    var layouts: [KINDS * KINDS * KINDS]bool = @splat(false);
    for (0..500) |seed| {
        const plan = planFrom(seed, @intCast(seed % limits.MAX_MAP_ATTEMPTS));
        build(first, &plan);
        build(second, &planFrom(seed, plan.attempt));
        try bake.validate(&first.desc);
        try testing.expectEqualDeep(first.desc.spawns, second.desc.spawns);
        try testing.expectEqual(first.brush_count, second.brush_count);
        for (first.desc.brushes, second.desc.brushes) |*a, *b| try testing.expectEqualDeep(a.*, b.*);
        for (first.desc.brushes) |*brush| try expectMirrored(first.desc.brushes, brush);
        try expectDesignRules(first.desc.brushes);
        var layout: usize = 0;
        for (plan.lanes) |lane| layout = layout * KINDS + @backingInt(lane.kind);
        layouts[layout] = true;
    }
    // A bridge and two of three other kinds: all 18 orders come up.
    try testing.expectEqual(18, std.mem.count(bool, &layouts, &.{true}));
}

/// The box around a brush, which is all a mirror image has to match.
fn extent(brush: *const Brush) [2]Vec3 {
    return switch (brush.*) {
        .box => |b| .{ b.min, b.max },
        .wedge => |w| .{ w.min, w.max },
        .carved => |wall| .{ wall.min, wall.max },
        .cylinder => |c| .{ c.center.sub(v(c.radius, c.radius, 0)), c.center.add(v(c.radius, c.radius, c.height)) },
        .arch => |a| .{ a.center.sub(v(a.radius_x, a.width, 0)), a.center.add(v(a.radius_x, a.width, a.radius_z)) },
    };
}

fn expectMirrored(brushes: []const Brush, brush: *const Brush) !void {
    const here = extent(brush);
    const wanted: [2]Vec3 = .{ v(-here[1].x(), here[0].y(), here[0].z()), v(-here[0].x(), here[1].y(), here[1].z()) };
    for (brushes) |*other| {
        const there = extent(other);
        if (there[0].sub(wanted[0]).length() < 1e-3 and there[1].sub(wanted[1]).length() < 1e-3) return;
    }
    return error.NoMirrorImage;
}

/// The rules of `docs/MAP_DESIGN.md` that a brush list can break.
fn expectDesignRules(brushes: []const Brush) !void {
    var yellow: u32 = 0;
    for (brushes[1..]) |*brush| {
        const low, const high = extent(brush);
        const material = switch (brush.*) {
            inline else => |shape| shape.material,
        };
        switch (material) {
            .plain => {},
            .runner => yellow += 1,
            .west => try testing.expect(high.x() <= 0),
            .east => try testing.expect(low.x() >= 0),
        }
        // Whatever stands on the ground is clearly low or clearly tall.
        if (low.z() > 0) continue;
        const top = stackTop(brushes, high, low.add(high).scale(0.5));
        try testing.expect(top <= 1.2 or top >= RAIL_M + CLIMB_M - 1e-3);
    }
    // The bridge's rail and the landmark's top.
    try testing.expectEqual(2, yellow);
}

/// How high it goes above `middle`, counting what rests on that brush.
fn stackTop(brushes: []const Brush, high: Vec3, middle: Vec3) f32 {
    var top = high.z();
    for (0..4) |_| for (brushes) |*brush| {
        const low, const above = extent(brush);
        if (@abs(low.z() - top) > 1e-3) continue;
        if (middle.x() < low.x() or middle.x() > above.x()) continue;
        if (middle.y() < low.y() or middle.y() > above.y()) continue;
        top = above.z();
    };
    return top;
}
