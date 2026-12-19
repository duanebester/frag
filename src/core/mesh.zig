//! Vertex layout for static (level-geometry) meshes — Phase 5.
//!
//! Why this lives in `core/`
//! -------------------------
//! Both the comptime producer (`geom/comptime.zig`) and the init-time
//! consumers (`core/bvh.zig`, `geom/ao.zig`) need the same `Vertex`
//! definition. A shared leaf module in `core/` keeps the dependency
//! graph one-directional: `core/` is imported by `geom/`, never the
//! reverse. Putting the type in `geom/` would force `core/bvh.zig` to
//! import upward into `geom/` for a single struct definition.
//!
//! Layout (32 B, align 16)
//! -----------------------
//!   - 16 B `position: Vec3`  (with implicit `w = 0`)
//!   - 16 B `normal:   Vec3`  (with implicit `w = 0`)
//!
//! Per-vertex AO is deliberately **not** part of the vertex — see
//! `geom/ao.zig`. The vertex blob lives in `.rodata` (comptime-baked),
//! while AO requires the BVH which is built at init. Combining them
//! would force a runtime copy of the entire vertex blob, defeating
//! PLAN.md §7 Phase 5's "runtime cost to load the geometry: zero".
//!
//! Cache shape: 32 B per vertex means two vertices per Apple-Silicon
//! cache line (64 B). The BVH ray-traverse and AO bake both touch
//! triangles in roughly index order, so the prefetcher does what we
//! want for free. Phase 6's vertex shader will read both fields per
//! invocation, so keeping them in the same line is a win there too.

const std = @import("std");
const assert = std.debug.assert;

const math = @import("math.zig");

/// Static-mesh vertex. Constructed only at comptime by the geom
/// generators (`geom/comptime.zig`); the runtime never builds one.
pub const Vertex = extern struct {
    position: math.Vec3,
    normal: math.Vec3,
};

comptime {
    // Pinned size — Phase 6 will hand the vertex blob straight to a
    // Metal vertex buffer and reinterpret as `float3 + float3` (the
    // `w` lanes ride along; `normal.w` carries the brush's material id,
    // see `geom/bake.zig` `Material`). A silent
    // resize would break the pipeline state object's stride.
    assert(@sizeOf(Vertex) == 32);
    assert(@alignOf(Vertex) == 16);
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "Vertex layout is 32 B, align 16, fields at the expected offsets" {
    try testing.expectEqual(@as(usize, 32), @sizeOf(Vertex));
    try testing.expectEqual(@as(usize, 16), @alignOf(Vertex));
    // Field offsets: position at 0, normal at 16. Asserted positively
    // (CLAUDE rule 11) so a future field reorder lights up here, not
    // at the GPU pipeline boundary in Phase 6.
    try testing.expectEqual(@as(usize, 0), @offsetOf(Vertex, "position"));
    try testing.expectEqual(@as(usize, 16), @offsetOf(Vertex, "normal"));
}
