//! Comptime geometry generators + map bake — Phase 5 (PLAN.md §7).
//!
//! What runs at comptime
//! ---------------------
//! Every function in this file is intended to be invoked at comptime.
//! A typical map declaration looks like:
//!
//!     pub const map = comptime geom.bake(.{
//!         .brushes = &.{ geom.box(...), geom.box(...) },
//!         .spawns  = &.{ ... },
//!         .sun_dir = ...,
//!     });
//!
//! The result is a `BakedMap` whose `vertices` and `indices` slices
//! point into `.rodata`. The runtime cost of "loading" the geometry
//! is therefore zero — `map.vertices` is a handle to a table the
//! linker placed at a fixed address. PLAN.md §7 Phase 5: "Done when
//! ... runtime cost to 'load' the geometry itself is zero."
//!
//! What does *not* run at comptime
//! -------------------------------
//! BVH and per-vertex AO. Both require ray-vs-mesh tests across the
//! full vertex blob; doing them at comptime would shred Zig's
//! `@setEvalBranchQuota` on anything larger than the toy box map.
//! They live in `core/bvh.zig` and `geom/ao.zig` and are built once
//! at engine init from this file's output (PLAN.md §7 Phase 5).
//!
//! Static collision uses the BVH built from the merged vertex/index
//! blob (`core/bvh.zig` + `core/capsule.zig`), so brushes carry no
//! separate convex-plane data — the renderable mesh is the single
//! source of geometry.
//!
//! Index reordering for post-T&L cache locality
//! --------------------------------------------
//! PLAN.md §7 Phase 5 calls for a Tom Forsyth (2006) reorder of the
//! index buffer to maximise the post-transform vertex cache hit rate
//! on the GPU. We deliberately do not implement Forsyth in v1: `box`
//! emits each face's six indices back-to-back over four shared
//! vertices, so the natural order already maps onto a 32-vertex FIFO
//! with ~zero misses. The v1 box map has 72 triangles; Forsyth saves
//! cycles proportional to the cache-miss count, which is negligible
//! here (CLAUDE rule 7). When a future map crosses ~1 K triangles,
//! the hook lives at the bottom of `bake()`.

const std = @import("std");
const assert = std.debug.assert;

const accel = @import("../core/bvh.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const mesh = @import("../core/mesh.zig");
const primitives = @import("primitives.zig");

// Re-export shim: callers reach the vertex type through `geom.Vertex`
// rather than importing `core/mesh.zig` directly, so this module is the
// single geometry-facing name even though the layout lives in `core`.
pub const Vertex = mesh.Vertex;

// =============================================================================
// Brush — output of every generator
// =============================================================================

/// One piece of static level geometry: a renderable vertex/index pair.
/// All slices point into `.rodata` because every generator runs at
/// comptime and Zig's slice literals end up there by default.
pub const Brush = struct {
    vertices: []const Vertex,
    indices: []const u32,
};

/// Fixed-size mesh returned by value from `boxMesh`. By value, not as
/// slices, so the startup bake (`geom/bake.zig`) can copy it out of a
/// runtime stack frame; the comptime `box` wrapper re-slices it.
pub const BoxMesh = struct {
    vertices: [24]Vertex,
    indices: [36]u32,
};

/// Fixed-size mesh returned by value from `wedgeMesh` (same reason as
/// `BoxMesh`): bottom + back wall + slope quads, two end-cap triangles.
pub const WedgeMesh = struct {
    vertices: [18]Vertex,
    indices: [24]u32,
};

/// Which horizontal axis a wedge climbs along; the ridge runs along the
/// other one.
pub const RisingAxis = enum { x, y, minus_x, minus_y };

/// Comptime brush constructor over `boxMesh` — one emitter, two callers.
pub fn box(min_corner: math.Vec3, max_corner: math.Vec3) Brush {
    const brush_mesh = boxMesh(min_corner, max_corner);
    assert(brush_mesh.vertices.len == 24);
    assert(brush_mesh.indices.len == 36);
    return .{ .vertices = &brush_mesh.vertices, .indices = &brush_mesh.indices };
}

/// Comptime brush constructor over `wedgeMesh` — one emitter, two callers.
pub fn wedge(min_corner: math.Vec3, max_corner: math.Vec3, rising_axis: RisingAxis) Brush {
    const brush_mesh = wedgeMesh(min_corner, max_corner, rising_axis);
    assert(brush_mesh.vertices.len == 18);
    assert(brush_mesh.indices.len == 24);
    return .{ .vertices = &brush_mesh.vertices, .indices = &brush_mesh.indices };
}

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
    /// Named regions bot orders refer to. Defaulted so maps without
    /// zones (the frozen fixture, unit tests) stay one-liners.
    zones: []const Zone = &.{},
    /// Facing per spawn, in radians (same convention as `Player.yaw`).
    /// Empty means "face the map centre" (see `peerSpawnForSlot`).
    spawn_yaws: []const f32 = &.{},
};

/// A named axis-aligned region of the map, such as `mid` or
/// `b_ramp`. Zones are the vocabulary bot goals and game-master
/// orders use; they carry no geometry and do not collide.
pub const Zone = struct {
    name: []const u8,
    bounds_min: math.Vec3,
    bounds_max: math.Vec3,
};

/// The state of each of a map's moving parts, then 1 for each slot that holds
/// an addition. All zero is the map as built.
pub const Layout = [limits.MAX_MAP_PARTS + limits.MAX_ADDITIONS]u8;
pub const AS_BUILT: Layout = @splat(0);

/// Brushes that slide together during play. Their vertices and indices are
/// one run each inside the map's, baked where they are as built.
pub const Piece = struct {
    /// Index into `Layout`: every piece of a part moves with it.
    part: u32,
    /// How far from there the piece stands in each state of its part.
    offsets: [limits.MAX_PART_STATES]math.Vec3,
    /// Which way it slides people off its top while it moves. Zero for a
    /// piece that carries them.
    sheds: math.Vec3 = math.Vec3.zero,
    first_vertex: u32,
    vertex_count: u32,
    first_index: u32,
    index_count: u32,

    /// Which slot for additions this piece is, or null for a part's.
    pub fn slot(self: *const Piece) ?u32 {
        assert(self.part < limits.MAX_MAP_PARTS + limits.MAX_ADDITIONS);
        assert(self.index_count % 3 == 0);
        return if (self.part < limits.MAX_MAP_PARTS) null else self.part - limits.MAX_MAP_PARTS;
    }
};

/// The product of `bake()`. Slices point into `.rodata`.
pub const BakedMap = struct {
    vertices: []const Vertex,
    indices: []const u32,
    spawns: []const math.Vec3,
    sun_dir: math.Vec3,
    /// Axis-aligned bounds across every baked vertex, in world space.
    /// This is what docs/MILESTONE_MAPS.md §6.1 uses to retire the old
    /// per-map `ARENA_HALF` scalar: a single half-extent constant
    /// silently assumes a square arena centred at the origin, which a
    /// non-square, off-centre, or generated map breaks. Consumers that
    /// used to read `box_map.ARENA_HALF` read `bounds_min`/`bounds_max`
    /// instead — per-axis, so they keep working when the map isn't
    /// square or centred.
    bounds_min: math.Vec3,
    bounds_max: math.Vec3,
    /// Named regions, copied from the config (see `Zone`).
    zones: []const Zone,
    /// Per-spawn facing; empty or `spawns.len` long.
    spawn_yaws: []const f32,
    /// Always the last vertices and indices of the map, in order.
    pieces: []const Piece = &.{},
    /// Its lifts (`core/updraft.zig`).
    updrafts: []const math.AABB = &.{},
    /// See `bake.MapDesc.death_below`.
    death_below: ?f32 = null,

    /// Whether anyone comes to life in `zone`.
    pub fn isBase(self: *const BakedMap, zone: *const Zone) bool {
        assert(self.spawns.len > 0);
        for (self.spawns) |spawn| {
            assert(spawn.isFinite());
            const inside_x = spawn.x() >= zone.bounds_min.x() and spawn.x() <= zone.bounds_max.x();
            const inside_y = spawn.y() >= zone.bounds_min.y() and spawn.y() <= zone.bounds_max.y();
            // Another floor above or below may well be a lane.
            const inside_z = spawn.z() >= zone.bounds_min.z() and spawn.z() <= zone.bounds_max.z();
            if (inside_x and inside_y and inside_z) return true;
        }
        return false;
    }

    /// The pieces that are slots for additions. They come last.
    pub fn slots(self: *const BakedMap) []const Piece {
        var first = self.pieces.len;
        while (first > 0 and self.pieces[first - 1].slot() != null) first -= 1;
        assert(self.pieces.len - first <= limits.MAX_ADDITIONS);
        if (first < self.pieces.len) assert(self.pieces[first].slot().? == 0);
        return self.pieces[first..];
    }
};

/// Build what bodies and shots meet on `map`. The tree borrows from the map.
pub fn buildTree(tree: *accel.Bvh, map: *const BakedMap) void {
    assert(map.updrafts.len <= limits.MAX_MAP_UPDRAFTS);
    accel.initInPlace(tree);
    accel.buildFromMesh(tree, map.vertices, map.indices);
    tree.updrafts = map.updrafts;
    tree.death_below = map.death_below;
    assert(tree.tri_count * 3 == map.indices.len);
}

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
pub fn boxMesh(min_corner: math.Vec3, max_corner: math.Vec3) BoxMesh {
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

    // Post-condition: six faces of four verts / six indices each. Pin
    // the documented counts so a future face edit can't silently drift
    // the emitted arrays (CLAUDE rule 3 / 11).
    assert(verts.len == 24);
    comptime assert(BOX_INDICES.len == 36);

    return .{
        .vertices = verts,
        .indices = BOX_INDICES,
    };
}

/// Each face: two triangles (0,1,2) (0,2,3). Multiply by face
/// index × 4 for the per-face vertex offset.
const BOX_INDICES = [_]u32{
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

// =============================================================================
// cylinder(center, radius, height, segments)
// =============================================================================

/// World-space capped-cylinder brush — pillars, sightline blockers,
/// cover (docs/MILESTONE_MAPS.md §6.3 item 1). Shares its ring/cap
/// math with the peer/bot render proxy through `geom/primitives.zig`;
/// this is the "reuse, not rewrite" the milestone calls for (CLAUDE
/// rule 10 — single source of truth for the ring/cap emission).
///
/// `center` is the solid's **base centre**, not its centroid: the
/// bottom cap sits at `center.z()`, the top cap at
/// `center.z() + height`. This mirrors `box`, whose `min_corner` is
/// a true corner of the solid rather than its middle — both brushes
/// place their reference point at the lowest point of the volume
/// they describe, so a caller standing brushes on the ground plane
/// (z = 0) passes the same z for every brush in the map.
pub fn cylinder(center: math.Vec3, radius: f32, height: f32, comptime segments: u32) Brush {
    // Two assertions per CLAUDE rule 3 — the comptime call site
    // would silently produce a degenerate or inside-out brush for
    // any of these.
    assert(radius > 0.0);
    assert(height > 0.0);
    assert(segments >= 3);
    assert(segments <= 64);

    var cos_lon: [segments + 1]f32 = undefined;
    var sin_lon: [segments + 1]f32 = undefined;
    primitives.buildLongitudeTable(segments, &cos_lon, &sin_lon);

    const vertex_count = comptime primitives.cylinderVertexCount(segments);
    const index_count = comptime primitives.cylinderIndexCount(segments);

    var verts: [vertex_count]Vertex = undefined;
    var indices: [index_count]u32 = undefined;
    var v_off: u32 = 0;
    var i_off: u32 = 0;

    primitives.appendCappedCylinder(
        &verts,
        &indices,
        &v_off,
        &i_off,
        segments,
        &cos_lon,
        &sin_lon,
        center.x(),
        center.y(),
        radius,
        center.z(),
        center.z() + height,
    );

    // Post-condition: every vertex/index we wrote lands exactly at
    // the documented counts, mirroring `box`'s own count assertions
    // (CLAUDE rule 3 / 11).
    assert(v_off == vertex_count);
    assert(i_off == index_count);

    const verts_const = verts;
    const indices_const = indices;
    return .{
        .vertices = &verts_const,
        .indices = &indices_const,
    };
}

// =============================================================================
// wedge(min, max, rising_axis)
// =============================================================================

/// World-space wedge (ramp) brush — verticality + crouch cover
/// (docs/MILESTONE_MAPS.md §6.3 item 2). A right-triangular prism:
/// the base and the two faces perpendicular to `rising_axis` are
/// flush with the `[min_corner, max_corner]` box; the top face
/// slants from `min_corner.z()` at the low end of `rising_axis` up
/// to `max_corner.z()` at the high end, and a vertical back wall
/// closes that high end.
///
/// Convention (mirrors `box`'s min/max-corner contract): at
/// `rising_axis`'s minimum the ramp's height is `min_corner.z()` —
/// the sloped top touches the ground there, so no wall is needed;
/// at `rising_axis`'s maximum the height is `max_corner.z()` and a
/// vertical wall closes the solid. `rising_axis` picks which
/// horizontal axis the ramp climbs along; the ridge (the sloped
/// top's low edge) runs along the other horizontal axis.
pub fn wedgeMesh(min_corner: math.Vec3, max_corner: math.Vec3, rising_axis: RisingAxis) WedgeMesh {
    assert(min_corner.x() < max_corner.x());
    assert(min_corner.y() < max_corner.y());
    assert(min_corner.z() < max_corner.z());

    return switch (rising_axis) {
        .x => wedgeRisingX(min_corner, max_corner),
        .y => wedgeRisingY(min_corner, max_corner),
        .minus_x => turnedAround(wedgeRisingX(min_corner, max_corner), min_corner, max_corner),
        .minus_y => turnedAround(wedgeRisingY(min_corner, max_corner), min_corner, max_corner),
    };
}

/// Arrow `index` of the ones painted up a ramp: two arms that meet at a
/// point uphill, wound to be seen from above. Null after the last one.
/// They are drawn but never collided with.
pub fn rampArrow(min_corner: math.Vec3, max_corner: math.Vec3, rising_axis: RisingAxis, index: u32) ?[2][4]Vertex {
    assert(min_corner.z() < max_corner.z());
    const size = max_corner.sub(min_corner);
    const along_x = rising_axis == .x or rising_axis == .minus_x;
    const run = if (along_x) size.x() else size.y();
    const wide = if (along_x) size.y() else size.x();
    const flat: math.Vec3 = switch (rising_axis) {
        .x => math.Vec3.init(1, 0, 0),
        .y => math.Vec3.init(0, 1, 0),
        .minus_x => math.Vec3.init(-1, 0, 0),
        .minus_y => math.Vec3.init(0, -1, 0),
    };
    const length = @sqrt(run * run + size.z() * size.z());
    const count: u32 = @intFromFloat(@min(@max(1, @floor(length / ARROW_PITCH_M)), @as(f32, limits.MAX_RAMP_ARROWS)));
    if (index >= count) return null;

    const uphill = flat.scale(run / length).add(math.Vec3.z_axis.scale(size.z() / length));
    const right = math.Vec3.init(flat.y(), -flat.x(), 0);
    var normal = right.cross(uphill);
    assert(normal.z() > 0);
    const middle = min_corner.add(max_corner).scale(0.5);
    const foot = math.Vec3.init(middle.x(), middle.y(), min_corner.z()).sub(flat.scale(run / 2)).add(normal.scale(ARROW_LIFT_M));
    // A steep or tiny ramp gets a smaller arrow, never one over its edge.
    const pitch = length / @as(f32, @floatFromInt(count));
    const half = @min(0.3 * wide, 0.45 * pitch);
    const thick = 0.25 * pitch;
    const start = foot.add(uphill.scale((@as(f32, @floatFromInt(index)) + 0.5) * pitch - (half + thick) / 2));
    const band = uphill.scale(thick);
    const tip = start.add(uphill.scale(half));
    const left_end = start.sub(right.scale(half));
    const right_end = start.add(right.scale(half));
    normal.v[3] = 0;
    return .{
        arrowArm(.{ left_end, tip, tip.add(band), left_end.add(band) }, normal),
        arrowArm(.{ tip, right_end, right_end.add(band), tip.add(band) }, normal),
    };
}

/// The square painted on the floor of a lift, to be seen from above. It is
/// drawn but never collided with.
pub fn updraftPad(column: *const math.AABB) [4]Vertex {
    assert(column.min.x() < column.max.x());
    assert(column.min.y() < column.max.y());
    const z = column.min.z() + ARROW_LIFT_M;
    return arrowArm(.{
        math.Vec3.init(column.min.x(), column.min.y(), z), math.Vec3.init(column.max.x(), column.min.y(), z),
        math.Vec3.init(column.max.x(), column.max.y(), z), math.Vec3.init(column.min.x(), column.max.y(), z),
    }, math.Vec3.z_axis);
}

/// Distance from one arrow to the next, up the slope.
const ARROW_PITCH_M: f32 = 1.7;
/// Enough to win the depth test from the far end of a map, and too little
/// to see that feet sink in.
const ARROW_LIFT_M: f32 = 0.01;

fn arrowArm(corners: [4]math.Vec3, normal: math.Vec3) [4]Vertex {
    var out: [4]Vertex = undefined;
    for (&out, corners) |*vertex, corner| {
        assert(std.math.isFinite(corner.z()));
        vertex.* = .{ .position = corner, .normal = normal };
    }
    return out;
}

/// Half a turn about the middle of the brush. Unlike a mirror image, that
/// keeps every triangle's winding.
fn turnedAround(solid: WedgeMesh, min_corner: math.Vec3, max_corner: math.Vec3) WedgeMesh {
    assert(min_corner.x() < max_corner.x());
    assert(min_corner.y() < max_corner.y());
    const across = min_corner.add(max_corner);
    var out = solid;
    for (&out.vertices) |*vertex| {
        const p = vertex.position;
        const n = vertex.normal;
        vertex.position = math.Vec3.init(across.x() - p.x(), across.y() - p.y(), p.z());
        vertex.normal = math.Vec3.init(-n.x(), -n.y(), n.z());
    }
    return out;
}

/// `wedge` with `rising_axis == .x`: the ramp climbs along +X, the
/// ridge runs along Y. 18 vertices (three quad faces + two
/// triangular end caps), 24 indices (8 triangles) — a watertight
/// triangular prism. See `wedge`'s doc comment for the convention.
fn wedgeRisingX(min_corner: math.Vec3, max_corner: math.Vec3) WedgeMesh {
    const x0 = min_corner.x();
    const y0 = min_corner.y();
    const z0 = min_corner.z();
    const x1 = max_corner.x();
    const y1 = max_corner.y();
    const z1 = max_corner.z();

    // The slanted top's height is linear in x: z0 at x0, z1 at x1.
    // Its outward normal (from the implicit surface's gradient)
    // tilts back (-x) and up (+z); normalized once and shared by
    // all four of the flat quad's vertices.
    const rise = z1 - z0;
    const run = x1 - x0;
    const slope_len = std.math.sqrt(rise * rise + run * run);
    const slope_normal = math.Vec3.init(-rise / slope_len, 0, run / slope_len);

    const verts = [_]Vertex{
        // Bottom face (normal 0,0,-1), z = z0.
        .{ .position = math.Vec3.init(x0, y0, z0), .normal = math.Vec3.init(0, 0, -1) },
        .{ .position = math.Vec3.init(x0, y1, z0), .normal = math.Vec3.init(0, 0, -1) },
        .{ .position = math.Vec3.init(x1, y1, z0), .normal = math.Vec3.init(0, 0, -1) },
        .{ .position = math.Vec3.init(x1, y0, z0), .normal = math.Vec3.init(0, 0, -1) },
        // Back wall at x1 (normal +1,0,0) — the ramp's high vertical face.
        .{ .position = math.Vec3.init(x1, y0, z1), .normal = math.Vec3.init(1, 0, 0) },
        .{ .position = math.Vec3.init(x1, y0, z0), .normal = math.Vec3.init(1, 0, 0) },
        .{ .position = math.Vec3.init(x1, y1, z0), .normal = math.Vec3.init(1, 0, 0) },
        .{ .position = math.Vec3.init(x1, y1, z1), .normal = math.Vec3.init(1, 0, 0) },
        // Slanted top, ridge at (x0, z0) rising to (x1, z1).
        .{ .position = math.Vec3.init(x0, y0, z0), .normal = slope_normal },
        .{ .position = math.Vec3.init(x1, y0, z1), .normal = slope_normal },
        .{ .position = math.Vec3.init(x1, y1, z1), .normal = slope_normal },
        .{ .position = math.Vec3.init(x0, y1, z0), .normal = slope_normal },
        // -Y end cap: right triangle in the x-z plane at y0.
        .{ .position = math.Vec3.init(x0, y0, z0), .normal = math.Vec3.init(0, -1, 0) },
        .{ .position = math.Vec3.init(x1, y0, z0), .normal = math.Vec3.init(0, -1, 0) },
        .{ .position = math.Vec3.init(x1, y0, z1), .normal = math.Vec3.init(0, -1, 0) },
        // +Y end cap: right triangle in the x-z plane at y1.
        .{ .position = math.Vec3.init(x0, y1, z0), .normal = math.Vec3.init(0, 1, 0) },
        .{ .position = math.Vec3.init(x1, y1, z1), .normal = math.Vec3.init(0, 1, 0) },
        .{ .position = math.Vec3.init(x1, y1, z0), .normal = math.Vec3.init(0, 1, 0) },
    };

    const indices = [_]u32{
        // Bottom
        0,  1,  2,  0,  2,  3,
        // Back wall
        4,  5,  6,  4,  6,  7,
        // Slanted top
        8,  9,  10, 8,  10, 11,
        // -Y end cap
        12, 13, 14,
        // +Y end cap
        15, 16, 17,
    };

    // Post-condition: pin the prism's counts (CLAUDE rule 3 / 11).
    assert(verts.len == 18);
    assert(indices.len == 24);

    return .{
        .vertices = verts,
        .indices = indices,
    };
}

/// `wedge` with `rising_axis == .y`: the ramp climbs along +Y, the
/// ridge runs along X. Same face/count contract as `wedgeRisingX`,
/// re-derived (not simply relabelled) because swapping X and Y
/// flips handedness — every outward normal and triangle winding
/// below is independently worked out for this axis, not copied.
fn wedgeRisingY(min_corner: math.Vec3, max_corner: math.Vec3) WedgeMesh {
    const x0 = min_corner.x();
    const y0 = min_corner.y();
    const z0 = min_corner.z();
    const x1 = max_corner.x();
    const y1 = max_corner.y();
    const z1 = max_corner.z();

    // The slanted top's height is linear in y: z0 at y0, z1 at y1.
    const rise = z1 - z0;
    const run = y1 - y0;
    const slope_len = std.math.sqrt(rise * rise + run * run);
    const slope_normal = math.Vec3.init(0, -rise / slope_len, run / slope_len);

    const verts = [_]Vertex{
        // Bottom face (normal 0,0,-1), z = z0.
        .{ .position = math.Vec3.init(x0, y0, z0), .normal = math.Vec3.init(0, 0, -1) },
        .{ .position = math.Vec3.init(x0, y1, z0), .normal = math.Vec3.init(0, 0, -1) },
        .{ .position = math.Vec3.init(x1, y1, z0), .normal = math.Vec3.init(0, 0, -1) },
        .{ .position = math.Vec3.init(x1, y0, z0), .normal = math.Vec3.init(0, 0, -1) },
        // Back wall at y1 (normal 0,+1,0) — the ramp's high vertical face.
        .{ .position = math.Vec3.init(x0, y1, z0), .normal = math.Vec3.init(0, 1, 0) },
        .{ .position = math.Vec3.init(x0, y1, z1), .normal = math.Vec3.init(0, 1, 0) },
        .{ .position = math.Vec3.init(x1, y1, z1), .normal = math.Vec3.init(0, 1, 0) },
        .{ .position = math.Vec3.init(x1, y1, z0), .normal = math.Vec3.init(0, 1, 0) },
        // Slanted top, ridge at (y0, z0) rising to (y1, z1).
        .{ .position = math.Vec3.init(x0, y0, z0), .normal = slope_normal },
        .{ .position = math.Vec3.init(x1, y0, z0), .normal = slope_normal },
        .{ .position = math.Vec3.init(x1, y1, z1), .normal = slope_normal },
        .{ .position = math.Vec3.init(x0, y1, z1), .normal = slope_normal },
        // -X end cap: right triangle in the y-z plane at x0.
        .{ .position = math.Vec3.init(x0, y0, z0), .normal = math.Vec3.init(-1, 0, 0) },
        .{ .position = math.Vec3.init(x0, y1, z1), .normal = math.Vec3.init(-1, 0, 0) },
        .{ .position = math.Vec3.init(x0, y1, z0), .normal = math.Vec3.init(-1, 0, 0) },
        // +X end cap: right triangle in the y-z plane at x1.
        .{ .position = math.Vec3.init(x1, y0, z0), .normal = math.Vec3.init(1, 0, 0) },
        .{ .position = math.Vec3.init(x1, y1, z0), .normal = math.Vec3.init(1, 0, 0) },
        .{ .position = math.Vec3.init(x1, y1, z1), .normal = math.Vec3.init(1, 0, 0) },
    };

    const indices = [_]u32{
        // Bottom
        0,  1,  2,  0,  2,  3,
        // Back wall
        4,  5,  6,  4,  6,  7,
        // Slanted top
        8,  9,  10, 8,  10, 11,
        // -X end cap
        12, 13, 14,
        // +X end cap
        15, 16, 17,
    };

    // Post-condition: pin the prism's counts (CLAUDE rule 3 / 11).
    assert(verts.len == 18);
    assert(indices.len == 24);

    return .{
        .vertices = verts,
        .indices = indices,
    };
}

// =============================================================================
// bake — concatenate brushes into a single map blob
// =============================================================================

/// Concatenate every brush's vertex/index data into a single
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

    // Total vertex/index counts — fail at comptime if a map overruns
    // the runtime caps (CLAUDE rule 4: cap everything).
    comptime var v_total: u32 = 0;
    comptime var i_total: u32 = 0;
    inline for (config.brushes) |brush| {
        v_total += @as(u32, @intCast(brush.vertices.len));
        i_total += @as(u32, @intCast(brush.indices.len));
    }

    comptime assert(v_total <= limits.MAX_VERTICES_TOTAL);
    comptime assert(i_total <= limits.MAX_INDICES_TOTAL);

    // Allocate the merged arrays at comptime.
    var verts_out: [v_total]Vertex = undefined;
    var idx_out: [i_total]u32 = undefined;

    var vertex_write: u32 = 0;
    var index_write: u32 = 0;

    inline for (config.brushes) |brush| {
        const v_off: u32 = vertex_write;
        // Copy vertices verbatim — they're already in world space.
        for (brush.vertices) |v| {
            verts_out[vertex_write] = v;
            vertex_write += 1;
        }
        // Copy indices, shifting by `v_off`.
        for (brush.indices) |idx| {
            idx_out[index_write] = idx + v_off;
            index_write += 1;
        }
    }

    // Sanity: counts must match the comptime totals exactly.
    comptime assert(vertex_write == v_total);
    comptime assert(index_write == i_total);

    // Index reordering hook — see module header. Skipped in v1.
    // This is where a future Tom Forsyth (2006) pass would mutate
    // `idx_out` for better post-T&L cache hit rates. The natural
    // emission order from `box` above is already cache-friendly for
    // the v1 box map.

    // Comptime consts, so the slices live in `.rodata`.
    const verts_const = verts_out;
    const idx_const = idx_out;

    const bounds = boundsOf(&verts_const);

    return .{
        .vertices = &verts_const,
        .indices = &idx_const,
        .spawns = config.spawns,
        .sun_dir = config.sun_dir,
        .bounds_min = bounds.min,
        .bounds_max = bounds.max,
        .zones = config.zones,
        .spawn_yaws = config.spawn_yaws,
    };
}

/// The box around every vertex — see `BakedMap.bounds_min`. A map with no
/// brushes, which a few tests bake on purpose, gets a point at the origin.
fn boundsOf(vertices: []const Vertex) math.AABB {
    if (vertices.len == 0) return math.AABB.init(math.Vec3.init(0, 0, 0), math.Vec3.init(0, 0, 0));
    var bounds = math.AABB.fromPoint(vertices[0].position);
    for (vertices[1..]) |vertex| bounds = bounds.expand(vertex.position);
    assert(bounds.min.x() <= bounds.max.x());
    assert(bounds.min.y() <= bounds.max.y());
    assert(bounds.min.z() <= bounds.max.z());
    return bounds;
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "box: 24 vertices, 36 indices, per-face shared normals" {
    const b = comptime box(math.Vec3.init(-1, -2, -3), math.Vec3.init(4, 5, 6));
    try testing.expectEqual(@as(usize, 24), b.vertices.len);
    try testing.expectEqual(@as(usize, 36), b.indices.len);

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

test "bake: bounds_min/bounds_max span every baked vertex" {
    const a = comptime box(math.Vec3.init(-2, -1, -1), math.Vec3.init(-1, 1, 1));
    const c = comptime box(math.Vec3.init(1, -1, -1), math.Vec3.init(3, 4, 5));
    const baked = comptime bake(.{
        .brushes = &.{ a, c },
        .spawns = &.{},
        .sun_dir = math.Vec3.init(0, 0, -1),
    });
    try testing.expect(baked.bounds_min.approxEq(math.Vec3.init(-2, -1, -1), 1e-6));
    try testing.expect(baked.bounds_max.approxEq(math.Vec3.init(3, 4, 5), 1e-6));
}

test "bake: bounds are degenerate-but-valid for a zero-brush config" {
    const baked = comptime bake(.{
        .brushes = &.{},
        .spawns = &.{},
        .sun_dir = math.Vec3.init(0, 0, -1),
    });
    try testing.expect(baked.bounds_min.approxEq(math.Vec3.init(0, 0, 0), 1e-6));
    try testing.expect(baked.bounds_max.approxEq(math.Vec3.init(0, 0, 0), 1e-6));
}

test "cylinder: vertex/index counts match the shared primitives formulas" {
    const c = comptime cylinder(math.Vec3.init(0, 0, 0), 1.0, 2.0, 8);
    try testing.expectEqual(@as(usize, primitives.cylinderVertexCount(8)), c.vertices.len);
    try testing.expectEqual(@as(usize, primitives.cylinderIndexCount(8)), c.indices.len);
    try testing.expectEqual(@as(usize, 0), c.indices.len % 3);
}

test "cylinder: every index references a real vertex" {
    const c = comptime cylinder(math.Vec3.init(0, 0, 0), 1.0, 2.0, 8);
    for (c.indices) |idx| try testing.expect(idx < c.vertices.len);
}

test "cylinder: vertex normals are unit length" {
    const c = comptime cylinder(math.Vec3.init(0, 0, 0), 1.0, 2.0, 8);
    for (c.vertices) |v| {
        const n = v.normal;
        const len = std.math.sqrt(n.x() * n.x() + n.y() * n.y() + n.z() * n.z());
        try testing.expectApproxEqAbs(@as(f32, 1.0), len, 1.0e-4);
    }
}

test "cylinder: vertices stay within the world-space centre/radius/height" {
    // A non-origin, non-zero centre — this is the property that
    // distinguishes the brush from the model-space bot proxy: the
    // whole solid is translated to `center` in world space.
    const center = comptime math.Vec3.init(5.0, -3.0, 1.0);
    const radius: f32 = 0.5;
    const height: f32 = 4.0;
    const c = comptime cylinder(center, radius, height, 12);
    for (c.vertices) |v| {
        const dx = v.position.x() - center.x();
        const dy = v.position.y() - center.y();
        const xy = std.math.sqrt(dx * dx + dy * dy);
        try testing.expect(xy <= radius + 1.0e-5);
        try testing.expect(v.position.z() >= center.z() - 1.0e-5);
        try testing.expect(v.position.z() <= center.z() + height + 1.0e-5);
    }
}

test "bake: a cylinder brush composes with a box brush, bounds span both" {
    const b = comptime box(math.Vec3.init(-1, -1, 0), math.Vec3.init(1, 1, 2));
    const c = comptime cylinder(math.Vec3.init(10, 10, 0), 2.0, 5.0, 8);
    const baked = comptime bake(.{
        .brushes = &.{ b, c },
        .spawns = &.{},
        .sun_dir = math.Vec3.init(0, 0, -1),
    });

    try testing.expectEqual(b.vertices.len + c.vertices.len, baked.vertices.len);
    try testing.expectEqual(b.indices.len + c.indices.len, baked.indices.len);

    // Box spans x/y in [-1, 1], z in [0, 2]. Cylinder is centred at
    // (10, 10, 0), radius 2, height 5 — so it spans x/y in [8, 12],
    // z in [0, 5]. The merged bounds must cover the union of both.
    try testing.expect(baked.bounds_min.approxEq(math.Vec3.init(-1, -1, 0), 1.0e-5));
    try testing.expect(baked.bounds_max.approxEq(math.Vec3.init(12, 12, 5), 1.0e-5));
}

test "wedge (.x): 18 vertices, 24 indices, right prism climbing +X" {
    const w = comptime wedge(math.Vec3.init(0, 0, 0), math.Vec3.init(2, 3, 1), .x);
    try testing.expectEqual(@as(usize, 18), w.vertices.len);
    try testing.expectEqual(@as(usize, 24), w.indices.len);
    try testing.expectEqual(@as(usize, 0), w.indices.len % 3);
}

test "wedge (.x): every index references a real vertex, normals are unit length" {
    const w = comptime wedge(math.Vec3.init(0, 0, 0), math.Vec3.init(2, 3, 1), .x);
    for (w.indices) |idx| try testing.expect(idx < w.vertices.len);
    for (w.vertices) |v| {
        const n = v.normal;
        const len = std.math.sqrt(n.x() * n.x() + n.y() * n.y() + n.z() * n.z());
        try testing.expectApproxEqAbs(@as(f32, 1.0), len, 1.0e-4);
    }
}

test "wedge (.x): vertices stay within min/max corners, ramp touches ground at x_min" {
    const min_corner = comptime math.Vec3.init(-1, -2, 0);
    const max_corner = comptime math.Vec3.init(3, 4, 2);
    const w = comptime wedge(min_corner, max_corner, .x);
    for (w.vertices) |v| {
        try testing.expect(v.position.x() >= min_corner.x() - 1.0e-5);
        try testing.expect(v.position.x() <= max_corner.x() + 1.0e-5);
        try testing.expect(v.position.y() >= min_corner.y() - 1.0e-5);
        try testing.expect(v.position.y() <= max_corner.y() + 1.0e-5);
        try testing.expect(v.position.z() >= min_corner.z() - 1.0e-5);
        try testing.expect(v.position.z() <= max_corner.z() + 1.0e-5);
        // No vertex reaches max height unless it's also at x_max —
        // the ramp's defining property (CLAUDE rule 11: positive form).
        if (v.position.z() > min_corner.z() + 1.0e-4) {
            try testing.expect(v.position.x() >= max_corner.x() - 1.0e-4);
        }
    }
}

test "wedge (.y): 18 vertices, 24 indices, right prism climbing +Y" {
    const w = comptime wedge(math.Vec3.init(0, 0, 0), math.Vec3.init(3, 2, 1), .y);
    try testing.expectEqual(@as(usize, 18), w.vertices.len);
    try testing.expectEqual(@as(usize, 24), w.indices.len);
    try testing.expectEqual(@as(usize, 0), w.indices.len % 3);
}

test "wedge (.y): every index references a real vertex, normals are unit length" {
    const w = comptime wedge(math.Vec3.init(0, 0, 0), math.Vec3.init(3, 2, 1), .y);
    for (w.indices) |idx| try testing.expect(idx < w.vertices.len);
    for (w.vertices) |v| {
        const n = v.normal;
        const len = std.math.sqrt(n.x() * n.x() + n.y() * n.y() + n.z() * n.z());
        try testing.expectApproxEqAbs(@as(f32, 1.0), len, 1.0e-4);
    }
}

test "wedge (.y): vertices stay within min/max corners, ramp touches ground at y_min" {
    const min_corner = comptime math.Vec3.init(-1, -2, 0);
    const max_corner = comptime math.Vec3.init(3, 4, 2);
    const w = comptime wedge(min_corner, max_corner, .y);
    for (w.vertices) |v| {
        try testing.expect(v.position.x() >= min_corner.x() - 1.0e-5);
        try testing.expect(v.position.x() <= max_corner.x() + 1.0e-5);
        try testing.expect(v.position.y() >= min_corner.y() - 1.0e-5);
        try testing.expect(v.position.y() <= max_corner.y() + 1.0e-5);
        try testing.expect(v.position.z() >= min_corner.z() - 1.0e-5);
        try testing.expect(v.position.z() <= max_corner.z() + 1.0e-5);
        if (v.position.z() > min_corner.z() + 1.0e-4) {
            try testing.expect(v.position.y() >= max_corner.y() - 1.0e-4);
        }
    }
}

test "wedge (.minus_x, .minus_y): high at the near end, with faces still wound outwards" {
    // A mirrored ramp would pass the height check and be see-through from
    // outside, so the winding is compared with the normals as well.
    const low = math.Vec3.init(-1, -2, 0);
    const high = math.Vec3.init(3, 4, 2);
    for ([_]RisingAxis{ .minus_x, .minus_y }) |rising| {
        const solid = wedgeMesh(low, high, rising);
        for (solid.vertices) |vertex| {
            if (vertex.position.z() < 1.9) continue;
            const along = if (rising == .minus_x) vertex.position.x() - low.x() else vertex.position.y() - low.y();
            try testing.expectApproxEqAbs(@as(f32, 0), along, 1.0e-5);
        }
        for (0..solid.indices.len / 3) |triangle| {
            const corner = solid.indices[triangle * 3 ..][0..3];
            const a = solid.vertices[corner[0]].position;
            const area = solid.vertices[corner[1]].position.sub(a).cross(solid.vertices[corner[2]].position.sub(a));
            try testing.expect(area.dot(solid.vertices[corner[0]].normal) > 0);
        }
    }
}

test "rampArrow: arrows stay on the ramp, face up and point uphill" {
    // Built by rotating one layout, so a wrong sign on one axis would put
    // arrows beside the ramp, hide them underneath or point them down.
    const low = math.Vec3.init(1, -3, 0);
    const high = math.Vec3.init(6, 4, 2);
    for ([_]RisingAxis{ .x, .y, .minus_x, .minus_y }) |rising| {
        const slope = wedgeMesh(low, high, rising).vertices[8];
        var count: u32 = 0;
        while (rampArrow(low, high, rising, count)) |arms| : (count += 1) {
            for (arms) |arm| {
                const area = arm[1].position.sub(arm[0].position).cross(arm[3].position.sub(arm[0].position));
                try testing.expect(area.dot(slope.normal) > 0);
                for (arm) |vertex| {
                    const p = vertex.position;
                    try testing.expect(p.x() > low.x() and p.x() < high.x());
                    try testing.expect(p.y() > low.y() and p.y() < high.y());
                    const above = p.sub(slope.position).dot(slope.normal);
                    try testing.expect(above > 0.005 and above < 0.015);
                }
            }
            // Both arms share the tip, which is higher than their ends.
            try testing.expect(arms[0][1].position.z() > arms[0][0].position.z() + 0.1);
            try testing.expect(arms[1][0].position.z() > arms[1][1].position.z() + 0.1);
        }
        try testing.expect(count > 1);
        try testing.expect(count <= limits.MAX_RAMP_ARROWS);
    }
}
