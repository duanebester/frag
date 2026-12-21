//! Skyline: a raised north crossing over an open underpass, with a
//! screened service route south. Only the roof participates in simulation.
const std = @import("std");
const assert = std.debug.assert;
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const accel = @import("../core/bvh.zig");
const bake = @import("../geom/bake.zig");
const geom = @import("../geom/comptime.zig");
const occlusion = @import("../geom/ao.zig");
const Vec3 = math.Vec3;
const v = Vec3.init;
const Brush = bake.BrushDesc;
const width = 60;
const depth = 40;
const deck = 3.6;
const columns = width * limits.SKYLINE_SAMPLES_PER_M;
const rows = depth * limits.SKYLINE_SAMPLES_PER_M;

pub const desc = bake.MapDesc{
    .brushes = &brushes,
    .spawns = &.{ v(-25, -8.5, 1), v(25, -8.5, 1), v(-25, 10.5, 1), v(25, 10.5, 1) },
    .spawn_yaws = &.{ 0.53, std.math.pi - 0.53, -0.65, std.math.pi + 0.65 },
    .sun_dir = v(0.48, -0.64, -0.6),
    .zones = &.{
        .{ .name = "west", .bounds_min = v(-30, -20, 0), .bounds_max = v(-17, 20, 6) },
        .{ .name = "east", .bounds_min = v(17, -20, 0), .bounds_max = v(30, 20, 6) },
        .{ .name = "bridge", .bounds_min = v(-15, 5, deck), .bounds_max = v(15, 10, 7) },
        .{ .name = "underpass", .bounds_min = v(-10, 5, 0), .bounds_max = v(10, 10, 3) },
        .{ .name = "service", .bounds_min = v(-17, -20, 0), .bounds_max = v(17, -8, 4) },
    },
};

const brushes = [_]Brush{
    // The first box supplies collision for the denser, sunlit roof grid.
    box(v(-30, -20, -0.5), v(30, 20, 0), .plain),
    box(v(-30, -20, 0), v(30, -19.5, 1.8), .plain),
    // The north parapet must clear a jump from the 1.2 m cover.
    box(v(-30, 19.5, 0), v(30, 20, 3), .plain),
    box(v(-15, 5, 3.05), v(15, 10, deck), .plain),
    box(v(-15, 9.6, deck), v(15, 10, 4.4), .plain),
    box(v(-5, 5, deck), v(5, 5.32, 4.25), .runner),
    box(v(-4, -15, 0), v(4, -12, 2.6), .plain),
    box(v(-4.4, -15.4, 2.6), v(4.4, -11.6, 2.85), .plain),
    .{ .cylinder = .{ .center = v(0, -2, 0), .radius = 2.25, .height = 3.2, .segments = 40, .material = .plain } },
    .{ .cylinder = .{ .center = v(0, -2, 3.2), .radius = 2.45, .height = 0.24, .segments = 40, .material = .runner } },
} ++ half(-1) ++ half(1);

fn box(minimum: Vec3, maximum: Vec3, material: bake.Material) Brush {
    assert(minimum.x() < maximum.x());
    assert(minimum.y() < maximum.y());
    return .{ .box = .{ .min = minimum, .max = maximum, .material = material } };
}

// Mirror the entire approach, including the height and spacing of cover.
fn half(comptime side: f32) [19]Brush {
    assert(@abs(side) == 1);
    assert(deck < 5);
    const team: bake.Material = if (side < 0) .west else .east;
    const edge = 29.75 * side;
    const ramp = 12.5 * side;
    const gate = 21 * side;
    const mast = 8 * side;
    return .{
        box(v(edge - 0.25, -19.5, 0), v(edge + 0.25, 19.5, 1.8), .plain),
        box(v(gate - 0.6, -14, 0), v(gate + 0.6, -8, 2.7), team),
        box(v(gate - 0.6, 9, 0), v(gate + 0.6, 14, 2.7), team),
        box(v(gate - 1.8, 0, 0), v(gate + 1.8, 4, 5.6), .plain),
        box(v(gate - 2.4, -0.6, 5.6), v(gate + 2.4, 4.6, 6), .plain),
        box(v(gate - 1.25, 0.6, 6), v(gate + 1.25, 3.4, 7.5), team),
        .{ .wedge = .{ .min = v(ramp - 2.5, -5, 0), .max = v(ramp + 2.5, 5, deck), .rising_axis = .y, .material = .runner } },
        box(v(ramp - 2.5, 5, 0), v(ramp + 2.5, 10, 3.05), .plain),
        // Tall paired fins frame the bridge without closing the underpass.
        box(v(mast - 0.6, 5.35, 0), v(mast + 0.6, 6.1, 3.05), .plain),
        box(v(mast - 0.6, 8.9, 0), v(mast + 0.6, 9.6, 3.05), .plain),
        box(v(mast - 0.6, 5.35, deck), v(mast + 0.6, 6.1, 9), .plain),
        box(v(mast - 0.6, 8.9, deck), v(mast + 0.6, 9.6, 9), .plain),
        box(v(mast - 0.6, 4.5, 9), v(mast + 0.6, 10.5, 9.5), .plain),
        box(v(mast - 0.6, 5.3, 5), v(mast + 0.6, 5.35, 8.6), team),
        box(v(mast - 1.25, -5, 0), v(mast + 1.25, -3, 1.05), team),
        box(v(ramp - 1.4, -13, 0), v(ramp + 1.4, -10, 2.2), .plain),
        box(v(ramp - 1.8, -13.4, 2.2), v(ramp + 1.8, -9.6, 2.65), .plain),
        box(v(ramp - 2, 14, 0), v(ramp + 2, 16, 1.2), team),
        // Keep the vents above jump reach from the bridge rail.
        .{ .cylinder = .{ .center = v(4.5 * side, 14, 0), .radius = 1.35, .height = 6.2, .segments = 24, .material = .plain } },
    };
}

// The collision slices never grow. Append visual detail in unused storage
// after the BVH bake, then upload just one indexed batch. The 301×201
// floor costs 60,501 sun rays at startup instead of a shadow pass per frame.
pub const Surface = struct {
    vertices: []const geom.Vertex,
    indices: []const u32,
    light: []const f32,
};

pub fn finish(pool: *bake.MapPool, tree: *const accel.Bvh, ambient: *occlusion.AoPool) Surface {
    assert(pool.map.vertices.len == ambient.count);
    assert(tree.tri_count * 3 == pool.map.indices.len);
    var batch = Batch{ .pool = pool, .ambient = ambient, .count = @intCast(pool.map.indices.len) };
    batch.roof(tree);
    batch.city();
    return .{
        .vertices = pool.vertices[0..ambient.count],
        .indices = pool.indices[36..batch.count],
        .light = ambient.slice(),
    };
}

const Batch = struct {
    pool: *bake.MapPool,
    ambient: *occlusion.AoPool,
    count: u32,

    fn roof(self: *Batch, tree: *const accel.Bvh) void {
        const base = self.ambient.count;
        if (base + (columns + 1) * (rows + 1) > limits.MAX_VERTICES_TOTAL) @panic("Skyline floor vertices");
        if (self.count + columns * rows * 6 > limits.MAX_INDICES_TOTAL) @panic("Skyline floor indices");
        const sunlight = desc.sun_dir.neg();
        assert(sunlight.z() > 0);
        assert(brushes[0].box.max.z() == 0);
        for (0..rows + 1) |row| {
            for (0..columns + 1) |column| {
                const x = @as(f32, @floatFromInt(column)) / limits.SKYLINE_SAMPLES_PER_M - width / 2;
                const y = @as(f32, @floatFromInt(row)) / limits.SKYLINE_SAMPLES_PER_M - depth / 2;
                const index = self.ambient.count;
                self.pool.vertices[index] = .{ .position = v(x, y, 0), .normal = .{ .v = .{ 0, 0, 1, 4 } } };
                const ray = math.Ray.init(v(x, y, 0.003), sunlight);
                self.ambient.ao_values[index] = if (accel.traceRay(tree, ray, 24).hit) 0 else 1;
                self.ambient.count += 1;
                if (row == rows or column == columns) continue;
                const next = index + columns + 1;
                self.pool.indices[self.count..][0..6].* = .{ index, index + 1, next + 1, index, next + 1, next };
                self.count += 6;
            }
        }
        // Filter the binary shadow once to hide stair steps on oblique edges.
        const light = self.ambient.ao_values[base..self.ambient.count];
        for (0..rows + 1) |row| soften(light[row * (columns + 1) ..], 1, columns + 1);
        for (0..columns + 1) |column| soften(light[column..], columns + 1, rows + 1);
    }

    fn soften(light: []f32, stride: u32, count: u32) void {
        assert(count > 2);
        assert((count - 1) * stride < light.len);
        var previous = light[0];
        for (1..count - 1) |step| {
            const index = step * stride;
            const center = light[index];
            light[index] = (previous + 2 * center + light[index + stride]) * 0.25;
            previous = center;
        }
    }

    fn city(self: *Batch) void {
        assert(limits.SKYLINE_TOWERS % 2 == 0);
        assert(self.count > 0);
        for (0..limits.SKYLINE_TOWERS) |index| {
            const number: u32 = @intCast(index);
            const angle = @as(f32, @floatFromInt(number)) * (2 * std.math.pi / @as(f32, @floatFromInt(limits.SKYLINE_TOWERS)));
            const distance: f32 = if (number % 2 == 0) 63 else 97;
            const x = distance * @cos(angle);
            const y = distance * @sin(angle);
            const height: f32 = @floatFromInt(6 + (number * 23 + number * number * 3) % 37);
            const half_width: f32 = @floatFromInt(3 + number % 4);
            self.block(v(x - half_width, y - 4, -22), v(x + half_width, y + 4, height), 5);
            self.block(v(x - half_width - 0.2, y - 4.2, height), v(x + half_width + 0.2, y + 4.2, height + 0.6), 6);
            self.block(v(x - 2, y - 2, height + 0.6), v(x + 2, y + 2, height + 2.8), 6);
            if (number % 5 == 0) self.block(v(x - 0.12, y - 0.12, height + 2.8), v(x + 0.12, y + 0.12, height + 10), 6);
        }
        // Inward winding keeps the sky visible from inside the cube.
        self.block(v(-1, -1, -1), v(1, 1, 1), 7);
    }

    fn block(self: *Batch, minimum: Vec3, maximum: Vec3, material: u8) void {
        const solid = geom.boxMesh(minimum, maximum);
        const base = self.ambient.count;
        assert(material >= 5);
        assert(material <= 7);
        if (base + 24 > limits.MAX_VERTICES_TOTAL or self.count + 36 > limits.MAX_INDICES_TOTAL) @panic("Skyline city capacity");
        for (solid.vertices) |vertex| {
            const index = self.ambient.count;
            self.pool.vertices[index] = vertex;
            self.pool.vertices[index].normal.v[3] = @floatFromInt(material);
            self.ambient.ao_values[index] = 1;
            self.ambient.count += 1;
        }
        for (solid.indices, 0..) |offset, index| {
            const local = if (material == 7) solid.indices[35 - index] else offset;
            self.pool.indices[self.count] = base + local;
            self.count += 1;
        }
    }
};

test "Skyline: the visual batch shades the roof without extending collision" {
    // Check the actual GPU indices, then compare a point shaded by the bridge
    // to an open patch and fire above the parapet toward a distant tower.
    const testing = std.testing;
    const pool = try testing.allocator.create(bake.MapPool);
    defer testing.allocator.destroy(pool);

    const tree = try testing.allocator.create(accel.Bvh);
    defer testing.allocator.destroy(tree);

    const ambient = try testing.allocator.create(occlusion.AoPool);
    defer testing.allocator.destroy(ambient);

    const map = try bake.bake(pool, &desc);
    accel.initInPlace(tree);
    accel.buildFromMesh(tree, map.vertices, map.indices);
    occlusion.initInPlace(ambient);
    occlusion.bakeFromMesh(ambient, tree, map.vertices);
    const surface = finish(pool, tree, ambient);
    try testing.expectEqual(map.indices.len, tree.tri_count * 3);
    try testing.expectEqual(surface.vertices.len, surface.light.len);
    for (surface.indices) |index| try testing.expect(index < surface.vertices.len);
    const center = map.vertices.len + rows / 2 * (columns + 1) + columns / 2;
    try testing.expectEqual(0, surface.light[center + 4 * limits.SKYLINE_SAMPLES_PER_M * (columns + 1)]);
    try testing.expectEqual(1, surface.light[center + 13 * limits.SKYLINE_SAMPLES_PER_M * (columns + 1)]);
    try testing.expect(!accel.traceRay(tree, math.Ray.init(v(28, 0, 4), v(1, 0, 0)), 100).hit);

    // Check the spawn sightlines and both levels of the crossing.
    for (desc.spawns, desc.spawn_yaws) |spawn, yaw| {
        const eye = v(spawn.x(), spawn.y(), 1.6);
        const hit = accel.traceRay(tree, math.Ray.init(eye, v(@cos(yaw), @sin(yaw), 0)), 10);
        try testing.expect(!hit.hit);
    }
    for ([_]f32{ 1.6, deck + 1.6 }) |height| {
        try testing.expect(!accel.traceRay(tree, math.Ray.init(v(-9, 7.5, height), v(1, 0, 0)), 18).hit);
    }
    const capsule = @import("../core/capsule.zig");
    const figure = @import("../geom/figure.zig");
    for ([_]f32{ -12.5, 12.5 }) |x| {
        var position = v(x, -6, 0.9);
        for (0..3 * limits.SIM_HZ) |_| {
            if (position.y() >= 7) break;
            const motion = v(0, 6.0 / 128.0, -18.0 / (128.0 * 128.0));
            position = capsule.moveAndSlide(position, motion, figure.PLAYER_HEIGHT, figure.PLAYER_RADIUS, tree).position;
        }
        try testing.expect(position.y() >= 7);
        try testing.expect(position.z() > deck + 0.8);
    }
}
