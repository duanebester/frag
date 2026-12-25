//! Visual surface baker: turns brushes into finely divided patches and
//! stores the light that reaches each vertex.
//!
//! Collision wants few triangles and lighting wants many, so the visual
//! mesh is separate. It stays inside the collision surface: bevels cut
//! corners by a few centimetres and never stick out. Only the arrows painted
//! on ramps do, by one.
//!
//! Each vertex keeps the fraction of sky it sees plus one bounce of
//! coloured sunlight. Both change slowly across a surface, so a coarse
//! grid is enough. Sun shadows have hard edges and come from
//! `gfx/sun_map.zig` instead.
const std = @import("std");
const assert = std.debug.assert;
const accel = @import("../core/bvh.zig");
const carve = @import("carve.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const geom = @import("comptime.zig");
const occlusion = @import("ao.zig");
const Vec3 = math.Vec3;
const Sample = @Vector(4, f32);

/// Vertices this far apart, in metres, carry the baked light.
const LIGHT_SPACING_M: f32 = 0.4;
/// Vertices without a grid share light this far, enough to reach the next
/// row of vertices when their own is buried.
const LIGHT_SPREAD_M: f32 = 0.6;
const LIGHT_REACH_M: f32 = 45;
const LIGHT_OFFSET_M: f32 = 0.01;
const BEVEL_M: f32 = 0.035;
const CHUNK_VERTICES: u32 = 256;

/// Materials from here up are scenery: far from play and unlit by the bake.
pub const SCENERY_MATERIAL: u8 = 5;

// Paired with SUN, SKY and PLAIN in `gfx/skyline.metal`, and with
// `MATERIAL_ALBEDO` in `gfx/shaders.zig`. Change both, or a wall glows in
// its old colour.
const SUN: Sample = .{ 1.95, 1.62, 1.22, 0 };
const SKY: Sample = .{ 0.40, 0.56, 0.84, 0 };
const ALBEDO = [SCENERY_MATERIAL]Sample{
    .{ 0.84, 0.84, 0.82, 0 },
    .{ 0.90, 0.50, 0.03, 0 },
    .{ 0.04, 0.28, 0.80, 0 },
    .{ 0.78, 0.03, 0.02, 0 },
    .{ 0.62, 0.64, 0.66, 0 },
};
/// Marks a vertex buried inside another brush.
const BURIED: Sample = @splat(-1);

/// A grid of vertices, or for a carved wall one loose row of them.
const Patch = struct { first: u32, columns: u32, rows: u32, loose: bool = false };

/// ~10 MiB of init-time scratch. Heap-allocate it, then free it after upload.
pub const Canvas = struct {
    vertices: []geom.Vertex,
    indices: []u32,
    light: []f32,
    vertex_count: u32,
    index_count: u32,
    patch_count: u32,
    patches: [limits.MAX_LIGHT_PATCHES]Patch,
    samples: [limits.MAX_DRAW_VERTICES]Sample,
    order: [limits.MAX_DRAW_VERTICES]u32,

    pub noinline fn initInPlace(self: *Canvas, vertices: []geom.Vertex, indices: []u32, light: []f32) void {
        assert(vertices.len > 0);
        assert(indices.len > 0);
        self.vertices = vertices;
        self.indices = indices;
        self.light = light;
        self.vertex_count = 0;
        self.index_count = 0;
        self.patch_count = 0;
    }

    /// Divide one quad into a grid. `corners` go around the edge; repeat
    /// the first one at the end for a triangle, which keeps thin slices
    /// from being divided across their width. The winding follows the normals.
    pub fn patch(self: *Canvas, corners: [4]Vec3, normals: [4]Vec3, material: u8) void {
        const area = corners[2].sub(corners[0]).cross(corners[3].sub(corners[1]));
        const flip = area.dot(normals[0].add(normals[2])) < 0;
        const p = if (flip) [4]Vec3{ corners[0], corners[3], corners[2], corners[1] } else corners;
        const n = if (flip) [4]Vec3{ normals[0], normals[3], normals[2], normals[1] } else normals;
        const lit = material < SCENERY_MATERIAL;
        const columns = if (lit) divisions(p[0], p[1], p[3], p[2]) else 1;
        const rows = if (lit) divisions(p[1], p[2], p[0], p[3]) else 1;
        const first = self.vertex_count;
        if (first + (columns + 1) * (rows + 1) > self.vertices.len) @panic("canvas vertices");
        if (first + (columns + 1) * (rows + 1) > self.light.len) @panic("canvas light");
        if (self.index_count + columns * rows * 6 > self.indices.len) @panic("canvas indices");

        for (0..rows + 1) |row| for (0..columns + 1) |column| {
            const s = ratio(column, columns);
            const t = ratio(row, rows);
            var normal = mix(mix(n[0], n[1], s), mix(n[3], n[2], s), t).normalize();
            normal.v[3] = @floatFromInt(material);
            const index = self.vertex_count;
            self.vertices[index] = .{ .position = mix(mix(p[0], p[1], s), mix(p[3], p[2], s), t), .normal = normal };
            self.light[index] = 1;
            self.vertex_count += 1;
            if (row == rows or column == columns) continue;
            const next = index + columns + 1;
            self.indices[self.index_count..][0..6].* = .{ index, index + 1, next + 1, index, next + 1, next };
            self.index_count += 6;
        };
        if (!lit) return;
        if (self.patch_count == self.patches.len) @panic("canvas patches");
        self.patches[self.patch_count] = .{ .first = first, .columns = columns + 1, .rows = rows + 1 };
        self.patch_count += 1;
    }

    pub fn flat(self: *Canvas, corners: [4]Vec3, normal: Vec3, material: u8) void {
        self.patch(corners, @splat(normal), material);
    }

    /// A box with bevelled edges, which catch the light the way cast
    /// concrete does. `top` may differ, for the paved roof.
    pub fn box(self: *Canvas, low: Vec3, high: Vec3, material: u8, top: u8) void {
        const size = high.sub(low);
        const bevel = @min(BEVEL_M, 0.2 * @min(size.x(), @min(size.y(), size.z())));
        assert(bevel > 0);
        for (0..3) |axis| for ([_]f32{ -1, 1 }) |side| {
            const j = (axis + 1) % 3;
            const k = (axis + 2) % 3;
            const up = axis == 2 and side > 0;
            // Nothing ever sees a face resting on the ground.
            if (axis == 2 and side < 0 and low.z() <= 0) continue;
            var corners: [4]Vec3 = undefined;
            for (&corners, [_][2]f32{ .{ -1, -1 }, .{ 1, -1 }, .{ 1, 1 }, .{ -1, 1 } }) |*corner, signs| {
                var sides: [3]f32 = undefined;
                sides[axis] = side;
                sides[j] = signs[0];
                sides[k] = signs[1];
                corner.* = boxPoint(low, high, sides, axis, bevel);
            }
            self.flat(corners, unit(axis, side), if (up) top else material);
        };
        self.bevels(low, high, material, bevel);
    }

    /// The next surfaces go where there was room kept for them, until
    /// `leave`. What was drawn there before is forgotten.
    pub const Place = struct { vertex: u32, index: u32, patch: u32 };

    pub fn enter(self: *Canvas, place: Place) Place {
        const before: Place = .{ .vertex = self.vertex_count, .index = self.index_count, .patch = self.patch_count };
        assert(place.vertex <= self.vertices.len);
        assert(place.patch <= self.patches.len);
        self.vertex_count = place.vertex;
        self.index_count = place.index;
        self.patch_count = place.patch;
        return before;
    }

    /// Keep room for one addition, empty for now.
    pub fn reserve(self: *Canvas) void {
        const vertices = limits.MAX_ADDITION_VERTICES;
        const indices = limits.MAX_ADDITION_INDICES;
        if (self.vertex_count + vertices > @min(self.vertices.len, self.light.len)) @panic("canvas vertices");
        if (self.index_count + indices > self.indices.len) @panic("canvas indices");
        if (self.patch_count + limits.MAX_ADDITION_PATCHES > self.patches.len) @panic("canvas patches");
        @memset(self.vertices[self.vertex_count..][0..vertices], .{ .position = Vec3.zero, .normal = Vec3.zero });
        @memset(self.indices[self.index_count..][0..indices], 0);
        @memset(self.light[self.vertex_count..][0..vertices], 0);
        self.clearPatches(self.patch_count);
        self.vertex_count += vertices;
        self.index_count += indices;
        self.patch_count += limits.MAX_ADDITION_PATCHES;
    }

    /// Forget the surfaces of the addition whose first is `first`.
    pub fn clearPatches(self: *Canvas, first: u32) void {
        assert(first + limits.MAX_ADDITION_PATCHES <= self.patches.len);
        assert(limits.MAX_ADDITION_PATCHES > 0);
        @memset(self.patches[first..][0..limits.MAX_ADDITION_PATCHES], .{ .first = 0, .columns = 0, .rows = 0 });
    }

    fn bevels(self: *Canvas, low: Vec3, high: Vec3, material: u8, bevel: f32) void {
        assert(bevel > 0);
        assert(material < limits.MAX_LIGHT_PATCHES);
        const signs = [_]f32{ -1, 1 };
        for (0..3) |along| for (signs) |a| for (signs) |b| {
            const i = (along + 1) % 3;
            const j = (along + 2) % 3;
            var start: [3]f32 = undefined;
            start[along] = -1;
            start[i] = a;
            start[j] = b;
            var end = start;
            end[along] = 1;
            const normal = unit(i, a).add(unit(j, b)).normalize();
            self.flat(.{
                boxPoint(low, high, start, i, bevel), boxPoint(low, high, end, i, bevel),
                boxPoint(low, high, end, j, bevel),   boxPoint(low, high, start, j, bevel),
            }, normal, material);
        };
        for (signs) |x| for (signs) |y| for (signs) |z| {
            const sides = [3]f32{ x, y, z };
            const last = boxPoint(low, high, sides, 2, bevel);
            const normal = Vec3.init(x, y, z).normalize();
            const first = boxPoint(low, high, sides, 0, bevel);
            self.flat(.{ first, boxPoint(low, high, sides, 1, bevel), last, first }, normal, material);
        };
    }

    /// A carved wall, drawn with the very triangles that stop shots.
    pub fn carved(self: *Canvas, carver: *carve.Carver, wall: *const carve.Wall) carve.Error!void {
        const first = self.vertex_count;
        const counts = try carver.carve(wall, self.vertices[first..], self.indices[self.index_count..]);
        assert(counts.vertices > 0);
        assert(@backingInt(wall.material) < SCENERY_MATERIAL);
        if (first + counts.vertices > self.light.len) @panic("canvas light");
        if (self.patch_count == self.patches.len) @panic("canvas patches");
        @memset(self.light[first..][0..counts.vertices], 1);
        for (self.vertices[first..][0..counts.vertices]) |*vertex| vertex.normal.v[3] = @floatFromInt(@backingInt(wall.material));
        for (self.indices[self.index_count..][0..counts.indices]) |*index| index.* += first;
        self.patches[self.patch_count] = .{ .first = first, .columns = counts.vertices, .rows = 1, .loose = true };
        self.patch_count += 1;
        self.vertex_count += counts.vertices;
        self.index_count += counts.indices;
    }

    pub fn cylinder(self: *Canvas, center: Vec3, radius: f32, height: f32, segments: u32, material: u8) void {
        assert(radius > 0);
        assert(segments >= 3);
        const rise = Vec3.init(0, 0, height);
        for (0..segments) |segment| {
            const a = spoke(segment, segments);
            const b = spoke(segment + 1, segments);
            const p = center.add(a.scale(radius));
            const q = center.add(b.scale(radius));
            self.patch(.{ p, q, q.add(rise), p.add(rise) }, .{ a, b, b, a }, material);
            self.flat(.{ center.add(rise), p.add(rise), q.add(rise), center.add(rise) }, Vec3.z_axis, material);
            if (center.z() > 0) self.flat(.{ center, p, q, center }, Vec3.z_axis.neg(), material);
        }
    }

    pub const LightOptions = struct {
        /// Toward the sun.
        sunlight: Vec3,
        /// The first vertex to light, and how many. Scenery comes last.
        first: u32,
        count: u32,
        /// Threads to share the work, this one included. One starts none.
        workers: u32,
        /// Leaves the rest as it was once this is set.
        cancelled: ?*const std.atomic.Value(bool) = null,
    };

    /// Light the vertices. Work is split between threads, but each vertex
    /// depends only on the map, so the result never varies.
    pub fn bakeLight(self: *Canvas, tree: *const accel.Bvh, options: LightOptions) !void {
        assert(tree.tri_count > 0);
        assert(options.sunlight.z() > 0);
        assert(options.first + options.count <= self.vertex_count);
        assert(options.workers > 0);
        assert(options.workers <= limits.LIGHT_WORKERS);
        var job = Job{ .canvas = self, .tree = tree, .sunlight = options.sunlight, .end = options.first + options.count, .cancelled = options.cancelled, .next = .init(options.first), .rays = undefined };
        for (&job.rays, 0..) |*ray, index| {
            const turn = @as(f32, @floatFromInt(@bitReverse(@as(u32, @intCast(index))) >> 8)) / (1 << 24);
            ray.* = occlusion.cosineHemisphereSample((ratio(index, limits.LIGHT_RAYS) + 0.5 / @as(f32, limits.LIGHT_RAYS)), turn);
        }
        var threads: [limits.LIGHT_WORKERS - 1]std.Thread = undefined;
        var started: u32 = 0;
        defer for (threads[0..started]) |thread| thread.join();
        for (threads[0 .. options.workers - 1]) |*thread| {
            thread.* = try std.Thread.spawn(.{}, Job.run, .{&job});
            started += 1;
        }
        job.run();
    }

    /// Fill buried vertices, smooth each patch, and pack the result.
    pub fn finishLight(self: *Canvas) void {
        assert(self.patch_count > 0);
        for (self.patches[0..self.patch_count]) |region| {
            if (region.columns == 0) continue; // Room kept for an addition.
            if (region.loose) {
                self.spreadLight(region);
                continue;
            }
            const samples = self.samples[region.first..][0 .. region.columns * region.rows];
            fillBuried(samples, region.columns);
            for (0..region.rows) |row| soften(samples[row * region.columns ..], 1, region.columns);
            for (0..region.columns) |column| soften(samples[column..], region.columns, region.rows);
            for (samples, region.first..) |sample, index| self.store(index, sample);
        }
    }

    fn store(self: *Canvas, index: usize, sample: Sample) void {
        assert(index < self.vertex_count);
        assert(sample[3] >= 0);
        self.light[index] = sample[3];
        self.vertices[index].position.v[3] = packBounce(sample);
    }

    /// Smooth a carved wall, which has no grid: each vertex takes the
    /// average of the lit vertices around it that face the same way.
    /// Sorting along the wall's longest side keeps the search short.
    fn spreadLight(self: *Canvas, region: Patch) void {
        assert(region.loose);
        assert(region.first + region.columns <= self.vertex_count);
        const vertices = self.vertices[region.first..][0..region.columns];
        const order = self.order[0..region.columns];
        var bounds = math.AABB.fromPoint(clean(vertices[0].position));
        for (vertices, order, 0..) |*vertex, *place, index| {
            bounds = bounds.expand(clean(vertex.position));
            place.* = @intCast(index);
        }
        const size = bounds.max.sub(bounds.min);
        const sorting = Along{ .vertices = vertices, .axis = if (size.x() > size.y()) 0 else 1 };
        std.mem.sortUnstable(u32, order, sorting, Along.before);

        var start: usize = 0;
        for (order) |index| {
            const here = sorting.position(index);
            while (sorting.position(order[start]) < here - LIGHT_SPREAD_M) start += 1;
            var total: Sample = @splat(0);
            var weight: f32 = 0;
            for (order[start..]) |other| {
                if (sorting.position(other) > here + LIGHT_SPREAD_M) break;
                const sample = self.samples[region.first + other];
                const share = if (sample[3] < 0) 0 else kinship(&vertices[index], &vertices[other]);
                total += sample * @as(Sample, @splat(share));
                weight += share;
            }
            self.store(region.first + index, if (weight > 0) total / @as(Sample, @splat(weight)) else @splat(0));
        }
    }
};

const Along = struct {
    vertices: []const geom.Vertex,
    axis: u2,

    fn position(self: Along, index: u32) f32 {
        assert(index < self.vertices.len);
        const point: [4]f32 = self.vertices[index].position.v;
        return point[self.axis];
    }

    fn before(self: Along, a: u32, b: u32) bool {
        return self.position(a) < self.position(b);
    }
};

/// How much light two vertices share: all of it in one spot, none across
/// a corner or `LIGHT_SPREAD_M` apart.
fn kinship(a: *const geom.Vertex, b: *const geom.Vertex) f32 {
    const apart = clean(a.position.sub(b.position)).lengthSquared();
    assert(std.math.isFinite(apart));
    assert(apart >= 0);
    if (clean(a.normal).dot(clean(b.normal)) < 0.85) return 0;
    return @max(0, 1 - apart / (LIGHT_SPREAD_M * LIGHT_SPREAD_M));
}

const Job = struct {
    canvas: *Canvas,
    tree: *const accel.Bvh,
    sunlight: Vec3,
    end: u32,
    cancelled: ?*const std.atomic.Value(bool),
    next: std.atomic.Value(u32),
    rays: [limits.LIGHT_RAYS]Vec3,

    fn run(self: *Job) void {
        assert(self.end <= limits.MAX_DRAW_VERTICES);
        for (0..limits.MAX_DRAW_VERTICES / CHUNK_VERTICES + 1) |_| {
            const first = self.next.fetchAdd(CHUNK_VERTICES, .monotonic);
            if (first >= self.end) return;
            if (self.cancelled) |cancelled| if (cancelled.load(.acquire)) return;
            for (first..@min(first + CHUNK_VERTICES, self.end)) |index| {
                self.canvas.samples[index] = gather(self.tree, &self.canvas.vertices[index], self.sunlight, &self.rays);
            }
        }
        unreachable;
    }
};

fn gather(tree: *const accel.Bvh, vertex: *const geom.Vertex, sunlight: Vec3, rays: *const [limits.LIGHT_RAYS]Vec3) Sample {
    const normal = clean(vertex.normal);
    const frame = occlusion.tangentFrame(normal);
    const origin = clean(vertex.position).add(normal.scale(LIGHT_OFFSET_M));
    var total: Sample = @splat(0);
    var inside: u32 = 0;
    for (rays) |local| {
        const direction = frame.localToWorld(local);
        const hit = accel.traceRay(tree, math.Ray.init(origin, direction), LIGHT_REACH_M);
        if (!hit.hit) {
            total[3] += 1;
            continue;
        }
        const surface = tree.src_vertices[tree.src_indices[hit.tri_id * 3]].normal;
        const facing = clean(surface);
        if (facing.dot(direction) > 0) {
            // Seeing the back of a brush means the vertex is inside it.
            inside += 1;
            continue;
        }
        const point = origin.add(direction.scale(hit.t)).add(facing.scale(LIGHT_OFFSET_M));
        var direct = facing.dot(sunlight);
        if (direct > 0 and accel.traceRay(tree, math.Ray.init(point, sunlight), LIGHT_REACH_M).hit) direct = 0;
        const albedo = ALBEDO[@intFromFloat(surface.v[3])];
        total += albedo * (SUN * @as(Sample, @splat(@max(direct, 0))) + SKY * @as(Sample, @splat(0.45)));
    }
    if (inside * 4 > limits.LIGHT_RAYS) return BURIED;
    return total / @as(Sample, @splat(limits.LIGHT_RAYS));
}

/// Two sweeps carry the nearest visible light into buried vertices, so a
/// wall standing on a floor does not smear black across the next cell.
fn fillBuried(samples: []Sample, columns: u32) void {
    assert(columns > 1);
    assert(samples.len % columns == 0);
    for (samples, 0..) |*sample, index| {
        if (sample[3] >= 0) continue;
        if (index % columns > 0 and samples[index - 1][3] >= 0) {
            sample.* = samples[index - 1];
        } else if (index >= columns) sample.* = samples[index - columns];
    }
    var index = samples.len;
    while (index > 0) {
        index -= 1;
        if (samples[index][3] >= 0) continue;
        if (index % columns + 1 < columns and samples[index + 1][3] >= 0) {
            samples[index] = samples[index + 1];
        } else if (index + columns < samples.len) samples[index] = samples[index + columns];
        if (samples[index][3] < 0) samples[index] = @splat(0);
    }
}

fn soften(samples: []Sample, stride: u32, count: u32) void {
    assert(count > 1);
    assert((count - 1) * stride < samples.len);
    var previous = samples[0];
    for (1..count - 1) |step| {
        const center = samples[step * stride];
        samples[step * stride] = (previous + center + center + samples[(step + 1) * stride]) * @as(Sample, @splat(0.25));
        previous = center;
    }
}

/// Three 8-bit square roots fit exactly in an f32's 24-bit integer range.
fn packBounce(sample: Sample) f32 {
    const channels: [4]f32 = sample;
    var bits: u32 = 0;
    for (channels[0..3], 0..) |value, channel| {
        assert(value >= 0);
        const root = @sqrt(@min(value * 0.5, 1));
        bits |= @as(u32, @intFromFloat(root * 255 + 0.5)) << @intCast(8 * channel);
    }
    assert(bits < 1 << 24);
    return @floatFromInt(bits);
}

fn boxPoint(low: Vec3, high: Vec3, sides: [3]f32, face: usize, bevel: f32) Vec3 {
    assert(face < 3);
    const a: [4]f32 = low.v;
    const b: [4]f32 = high.v;
    var out: [3]f32 = undefined;
    for (&out, 0..) |*value, axis| {
        value.* = if (sides[axis] < 0) a[axis] else b[axis];
        if (axis != face) value.* -= sides[axis] * bevel;
    }
    return Vec3.init(out[0], out[1], out[2]);
}

/// The most vertices `Canvas.box` can need for a box of this size. A wedge
/// of that size needs fewer, arrows included.
pub fn boxVerticesMax(size: Vec3) u32 {
    assert(size.isFinite());
    const sides: [4]f32 = size.v;
    var along: [3]u32 = undefined;
    for (&along, sides[0..3]) |*count, side| count.* = 1 + @as(u32, @intFromFloat(@ceil(side / LIGHT_SPACING_M)));
    const faces = 2 * (along[0] * along[1] + along[1] * along[2] + along[2] * along[0]);
    const edges = 4 * 2 * (along[0] + along[1] + along[2]);
    const tips = 8 * 4;
    assert(faces > 0);
    return faces + edges + tips;
}

fn unit(axis: usize, side: f32) Vec3 {
    assert(axis < 3);
    var out = [3]f32{ 0, 0, 0 };
    out[axis] = side;
    return Vec3.init(out[0], out[1], out[2]);
}

fn spoke(segment: usize, segments: u32) Vec3 {
    // Wrap so the last side meets the first exactly.
    const angle = 2 * std.math.pi * ratio(segment % segments, segments);
    return Vec3.init(@cos(angle), @sin(angle), 0);
}

fn divisions(a: Vec3, b: Vec3, c: Vec3, d: Vec3) u32 {
    const length = @max(b.sub(a).length(), d.sub(c).length());
    assert(std.math.isFinite(length));
    return @max(1, @as(u32, @intFromFloat(@ceil(length / LIGHT_SPACING_M))));
}

fn ratio(index: usize, count: u32) f32 {
    assert(count > 0);
    return @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(count));
}

/// Weighted so both ends are exact and neighbouring patches meet.
fn mix(a: Vec3, b: Vec3, t: f32) Vec3 {
    return a.scale(1 - t).add(b.scale(t));
}

/// Drop the fourth lane, which carries a material or packed light.
fn clean(vector: Vec3) Vec3 {
    return Vec3.init(vector.x(), vector.y(), vector.z());
}
