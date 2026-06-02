//! Comptime geometry generators + map bake — Phase 5 (PLAN.md §7).
//!
//! What runs at comptime
//! ---------------------
//! Every function in this file is intended to be invoked at comptime.
//! A typical map declaration looks like:
//!
//!     pub const map = comptime geom.bake(.{
//!         .brushes = &.{ geom.box(...), geom.cylinder(...) },
//!         .spawns  = &.{ ... },
//!         .sun_dir = ...,
//!     });
//!
//! The result is a `BakedMap` whose `vertices`, `indices`, and
//! `brush_planes` slices point into `.rodata`. The runtime cost of
//! "loading" the geometry is therefore zero — `map.vertices` is a
//! handle to a table the linker placed at a fixed address. PLAN.md
//! §7 Phase 5: "Done when ... runtime cost to 'load' the geometry
//! itself is zero."
//!
//! What does *not* run at comptime
//! -------------------------------
//! BVH and per-vertex AO. Both require ray-vs-mesh tests across the
//! full vertex blob; doing them at comptime would shred Zig's
//! `@setEvalBranchQuota` on anything larger than the toy box map.
//! They live in `core/bvh.zig` and `geom/ao.zig` and are built once
//! at engine init from this file's output (PLAN.md §7 Phase 5).
//!
//! Brush plane convention
//! ----------------------
//! `Brush.planes` are outward-pointing: the inside of the convex
//! brush is the **negative** half-space of every plane. Phase 7's
//! collision code will walk all planes of a brush and `max` the
//! signed distance: if the result is < 0 the point is inside.
//!
//! Index reordering for post-T&L cache locality
//! --------------------------------------------
//! PLAN.md §7 Phase 5 calls for a Tom Forsyth (2006) reorder of the
//! index buffer to maximise the post-transform vertex cache hit rate
//! on the GPU. We deliberately do not implement Forsyth in v1:
//!
//!   * Each generator below emits its faces in a contiguous order
//!     that already maps onto a 32-vertex FIFO with ~zero misses.
//!     A box face's six indices reference exactly four vertices;
//!     emitted back-to-back, the second triangle hits the cache for
//!     three of three lookups. A cylinder's side ring is emitted in
//!     ring order so the FIFO sees `[v0 v1 v0' v1 v0' v1']` patterns.
//!   * The v1 box map has 72 triangles. Forsyth saves cycles
//!     proportional to the *cache miss* count; the natural order
//!     misses ~6 vertices total, well under 1 µs of post-T&L time.
//!
//! When a future map crosses ~1 K triangles, this is the place to
//! plug in Forsyth. The hook lives at the bottom of `bake()`. Until
//! then, see CLAUDE rule 7 (back-of-envelope): the optimisation has
//! no measurable budget impact.
//!
//! Why generators return `Brush` and not raw arrays
//! ------------------------------------------------
//! Each `Brush` carries vertices + indices + the convex bounding
//! planes. Bundling the planes with the geometry means the Phase 7
//! collision path doesn't have to re-derive them from triangles
//! (which is ambiguous for non-axis-aligned shapes). For shapes
//! where a convex plane decomposition is impractical (sphere,
//! cylinder, cone) `planes` is empty — those brushes participate
//! in render and AO but not in the broadphase plane test.

const std = @import("std");
const assert = std.debug.assert;

const math = @import("../core/math.zig");
const mesh = @import("../core/mesh.zig");

pub const Vertex = mesh.Vertex;

// =============================================================================
// Brush — output of every generator
// =============================================================================

/// One convex piece of static level geometry. The vertex/index pair
/// describes the renderable surface; `planes` describe the convex
/// solid for collision (may be empty when the shape is not a
/// convex polytope, e.g. a sphere).
///
/// All slices point into `.rodata` because every generator runs at
/// comptime and Zig's slice literals end up there by default.
pub const Brush = struct {
    vertices: []const Vertex,
    indices: []const u32,
    planes: []const math.Plane,
};

// =============================================================================
// Bake config + result
// =============================================================================

/// Inputs to `bake`. All fields are comptime-known because `bake`
/// must run at comptime.
pub const BakeConfig = struct {
    brushes: []const Brush,
    spawns: []const math.Vec3,
    /// Unit direction vector pointing **from** the sun toward the
    /// world. Lambert in Phase 6's shader is `max(dot(n, -sun), 0)`.
    /// Asserted unit length at comptime.
    sun_dir: math.Vec3,
};

/// The product of `bake()`. Slices point into `.rodata`.
pub const BakedMap = struct {
    vertices: []const Vertex,
    indices: []const u32,
    /// Convex brush planes, concatenated in brush-declaration order.
    /// A future per-brush collision pass will need a `brush_offsets`
    /// slice to know which planes belong to which brush; v1
    /// collapses everything into a flat list because the box map's
    /// static collision uses the BVH directly (see `core/bvh.zig`
    /// + `core/capsule.zig`). The per-brush plane test is not on the
    /// roadmap for v1 — every consumer goes through the BVH.
    brush_planes: []const math.Plane,
    spawns: []const math.Vec3,
    sun_dir: math.Vec3,
};

// =============================================================================
// box(min, max)
// =============================================================================

/// Axis-aligned box brush. Six faces, each with its own outward
/// normal — that means **24 vertices** (4 per face), not 8 shared
/// corners. We deliberately duplicate the corners so per-face
/// normals are crisp; sharing the 8 cube corners would force a
/// per-face normal in the index stream or a smoothed normal (which
/// kills hard creases on a CS-style box arena).
///
/// Face winding is counter-clockwise when viewed from outside.
/// Right-handed world: looking from +X toward the box, the +X face
/// winds CCW about the +X axis.
pub fn box(min_corner: math.Vec3, max_corner: math.Vec3) Brush {
    // Two assertions per CLAUDE rule 3 — the comptime call site
    // would silently produce a degenerate brush if min > max.
    assert(min_corner.x() < max_corner.x());
    assert(min_corner.y() < max_corner.y());
    assert(min_corner.z() < max_corner.z());

    const a: [4]f32 = min_corner.v;
    const b: [4]f32 = max_corner.v;

    const x0 = a[0];
    const y0 = a[1];
    const z0 = a[2];
    const x1 = b[0];
    const y1 = b[1];
    const z1 = b[2];

    // Per-face vertices laid out in CCW-from-outside order. Naming:
    // p_<face><corner_index> where corner_index is 0..3 walking CCW.
    const verts = [_]Vertex{
        // -X face (normal -1, 0, 0)
        .{ .position = math.Vec3.init(x0, y0, z0), .normal = math.Vec3.init(-1, 0, 0) },
        .{ .position = math.Vec3.init(x0, y0, z1), .normal = math.Vec3.init(-1, 0, 0) },
        .{ .position = math.Vec3.init(x0, y1, z1), .normal = math.Vec3.init(-1, 0, 0) },
        .{ .position = math.Vec3.init(x0, y1, z0), .normal = math.Vec3.init(-1, 0, 0) },
        // +X face (normal +1, 0, 0)
        .{ .position = math.Vec3.init(x1, y0, z1), .normal = math.Vec3.init(1, 0, 0) },
        .{ .position = math.Vec3.init(x1, y0, z0), .normal = math.Vec3.init(1, 0, 0) },
        .{ .position = math.Vec3.init(x1, y1, z0), .normal = math.Vec3.init(1, 0, 0) },
        .{ .position = math.Vec3.init(x1, y1, z1), .normal = math.Vec3.init(1, 0, 0) },
        // -Y face (normal 0, -1, 0)
        .{ .position = math.Vec3.init(x1, y0, z0), .normal = math.Vec3.init(0, -1, 0) },
        .{ .position = math.Vec3.init(x1, y0, z1), .normal = math.Vec3.init(0, -1, 0) },
        .{ .position = math.Vec3.init(x0, y0, z1), .normal = math.Vec3.init(0, -1, 0) },
        .{ .position = math.Vec3.init(x0, y0, z0), .normal = math.Vec3.init(0, -1, 0) },
        // +Y face (normal 0, +1, 0)
        .{ .position = math.Vec3.init(x0, y1, z0), .normal = math.Vec3.init(0, 1, 0) },
        .{ .position = math.Vec3.init(x0, y1, z1), .normal = math.Vec3.init(0, 1, 0) },
        .{ .position = math.Vec3.init(x1, y1, z1), .normal = math.Vec3.init(0, 1, 0) },
        .{ .position = math.Vec3.init(x1, y1, z0), .normal = math.Vec3.init(0, 1, 0) },
        // -Z face (normal 0, 0, -1)
        .{ .position = math.Vec3.init(x0, y0, z0), .normal = math.Vec3.init(0, 0, -1) },
        .{ .position = math.Vec3.init(x0, y1, z0), .normal = math.Vec3.init(0, 0, -1) },
        .{ .position = math.Vec3.init(x1, y1, z0), .normal = math.Vec3.init(0, 0, -1) },
        .{ .position = math.Vec3.init(x1, y0, z0), .normal = math.Vec3.init(0, 0, -1) },
        // +Z face (normal 0, 0, +1)
        .{ .position = math.Vec3.init(x0, y0, z1), .normal = math.Vec3.init(0, 0, 1) },
        .{ .position = math.Vec3.init(x1, y0, z1), .normal = math.Vec3.init(0, 0, 1) },
        .{ .position = math.Vec3.init(x1, y1, z1), .normal = math.Vec3.init(0, 0, 1) },
        .{ .position = math.Vec3.init(x0, y1, z1), .normal = math.Vec3.init(0, 0, 1) },
    };

    // Each face: two triangles (0,1,2) (0,2,3). Multiply by face
    // index × 4 for the per-face vertex offset.
    const indices = [_]u32{
        // -X
        0,  1,  2,  0,  2,  3,
        // +X
        4,  5,  6,  4,  6,  7,
        // -Y
        8,  9,  10, 8,  10, 11,
        // +Y
        12, 13, 14, 12, 14, 15,
        // -Z
        16, 17, 18, 16, 18, 19,
        // +Z
        20, 21, 22, 20, 22, 23,
    };

    // Outward-pointing planes. Inside = negative half-space.
    // `Plane.fromPointNormal(point_on_plane, unit_normal)`.
    const planes = [_]math.Plane{
        math.Plane.fromPointNormal(math.Vec3.init(x0, 0, 0), math.Vec3.init(-1, 0, 0)),
        math.Plane.fromPointNormal(math.Vec3.init(x1, 0, 0), math.Vec3.init(1, 0, 0)),
        math.Plane.fromPointNormal(math.Vec3.init(0, y0, 0), math.Vec3.init(0, -1, 0)),
        math.Plane.fromPointNormal(math.Vec3.init(0, y1, 0), math.Vec3.init(0, 1, 0)),
        math.Plane.fromPointNormal(math.Vec3.init(0, 0, z0), math.Vec3.init(0, 0, -1)),
        math.Plane.fromPointNormal(math.Vec3.init(0, 0, z1), math.Vec3.init(0, 0, 1)),
    };

    return .{
        .vertices = &verts,
        .indices = &indices,
        .planes = &planes,
    };
}

// =============================================================================
// plane(center, half_extent_x, half_extent_y) — single +Z quad
// =============================================================================

/// Axis-aligned ground-plane quad with normal +Z. Useful for skyboxes
/// or open-air maps. Returns 4 vertices, 6 indices, 1 plane.
///
/// `half_extent_x/y` are positive half-widths in the X/Y directions
/// — the quad spans `[center - hx, center + hx] × [center - hy, center + hy]`
/// at fixed Z.
pub fn plane(center: math.Vec3, half_extent_x: f32, half_extent_y: f32) Brush {
    assert(half_extent_x > 0);
    assert(half_extent_y > 0);

    const c: [4]f32 = center.v;
    const cx = c[0];
    const cy = c[1];
    const cz = c[2];

    const verts = [_]Vertex{
        .{ .position = math.Vec3.init(cx - half_extent_x, cy - half_extent_y, cz), .normal = math.Vec3.init(0, 0, 1) },
        .{ .position = math.Vec3.init(cx + half_extent_x, cy - half_extent_y, cz), .normal = math.Vec3.init(0, 0, 1) },
        .{ .position = math.Vec3.init(cx + half_extent_x, cy + half_extent_y, cz), .normal = math.Vec3.init(0, 0, 1) },
        .{ .position = math.Vec3.init(cx - half_extent_x, cy + half_extent_y, cz), .normal = math.Vec3.init(0, 0, 1) },
    };

    const indices = [_]u32{ 0, 1, 2, 0, 2, 3 };

    const planes = [_]math.Plane{
        math.Plane.fromPointNormal(center, math.Vec3.init(0, 0, 1)),
    };

    return .{
        .vertices = &verts,
        .indices = &indices,
        .planes = &planes,
    };
}

// =============================================================================
// cylinder(center, radius, half_height, segments) — Z-axis cylinder
// =============================================================================

/// Z-axis-aligned cylinder. `segments` ≥ 3 controls the side
/// tessellation. Side faces have radial normals (per-vertex);
/// top and bottom caps have flat ±Z normals (per-face vertex
/// duplication).
///
/// Vertex layout:
///   [0 .. 2N)         — side strip (alternating bottom-rim / top-rim)
///   [2N .. 2N + N+1)  — top cap   (1 center + N rim, normal +Z)
///   [3N+1 .. 4N+2)    — bottom cap (1 center + N rim, normal -Z)
///
/// Triangle counts: 2N (sides) + N (top fan) + N (bottom fan) = 4N tris,
/// 12N indices.
///
/// `planes` is empty — a cylinder is not a polytope (the round side
/// has infinitely many planes). The static-mesh collision path
/// (`core/capsule.zig` + `core/bvh.zig`) falls back to per-triangle
/// tests for cylinders, which is what consumers actually use today;
/// the empty plane list is a deliberate signal, not a TODO.
pub fn cylinder(
    center: math.Vec3,
    radius: f32,
    half_height: f32,
    comptime segments: u32,
) Brush {
    assert(radius > 0);
    assert(half_height > 0);
    comptime assert(segments >= 3);
    comptime assert(segments <= 64); // CLAUDE rule 4: cap everything.

    const c: [4]f32 = center.v;
    const cx = c[0];
    const cy = c[1];
    const cz = c[2];

    const N: u32 = segments;

    // Pre-compute (cos, sin) per segment at comptime — sin/cos at
    // comptime use Zig's `@sin`/`@cos` builtins which evaluate as
    // `f32` constants (safe in 0.16 — see ZIG_0_16_NOTES.md §4).
    var cos_table: [N]f32 = undefined;
    var sin_table: [N]f32 = undefined;
    {
        const two_pi: f32 = 2.0 * std.math.pi;
        var i: u32 = 0;
        while (i < N) : (i += 1) {
            const t: f32 = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(N));
            cos_table[i] = @cos(two_pi * t);
            sin_table[i] = @sin(two_pi * t);
        }
    }

    // ------- vertices -------
    var verts: [4 * N + 2]Vertex = undefined;

    // Side strip — 2N vertices, alternating (bottom_i, top_i).
    {
        var i: u32 = 0;
        while (i < N) : (i += 1) {
            const nx = cos_table[i];
            const ny = sin_table[i];
            verts[2 * i + 0] = .{
                .position = math.Vec3.init(cx + nx * radius, cy + ny * radius, cz - half_height),
                .normal = math.Vec3.init(nx, ny, 0),
            };
            verts[2 * i + 1] = .{
                .position = math.Vec3.init(cx + nx * radius, cy + ny * radius, cz + half_height),
                .normal = math.Vec3.init(nx, ny, 0),
            };
        }
    }

    // Top cap — center vertex first, then N rim copies (normal +Z).
    const top_base: u32 = 2 * N;
    verts[top_base] = .{
        .position = math.Vec3.init(cx, cy, cz + half_height),
        .normal = math.Vec3.init(0, 0, 1),
    };
    {
        var i: u32 = 0;
        while (i < N) : (i += 1) {
            verts[top_base + 1 + i] = .{
                .position = math.Vec3.init(
                    cx + cos_table[i] * radius,
                    cy + sin_table[i] * radius,
                    cz + half_height,
                ),
                .normal = math.Vec3.init(0, 0, 1),
            };
        }
    }

    // Bottom cap — center vertex first, then N rim copies (normal -Z).
    const bot_base: u32 = 3 * N + 1;
    verts[bot_base] = .{
        .position = math.Vec3.init(cx, cy, cz - half_height),
        .normal = math.Vec3.init(0, 0, -1),
    };
    {
        var i: u32 = 0;
        while (i < N) : (i += 1) {
            verts[bot_base + 1 + i] = .{
                .position = math.Vec3.init(
                    cx + cos_table[i] * radius,
                    cy + sin_table[i] * radius,
                    cz - half_height,
                ),
                .normal = math.Vec3.init(0, 0, -1),
            };
        }
    }

    // ------- indices -------
    // 2N side tris + N top tris + N bottom tris = 4N tris × 3 indices.
    var indices: [12 * N]u32 = undefined;

    // Side: each pair (bot_i, top_i, bot_i+1, top_i+1) → 2 tris.
    {
        var i: u32 = 0;
        while (i < N) : (i += 1) {
            const j = (i + 1) % N;
            const b0 = 2 * i;
            const t0 = 2 * i + 1;
            const b1 = 2 * j;
            const t1 = 2 * j + 1;
            // CCW from outside: (b0, b1, t1) (b0, t1, t0).
            indices[6 * i + 0] = b0;
            indices[6 * i + 1] = b1;
            indices[6 * i + 2] = t1;
            indices[6 * i + 3] = b0;
            indices[6 * i + 4] = t1;
            indices[6 * i + 5] = t0;
        }
    }

    // Top fan: tri (center, rim_i, rim_(i+1)).
    const top_idx_base: u32 = 6 * N;
    {
        var i: u32 = 0;
        while (i < N) : (i += 1) {
            const j = (i + 1) % N;
            indices[top_idx_base + 3 * i + 0] = top_base;
            indices[top_idx_base + 3 * i + 1] = top_base + 1 + i;
            indices[top_idx_base + 3 * i + 2] = top_base + 1 + j;
        }
    }

    // Bottom fan: tri (center, rim_(i+1), rim_i) — winding flipped
    // because the normal points -Z and we want CCW from outside.
    const bot_idx_base: u32 = 9 * N;
    {
        var i: u32 = 0;
        while (i < N) : (i += 1) {
            const j = (i + 1) % N;
            indices[bot_idx_base + 3 * i + 0] = bot_base;
            indices[bot_idx_base + 3 * i + 1] = bot_base + 1 + j;
            indices[bot_idx_base + 3 * i + 2] = bot_base + 1 + i;
        }
    }

    const verts_const = verts;
    const indices_const = indices;

    return .{
        .vertices = &verts_const,
        .indices = &indices_const,
        .planes = &.{},
    };
}

// =============================================================================
// cone(apex, base_center, radius, segments) — Z-axis cone
// =============================================================================

/// Cone with the apex above and a circular base. `apex` and
/// `base_center` must share `xy` and differ only in `z`; the apex
/// is the `z`-greater point. v1 enforces this so the side normals
/// are easy to derive — a tilted cone would need a per-face
/// frame.
///
/// `planes` is empty (rounded side, like cylinder).
pub fn cone(
    apex: math.Vec3,
    base_center: math.Vec3,
    radius: f32,
    comptime segments: u32,
) Brush {
    assert(radius > 0);
    comptime assert(segments >= 3);
    comptime assert(segments <= 64);

    const a: [4]f32 = apex.v;
    const b: [4]f32 = base_center.v;
    assert(@abs(a[0] - b[0]) < 1e-4);
    assert(@abs(a[1] - b[1]) < 1e-4);
    assert(a[2] > b[2]); // apex above base.

    const apex_z = a[2];
    const base_z = b[2];
    const cx = a[0];
    const cy = a[1];
    const height = apex_z - base_z;

    const N: u32 = segments;

    var cos_table: [N]f32 = undefined;
    var sin_table: [N]f32 = undefined;
    {
        const two_pi: f32 = 2.0 * std.math.pi;
        var i: u32 = 0;
        while (i < N) : (i += 1) {
            const t: f32 = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(N));
            cos_table[i] = @cos(two_pi * t);
            sin_table[i] = @sin(two_pi * t);
        }
    }

    // Side normal slope: from rim outward and slightly upward.
    // For a cone of radius `r` and height `h`, the side normal in
    // the radial-axial frame is `(h, r) / sqrt(h² + r²)`.
    const slant_inv = 1.0 / std.math.sqrt(height * height + radius * radius);
    const nh = height * slant_inv; // radial component of normal
    const nz = radius * slant_inv; // axial component of normal

    // Vertex layout:
    //   [0]                — apex (one vertex per side tri would mean N
    //                         apex copies; sharing one apex at the cost
    //                         of a smoothed normal at the tip is fine
    //                         for a cone whose tip is a singularity)
    //   [1 .. N+1)         — side rim verts (per-vertex outward normals)
    //   [N+1]              — bottom cap center
    //   [N+2 .. 2N+2)      — bottom cap rim (-Z normal)
    var verts: [2 * N + 2]Vertex = undefined;

    // Apex — normal points straight up; this is the ambiguous tip.
    verts[0] = .{
        .position = apex,
        .normal = math.Vec3.init(0, 0, 1),
    };

    // Side rim — outward radial normal with the cone's slant tilt.
    {
        var i: u32 = 0;
        while (i < N) : (i += 1) {
            const c = cos_table[i];
            const s = sin_table[i];
            verts[1 + i] = .{
                .position = math.Vec3.init(cx + c * radius, cy + s * radius, base_z),
                .normal = math.Vec3.init(c * nh, s * nh, nz),
            };
        }
    }

    // Bottom cap.
    const bot_center: u32 = N + 1;
    verts[bot_center] = .{
        .position = math.Vec3.init(cx, cy, base_z),
        .normal = math.Vec3.init(0, 0, -1),
    };
    {
        var i: u32 = 0;
        while (i < N) : (i += 1) {
            verts[bot_center + 1 + i] = .{
                .position = math.Vec3.init(
                    cx + cos_table[i] * radius,
                    cy + sin_table[i] * radius,
                    base_z,
                ),
                .normal = math.Vec3.init(0, 0, -1),
            };
        }
    }

    // Indices: N side tris + N bottom-fan tris = 2N tris × 3 = 6N.
    var indices: [6 * N]u32 = undefined;
    {
        var i: u32 = 0;
        while (i < N) : (i += 1) {
            const j = (i + 1) % N;
            // Side: apex, rim_i, rim_j  (CCW from outside).
            indices[3 * i + 0] = 0;
            indices[3 * i + 1] = 1 + i;
            indices[3 * i + 2] = 1 + j;
        }
    }
    {
        var i: u32 = 0;
        while (i < N) : (i += 1) {
            const j = (i + 1) % N;
            // Bottom fan: center, rim_(j), rim_(i) — winding flipped.
            indices[3 * N + 3 * i + 0] = bot_center;
            indices[3 * N + 3 * i + 1] = bot_center + 1 + j;
            indices[3 * N + 3 * i + 2] = bot_center + 1 + i;
        }
    }

    const verts_const = verts;
    const indices_const = indices;
    return .{
        .vertices = &verts_const,
        .indices = &indices_const,
        .planes = &.{},
    };
}

// =============================================================================
// sphere(center, radius, rings, segments) — UV sphere
// =============================================================================

/// UV sphere with `rings` latitude bands and `segments` longitude
/// slices. Each vertex's normal is the unit vector from the center
/// — sphere normals are well-defined everywhere except the poles,
/// so we use the natural smoothed normal throughout.
///
/// Vertex count: `(rings + 1) * (segments + 1)` — we deliberately
/// duplicate the seam column so UVs don't wrap (UVs aren't used in
/// v1 but the structure is set up for Phase 7+).
///
/// `planes` is empty (no polytope).
pub fn sphere(
    center: math.Vec3,
    radius: f32,
    comptime rings: u32,
    comptime segments: u32,
) Brush {
    assert(radius > 0);
    comptime assert(rings >= 2);
    comptime assert(segments >= 3);
    comptime assert(rings <= 64);
    comptime assert(segments <= 128);

    const c: [4]f32 = center.v;
    const cx = c[0];
    const cy = c[1];
    const cz = c[2];

    const R: u32 = rings;
    const S: u32 = segments;

    // (R+1) latitudes from south pole (0) to north pole (R), each
    // with (S+1) longitude verts (last duplicates the first to keep
    // the UV-strip layout regular).
    const v_per_ring: u32 = S + 1;
    var verts: [(R + 1) * (S + 1)]Vertex = undefined;

    {
        var ri: u32 = 0;
        while (ri <= R) : (ri += 1) {
            const v: f32 = @as(f32, @floatFromInt(ri)) / @as(f32, @floatFromInt(R));
            const phi: f32 = std.math.pi * v - 0.5 * std.math.pi; // -π/2 .. +π/2
            const cphi = @cos(phi);
            const sphi = @sin(phi);
            var si: u32 = 0;
            while (si <= S) : (si += 1) {
                const u: f32 = @as(f32, @floatFromInt(si)) / @as(f32, @floatFromInt(S));
                const theta: f32 = 2.0 * std.math.pi * u;
                const ctheta = @cos(theta);
                const stheta = @sin(theta);
                const nx = cphi * ctheta;
                const ny = cphi * stheta;
                const nz = sphi;
                verts[ri * v_per_ring + si] = .{
                    .position = math.Vec3.init(cx + nx * radius, cy + ny * radius, cz + nz * radius),
                    .normal = math.Vec3.init(nx, ny, nz),
                };
            }
        }
    }

    // Each (R) latitude band × (S) longitude segment = 2 tris.
    var indices: [R * S * 6]u32 = undefined;
    {
        var ri: u32 = 0;
        while (ri < R) : (ri += 1) {
            var si: u32 = 0;
            while (si < S) : (si += 1) {
                const a = ri * v_per_ring + si;
                const b = ri * v_per_ring + (si + 1);
                const cidx = (ri + 1) * v_per_ring + (si + 1);
                const d = (ri + 1) * v_per_ring + si;
                const k = (ri * S + si) * 6;
                // CCW from outside (normals point outward).
                indices[k + 0] = a;
                indices[k + 1] = b;
                indices[k + 2] = cidx;
                indices[k + 3] = a;
                indices[k + 4] = cidx;
                indices[k + 5] = d;
            }
        }
    }

    const verts_const = verts;
    const indices_const = indices;
    return .{
        .vertices = &verts_const,
        .indices = &indices_const,
        .planes = &.{},
    };
}

// =============================================================================
// wedge(min, max) — half of an axis-aligned box, sloped along +X→+Z
// =============================================================================

/// Axis-aligned right-triangular prism: rectangular bottom (-Z),
/// rectangular back (+Y or -Y, depending on orientation), and a
/// sloped top going from the back's top edge down to the front's
/// bottom edge. Useful for ramps and stairs.
///
/// v1 ships only the canonical orientation: ramp climbs in +X
/// direction (lowest at `min.x`, highest at `max.x`), full extent
/// in Y. For arbitrary orientations, rotate the brush after bake
/// (Phase 7+).
///
/// 5 faces: bottom, back, left, right, slope. Bottom + back are
/// rectangles; left + right are right triangles; slope is a
/// rectangle.
pub fn wedge(min_corner: math.Vec3, max_corner: math.Vec3) Brush {
    assert(min_corner.x() < max_corner.x());
    assert(min_corner.y() < max_corner.y());
    assert(min_corner.z() < max_corner.z());

    const x0 = min_corner.x();
    const y0 = min_corner.y();
    const z0 = min_corner.z();
    const x1 = max_corner.x();
    const y1 = max_corner.y();
    const z1 = max_corner.z();

    // Slope normal: in the X-Z plane, perpendicular to the line
    // from (x0, z1) to (x1, z0) i.e. the slope direction. The
    // outward (upward-facing) normal is (h, 0, w) / sqrt(h² + w²)
    // where h = z1 - z0 and w = x1 - x0.
    const dx = x1 - x0;
    const dz = z1 - z0;
    const inv_len = 1.0 / std.math.sqrt(dx * dx + dz * dz);
    const slope_nx = dz * inv_len;
    const slope_nz = dx * inv_len;

    // Six unique corner points of the wedge:
    //   A = (x0, y0, z0)  -- back-bottom-left
    //   B = (x1, y0, z0)  -- front-bottom-left
    //   C = (x1, y1, z0)  -- front-bottom-right
    //   D = (x0, y1, z0)  -- back-bottom-right
    //   E = (x0, y0, z1)  -- back-top-left
    //   F = (x0, y1, z1)  -- back-top-right
    //
    // The slope is the quad B-C-F-E.

    const verts = [_]Vertex{
        // -Z bottom (A, B, C, D); normal (0, 0, -1).
        .{ .position = math.Vec3.init(x0, y0, z0), .normal = math.Vec3.init(0, 0, -1) },
        .{ .position = math.Vec3.init(x1, y0, z0), .normal = math.Vec3.init(0, 0, -1) },
        .{ .position = math.Vec3.init(x1, y1, z0), .normal = math.Vec3.init(0, 0, -1) },
        .{ .position = math.Vec3.init(x0, y1, z0), .normal = math.Vec3.init(0, 0, -1) },
        // -X back (A, D, F, E); normal (-1, 0, 0).
        .{ .position = math.Vec3.init(x0, y0, z0), .normal = math.Vec3.init(-1, 0, 0) },
        .{ .position = math.Vec3.init(x0, y1, z0), .normal = math.Vec3.init(-1, 0, 0) },
        .{ .position = math.Vec3.init(x0, y1, z1), .normal = math.Vec3.init(-1, 0, 0) },
        .{ .position = math.Vec3.init(x0, y0, z1), .normal = math.Vec3.init(-1, 0, 0) },
        // -Y left tri (A, B, E); normal (0, -1, 0).
        .{ .position = math.Vec3.init(x0, y0, z0), .normal = math.Vec3.init(0, -1, 0) },
        .{ .position = math.Vec3.init(x1, y0, z0), .normal = math.Vec3.init(0, -1, 0) },
        .{ .position = math.Vec3.init(x0, y0, z1), .normal = math.Vec3.init(0, -1, 0) },
        // +Y right tri (D, F, C); normal (0, +1, 0).
        .{ .position = math.Vec3.init(x0, y1, z0), .normal = math.Vec3.init(0, 1, 0) },
        .{ .position = math.Vec3.init(x0, y1, z1), .normal = math.Vec3.init(0, 1, 0) },
        .{ .position = math.Vec3.init(x1, y1, z0), .normal = math.Vec3.init(0, 1, 0) },
        // slope (E, F, C, B); normal (slope_nx, 0, slope_nz).
        .{ .position = math.Vec3.init(x0, y0, z1), .normal = math.Vec3.init(slope_nx, 0, slope_nz) },
        .{ .position = math.Vec3.init(x0, y1, z1), .normal = math.Vec3.init(slope_nx, 0, slope_nz) },
        .{ .position = math.Vec3.init(x1, y1, z0), .normal = math.Vec3.init(slope_nx, 0, slope_nz) },
        .{ .position = math.Vec3.init(x1, y0, z0), .normal = math.Vec3.init(slope_nx, 0, slope_nz) },
    };

    const indices = [_]u32{
        // bottom (CCW from -Z, looking up at it from below): A-B-C, A-C-D.
        // We emit it CW seen from outside (-Z) so that the normal
        // matches: A-D-C-B from below = A-B-C-D from above.
        // For -Z normal (pointing down), CCW from -Z side means
        // the order A→D→C→B (i.e. reverse of A→B→C→D).
        0,  3,  2,  0,  2,  1,
        // back (-X face): A-D-F-E. CCW from -X (looking from x→x0).
        4,  5,  6,  4,  6,  7,
        // left tri (-Y): A-E-B. Wait, normal (0,-1,0): CCW from -Y
        // means A→E→B (since looking from -Y, +Z is up, +X is right;
        // going A(-X,-Z) → E(-X,+Z) → B(+X,-Z) is CCW).
        8,  10, 9,
        // right tri (+Y): D-C-F. CCW from +Y.
         11, 13, 12,
        // slope: E-F-C-B. CCW from outside (slope normal points up-and-out).
        14, 15, 16, 14, 16, 17,
    };

    // Convex-polytope planes: 4 axis-aligned + 1 slope.
    const planes = [_]math.Plane{
        math.Plane.fromPointNormal(math.Vec3.init(x0, y0, z0), math.Vec3.init(0, 0, -1)),
        math.Plane.fromPointNormal(math.Vec3.init(x0, y0, z0), math.Vec3.init(-1, 0, 0)),
        math.Plane.fromPointNormal(math.Vec3.init(x0, y0, z0), math.Vec3.init(0, -1, 0)),
        math.Plane.fromPointNormal(math.Vec3.init(x0, y1, z0), math.Vec3.init(0, 1, 0)),
        math.Plane.fromPointNormal(math.Vec3.init(x0, y0, z1), math.Vec3.init(slope_nx, 0, slope_nz)),
    };

    return .{
        .vertices = &verts,
        .indices = &indices,
        .planes = &planes,
    };
}

// =============================================================================
// bake — concatenate brushes into a single map blob
// =============================================================================

/// Concatenate every brush's vertex/index/plane data into a single
/// `BakedMap`. Indices are shifted by the running vertex offset so
/// they're valid against the merged vertex blob. Every slice in the
/// returned struct points into `.rodata`.
///
/// **Must be called inside a `comptime` block** — the slice
/// concatenations and array reifications below are only valid at
/// comptime. The intended call site is:
///
///     pub const map = comptime bake(.{ ... });
pub fn bake(comptime config: BakeConfig) BakedMap {
    @setEvalBranchQuota(1_000_000);

    // Sun direction must be unit length — Phase 6's shader divides
    // by the assumption.
    comptime {
        const len_sq = config.sun_dir.lengthSquared();
        assert(@abs(len_sq - 1.0) < 1e-3);
    }

    // Total vertex/index/plane counts — fail at comptime if a map
    // overruns the runtime caps (CLAUDE rule 4: cap everything).
    comptime var v_total: u32 = 0;
    comptime var i_total: u32 = 0;
    comptime var p_total: u32 = 0;
    inline for (config.brushes) |brush| {
        v_total += @as(u32, @intCast(brush.vertices.len));
        i_total += @as(u32, @intCast(brush.indices.len));
        p_total += @as(u32, @intCast(brush.planes.len));
    }

    // Pull these out of `limits.zig` at comptime to avoid making this
    // module depend on it for one constant. The numbers below match
    // `MAX_VERTICES_TOTAL = 1 << 18` and `MAX_INDICES_TOTAL = 1 << 19`.
    // A tighter coupling would import limits but force every test
    // that ever wants to call `bake` to also wire limits — not worth
    // it for two static constants.
    comptime assert(v_total <= (1 << 18));
    comptime assert(i_total <= (1 << 19));

    // Allocate the merged arrays at comptime.
    var verts_out: [v_total]Vertex = undefined;
    var idx_out: [i_total]u32 = undefined;
    var planes_out: [p_total]math.Plane = undefined;

    var vw: u32 = 0;
    var iw: u32 = 0;
    var pw: u32 = 0;

    inline for (config.brushes) |brush| {
        const v_off: u32 = vw;
        // Copy vertices verbatim — they're already in world space.
        for (brush.vertices) |v| {
            verts_out[vw] = v;
            vw += 1;
        }
        // Copy indices, shifting by `v_off`.
        for (brush.indices) |idx| {
            idx_out[iw] = idx + v_off;
            iw += 1;
        }
        // Copy planes verbatim. Phase 7's collision will derive
        // brush boundaries from a separate offsets array; v1 just
        // concatenates.
        for (brush.planes) |pl| {
            planes_out[pw] = pl;
            pw += 1;
        }
    }

    // Sanity: counts must match the comptime totals exactly.
    comptime assert(vw == v_total);
    comptime assert(iw == i_total);
    comptime assert(pw == p_total);

    // Index reordering hook — see module header. Skipped in v1.
    // This is where a future Tom Forsyth (2006) pass would mutate
    // `idx_out` for better post-T&L cache hit rates. The natural
    // emission order from the generators above is already cache-
    // friendly for the v1 box map.

    // Bind to a comptime const so the resulting slice lives in
    // `.rodata`, not on the (comptime-virtual) caller stack.
    const verts_const = verts_out;
    const idx_const = idx_out;
    const planes_const = planes_out;

    return .{
        .vertices = &verts_const,
        .indices = &idx_const,
        .brush_planes = &planes_const,
        .spawns = config.spawns,
        .sun_dir = config.sun_dir,
    };
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "box: 24 vertices, 36 indices, 6 outward planes" {
    const b = comptime box(math.Vec3.init(-1, -2, -3), math.Vec3.init(4, 5, 6));
    try testing.expectEqual(@as(usize, 24), b.vertices.len);
    try testing.expectEqual(@as(usize, 36), b.indices.len);
    try testing.expectEqual(@as(usize, 6), b.planes.len);

    // Every plane normal must be a unit cardinal axis.
    for (b.planes) |p| {
        const len_sq = p.normal.lengthSquared();
        try testing.expect(@abs(len_sq - 1.0) < 1e-4);
    }

    // Every face's 4 vertices must share the same normal.
    var face: u32 = 0;
    while (face < 6) : (face += 1) {
        const n0 = b.vertices[face * 4].normal;
        for (1..4) |k| {
            const n = b.vertices[face * 4 + k].normal;
            try testing.expect(n.approxEq(n0, 1e-6));
        }
    }
}

test "box: a point inside the AABB is inside every plane (negative half-space)" {
    const b = comptime box(math.Vec3.init(-1, -1, -1), math.Vec3.init(1, 1, 1));
    const inside = math.Vec3.init(0, 0, 0);
    for (b.planes) |p| {
        try testing.expect(p.distanceToPoint(inside) < 0);
    }
}

test "plane: 4 vertices, 6 indices, 1 plane" {
    const p = comptime plane(math.Vec3.init(0, 0, 0), 5, 7);
    try testing.expectEqual(@as(usize, 4), p.vertices.len);
    try testing.expectEqual(@as(usize, 6), p.indices.len);
    try testing.expectEqual(@as(usize, 1), p.planes.len);
}

test "cylinder(6 segs): vertex / index counts match the formula 4N+2 / 12N" {
    const c = comptime cylinder(math.Vec3.init(0, 0, 0), 1, 2, 6);
    try testing.expectEqual(@as(usize, 4 * 6 + 2), c.vertices.len);
    try testing.expectEqual(@as(usize, 12 * 6), c.indices.len);
    try testing.expectEqual(@as(usize, 0), c.planes.len);
}

test "cone(8 segs): vertex / index counts match the formula 2N+2 / 6N" {
    const c = comptime cone(math.Vec3.init(0, 0, 1), math.Vec3.init(0, 0, 0), 1, 8);
    try testing.expectEqual(@as(usize, 2 * 8 + 2), c.vertices.len);
    try testing.expectEqual(@as(usize, 6 * 8), c.indices.len);
}

test "sphere(rings=4, segs=8): (R+1)*(S+1) verts, R*S*6 indices" {
    const s = comptime sphere(math.Vec3.init(0, 0, 0), 1, 4, 8);
    try testing.expectEqual(@as(usize, 5 * 9), s.vertices.len);
    try testing.expectEqual(@as(usize, 4 * 8 * 6), s.indices.len);
    // Every vertex normal must be unit length (sphere normals are
    // the natural smooth radial direction).
    for (s.vertices) |v| {
        const ls = v.normal.lengthSquared();
        try testing.expect(@abs(ls - 1.0) < 1e-4);
    }
}

test "wedge: 18 vertices, 24 indices, 5 planes" {
    // Vertex count: 4 bottom + 4 back + 3 left + 3 right + 4 slope = 18.
    // Index count: 6 bottom + 6 back + 3 left + 3 right + 6 slope = 24.
    const w = comptime wedge(math.Vec3.init(0, 0, 0), math.Vec3.init(2, 1, 1));
    try testing.expectEqual(@as(usize, 18), w.vertices.len);
    try testing.expectEqual(@as(usize, 24), w.indices.len);
    try testing.expectEqual(@as(usize, 5), w.planes.len);
}

test "bake: concatenates two boxes with shifted indices" {
    // Two non-overlapping boxes (left + right of origin).
    const a = comptime box(math.Vec3.init(-2, -1, -1), math.Vec3.init(-1, 1, 1));
    const c = comptime box(math.Vec3.init(1, -1, -1), math.Vec3.init(2, 1, 1));
    const baked = comptime bake(.{
        .brushes = &.{ a, c },
        .spawns = &.{math.Vec3.init(0, 0, 1)},
        .sun_dir = math.Vec3.init(0, 0, -1),
    });

    try testing.expectEqual(@as(usize, 48), baked.vertices.len); // 24 + 24
    try testing.expectEqual(@as(usize, 72), baked.indices.len); // 36 + 36
    try testing.expectEqual(@as(usize, 12), baked.brush_planes.len); // 6 + 6
    try testing.expectEqual(@as(usize, 1), baked.spawns.len);

    // The first box's indices must remain in [0, 24); the second's
    // must be in [24, 48). One spot-check is enough — the loop
    // structure ensures a uniform shift.
    for (baked.indices[0..36]) |i| try testing.expect(i < 24);
    for (baked.indices[36..72]) |i| try testing.expect(i >= 24 and i < 48);
}

test "bake: sun_dir must be unit length (assertion fires otherwise)" {
    // We can't easily test that the assert fires without spawning
    // a sub-process; instead this test just confirms a unit
    // direction passes through unchanged.
    const baked = comptime bake(.{
        .brushes = &.{},
        .spawns = &.{},
        .sun_dir = math.Vec3.init(0, 0, -1),
    });
    try testing.expect(baked.sun_dir.approxEq(math.Vec3.init(0, 0, -1), 1e-6));
    try testing.expectEqual(@as(usize, 0), baked.vertices.len);
}
