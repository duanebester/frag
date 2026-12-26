//! Humanoid figure dimensions — the one geometric source of truth.
//!
//! What this is
//! ------------
//! The canonical body/head measurements of the player figure, in
//! metres, in model space (z = 0 at the capsule centre). Four layers
//! derive their geometry from these exact numbers so they can never
//! drift apart (CLAUDE rule 10 — one source of truth):
//!
//!   * `geom/bot_proxy.zig`      — fits the drawn body inside the volumes.
//!   * `sim/systems/lagcomp.zig` — builds the two `.cylinder` hit
//!                                  volumes the bullets test against.
//!   * `sim/weapons.zig`         — sizes the hit-spark FX off the
//!                                  struck region's radius.
//!   * `game/player.zig`         — the movement capsule (height/radius)
//!                                  and the body-centre aim point;
//!                                  re-exports these names so existing
//!                                  `pawn.PLAYER_HEIGHT`-style call
//!                                  sites are unchanged.
//!
//! Why these live in `geom`, not `game/player.zig` (CLAUDE rule 16)
//! ---------------------------------------------------------------
//! They used to live in `game/player.zig`, which forced the render
//! mesh (`geom/bot_proxy.zig`) to `@import("../game/player.zig")` just
//! to read a handful of dimensions — an *upward* `geom → game` edge
//! that collapsed `geom` into the mutually-recursive mid-tier and
//! blocked the aspirational `core ← geom ← sim` layering (PLAN §4).
//! These are pure geometry, and `geom` is the lowest layer every
//! consumer can reach *downward*, so the figure spec belongs here.
//! With this module in place `geom` depends only on `core` + `limits`
//! and the layer checker promotes it below the mid-tier cycle
//! (see `build.zig`).

const std = @import("std");
const assert = std.debug.assert;

const math = @import("../core/math.zig");

// =============================================================================
// Capsule base dimensions
// =============================================================================

/// Total capsule height in metres. CS uses 1.8 m for the standing
/// model; we keep the same so player-vs-player line-of-sight tests
/// match a familiar mental model.
pub const PLAYER_HEIGHT: f32 = 1.8;

/// Capsule radius in metres. 0.4 m is the CS-class "shoulders" radius.
/// Affects clamp distance from walls and the capsule sweep.
pub const PLAYER_RADIUS: f32 = 0.4;

/// Maps give spawns this far above the floor they belong to, so that a spawn
/// is a point in the open and not one on a surface, which a ray from it would
/// hit or miss by rounding.
pub const SPAWN_ABOVE_FLOOR_M: f32 = 1;

/// The centre of someone standing at `spawn`.
pub fn standingAt(spawn: math.Vec3) math.Vec3 {
    assert(spawn.isFinite());
    comptime assert(PLAYER_HEIGHT * 0.5 < SPAWN_ABOVE_FLOOR_M);
    // The floor's height comes first, so that a floor at zero adds nothing,
    // not even a rounding error.
    const floor = spawn.z() - SPAWN_ABOVE_FLOOR_M;
    return math.Vec3.init(spawn.x(), spawn.y(), floor + PLAYER_HEIGHT * 0.5);
}

// =============================================================================
// Two-cylinder hit model — body + head
// =============================================================================
//
// The rendered peer/bot proxy (`geom/bot_proxy.zig`) and the hitscan hit
// volumes (`sim/systems/lagcomp.zig` builds two `.cylinder`
// `weapons.CapsuleTarget`s per player) share these constants. The body
// you see is always inside the cylinders bullets test, so nothing visible
// is safe to hit; a near miss beside a leg still counts. Both live in model space with z = 0 at the *capsule
// centre* (= `Player.position`): the feet sit at `-PLAYER_HEIGHT/2`, the
// crown at `+PLAYER_HEIGHT/2`.
//
// Why two volumes rather than one full-height capsule plus a z-threshold:
// the head is deliberately *narrower* than the body, so a z-only test on a
// full-width capsule would register "phantom" headshots beside the visible
// head. Separate volumes keep the hitbox honest to the model (CLAUDE
// rule 1: solve it correctly the first time).
//
// Why the hit volumes are *cylinders*, not capsules: a capsule inscribed
// in the cylinder leaves its rim corners uncovered, so a shot on the
// visible head's edge passes through the inscribed sphere and misses (the
// "headshots don't always connect" report). See
// `math.rayIntersectVerticalCylinder`.

/// Head cylinder radius. Under half the body radius — a clearly smaller
/// target that rewards precise aim. Drives both the rendered head and the
/// head hit-volume.
pub const HEAD_RADIUS_M: f32 = 0.18;

/// Head cylinder height (vertical extent of the small top cylinder).
/// Pinned to `2 * HEAD_RADIUS_M` so the head reads as a roughly cubic cap
/// (as tall as it is wide) on top of the body. The head hit-volume is the
/// same flat-capped cylinder, so its crown sits exactly at the rendered
/// crown — no bulge above, no gap below. CLAUDE rule 18 — the `2 *` shows
/// the radius→diameter intent explicitly.
pub const HEAD_HEIGHT_M: f32 = 2.0 * HEAD_RADIUS_M;

/// Body cylinder radius. Reuses `PLAYER_RADIUS` so the wide lower hitbox
/// matches the movement capsule the BVH sweep already uses.
pub const BODY_RADIUS_M: f32 = PLAYER_RADIUS;

/// Body cylinder height — the rest of the standing height under the head.
pub const BODY_HEIGHT_M: f32 = PLAYER_HEIGHT - HEAD_HEIGHT_M;

/// Model-space z of the *body* hit-cylinder centre, relative to the player
/// capsule centre. The body occupies `[-H/2, H/2 - HEAD_HEIGHT_M]`, whose
/// midpoint is `-HEAD_HEIGHT_M/2`.
pub const BODY_CENTER_Z_OFFSET_M: f32 = -(HEAD_HEIGHT_M / 2.0);

/// Model-space z of the *head* hit-cylinder centre, relative to the player
/// capsule centre. The head occupies `[H/2 - HEAD_HEIGHT_M, H/2]`, whose
/// midpoint is `(H - HEAD_HEIGHT_M)/2`.
pub const HEAD_CENTER_Z_OFFSET_M: f32 = (PLAYER_HEIGHT - HEAD_HEIGHT_M) / 2.0;

comptime {
    // CLAUDE rule 3 — split assertions, one invariant each.
    // The head must be a strictly smaller target than the body, else the
    // "small one on top" framing (and the headshot reward) is meaningless.
    assert(HEAD_RADIUS_M < BODY_RADIUS_M);
    // Body stays taller than it is wide (height > diameter) so the
    // silhouette reads as an upright torso, not a disc. A `.cylinder`
    // hit volume doesn't require this (unlike the old capsule, which
    // needed height >= 2*radius for a valid segment), but the
    // proportion is still part of the intended shape.
    assert(BODY_HEIGHT_M > 2.0 * BODY_RADIUS_M);
    // Head is at least as tall as it is wide (see HEAD_HEIGHT_M).
    assert(HEAD_HEIGHT_M >= 2.0 * HEAD_RADIUS_M);
    // The two stacked cylinders must reconstruct the full standing height
    // with no gap or overlap. CLAUDE rule 11: positive form.
    assert(BODY_HEIGHT_M + HEAD_HEIGHT_M == PLAYER_HEIGHT);
    // Head sits above the body: its centre is higher than the body's.
    assert(HEAD_CENTER_Z_OFFSET_M > BODY_CENTER_Z_OFFSET_M);
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "figure dimensions reconstruct the standing height with no gap" {
    // The two stacked cylinders plus their offsets must tile the full
    // [-H/2, H/2] band exactly — the same invariant the comptime block
    // pins, restated as a runtime test so a future tweak that breaks it
    // shows up as a failing test name, not just a compile abort.
    try testing.expectEqual(PLAYER_HEIGHT, BODY_HEIGHT_M + HEAD_HEIGHT_M);
    // Body bottom (feet) and head top (crown) span exactly the height.
    const feet_z = BODY_CENTER_Z_OFFSET_M - BODY_HEIGHT_M / 2.0;
    const crown_z = HEAD_CENTER_Z_OFFSET_M + HEAD_HEIGHT_M / 2.0;
    try testing.expectApproxEqAbs(@as(f32, -PLAYER_HEIGHT / 2.0), feet_z, 1.0e-6);
    try testing.expectApproxEqAbs(@as(f32, PLAYER_HEIGHT / 2.0), crown_z, 1.0e-6);
}

test "the body/head seam meets with no overlap" {
    // Top of the body equals the bottom of the head — the shared seam.
    const body_top = BODY_CENTER_Z_OFFSET_M + BODY_HEIGHT_M / 2.0;
    const head_bottom = HEAD_CENTER_Z_OFFSET_M - HEAD_HEIGHT_M / 2.0;
    try testing.expectApproxEqAbs(body_top, head_bottom, 1.0e-6);
}
