//! A wheat field with a hunter's stand at its south end.
//!
//! Three mown lanes cross the wheat from side to side, and a cart track runs
//! through them from the stand. Boars graze in the lanes, where they can be
//! seen whole, and cross the wheat, where only their red ridge shows.
//!
//! What stops a shot is in `solids`, and is drawn from the same list, so the
//! two agree. Leaves, the barn, the wind pump and the hills are only drawn. All
//! of those are above reach or behind the hedge.
//!
//! The wheat hides but does not stop anything. `plant` places it, and
//! `crop.zig` draws it.

const std = @import("std");
const assert = std.debug.assert;

const bake = @import("../geom/bake.zig");
const geom = @import("../geom/comptime.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const occlusion = @import("../geom/ao.zig");
const rng = @import("../core/rng.zig");
const skyline = @import("../maps/skyline.zig");

const Vec3 = math.Vec3;
const v = Vec3.init;

/// `field.metal` has the colors in this order.
pub const Paint = enum(u8) { ground, leaf_dark, leaf_light, trunk, barn, roof, trim, hay, timber, hill_near, hill_middle, hill_far, sky };

const EAST: f32 = 50;
const SOUTH: f32 = -14;
const NORTH: f32 = 74;
/// Too high to jump over, even from a bale.
const HEDGE_HIGH: f32 = 3;
const HEDGE_DEEP: f32 = 1.6;
const DECK: f32 = 2.75;
/// The ramp up to the stand: half its width, and where it starts and ends.
pub const RAMP: struct { half: f32, foot_y: f32, top_y: f32 } = .{ .half = 1, .foot_y = -10, .top_y = -3 };

/// Where a lane's middle runs, and half its width. It winds, so that nobody
/// sees all of one from its end.
pub const Lane = struct { y: f32, half: f32, turn: f32 };
pub const lanes = [_]Lane{
    .{ .y = 16, .half = 2.7, .turn = 0 },
    .{ .y = 34, .half = 3.4, .turn = 2 },
    .{ .y = 58, .half = 4.6, .turn = 4 },
};
pub const LANE_SWAY: f32 = 2.2;
pub const LANE_BEND: f32 = 0.06;

/// The middle of a lane at `x`. `field.metal` paints the same line.
pub fn laneY(lane: *const Lane, x: f32) f32 {
    assert(std.math.isFinite(x));
    assert(lane.half > 0);
    return lane.y + LANE_SWAY * @sin(x * LANE_BEND + lane.turn);
}

pub const TRACK_HALF: f32 = 1.7;
/// Around the stand's foot.
pub const CLEARING: struct { y: f32, radius: f32 } = .{ .y = 8, .radius = 7 };

fn trackX(y: f32) f32 {
    assert(std.math.isFinite(y));
    return 3.5 * @sin(y * 0.05 + 0.6) - 2;
}

const Solid = struct { brush: bake.BrushDesc, paint: Paint };

fn box(low: Vec3, high: Vec3, paint: Paint) Solid {
    return .{ .brush = .{ .box = .{ .min = low, .max = high } }, .paint = paint };
}

/// A round bale on its end. Low enough to shoot over, and high enough to hide
/// a boar from the stand.
pub const Bale = struct {
    x: f32,
    y: f32,
    /// The row it belongs to, or null if it stands alone.
    row: ?Flank,
};
/// As seen from the stand, which looks north.
pub const Flank = enum { west, east };
const BALE_RADIUS: f32 = 0.8;
const BALE_HIGH: f32 = 1.2;

fn loose(x: f32, lane: usize, aside: f32) Bale {
    // `laneY` in comptime floats would differ from the painted lane.
    return .{ .x = x, .y = laneY(&lanes[lane], x) + aside, .row = null };
}

/// Two rows of three stand in the first lane, broadside to the stand, so a
/// band of boars can gather behind each without being seen.
pub const bales = [_]Bale{
    loose(-10, 0, 0.9),
    loose(10.5, 1, -1.2),
    loose(-13, 1, 1.4),
    loose(17, 2, 0.5),
    loose(-22, 2, -1),
    loose(4.2, 2, 2.2),
    .{ .x = -21.0, .y = 12.6, .row = .west },
    .{ .x = -20.0, .y = 14.0, .row = .west },
    .{ .x = -19.0, .y = 15.4, .row = .west },
    .{ .x = 21.2, .y = 16.7, .row = .east },
    .{ .x = 20.0, .y = 18.0, .row = .east },
    .{ .x = 18.8, .y = 19.3, .row = .east },
};

const TREES = [_][2]f32{ .{ -17, 45 }, .{ 21, 25 }, .{ -24, 22 }, .{ 33, 47 } };

const solids = solids: {
    @setEvalBranchQuota(20_000);
    var out = [_]Solid{
        box(v(-EAST, SOUTH, -0.5), v(EAST, NORTH, 0), .ground),
        box(v(-EAST, SOUTH, 0), v(EAST, SOUTH + HEDGE_DEEP, HEDGE_HIGH), .leaf_dark),
        box(v(-EAST, NORTH - HEDGE_DEEP, 0), v(EAST, NORTH, HEDGE_HIGH), .leaf_dark),
        box(v(-EAST, SOUTH + HEDGE_DEEP, 0), v(-EAST + HEDGE_DEEP, NORTH - HEDGE_DEEP, HEDGE_HIGH), .leaf_dark),
        box(v(EAST - HEDGE_DEEP, SOUTH + HEDGE_DEEP, 0), v(EAST, NORTH - HEDGE_DEEP, HEDGE_HIGH), .leaf_dark),
        // The stand: a deck, the ramp up to it from behind, and rails.
        box(v(-2.6, -3, DECK - 0.2), v(2.6, 0.9, DECK), .timber),
        .{ .brush = .{ .wedge = .{ .min = v(-RAMP.half, RAMP.foot_y, 0), .max = v(RAMP.half, RAMP.top_y, DECK), .rising_axis = .y } }, .paint = .timber },
        box(v(-2.6, 0.72, DECK + 0.76), v(2.6, 0.84, DECK + 0.88), .timber),
        box(v(-2.6, -3, DECK + 0.76), v(-2.48, 0.72, DECK + 0.88), .timber),
        box(v(2.48, -3, DECK + 0.76), v(2.6, 0.72, DECK + 0.88), .timber),
        box(v(-2.6, 0.70, 0), v(-2.44, 0.86, DECK + 0.76), .timber),
        box(v(2.44, 0.70, 0), v(2.6, 0.86, DECK + 0.76), .timber),
        box(v(-2.6, -3, 0), v(-2.44, -2.84, DECK + 0.76), .timber),
        box(v(2.44, -3, 0), v(2.6, -2.84, DECK + 0.76), .timber),
    } ++ @as([bales.len + TREES.len]Solid, undefined);
    for (bales, out[out.len - TREES.len - bales.len ..][0..bales.len]) |at, *bale| {
        bale.* = .{ .brush = .{ .cylinder = .{ .center = v(at.x, at.y, 0), .radius = BALE_RADIUS, .height = BALE_HIGH, .segments = 12 } }, .paint = .hay };
    }
    for (TREES, out[out.len - TREES.len ..]) |at, *tree| {
        // Up into the leaves. This is also the top of the map, which has to
        // be above the head of a hunter on the stand.
        tree.* = .{ .brush = .{ .cylinder = .{ .center = v(at[0], at[1], 0), .radius = 0.34, .height = 4.4, .segments = 7 } }, .paint = .trunk };
    }
    break :solids out;
};

pub const desc = bake.MapDesc{
    .brushes = brushes: {
        var out: [solids.len]bake.BrushDesc = undefined;
        for (solids, &out) |solid, *brush| brush.* = solid.brush;
        const done = out;
        break :brushes &done;
    },
    // The hunter's, then the boars' (`sim/systems/respawn.zig`). The first
    // boar grazes in plain view. Later ones come in from the ends of a lane.
    .spawns = &.{
        v(0, -0.6, DECK + 1),
        laneSpot(0, -4.5),
        laneSpot(1, 45),
        laneSpot(0, -44),
        laneSpot(2, 44),
        laneSpot(1, -45),
        laneSpot(0, 43),
        laneSpot(2, -44),
    },
    .spawn_yaws = &.{ std.math.pi / 2.0, std.math.pi, std.math.pi, 0, std.math.pi, 0, std.math.pi, 0 },
    // Low, over the hunter's left shoulder. With the sun behind them, boars
    // would be black shapes.
    .sun_dir = v(0.7346, 0.4452, -0.5120),
    .look = .own,
    .death_below = -6,
};

fn laneSpot(lane: usize, x: f32) Vec3 {
    return v(x, laneY(&lanes[lane], x), 1);
}

// The drawn mesh.

/// Writes flat triangles after the collision mesh in the map's pool.
const Easel = struct {
    vertices: []geom.Vertex,
    indices: []u32,
    vertex_count: u32 = 0,
    index_count: u32 = 0,

    /// One triangle that faces away from `inside`.
    fn facet(self: *Easel, inside: Vec3, corners: [3]Vec3, paint: Paint) void {
        const area = corners[1].sub(corners[0]).cross(corners[2].sub(corners[0]));
        // Shapes that come to a point have a few without any.
        if (area.length() < 1e-7) return;
        const out = area.dot(corners[0].add(corners[1]).add(corners[2]).scale(1.0 / 3.0).sub(inside)) > 0;
        const wound = if (out) corners else [3]Vec3{ corners[0], corners[2], corners[1] };
        self.write(wound, (if (out) area else area.neg()).normalize(), paint);
    }

    fn write(self: *Easel, corners: [3]Vec3, normal: Vec3, paint: Paint) void {
        if (self.vertex_count + 3 > self.vertices.len) @panic("field vertices");
        if (self.index_count + 3 > self.indices.len) @panic("field indices");
        var marked = normal;
        marked.v[3] = @floatFromInt(@backingInt(paint));
        for (corners) |corner| {
            self.vertices[self.vertex_count] = .{ .position = corner, .normal = marked };
            self.indices[self.index_count] = self.vertex_count;
            self.vertex_count += 1;
            self.index_count += 1;
        }
    }

    fn quad(self: *Easel, inside: Vec3, corners: [4]Vec3, paint: Paint) void {
        self.facet(inside, .{ corners[0], corners[1], corners[2] }, paint);
        self.facet(inside, .{ corners[0], corners[2], corners[3] }, paint);
    }

    /// Triangles that already wind and face the right way.
    fn solid(self: *Easel, vertices: []const geom.Vertex, indices: []const u32, paint: Paint) void {
        assert(indices.len % 3 == 0);
        assert(vertices.len > 0);
        for (0..indices.len / 3) |index| {
            const corner = indices[index * 3 ..][0..3];
            const normal = vertices[corner[0]].normal;
            self.write(.{ vertices[corner[0]].position, vertices[corner[1]].position, vertices[corner[2]].position }, v(normal.x(), normal.y(), normal.z()), paint);
        }
    }

    /// A beam between two points, `half` thick each way.
    fn beam(self: *Easel, from: Vec3, to: Vec3, half: [2]f32, paint: Paint) void {
        const along = to.sub(from).normalize();
        const level = (if (@abs(along.z()) > 0.8) Vec3.x_axis else Vec3.z_axis).cross(along).normalize();
        const up = along.cross(level);
        const middle = from.lerp(to, 0.5);
        var ends: [2][4]Vec3 = undefined;
        for (&ends, [_]Vec3{ from, to }) |*end, at| {
            for (end, [_][2]f32{ .{ 1, 1 }, .{ -1, 1 }, .{ -1, -1 }, .{ 1, -1 } }) |*corner, sign| {
                corner.* = at.add(up.scale(sign[0] * half[0])).add(level.scale(sign[1] * half[1]));
            }
            self.quad(middle, end.*, paint);
        }
        for (0..4) |index| {
            const next = (index + 1) % 4;
            self.quad(middle, .{ ends[0][index], ends[0][next], ends[1][next], ends[1][index] }, paint);
        }
    }

    /// Rings of points stacked on one another, closed at both ends. Every
    /// upright round thing here is one: trunks, bales, leaves and firs.
    fn stack(self: *Easel, at: Vec3, sides: u32, rings: []const Ring, paint: Paint) void {
        assert(sides >= 3);
        assert(rings.len >= 2);
        for (rings[0 .. rings.len - 1], rings[1..]) |*low, *high| {
            const middle = at.add(v(0, 0, (low.z + high.z) * 0.5));
            for (0..sides) |side| self.quad(middle, .{ low.point(at, side, sides), low.point(at, side + 1, sides), high.point(at, side + 1, sides), high.point(at, side, sides) }, paint);
        }
        const middle = at.add(v(0, 0, (rings[0].z + rings[rings.len - 1].z) * 0.5));
        for ([_]*const Ring{ &rings[0], &rings[rings.len - 1] }) |ring| {
            const centre = at.add(v(0, 0, ring.z));
            for (0..sides) |side| self.facet(middle, .{ centre, ring.point(at, side, sides), ring.point(at, side + 1, sides) }, paint);
        }
    }
};

const Ring = struct {
    z: f32,
    radius: f32,
    turn: f32 = 0,
    /// How uneven it is, and which way. Zero is a true circle.
    lump: f32 = 0,
    seed: f32 = 0,

    fn point(self: *const Ring, at: Vec3, side: usize, sides: u32) Vec3 {
        const step: f32 = @floatFromInt(side % sides);
        const angle = 2 * std.math.pi * step / @as(f32, @floatFromInt(sides)) + self.turn;
        const radius = self.radius * (1 + self.lump * @sin(step * 2.4 + self.seed));
        return at.add(v(radius * @cos(angle), radius * @sin(angle), self.z));
    }
};

/// Draw the field into what is left of the map's pool.
pub fn finish(pool: *bake.MapPool, ambient: *occlusion.AoPool) skyline.Surface {
    assert(pool.map.vertices.len > 0);
    assert(pool.map.spawns.len == desc.spawns.len);
    var easel = Easel{ .vertices = pool.vertices[pool.map.vertices.len..], .indices = pool.indices[pool.map.indices.len..] };
    // The ground first, far past the hedge, so the hills stand on it.
    easel.write(.{ v(-260, -260, 0), v(260, -260, 0), v(260, 260, 0) }, Vec3.z_axis, .ground);
    easel.write(.{ v(-260, -260, 0), v(260, 260, 0), v(-260, 260, 0) }, Vec3.z_axis, .ground);
    for (solids[1..]) |*solid| drawSolid(&easel, solid);
    drawHedgeTop(&easel);
    for (TREES, 0..) |at, index| drawFir(&easel, v(at[0], at[1], 0), .{ .low = 2.7, .high = 11, .radius = 2.9, .seed = @floatFromInt(index), .paint = .leaf_light });
    drawWoods(&easel);
    drawHills(&easel);
    drawBarn(&easel, v(27, 86, 0));
    drawPump(&easel, v(-20, 81, 0));
    drawSky(&easel);
    if (easel.vertex_count > ambient.ao_values.len) @panic("field light");
    // This look has no baked light. The mesh wants a value for each vertex.
    @memset(ambient.ao_values[0..easel.vertex_count], 1);
    ambient.count = easel.vertex_count;
    return .{ .vertices = easel.vertices[0..easel.vertex_count], .indices = easel.indices[0..easel.index_count], .light = ambient.slice() };
}

fn drawSolid(easel: *Easel, solid: *const Solid) void {
    switch (solid.brush) {
        .box => |b| {
            const mesh = geom.boxMesh(b.min, b.max);
            easel.solid(&mesh.vertices, &mesh.indices, solid.paint);
        },
        .wedge => |w| {
            const mesh = geom.wedgeMesh(w.min, w.max, w.rising_axis);
            easel.solid(&mesh.vertices, &mesh.indices, solid.paint);
        },
        .cylinder => |c| easel.stack(c.center, c.segments, &.{ .{ .z = 0, .radius = c.radius }, .{ .z = c.height, .radius = c.radius } }, solid.paint),
        // `solids` holds none.
        .arch, .carved => unreachable,
    }
}

fn drawCrown(easel: *Easel, at: Vec3, radius: f32, high: f32, seed: f32, paint: Paint) void {
    assert(radius > 0);
    assert(high > 0);
    var rings: [6]Ring = undefined;
    for (&rings, [_][2]f32{ .{ -1, 0.05 }, .{ -0.95, 0.5 }, .{ -0.45, 0.95 }, .{ 0.25, 0.9 }, .{ 0.8, 0.5 }, .{ 1, 0.05 } }, 0..) |*ring, shape, index| {
        ring.* = .{ .z = shape[0] * high, .radius = shape[1] * radius, .turn = seed, .lump = 0.12, .seed = seed + @as(f32, @floatFromInt(index)) * 1.9 };
    }
    easel.stack(at, 7, &rings, paint);
}

/// Bushes along the hedge, so that it does not look like a wall. They only
/// add to its top, where nobody gets.
fn drawHedgeTop(easel: *Easel) void {
    const step = 1.9;
    const inset = HEDGE_DEEP * 0.5;
    for ([_][4]f32{
        .{ -EAST, SOUTH + inset, 1, 0 },
        .{ -EAST, NORTH - inset, 1, 0 },
        .{ -EAST + inset, SOUTH, 0, 1 },
        .{ EAST - inset, SOUTH, 0, 1 },
    }, 0..) |side, number| {
        const long = if (side[2] > 0) 2 * EAST else NORTH - SOUTH;
        const count: u32 = @intFromFloat(long / step);
        for (0..count) |index| {
            const f: f32 = @floatFromInt(index);
            const seed = f * 1.7 + @as(f32, @floatFromInt(number)) * 5;
            const along = (f + 0.5) * step;
            const at = v(side[0] + side[2] * along, side[1] + side[3] * along, HEDGE_HIGH - 0.1);
            drawCrown(easel, at, 1.25 + 0.2 * @sin(seed), 0.75 + 0.25 * @sin(seed * 2.3), seed, if (@sin(seed * 3.1) > 0) .leaf_light else .leaf_dark);
        }
    }
}

const WOODS: u32 = 150;

/// Trees behind the hedge, thick enough to end the view.
fn drawWoods(easel: *Easel) void {
    var random = rng.init(0x40_6F1E1D);
    for (0..WOODS) |index| {
        const angle = 2 * std.math.pi * @as(f32, @floatFromInt(index)) / @as(f32, WOODS) + rng.next_range_f32(&random, -0.03, 0.03);
        const out = rng.next_range_f32(&random, 0, 14);
        const at = v((58 + out) * @cos(angle) * 1.08, 30 + (52 + out) * @sin(angle) * 1.08, 0);
        const size = rng.next_range_f32(&random, 0.8, 1.35);
        const seed = rng.next_range_f32(&random, 0, 9);
        const paint: Paint = if (rng.next_f32(&random) < 0.5) .leaf_dark else .leaf_light;
        const fir = rng.next_f32(&random) < 0.8;
        // The field's corners reach out past the ring.
        if (@abs(at.x()) < EAST + 3 and at.y() > SOUTH - 3 and at.y() < NORTH + 3) continue;
        // Leave the barn and the pump in the open.
        if (at.y() > 60 and (@abs(at.x() - 27) < 13 or @abs(at.x() + 20) < 5)) continue;
        easel.stack(at, 5, &.{ .{ .z = 0, .radius = 0.32 * size }, .{ .z = 2.8 * size, .radius = 0.22 * size } }, .trunk);
        if (!fir) {
            drawCrown(easel, at.add(v(0, 0, 4.6 * size)), 3 * size, 2.7 * size, seed, paint);
            continue;
        }
        drawFir(easel, at, .{ .low = 1.5 * size, .high = (9 + 4 * @abs(@sin(seed))) * size, .radius = 2.9 * size, .seed = seed, .paint = paint });
    }
}

const Fir = struct { low: f32, high: f32, radius: f32, seed: f32, paint: Paint };
const FIR_TIERS = 5;

/// The branches of a fir: tiers of jagged skirts, each one tucked into the one
/// above. The trunk is drawn apart from them, because some can be shot at.
fn drawFir(easel: *Easel, at: Vec3, fir: Fir) void {
    assert(fir.high > fir.low);
    assert(fir.radius > 0);
    const step = (fir.high - fir.low) / (FIR_TIERS + 0.6);
    for (0..FIR_TIERS) |tier| {
        const f: f32 = @floatFromInt(tier);
        const wide = fir.radius * (1 - 0.82 * f / FIR_TIERS);
        const foot = fir.low + step * f;
        const turn = fir.seed + 0.9 * f;
        const tip: f32 = if (tier + 1 == FIR_TIERS) 0.02 else 0.24 * wide;
        easel.stack(at, 8, &.{
            .{ .z = foot, .radius = wide, .turn = turn, .lump = 0.2, .seed = turn * 2.7 },
            .{ .z = foot + 1.45 * step, .radius = tip, .turn = turn + 0.2 },
        }, fir.paint);
    }
}

const HILL_SIDES = 64;

/// Rings of low-poly hills, one behind the other, all nearer than the far
/// plane.
fn drawHills(easel: *Easel) void {
    for ([_]f32{ 98, 116, 134 }, [_]f32{ 11, 22, 36 }, [_]Paint{ .hill_near, .hill_middle, .hill_far }, 0..) |radius, high, paint, number| {
        const shift: f32 = @floatFromInt(number);
        for (0..HILL_SIDES) |side| {
            const here = slope(side, .{ .radius = radius, .high = high, .shift = shift });
            const next = slope((side + 1) % HILL_SIDES, .{ .radius = radius, .high = high, .shift = shift });
            // They face the field: away from a point far outside of it.
            const outside = v(here[0].x() * 3, 30 + (here[0].y() - 30) * 3, -100);
            for (0..here.len - 1) |row| easel.quad(outside, .{ here[row], next[row], next[row + 1], here[row + 1] }, paint);
        }
    }
}

/// One line up a hill: its foot, an uneven middle and its top. The middle is
/// what gives each facet its own tone.
fn slope(side: usize, hill: struct { radius: f32, high: f32, shift: f32 }) [3]Vec3 {
    assert(side < HILL_SIDES);
    assert(hill.high > 0);
    const step: f32 = @floatFromInt(side);
    const angle = 2 * std.math.pi * step / HILL_SIDES;
    const rough = @sin(step * 2.4 + hill.shift * 1.7);
    const top = hill.high * (0.62 + 0.22 * @sin(angle * 5 + hill.shift * 2) + 0.14 * @sin(angle * 11 + hill.shift) + 0.07 * rough);
    const way = v(@cos(angle), @sin(angle), 0);
    const middle = v(0, 30, 0);
    return .{
        middle.add(way.scale(hill.radius - 9)),
        middle.add(way.scale(hill.radius - 5 + 2.5 * rough)).add(v(0, 0, top * (0.5 + 0.13 * @sin(step * 4.1)))),
        middle.add(way.scale(hill.radius)).add(v(0, 0, top)),
    };
}

fn drawBarn(easel: *Easel, at: Vec3) void {
    const wide = 6;
    const deep = 5;
    const outline = [_][2]f32{ .{ -wide, 0 }, .{ wide, 0 }, .{ wide, 5.4 }, .{ wide * 0.62, 8.2 }, .{ 0, 9.6 }, .{ -wide * 0.62, 8.2 }, .{ -wide, 5.4 } };
    const middle = at.add(v(0, 0, 3));
    for ([_]f32{ -deep, deep }) |y| for (1..outline.len - 1) |index| {
        var corners: [3]Vec3 = undefined;
        for (&corners, [_]usize{ 0, index, index + 1 }) |*corner, which| corner.* = at.add(v(outline[which][0], y, outline[which][1]));
        easel.facet(middle, corners, .barn);
    };
    for ([_]f32{ -wide, wide }) |x| easel.quad(middle, .{ at.add(v(x, -deep, 0)), at.add(v(x, deep, 0)), at.add(v(x, deep, 5.4)), at.add(v(x, -deep, 5.4)) }, .barn);
    // The roof hangs over all around.
    for (2..6) |index| {
        const a = outline[index];
        const b = outline[index + 1];
        const eave = deep + 0.5;
        easel.quad(middle, .{ at.add(v(a[0] * 1.06, -eave, a[1] + 0.12)), at.add(v(a[0] * 1.06, eave, a[1] + 0.12)), at.add(v(b[0] * 1.06, eave, b[1] + 0.12)), at.add(v(b[0] * 1.06, -eave, b[1] + 0.12)) }, .roof);
    }
    const front = -deep - 0.06;
    for ([_][4]f32{ .{ -2, 0, -2, 3.8 }, .{ 2, 0, 2, 3.8 }, .{ -2.1, 3.8, 2.1, 3.8 }, .{ -2, 0.1, 2, 3.7 }, .{ 2, 0.1, -2, 3.7 } }) |strip| {
        easel.beam(at.add(v(strip[0], front, strip[1])), at.add(v(strip[2], front, strip[3])), .{ 0.12, 0.05 }, .trim);
    }
    easel.beam(at.add(v(-0.7, front, 6.6)), at.add(v(0.7, front, 6.6)), .{ 0.8, 0.06 }, .trim);
}

/// A wind pump: the landmark for the west side, as the barn is for the east.
fn drawPump(easel: *Easel, at: Vec3) void {
    const top = 11;
    for ([_][2]f32{ .{ -1, -1 }, .{ 1, -1 }, .{ 1, 1 }, .{ -1, 1 } }) |side| {
        easel.beam(at.add(v(side[0] * 1.5, side[1] * 1.5, 0)), at.add(v(side[0] * 0.25, side[1] * 0.25, top)), .{ 0.09, 0.09 }, .trim);
    }
    for ([_]f32{ 3, 6, 8.6 }) |z| {
        const r = 1.5 - 1.25 * z / top;
        for ([_]f32{ -r, r }) |side| {
            easel.beam(at.add(v(-r, side, z)), at.add(v(r, side, z)), .{ 0.06, 0.05 }, .trim);
            easel.beam(at.add(v(side, -r, z)), at.add(v(side, r, z)), .{ 0.06, 0.05 }, .trim);
        }
    }
    easel.beam(at.add(v(0, 0, top + 0.1)), at.add(v(0.4, 2.6, top + 0.1)), .{ 0.45, 0.04 }, .barn);
    const hub = at.add(v(0, -0.7, top + 0.1));
    for (0..12) |index| {
        const angle = 2 * std.math.pi * @as(f32, @floatFromInt(index)) / 12.0;
        const out = v(@cos(angle), 0, @sin(angle));
        easel.beam(hub.add(out.scale(0.35)), hub.add(out.scale(2.1)), if (@abs(out.z()) > 0.8) .{ 0.3, 0.03 } else .{ 0.03, 0.3 }, if (index % 2 == 0) .barn else .trim);
    }
}

/// A cube around the eye, seen from inside. The shader puts it behind all.
fn drawSky(easel: *Easel) void {
    const cube = geom.boxMesh(v(-1, -1, -1), v(1, 1, 1));
    for (0..cube.indices.len / 3) |index| {
        const corner = cube.indices[index * 3 ..][0..3];
        easel.write(.{ cube.vertices[corner[0]].position, cube.vertices[corner[2]].position, cube.vertices[corner[1]].position }, Vec3.z_axis, .sky);
    }
}

/// One clump of wheat, as `field.metal` reads it.
pub const Tuft = extern struct { x: f32, y: f32, size: f32, turn: f32 };

const TUFT_SPACING_M: f32 = 0.40;

/// Whether wheat grows here.
fn sown(x: f32, y: f32) bool {
    if (@abs(x) > EAST - HEDGE_DEEP or y < SOUTH + HEDGE_DEEP or y > NORTH - HEDGE_DEEP) return false;
    for (&lanes) |*lane| if (@abs(y - laneY(lane, x)) < lane.half) return false;
    if (@abs(x - trackX(y)) < TRACK_HALF) return false;
    if (@abs(x) < 4 and y < 3) return false;
    for (&bales) |*bale| if (@abs(x - bale.x) < BALE_RADIUS and @abs(y - bale.y) < BALE_RADIUS) return false;
    const north = y - CLEARING.y;
    return x * x + north * north > CLEARING.radius * CLEARING.radius;
}

/// Fill `out` with the field's wheat and return how much there is.
pub fn plant(out: *[limits.MAX_CROP_TUFTS]Tuft) u32 {
    comptime assert(@sizeOf(Tuft) == 16);
    var random = rng.init(0x3EA7);
    var count: u32 = 0;
    const columns: u32 = @intFromFloat(2 * EAST / TUFT_SPACING_M);
    const rows: u32 = @intFromFloat((NORTH - SOUTH) / TUFT_SPACING_M);
    for (0..rows) |row| for (0..columns) |column| {
        // A shaken grid leaves neither rows nor bald patches.
        const x = -EAST + (@as(f32, @floatFromInt(column)) + rng.next_f32(&random)) * TUFT_SPACING_M;
        const y = SOUTH + (@as(f32, @floatFromInt(row)) + rng.next_f32(&random)) * TUFT_SPACING_M;
        if (!sown(x, y)) continue;
        if (count == out.len) @panic("MAX_CROP_TUFTS is too small for this field");
        out[count] = .{ .x = x, .y = y, .size = rng.next_range_f32(&random, 0.80, 1.08), .turn = rng.next_range_f32(&random, 0, 2 * std.math.pi) };
        count += 1;
    };
    assert(count > 0);
    return count;
}

const testing = std.testing;

test "hog field: every spawn has room, and the stand sees into every lane" {
    // Boars must start in the open, and the hunter must see the lanes over
    // the rail, or there is nothing to shoot.
    const accel = @import("../core/bvh.zig");
    const pool = try testing.allocator.create(bake.MapPool);
    defer testing.allocator.destroy(pool);
    const tree = try testing.allocator.create(accel.Bvh);
    defer testing.allocator.destroy(tree);
    const map = try bake.bake(pool, &desc);
    geom.buildTree(tree, map);

    const eye = v(0, -0.6, DECK + 1.6);
    for (desc.spawns[1..]) |spawn| {
        for ([_]Vec3{ Vec3.x_axis, Vec3.y_axis, Vec3.x_axis.neg(), Vec3.y_axis.neg() }) |way| {
            try testing.expect(!accel.traceRay(tree, math.Ray.init(spawn, way), 1.5).hit);
        }
        try testing.expect(accel.traceRay(tree, math.Ray.init(spawn, Vec3.z_axis.neg()), 1.1).hit);
    }
    for (&lanes) |*lane| {
        const boar = v(5, laneY(lane, 5), 0.7);
        const way = boar.sub(eye);
        try testing.expect(!accel.traceRay(tree, math.Ray.init(eye, way.normalize()), way.length() - 0.5).hit);
    }
}

test "hog field: wheat fits its cap and keeps out of the lanes" {
    const tufts = try testing.allocator.create([limits.MAX_CROP_TUFTS]Tuft);
    defer testing.allocator.destroy(tufts);
    const count = plant(tufts);
    // Fewer would leave the ground showing.
    try testing.expect(count > 30_000);
    for (tufts[0..count]) |tuft| for (&lanes) |*lane| {
        try testing.expect(@abs(tuft.y - laneY(lane, tuft.x)) >= lane.half);
    };
}
