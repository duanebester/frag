//! A constant-section tunnel needs only a 2D field. March its profile once,
//! then extrude the contour so Metal and the collision BVH share every edge.
const std = @import("std");
const assert = std.debug.assert;
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const mesh = @import("../core/mesh.zig");
const geom = @import("../geom/comptime.zig");
const accel = @import("../core/bvh.zig");
const capsule = @import("../core/capsule.zig");
const v = math.Vec3.init;
const Vec3 = math.Vec3;
const cells = limits.FIELD_CELLS;
const spacing = 0.05;
const radius = 1.63;
const spring = 1.8;
const roof = 4.5;
const thickness = 1.5;
pub const eye = v(0.85, -6, 1.6);
pub const Mode = enum { manual, extracted, direct };
const Point = struct { x: f32, z: f32 };

pub const Scene = struct {
    vertices: [4 * limits.FIELD_MAX_QUADS]mesh.Vertex,
    indices: [6 * limits.FIELD_MAX_QUADS]u32,
    vertex_count: u32,
    index_count: u32,

    pub noinline fn build(self: *Scene, mode: Mode) void {
        assert(mode != .direct);
        assert(radius < @as(f32, @floatFromInt(cells)) * spacing);
        self.vertex_count = 0;
        self.index_count = 0;
        self.box(v(-10, -8, -0.4), v(10, 15, 0), 0);
        self.box(v(-5, 0, 0), v(-radius, thickness, roof), 0);
        self.box(v(radius, 0, 0), v(5, thickness, roof), 0);
        const left = v(-3.2 - radius, -1, 0);
        const right = v(-3.2 + radius, -1, 0);
        const back = v(0, 0.3, 0);
        const up = v(0, 0, 1.15);
        self.quad(&.{ left.add(back), left, left.add(up), left.add(back).add(up) }, 1);
        self.quad(&.{ right, right.add(back), right.add(back).add(up), right.add(up) }, 1);
        self.quad(&.{ right.add(back), left.add(back), left.add(back).add(up), right.add(back).add(up) }, 1);
        self.box(v(2.35, -2.6, 0), v(4.6, -1.6, 1.2), 3);
        self.box(v(-3, 6, 0), v(0, 7, 2.3), 2);
        self.box(v(-6, 11, 0), v(6, 12, 5.5), 0);
        if (mode == .manual) {
            // A conventional angular tessellation, independent of grid spacing.
            var previous = Point{ .x = radius, .z = 0 };
            for (1..33) |index| {
                const angle = @as(f32, @floatFromInt(index)) * (std.math.pi / 64.0);
                const next = Point{ .x = if (index == 32) 0 else radius * @cos(angle), .z = radius * @sin(angle) };
                self.span(previous, next);
                previous = next;
            }
        } else self.extract();
        assert(self.index_count % 3 == 0);
    }

    fn box(self: *Scene, minimum: Vec3, maximum: Vec3, material: u8) void {
        const solid = geom.boxMesh(minimum, maximum);
        assert(self.vertex_count + solid.vertices.len <= self.vertices.len);
        assert(self.index_count + solid.indices.len <= self.indices.len);
        const base = self.vertex_count;
        for (solid.vertices) |vertex| {
            self.vertices[self.vertex_count] = vertex;
            self.vertices[self.vertex_count].normal.v[3] = @floatFromInt(material);
            self.vertex_count += 1;
        }
        for (solid.indices) |index| {
            self.indices[self.index_count] = base + index;
            self.index_count += 1;
        }
    }

    fn quad(self: *Scene, corners: *const [4]Vec3, material: u8) void {
        const base = self.vertex_count;
        assert(base + 4 <= self.vertices.len);
        assert(self.index_count + 6 <= self.indices.len);
        var normal = corners[1].sub(corners[0]).cross(corners[3].sub(corners[0])).normalize();
        normal.v[3] = @floatFromInt(material);
        for (corners) |position| {
            self.vertices[self.vertex_count] = .{ .position = position, .normal = normal };
            self.vertex_count += 1;
        }
        for ([_]u32{ 0, 1, 2, 0, 2, 3 }) |offset| {
            self.indices[self.index_count] = base + offset;
            self.index_count += 1;
        }
    }

    // Extrude both halves of the arch. Keep the top and jambs planar.
    fn span(self: *Scene, lower: Point, upper: Point) void {
        assert(lower.x > upper.x);
        assert(lower.z < upper.z);
        for ([_]f32{ -1, 1 }) |side| {
            const left = if (side < 0) lower else upper;
            const right = if (side < 0) upper else lower;
            const a = v(side * left.x, 0, spring + left.z);
            const b = v(side * right.x, 0, spring + right.z);
            const c = v(b.x(), 0, roof);
            const d = v(a.x(), 0, roof);
            const back = v(0, thickness, 0);
            self.quad(&.{ a, b, c, d }, 0);
            self.quad(&.{ b.add(back), a.add(back), d.add(back), c.add(back) }, 0);
            self.quad(&.{ a, a.add(back), b.add(back), b }, 0);
            self.quad(&.{ d, c, c.add(back), d.add(back) }, 0);

            // Reuse the contour horizontally as convex, waist-high cover.
            const start = v(-3.2 + side * left.x, -1 - left.z, 0);
            const end = v(-3.2 + side * right.x, -1 - right.z, 0);
            const lift = v(0, 0, 1.15);
            self.quad(&.{ start, end, end.add(lift), start.add(lift) }, 1);
            self.quad(&.{ start.add(lift), end.add(lift), v(end.x(), -0.7, 1.15), v(start.x(), -0.7, 1.15) }, 1);
        }
    }

    // March squares in the monotone quadrant. The zero contour enters
    // through the bottom or right edge and exits through the top or left.
    fn extract(self: *Scene) void {
        var field: [cells + 1][cells + 1]f32 = undefined;
        for (&field, 0..) |*row, vertical| {
            const z = spacing * @as(f32, @floatFromInt(vertical));
            for (row, 0..) |*sample, horizontal| {
                const x = spacing * @as(f32, @floatFromInt(horizontal));
                sample.* = @sqrt(x * x + z * z) - radius;
            }
        }
        assert(field[0][0] < 0);
        assert(field[0][cells] > 0);
        for (0..cells) |row| {
            for (0..cells) |column| {
                const low = field[row][column];
                const high = field[row + 1][column + 1];
                if (low >= 0 or high <= 0) continue;
                const right = field[row][column + 1];
                const top = field[row + 1][column];
                const x: f32 = @floatFromInt(column);
                const z: f32 = @floatFromInt(row);
                const start: Point = if (right >= 0)
                    .{ .x = spacing * (x - low / (right - low)), .z = spacing * z }
                else
                    .{ .x = spacing * (x + 1), .z = spacing * (z - right / (high - right)) };
                const end: Point = if (top >= 0)
                    .{ .x = spacing * x, .z = spacing * (z - low / (top - low)) }
                else
                    .{ .x = spacing * (x - top / (high - top)), .z = spacing * (z + 1) };
                self.span(start, end);
            }
        }
    }
};

// Cast through pixel centres every 16 pixels. Report silhouette outliers
// separately from small differences due to triangulation and march tolerance.
pub fn compareDepth(tree: *const accel.Bvh, matrix: *const math.Mat4, depth: []const f32, width: u32) !void {
    assert(width > 0);
    const height = @divExact(depth.len, width);
    assert(height > 0);
    const depth_offset = matrix.cols[3].z() + eye.y() * matrix.cols[1].z();
    assert(depth_offset < 0);
    var probes: u32 = 0;
    var outliers: u32 = 0;
    var row: u32 = 8;
    while (row < height) : (row += 16) {
        const y = 1 - 2 * (@as(f32, @floatFromInt(row)) + 0.5) / @as(f32, @floatFromInt(height));
        var column: u32 = 8;
        while (column < width) : (column += 16) {
            const x = 2 * (@as(f32, @floatFromInt(column)) + 0.5) / @as(f32, @floatFromInt(width)) - 1;
            const direction = v(x / matrix.cols[0].x(), 1, y / matrix.cols[2].y()).normalize();
            const hit = accel.traceRay(tree, math.Ray.init(eye, direction), 100);
            const value = depth[row * width + column];
            if (!(value >= 0 and value <= 1)) return error.InvalidDepth;
            const forward = depth_offset / (value - matrix.cols[1].z());
            const mismatch = if (hit.hit) @abs(forward - hit.t * direction.y()) > 0.01 else value < 1;
            if (mismatch) outliers += 1;
            probes += 1;
        }
    }
    std.debug.print("  {d}/{d} depth probes differ from BVH by >1 cm or hit status\n", .{ outliers, probes });
    if (outliers * 1000 > probes) return error.DepthMismatch;
}

test "both tunnel meshes stop shots just outside the opening and pass shots just inside" {
    // Probe the full arch independently of the grid, including the crown and jambs.
    const scene = try std.testing.allocator.create(Scene);
    defer std.testing.allocator.destroy(scene);

    const tree = try std.testing.allocator.create(accel.Bvh);
    defer std.testing.allocator.destroy(tree);

    for ([_]Mode{ .manual, .extracted }) |mode| {
        scene.build(mode);
        accel.buildFromMesh(tree, scene.vertices[0..scene.vertex_count], scene.indices[0..scene.index_count]);
        // A standing pawn fits, but a jump into the crown must stop.
        var position = v(0, -0.5, 0.901);
        for (0..30) |_| position = capsule.moveAndSlide(position, v(0, 0.1, 0), 1.8, 0.4, tree).position;
        try std.testing.expectApproxEqAbs(@as(f32, 2.5), position.y(), 0.001);
        const jump = capsule.moveAndSlide(v(0, 0.75, 2.5), v(0, 0, 0.1), 1.8, 0.4, tree);
        try std.testing.expectApproxEqAbs(@as(f32, spring + radius - 0.9), jump.position.z(), 0.002);
        const cover = accel.traceRay(tree, math.Ray.init(v(-3.2, -4, 1), Vec3.y_axis), 3);
        try std.testing.expect(cover.hit);
        try std.testing.expectApproxEqAbs(@as(f32, 3 - radius), cover.t, 0.001);
        for (0..181) |degree| {
            const angle = std.math.degreesToRadians(@as(f32, @floatFromInt(degree)));
            for ([_]f32{ radius - 0.001, radius + 0.001 }) |distance| {
                const origin = v(distance * @cos(angle), -0.5, spring + distance * @sin(angle));
                const hit = accel.traceRay(tree, math.Ray.init(origin, Vec3.y_axis), 2.5);
                try std.testing.expectEqual(distance > radius, hit.hit);
                if (hit.hit) try std.testing.expectApproxEqAbs(@as(f32, 0.5), hit.t, 0.0001);
            }
        }
    }
}
