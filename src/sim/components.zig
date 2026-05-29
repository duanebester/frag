//! v1 ECS components for gooey3 — Phase 4.
//!
//! These are the *minimum* component set the Phase 4 "done when"
//! gate needs (PLAN.md §7):
//!
//!     "4096 entities integrate motion + AABB-vs-AABB collision
//!      query in < 1 ms across all P-cores."
//!
//! That requires `Transform`, `Velocity`, and `BoxBounds`. Phase 7
//! will add `Health`, `Owner`, `Weapon`, etc., on top of these.
//!
//! Layout discipline
//! -----------------
//! Every component is `extern struct` so its layout is fixed across
//! Zig versions and matches what we'd send across the wire in
//! Phase 8. CLAUDE rule 21 (buffer bleeds): explicit `_pad` fields
//! call out padding instead of leaving it implicit.
//!
//! Sizes (asserted at comptime):
//!   Transform   = 32 B  (position + orientation, no scale)
//!   Velocity    = 16 B  (linear)
//!   BoxBounds   = 32 B  (AABB min/max)
//!
//! For a fully-populated archetype with all three: 80 B/entity \xd7 1024
//! entities = 80 KiB per chunk. Well under `CHUNK_STORAGE_BYTES`.
//!
//! Why 16-byte vector alignment?
//! -----------------------------
//! Apple Silicon NEON loads/stores prefer 16-byte alignment; an
//! unaligned `f32x4` load is one extra cycle on M1/M2. Every vector
//! field below either is `align(16)` directly or sits inside an
//! `align(16)` aggregate (the wrapping struct's alignment is 16
//! because of the inner `@Vector(4, f32)` types in `core/math.zig`).
//!
//! Registration order
//! ------------------
//! Components must be registered in a fixed order at engine init so
//! their `ComponentId` values are stable across builds (PLAN
//! decision 11). The `register` helper at the bottom of this file
//! is the single source of truth.

const std = @import("std");
const assert = std.debug.assert;

const archetype = @import("../ecs/archetype.zig");
const math = @import("../core/math.zig");

// =============================================================================
// Component types
// =============================================================================

/// Position + orientation of an entity in world space. No scale —
/// gooey3 v1 has no non-uniform scaling (PLAN.md §10 explicitly).
/// Render reads this; physics writes it.
pub const Transform = extern struct {
    /// World-space position. `_pad` of `Vec3` keeps the trailing 4
    /// bytes zero per CLAUDE rule 21.
    position: math.Vec3,
    /// Orientation. Identity = no rotation.
    rotation: math.Quat,
};

comptime {
    // 16 (Vec3, with the implicit `f32` `w` slot) + 16 (Quat) = 32.
    // Pinning so a future Mat4 swap is a code-review event.
    assert(@sizeOf(Transform) == 32);
    assert(@alignOf(Transform) == 16);
}

/// Linear velocity. Angular velocity comes in Phase 7 with the
/// rigid-body controllers; v1 entities are mostly axis-aligned.
pub const Velocity = extern struct {
    linear: math.Vec3,
};

comptime {
    // Vec3's underlying `@Vector(4, f32)` is 16 B with a trailing
    // padding lane; that's the size of `Velocity` too. Asserted so
    // a future "let's pack two Vec3s into one cache line" never
    // sneaks in.
    assert(@sizeOf(Velocity) == 16);
    assert(@alignOf(Velocity) == 16);
}

/// World-space axis-aligned bounding box. Stored as `(min, max)`
/// pair rather than `(center, half_extent)` because the broadphase
/// in `sim/physics.zig` will use slab-test-style min/max comparisons
/// directly, and recomputing min/max from center/extent every tick
/// would burn cycles for no gain.
pub const BoxBounds = extern struct {
    min: math.Vec3,
    max: math.Vec3,
};

comptime {
    assert(@sizeOf(BoxBounds) == 32);
    assert(@alignOf(BoxBounds) == 16);
}

// =============================================================================
// IDs (filled in by `register`)
// =============================================================================

/// One global registry of v1 component IDs. Filled in by `register`,
/// read everywhere else. Storing the ids in a single struct keeps
/// the rest of the engine from reaching into a free-floating set of
/// globals; it also makes it trivial to pass the registry around if
/// we ever need a second world (we don't, in v1).
pub const Ids = struct {
    transform: archetype.ComponentId,
    velocity: archetype.ComponentId,
    box_bounds: archetype.ComponentId,
};

/// Register the v1 components on `world` and return their IDs.
///
/// Order is **load-bearing** — these IDs persist into snapshot
/// blobs in Phase 8. Any future addition must go at the *end*, never
/// inserted in the middle, so existing IDs don't shift.
pub fn register(world: *archetype.World) Ids {
    // Two assertions per CLAUDE rule 3 — confirm the world is fresh
    // (no other components squatted on the low IDs) before we
    // assign 0/1/2 to ours.
    assert(world.component_count == 0);
    assert(world.archetype_count == 0);
    return .{
        .transform = archetype.registerComponentT(world, Transform, "Transform"),
        .velocity = archetype.registerComponentT(world, Velocity, "Velocity"),
        .box_bounds = archetype.registerComponentT(world, BoxBounds, "BoxBounds"),
    };
}

// =============================================================================
// Convenience archetypes
// =============================================================================

/// Mask for the "moving collidable" v1 archetype: every entity that
/// integrates motion *and* participates in broadphase. Used by the
/// Phase 4 collision benchmark (4096 of these is the gate workload).
pub fn movingCollidableMask(ids: Ids) archetype.ComponentMask {
    return archetype.maskOf(&.{ ids.transform, ids.velocity, ids.box_bounds });
}

/// Mask for static collidables: a Transform + BoxBounds, no
/// Velocity. Phase 5's brushwork map will live in this archetype.
pub fn staticCollidableMask(ids: Ids) archetype.ComponentMask {
    return archetype.maskOf(&.{ ids.transform, ids.box_bounds });
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "register assigns IDs in declaration order (Transform=0, Velocity=1, BoxBounds=2)" {
    const w = try testing.allocator.create(archetype.World);
    defer testing.allocator.destroy(w);
    archetype.worldInitInPlace(w);

    const ids = register(w);
    try testing.expectEqual(@as(archetype.ComponentId, 0), ids.transform);
    try testing.expectEqual(@as(archetype.ComponentId, 1), ids.velocity);
    try testing.expectEqual(@as(archetype.ComponentId, 2), ids.box_bounds);
    try testing.expectEqual(@as(u8, 3), w.component_count);
}

test "movingCollidableMask sets exactly three bits" {
    const w = try testing.allocator.create(archetype.World);
    defer testing.allocator.destroy(w);
    archetype.worldInitInPlace(w);
    const ids = register(w);
    const mask = movingCollidableMask(ids);
    try testing.expectEqual(@as(u32, 3), @popCount(mask));
}

test "Transform / Velocity / BoxBounds round-trip through the ECS" {
    const w = try testing.allocator.create(archetype.World);
    defer testing.allocator.destroy(w);
    archetype.worldInitInPlace(w);

    const ids = register(w);
    const arch = archetype.createArchetype(w, movingCollidableMask(ids));

    const e = archetype.createEntity(w, arch);
    archetype.componentPtr(w, e, Transform, ids.transform).* = .{
        .position = math.Vec3.init(1, 2, 3),
        .rotation = math.Quat.identity,
    };
    archetype.componentPtr(w, e, Velocity, ids.velocity).* = .{
        .linear = math.Vec3.init(4, 5, 6),
    };
    archetype.componentPtr(w, e, BoxBounds, ids.box_bounds).* = .{
        .min = math.Vec3.init(-1, -1, -1),
        .max = math.Vec3.init(1, 1, 1),
    };

    const t = archetype.componentPtr(w, e, Transform, ids.transform).*;
    try testing.expectEqual(@as(f32, 2), t.position.y());
    const v = archetype.componentPtr(w, e, Velocity, ids.velocity).*;
    try testing.expectEqual(@as(f32, 5), v.linear.y());
    const b = archetype.componentPtr(w, e, BoxBounds, ids.box_bounds).*;
    try testing.expectEqual(@as(f32, -1), b.min.x());
    try testing.expectEqual(@as(f32, 1), b.max.z());
}
