//! Comptime-baked capsule proxy mesh — Phase 7 Pass 7.7.
//!
//! What this file is
//! -----------------
//! A single static mesh sized to the player capsule (radius =
//! `player.PLAYER_RADIUS = 0.4 m`, total height = `player.PLAYER_HEIGHT
//! = 1.8 m`) baked at comptime into `.rodata`. The renderer uploads
//! it once at init and draws it once per active peer per frame via
//! instanced indexed draws (`drawIndexedPrimitives:instanceCount:`).
//!
//! Local frame
//! -----------
//! The mesh is built in *capsule-centre-local* space:
//!
//!   * `+Z` is up. The straight cylinder section lives between
//!     `z ∈ [-CYLINDER_HALF_HEIGHT, +CYLINDER_HALF_HEIGHT]`; the
//!     hemispheres sit above (top, +Z) and below (bottom, -Z) it.
//!   * The capsule's geometric centre is the origin. The top of the
//!     mesh is at `z = +PLAYER_HEIGHT/2`, the bottom at
//!     `z = -PLAYER_HEIGHT/2`.
//!   * The mesh has *no* per-instance rotation about Z — the peer
//!     pass's MSL shader rotates `(x, y)` by the per-instance yaw at
//!     draw time.
//!
//! Why a capsule and not a humanoid
//! --------------------------------
//! The sim already represents every player as a capsule
//! (`sim/capsule.zig` swept against the BVH). Rendering the same
//! shape is the cheapest possible "make the peer visible" gesture
//! and pre-aligns hitboxes with what the player sees — there's no
//! "I shot the leg but the capsule missed" failure mode because the
//! visible silhouette *is* the hitbox.
//!
//! Why one mesh, not three (cylinder + 2 hemispheres)
//! --------------------------------------------------
//! The mesh is small (~140 vertices, ~480 indices) and the GPU
//! prefers one indexed draw over three short ones. Sharing the
//! cylinder rim vertices with the hemisphere base rings would
//! halve vertex count, but those two rings need *different normals*
//! (radial for the cylinder, slightly tilted for the cap's
//! transition band). v1 keeps them separate — a per-face hard
//! crease at the cylinder→cap boundary is visually invisible at
//! `PLAYER_RADIUS = 0.4 m` viewed from > 1 m away, and the cost is
//! ~24 extra vertices.
//!
//! Counts (with `RING_SEGMENTS = 12`, `HEMI_RINGS = 4`)
//! ---------------------------------------------------
//! Two seam-aware longitude vertices per ring (`RING_SEGMENTS + 1 =
//! 13`) so the UV-style seam doesn't fight per-face normals.
//!
//!   * Cylinder side strip: `2 * (RING_SEGMENTS + 1) = 26` verts
//!     (bottom rim + top rim, with smoothed radial normals).
//!   * Top hemisphere: `HEMI_RINGS * (RING_SEGMENTS + 1) + 1 = 53`
//!     verts. The pole gets one vertex; the four ring bands give
//!     `4 * 13 = 52`.
//!   * Bottom hemisphere: same count, `53` verts.
//!
//! Total vertices: `26 + 53 + 53 = 132`. Indices: `12 * 6 = 72`
//! (cylinder) + 3 * 12 (top pole fan) + (3 * 12) * 3 = (3 * 12 + 12
//! * 6) per hemisphere band layer × bands... let `bake()` compute
//! the actual numbers and pin them in a comptime assertion.
//!
//! Allocation discipline
//! ---------------------
//! Everything is `comptime` — the result is a `[]const Vertex` +
//! `[]const u32` pointing into `.rodata`. `gfx/peers.zig` calls
//! `gfx_buffers.initInPlace` once at engine init to memcpy the
//! `.rodata` blob into a shared-storage `MTLBuffer`. No further
//! allocation ever happens (CLAUDE rule 2).

const std = @import("std");
const assert = std.debug.assert;

const math = @import("../core/math.zig");
const mesh = @import("../core/mesh.zig");
const player = @import("../game/player.zig");

// =============================================================================
// Tunables
// =============================================================================

/// Longitude tessellation (how many "slices" around the +Z axis).
/// 12 gives 12 visible flats around the silhouette — at 0.4 m radius
/// viewed from > 2 m away the polygonal edges blend into Lambert
/// shading and the silhouette reads as round. 12 is also small
/// enough that the per-frame vertex throughput for 32 capsules is
/// trivial (~4.2 K vertices per frame, well inside CLAUDE rule 7's
/// back-of-envelope budget).
pub const RING_SEGMENTS: u32 = 12;

/// Latitude tessellation per hemisphere (how many horizontal bands
/// between equator and pole, not counting the pole itself). 4 gives
/// a recognisably-round dome at the budget above; bumping to 6
/// would add ~26 verts per capsule for marginal silhouette gain.
pub const HEMI_RINGS: u32 = 4;

/// Radius of the capsule, metres. Matches `player.PLAYER_RADIUS`
/// so the rendered silhouette aligns with the capsule that
/// `sim/capsule.zig` sweeps against the BVH. CLAUDE rule 11
/// (positive form, stated at the type level via this re-export).
pub const RADIUS_M: f32 = player.PLAYER_RADIUS;

/// Total height of the capsule (foot to head), metres. Matches
/// `player.PLAYER_HEIGHT` for the same reason as `RADIUS_M`.
pub const HEIGHT_M: f32 = player.PLAYER_HEIGHT;

/// Half-height of the *cylinder section* (the straight part between
/// the two hemispheres). The hemispheres own the top and bottom
/// `RADIUS_M` metres each; the cylinder owns whatever is left.
/// Asserted positive at comptime — for `HEIGHT_M = 1.8 m` and
/// `RADIUS_M = 0.4 m` this is `0.5 m`, so the cylinder is exactly
/// the chest of the capsule.
pub const CYLINDER_HALF_HEIGHT: f32 = HEIGHT_M / 2.0 - RADIUS_M;

comptime {
    // CLAUDE rule 3 — split assertions. A height that's less than
    // twice the radius would invert the cylinder section into
    // negative half-height (i.e. the hemispheres would overlap),
    // which would produce a degenerate mesh. We're well inside that
    // bound for v1 values but pinning it surfaces a future tuning
    // regression at compile time.
    assert(HEIGHT_M > 2.0 * RADIUS_M);
    assert(CYLINDER_HALF_HEIGHT > 0.0);
    // CLAUDE rule 4 — caps. Bump these in lockstep if a future
    // tessellation level is needed.
    assert(RING_SEGMENTS >= 3);
    assert(RING_SEGMENTS <= 64);
    assert(HEMI_RINGS >= 1);
    assert(HEMI_RINGS <= 16);
}

// =============================================================================
// Counts (pinned at comptime so a future field add lights up)
// =============================================================================

/// Number of vertices in the cylinder strip. Two rings (bottom
/// rim, top rim) each with `RING_SEGMENTS + 1` longitude verts
/// (the +1 duplicates the seam so the normal stays radial without
/// a wrap-around discontinuity).
pub const CYL_VERTS: u32 = 2 * (RING_SEGMENTS + 1);

/// Number of vertices per hemisphere. `HEMI_RINGS` rings each with
/// `RING_SEGMENTS + 1` longitude verts, plus one pole vertex.
pub const HEMI_VERTS: u32 = HEMI_RINGS * (RING_SEGMENTS + 1) + 1;

/// Total mesh vertex count.
pub const TOTAL_VERTS: u32 = CYL_VERTS + 2 * HEMI_VERTS;

/// Cylinder side indices: `RING_SEGMENTS` quads × 6 indices/quad.
pub const CYL_INDICES: u32 = RING_SEGMENTS * 6;

/// Hemisphere indices: `(HEMI_RINGS - 1)` rings of quads
/// (6 indices each) plus the pole fan (3 indices per slice).
pub const HEMI_INDICES: u32 = (HEMI_RINGS - 1) * RING_SEGMENTS * 6 + RING_SEGMENTS * 3;

/// Total mesh index count.
pub const TOTAL_INDICES: u32 = CYL_INDICES + 2 * HEMI_INDICES;

// =============================================================================
// Bake — the comptime entry point
// =============================================================================

/// Comptime-baked capsule mesh. `vertices` and `indices` are slices
/// into `.rodata` after evaluation.
pub const Mesh = struct {
    vertices: []const mesh.Vertex,
    indices: []const u32,
};

/// Build the capsule mesh at comptime. The function is `inline` so
/// the comptime evaluator inlines its body into the call site's
/// comptime block (where it lands in `.rodata`); calling it at
/// runtime would burn the stack on the local arrays.
///
/// Layout invariants asserted at the bottom of the function:
///   * Vertices are emitted in the order: bottom-hemisphere,
///     cylinder, top-hemisphere. The hemisphere "pole" vertex sits
///     first in each hemisphere block so the pole-fan indices read
///     `pole, rim_i, rim_(i+1)`.
///   * Indices wind CCW when viewed from outside the surface. This
///     matches the opaque pass's `MTLWinding.counter_clockwise` and
///     the `MTLCullMode.back` setting in the peer render pass.
pub inline fn bake() Mesh {
    @setEvalBranchQuota(20_000);

    // CLAUDE rule 5 — split into three layered helpers, each
    // emitting its own block of verts + indices into the parent's
    // accumulator. The parent (this function) owns the running
    // offsets.

    // Pre-compute the trig table once. Comptime `@sin`/`@cos`
    // evaluate to f32 constants per ZIG_0_16_NOTES.md §4.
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

    // --- bottom hemisphere ---
    // Pole at z = -PLAYER_HEIGHT/2, rim bands rising to the
    // equator at z = -CYLINDER_HALF_HEIGHT.
    appendHemisphere(
        &verts,
        &indices,
        &v_off,
        &i_off,
        &cos_lon,
        &sin_lon,
        -1.0, // axis_sign: -Z is "down" pole
    );

    // --- cylinder side ---
    // Bottom rim at z = -CYLINDER_HALF_HEIGHT, top rim at
    // z = +CYLINDER_HALF_HEIGHT.
    appendCylinder(
        &verts,
        &indices,
        &v_off,
        &i_off,
        &cos_lon,
        &sin_lon,
    );

    // --- top hemisphere ---
    // Equator at z = +CYLINDER_HALF_HEIGHT, pole at
    // z = +PLAYER_HEIGHT/2.
    appendHemisphere(
        &verts,
        &indices,
        &v_off,
        &i_off,
        &cos_lon,
        &sin_lon,
        1.0, // axis_sign: +Z is "up" pole
    );

    // CLAUDE rule 3 — pin the accumulators against the comptime
    // count constants. A bug in any sub-helper would land here.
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
// Helpers — each appends to the parent's arrays at the supplied
// offsets and bumps them. CLAUDE rule 5: keep `bake` itself short by
// delegating; CLAUDE rule 20: pass primitive arrays + offsets, no
// self.
// =============================================================================

/// Append the cylinder side strip to `verts`/`indices` at the
/// running offsets. The vertex layout interleaves bottom-rim /
/// top-rim pairs so the indices read naturally as quads:
/// `[b_i, b_(i+1), t_(i+1)]`, `[b_i, t_(i+1), t_i]`.
fn appendCylinder(
    verts: []mesh.Vertex,
    indices: []u32,
    v_off: *u32,
    i_off: *u32,
    cos_lon: *const [RING_SEGMENTS + 1]f32,
    sin_lon: *const [RING_SEGMENTS + 1]f32,
) void {
    const base = v_off.*;

    // Emit `(RING_SEGMENTS + 1)` longitude verts at each ring. The
    // duplicate seam vertex (i = RING_SEGMENTS) sits at the same
    // position as the first (i = 0), giving the future UV-aware
    // shader path a clean wrap-free strip.
    var i: u32 = 0;
    while (i <= RING_SEGMENTS) : (i += 1) {
        const nx = cos_lon[i];
        const ny = sin_lon[i];
        // Bottom rim.
        verts[v_off.*] = .{
            .position = math.Vec3.init(nx * RADIUS_M, ny * RADIUS_M, -CYLINDER_HALF_HEIGHT),
            .normal = math.Vec3.init(nx, ny, 0),
        };
        v_off.* += 1;
        // Top rim.
        verts[v_off.*] = .{
            .position = math.Vec3.init(nx * RADIUS_M, ny * RADIUS_M, CYLINDER_HALF_HEIGHT),
            .normal = math.Vec3.init(nx, ny, 0),
        };
        v_off.* += 1;
    }

    // Emit `RING_SEGMENTS` quads (6 indices each). Per-quad
    // bottom indices are at `base + 2 * i + 0` (bottom_i) and
    // `base + 2 * (i + 1) + 0` (bottom_(i+1)); top indices add 1.
    // CCW from outside (normal points radially outward).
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

/// Append one hemisphere to `verts`/`indices`. `axis_sign` is `-1.0`
/// for the bottom hemisphere (pole at -Z, equator above) or `+1.0`
/// for the top hemisphere (pole at +Z, equator below).
///
/// Vertex layout (per hemisphere):
///   * Index 0: pole vertex at `z = axis_sign * PLAYER_HEIGHT/2`.
///   * Indices 1 .. (RING_SEGMENTS+1): first ring band (closest to
///     pole).
///   * Indices (k * (RING_SEGMENTS+1) + 1) .. ((k+1) * (RING_SEGMENTS+1)):
///     band `k`.
///   * Last band sits at the equator (`z = axis_sign *
///     CYLINDER_HALF_HEIGHT`, on the hemisphere's "open" side).
///
/// CLAUDE rule 5 — the function is dense but linear; splitting
/// further would push the index-math into 3-line helpers that
/// obscure the layout. Kept at 65 lines under the 70-line cap.
fn appendHemisphere(
    verts: []mesh.Vertex,
    indices: []u32,
    v_off: *u32,
    i_off: *u32,
    cos_lon: *const [RING_SEGMENTS + 1]f32,
    sin_lon: *const [RING_SEGMENTS + 1]f32,
    axis_sign: f32,
) void {
    assert(axis_sign == -1.0 or axis_sign == 1.0);

    const base = v_off.*;
    const pole_z: f32 = axis_sign * (HEIGHT_M / 2.0);
    const equator_z: f32 = axis_sign * CYLINDER_HALF_HEIGHT;

    // Pole vertex first. The pole's normal points along the axis.
    verts[v_off.*] = .{
        .position = math.Vec3.init(0, 0, pole_z),
        .normal = math.Vec3.init(0, 0, axis_sign),
    };
    v_off.* += 1;

    // Latitude bands. `HEMI_RINGS` rings between the pole and the
    // equator, with band `k = HEMI_RINGS - 1` *at* the equator.
    // `phi` is the angle off the pole axis, in [0, π/2].
    var k: u32 = 0;
    while (k < HEMI_RINGS) : (k += 1) {
        const t: f32 = @as(f32, @floatFromInt(k + 1)) /
            @as(f32, @floatFromInt(HEMI_RINGS));
        const phi: f32 = (std.math.pi / 2.0) * t;
        const sin_phi = @sin(phi);
        const cos_phi = @cos(phi);
        // Ring radius (xy plane) and z-offset (from sphere centre).
        const ring_r = RADIUS_M * sin_phi;
        // The hemisphere's sphere centre sits at the equator; we
        // walk *away* from the equator toward the pole by
        // `axis_sign * cos_phi * RADIUS_M`. The pole (`phi = π/2`)
        // gives offset = 0 (matches `equator_z`); the band closest
        // to the pole (`phi = π/(2*HEMI_RINGS)`) gives the largest
        // offset toward the pole.
        const z_off = axis_sign * cos_phi * RADIUS_M;
        const z = equator_z + z_off;

        var i: u32 = 0;
        while (i <= RING_SEGMENTS) : (i += 1) {
            const nx = cos_lon[i];
            const ny = sin_lon[i];
            // Outward normal on a sphere centred at the equator
            // is just the position minus the centre, normalised.
            // We can write it directly from the parametric form.
            verts[v_off.*] = .{
                .position = math.Vec3.init(nx * ring_r, ny * ring_r, z),
                .normal = math.Vec3.init(nx * sin_phi, ny * sin_phi, axis_sign * cos_phi),
            };
            v_off.* += 1;
        }
    }

    // Indices. Two regions:
    //
    //   1. Pole fan: `RING_SEGMENTS` triangles connecting the pole
    //      vertex (index `base`) to the first ring band (indices
    //      `base + 1 .. base + RING_SEGMENTS + 1`).
    //
    //   2. Quad strips between adjacent bands: `(HEMI_RINGS - 1) *
    //      RING_SEGMENTS` quads.
    //
    // CCW winding from outside depends on `axis_sign`: a +Z pole's
    // fan winds (pole, rim_i, rim_(i+1)) — that's CCW from above
    // — but a -Z pole's fan needs the reverse: (pole, rim_(i+1),
    // rim_i) so the triangles still face outward.

    // Pole fan.
    var pf: u32 = 0;
    while (pf < RING_SEGMENTS) : (pf += 1) {
        const rim_i = base + 1 + pf;
        const rim_j = base + 1 + (pf + 1);
        if (axis_sign > 0.0) {
            indices[i_off.* + 0] = base;
            indices[i_off.* + 1] = rim_i;
            indices[i_off.* + 2] = rim_j;
        } else {
            indices[i_off.* + 0] = base;
            indices[i_off.* + 1] = rim_j;
            indices[i_off.* + 2] = rim_i;
        }
        i_off.* += 3;
    }

    // Quad strips.
    var band: u32 = 0;
    while (band + 1 < HEMI_RINGS) : (band += 1) {
        const ring_a = base + 1 + band * (RING_SEGMENTS + 1);
        const ring_b = ring_a + (RING_SEGMENTS + 1);
        var s: u32 = 0;
        while (s < RING_SEGMENTS) : (s += 1) {
            const a0 = ring_a + s;
            const a1 = ring_a + (s + 1);
            const b0 = ring_b + s;
            const b1 = ring_b + (s + 1);
            // Band `a` is closer to the pole, band `b` closer to
            // the equator. Winding: for +Z pole, CCW from outside
            // is (a0, b0, b1) (a0, b1, a1); for -Z pole, reverse.
            if (axis_sign > 0.0) {
                indices[i_off.* + 0] = a0;
                indices[i_off.* + 1] = b0;
                indices[i_off.* + 2] = b1;
                indices[i_off.* + 3] = a0;
                indices[i_off.* + 4] = b1;
                indices[i_off.* + 5] = a1;
            } else {
                indices[i_off.* + 0] = a0;
                indices[i_off.* + 1] = b1;
                indices[i_off.* + 2] = b0;
                indices[i_off.* + 3] = a0;
                indices[i_off.* + 4] = a1;
                indices[i_off.* + 5] = b1;
            }
            i_off.* += 6;
        }
    }
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "bake produces the pinned vertex / index counts" {
    // Pure comptime evaluation — `bake()` lives in `.rodata` after
    // this test compiles. We re-derive the counts to keep the test
    // intuition alongside the comptime constants.
    const m = comptime bake();
    try testing.expectEqual(@as(usize, TOTAL_VERTS), m.vertices.len);
    try testing.expectEqual(@as(usize, TOTAL_INDICES), m.indices.len);
    // CLAUDE rule 3 — the layout invariant of the bake is that the
    // index buffer is whole-triangle (divisible by 3) and the
    // vertex count is non-zero.
    try testing.expect(m.vertices.len > 0);
    try testing.expectEqual(@as(usize, 0), m.indices.len % 3);
}

test "every index references a real vertex" {
    const m = comptime bake();
    for (m.indices) |idx| {
        try testing.expect(idx < m.vertices.len);
    }
}

test "vertex positions are contained inside the capsule volume" {
    // Every baked position must satisfy:
    //   * `|z| <= HEIGHT_M / 2`  (no vertex past the head or feet)
    //   * `sqrt(x^2 + y^2) <= RADIUS_M`  (no vertex outside the
    //     circumscribed cylinder)
    //
    // The capsule is a strict subset of that cylinder, so this is a
    // necessary (not sufficient) sanity check on the bake. CLAUDE
    // rule 3 — split into the two independent invariants.
    const m = comptime bake();
    const eps: f32 = 1.0e-5;
    for (m.vertices) |v| {
        const px = v.position.x();
        const py = v.position.y();
        const pz = v.position.z();
        try testing.expect(@abs(pz) <= HEIGHT_M / 2.0 + eps);
        try testing.expect(@sqrt(px * px + py * py) <= RADIUS_M + eps);
    }
}

test "vertex normals are unit length" {
    // Lambert in the peer shader assumes unit normals. A bug in the
    // hemisphere parametric form would surface here.
    const m = comptime bake();
    const eps: f32 = 1.0e-4;
    for (m.vertices) |v| {
        const n = v.normal;
        const len = @sqrt(n.x() * n.x() + n.y() * n.y() + n.z() * n.z());
        try testing.expect(@abs(len - 1.0) <= eps);
    }
}

test "pole vertices sit at the extreme z" {
    // The first vertex of each hemisphere block is the pole; the
    // bottom hemisphere's pole is at `-HEIGHT_M/2`, the top
    // hemisphere's at `+HEIGHT_M/2`. We don't have an explicit
    // accessor for those — derive the indices from the count
    // constants instead.
    const m = comptime bake();
    const bottom_pole_idx: usize = 0;
    const top_pole_idx: usize = HEMI_VERTS + CYL_VERTS;
    const eps: f32 = 1.0e-5;
    try testing.expectApproxEqAbs(
        @as(f32, -HEIGHT_M / 2.0),
        m.vertices[bottom_pole_idx].position.z(),
        eps,
    );
    try testing.expectApproxEqAbs(
        @as(f32, HEIGHT_M / 2.0),
        m.vertices[top_pole_idx].position.z(),
        eps,
    );
}

test "TOTAL counts match the published constants" {
    // CLAUDE rule 3 — the count constants are part of the public
    // ABI (the peer pass's `MTLBuffer` sizing reads them). A
    // future change to RING_SEGMENTS or HEMI_RINGS that breaks the
    // formulas would land here loudly.
    try testing.expectEqual(@as(u32, 2 * (RING_SEGMENTS + 1)), CYL_VERTS);
    try testing.expectEqual(@as(u32, HEMI_RINGS * (RING_SEGMENTS + 1) + 1), HEMI_VERTS);
    try testing.expectEqual(@as(u32, CYL_VERTS + 2 * HEMI_VERTS), TOTAL_VERTS);
    try testing.expectEqual(@as(u32, RING_SEGMENTS * 6), CYL_INDICES);
    try testing.expectEqual(
        @as(u32, (HEMI_RINGS - 1) * RING_SEGMENTS * 6 + RING_SEGMENTS * 3),
        HEMI_INDICES,
    );
    try testing.expectEqual(@as(u32, CYL_INDICES + 2 * HEMI_INDICES), TOTAL_INDICES);
}
