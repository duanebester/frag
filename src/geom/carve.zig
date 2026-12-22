//! Carves tunnels, doorways and windows out of a solid wall.
//!
//! The shape is a field formula: `max(wall, -cut, -cut, ...)`, negative
//! inside the solid. Sampling it on a grid would round the edges and lose
//! walls thinner than a cell. Every cut is convex, though, so the surface
//! of the formula is made of flat polygons that can be found exactly:
//! split each face of the wall and of the cuts wherever another cut
//! crosses it, then ask the formula which pieces have solid behind them.
//!
//! The result is one closed mesh for collision and drawing alike, so a
//! player can shoot through exactly what they can see through.

const std = @import("std");
const assert = std.debug.assert;

const bake = @import("bake.zig");
const geom = @import("comptime.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");

/// Faces are divided this finely because light is stored per vertex.
const TILE_M: f64 = 0.4;
/// Flat pieces in one curved ceiling. At a 0.9 m radius each strays 2 mm
/// from the true curve.
pub const ARCH_SEGMENTS: u32 = 24;
const MAX_PLANES: u32 = ARCH_SEGMENTS + 5;
/// A tile gains at most one corner from each plane that trims it.
const MAX_CORNERS: u32 = MAX_PLANES + 16;
const MAX_RING: u32 = 256;
const ON_PLANE_M: f64 = 1e-7;
const PROBE_M: f64 = 1e-6;
/// Corners closer than this are the same corner.
const WELD_M: f64 = 1e-4;

pub const Wall = struct {
    min: math.Vec3,
    max: math.Vec3,
    cuts: []const Cut,
    material: bake.Material = .plain,
};

/// Air to remove. Let it stick out past the wall to cut right through.
pub const Cut = struct {
    min: math.Vec3,
    max: math.Vec3,
    /// The direction a curved ceiling runs. Flat cuts ignore it.
    along: Along = .y,
    /// Height of the curved part at the top; zero leaves the top flat.
    rise: f32 = 0,
};

pub const Along = enum { x, y };

pub const Counts = struct { vertices: u32, indices: u32 };
pub const Error = error{ TooManyVertices, TooManyIndices, TooManyPieces, DegenerateBrush };

const Point = @Vector(3, f64);
const Plane = struct { normal: Point, offset: f64 };

/// A convex shape as the planes around it, normals pointing out.
const Solid = struct {
    planes: [MAX_PLANES]Plane,
    count: u32,

    /// Negative inside, zero on the surface, positive outside.
    fn field(self: *const Solid, point: Point) f64 {
        assert(self.count >= 6);
        assert(self.count <= MAX_PLANES);
        var largest = -std.math.inf(f64);
        for (self.planes[0..self.count]) |plane| largest = @max(largest, height(plane, point));
        return largest;
    }
};

const Loop = struct {
    corners: [MAX_CORNERS]Point = undefined,
    count: u32 = 0,

    fn add(self: *Loop, corner: Point) void {
        assert(self.count < MAX_CORNERS);
        self.corners[self.count] = corner;
        self.count += 1;
    }

    fn slice(self: *const Loop) []const Point {
        assert(self.count <= MAX_CORNERS);
        return self.corners[0..self.count];
    }
};

/// A finished polygon: its corners, and the face it came from.
const Piece = struct { first: u32, count: u32, solid: u32, plane: u32 };

const Pile = struct {
    loops: [limits.MAX_CARVE_SPLITS]Loop,
    count: u32,

    fn add(self: *Pile, loop: *const Loop) Error!void {
        if (self.count == self.loops.len) return error.TooManyPieces;
        assert(loop.count >= 3);
        self.loops[self.count] = loop.*;
        self.count += 1;
    }
};

/// ~5 MiB of init-time scratch, so it lives inside the heap-allocated
/// `bake.MapPool`.
pub const Carver = struct {
    /// The wall first, then its cuts.
    solids: [limits.MAX_WALL_CUTS + 1]Solid,
    solid_count: u32,
    piles: [2]Pile,
    pieces: [limits.MAX_CARVE_PIECES]Piece,
    piece_count: u32,
    points: [limits.MAX_CARVE_POINTS]Point,
    point_count: u32,
    /// Distinct corners in order of x, as the mesh will store them.
    welded: [limits.MAX_CARVE_POINTS]Point,
    welded_count: u32,

    /// Write the carved wall to `vertices` and `indices`, counting indices
    /// from zero. The caller has validated the wall.
    pub fn carve(self: *Carver, wall: *const Wall, vertices: []geom.Vertex, indices: []u32) Error!Counts {
        assert(wall.cuts.len <= limits.MAX_WALL_CUTS);
        assert(wall.min.x() < wall.max.x());
        self.piece_count = 0;
        self.point_count = 0;
        self.solid_count = @intCast(wall.cuts.len + 1);
        self.solids[0] = prism(&.{ .min = wall.min, .max = wall.max });
        for (wall.cuts, 1..) |*cut, index| self.solids[index] = prism(cut);

        for (0..self.solid_count) |solid| {
            for (0..self.solids[solid].count) |plane| try self.carveFace(@intCast(solid), @intCast(plane), wall);
        }
        self.weld();
        return self.emit(wall, vertices, indices);
    }

    /// The formula that defines the shape: inside the wall, outside every cut.
    fn field(self: *const Carver, point: Point) f64 {
        assert(self.solid_count > 0);
        assert(self.solid_count <= self.solids.len);
        var value = self.solids[0].field(point);
        for (self.solids[1..self.solid_count]) |*cut| value = @max(value, -cut.field(point));
        return value;
    }

    /// Trim one face to the wall, divide it into tiles and carve each tile.
    fn carveFace(self: *Carver, solid: u32, plane: u32, wall: *const Wall) Error!void {
        assert(solid < self.solid_count);
        var face = sheet(self.solids[solid].planes[plane]);
        for (self.solids[solid].planes[0..self.solids[solid].count], 0..) |other, index| {
            if (index != plane) face = trim(&face, other);
        }
        for (self.solids[0].planes[0..self.solids[0].count]) |other| face = trim(&face, other);
        if (face.count < 3) return;
        // A cut's surface faces into the cut, so its winding turns around.
        if (solid > 0) std.mem.reverse(Point, face.corners[0..face.count]);

        const low = wide(wall.min);
        const size = wide(wall.max) - low;
        const steps = divisions(&face, size);
        for (0..steps[0]) |x| {
            const column = slab(&face, 0, low, size, steps, x);
            for (0..steps[1]) |y| {
                const row = slab(&column, 1, low, size, steps, y);
                for (0..steps[2]) |z| {
                    const tile = slab(&row, 2, low, size, steps, z);
                    if (tile.count >= 3) try self.carveTile(&tile, solid, plane);
                }
            }
        }
    }

    /// Split a tile along every cut that crosses it and keep the pieces
    /// that lie on the surface.
    fn carveTile(self: *Carver, tile: *const Loop, solid: u32, plane: u32) Error!void {
        assert(tile.count >= 3);
        assert(plane < MAX_PLANES);
        var current: u32 = 0;
        self.piles[0].count = 0;
        try self.piles[0].add(tile);
        for (1..self.solid_count) |cut| {
            if (cut == solid) continue;
            const next = &self.piles[1 - current];
            next.count = 0;
            for (self.piles[current].loops[0..self.piles[current].count]) |*loop| {
                try splitAround(next, loop, &self.solids[cut]);
            }
            current = 1 - current;
        }
        for (self.piles[current].loops[0..self.piles[current].count]) |*loop| {
            if (self.onSurface(loop, solid, plane)) try self.keep(loop, solid, plane);
        }
    }

    fn onSurface(self: *const Carver, loop: *const Loop, solid: u32, plane: u32) bool {
        const normal = self.facing(solid, plane);
        const middle = centre(loop.slice());
        const step = normal * splat(PROBE_M);
        assert(solid < self.solid_count);
        assert(loop.count >= 3);
        // In front there is always air: a cut, or the outside of the wall.
        if (self.field(middle - step) >= 0) return false;
        // Two cuts may share a face, such as windows with one sill. The
        // first of them owns it.
        if (solid > 1) for (self.solids[1..solid]) |*earlier| {
            if (earlier.field(middle + step) < 0) return false;
        };
        return true;
    }

    fn keep(self: *Carver, loop: *const Loop, solid: u32, plane: u32) Error!void {
        if (self.piece_count == self.pieces.len) return error.TooManyPieces;
        if (self.point_count + loop.count > self.points.len) return error.TooManyPieces;
        assert(loop.count >= 3);
        @memcpy(self.points[self.point_count..][0..loop.count], loop.slice());
        self.pieces[self.piece_count] = .{ .first = self.point_count, .count = loop.count, .solid = solid, .plane = plane };
        self.piece_count += 1;
        self.point_count += loop.count;
        assert(self.point_count <= self.points.len);
    }

    /// Unit normal of a face, pointing from the solid into the air.
    fn facing(self: *const Carver, solid: u32, plane: u32) Point {
        assert(solid < self.solid_count);
        assert(plane < self.solids[solid].count);
        const normal = self.solids[solid].planes[plane].normal;
        return if (solid == 0) normal else -normal;
    }

    /// Give corners that meet the same position, or rays and pixels could
    /// slip between neighbouring pieces.
    fn weld(self: *Carver) void {
        assert(self.point_count <= self.points.len);
        @memcpy(self.welded[0..self.point_count], self.points[0..self.point_count]);
        std.mem.sort(Point, self.welded[0..self.point_count], {}, leftOf);
        var count: u32 = 0;
        for (0..self.point_count) |index| {
            const point = self.welded[index];
            var twin = count;
            const known = while (twin > 0) {
                twin -= 1;
                if (self.welded[twin][0] < point[0] - 2 * WELD_M) break false;
                if (length(self.welded[twin] - point) <= WELD_M) break true;
            } else false;
            if (known) continue;
            // Round to what a vertex holds, so later comparisons are exact.
            const stored: @Vector(3, f32) = @floatCast(point);
            self.welded[count] = stored;
            count += 1;
        }
        self.welded_count = count;
        assert(self.welded_count <= self.point_count);
    }

    /// First welded corner that could be at or right of `x`.
    fn firstNear(self: *const Carver, x: f64) u32 {
        assert(std.math.isFinite(x));
        var low: u32 = 0;
        var high = self.welded_count;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (self.welded[middle][0] < x - 2 * WELD_M) low = middle + 1 else high = middle;
        }
        assert(low <= self.welded_count);
        return low;
    }

    fn find(self: *const Carver, point: Point) u32 {
        assert(self.welded_count > 0);
        var best: u32 = 0;
        var nearest = std.math.inf(f64);
        for (self.firstNear(point[0])..self.welded_count) |index| {
            if (self.welded[index][0] > point[0] + 2 * WELD_M) break;
            const distance = length(self.welded[index] - point);
            if (distance >= nearest) continue;
            nearest = distance;
            best = @intCast(index);
        }
        assert(nearest <= 2 * WELD_M);
        return best;
    }

    fn emit(self: *const Carver, wall: *const Wall, vertices: []geom.Vertex, indices: []u32) Error!Counts {
        var counts: Counts = .{ .vertices = 0, .indices = 0 };
        for (self.pieces[0..self.piece_count]) |piece| {
            var ring: Ring = .{};
            try self.trace(&ring, piece);
            if (ring.count < 3) continue;
            const normal = self.facing(piece.solid, piece.plane);
            const hub: u32 = if (strictlyConvex(&ring, normal)) 0 else 1;
            const triangles = if (hub == 1) ring.count else ring.count - 2;
            if (counts.vertices + ring.count + hub > vertices.len) return error.TooManyVertices;
            if (counts.indices + triangles * 3 > indices.len) return error.TooManyIndices;

            const first = counts.vertices;
            if (hub == 1) vertices[first] = self.vertex(wall, piece, centre(ring.points[0..ring.count]));
            for (ring.points[0..ring.count], 0..) |point, index| {
                vertices[first + hub + index] = self.vertex(wall, piece, point);
            }
            for (0..triangles) |triangle| {
                const turn: u32 = @intCast(triangle);
                indices[counts.indices..][0..3].* = if (hub == 1)
                    .{ first, first + 1 + turn, first + 1 + (turn + 1) % ring.count }
                else
                    .{ first, first + 1 + turn, first + 2 + turn };
                counts.indices += 3;
            }
            counts.vertices += ring.count + hub;
        }
        if (counts.indices == 0) return error.DegenerateBrush;
        assert(counts.indices % 3 == 0);
        return counts;
    }

    /// Walk a piece's edges, stopping at every corner of its neighbours on
    /// the way. Both sides of an edge then have the same corners, which
    /// leaves no gap between them.
    fn trace(self: *const Carver, ring: *Ring, piece: Piece) Error!void {
        assert(piece.count >= 3);
        assert(ring.count == 0);
        const corners = self.points[piece.first..][0..piece.count];
        for (corners, 0..) |corner, index| {
            const start = self.find(corner);
            const end = self.find(corners[(index + 1) % corners.len]);
            if (start == end) continue;
            try ring.add(self.welded[start], 0);
            const stops = ring.count;
            const from = self.welded[start];
            const edge = self.welded[end] - from;
            const right = @max(from[0], self.welded[end][0]);
            for (self.firstNear(@min(from[0], self.welded[end][0]))..self.welded_count) |other| {
                const point = self.welded[other];
                if (point[0] > right + WELD_M) break;
                if (other == start or other == end) continue;
                const along = dot(point - from, edge) / dot(edge, edge);
                if (along <= 0 or along >= 1) continue;
                if (length(point - from - edge * splat(along)) > WELD_M) continue;
                try ring.add(point, along);
            }
            ring.sortFrom(stops);
        }
    }

    fn vertex(self: *const Carver, wall: *const Wall, piece: Piece, point: Point) geom.Vertex {
        var normal = self.facing(piece.solid, piece.plane);
        // Curved ceilings shade smoothly although each strip is flat.
        if (piece.solid > 0 and piece.plane >= 5 and wall.cuts[piece.solid - 1].rise > 0) {
            normal = ceilingNormal(&wall.cuts[piece.solid - 1], point);
        }
        assert(@abs(length(normal) - 1) < 1e-6);
        assert(piece.solid < self.solid_count);
        return .{ .position = narrow(point), .normal = narrow(normal) };
    }
};

const Ring = struct {
    points: [MAX_RING]Point = undefined,
    along: [MAX_RING]f64 = undefined,
    count: u32 = 0,

    fn add(self: *Ring, point: Point, along: f64) Error!void {
        if (self.count == MAX_RING) return error.TooManyPieces;
        assert(along >= 0);
        self.points[self.count] = point;
        self.along[self.count] = along;
        self.count += 1;
    }

    /// Insertion sort: an edge rarely has more than a few stops.
    fn sortFrom(self: *Ring, first: u32) void {
        assert(first <= self.count);
        assert(self.count <= MAX_RING);
        for (first..self.count) |index| {
            var place = index;
            while (place > first and self.along[place - 1] > self.along[place]) : (place -= 1) {
                std.mem.swap(f64, &self.along[place - 1], &self.along[place]);
                std.mem.swap(Point, &self.points[place - 1], &self.points[place]);
            }
        }
    }
};

/// The cut as planes: four sides, the floor, then the ceiling.
fn prism(cut: *const Cut) Solid {
    const low = wide(cut.min);
    const high = wide(cut.max);
    var solid: Solid = .{ .planes = undefined, .count = 5 };
    solid.planes[0] = .{ .normal = .{ -1, 0, 0 }, .offset = -low[0] };
    solid.planes[1] = .{ .normal = .{ 1, 0, 0 }, .offset = high[0] };
    solid.planes[2] = .{ .normal = .{ 0, -1, 0 }, .offset = -low[1] };
    solid.planes[3] = .{ .normal = .{ 0, 1, 0 }, .offset = high[1] };
    solid.planes[4] = .{ .normal = .{ 0, 0, -1 }, .offset = -low[2] };
    assert(cut.rise >= 0);
    if (cut.rise == 0) {
        solid.planes[5] = .{ .normal = .{ 0, 0, 1 }, .offset = high[2] };
        solid.count = 6;
        return solid;
    }
    for (0..ARCH_SEGMENTS) |segment| {
        const a = ceilingPoint(cut, segment);
        const b = ceilingPoint(cut, segment + 1);
        // Turn the strip's edge a quarter to face out of the cut.
        const normal = switch (cut.along) {
            .x => cross(b - a, .{ 1, 0, 0 }),
            .y => cross(b - a, .{ 0, -1, 0 }),
        };
        const outward = normal / splat(length(normal));
        assert(outward[2] > 0);
        solid.planes[solid.count] = .{ .normal = outward, .offset = dot(outward, a) };
        solid.count += 1;
    }
    assert(solid.count == MAX_PLANES);
    return solid;
}

fn acrossAxis(cut: *const Cut) usize {
    return switch (cut.along) {
        .x => 1,
        .y => 0,
    };
}

fn ceilingPoint(cut: *const Cut, step: usize) Point {
    assert(step <= ARCH_SEGMENTS);
    assert(cut.rise > 0);
    const across = acrossAxis(cut);
    const low: [3]f64 = wide(cut.min);
    const high: [3]f64 = wide(cut.max);
    const angle = std.math.pi * @as(f64, @floatFromInt(step)) / ARCH_SEGMENTS;
    var point = low;
    point[across] = (low[across] + high[across]) / 2 + (high[across] - low[across]) / 2 * @cos(angle);
    point[2] = high[2] - cut.rise + cut.rise * @sin(angle);
    return point;
}

/// Down into the opening, perpendicular to the true ellipse.
fn ceilingNormal(cut: *const Cut, point: Point) Point {
    assert(cut.rise > 0);
    const across = acrossAxis(cut);
    const low: [3]f64 = wide(cut.min);
    const high: [3]f64 = wide(cut.max);
    const from: [3]f64 = point;
    const half = (high[across] - low[across]) / 2;
    const rise: f64 = cut.rise;
    assert(half > 0);
    var inward = [3]f64{ 0, 0, -@max(from[2] - (high[2] - rise), 0) / (rise * rise) };
    inward[across] = -(from[across] - (low[across] + half)) / (half * half);
    const normal: Point = inward;
    return normal / splat(length(normal));
}

/// A square on the plane, large enough to cover any map.
fn sheet(plane: Plane) Loop {
    const reach = splat(4 * limits.MAX_MAP_EXTENT_M);
    const helper: Point = if (@abs(plane.normal[0]) < 0.5) .{ 1, 0, 0 } else .{ 0, 1, 0 };
    const crossed = cross(plane.normal, helper);
    const side = crossed / splat(length(crossed)) * reach;
    const up = cross(plane.normal, side);
    const middle = plane.normal * splat(plane.offset);
    assert(@abs(length(plane.normal) - 1) < 1e-9);
    assert(dot(cross(side, up), plane.normal) > 0);
    var loop: Loop = .{};
    for ([_]Point{ middle - side - up, middle + side - up, middle + side + up, middle - side + up }) |corner| loop.add(corner);
    return loop;
}

/// The part of `loop` on the inner side of `plane`.
fn trim(loop: *const Loop, plane: Plane) Loop {
    var out: Loop = .{};
    if (loop.count < 3) return out;
    var inside: u32 = 0;
    const corners = loop.slice();
    for (corners, 0..) |corner, index| {
        const next = corners[(index + 1) % corners.len];
        const here = height(plane, corner);
        const there = height(plane, next);
        if (here < -ON_PLANE_M) inside += 1;
        if (here <= ON_PLANE_M) out.add(corner);
        const crosses = (here > ON_PLANE_M and there < -ON_PLANE_M) or (here < -ON_PLANE_M and there > ON_PLANE_M);
        if (crosses) out.add(corner + (next - corner) * splat(here / (here - there)));
    }
    // A loop lying in the plane survives whole; one that only touches it
    // with an edge or a corner does not.
    if (inside == 0 and out.count < loop.count) return .{};
    if (out.count < 3) return .{};
    assert(out.count <= loop.count + 1);
    return out;
}

fn flipped(plane: Plane) Plane {
    assert(std.math.isFinite(plane.offset));
    assert(length(plane.normal) > 0.5);
    return .{ .normal = -plane.normal, .offset = -plane.offset };
}

/// Add `loop` to `pile`, split along the planes of `cut` where it matters.
/// A loop the cut never touches stays whole.
fn splitAround(pile: *Pile, loop: *const Loop, cut: *const Solid) Error!void {
    assert(loop.count >= 3);
    assert(cut.count >= 6);
    var rest = loop.*;
    for (cut.planes[0..cut.count]) |plane| rest = trim(&rest, plane);
    if (rest.count < 3) return pile.add(loop);

    rest = loop.*;
    for (cut.planes[0..cut.count]) |plane| {
        var above = false;
        for (rest.slice()) |corner| above = above or height(plane, corner) > ON_PLANE_M;
        if (!above) continue;
        const outer = trim(&rest, flipped(plane));
        if (outer.count >= 3) try pile.add(&outer);
        rest = trim(&rest, plane);
    }
    // What is left lies in the cut or flush with one of its faces.
    if (rest.count >= 3) try pile.add(&rest);
}

/// Tiles along each axis. Narrow faces, such as the strips of a curved
/// ceiling, are not divided across their width.
fn divisions(face: *const Loop, size: Point) [3]u32 {
    assert(face.count >= 3);
    var low = face.corners[0];
    var high = low;
    for (face.slice()) |corner| {
        low = @min(low, corner);
        high = @max(high, corner);
    }
    var steps: [3]u32 = undefined;
    const extent: [3]f64 = high - low;
    const whole: [3]f64 = size;
    for (&steps, extent, whole) |*step, span, full| {
        assert(full > 0);
        step.* = if (span > TILE_M) @intFromFloat(@ceil(full / TILE_M)) else 1;
    }
    return steps;
}

fn slab(loop: *const Loop, comptime axis: usize, low: Point, size: Point, steps: [3]u32, index: usize) Loop {
    assert(index < steps[axis]);
    if (steps[axis] == 1) return loop.*;
    if (loop.count < 3) return .{};
    const step = size[axis] / @as(f64, @floatFromInt(steps[axis]));
    const start = low[axis] + step * @as(f64, @floatFromInt(index));
    assert(step > 0);
    var normal: Point = splat(0);
    normal[axis] = 1;
    const below = trim(loop, .{ .normal = normal, .offset = start + step });
    return trim(&below, .{ .normal = -normal, .offset = -start });
}

/// True when every corner turns, so a plain fan has no flat triangles.
fn strictlyConvex(ring: *const Ring, normal: Point) bool {
    assert(ring.count >= 3);
    assert(ring.count <= MAX_RING);
    const points = ring.points[0..ring.count];
    for (points, 0..) |point, index| {
        const before = point - points[(index + points.len - 1) % points.len];
        const after = points[(index + 1) % points.len] - point;
        if (dot(cross(before, after), normal) < 1e-3 * length(before) * length(after)) return false;
    }
    return true;
}

fn leftOf(_: void, a: Point, b: Point) bool {
    return a[0] < b[0];
}

fn centre(points: []const Point) Point {
    assert(points.len >= 3);
    var sum: Point = splat(0);
    for (points) |point| sum += point;
    return sum / splat(@floatFromInt(points.len));
}

fn height(plane: Plane, point: Point) f64 {
    return dot(plane.normal, point) - plane.offset;
}

fn splat(value: f64) Point {
    return @splat(value);
}

fn dot(a: Point, b: Point) f64 {
    return @reduce(.Add, a * b);
}

fn length(a: Point) f64 {
    return @sqrt(dot(a, a));
}

fn cross(a: Point, b: Point) Point {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

fn wide(a: math.Vec3) Point {
    return .{ a.x(), a.y(), a.z() };
}

fn narrow(a: Point) math.Vec3 {
    return math.Vec3.init(@floatCast(a[0]), @floatCast(a[1]), @floatCast(a[2]));
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;
const accel = @import("../core/bvh.zig");
const v = math.Vec3.init;

const Rig = struct {
    carver: Carver,
    vertices: [limits.MAX_CARVE_POINTS]geom.Vertex,
    indices: [limits.MAX_CARVE_POINTS * 3]u32,
    tree: accel.Bvh,
    counts: Counts,

    fn init(wall: *const Wall) !*Rig {
        const self = try testing.allocator.create(Rig);
        errdefer testing.allocator.destroy(self);
        self.counts = try self.carver.carve(wall, &self.vertices, &self.indices);
        accel.initInPlace(&self.tree);
        accel.buildFromMesh(&self.tree, self.vertices[0..self.counts.vertices], self.indices[0..self.counts.indices]);
        return self;
    }

    fn hits(self: *const Rig, from: math.Vec3, to: math.Vec3) bool {
        const way = to.sub(from);
        return accel.traceRay(&self.tree, math.Ray.init(from, way.normalize()), way.length()).hit;
    }
};

/// Two tunnels that cross at one height, a flush doorway, windows that
/// overlap along one sill, a 2 cm partition and a shaft through the roof.
const maze: Wall = .{
    .min = v(-4, 1, 0),
    .max = v(5, 4.4, 3.2),
    .cuts = &.{
        .{ .min = v(-5, 1.8, -1), .max = v(6, 3.6, 2.4), .along = .x, .rise = 0.9 },
        .{ .min = v(-0.9, 0, -1), .max = v(0.9, 5, 2.4), .rise = 0.9 },
        .{ .min = v(2, 0, 1), .max = v(3, 5, 1.9) },
        .{ .min = v(3.02, 0, 1), .max = v(3.7, 5, 1.9) },
        .{ .min = v(3.5, 0, 1), .max = v(4.2, 5, 1.6) },
        .{ .min = v(-0.5, 2.3, 2), .max = v(0.5, 3.1, 4) },
        .{ .min = v(-3.1, 0, 0), .max = v(-2, 2, 2), .rise = 0.3 },
    },
};

/// Where a segment first meets the solid, worked out from intervals on
/// the line alone. It shares no polygon code with the carver.
fn expectedHit(rig: *const Rig, from: Point, way: Point, reach: f64) ?f64 {
    const wall = interval(&rig.carver.solids[0], from, way, reach) orelse return null;
    var t = wall[0];
    for (0..limits.MAX_WALL_CUTS + 1) |_| {
        var moved = false;
        for (rig.carver.solids[1..rig.carver.solid_count]) |*cut| {
            const gap = interval(cut, from, way, reach) orelse continue;
            if (gap[0] <= t and t < gap[1]) {
                t = gap[1];
                moved = true;
            }
        }
        if (t >= wall[1]) return null;
        if (!moved) return t;
    }
    unreachable;
}

fn interval(solid: *const Solid, from: Point, way: Point, reach: f64) ?[2]f64 {
    var enter: f64 = 0;
    var leave = reach;
    for (solid.planes[0..solid.count]) |plane| {
        const speed = dot(plane.normal, way);
        const gap = -height(plane, from);
        if (speed == 0) {
            if (gap < 0) return null;
        } else if (speed < 0) {
            enter = @max(enter, gap / speed);
        } else leave = @min(leave, gap / speed);
    }
    return if (enter < leave) .{ enter, leave } else null;
}

test "carve: every edge is shared by two pieces, so the wall has no cracks" {
    // A gap or overlap leaves a directed edge without its opposite.
    // Compare exact bits: positions that are merely close still leak.
    const rig = try Rig.init(&maze);
    defer testing.allocator.destroy(rig);

    var edges: std.AutoHashMap([6]u32, i32) = .init(testing.allocator);
    defer edges.deinit();

    var volume: f64 = 0;
    for (0..rig.counts.indices / 3) |triangle| {
        var p: [3]Point = undefined;
        for (&p, rig.indices[triangle * 3 ..][0..3]) |*point, index| point.* = wide(rig.vertices[index].position);
        for (0..3) |side| {
            const a: [3]u32 = @bitCast(@as([3]f32, @as(@Vector(3, f32), @floatCast(p[side]))));
            const b: [3]u32 = @bitCast(@as([3]f32, @as(@Vector(3, f32), @floatCast(p[(side + 1) % 3]))));
            (try edges.getOrPutValue(a ++ b, 0)).value_ptr.* += 1;
            (try edges.getOrPutValue(b ++ a, 0)).value_ptr.* -= 1;
        }
        // Signed volume, checked below against the formula.
        volume += dot(p[0], cross(p[1], p[2])) / 6;
        const n = wide(rig.vertices[rig.indices[triangle * 3]].normal);
        const face = cross(p[1] - p[0], p[2] - p[0]);
        if (length(face) > 1e-6) try testing.expect(dot(face, n) > 0);
    }
    var unmatched: u32 = 0;
    var balance = edges.valueIterator();
    while (balance.next()) |value| unmatched += @intFromBool(value.* != 0);
    try testing.expectEqual(0, unmatched);

    // Sum the formula over a fine grid for the volume it should enclose.
    var solid: f64 = 0;
    const cell: Point = .{ 9.0 / 180.0, 3.4 / 68.0, 3.2 / 64.0 };
    for (0..180) |x| for (0..68) |y| for (0..64) |z| {
        const at: Point = .{ @as(f64, @floatFromInt(x)) + 0.5, @as(f64, @floatFromInt(y)) + 0.5, @as(f64, @floatFromInt(z)) + 0.5 };
        if (rig.carver.field(wide(maze.min) + at * cell) < 0) solid += cell[0] * cell[1] * cell[2];
    };
    try testing.expectApproxEqRel(solid, volume, 0.01);
}

test "carve: shots 1 mm either side of every opening agree with the shape" {
    const rig = try Rig.init(&maze);
    defer testing.allocator.destroy(rig);
    const mm = 0.001;
    // Straight through the windows and the partition between them.
    try testing.expect(!rig.hits(v(2 + mm, 0, 1.5), v(2 + mm, 5, 1.5)));
    try testing.expect(rig.hits(v(2 - mm, 0, 1.5), v(2 - mm, 5, 1.5)));
    try testing.expect(!rig.hits(v(2.5, 0, 1 + mm), v(2.5, 5, 1 + mm)));
    try testing.expect(rig.hits(v(2.5, 0, 1 - mm), v(2.5, 5, 1 - mm)));
    try testing.expect(!rig.hits(v(2.5, 0, 1.9 - mm), v(2.5, 5, 1.9 - mm)));
    try testing.expect(rig.hits(v(2.5, 0, 1.9 + mm), v(2.5, 5, 1.9 + mm)));
    try testing.expect(!rig.hits(v(3 - mm, 0, 1.5), v(3 - mm, 5, 1.5)));
    try testing.expect(rig.hits(v(3.01, 0, 1.5), v(3.01, 5, 1.5)));
    // The curve strays at most 2 mm inward from a true half circle.
    for (0..19) |step| {
        const angle = std.math.pi * (@as(f32, @floatFromInt(step)) + 0.5) / 19.0;
        for ([_]f32{ 0.9 - 3 * mm, 0.9 + mm }, [_]bool{ false, true }) |radius, blocked| {
            const across = radius * @cos(angle);
            const up = 1.5 + radius * @sin(angle);
            try testing.expectEqual(blocked, rig.hits(v(-6, 2.7 + across, up), v(-3.2, 2.7 + across, up)));
        }
    }
}

test "carve: a moving player's shots land where the shape says they should" {
    // Walk an eye around and through the wall, aiming at random points in
    // it, as someone peeking the openings would. Skip shots that pass
    // within 0.1 mm of an edge, where rounding may decide either way.
    const random = @import("../core/rng.zig");
    const rig = try Rig.init(&maze);
    defer testing.allocator.destroy(rig);
    var state = random.init(0xCA54ED);
    var hits: u32 = 0;
    var misses: u32 = 0;
    var wrong: u32 = 0;
    for (0..60_000) |shot| {
        const turn = @as(f32, @floatFromInt(shot)) * 0.0007;
        const eye: Point = if (shot % 3 == 0)
            .{ -5 + 11 * (0.5 + 0.5 * @sin(turn)), 2.7, 1.6 }
        else
            .{ 0.5 + 8 * @cos(turn), 2.7 + 6 * @sin(turn), 1.6 };
        if (rig.carver.field(eye) < 0) continue;
        const target: Point = .{
            random.next_range_f32(&state, -4.5, 5.5),
            random.next_range_f32(&state, 0.5, 4.9),
            random.next_range_f32(&state, 0.05, 3.4),
        };
        const way = (target - eye) / splat(length(target - eye));
        const side = splat(WELD_M);
        const expected = expectedHit(rig, eye, way, 30);
        const beside = [2]?f64{ expectedHit(rig, eye + side, way, 30), expectedHit(rig, eye - side, way, 30) };
        if ((beside[0] == null) != (beside[1] == null) or (beside[0] == null) != (expected == null)) continue;
        if (expected) |t| if (@abs(beside[0].? - beside[1].?) > 0.05 or t < 1e-3) continue;

        const actual = accel.traceRay(&rig.tree, math.Ray.init(narrow(eye), narrow(way)), 30);
        if (expected) |t| {
            hits += 1;
            if (!actual.hit or @abs(actual.t - t) > 0.002) wrong += 1;
        } else {
            misses += 1;
            if (actual.hit) wrong += 1;
        }
    }
    try testing.expect(hits > 10_000);
    try testing.expect(misses > 1_000);
    try testing.expectEqual(0, wrong);
}

test "carve: a wall with nothing left is rejected" {
    const carver = try testing.allocator.create(Rig);
    defer testing.allocator.destroy(carver);
    const gone: Wall = .{ .min = v(0, 0, 0), .max = v(1, 1, 1), .cuts = &.{.{ .min = v(-1, -1, -1), .max = v(2, 2, 2) }} };
    try testing.expectError(error.DegenerateBrush, carver.carver.carve(&gone, &carver.vertices, &carver.indices));
    const small: Wall = .{ .min = v(0, 0, 0), .max = v(1, 1, 1), .cuts = &.{} };
    try testing.expectError(error.TooManyVertices, carver.carver.carve(&small, carver.vertices[0..8], &carver.indices));
}
