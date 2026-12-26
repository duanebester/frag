//! Pieces added to a map during play, and taken away again.
//!
//! A map that allows it keeps a few empty slots: pieces whose blocks lie
//! folded away inside the floor from the start. Adding something writes its
//! shape into a free slot, under the floor, and lets it rise like any other
//! moving piece. Taking it away sinks it, and the slot is free again. So
//! nothing is ever allocated, and the map keeps the same number of
//! vertices, triangles and pieces throughout.
//!
//! Every block has the vertices of a box, whatever it looks like. That is
//! why a ramp here has a short skirt that stays in the floor: without one,
//! two of its sides would have triangles without an area.

const std = @import("std");
const assert = std.debug.assert;

const bake = @import("bake.zig");
const canvases = @import("canvas.zig");
const geom = @import("comptime.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");

const Vec3 = math.Vec3;
const v = Vec3.init;

pub const BLOCK_VERTICES: u32 = 24;
pub const BLOCK_INDICES: u32 = 36;
pub const SLOT_VERTICES: u32 = limits.MAX_ADDITION_BLOCKS * BLOCK_VERTICES;
/// What waits below the floor lies this far under it.
const SUNK_M: f32 = 0.02;
const SKIRT_M: f32 = 0.3;
/// Two things this close only touch.
const TOUCH_M: f32 = 0.02;
/// Thinner blocks would let a fast body through.
const THIN_M: f32 = 0.1;
/// How closely a search for room looks.
const WISH_STEP_M: f32 = 0.5;
/// Where a piece lets someone off the map, so does one a step away.
const AVOID_M: f32 = 1.4;
/// Folded blocks are cubes this big. It fits inside the thinnest block.
const FOLDED_M: f32 = 0.05;

comptime {
    // Room for drawing holds whole triangles, or everything behind it shifts.
    assert(limits.MAX_ADDITION_INDICES % 3 == 0);
    assert(limits.MAX_ADDITION_PATCHES >= 26 * limits.MAX_ADDITION_BLOCKS);
}

/// Why something cannot be added or taken away.
pub const Refusal = enum {
    /// Not a shape that can be built.
    shape,
    /// Outside the map.
    outside,
    /// Where a side comes to life.
    base,
    /// Something stands there, or would when a part of the map moves.
    blocked,
    /// Every slot is in use, or the one to take away is empty.
    slots,
    /// Someone could leave the map.
    escape,
    /// Someone could get stuck, or part of the map could not be reached.
    trap,
};

pub const Addition = struct {
    /// Boxes and wedges, described where they stand once they are up.
    blocks: [limits.MAX_ADDITION_BLOCKS]bake.BrushDesc,
    count: u32,
    /// As in `bake.Piece`.
    sheds: Vec3 = Vec3.zero,
    /// What to call it, if it is a ready-made one.
    shape: ?Shape = null,

    /// The middle of the floor it covers.
    pub fn middle(self: *const Addition) Vec3 {
        assert(self.count > 0);
        assert(self.count <= self.blocks.len);
        var bounds = boundsOf(&self.blocks[0]);
        for (self.blocks[1..self.count]) |*block| {
            const other = boundsOf(block);
            bounds = bounds.expand(other.min).expand(other.max);
        }
        const centre = bounds.min.add(bounds.max).scale(0.5);
        return v(centre.x(), centre.y(), 0);
    }

    pub fn top(self: *const Addition) f32 {
        assert(self.count > 0);
        var highest: f32 = 0;
        for (self.blocks[0..self.count]) |*block| highest = @max(highest, boundsOf(block).max.z());
        assert(highest > 0);
        return highest;
    }

    /// How far it comes up out of the floor.
    pub fn rise(self: *const Addition) f32 {
        const height = self.top() + SUNK_M;
        assert(height > SUNK_M);
        assert(std.math.isFinite(height));
        return height;
    }

    /// Its collision vertices, under the floor where it waits. The unused
    /// blocks fold away inside the first one.
    pub fn write(self: *const Addition, out: *[SLOT_VERTICES]geom.Vertex) void {
        assert(self.count > 0);
        assert(self.count <= self.blocks.len);
        const down = v(0, 0, -self.rise());
        for (0..limits.MAX_ADDITION_BLOCKS) |index| {
            const used = index < self.count;
            const mesh = if (used) blockMesh(&self.blocks[index]) else folded(insideOf(&self.blocks[0]));
            const material = if (used) materialOf(&self.blocks[index]) else .plain;
            for (out[index * BLOCK_VERTICES ..][0..BLOCK_VERTICES], mesh.vertices) |*vertex, built| {
                vertex.* = .{ .position = built.position.add(down), .normal = built.normal };
                vertex.normal.v[3] = @floatFromInt(@backingInt(material));
            }
        }
    }

    /// Why it cannot stand on `map`, as far as that shows without trying it
    /// out. `corners` are each piece's far corners as built, and `layout` is
    /// how the map stands. Errs on the side of refusing.
    pub fn misfit(self: *const Addition, map: *const geom.BakedMap, corners: []const [2]Vec3, layout: *const geom.Layout) ?Refusal {
        assert(corners.len == map.pieces.len);
        assert(map.indices.len % 3 == 0);
        if (!self.wellFormed()) return .shape;
        for (self.blocks[0..self.count]) |*block| {
            const path = pathOf(block);
            if (path.min.x() < map.bounds_min.x() or path.min.y() < map.bounds_min.y()) return .outside;
            if (path.max.x() > map.bounds_max.x() or path.max.y() > map.bounds_max.y()) return .outside;
            for (map.zones) |*zone| if (map.isBase(zone)) {
                const over_x = path.min.x() < zone.bounds_max.x() and path.max.x() > zone.bounds_min.x();
                if (over_x and path.min.y() < zone.bounds_max.y() and path.max.y() > zone.bounds_min.y()) return .base;
            };
            for (map.updrafts) |column| if (overlap(path, column)) return .blocked;
            if (meetsMesh(path, map) or meetsPieces(path, map.pieces, corners, layout)) return .blocked;
        }
        return null;
    }

    fn wellFormed(self: *const Addition) bool {
        if (self.count == 0 or self.count > self.blocks.len) return false;
        const sheds = self.sheds.length();
        if (!std.math.isFinite(sheds) or (sheds != 0 and @abs(sheds - 1) > 1e-3)) return false;
        var drawn: u32 = 0;
        for (self.blocks[0..self.count]) |*block| {
            if (block.* != .box and block.* != .wedge) return false;
            bake.validateBrush(block.*) catch return false;
            const bounds = boundsOf(block);
            const size = bounds.max.sub(bounds.min);
            if (@min(size.x(), @min(size.y(), size.z())) < THIN_M) return false;
            if (@max(size.x(), size.y()) > limits.MAX_ADDITION_SPAN_M) return false;
            if (bounds.min.z() < 0 or bounds.max.z() > limits.MAX_ADDITION_HEIGHT_M) return false;
            drawn += canvases.boxVerticesMax(size);
        }
        return drawn <= limits.MAX_ADDITION_VERTICES;
    }
};

/// A shape somewhere on a stretch of floor, for those who know what they
/// want but not where it fits.
pub const Wish = struct {
    shape: Shape,
    facing: geom.RisingAxis,
    /// Its middle has to lie between these.
    low: Vec3,
    high: Vec3,
    /// Middles too close to where the shape has failed before.
    avoid: [limits.MAX_WISH_AVOIDED]Vec3 = undefined,
    avoid_count: u32 = 0,

    /// The one nearest to the middle of that floor for which there is room,
    /// or null. The arguments are those of `misfit`. It may look at hundreds
    /// of spots, which takes milliseconds.
    pub fn nearest(self: *const Wish, map: *const geom.BakedMap, corners: []const [2]Vec3, layout: *const geom.Layout) ?Addition {
        assert(self.low.x() <= self.high.x());
        assert(self.low.y() <= self.high.y());
        const goal = self.low.add(self.high).scale(0.5);
        const lean = self.shape.at(Vec3.zero, self.facing).middle();
        const columns: u32 = @intFromFloat((self.high.x() - self.low.x()) / WISH_STEP_M);
        const rows: u32 = @intFromFloat((self.high.y() - self.low.y()) / WISH_STEP_M);
        assert(columns < limits.MAX_WISH_SPOTS);
        assert(rows < limits.MAX_WISH_SPOTS);
        var best: ?Addition = null;
        var best_distance = std.math.inf(f32);
        for (0..rows + 1) |row| for (0..columns + 1) |column| {
            const at = v(self.low.x() + @as(f32, @floatFromInt(column)) * WISH_STEP_M, self.low.y() + @as(f32, @floatFromInt(row)) * WISH_STEP_M, 0);
            const distance = v(at.x() - goal.x(), at.y() - goal.y(), 0).length();
            if (distance >= best_distance or self.avoided(at)) continue;
            const what = self.shape.at(at.sub(lean), self.facing);
            if (what.misfit(map, corners, layout) != null) continue;
            best = what;
            best_distance = distance;
        };
        return best;
    }

    fn avoided(self: *const Wish, at: Vec3) bool {
        assert(self.avoid_count <= self.avoid.len);
        assert(at.z() == 0);
        for (self.avoid[0..self.avoid_count]) |spot| if (spot.sub(at).length() < AVOID_M) return true;
        return false;
    }
};

/// An addition and where it goes.
pub const Filling = struct { slot: u32, what: Addition };

/// Everything a block passes through on its way up from the floor, shrunk a
/// little so that it may stand flush against what is there.
fn pathOf(block: *const bake.BrushDesc) math.AABB {
    const bounds = boundsOf(block);
    assert(bounds.min.x() < bounds.max.x());
    assert(bounds.max.z() > THIN_M * 0.5);
    return .{
        .min = v(bounds.min.x() + TOUCH_M, bounds.min.y() + TOUCH_M, TOUCH_M),
        .max = v(bounds.max.x() - TOUCH_M, bounds.max.y() - TOUCH_M, bounds.max.z() - TOUCH_M),
    };
}

/// Whether something solid of the map as it stands is in the way. Boxes
/// around triangles are enough: nothing useful fits under a ramp.
fn meetsMesh(path: math.AABB, map: *const geom.BakedMap) bool {
    assert(map.indices.len > 0);
    assert(path.min.z() > 0);
    // No surface may cross the path, but it could still lie wholly inside a
    // solid. A line straight up then leaves more solids than it enters. It
    // starts off centre, to miss the edges that symmetric shapes have there.
    const start = path.min.add(path.max.sub(path.min).scale(0.4871));
    var depth: i32 = 0;
    for (0..@divExact(map.indices.len, 3)) |triangle| {
        const index = map.indices[triangle * 3 ..][0..3];
        const corner = [3]Vec3{ map.vertices[index[0]].position, map.vertices[index[1]].position, map.vertices[index[2]].position };
        const bounds = math.AABB.fromPoint(corner[0]).expand(corner[1]).expand(corner[2]);
        if (overlap(path, bounds)) return true;
        // Past the test above, a triangle over the start is all above the path or all below it.
        if (bounds.min.z() >= path.max.z()) depth += crossing(&corner, start);
    }
    return depth > 0;
}

/// 1 where a line straight up through `start` leaves a solid through this
/// triangle, -1 where it enters one, 0 where it misses.
fn crossing(corner: *const [3]Vec3, start: Vec3) i32 {
    assert(start.isFinite());
    assert(corner[0].isFinite());
    var left: u32 = 0;
    var right: u32 = 0;
    for (0..3) |index| {
        const a = corner[index];
        const b = corner[(index + 1) % 3];
        const side = (b.x() - a.x()) * (start.y() - a.y()) - (b.y() - a.y()) * (start.x() - a.x());
        left += @intFromBool(side > 0);
        right += @intFromBool(side < 0);
    }
    // Wound counter-clockwise from above means it faces up.
    return if (left == 3) 1 else if (right == 3) -1 else 0;
}

/// Whether a moving part is in the way in any of its states, not only the
/// one it is in: it may move there later.
fn meetsPieces(path: math.AABB, pieces: []const geom.Piece, corners: []const [2]Vec3, layout: *const geom.Layout) bool {
    assert(pieces.len == corners.len);
    assert(path.min.z() > 0);
    for (pieces, corners) |*piece, corner| {
        // An empty slot lies in the floor.
        if (piece.slot() != null and layout[piece.part] == 0) continue;
        var bounds: math.AABB = .{ .min = corner[0].add(piece.offsets[0]), .max = corner[1].add(piece.offsets[0]) };
        for (piece.offsets[1..]) |offset| bounds = bounds.expand(corner[0].add(offset)).expand(corner[1].add(offset));
        if (overlap(path, bounds)) return true;
    }
    return false;
}

fn overlap(a: math.AABB, b: math.AABB) bool {
    assert(a.min.x() <= a.max.x());
    assert(b.min.x() <= b.max.x());
    if (a.min.x() >= b.max.x() or a.max.x() <= b.min.x()) return false;
    if (a.min.y() >= b.max.y() or a.max.y() <= b.min.y()) return false;
    return a.min.z() < b.max.z() and a.max.z() > b.min.z();
}

fn boundsOf(block: *const bake.BrushDesc) math.AABB {
    const bounds: math.AABB = switch (block.*) {
        .box => |b| .{ .min = b.min, .max = b.max },
        .wedge => |w| .{ .min = w.min, .max = w.max },
        else => unreachable, // `wellFormed` lets nothing else through.
    };
    assert(bounds.min.x() < bounds.max.x());
    assert(bounds.min.z() < bounds.max.z());
    return bounds;
}

fn materialOf(block: *const bake.BrushDesc) bake.Material {
    return switch (block.*) {
        .box => |b| b.material,
        .wedge => |w| w.material,
        else => unreachable, // `wellFormed` lets nothing else through.
    };
}

fn blockMesh(block: *const bake.BrushDesc) geom.BoxMesh {
    const w = switch (block.*) {
        .box => |b| return geom.boxMesh(b.min, b.max),
        .wedge => |w| w,
        else => unreachable, // `wellFormed` lets nothing else through.
    };
    var mesh = geom.boxMesh(w.min.sub(v(0, 0, SKIRT_M)), w.max);
    const size = w.max.sub(w.min);
    const uphill = wayOf(w.rising_axis);
    const run = @abs(uphill.x()) * size.x() + @abs(uphill.y()) * size.y();
    const slope = uphill.scale(-size.z()).add(v(0, 0, run)).normalize();
    const middle = w.min.add(w.max).scale(0.5);
    for (&mesh.vertices) |*vertex| {
        if (vertex.normal.z() > 0.5) vertex.normal = slope;
        const low_side = vertex.position.sub(middle).dot(uphill) < 0;
        if (low_side and vertex.position.z() == w.max.z()) vertex.position = v(vertex.position.x(), vertex.position.y(), w.min.z());
    }
    assert(run > 0);
    assert(slope.z() > 0);
    return mesh;
}

/// A spot well inside a block.
fn insideOf(block: *const bake.BrushDesc) Vec3 {
    const bounds = boundsOf(block);
    const middle = bounds.min.add(bounds.max).scale(0.5);
    assert(middle.isFinite());
    // Under a slope only the skirt is sure to be solid.
    return if (block.* == .wedge) v(middle.x(), middle.y(), bounds.min.z() - SKIRT_M * 0.5) else middle;
}

fn folded(middle: Vec3) geom.BoxMesh {
    comptime assert(FOLDED_M < THIN_M);
    assert(middle.isFinite());
    const half: Vec3 = @as(Vec3, v(FOLDED_M, FOLDED_M, FOLDED_M)).scale(0.5);
    return geom.boxMesh(middle.sub(half), middle.add(half));
}

/// Where the blocks of an empty slot lie: inside the map's floor, so that
/// nothing ever touches them. They keep apart, for the sake of the tree.
pub fn parked(floor: math.AABB, slot: u32, block: u32) bake.BrushDesc {
    assert(slot < limits.MAX_ADDITIONS);
    assert(block < limits.MAX_ADDITION_BLOCKS);
    const middle = floor.min.add(floor.max).scale(0.5);
    const spot = middle.add(v(0.2 * @as(f32, @floatFromInt(slot)), 0.2 * @as(f32, @floatFromInt(block)), 0));
    const half: Vec3 = @as(Vec3, v(FOLDED_M, FOLDED_M, FOLDED_M)).scale(0.5);
    return .{ .box = .{ .min = spot.sub(half), .max = spot.add(half) } };
}

pub fn wayOf(axis: geom.RisingAxis) Vec3 {
    const way = switch (axis) {
        .x => v(1, 0, 0),
        .y => v(0, 1, 0),
        .minus_x => v(-1, 0, 0),
        .minus_y => v(0, -1, 0),
    };
    assert(way.lengthSquared() == 1);
    assert(way.z() == 0);
    return way;
}

// =============================================================================
// Ready-made shapes
// =============================================================================

/// Heights follow `docs/MAP_DESIGN.md`.
pub const Shape = enum {
    /// Shoot over it or hide behind it.
    cover,
    /// Blocks the view, and nobody gets on top.
    wall,
    /// Two jumps up.
    steps,
    ramp,
    /// A deck at the height of Skyline's.
    bridge,

    pub fn next(self: Shape) Shape {
        const count = @typeInfo(Shape).@"enum".field_names.len;
        comptime assert(count > 1);
        assert(@backingInt(self) < count);
        return @fromBackingInt(@intCast((@as(u32, @backingInt(self)) + 1) % count));
    }

    /// The shape on the floor at `spot`, as put there by someone who looks
    /// along `facing`. Long ones run away from them.
    pub fn at(self: Shape, spot: Vec3, facing: geom.RisingAxis) Addition {
        assert(spot.isFinite());
        const to: Site = .{ .spot = v(spot.x(), spot.y(), 0), .facing = facing };
        var what: Addition = switch (self) {
            .cover => made(&.{to.box(.{ -0.3, 0.3 }, 1.3, .{ 0, 1.1 }, .plain)}),
            .wall => wall: {
                // Its slanted top sheds people toward whoever put it there.
                var wall = made(&.{ to.box(.{ -0.2, 0.2 }, 1.7, .{ 0, 2.4 }, .plain), to.ramp(.{ -0.2, 0.2 }, 1.7, .{ 2.4, 3 }) });
                wall.sheds = wayOf(facing).neg();
                break :wall wall;
            },
            // Yellow marks a way up.
            .steps => made(&.{
                to.box(.{ 0, 1.3 }, 1.2, .{ 0, 0.98 }, .plain), to.box(.{ 0, 1.3 }, 1.2, .{ 0.98, 1.1 }, .runner),
                to.box(.{ 1.3, 3 }, 1.2, .{ 0, 2.08 }, .plain), to.box(.{ 1.3, 3 }, 1.2, .{ 2.08, 2.2 }, .runner),
            }),
            .ramp => made(&.{ to.ramp(.{ 0, 3.6 }, 1.2, .{ 0, 1.4 }), to.box(.{ 3.6, 5 }, 1.2, .{ 0, 1.4 }, .plain) }),
            .bridge => made(&.{
                to.box(.{ 0, 4.5 }, 1.1, .{ 3.2, 3.6 }, .plain),
                to.box(.{ 0.3, 0.7 }, 0.8, .{ 0, 3.2 }, .plain),
                to.box(.{ 3.8, 4.2 }, 0.8, .{ 0, 3.2 }, .plain),
            }),
        };
        what.shape = self;
        return what;
    }
};

fn made(blocks: []const bake.BrushDesc) Addition {
    assert(blocks.len > 0);
    assert(blocks.len <= limits.MAX_ADDITION_BLOCKS);
    // The rest are never read, but a copy of the first beats garbage.
    var all: Addition = .{ .blocks = @splat(blocks[0]), .count = @intCast(blocks.len) };
    @memcpy(all.blocks[0..blocks.len], blocks);
    return all;
}

const Site = struct {
    spot: Vec3,
    facing: geom.RisingAxis,

    /// From `ahead[0]` to `ahead[1]` metres on, `aside` to either side.
    fn bounds(self: *const Site, ahead: [2]f32, aside: f32, height: [2]f32) math.AABB {
        assert(ahead[0] < ahead[1]);
        assert(height[0] < height[1]);
        const way = wayOf(self.facing);
        const across = v(-way.y(), way.x(), 0).scale(aside);
        const near = self.spot.add(way.scale(ahead[0])).add(across);
        const far = self.spot.add(way.scale(ahead[1])).sub(across);
        const flat = math.AABB.fromPoint(near).expand(far);
        return .{ .min = flat.min.add(v(0, 0, height[0])), .max = flat.max.add(v(0, 0, height[1])) };
    }

    fn box(self: *const Site, ahead: [2]f32, aside: f32, height: [2]f32, material: bake.Material) bake.BrushDesc {
        const b = self.bounds(ahead, aside, height);
        assert(b.min.x() < b.max.x());
        assert(b.min.y() < b.max.y());
        return .{ .box = .{ .min = b.min, .max = b.max, .material = material } };
    }

    fn ramp(self: *const Site, ahead: [2]f32, aside: f32, height: [2]f32) bake.BrushDesc {
        const b = self.bounds(ahead, aside, height);
        assert(b.min.x() < b.max.x());
        assert(b.min.y() < b.max.y());
        return .{ .wedge = .{ .min = b.min, .max = b.max, .rising_axis = self.facing } };
    }
};

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "addition: every block is a closed solid, facing out, in every direction" {
    // The faces of a closed solid, each scaled by its area, cancel out. A
    // side wound the wrong way, a hole or a wrong slope breaks that. The
    // volume catches a solid that is closed but inside out.
    for (std.enums.values(Shape)) |shape| for (std.enums.values(geom.RisingAxis)) |facing| {
        const what = shape.at(v(3, -4, 0), facing);
        for (what.blocks[0..what.count]) |*block| {
            const mesh = blockMesh(block);
            var total = Vec3.zero;
            var volume: f32 = 0;
            for (0..mesh.indices.len / 3) |triangle| {
                const corner = mesh.indices[triangle * 3 ..][0..3];
                const a = mesh.vertices[corner[0]].position;
                const b = mesh.vertices[corner[1]].position;
                const c = mesh.vertices[corner[2]].position;
                const area = b.sub(a).cross(c.sub(a)).scale(0.5);
                try testing.expect(area.length() > 1e-3);
                try testing.expectApproxEqAbs(@as(f32, 1), area.normalize().dot(mesh.vertices[corner[0]].normal), 1e-3);
                total = total.add(area);
                volume += a.dot(b.cross(c)) / 6;
            }
            const bounds = boundsOf(block);
            const size = bounds.max.sub(bounds.min);
            const floor = size.x() * size.y();
            const expected = if (block.* == .wedge) floor * (size.z() * 0.5 + SKIRT_M) else floor * size.z();
            try testing.expectApproxEqAbs(@as(f32, 0), total.length(), 1e-3);
            try testing.expectApproxEqAbs(expected, volume, 1e-2);
        }
    };
}
