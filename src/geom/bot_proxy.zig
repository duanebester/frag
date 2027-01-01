//! Bot/peer render proxy: an armoured runner built from flat plates. The
//! shader poses it (`gfx/peers.metal`), so what is here stands still.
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

/// Joints the shader turns the limbs about.
pub const HIP_Z: f32 = -0.04;
pub const KNEE_Z: f32 = -0.44;
pub const WAIST_Z: f32 = 0.10;
pub const SHOULDER_Z: f32 = 0.42;
pub const SHOULDER_Y: f32 = 0.25;
pub const NECK_Z: f32 = 0.55;

// =============================================================================
// Pieces
// =============================================================================

/// Written to `normal.w`; `peers.metal` repeats the values. The ones above
/// `visor` belong to a species (`gfx/peers.zig`), so new ones go below 0.
const Material = enum(i8) { suit = 0, accent = 1, visor = 2, light = -1, metal = -2 };

/// Written to `position.w`. The sign of a leg's picks the side, so the two
/// swing in opposite directions; a shin also bends at the knee. The right arm
/// is one with the rifle. Only the left hand ever lets go of it.
const Joint = enum(i8) {
    none = 0,
    left_thigh = 1,
    right_thigh = -1,
    left_shin = 2,
    right_shin = -2,
    torso = 3,
    head = 4,
    rifle = 5,
    left_arm = 6,
    /// Longer on a sniper.
    barrel = 7,
};

const Piece = plates.Piece(Material, Joint);

const hips = [_]Piece{
    .{ .from = .{ 0, 0, -0.11 }, .to = .{ 0, 0, 0.06 }, .from_half = .{ 0.07, 0.075 }, .to_half = .{ 0.105, 0.15 } },
    // Belt, buckle and a plate behind.
    .{ .from = .{ 0, 0, 0.025 }, .to = .{ 0, 0, 0.075 }, .from_half = .{ 0.118, 0.160 }, .to_half = .{ 0.112, 0.152 }, .material = .metal },
    .{ .from = .{ 0.112, 0, -0.045 }, .to = .{ 0.122, 0, 0.075 }, .from_half = .{ 0.016, 0.03 }, .to_half = .{ 0.018, 0.055 }, .material = .accent },
    .{ .from = .{ -0.105, 0, -0.07 }, .to = .{ -0.118, 0, 0.07 }, .from_half = .{ 0.018, 0.045 }, .to_half = .{ 0.022, 0.09 }, .material = .accent },
};

const torso = [_]Piece{
    // A narrow waist under a wide chest.
    .{ .from = .{ 0, 0, 0.06 }, .to = .{ 0, 0, 0.22 }, .from_half = .{ 0.085, 0.115 }, .to_half = .{ 0.095, 0.125 }, .joint = .torso },
    .{ .from = .{ 0.088, 0, 0.09 }, .to = .{ 0.100, 0, 0.205 }, .from_half = .{ 0.014, 0.055 }, .to_half = .{ 0.018, 0.075 }, .material = .metal, .joint = .torso },
    .{ .from = .{ 0, 0, 0.20 }, .to = .{ 0, 0, 0.50 }, .from_half = .{ 0.110, 0.150 }, .to_half = .{ 0.125, 0.225 }, .joint = .torso },
    // The light between the two chest plates.
    .{ .from = .{ 0.128, 0, 0.305 }, .to = .{ 0.142, 0, 0.445 }, .from_half = .{ 0.018, 0.010 }, .to_half = .{ 0.022, 0.020 }, .material = .light, .joint = .torso },
    // Collar.
    .{ .from = .{ 0.005, 0, 0.475 }, .to = .{ -0.01, 0, 0.545 }, .from_half = .{ 0.110, 0.125 }, .to_half = .{ 0.085, 0.085 }, .material = .metal, .joint = .torso },
    // Pack: a block, two jets with their glow, and a strip down the spine.
    .{ .from = .{ -0.155, 0, 0.17 }, .to = .{ -0.165, 0, 0.49 }, .from_half = .{ 0.045, 0.075 }, .to_half = .{ 0.060, 0.115 }, .material = .metal, .joint = .torso },
    .{ .from = .{ -0.222, 0, 0.27 }, .to = .{ -0.236, 0, 0.45 }, .from_half = .{ 0.010, 0.012 }, .to_half = .{ 0.010, 0.022 }, .material = .light, .joint = .torso },
    .{ .from = .{ -0.03, 0, 0.49 }, .to = .{ -0.01, 0, 0.60 }, .from_half = .{ 0.055, 0.055 }, .to_half = .{ 0.050, 0.050 }, .joint = .torso },
};

const head = [_]Piece{
    // Shell and a dome in two tiers.
    .{ .from = .{ -0.012, 0, 0.575 }, .to = .{ -0.012, 0, 0.77 }, .from_half = .{ 0.090, 0.075 }, .to_half = .{ 0.122, 0.106 }, .material = .accent, .joint = .head },
    .{ .from = .{ -0.012, 0, 0.752 }, .to = .{ -0.012, 0, 0.822 }, .from_half = .{ 0.126, 0.112 }, .to_half = .{ 0.124, 0.104 }, .material = .accent, .joint = .head },
    .{ .from = .{ -0.012, 0, 0.820 }, .to = .{ -0.012, 0, 0.880 }, .from_half = .{ 0.122, 0.102 }, .to_half = .{ 0.080, 0.062 }, .material = .accent, .joint = .head },
    // A visor from ear to ear, and the jaw under it.
    .{ .from = .{ 0.098, 0, 0.690 }, .to = .{ 0.106, 0, 0.752 }, .from_half = .{ 0.026, 0.088 }, .to_half = .{ 0.028, 0.102 }, .material = .visor, .joint = .head },
    .{ .from = .{ 0.082, 0, 0.578 }, .to = .{ 0.112, 0, 0.694 }, .from_half = .{ 0.030, 0.030 }, .to_half = .{ 0.032, 0.040 }, .material = .metal, .joint = .head },
    // A fin from the brow to the back of the head.
    .{ .from = .{ 0.105, 0, 0.822 }, .to = .{ -0.125, 0, 0.862 }, .from_half = .{ 0.024, 0.014 }, .to_half = .{ 0.034, 0.018 }, .material = .metal, .joint = .head },
};

/// Short enough to stay above the volume that bullets test, so the stock is
/// under the arm and the magazine behind the grip.
const rifle = [_]Piece{
    // Body, handguard, magazine and stock.
    .{ .from = .{ -0.045, -0.128, 0.392 }, .to = .{ 0.215, -0.100, 0.398 }, .from_half = .{ 0.046, 0.026 }, .to_half = .{ 0.044, 0.028 }, .material = .metal, .joint = .rifle },
    .{ .from = .{ 0.185, -0.103, 0.400 }, .to = .{ 0.315, -0.089, 0.402 }, .from_half = .{ 0.036, 0.034 }, .to_half = .{ 0.027, 0.026 }, .material = .metal, .joint = .rifle },
    .{ .from = .{ 0.030, -0.120, 0.360 }, .to = .{ 0.050, -0.120, 0.265 }, .from_half = .{ 0.030, 0.018 }, .to_half = .{ 0.026, 0.016 }, .material = .metal, .joint = .rifle },
    .{ .from = .{ -0.105, -0.134, 0.378 }, .to = .{ -0.030, -0.128, 0.388 }, .from_half = .{ 0.052, 0.022 }, .to_half = .{ 0.038, 0.022 }, .material = .metal, .joint = .rifle },
    // Scope, with a lit eye that shows which way it points.
    .{ .from = .{ 0.030, -0.120, 0.470 }, .to = .{ 0.180, -0.104, 0.474 }, .from_half = .{ 0.022, 0.020 }, .to_half = .{ 0.026, 0.026 }, .material = .metal, .joint = .rifle },
    .{ .from = .{ 0.178, -0.104, 0.474 }, .to = .{ 0.188, -0.103, 0.474 }, .from_half = .{ 0.017, 0.017 }, .to_half = .{ 0.017, 0.017 }, .material = .light, .joint = .rifle },
    .{ .from = .{ 0.30, -0.090, 0.404 }, .to = .{ 0.383, -0.081, 0.406 }, .from_half = .{ 0.014, 0.013 }, .to_half = .{ 0.014, 0.013 }, .material = .metal, .joint = .barrel },
};

fn legPieces(comptime side: f32) [8]Piece {
    const thigh: Joint = if (side > 0) .left_thigh else .right_thigh;
    const shin: Joint = if (side > 0) .left_shin else .right_shin;
    const y = side * 0.115;
    return .{
        // Boot, toe cap, shin, shin plate and knee.
        .{ .from = .{ 0.026, y, FEET_Z }, .to = .{ 0.026, y, -0.800 }, .from_half = .{ 0.120, 0.052 }, .to_half = .{ 0.070, 0.047 }, .joint = shin },
        .{ .from = .{ 0.116, y, FEET_Z + 0.004 }, .to = .{ 0.116, y, -0.835 }, .from_half = .{ 0.042, 0.056 }, .to_half = .{ 0.030, 0.050 }, .material = .metal, .joint = shin },
        .{ .from = .{ -0.015, y, -0.82 }, .to = .{ 0, y, -0.42 }, .from_half = .{ 0.044, 0.038 }, .to_half = .{ 0.066, 0.056 }, .joint = shin },
        .{ .from = .{ 0.030, y, -0.790 }, .to = .{ 0.050, y, -0.505 }, .from_half = .{ 0.036, 0.052 }, .to_half = .{ 0.046, 0.078 }, .material = .accent, .joint = shin },
        .{ .from = .{ 0.066, y, -0.505 }, .to = .{ 0.076, y, -0.405 }, .from_half = .{ 0.030, 0.050 }, .to_half = .{ 0.026, 0.062 }, .material = .metal, .joint = shin },
        // Thigh, its plate, and a pouch.
        .{ .from = .{ 0.005, y, -0.45 }, .to = .{ 0, side * 0.100, -0.03 }, .from_half = .{ 0.066, 0.058 }, .to_half = .{ 0.105, 0.086 }, .joint = thigh },
        .{ .from = .{ 0.038, side * 0.130, -0.375 }, .to = .{ 0.050, side * 0.130, -0.115 }, .from_half = .{ 0.044, 0.056 }, .to_half = .{ 0.066, 0.076 }, .material = .accent, .joint = thigh },
        .{ .from = .{ -0.045, side * 0.182, -0.225 }, .to = .{ -0.045, side * 0.176, -0.095 }, .from_half = .{ 0.044, 0.022 }, .to_half = .{ 0.048, 0.026 }, .material = .metal, .joint = thigh },
    };
}

fn armPieces(comptime side: f32) [12]Piece {
    const arm: Joint = if (side > 0) .left_arm else .rifle;
    // The left hand holds the front of the rifle and the right one the grip.
    const elbow: [3]f32 = if (side > 0) .{ 0.110, 0.235, 0.215 } else .{ -0.040, -0.290, 0.200 };
    const hand: [3]f32 = if (side > 0) .{ 0.262, -0.052, 0.352 } else .{ 0.115, -0.122, 0.335 };
    const wrist: [3]f32 = .{ lerp(elbow[0], hand[0], 0.62), lerp(elbow[1], hand[1], 0.62), lerp(elbow[2], hand[2], 0.62) };
    const cuff: [3]f32 = .{ lerp(elbow[0], hand[0], 0.12), lerp(elbow[1], hand[1], 0.12), lerp(elbow[2], hand[2], 0.12) };
    return .{
        // Cheek guard and ear, which close the helmet round the visor.
        .{ .from = .{ 0.062, side * 0.066, 0.588 }, .to = .{ 0.080, side * 0.088, 0.698 }, .from_half = .{ 0.040, 0.026 }, .to_half = .{ 0.056, 0.026 }, .material = .accent, .joint = .head },
        .{ .from = .{ -0.030, side * 0.112, 0.655 }, .to = .{ -0.030, side * 0.116, 0.752 }, .from_half = .{ 0.036, 0.014 }, .to_half = .{ 0.044, 0.014 }, .material = .metal, .joint = .head },
        // Chest plate and jet.
        .{ .from = .{ 0.118, side * 0.062, 0.245 }, .to = .{ 0.128, side * 0.106, 0.480 }, .from_half = .{ 0.032, 0.044 }, .to_half = .{ 0.044, 0.084 }, .material = .accent, .joint = .torso },
        .{ .from = .{ -0.185, side * 0.100, 0.135 }, .to = .{ -0.175, side * 0.092, 0.330 }, .from_half = .{ 0.034, 0.030 }, .to_half = .{ 0.028, 0.026 }, .material = .metal, .joint = .torso },
        .{ .from = .{ -0.185, side * 0.100, 0.127 }, .to = .{ -0.185, side * 0.100, 0.137 }, .from_half = .{ 0.022, 0.018 }, .to_half = .{ 0.022, 0.018 }, .material = .light, .joint = .torso },
        // Two layers of shoulder plate with a light along the edge.
        .{ .from = .{ 0, side * 0.296, 0.345 }, .to = .{ -0.005, side * 0.262, 0.522 }, .from_half = .{ 0.125, 0.072 }, .to_half = .{ 0.082, 0.062 }, .material = .accent, .joint = .torso },
        .{ .from = .{ 0, side * 0.300, 0.285 }, .to = .{ 0, side * 0.300, 0.370 }, .from_half = .{ 0.080, 0.046 }, .to_half = .{ 0.105, 0.058 }, .material = .metal, .joint = .torso },
        .{ .from = .{ 0, side * 0.366, 0.358 }, .to = .{ 0, side * 0.358, 0.398 }, .from_half = .{ 0.070, 0.006 }, .to_half = .{ 0.062, 0.006 }, .material = .light, .joint = .torso },
        // Upper arm, forearm, gauntlet and glove.
        .{ .from = elbow, .to = .{ 0, side * 0.262, 0.400 }, .from_half = .{ 0.044, 0.040 }, .to_half = .{ 0.054, 0.050 }, .joint = arm },
        .{ .from = elbow, .to = hand, .from_half = .{ 0.046, 0.042 }, .to_half = .{ 0.032, 0.030 }, .joint = arm },
        .{ .from = cuff, .to = wrist, .from_half = .{ 0.064, 0.058 }, .to_half = .{ 0.046, 0.044 }, .material = .accent, .joint = arm },
        .{ .from = .{ hand[0] - 0.025, hand[1], hand[2] }, .to = .{ hand[0] + 0.030, hand[1] - 0.01, hand[2] + 0.005 }, .from_half = .{ 0.036, 0.034 }, .to_half = .{ 0.030, 0.030 }, .material = .metal, .joint = arm },
    };
}

fn lerp(comptime a: f32, comptime b: f32, comptime t: f32) f32 {
    return a + (b - a) * t;
}

const pieces = hips ++ torso ++ head ++ rifle ++ legPieces(1) ++ legPieces(-1) ++ armPieces(1) ++ armPieces(-1);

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
