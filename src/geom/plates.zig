//! Bakes flat-plate models: lists of tapered boxes turned into triangles.
//!
//! The runner (`bot_proxy.zig`) and the rifle (`rifle.zig`) are both built
//! this way. Every box has its own 24 vertices. Unshared corners give each
//! face one normal, which is the flat-plate look, and a shader can find a
//! vertex's box from its index alone.
//!
//! Model space: +X is forward, +Y is left, +Z is up.

const std = @import("std");
const assert = std.debug.assert;

const math = @import("../core/math.zig");
const mesh = @import("../core/mesh.zig");

pub const PIECE_VERTS: u32 = 24;
pub const PIECE_INDICES: u32 = 36;

/// How much of a piece's direction may be sideways. Its halves are measured
/// against that axis, so a piece straight along it has no up.
pub const SIDEWAYS_MAX: f32 = 0.95;

/// A box from `from` to `to`. Each end has its own half sizes: first the
/// extent across the model's front-to-back plane, then sideways. For a box
/// that points forward these are its half height and half width.
///
/// `Material` and `Joint` are the model's own enums. Their value 0 is the
/// default, and the shader reads them from `normal.w` and `position.w`.
pub fn Piece(comptime Material: type, comptime Joint: type) type {
    return struct {
        from: [3]f32,
        to: [3]f32,
        from_half: [2]f32,
        to_half: [2]f32,
        /// Turns the box about its own length.
        roll: f32 = 0,
        /// Shades the two faces across from each other as parts of a cylinder,
        /// so the edges between the boxes of a round rod do not show.
        round: bool = false,
        material: Material = @fromBackingInt(0),
        joint: Joint = @fromBackingInt(0),
    };
}

/// A rod in the place of `core`, whose halves are the radii to its flat
/// sides. Boxes through one axis, each as wide as one side, fill a polygon
/// with twice as many sides exactly, so rods need no new shape.
pub fn rod(comptime box_count: u32, core: anytype) [box_count]@TypeOf(core) {
    comptime assert(box_count >= 2);
    assert(core.from_half[0] == core.from_half[1]);
    assert(core.to_half[0] == core.to_half[1]);
    const side = @tan(std.math.pi / @as(f32, 2 * box_count));
    var boxes: [box_count]@TypeOf(core) = @splat(core);
    for (&boxes, 0..) |*box, index| {
        box.from_half[1] *= side;
        box.to_half[1] *= side;
        box.roll = @as(f32, @floatFromInt(index)) * std.math.pi / @as(f32, box_count);
    }
    return boxes;
}

/// Slices into `.rodata` after evaluation.
pub const Mesh = struct {
    vertices: []const mesh.Vertex,
    indices: []const u32,
};

/// Build a mesh at comptime.
pub inline fn bake(comptime pieces: anytype) Mesh {
    @setEvalBranchQuota(400_000);
    var vertices: [pieces.len * PIECE_VERTS]mesh.Vertex = undefined;
    var indices: [pieces.len * PIECE_INDICES]u32 = undefined;
    bakeInto(pieces, &vertices, &indices);
    const vertices_const = vertices;
    const indices_const = indices;
    return .{ .vertices = &vertices_const, .indices = &indices_const };
}

/// Write the triangles of `pieces`. They wind CCW seen from outside, to
/// match the back-face culling of the passes that draw them.
pub fn bakeInto(pieces: anytype, vertices: []mesh.Vertex, indices: []u32) void {
    assert(vertices.len == pieces.len * PIECE_VERTS);
    assert(indices.len == pieces.len * PIECE_INDICES);
    for (pieces, 0..) |piece, index| {
        vertices[index * PIECE_VERTS ..][0..PIECE_VERTS].* = boxVertices(piece);
        for (0..PIECE_VERTS / 4) |face| {
            const base: u32 = @intCast(index * PIECE_VERTS + face * 4);
            indices[index * PIECE_INDICES + face * 6 ..][0..6].* = .{ base, base + 1, base + 2, base, base + 2, base + 3 };
        }
    }
}

/// Four vertices for each of six faces. Vertices 0 and 6 are opposite
/// corners, so their midpoint is the piece's centre.
pub fn boxVertices(piece: anytype) [PIECE_VERTS]mesh.Vertex {
    const from = math.Vec3.init(piece.from[0], piece.from[1], piece.from[2]);
    const to = math.Vec3.init(piece.to[0], piece.to[1], piece.to[2]);
    assert(to.sub(from).length() > 0.001);
    const along = to.sub(from).normalize();
    // No piece runs straight sideways, so this cross never vanishes.
    assert(@abs(along.y()) < SIDEWAYS_MAX);
    const level = math.Vec3.y_axis.cross(along).normalize();
    const across = level.scale(@cos(piece.roll)).add(along.cross(level).scale(@sin(piece.roll)));
    const sideways = along.cross(across);

    const a = ring(from, across, sideways, piece.from_half);
    const b = ring(to, across, sideways, piece.to_half);
    const faces = [6][4]math.Vec3{
        .{ a[0], a[3], a[2], a[1] },
        .{ b[0], b[1], b[2], b[3] },
        .{ a[0], a[1], b[1], b[0] },
        .{ a[1], a[2], b[2], b[1] },
        .{ a[2], a[3], b[3], b[2] },
        .{ a[3], a[0], b[0], b[3] },
    };
    var out: [PIECE_VERTS]mesh.Vertex = undefined;
    for (faces, 0..) |face, index| {
        var normal = face[2].sub(face[0]).cross(face[3].sub(face[1])).normalize();
        normal.v[3] = @floatFromInt(@backingInt(piece.material));
        // Faces 2 and 4 of a rod's box lie inside the rod. Pixels of them used
        // to show through its ends, so they shrink to a point.
        const buried = piece.round and (index == 2 or index == 4);
        for (face, 0..) |corner, k| {
            var position = if (buried) face[0] else corner;
            position.v[3] = @floatFromInt(@backingInt(piece.joint));
            out[index * 4 + k] = .{ .position = position, .normal = normal };
            // Faces 3 and 5 are the outer ones of a rod's box. Their first two
            // corners are at `from`.
            if (piece.round and (index == 3 or index == 5)) {
                out[index * 4 + k].normal = roundNormal(normal, along, corner.sub(if (k < 2) from else to));
            }
        }
    }
    return out;
}

/// The normal of a cone at a corner `spoke` away from its axis. It leans along
/// the axis as much as the flat face does, and keeps the material in `w`.
fn roundNormal(flat: math.Vec3, along: math.Vec3, spoke: math.Vec3) math.Vec3 {
    const lean = flat.dot(along);
    assert(@abs(lean) < 1);
    assert(spoke.length() > 0);
    var out = spoke.normalize().scale(@sqrt(1 - lean * lean)).add(along.scale(lean));
    out.v[3] = flat.v[3];
    return out;
}

/// The four corners of one end, CCW seen from the far end's side.
fn ring(centre: math.Vec3, across: math.Vec3, sideways: math.Vec3, half: [2]f32) [4]math.Vec3 {
    assert(half[0] > 0);
    assert(half[1] > 0);
    const u = across.scale(half[0]);
    const v = sideways.scale(half[1]);
    return .{
        centre.sub(u).sub(v),
        centre.add(u).sub(v),
        centre.add(u).add(v),
        centre.sub(u).add(v),
    };
}

test "a round rod is a cylinder to the eye: its sides meet without an edge" {
    // Checks a cone, because a straight tube would hide a normal that forgets
    // the slope. Its radius grows by 1 over a length of 2.
    const Paint = enum(u8) { plain = 0, other = 1 };
    const boxes = rod(12, Piece(Paint, Paint){
        .from = .{ 0, 0, 0 },
        .to = .{ 2, 0, 0 },
        .from_half = @splat(1),
        .to_half = @splat(2),
        .round = true,
        .material = .other,
    });
    var sides: u32 = 0;
    for (boxes) |box| {
        const vertices = boxVertices(box);
        for (0..6) |face| {
            const corners = vertices[face * 4 ..][0..4];
            // The other two long faces lie inside the rod.
            const middle = corners[0].position.add(corners[2].position).scale(0.5);
            if (@abs(middle.x() - 1) > 0.01 or @abs(@sqrt(middle.y() * middle.y() + middle.z() * middle.z()) - 1.5) > 0.01) continue;
            sides += 1;
            for (corners) |corner| {
                const at = corner.position;
                const radius = @sqrt(at.y() * at.y() + at.z() * at.z());
                try std.testing.expectApproxEqRel(1 + at.x() / 2, radius, 0.01);
                const across = 2.0 / @sqrt(5.0);
                try std.testing.expectApproxEqAbs(-1.0 / @sqrt(5.0), corner.normal.x(), 1e-3);
                try std.testing.expectApproxEqAbs(at.y() / radius * across, corner.normal.y(), 1e-3);
                try std.testing.expectApproxEqAbs(at.z() / radius * across, corner.normal.z(), 1e-3);
                try std.testing.expectEqual(1, corner.normal.v[3]);
            }
        }
    }
    try std.testing.expectEqual(24, sides);
}
