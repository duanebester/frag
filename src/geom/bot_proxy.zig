//! Bot/peer render proxy — a two-cylinder humanoid stand-in.
//!
//! What this is
//! -----------
//! The render-side mesh for every peer/bot the engine draws (the
//! complement to `gfx/peers.zig`, which instances it once per visible
//! peer). It bakes a **stacked pair of capped cylinders** into
//! `.rodata` at comptime:
//!
//!   * a wide **body** cylinder (the lower mass), and
//!   * a narrow **head** cylinder sitting on top of it.
//!
//! This replaces the earlier single-capsule proxy. The silhouette now
//! reads as a clear body + head, which matches the hitscan model:
//! `sim/tick.zig` packs two `weapons.CapsuleTarget`s per player — a
//! wide body volume (4 shots to kill) and a narrow head volume (a
//! one-tap headshot) — using the *same* `game/player.zig` constants
//! that drive this mesh. Render and hitbox therefore share one source
//! of truth (CLAUDE rule 10: don't duplicate state derivation).
//!
//! Model space
//! -----------
//! z = 0 is the capsule centre (= `Player.position`). Feet sit at
//! `-PLAYER_HEIGHT/2`, crown at `+PLAYER_HEIGHT/2`. The peer vertex
//! shader translates the whole mesh to the per-instance world centre
//! and rotates it about +Z by the instance yaw — so this mesh never
//! needs to know where it is in the world.
//!
//! Geometry choices (CLAUDE rule 16: say why)
//! ------------------------------------------
//!   * **Capped** cylinders, not open tubes: an open tube would show
//!     its hollow interior through the top/bottom and read as a ring,
//!     not a solid. The flat disc caps close it off with axial normals
//!     so Lambert shading darkens them correctly when lit from the side.
//!   * Separate cap vertices (not shared with the side rim): the side
//!     wants a radial normal, the cap an axial one. Sharing would force
//!     one averaged normal and smear the hard top edge.
//!   * Tessellation reuses `RING_SEGMENTS = 12` — at these radii viewed
//!     from > 2 m the facets blend into the shading, and the per-frame
//!     vertex throughput stays trivial (CLAUDE rule 7).

const std = @import("std");
const assert = std.debug.assert;

const math = @import("../core/math.zig");
const mesh = @import("../core/mesh.zig");
const player = @import("../game/player.zig");

// =============================================================================
// Tunables
// =============================================================================

/// Longitude tessellation (slices around +Z). Shared by both
/// cylinders and both caps. 12 reads as round from gameplay distance.
pub const RING_SEGMENTS: u32 = 12;

comptime {
    // CLAUDE rule 4 — caps. A degenerate ring (< 3) can't enclose a
    // volume; > 64 is well past any silhouette payoff at these radii.
    assert(RING_SEGMENTS >= 3);
    assert(RING_SEGMENTS <= 64);
}

// =============================================================================
// Model-space z extents (derived from the shared player constants)
// =============================================================================

/// Bottom of the body cylinder — the feet, at the capsule's base.
pub const BODY_BOTTOM_Z: f32 = -player.PLAYER_HEIGHT / 2.0;

/// Top of the body cylinder = bottom of the head cylinder. The body
/// owns the lower `BODY_HEIGHT_M`; the head owns the rest on top.
pub const BODY_TOP_Z: f32 = BODY_BOTTOM_Z + player.BODY_HEIGHT_M;

/// Top of the head cylinder — the crown, at the capsule's apex.
pub const HEAD_TOP_Z: f32 = player.PLAYER_HEIGHT / 2.0;

comptime {
    // The two cylinders stack with no gap and no overlap, spanning the
    // full standing height. CLAUDE rule 11: positive form.
    assert(BODY_TOP_Z > BODY_BOTTOM_Z);
    assert(HEAD_TOP_Z > BODY_TOP_Z);
    // The seam between body-top and head-bottom is exactly BODY_TOP_Z.
    assert(HEAD_TOP_Z - BODY_TOP_Z == player.HEAD_HEIGHT_M);
}

// =============================================================================
// Counts (pinned at comptime so a future field/segment add lights up)
// =============================================================================

/// Side-strip vertices for one cylinder: two rings (bottom rim, top
/// rim), each `RING_SEGMENTS + 1` longitude verts (the +1 duplicates
/// the seam so the radial normal stays continuous).
pub const SIDE_VERTS: u32 = 2 * (RING_SEGMENTS + 1);

/// Vertices for one flat disc cap: a centre vertex plus a rim of
/// `RING_SEGMENTS + 1` verts (seam duplicated, as above).
pub const CAP_VERTS: u32 = 1 + (RING_SEGMENTS + 1);

/// Vertices for one capped cylinder: side strip + two caps.
pub const CYL_VERTS: u32 = SIDE_VERTS + 2 * CAP_VERTS;

/// Total mesh vertex count: body + head.
pub const TOTAL_VERTS: u32 = 2 * CYL_VERTS;

/// Side-strip indices for one cylinder: `RING_SEGMENTS` quads × 6.
pub const SIDE_INDICES: u32 = RING_SEGMENTS * 6;

/// Cap indices for one disc: `RING_SEGMENTS` pole-fan triangles × 3.
pub const CAP_INDICES: u32 = RING_SEGMENTS * 3;

/// Indices for one capped cylinder: side + two caps.
pub const CYL_INDICES: u32 = SIDE_INDICES + 2 * CAP_INDICES;

/// Total mesh index count: body + head.
pub const TOTAL_INDICES: u32 = 2 * CYL_INDICES;

// =============================================================================
// Bake — the comptime entry point
// =============================================================================

/// Comptime-baked mesh. `vertices` and `indices` are slices into
/// `.rodata` after evaluation.
pub const Mesh = struct {
    vertices: []const mesh.Vertex,
    indices: []const u32,
};

/// Build the two-cylinder mesh at comptime. `inline` so the comptime
/// evaluator lands the local arrays in `.rodata` rather than burning
/// the stack at runtime (mirrors the old capsule proxy's contract).
///
/// Vertex order: body (side, bottom cap, top cap) then head (same).
/// Indices wind CCW from outside to match the peer pass's
/// `MTLWinding.counter_clockwise` + `MTLCullMode.back`.
pub inline fn bake() Mesh {
    @setEvalBranchQuota(20_000);

    // Longitude trig table, computed once and shared by every ring.
    var cos_lon: [RING_SEGMENTS + 1]f32 = undefined;
    var sin_lon: [RING_SEGMENTS + 1]f32 = undefined;
    {
        const two_pi: f32 = 2.0 * std.math.pi;
        var i: u32 = 0;
        while (i <= RING_SEGMENTS) : (i += 1) {
            const t: f32 = @as(f32, @floatFromInt(i)) /
                @as(f32, @floatFromInt(RING_SEGMENTS));
            cos_lon[i] = @cos(two_pi * t);
            sin_lon[i] = @sin(two_pi * t);
        }
    }

    var verts: [TOTAL_VERTS]mesh.Vertex = undefined;
    var indices: [TOTAL_INDICES]u32 = undefined;
    var v_off: u32 = 0;
    var i_off: u32 = 0;

    // Body — wide lower cylinder.
    appendCappedCylinder(
        &verts,
        &indices,
        &v_off,
        &i_off,
        &cos_lon,
        &sin_lon,
        player.BODY_RADIUS_M,
        BODY_BOTTOM_Z,
        BODY_TOP_Z,
    );

    // Head — narrow cylinder stacked on top.
    appendCappedCylinder(
        &verts,
        &indices,
        &v_off,
        &i_off,
        &cos_lon,
        &sin_lon,
        player.HEAD_RADIUS_M,
        BODY_TOP_Z,
        HEAD_TOP_Z,
    );

    // CLAUDE rule 3 — pin the accumulators against the count constants.
    assert(v_off == TOTAL_VERTS);
    assert(i_off == TOTAL_INDICES);

    const verts_const = verts;
    const indices_const = indices;
    return .{
        .vertices = &verts_const,
        .indices = &indices_const,
    };
}

// =============================================================================
// Helpers — each appends to the parent's arrays at the running offsets.
// CLAUDE rule 5: keep `bake` short by delegating; CLAUDE rule 20: pass
// primitive arrays + offsets, no self.
// =============================================================================

/// Append one capped cylinder (side strip + bottom disc + top disc)
/// spanning `[z_bottom, z_top]` at `radius`. Orchestrator only — the
/// three sub-pieces own their own vertex/index emission.
fn appendCappedCylinder(
    verts: []mesh.Vertex,
    indices: []u32,
    v_off: *u32,
    i_off: *u32,
    cos_lon: *const [RING_SEGMENTS + 1]f32,
    sin_lon: *const [RING_SEGMENTS + 1]f32,
    radius: f32,
    z_bottom: f32,
    z_top: f32,
) void {
    assert(radius > 0.0);
    assert(z_top > z_bottom);

    appendCylinderSide(verts, indices, v_off, i_off, cos_lon, sin_lon, radius, z_bottom, z_top);
    // Bottom disc faces down (-Z); top disc faces up (+Z).
    appendCap(verts, indices, v_off, i_off, cos_lon, sin_lon, radius, z_bottom, -1.0);
    appendCap(verts, indices, v_off, i_off, cos_lon, sin_lon, radius, z_top, 1.0);
}

/// Append the cylinder side strip. Vertex layout interleaves
/// bottom-rim / top-rim pairs so the indices read as quads
/// `[b_i, b_(i+1), t_(i+1)]`, `[b_i, t_(i+1), t_i]`. Normals are
/// radial (xy direction, zero z).
fn appendCylinderSide(
    verts: []mesh.Vertex,
    indices: []u32,
    v_off: *u32,
    i_off: *u32,
    cos_lon: *const [RING_SEGMENTS + 1]f32,
    sin_lon: *const [RING_SEGMENTS + 1]f32,
    radius: f32,
    z_bottom: f32,
    z_top: f32,
) void {
    const base = v_off.*;

    var i: u32 = 0;
    while (i <= RING_SEGMENTS) : (i += 1) {
        const nx = cos_lon[i];
        const ny = sin_lon[i];
        verts[v_off.*] = .{
            .position = math.Vec3.init(nx * radius, ny * radius, z_bottom),
            .normal = math.Vec3.init(nx, ny, 0),
        };
        v_off.* += 1;
        verts[v_off.*] = .{
            .position = math.Vec3.init(nx * radius, ny * radius, z_top),
            .normal = math.Vec3.init(nx, ny, 0),
        };
        v_off.* += 1;
    }

    var q: u32 = 0;
    while (q < RING_SEGMENTS) : (q += 1) {
        const b0 = base + 2 * q + 0;
        const t0 = base + 2 * q + 1;
        const b1 = base + 2 * (q + 1) + 0;
        const t1 = base + 2 * (q + 1) + 1;
        indices[i_off.* + 0] = b0;
        indices[i_off.* + 1] = b1;
        indices[i_off.* + 2] = t1;
        indices[i_off.* + 3] = b0;
        indices[i_off.* + 4] = t1;
        indices[i_off.* + 5] = t0;
        i_off.* += 6;
    }
}

/// Append one flat disc cap at height `z`. `axis_sign` is `+1.0` for
/// the top cap (normal +Z) or `-1.0` for the bottom cap (normal -Z).
/// Layout: centre vertex first, then a rim of `RING_SEGMENTS + 1`
/// verts; the pole fan connects centre → rim with winding chosen so
/// the disc faces outward along `axis_sign`.
fn appendCap(
    verts: []mesh.Vertex,
    indices: []u32,
    v_off: *u32,
    i_off: *u32,
    cos_lon: *const [RING_SEGMENTS + 1]f32,
    sin_lon: *const [RING_SEGMENTS + 1]f32,
    radius: f32,
    z: f32,
    axis_sign: f32,
) void {
    assert(axis_sign == -1.0 or axis_sign == 1.0);

    const centre_index = v_off.*;
    verts[v_off.*] = .{
        .position = math.Vec3.init(0, 0, z),
        .normal = math.Vec3.init(0, 0, axis_sign),
    };
    v_off.* += 1;

    const rim_base = v_off.*;
    var i: u32 = 0;
    while (i <= RING_SEGMENTS) : (i += 1) {
        verts[v_off.*] = .{
            .position = math.Vec3.init(cos_lon[i] * radius, sin_lon[i] * radius, z),
            .normal = math.Vec3.init(0, 0, axis_sign),
        };
        v_off.* += 1;
    }

    // Pole fan. For a +Z cap, (centre, rim_i, rim_(i+1)) is CCW seen
    // from above (outside); a -Z cap needs the reverse so it still
    // faces outward (downward).
    var f: u32 = 0;
    while (f < RING_SEGMENTS) : (f += 1) {
        const rim_i = rim_base + f;
        const rim_j = rim_base + f + 1;
        if (axis_sign > 0.0) {
            indices[i_off.* + 0] = centre_index;
            indices[i_off.* + 1] = rim_i;
            indices[i_off.* + 2] = rim_j;
        } else {
            indices[i_off.* + 0] = centre_index;
            indices[i_off.* + 1] = rim_j;
            indices[i_off.* + 2] = rim_i;
        }
        i_off.* += 3;
    }
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "bake produces the pinned vertex / index counts" {
    const m = comptime bake();
    try testing.expectEqual(@as(usize, TOTAL_VERTS), m.vertices.len);
    try testing.expectEqual(@as(usize, TOTAL_INDICES), m.indices.len);
    // Index count is a whole number of triangles.
    try testing.expectEqual(@as(usize, 0), m.indices.len % 3);
}

test "every index references a real vertex" {
    const m = comptime bake();
    for (m.indices) |idx| {
        try testing.expect(idx < TOTAL_VERTS);
    }
}

test "vertex positions stay within the body radius and the model height" {
    // No vertex may sit outside the wider (body) radius in xy, nor
    // outside the [feet, crown] band in z. CLAUDE rule 21: catch a
    // stray pole/rim that bled past the intended extents.
    const m = comptime bake();
    const r_max = player.BODY_RADIUS_M + 1.0e-5;
    for (m.vertices) |v| {
        const xy = std.math.sqrt(v.position.x() * v.position.x() +
            v.position.y() * v.position.y());
        try testing.expect(xy <= r_max);
        try testing.expect(v.position.z() >= BODY_BOTTOM_Z - 1.0e-5);
        try testing.expect(v.position.z() <= HEAD_TOP_Z + 1.0e-5);
    }
}

test "head rim verts are inside the head radius, narrower than the body" {
    // The head must read as the *small* cylinder: every vertex at or
    // above the body/head seam stays within the head radius.
    const m = comptime bake();
    try testing.expect(player.HEAD_RADIUS_M < player.BODY_RADIUS_M);
    for (m.vertices) |v| {
        if (v.position.z() > BODY_TOP_Z + 1.0e-4) {
            const xy = std.math.sqrt(v.position.x() * v.position.x() +
                v.position.y() * v.position.y());
            try testing.expect(xy <= player.HEAD_RADIUS_M + 1.0e-5);
        }
    }
}

test "vertex normals are unit length" {
    const m = comptime bake();
    for (m.vertices) |v| {
        const n = v.normal;
        const len = std.math.sqrt(n.x() * n.x() + n.y() * n.y() + n.z() * n.z());
        try testing.expectApproxEqAbs(@as(f32, 1.0), len, 1.0e-4);
    }
}

test "TOTAL counts match the published per-piece constants" {
    try testing.expectEqual(TOTAL_VERTS, 2 * (SIDE_VERTS + 2 * CAP_VERTS));
    try testing.expectEqual(TOTAL_INDICES, 2 * (SIDE_INDICES + 2 * CAP_INDICES));
}
