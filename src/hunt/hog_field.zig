//! A wheat field with a hunter's stand at its south end.
//!
//! Three mown lanes cross the wheat from side to side, and a cart track runs
//! through them from the stand. Hogs graze in the lanes, where they can be
//! seen whole, and cross the wheat, where only their red ridge shows.
//!
//! Or it is a marsh: reeds for the wheat, creeks for the lanes, stumps for the
//! bales and a fishing camp for the farm. Or it is a logging camp in the snow:
//! frosted grass, lanes of snow, and boulders. All that is solid has the same
//! shape on each, so the herd finds its way on any.
//!
//! `plan.zig` says where things stand, and that differs from level to level.
//!
//! What stops a shot is in `Level.solids`, and is drawn from the same places,
//! so the two agree. Leaves, the barn, the wind pump and the hills are only drawn. All
//! of those are above reach or behind the hedge.
//!
//! The wheat and the brush hide but do not stop anything. `plant` places the
//! wheat, and `crop.zig` draws it.

const std = @import("std");
const assert = std.debug.assert;

const accel = @import("../core/bvh.zig");
const bake = @import("../geom/bake.zig");
const geom = @import("../geom/comptime.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const occlusion = @import("../geom/ao.zig");
const plans = @import("plan.zig");
const rng = @import("../core/rng.zig");
const outdoor = @import("../maps/outdoor.zig");

const Vec3 = math.Vec3;
const v = Vec3.init;

/// `field.metal` has the colors in this order, once for each land.
pub const Paint = enum(u8) { ground, leaf_dark, leaf_light, trunk, barn, roof, trim, hay, timber, gourd, hill_near, hill_middle, hill_far, sky };

const EAST: f32 = 50;
const SOUTH: f32 = -14;
const NORTH: f32 = 74;
/// Too high to jump over, even from a bale.
const HEDGE_HIGH: f32 = 3;
const HEDGE_DEEP: f32 = 1.6;
const DECK: f32 = 2.75;
/// Where a hunter starts, on the stand.
pub const STAND: Vec3 = v(0, -0.6, DECK + 1);
/// The ramp up to the stand: half its width, and where it starts and ends.
pub const RAMP: struct { half: f32, foot_y: f32, top_y: f32 } = .{ .half = 1, .foot_y = -10, .top_y = -3 };

pub const TRACK_HALF: f32 = 1.7;
/// Around the stand's foot.
pub const CLEARING: struct { y: f32, radius: f32 } = .{ .y = 8, .radius = 7 };

/// On a trail: the gate in the north hedge, and where hunters start in front of
/// the one in the south.
pub const GATE: struct { x: f32, y: f32, half: f32 } = .{ .x = plans.trackX(NORTH - HEDGE_DEEP), .y = NORTH - HEDGE_DEEP, .half = 2.4 };
pub const START: Vec3 = v(plans.trackX(-9), -9, 1);

/// What the hedges enclose, where everybody stays, up to more than a jump over
/// the stand.
pub const BOUNDS: struct { low: Vec3, high: Vec3 } = .{ .low = v(-EAST + HEDGE_DEEP, SOUTH + HEDGE_DEEP, 0), .high = v(EAST - HEDGE_DEEP, NORTH - HEDGE_DEEP, 2 * HEDGE_HIGH + 2) };

const Solid = struct { brush: bake.BrushDesc, paint: Paint };

fn box(low: Vec3, high: Vec3, paint: Paint) Solid {
    return .{ .brush = .{ .box = .{ .min = low, .max = high } }, .paint = paint };
}

const BALE_RADIUS: f32 = 0.8;
const BALE_HIGH: f32 = 1.2;
const TRUNK_RADIUS: f32 = 0.5;
/// Where a fir's branches start: above the eye of a hunter on the stand, so
/// that no tree, however wide, hides what is on the ground behind it.
const BRANCHES_Z: f32 = 4.6;

/// The same on every field: the ground and the hedge.
const shell = [_]Solid{
    box(v(-EAST, SOUTH, -0.5), v(EAST, NORTH, 0), .ground),
    box(v(-EAST, SOUTH, 0), v(EAST, SOUTH + HEDGE_DEEP, HEDGE_HIGH), .leaf_dark),
    box(v(-EAST, NORTH - HEDGE_DEEP, 0), v(EAST, NORTH, HEDGE_HIGH), .leaf_dark),
    box(v(-EAST, SOUTH + HEDGE_DEEP, 0), v(-EAST + HEDGE_DEEP, NORTH - HEDGE_DEEP, HEDGE_HIGH), .leaf_dark),
    box(v(EAST - HEDGE_DEEP, SOUTH + HEDGE_DEEP, 0), v(EAST, NORTH - HEDGE_DEEP, HEDGE_HIGH), .leaf_dark),
};
/// The stand: a deck, the ramp up to it from behind, and rails.
const stand = [_]Solid{
    box(v(-2.6, -3, DECK - 0.2), v(2.6, 0.9, DECK), .timber),
    .{ .brush = .{ .wedge = .{ .min = v(-RAMP.half, RAMP.foot_y, 0), .max = v(RAMP.half, RAMP.top_y, DECK), .rising_axis = .y } }, .paint = .timber },
    box(v(-2.6, 0.72, DECK + 0.76), v(2.6, 0.84, DECK + 0.88), .timber),
    box(v(-2.6, -3, DECK + 0.76), v(-2.48, 0.72, DECK + 0.88), .timber),
    box(v(2.48, -3, DECK + 0.76), v(2.6, 0.72, DECK + 0.88), .timber),
    box(v(-2.6, 0.70, 0), v(-2.44, 0.86, DECK + 0.76), .timber),
    box(v(2.44, 0.70, 0), v(2.6, 0.86, DECK + 0.76), .timber),
    box(v(-2.6, -3, 0), v(-2.44, -2.84, DECK + 0.76), .timber),
    box(v(2.44, -3, 0), v(2.6, -2.84, DECK + 0.76), .timber),
};
/// What a trail has instead: two gates, and a cart to climb on, where no hog
/// gets at a hunter. The gates stand before the hedge and are as solid, because
/// nobody walks through one: the next field takes the place of this one.
const gates = gateAt(GATE.x, GATE.y, -1) ++ gateAt(START.x(), SOUTH + HEDGE_DEEP, 1) ++ [_]Solid{
    box(v(4.6, 4.4, 0), v(7.2, 6, 1.1), .timber),
};
comptime {
    // Every field has the same number of solids, whatever it is for.
    assert(gates.len == stand.len);
}

/// Posts, a beam across them and a red door, `side` of the hedge at `y`.
fn gateAt(x: f32, y: f32, side: f32) [4]Solid {
    assert(@abs(side) == 1);
    const Slab = struct {
        fn of(from: f32, to: f32, edge: f32, deep: f32, low: f32, high: f32, paint: Paint) Solid {
            return box(v(from, @min(edge, edge + deep), low), v(to, @max(edge, edge + deep), high), paint);
        }
    };
    return .{
        Slab.of(x - GATE.half - 0.4, x - GATE.half, y, 0.8 * side, 0, 3.7, .trim),
        Slab.of(x + GATE.half, x + GATE.half + 0.4, y, 0.8 * side, 0, 3.7, .trim),
        Slab.of(x - GATE.half - 0.7, x + GATE.half + 0.7, y, 0.85 * side, 3.7, 4.05, .trim),
        // In front of the leaves that hang out of the hedge.
        Slab.of(x - GATE.half, x + GATE.half, y, 0.65 * side, 0, 2.7, .barn),
    };
}

const FIXED: u32 = shell.len + stand.len;
/// The goods come last, so that their triangles are the end of the mesh.
const FIRST_GOOD: u32 = FIXED + plans.BALES + plans.TREES;
const SOLIDS: u32 = FIRST_GOOD + plans.GOODS;

/// A plan as the engine's map. It points into itself, so it must not move.
pub const Level = struct {
    plan: plans.Plan,
    solids: [SOLIDS]Solid,
    brushes: [SOLIDS]bake.BrushDesc,
    spawns: [1 + plans.entries.len]Vec3,
    desc: bake.MapDesc,
    /// Where the goods start in the drawn mesh. Set by `finish`.
    goods_first: u32,

    pub noinline fn initInPlace(self: *Level, plan: *const plans.Plan) void {
        self.plan = plan.*;
        self.solids[0..FIXED].* = shell ++ if (plan.site == .stand) stand else gates;
        for (self.solids[FIXED..][0..plans.BALES], &plan.bales) |*solid, at| {
            solid.* = .{ .brush = .{ .cylinder = .{ .center = v(at.x, at.y, 0), .radius = BALE_RADIUS, .height = BALE_HIGH, .segments = 12 } }, .paint = .hay };
        }
        for (self.solids[FIXED + plans.BALES ..][0..plans.TREES], &plan.trees) |*solid, at| {
            // Up into the leaves. This is also the top of the map, which has
            // to be above the head of a hunter on the stand.
            solid.* = .{ .brush = .{ .cylinder = .{ .center = v(at.x, at.y, 0), .radius = TRUNK_RADIUS, .height = BRANCHES_Z + 0.8, .segments = 7 } }, .paint = .trunk };
        }
        for (self.solids[FIRST_GOOD..], &plan.goods) |*solid, *good| {
            const half = shapeOf(good.ware);
            solid.* = box(v(good.x - half.x(), good.y - half.y(), 0), v(good.x + half.x(), good.y + half.y(), half.z()), .timber);
        }
        for (&self.solids, &self.brushes) |*solid, *brush| brush.* = solid.brush;
        // The hunter's, then the hogs' (`rules.spotFor`).
        self.spawns[0] = if (plan.site == .stand) STAND else START;
        for (self.spawns[1..], 0..) |*spawn, index| {
            const at = plan.entry(index);
            spawn.* = v(at.x, at.y, 1);
        }
        self.desc = .{
            .brushes = &self.brushes,
            .spawns = &self.spawns,
            .spawn_yaws = &spawn_yaws,
            // Low, over the hunter's left shoulder. With the sun behind them,
            // hogs would be black shapes.
            .sun_dir = v(0.7346, 0.4452, -0.5120),
            .look = .own,
            .death_below = -6,
        };
        self.goods_first = 0;
        assert(self.desc.brushes.len == SOLIDS);
        assert(self.desc.spawns.len == self.desc.spawn_yaws.len);
    }
};

const spawn_yaws = [1 + plans.entries.len]f32{ std.math.pi / 2.0, std.math.pi, std.math.pi, 0, std.math.pi, 0, std.math.pi, 0, std.math.pi };

/// What a good takes up: half its width and depth, and its whole height.
fn shapeOf(ware: plans.Ware) Vec3 {
    return switch (ware) {
        .crates => v(0.8, 0.45, 1.25),
        .trough => v(1.0, 0.4, 0.65),
        .hives => v(1.0, 0.35, 1.0),
        .pumpkins => v(0.8, 0.6, 0.6),
    };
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

    /// Add triangles without any size until there are `vertex_count`.
    fn fill(self: *Easel, vertex_count: u32) void {
        if (self.vertex_count > vertex_count) std.debug.panic("room for {d} field vertices, {d} drawn", .{ vertex_count, self.vertex_count });
        assert((vertex_count - self.vertex_count) % 3 == 0);
        while (self.vertex_count < vertex_count) self.write(@splat(Vec3.zero), Vec3.z_axis, .ground);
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

/// How many vertices every field is drawn with. The rest is filled up with
/// triangles that show nothing, so one level fits into another's buffers.
pub const FIELD_VERTICES: u32 = 180_000;

/// Draw the field into what is left of the map's pool.
pub fn finish(level: *Level, pool: *bake.MapPool, ambient: *occlusion.AoPool) outdoor.Surface {
    assert(pool.map.vertices.len > 0);
    assert(pool.map.spawns.len == level.spawns.len);
    const plan = &level.plan;
    var easel = Easel{ .vertices = pool.vertices[pool.map.vertices.len..], .indices = pool.indices[pool.map.indices.len..] };
    // The ground first, far past the hedge, so the hills stand on it.
    easel.write(.{ v(-260, -260, 0), v(260, -260, 0), v(260, 260, 0) }, Vec3.z_axis, .ground);
    easel.write(.{ v(-260, -260, 0), v(260, 260, 0), v(-260, 260, 0) }, Vec3.z_axis, .ground);
    for (level.solids[1..FIRST_GOOD]) |*solid| drawSolid(&easel, solid);
    level.goods_first = easel.vertex_count;
    for (&plan.goods) |*good| {
        const first = easel.vertex_count;
        switch (plan.land) {
            .farm => drawGood(&easel, good),
            .marsh => drawGear(&easel, good),
            .snow => drawSupplies(&easel, good),
        }
        easel.fill(first + GOOD_VERTICES);
    }
    drawHedgeTop(&easel);
    for (plan.bales) |bale| switch (plan.land) {
        .farm => {},
        .marsh => drawStump(&easel, v(bale.x, bale.y, 0)),
        .snow => drawBoulder(&easel, v(bale.x, bale.y, 0)),
    };
    for (&plan.trees, 0..) |at, index| drawTree(&easel, plan.land, v(at.x, at.y, 0), @floatFromInt(index));
    for (&plan.shrubs, 0..) |*shrub, index| drawShrub(&easel, shrub, @floatFromInt(index));
    drawWoods(&easel, plan.land);
    drawHills(&easel, plan.land);
    // One landmark in the east and one in the west.
    const east = v(27, 86, 0);
    const west = v(-20, 81, 0);
    switch (plan.land) {
        .farm => {
            drawBarn(&easel, east);
            drawPump(&easel, west);
        },
        .marsh => {
            drawBoathouse(&easel, east);
            drawTank(&easel, west);
        },
        .snow => {
            drawCabin(&easel, east);
            drawLookout(&easel, west);
        },
    }
    drawSky(&easel);
    easel.fill(FIELD_VERTICES);
    // This look has no baked light, so what the mesh carries for each vertex
    // is free to tell the ground's shader where the lanes are.
    @memset(ambient.ao_values[0..FIELD_VERTICES], 0);
    for (&plan.lanes, 0..) |lane, index| ambient.ao_values[index * 3 ..][0..3].* = .{ lane.y, lane.half, lane.turn };
    ambient.ao_values[3 * plans.LANES ..][0..3].* = .{ @floatFromInt(@backingInt(plan.land)), plan.land.sway(), plan.land.bend() };
    ambient.count = FIELD_VERTICES;
    return .{ .vertices = easel.vertices[0..FIELD_VERTICES], .indices = easel.indices[0..FIELD_VERTICES], .light = ambient.slice() };
}

/// The part of the drawn mesh that a wreck changed.
pub const Patch = struct { first: u32, vertices: []const geom.Vertex };

/// Break a good for everybody who moves or shoots: nobody runs into it any
/// more. `wreck` draws the pieces.
pub fn clear(pool: *bake.MapPool, tree: *accel.Bvh, index: u32) void {
    assert(index < plans.GOODS);
    assert(pool.map.vertices.len > 0);
    // Its box goes under the ground. Taking it out would mean a new tree.
    const Box = @TypeOf(geom.boxMesh(Vec3.zero, Vec3.zero));
    const corners: u32 = @typeInfo(@FieldType(Box, "vertices")).array.len;
    const edges: u32 = @typeInfo(@FieldType(Box, "indices")).array.len;
    const after = plans.GOODS - index;
    const solid_count: u32 = @intCast(pool.map.vertices.len);
    for (pool.vertices[solid_count - after * corners ..][0..corners]) |*vertex| {
        assert(vertex.position.z() >= 0);
        vertex.position = vertex.position.sub(v(0, 0, 2));
    }
    const triangles = @divExact(edges, 3);
    accel.refit(tree, tree.tri_count - after * triangles, triangles);
}

/// Draw a good in pieces, where `finish` drew it whole.
pub fn wreck(level: *const Level, pool: *bake.MapPool, index: u32) Patch {
    assert(index < plans.GOODS);
    assert(level.goods_first > 0);
    const solid_count: u32 = @intCast(pool.map.vertices.len);
    const first = level.goods_first + index * GOOD_VERTICES;
    var easel = Easel{ .vertices = pool.vertices[solid_count..], .indices = pool.indices[pool.map.indices.len..], .vertex_count = first, .index_count = first };
    drawWreck(&easel, level.plan.land, &level.plan.goods[index], @floatFromInt(index));
    easel.fill(first + GOOD_VERTICES);
    return .{ .first = first, .vertices = easel.vertices[first..][0..GOOD_VERTICES] };
}

/// Splinters lying every which way, low enough to see that it is lost.
fn drawWreck(easel: *Easel, land: plans.Land, good: *const plans.Good, seed: f32) void {
    assert(@abs(good.x) < EAST);
    const paints: [2]Paint = switch (land) {
        .farm => switch (good.ware) {
            .crates => .{ .timber, .trim },
            .trough => .{ .timber, .leaf_light },
            .hives => .{ .trim, .barn },
            .pumpkins => .{ .gourd, .leaf_dark },
        },
        .marsh => switch (good.ware) {
            .crates => .{ .timber, .trim },
            .trough => .{ .barn, .timber },
            .hives => .{ .trunk, .gourd },
            .pumpkins => .{ .gourd, .roof },
        },
        // Nothing pale, which would be lost on the snow.
        .snow => switch (good.ware) {
            .crates => .{ .timber, .trunk },
            .trough => .{ .barn, .timber },
            .hives => .{ .trunk, .timber },
            .pumpkins => .{ .gourd, .trunk },
        },
    };
    for (0..14) |piece| {
        const f: f32 = @floatFromInt(piece);
        const out = 0.25 + 0.95 * @abs(@sin(f * 2.9 + seed));
        const around = f * 2.4 + seed;
        const from = v(good.x + out * @cos(around), good.y + out * @sin(around), 0.035);
        const lean = f * 1.7 + seed * 3;
        const long = 0.28 + 0.2 * @abs(@sin(f * 1.3));
        const to = from.add(v(long * @cos(lean), long * @sin(lean), 0.07 * @abs(@sin(f * 3.7))));
        easel.beam(from, to, .{ 0.035, 0.09 }, paints[piece % 2]);
    }
}

/// Room for one good in the mesh, whole or wrecked.
const GOOD_VERTICES: u32 = 1_200;

/// Each kind has its own outline, so that the hunter can tell from the stand
/// what is under attack.
fn drawGood(easel: *Easel, good: *const plans.Good) void {
    assert(@abs(good.x) < EAST);
    const at = v(good.x, good.y, 0);
    switch (good.ware) {
        .crates => {
            for ([_][3]f32{ .{ -0.4, 0, 0 }, .{ 0.4, 0.03, 0 }, .{ -0.05, 0, 0.62 } }) |place| {
                const low = at.add(v(place[0], place[1], place[2]));
                block(easel, low, .{ 0.34, 0.34 }, 0.6, .timber);
                // Pale battens, or three crates look like one lump.
                block(easel, low.add(v(0, 0, 0.05)), .{ 0.37, 0.37 }, 0.09, .trim);
                block(easel, low.add(v(0, 0, 0.46)), .{ 0.37, 0.37 }, 0.09, .trim);
            }
        },
        .trough => {
            for ([_]f32{ -0.7, 0.7 }) |x| block(easel, at.add(v(x, 0, 0)), .{ 0.08, 0.36 }, 0.3, .trunk);
            for ([_]f32{ -0.33, 0.33 }) |y| block(easel, at.add(v(0, y, 0.25)), .{ 0.98, 0.05 }, 0.4, .timber);
            for ([_]f32{ -0.94, 0.94 }) |x| block(easel, at.add(v(x, 0, 0.25)), .{ 0.05, 0.3 }, 0.4, .timber);
            block(easel, at.add(v(0, 0, 0.25)), .{ 0.92, 0.3 }, 0.24, .leaf_light);
        },
        .hives => for ([_]f32{ -0.65, 0, 0.65 }) |x| {
            block(easel, at.add(v(x, 0, 0)), .{ 0.2, 0.2 }, 0.2, .trunk);
            block(easel, at.add(v(x, 0, 0.2)), .{ 0.26, 0.28 }, 0.66, .trim);
            block(easel, at.add(v(x, 0, 0.86)), .{ 0.31, 0.33 }, 0.1, .barn);
        },
        .pumpkins => for ([_][3]f32{ .{ -0.45, -0.2, 0.3 }, .{ 0.4, -0.15, 0.34 }, .{ 0, 0.3, 0.27 }, .{ -0.02, -0.38, 0.2 } }) |gourd| {
            drawCrown(easel, at.add(v(gourd[0], gourd[1], gourd[2] * 0.8)), gourd[2], gourd[2] * 0.8, gourd[0] * 9, .gourd);
            block(easel, at.add(v(gourd[0], gourd[1], gourd[2] * 1.5)), .{ 0.035, 0.035 }, 0.14, .leaf_dark);
        },
    }
}

/// The same for the fishing camp, each within the same box as on the farm:
/// crates of catch, a boat, a rack of fish and barrels.
fn drawGear(easel: *Easel, good: *const plans.Good) void {
    assert(@abs(good.x) < EAST);
    const at = v(good.x, good.y, 0);
    switch (good.ware) {
        .crates => drawGood(easel, good),
        .trough => drawBoat(easel, at),
        .hives => {
            for ([_]f32{ -0.9, 0, 0.9 }) |x| block(easel, at.add(v(x, 0, 0)), .{ 0.05, 0.05 }, 1.0, .trunk);
            easel.beam(at.add(v(-0.98, 0, 0.95)), at.add(v(0.98, 0, 0.95)), .{ 0.04, 0.04 }, .trunk);
            // Fish hung up to dry.
            for (0..8) |index| {
                const x = -0.77 + 0.22 * @as(f32, @floatFromInt(index));
                block(easel, at.add(v(x, 0, 0.4)), .{ 0.06, 0.03 }, 0.46, if (index % 2 == 0) .trim else .gourd);
            }
            block(easel, at, .{ 0.8, 0.3 }, 0.22, .timber);
        },
        .pumpkins => for ([_][2]f32{ .{ -0.45, -0.2 }, .{ 0.42, -0.15 }, .{ 0, 0.3 } }) |place| {
            const foot = at.add(v(place[0], place[1], 0));
            easel.stack(foot, 8, &.{ .{ .z = 0, .radius = 0.22 }, .{ .z = 0.3, .radius = 0.28 }, .{ .z = 0.6, .radius = 0.22 } }, .gourd);
            for ([_]f32{ 0.12, 0.44 }) |z| easel.stack(foot, 8, &.{ .{ .z = z, .radius = 0.275 }, .{ .z = z + 0.05, .radius = 0.28 } }, .roof);
        },
    }
}

/// A rowing boat with its bow to the east. Its sides show inside and out.
fn drawBoat(easel: *Easel, at: Vec3) void {
    assert(@abs(at.x()) < EAST);
    assert(at.z() == 0);
    const rim = [_][2]f32{ .{ -0.94, -0.26 }, .{ -0.1, -0.37 }, .{ 0.55, -0.27 }, .{ 0.97, 0 }, .{ 0.55, 0.27 }, .{ -0.1, 0.37 }, .{ -0.94, 0.26 } };
    const floor = at.add(v(0, 0, 0.16));
    for (rim, 0..) |here, index| {
        const next = rim[(index + 1) % rim.len];
        const top = [2]Vec3{ at.add(v(here[0], here[1], 0.58)), at.add(v(next[0], next[1], 0.58)) };
        const keel = [2]Vec3{ at.add(v(0.78 * here[0], 0.6 * here[1], 0)), at.add(v(0.78 * next[0], 0.6 * next[1], 0)) };
        const middle = at.add(v(0, 0, 0.3));
        easel.quad(middle, .{ keel[0], keel[1], top[1], top[0] }, .barn);
        // The same again from inside, so it faces away from a point far outside.
        const outside = middle.add(top[0].lerp(top[1], 0.5).sub(middle).scale(20));
        easel.quad(outside, .{ keel[0], keel[1], top[1], top[0] }, .timber);
        easel.facet(at, .{ floor, floor.add(v(0.8 * here[0], 0.7 * here[1], 0)), floor.add(v(0.8 * next[0], 0.7 * next[1], 0)) }, .trunk);
        easel.beam(top[0], top[1], .{ 0.03, 0.03 }, .trim);
    }
    for ([_]f32{ -0.5, 0.15 }) |x| block(easel, at.add(v(x, 0, 0.4)), .{ 0.09, 0.23 }, 0.05, .trim);
}

/// What makes the round solid of a bale a stump: a pale cut and some roots.
fn drawStump(easel: *Easel, at: Vec3) void {
    assert(@abs(at.x()) < EAST);
    assert(at.z() == 0);
    easel.stack(at, 9, &.{ .{ .z = BALE_HIGH, .radius = 0.64, .lump = 0.05 }, .{ .z = BALE_HIGH + 0.03, .radius = 0.62, .lump = 0.05 } }, .trim);
    for (0..6) |index| {
        const angle = std.math.tau * @as(f32, @floatFromInt(index)) / 6 + at.x();
        const out = v(@cos(angle), @sin(angle), 0);
        easel.beam(at.add(out.scale(0.72)).add(v(0, 0, 0.42)), at.add(out.scale(1.15)), .{ 0.09, 0.1 }, .hay);
    }
}

/// The same for the logging camp: crates of supplies, a sled of firewood, a
/// woodpile and a tent.
fn drawSupplies(easel: *Easel, good: *const plans.Good) void {
    assert(@abs(good.x) < EAST);
    const at = v(good.x, good.y, 0);
    switch (good.ware) {
        .crates => drawGood(easel, good),
        .trough => {
            for ([_]f32{ -0.28, 0.28 }) |y| {
                easel.beam(at.add(v(-0.95, y, 0.05)), at.add(v(0.7, y, 0.05)), .{ 0.04, 0.04 }, .barn);
                easel.beam(at.add(v(0.68, y, 0.05)), at.add(v(0.96, y, 0.36)), .{ 0.04, 0.04 }, .barn);
                for ([_]f32{ -0.7, 0.4 }) |x| block(easel, at.add(v(x, y, 0.05)), .{ 0.04, 0.04 }, 0.17, .barn);
            }
            block(easel, at.add(v(-0.12, 0, 0.2)), .{ 0.8, 0.36 }, 0.05, .timber);
            for ([_][2]f32{ .{ -0.2, 0.36 }, .{ 0.06, 0.36 }, .{ -0.07, 0.54 } }) |place| {
                drawLog(easel, at.add(v(-0.8, place[0], place[1])), at.add(v(0.5, place[0], place[1])), 0.12);
            }
        },
        .hives => for (0..3) |row| for (0..5 - row) |index| {
            const up: f32 = @floatFromInt(row);
            const x = (@as(f32, @floatFromInt(index)) - 0.5 * (4 - up)) * 0.34;
            const z = 0.17 + 0.295 * up;
            drawLog(easel, at.add(v(x, -0.33, z)), at.add(v(x, 0.33, z)), 0.17);
        },
        .pumpkins => {
            const middle = at.add(v(0, 0, 0.2));
            const ridge = [2]Vec3{ at.add(v(0, -0.6, 0.62)), at.add(v(0, 0.6, 0.62)) };
            for ([_]f32{ -0.78, 0.78 }) |x| easel.quad(middle, .{ at.add(v(x, -0.6, 0)), at.add(v(x, 0.6, 0)), ridge[1], ridge[0] }, .gourd);
            for ([_]f32{ -0.58, 0.58 }, ridge) |y, top| easel.facet(middle, .{ at.add(v(-0.75, y, 0)), at.add(v(0.75, y, 0)), top }, .gourd);
            // Open toward the stand.
            easel.facet(middle, .{ at.add(v(-0.34, -0.61, 0)), at.add(v(0.34, -0.61, 0)), at.add(v(0, -0.61, 0.5)) }, .trunk);
            easel.beam(at.add(v(0, -0.62, 0)), at.add(v(0, -0.62, 0.64)), .{ 0.02, 0.02 }, .timber);
        },
    }
}

/// A log lying down, with pale cuts.
fn drawLog(easel: *Easel, from: Vec3, to: Vec3, radius: f32) void {
    assert(radius > 0);
    const sides = 6;
    const along = to.sub(from).normalize();
    const level = Vec3.z_axis.cross(along).normalize();
    const middle = from.lerp(to, 0.5);
    for (0..sides) |side| {
        var ring: [2]Vec3 = undefined;
        for (&ring, [_]usize{ side, side + 1 }) |*point, step| {
            const angle = std.math.tau * @as(f32, @floatFromInt(step)) / sides;
            point.* = level.scale(radius * @cos(angle)).add(v(0, 0, radius * @sin(angle)));
        }
        easel.quad(middle, .{ from.add(ring[0]), from.add(ring[1]), to.add(ring[1]), to.add(ring[0]) }, .trunk);
        for ([_]Vec3{ from, to }) |end| easel.facet(middle, .{ end, end.add(ring[0]), end.add(ring[1]) }, .timber);
    }
}

/// What makes the round solid of a bale a boulder. Its corners stand out less
/// than a hand's width past what stops a shot. `field.metal` puts snow on top.
fn drawBoulder(easel: *Easel, at: Vec3) void {
    assert(@abs(at.x()) < EAST);
    assert(at.z() == 0);
    const seed = at.x() + at.y();
    easel.stack(at, 7, &.{
        .{ .z = 0, .radius = 0.96, .turn = seed, .lump = 0.04, .seed = seed },
        .{ .z = 0.55, .radius = 0.95, .turn = seed + 0.2, .lump = 0.05, .seed = seed + 2 },
        .{ .z = BALE_HIGH - 0.12, .radius = 0.91, .turn = seed + 0.4, .lump = 0.02, .seed = seed },
        .{ .z = BALE_HIGH + 0.14, .radius = 0.5, .turn = seed + 0.5, .lump = 0.1, .seed = seed + 1 },
    }, .hay);
}

/// One of the few trees inside the hedge.
fn drawTree(easel: *Easel, land: plans.Land, at: Vec3, seed: f32) void {
    assert(@abs(at.x()) < EAST);
    assert(at.z() == 0);
    if (land == .marsh) {
        drawCypress(easel, at, .{ .low = BRANCHES_Z, .high = 15 + 2.5 * @sin(seed * 2.1), .radius = 3.6, .seed = seed, .paint = .leaf_light });
    } else {
        drawFir(easel, at, .{ .low = BRANCHES_Z, .high = 17 + 2.5 * @sin(seed * 2.1), .radius = 4.3 + 0.5 * @sin(seed * 1.3), .seed = seed, .paint = .leaf_light, .snowy = land == .snow });
    }
}

/// A cypress behind the hedge, where nobody sees its limbs. There are over a
/// hundred, so each has about as many triangles as one of the farm's firs.
fn drawFarCypress(easel: *Easel, at: Vec3, tree: Fir) void {
    assert(tree.high > tree.low);
    assert(tree.radius > 0);
    easel.stack(at, 5, &.{ .{ .z = 0, .radius = 0.2 * tree.radius }, .{ .z = tree.high, .radius = 0.05 * tree.radius } }, .trunk);
    for (0..3) |index| {
        const f: f32 = @floatFromInt(index);
        const angle = f * 2.4 + tree.seed;
        const aside = 0.35 * tree.radius * (1 - 0.4 * f);
        const wide = tree.radius * (0.95 - 0.2 * f);
        const z = tree.low + (tree.high - tree.low) * (0.4 + 0.28 * f);
        drawLeaves(easel, at.add(v(aside * @cos(angle), aside * @sin(angle), z)), wide, 0.3 * wide, angle, tree.paint);
    }
}

/// A swamp cypress: a foot that spreads, bare limbs, and flat crowns with moss
/// hanging from them. Nothing but its trunk is lower than `low`.
fn drawCypress(easel: *Easel, at: Vec3, tree: Fir) void {
    assert(tree.high > tree.low);
    assert(tree.radius > 0);
    const thick = 0.14 * tree.radius;
    easel.stack(at, 7, &.{ .{ .z = 0, .radius = 1.7 * thick, .turn = tree.seed, .lump = 0.25, .seed = tree.seed }, .{ .z = 1.1, .radius = thick, .turn = tree.seed }, .{ .z = tree.high, .radius = 0.3 * thick, .turn = tree.seed } }, .trunk);
    const tall = tree.high - tree.low;
    for (0..5) |index| {
        const f: f32 = @floatFromInt(index);
        const angle = f * 2.4 + tree.seed;
        const z = tree.low + tall * (0.36 + 0.14 * f);
        const reach = tree.radius * (0.62 - 0.1 * f);
        const tip = at.add(v(reach * @cos(angle), reach * @sin(angle), z + 0.5));
        easel.beam(at.add(v(0, 0, z - 0.5)), tip, .{ 0.09, 0.09 }, .trunk);
        const wide = tree.radius * (0.62 - 0.06 * f);
        drawCrown(easel, tip.add(v(0, 0, 0.3)), wide, 0.16 * wide + 0.35, f + tree.seed, if (index % 2 == 0) tree.paint else .leaf_dark);
        for ([_]f32{ -0.5, 0.45 }) |aside| {
            const hang = tip.add(v(aside * wide, 0.3 * aside * wide, 0.1));
            easel.beam(hang, hang.sub(v(0, 0, 0.12 * tall)), .{ 0.03, 0.1 }, .leaf_light);
        }
    }
}

/// On stilts, with a jetty: the marsh's landmark in the east.
fn drawBoathouse(easel: *Easel, at: Vec3) void {
    const floor = 1.6;
    for ([_]f32{ -5, 0, 5 }) |x| for ([_]f32{ -4, 4 }) |y| block(easel, at.add(v(x, y, 0)), .{ 0.2, 0.2 }, floor, .trunk);
    block(easel, at.add(v(0, 0, floor)), .{ 7, 5.4 }, 0.3, .timber);
    block(easel, at.add(v(0, 0.6, floor + 0.3)), .{ 5.2, 3.8 }, 3.6, .barn);
    const low = floor + 3.8;
    const high = low + 3;
    const middle = at.add(v(0, 0.6, low));
    for ([_]f32{ -1, 1 }) |side| {
        easel.quad(middle.sub(v(0, 0, 2)), .{ at.add(v(-6, 0.6 + side * 5, low)), at.add(v(6, 0.6 + side * 5, low)), at.add(v(6, 0.6, high)), at.add(v(-6, 0.6, high)) }, .roof);
        easel.facet(middle, .{ at.add(v(side * 5.2, -3.6, low)), at.add(v(side * 5.2, 4.8, low)), at.add(v(side * 5.2, 0.6, high - 0.2)) }, .barn);
    }
    for ([_]f32{ -3, 0, 3 }) |x| easel.beam(at.add(v(x - 0.6, -3.26, floor + 2.2)), at.add(v(x + 0.6, -3.26, floor + 2.2)), .{ 0.6, 0.06 }, .trim);
}

/// A water tank on legs, as tall as the farm's wind pump: the one in the west.
fn drawTank(easel: *Easel, at: Vec3) void {
    const top = 8;
    for ([_][2]f32{ .{ -1, -1 }, .{ 1, -1 }, .{ 1, 1 }, .{ -1, 1 } }) |side| {
        easel.beam(at.add(v(side[0] * 1.9, side[1] * 1.9, 0)), at.add(v(side[0] * 1.3, side[1] * 1.3, top)), .{ 0.13, 0.13 }, .trunk);
    }
    for ([_]f32{ -1, 1 }) |side| easel.beam(at.add(v(-1.7 * side, -1.7, 1)), at.add(v(1.3 * side, -1.3, top)), .{ 0.07, 0.07 }, .trunk);
    easel.stack(at, 10, &.{ .{ .z = top, .radius = 2.1 }, .{ .z = top + 3, .radius = 2.1 } }, .gourd);
    easel.stack(at, 10, &.{ .{ .z = top + 3, .radius = 2.4 }, .{ .z = top + 4.3, .radius = 0.05 } }, .roof);
}

/// All roof, down to the ground: the logging camp's landmark in the east.
fn drawCabin(easel: *Easel, at: Vec3) void {
    const wide = 7.5;
    const deep = 5;
    const high = 10.5;
    const middle = at.add(v(0, 0, 3));
    for ([_]f32{ -1, 1 }) |side| {
        easel.quad(middle, .{ at.add(v(side * wide, -deep - 0.8, 0)), at.add(v(side * wide, deep, 0)), at.add(v(0, deep, high)), at.add(v(0, -deep - 0.8, high)) }, .roof);
        easel.facet(middle, .{ at.add(v(-wide, side * deep, 0)), at.add(v(wide, side * deep, 0)), at.add(v(0, side * deep, high)) }, .barn);
        easel.beam(at.add(v(side * wide, -deep - 0.8, 0)), at.add(v(0, -deep - 0.8, high)), .{ 0.16, 0.12 }, .trunk);
    }
    const front = -deep - 0.08;
    block(easel, at.add(v(0, front, 0)), .{ 0.9, 0.06 }, 2.7, .trunk);
    for ([_]f32{ -3, 3 }) |x| block(easel, at.add(v(x, front, 1.3)), .{ 0.8, 0.06 }, 1.3, .gourd);
    block(easel, at.add(v(0, front, 4.6)), .{ 1.1, 0.06 }, 1.7, .gourd);
    block(easel, at.add(v(3.4, 1.5, 3)), .{ 0.7, 0.7 }, 7.2, .hay);
}

/// A fire lookout on legs: the one in the west.
fn drawLookout(easel: *Easel, at: Vec3) void {
    const top = 8.5;
    const corners = [_][2]f32{ .{ -1, -1 }, .{ 1, -1 }, .{ 1, 1 }, .{ -1, 1 } };
    for (corners, 0..) |side, index| {
        const next = corners[(index + 1) % corners.len];
        easel.beam(at.add(v(side[0] * 2.2, side[1] * 2.2, 0)), at.add(v(side[0] * 1.5, side[1] * 1.5, top)), .{ 0.14, 0.14 }, .trunk);
        easel.beam(at.add(v(side[0] * 2.1, side[1] * 2.1, 1.2)), at.add(v(next[0] * 1.55, next[1] * 1.55, top - 0.6)), .{ 0.07, 0.07 }, .trunk);
    }
    block(easel, at.add(v(0, 0, top)), .{ 2.7, 2.7 }, 0.25, .timber);
    block(easel, at.add(v(0, 0, top + 0.25)), .{ 1.9, 1.9 }, 1, .barn);
    block(easel, at.add(v(0, 0, top + 1.25)), .{ 1.8, 1.8 }, 1, .gourd);
    for (corners) |side| block(easel, at.add(v(side[0] * 1.8, side[1] * 1.8, top + 1.25)), .{ 0.12, 0.12 }, 1, .trunk);
    easel.stack(at, 4, &.{ .{ .z = top + 2.25, .radius = 3.7, .turn = std.math.pi / 4.0 }, .{ .z = top + 4, .radius = 0.05, .turn = std.math.pi / 4.0 } }, .roof);
}

/// An upright box on `foot`, `half` as wide and deep.
fn block(easel: *Easel, foot: Vec3, half: [2]f32, high: f32, paint: Paint) void {
    assert(high > 0);
    assert(half[0] > 0);
    easel.beam(foot, foot.add(v(0, 0, high)), half, paint);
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
        // A level has none.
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

/// A heap of small rounds of leaves, light on dark, all within its radius. One
/// large round would look like a rock.
fn drawShrub(easel: *Easel, shrub: *const plans.Shrub, seed: f32) void {
    assert(shrub.radius > 0);
    assert(@abs(shrub.x) < EAST);
    const r = shrub.radius;
    const at = v(shrub.x, shrub.y, 0);
    drawLeaves(easel, at.add(v(0, 0, 0.62 * r)), 0.52 * r, 0.58 * r, seed, .leaf_light);
    for (0..6) |index| {
        const f: f32 = @floatFromInt(index);
        const around = std.math.tau * f / 6 + seed * 2.4;
        const uneven = @sin(f * 2.3 + seed);
        const size = (0.36 + 0.07 * uneven) * r;
        const middle = v(0.55 * r * @cos(around), 0.55 * r * @sin(around), (0.38 + 0.16 * uneven) * r);
        drawLeaves(easel, at.add(middle), size, size * 1.15, f * 1.7 + seed, if (index % 2 == 0) .leaf_dark else .leaf_light);
    }
}

/// Fewer sides than `drawCrown`, because there are hundreds of these.
fn drawLeaves(easel: *Easel, at: Vec3, radius: f32, high: f32, seed: f32, paint: Paint) void {
    assert(radius > 0);
    assert(high > 0);
    easel.stack(at, 6, &.{
        .{ .z = -0.9 * high, .radius = 0.6 * radius, .turn = seed },
        .{ .z = -0.1 * high, .radius = radius, .turn = seed + 0.3, .lump = 0.15, .seed = seed },
        .{ .z = 0.6 * high, .radius = 0.66 * radius, .turn = seed + 0.7, .lump = 0.15, .seed = seed + 2 },
        .{ .z = high, .radius = 0.05 * radius, .turn = seed },
    }, paint);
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
fn drawWoods(easel: *Easel, land: plans.Land) void {
    const snowy = land == .snow;
    var random = rng.init(0x40_6F1E1D);
    for (0..WOODS) |index| {
        const angle = 2 * std.math.pi * @as(f32, @floatFromInt(index)) / @as(f32, WOODS) + rng.next_range_f32(&random, -0.03, 0.03);
        const out = rng.next_range_f32(&random, 0, 14);
        const at = v((58 + out) * @cos(angle) * 1.08, 30 + (52 + out) * @sin(angle) * 1.08, 0);
        const size = rng.next_range_f32(&random, 1.15, 1.9);
        const seed = rng.next_range_f32(&random, 0, 9);
        const paint: Paint = if (rng.next_f32(&random) < 0.5) .leaf_dark else .leaf_light;
        const fir = rng.next_f32(&random) < 0.8;
        // The field's corners reach out past the ring.
        if (@abs(at.x()) < EAST + 3 and at.y() > SOUTH - 3 and at.y() < NORTH + 3) continue;
        // Leave the barn and the pump in the open.
        if (at.y() > 60 and (@abs(at.x() - 27) < 13 or @abs(at.x() + 20) < 5)) continue;
        if (land == .marsh and fir) {
            drawFarCypress(easel, at, .{ .low = 2.5 * size, .high = (8 + 3 * @abs(@sin(seed))) * size, .radius = 3 * size, .seed = seed, .paint = paint });
            continue;
        }
        easel.stack(at, 5, &.{ .{ .z = 0, .radius = 0.32 * size }, .{ .z = 2.8 * size, .radius = 0.22 * size } }, .trunk);
        if (!fir) {
            drawCrown(easel, at.add(v(0, 0, 4.6 * size)), 3 * size, 2.7 * size, seed, paint);
            continue;
        }
        drawFir(easel, at, .{ .low = 1.5 * size, .high = (9 + 4 * @abs(@sin(seed))) * size, .radius = 2.9 * size, .seed = seed, .paint = paint, .snowy = snowy, .tiers = if (snowy) 3 else 5 });
    }
}

const Fir = struct {
    low: f32,
    high: f32,
    radius: f32,
    seed: f32,
    paint: Paint,
    /// Snow takes as many triangles as the branches under it, so the many firs
    /// behind the hedge have fewer tiers with it.
    snowy: bool = false,
    tiers: u32 = 5,
};

/// The branches of a fir: tiers of jagged skirts, each one tucked into the one
/// above. The trunk is drawn apart from them, because some can be shot at.
fn drawFir(easel: *Easel, at: Vec3, fir: Fir) void {
    assert(fir.high > fir.low);
    assert(fir.radius > 0);
    const tiers: f32 = @floatFromInt(fir.tiers);
    const step = (fir.high - fir.low) / (tiers + 0.6);
    for (0..fir.tiers) |tier| {
        const f: f32 = @floatFromInt(tier);
        const wide = fir.radius * (1 - 0.82 * f / tiers);
        const foot = fir.low + step * f;
        const turn = fir.seed + 0.9 * f;
        const tip: f32 = if (tier + 1 == fir.tiers) 0.02 else 0.24 * wide;
        easel.stack(at, 8, &.{
            .{ .z = foot, .radius = wide, .turn = turn, .lump = 0.2, .seed = turn * 2.7 },
            .{ .z = foot + 1.45 * step, .radius = tip, .turn = turn + 0.2 },
        }, fir.paint);
        if (!fir.snowy) continue;
        // It lies on the branches and leaves their tips free.
        easel.stack(at, 8, &.{
            .{ .z = foot + 0.68 * step, .radius = 0.72 * wide, .turn = turn + 0.06, .lump = 0.2, .seed = turn * 2.7 },
            .{ .z = foot + 1.5 * step, .radius = 1.1 * tip, .turn = turn + 0.2 },
        }, .trim);
    }
}

const HILL_SIDES = 64;

/// Rings of low-poly hills, one behind the other, all nearer than the far
/// plane.
fn drawHills(easel: *Easel, land: plans.Land) void {
    // A marsh lies in flat country, and the snow in the mountains.
    const steep: f32 = switch (land) {
        .farm => 1,
        .marsh => 0.45,
        .snow => 1.3,
    };
    for ([_]f32{ 98, 116, 134 }, [_]f32{ 11, 22, 36 }, [_]Paint{ .hill_near, .hill_middle, .hill_far }, 0..) |radius, full, paint, number| {
        const high = full * steep;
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
fn sown(plan: *const plans.Plan, x: f32, y: f32) bool {
    if (@abs(x) > EAST - HEDGE_DEEP or y < SOUTH + HEDGE_DEEP or y > NORTH - HEDGE_DEEP) return false;
    for (&plan.lanes) |*lane| if (@abs(y - plans.laneY(lane, x)) < lane.half) return false;
    if (@abs(x - plans.trackX(y)) < TRACK_HALF) return false;
    if (@abs(x) < 4 and y < 3) return false;
    for (&plan.bales) |*bale| if (@abs(x - bale.x) < BALE_RADIUS and @abs(y - bale.y) < BALE_RADIUS) return false;
    // A stalk would stick out of a bush.
    for (&plan.shrubs) |*shrub| if (plans.distance(.{ .x = x, .y = y }, .{ .x = shrub.x, .y = shrub.y }) < 0.8 * shrub.radius) return false;
    const north = y - CLEARING.y;
    return x * x + north * north > CLEARING.radius * CLEARING.radius;
}

/// Fill `out` with the field's wheat and return how much there is.
pub fn plant(plan: *const plans.Plan, out: *[limits.MAX_CROP_TUFTS]Tuft) u32 {
    comptime assert(@sizeOf(Tuft) == 16);
    var random = rng.init(0x3EA7);
    // Reeds hide a little more than wheat does.
    const tall: f32 = if (plan.land == .marsh) 1.15 else 1;
    var count: u32 = 0;
    const columns: u32 = @intFromFloat(2 * EAST / TUFT_SPACING_M);
    const rows: u32 = @intFromFloat((NORTH - SOUTH) / TUFT_SPACING_M);
    for (0..rows) |row| for (0..columns) |column| {
        // A shaken grid leaves neither rows nor bald patches.
        const x = -EAST + (@as(f32, @floatFromInt(column)) + rng.next_f32(&random)) * TUFT_SPACING_M;
        const y = SOUTH + (@as(f32, @floatFromInt(row)) + rng.next_f32(&random)) * TUFT_SPACING_M;
        if (!sown(plan, x, y)) continue;
        if (count == out.len) @panic("MAX_CROP_TUFTS is too small for this field");
        out[count] = .{ .x = x, .y = y, .size = tall * rng.next_range_f32(&random, 0.80, 1.08), .turn = rng.next_range_f32(&random, 0, 2 * std.math.pi) };
        count += 1;
    };
    assert(count > 0);
    return count;
}

const testing = std.testing;

/// A level with the mesh and the tree that the game would play it on.
const Built = struct {
    level: Level,
    pool: bake.MapPool,
    tree: accel.Bvh,

    fn build(self: *Built, plan: *const plans.Plan) !void {
        self.level.initInPlace(plan);
        geom.buildTree(&self.tree, try bake.bake(&self.pool, &self.level.desc));
    }

    fn sees(self: *const Built, from: Vec3, to: Vec3, short: f32) bool {
        const way = to.sub(from);
        return !accel.traceRay(&self.tree, math.Ray.init(from, way.normalize()), way.length() - short).hit;
    }
};

test "hog field: on any field every spawn has room, goods are in sight and a band is not" {
    // Against the real collision mesh: hogs must start in the open, the
    // hunter must be able to guard what the herd wrecks, and a hog behind
    // either row has to be hidden from the stand. On a trail he has to have room
    // in front of both gates instead, and may not start below the ground.
    const built = try testing.allocator.create(Built);
    defer testing.allocator.destroy(built);
    const eye = v(0, -0.6, DECK + 1.6);
    for (0..60) |seed| {
        const plan = if (seed == 0) plans.harvest() else plans.forSite(@fromBackingInt(@intCast(seed % 3)), @fromBackingInt(@intCast(seed / 3 % 4)), seed);
        try built.build(&plan);
        for (built.level.spawns[1..]) |spawn| {
            for ([_]Vec3{ Vec3.x_axis, Vec3.y_axis, Vec3.x_axis.neg(), Vec3.y_axis.neg() }) |way| {
                try testing.expect(built.sees(spawn, spawn.add(way.scale(1.5)), 0));
            }
            try testing.expect(!built.sees(spawn, spawn.sub(v(0, 0, 1.1)), 0));
        }
        if (plan.site != .stand) {
            for ([_]Vec3{ START, v(GATE.x, GATE.y - 1, 1) }) |place| {
                for ([_]f32{ -2, 2 }) |aside| try testing.expect(built.sees(place, place.add(v(aside, 0, 0)), 0));
                try testing.expect(!built.sees(place, place.sub(v(0, 0, 1.1)), 0));
            }
            continue;
        }
        for (&plan.goods) |good| {
            const top = v(good.x, good.y, shapeOf(good.ware).z() + 0.05);
            try testing.expect(built.sees(eye, top, 0));
        }
        for (&plan.bales) |bale| if (bale.row != null) {
            const away = v(bale.x, bale.y + 0.6, 0).normalize();
            const hog = v(bale.x, bale.y, 0).add(away.scale(2));
            // Its middle and its ears.
            for ([_]f32{ 0.5, 0.85 }) |height| try testing.expect(!built.sees(eye, v(hog.x(), hog.y(), height), 0));
        };
    }
}

test "hog field: a wreck lets shots and hogs through, and leaves the rest standing" {
    const built = try testing.allocator.create(Built);
    defer testing.allocator.destroy(built);
    const ambient = try testing.allocator.create(occlusion.AoPool);
    defer testing.allocator.destroy(ambient);
    const plan = plans.fromSeed(.marsh, 12);
    try built.build(&plan);
    _ = finish(&built.level, &built.pool, ambient);
    // Level through the middle of each, from one side to the other.
    var broken: [plans.GOODS]bool = @splat(false);
    for ([_]u32{ 7, 0, 3 }) |index| {
        clear(&built.pool, &built.tree, index);
        const patch = wreck(&built.level, &built.pool, index);
        try testing.expect(patch.first + patch.vertices.len <= FIELD_VERTICES);
        broken[index] = true;
        for (&plan.goods, broken) |*good, gone| {
            const at = v(good.x, good.y, 0.4);
            try testing.expectEqual(gone, built.sees(at.sub(v(0, 1.2, 0)), at.add(v(0, 1.2, 0)), 0));
        }
    }
}

test "hog field: wheat fits its cap and keeps out of the lanes on any field" {
    const tufts = try testing.allocator.create([limits.MAX_CROP_TUFTS]Tuft);
    defer testing.allocator.destroy(tufts);
    for (0..40) |seed| {
        const plan = if (seed == 0) plans.harvest() else plans.fromSeed(@fromBackingInt(@intCast(seed % 3)), seed);
        const count = plant(&plan, tufts);
        // Fewer would leave the ground showing.
        try testing.expect(count > 28_000);
        for (tufts[0..count]) |tuft| for (&plan.lanes) |*lane| {
            try testing.expect(@abs(tuft.y - plans.laneY(lane, tuft.x)) >= lane.half);
        };
    }
}

test "hog field: every field draws into the room of the first, and its lanes reach the shader" {
    // A new level is copied over the old one's buffers, so the counts have
    // to be the same whatever the plan.
    const built = try testing.allocator.create(Built);
    defer testing.allocator.destroy(built);
    const ambient = try testing.allocator.create(occlusion.AoPool);
    defer testing.allocator.destroy(ambient);
    for (0..20) |seed| {
        const plan = if (seed == 0) plans.harvest() else plans.fromSeed(@fromBackingInt(@intCast(seed % 3)), seed);
        try built.build(&plan);
        const surface = finish(&built.level, &built.pool, ambient);
        try testing.expectEqual(FIELD_VERTICES, surface.vertices.len);
        try testing.expectEqual(FIELD_VERTICES, surface.indices.len);
        try testing.expectEqual(FIELD_VERTICES, surface.light.len);
        try testing.expectEqual(plan.lanes[2].y, surface.light[6]);
        try testing.expectEqual(plan.lanes[0].turn, surface.light[2]);
    }
}
