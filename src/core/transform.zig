//! Canonical spatial-state PODs: `Transform` (pose) and `Velocity`
//! (linear motion). Pure `extern struct`s over `core/math.zig` — no
//! behaviour, no allocation, no upward dependency.
//!
//! Why these live in `core/`
//! -------------------------
//! `Transform` and `Velocity` are shared by two layers that must
//! **not** depend on each other:
//!
//!   * the ECS component layer (`sim/components.zig`) adopts them as
//!     registered components — physics integrates them in place; and
//!   * the render/net wire contract (`core/snapshot.zig`) embeds them
//!     in `PlayerSnapshot` / `ProjectileSnapshot`, so writing a
//!     snapshot from live component data is a straight `memcpy`.
//!
//! `core` is the lowest layer both of those reach down to. Defining
//! the canonical type here (and having `sim/components.zig` re-export
//! it — one value, two namespaces, CLAUDE rule 10) is what lets the
//! wire contract stay free of any `sim` import. That is the edge that
//! was breaking the layer DAG: `audio` imports the snapshot for the
//! listener pose, and the snapshot used to import `sim/components.zig`,
//! closing the `sim ↔ audio` cycle. Pulling these two PODs down to
//! `core` severs it (build.zig item-8 third cut).
//!
//! Layout discipline mirrors `sim/components.zig`: every field is
//! 16-byte-aligned (Apple-Silicon NEON prefers it) and the `extern`
//! layout is pinned by comptime size/align asserts so a future
//! Mat4 swap or field reorder is a deliberate code-review event
//! rather than a silent wire-format desync (CLAUDE rule 21).

const std = @import("std");
const assert = std.debug.assert;

const math = @import("math.zig");

// =============================================================================
// Spatial-state PODs
// =============================================================================

/// Position + orientation of an entity in world space. No scale —
/// frag v1 has no non-uniform scaling (PLAN.md §10 explicitly).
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

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "Transform: position and rotation round-trip; w lane stays zero" {
    // A Transform built from a Vec3.init position must keep the
    // trailing `w` lane at zero (CLAUDE rule 21) so a later memcpy
    // into a snapshot does not smuggle garbage across the wire.
    const t: Transform = .{
        .position = math.Vec3.init(1, 2, 3),
        .rotation = math.Quat.identity,
    };
    try testing.expectEqual(@as(f32, 1), t.position.x());
    try testing.expectEqual(@as(f32, 2), t.position.y());
    try testing.expectEqual(@as(f32, 3), t.position.z());
    // The padding lane behind a Vec3 is the 4th vector component.
    const lanes: [4]f32 = t.position.v;
    try testing.expectEqual(@as(f32, 0), lanes[3]);
}

test "Velocity: linear component is readable and 16 bytes wide" {
    const v: Velocity = .{ .linear = math.Vec3.init(4, -5, 6) };
    try testing.expectEqual(@as(f32, -5), v.linear.y());
    // Size is pinned at comptime above; assert it again at runtime as
    // a blatantly-true sentinel of the wire-format budget (rule 3).
    try testing.expectEqual(@as(usize, 16), @sizeOf(Velocity));
}
