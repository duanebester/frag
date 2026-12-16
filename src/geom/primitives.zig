//! Shared capped-cylinder mesh math — trig table + ring/cap emission.
//!
//! What this is
//! ------------
//! The longitude trig table and the ring/cap vertex/index emitters
//! shared by every cylinder mesh the engine bakes at comptime:
//!
//!   * `geom/bot_proxy.zig` — the peer/bot render proxy, a stacked
//!     pair of capped cylinders in **model space** (centred at the
//!     origin; a vertex shader translates + rotates the whole mesh
//!     per instance).
//!   * `geom/comptime.zig`'s `cylinder()` brush
//!     (docs/MILESTONE_MAPS.md §6.3) — static level geometry baked
//!     directly in **world space**, so its rings need an arbitrary
//!     `(center_x, center_y)` instead of the origin.
//!
//! Both callers walk the same trig table and emit the same ring/cap
//! vertex layout; only the centre, the radius/height span, and the
//! destination arrays differ. Lifting the math here means a future
//! tessellation change (say, a per-LOD segment count) lands once
//! instead of twice (CLAUDE rule 10 — single source of truth).
//!
//! Geometry choices (CLAUDE rule 16: say why)
//! ------------------------------------------
//!   * **Capped** cylinders, not open tubes: an open tube would show
//!     its hollow interior through the top/bottom and read as a
//!     ring, not a solid. The flat disc caps close it off with axial
//!     normals so Lambert shading darkens them correctly when lit
//!     from the side.
//!   * Separate cap vertices (not shared with the side rim): the
//!     side wants a radial normal, the cap an axial one. Sharing
//!     would force one averaged normal and smear the hard top edge.
//!   * `segments` is a runtime `u32` and the trig tables are slices:
//!     the startup map bake (`geom/bake.zig`) expands cylinders whose
//!     segment count comes from data, while comptime callers still
//!     size their arrays with the same count helpers.
//!   * Every emitter takes primitive args (slices, offsets, floats)
//!     and no `self` (CLAUDE rule 20) — these run at comptime or once
//!     at init, not in a hot per-frame loop, but the shape still pays
//!     off: a human reader can see every input without chasing a
//!     struct definition.

const std = @import("std");
const assert = std.debug.assert;

const math = @import("../core/math.zig");
const mesh = @import("../core/mesh.zig");

// =============================================================================
// Longitude trig table
// =============================================================================

/// Fill `cos_out`/`sin_out` with the cosine/sine of `segments` equal
/// slices around a full turn. Index `segments` duplicates index `0`
/// (the seam) so a caller walking `0..=segments` gets a continuous
/// ring without a special-cased wraparound.
pub fn buildLongitudeTable(
    segments: u32,
    cos_out: []f32,
    sin_out: []f32,
) void {
    // CLAUDE rule 4 — caps. A degenerate ring (< 3) can't enclose a
    // volume; > 64 is well past any silhouette payoff at the radii
    // either caller uses.
    assert(segments >= 3);
    assert(segments <= 64);
    assert(cos_out.len == segments + 1);
    assert(sin_out.len == segments + 1);

    const two_pi: f32 = 2.0 * std.math.pi;
    var i: u32 = 0;
    while (i <= segments) : (i += 1) {
        const t: f32 = @as(f32, @floatFromInt(i)) /
            @as(f32, @floatFromInt(segments));
        cos_out[i] = @cos(two_pi * t);
        sin_out[i] = @sin(two_pi * t);
    }
}

// =============================================================================
// Counts — shared arithmetic so every caller sizes arrays identically
// =============================================================================

/// Vertex count for one capped cylinder's side strip: two rings
/// (bottom rim, top rim), each `segments + 1` longitude verts (the
/// `+1` duplicates the seam so the radial normal stays continuous).
pub fn sideVertexCount(segments: u32) u32 {
    return 2 * (segments + 1);
}

/// Index count for one capped cylinder's side strip: `segments`
/// quads x 6 (two triangles each).
pub fn sideIndexCount(segments: u32) u32 {
    return segments * 6;
}

/// Vertex count for one flat disc cap: a centre vertex plus a rim of
/// `segments + 1` verts (seam duplicated, as above).
pub fn capVertexCount(segments: u32) u32 {
    return 1 + (segments + 1);
}

/// Index count for one disc cap: `segments` pole-fan triangles x 3.
pub fn capIndexCount(segments: u32) u32 {
    return segments * 3;
}

/// Vertex count for one capped cylinder: side strip + two caps.
pub fn cylinderVertexCount(segments: u32) u32 {
    return sideVertexCount(segments) + 2 * capVertexCount(segments);
}

/// Index count for one capped cylinder: side + two caps.
pub fn cylinderIndexCount(segments: u32) u32 {
    return sideIndexCount(segments) + 2 * capIndexCount(segments);
}

// =============================================================================
// Emitters — each appends to the caller's arrays at the running offsets.
// =============================================================================

/// Append one capped cylinder (side strip + bottom disc + top disc)
/// spanning `[z_bottom, z_top]` at `radius`, centred in xy at
/// `(center_x, center_y)`. Orchestrator only — the three sub-pieces
/// own their own vertex/index emission.
pub fn appendCappedCylinder(
    verts: []mesh.Vertex,
    indices: []u32,
    v_off: *u32,
    i_off: *u32,
    segments: u32,
    cos_lon: []const f32,
    sin_lon: []const f32,
    center_x: f32,
    center_y: f32,
    radius: f32,
    z_bottom: f32,
    z_top: f32,
) void {
    assert(cos_lon.len == segments + 1);
    assert(sin_lon.len == segments + 1);
    assert(radius > 0.0);
    assert(z_top > z_bottom);

    appendCylinderSide(verts, indices, v_off, i_off, segments, cos_lon, sin_lon, center_x, center_y, radius, z_bottom, z_top);
    // Bottom disc faces down (-Z); top disc faces up (+Z).
    appendCap(verts, indices, v_off, i_off, segments, cos_lon, sin_lon, center_x, center_y, radius, z_bottom, -1.0);
    appendCap(verts, indices, v_off, i_off, segments, cos_lon, sin_lon, center_x, center_y, radius, z_top, 1.0);
}

/// Append the cylinder side strip. Vertex layout interleaves
/// bottom-rim / top-rim pairs so the indices read as quads
/// `[b_i, b_(i+1), t_(i+1)]`, `[b_i, t_(i+1), t_i]`. Normals are
/// radial (xy direction, zero z) — translation by `(center_x,
/// center_y)` only shifts the position, never the normal.
pub fn appendCylinderSide(
    verts: []mesh.Vertex,
    indices: []u32,
    v_off: *u32,
    i_off: *u32,
    segments: u32,
    cos_lon: []const f32,
    sin_lon: []const f32,
    center_x: f32,
    center_y: f32,
    radius: f32,
    z_bottom: f32,
    z_top: f32,
) void {
    assert(radius > 0.0);
    assert(z_top > z_bottom);

    const side_verts = sideVertexCount(segments);
    const side_indices = sideIndexCount(segments);
    // This strip emits `side_verts` verts and `side_indices` indices
    // from the running offsets; assert both regions fit before the
    // first write so an undersized array fails here, not mid-loop
    // (rule 3, paired write-bounds check).
    assert(v_off.* + side_verts <= verts.len);
    assert(i_off.* + side_indices <= indices.len);

    const base = v_off.*;

    var i: u32 = 0;
    while (i <= segments) : (i += 1) {
        const nx = cos_lon[i];
        const ny = sin_lon[i];
        verts[v_off.*] = .{
            .position = math.Vec3.init(center_x + nx * radius, center_y + ny * radius, z_bottom),
            .normal = math.Vec3.init(nx, ny, 0),
        };
        v_off.* += 1;
        verts[v_off.*] = .{
            .position = math.Vec3.init(center_x + nx * radius, center_y + ny * radius, z_top),
            .normal = math.Vec3.init(nx, ny, 0),
        };
        v_off.* += 1;
    }

    var q: u32 = 0;
    while (q < segments) : (q += 1) {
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

/// Append one flat disc cap at height `z`, centred in xy at
/// `(center_x, center_y)`. `axis_sign` is `+1.0` for the top cap
/// (normal +Z) or `-1.0` for the bottom cap (normal -Z). Layout:
/// centre vertex first, then a rim of `segments + 1` verts; the pole
/// fan connects centre -> rim with winding chosen so the disc faces
/// outward along `axis_sign`.
pub fn appendCap(
    verts: []mesh.Vertex,
    indices: []u32,
    v_off: *u32,
    i_off: *u32,
    segments: u32,
    cos_lon: []const f32,
    sin_lon: []const f32,
    center_x: f32,
    center_y: f32,
    radius: f32,
    z: f32,
    axis_sign: f32,
) void {
    assert(axis_sign == -1.0 or axis_sign == 1.0);
    assert(radius > 0.0);

    const cap_verts = capVertexCount(segments);
    const cap_indices = capIndexCount(segments);
    // One cap emits `cap_verts` verts and `cap_indices` indices from
    // the running offsets; assert both regions fit before the first
    // write (rule 3, paired write-bounds check).
    assert(v_off.* + cap_verts <= verts.len);
    assert(i_off.* + cap_indices <= indices.len);

    const centre_index = v_off.*;
    verts[v_off.*] = .{
        .position = math.Vec3.init(center_x, center_y, z),
        .normal = math.Vec3.init(0, 0, axis_sign),
    };
    v_off.* += 1;

    const rim_base = v_off.*;
    var i: u32 = 0;
    while (i <= segments) : (i += 1) {
        verts[v_off.*] = .{
            .position = math.Vec3.init(center_x + cos_lon[i] * radius, center_y + sin_lon[i] * radius, z),
            .normal = math.Vec3.init(0, 0, axis_sign),
        };
        v_off.* += 1;
    }

    // Pole fan. For a +Z cap, (centre, rim_i, rim_(i+1)) is CCW seen
    // from above (outside); a -Z cap needs the reverse so it still
    // faces outward (downward).
    var f: u32 = 0;
    while (f < segments) : (f += 1) {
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

test "buildLongitudeTable: seam duplicates index 0, unit circle" {
    var cos_lon: [13]f32 = undefined;
    var sin_lon: [13]f32 = undefined;
    buildLongitudeTable(12, &cos_lon, &sin_lon);

    try testing.expectApproxEqAbs(@as(f32, 1.0), cos_lon[0], 1.0e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.0), sin_lon[0], 1.0e-6);
    try testing.expectApproxEqAbs(cos_lon[0], cos_lon[12], 1.0e-5);
    try testing.expectApproxEqAbs(sin_lon[0], sin_lon[12], 1.0e-5);

    for (cos_lon, sin_lon) |c, s| {
        try testing.expectApproxEqAbs(@as(f32, 1.0), c * c + s * s, 1.0e-5);
    }
}

test "appendCappedCylinder: counts match the shared formulas, at a non-origin centre" {
    const segments: u32 = 8;
    var cos_lon: [segments + 1]f32 = undefined;
    var sin_lon: [segments + 1]f32 = undefined;
    buildLongitudeTable(segments, &cos_lon, &sin_lon);

    const vertex_count = comptime cylinderVertexCount(segments);
    const index_count = comptime cylinderIndexCount(segments);
    var verts: [vertex_count]mesh.Vertex = undefined;
    var indices: [index_count]u32 = undefined;
    var v_off: u32 = 0;
    var i_off: u32 = 0;

    const center_x: f32 = 10.0;
    const center_y: f32 = -4.0;
    const radius: f32 = 2.0;
    appendCappedCylinder(&verts, &indices, &v_off, &i_off, segments, &cos_lon, &sin_lon, center_x, center_y, radius, 0.0, 3.0);

    try testing.expectEqual(vertex_count, v_off);
    try testing.expectEqual(index_count, i_off);

    for (indices) |idx| try testing.expect(idx < vertex_count);

    // Every vertex stays within `radius` of the world-space centre in
    // xy, and within [0, 3] in z — this is the property the map
    // brush relies on (world-space placement, not model space).
    for (verts) |v| {
        const dx = v.position.x() - center_x;
        const dy = v.position.y() - center_y;
        const xy = std.math.sqrt(dx * dx + dy * dy);
        try testing.expect(xy <= radius + 1.0e-5);
        try testing.expect(v.position.z() >= -1.0e-5);
        try testing.expect(v.position.z() <= 3.0 + 1.0e-5);

        const n = v.normal;
        const len = std.math.sqrt(n.x() * n.x() + n.y() * n.y() + n.z() * n.z());
        try testing.expectApproxEqAbs(@as(f32, 1.0), len, 1.0e-4);
    }
}
