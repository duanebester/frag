//! Bot/peer render proxy: an armoured runner built from flat plates.
//!
//! `gfx/peers.zig` draws this mesh once per visible peer. Hitscan tests
//! the two cylinders in `geom/figure.zig`, not these plates, so the body
//! must stay inside them: every plate you can see belongs to a volume you
//! can hit, and only plates above the seam sit in the head volume.
//!
//! Model space: z = 0 is the capsule centre (= `Player.position`), the
//! figure faces +X and its left side is +Y.
//!
//! Each piece is a tapered box with its own 24 vertices, for two reasons.
//! Unshared corners give every face one normal, which is the flat-plate
//! look. And `peers.metal` can find a vertex's piece from its index alone,
//! which is how a killed bot flies apart without a second mesh.

const std = @import("std");

const figure = @import("figure.zig");
const plates = @import("plates.zig");

// =============================================================================
// Model-space heights
// =============================================================================

const FEET_Z: f32 = -figure.PLAYER_HEIGHT / 2.0;
const CROWN_Z: f32 = figure.PLAYER_HEIGHT / 2.0;
/// Where the body cylinder ends and the head cylinder begins.
const SEAM_Z: f32 = FEET_Z + figure.BODY_HEIGHT_M;

/// Joints the shader swings the legs about.
pub const HIP_Z: f32 = -0.04;
pub const KNEE_Z: f32 = -0.44;

// =============================================================================
// Pieces
// =============================================================================

/// Written to `normal.w`; `peers.metal` repeats the values.
const Material = enum(u8) { suit = 0, accent = 1, visor = 2 };

/// Written to `position.w`. The sign picks the leg, so the two swing in
/// opposite directions; a shin also bends at the knee.
const Joint = enum(i8) { none = 0, left_thigh = 1, right_thigh = -1, left_shin = 2, right_shin = -2 };

const Piece = plates.Piece(Material, Joint);

const centre_pieces = [_]Piece{
    // Hips, waist and chest widen upward into a runner's V shape.
    .{ .from = .{ 0, 0, -0.10 }, .to = .{ 0, 0, 0.07 }, .from_half = .{ 0.09, 0.12 }, .to_half = .{ 0.11, 0.155 } },
    .{ .from = .{ 0, 0, 0.07 }, .to = .{ 0, 0, 0.22 }, .from_half = .{ 0.085, 0.115 }, .to_half = .{ 0.10, 0.14 } },
    .{ .from = .{ 0, 0, 0.21 }, .to = .{ 0, 0, 0.50 }, .from_half = .{ 0.11, 0.15 }, .to_half = .{ 0.12, 0.215 } },
    // Chest plate and backpack.
    .{ .from = .{ 0.125, 0, 0.26 }, .to = .{ 0.13, 0, 0.47 }, .from_half = .{ 0.03, 0.09 }, .to_half = .{ 0.03, 0.17 }, .material = .accent },
    .{ .from = .{ -0.16, 0, 0.16 }, .to = .{ -0.16, 0, 0.47 }, .from_half = .{ 0.05, 0.10 }, .to_half = .{ 0.06, 0.13 } },
    // Neck, helmet, crest and visor.
    .{ .from = .{ 0, 0, 0.49 }, .to = .{ 0, 0, 0.60 }, .from_half = .{ 0.055, 0.055 }, .to_half = .{ 0.05, 0.05 } },
    .{ .from = .{ 0.01, 0, 0.58 }, .to = .{ 0, 0, 0.79 }, .from_half = .{ 0.085, 0.07 }, .to_half = .{ 0.125, 0.10 } },
    .{ .from = .{ 0, 0, 0.79 }, .to = .{ 0, 0, 0.895 }, .from_half = .{ 0.125, 0.10 }, .to_half = .{ 0.06, 0.05 }, .material = .accent },
    .{ .from = .{ 0.12, 0, 0.66 }, .to = .{ 0.13, 0, 0.75 }, .from_half = .{ 0.02, 0.065 }, .to_half = .{ 0.02, 0.085 }, .material = .visor },
    // Rifle, held across the chest and pointing forward.
    .{ .from = .{ 0.06, -0.08, 0.20 }, .to = .{ 0.37, -0.05, 0.25 }, .from_half = .{ 0.05, 0.025 }, .to_half = .{ 0.02, 0.018 } },
};

fn sidePieces(comptime side: f32) [6]Piece {
    const thigh: Joint = if (side > 0) .left_thigh else .right_thigh;
    const shin: Joint = if (side > 0) .left_shin else .right_shin;
    // Both hands meet at the rifle, which sits right of centre.
    const hand: [3]f32 = if (side > 0) .{ 0.27, 0.00, 0.22 } else .{ 0.13, -0.10, 0.17 };
    return .{
        .{ .from = .{ 0.04, side * 0.115, FEET_Z }, .to = .{ 0.04, side * 0.115, -0.81 }, .from_half = .{ 0.125, 0.05 }, .to_half = .{ 0.075, 0.045 }, .joint = shin },
        .{ .from = .{ -0.01, side * 0.115, -0.82 }, .to = .{ 0.01, side * 0.115, -0.42 }, .from_half = .{ 0.045, 0.04 }, .to_half = .{ 0.075, 0.065 }, .material = .accent, .joint = shin },
        .{ .from = .{ 0.01, side * 0.115, -0.45 }, .to = .{ 0, side * 0.10, -0.03 }, .from_half = .{ 0.06, 0.055 }, .to_half = .{ 0.10, 0.08 }, .joint = thigh },
        .{ .from = .{ 0, side * 0.265, 0.35 }, .to = .{ 0, side * 0.25, 0.525 }, .from_half = .{ 0.095, 0.085 }, .to_half = .{ 0.06, 0.055 }, .material = .accent },
        .{ .from = .{ 0.06, side * 0.25, 0.13 }, .to = .{ 0, side * 0.265, 0.38 }, .from_half = .{ 0.045, 0.04 }, .to_half = .{ 0.055, 0.05 } },
        .{ .from = .{ 0.05, side * 0.25, 0.14 }, .to = hand, .from_half = .{ 0.05, 0.045 }, .to_half = .{ 0.035, 0.03 } },
    };
}

const pieces = centre_pieces ++ sidePieces(1) ++ sidePieces(-1);

/// `peers.metal` divides a vertex index by this to find its piece, and
/// takes the midpoint of vertices 0 and 6 as the piece's centre.
pub const PIECE_VERTS = plates.PIECE_VERTS;
pub const TOTAL_VERTS: u32 = pieces.len * PIECE_VERTS;
pub const TOTAL_INDICES: u32 = pieces.len * plates.PIECE_INDICES;

/// Build the mesh at comptime; the slices land in `.rodata`.
pub inline fn bake() plates.Mesh {
    return plates.bake(&pieces);
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "every plate stays inside the cylinder that bullets test" {
    // A plate outside its cylinder is a target you can see and not hit.
    // The neck may dip below the seam, so only vertices above it must fit
    // the narrow head.
    const m = comptime bake();
    var crown: f32 = FEET_Z;
    for (m.vertices) |vertex| {
        const p = vertex.position;
        const reach = @sqrt(p.x() * p.x() + p.y() * p.y());
        const radius = if (p.z() > SEAM_Z) figure.HEAD_RADIUS_M else figure.BODY_RADIUS_M;
        try testing.expect(reach <= radius);
        try testing.expect(p.z() >= FEET_Z);
        try testing.expect(p.z() <= CROWN_Z);
        crown = @max(crown, p.z());
    }
    // A figure much shorter than its hitbox would be the opposite lie.
    try testing.expect(crown > CROWN_Z - 0.03);
}

test "every face points and winds away from its piece's centre" {
    // Culling drops faces that wind inward, which would show as holes.
    const m = comptime bake();
    var i: usize = 0;
    while (i < m.indices.len) : (i += 3) {
        const base = m.indices[i] / PIECE_VERTS * PIECE_VERTS;
        const centre = m.vertices[base].position.add(m.vertices[base + 6].position).scale(0.5);
        const a = m.vertices[m.indices[i]];
        const b = m.vertices[m.indices[i + 1]].position;
        const c = m.vertices[m.indices[i + 2]].position;
        const winding = b.sub(a.position).cross(c.sub(a.position));
        try testing.expect(winding.dot(a.normal) > 0);
        try testing.expect(a.position.sub(centre).dot(a.normal) > 0);
        try testing.expectApproxEqAbs(@as(f32, 1), a.normal.length(), 1e-4);
    }
}
