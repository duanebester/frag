//! Physics hot loops — Phase 4 Pass 2 (PLAN.md §7).
//!
//! Four primitive-pointer functions (CLAUDE rule 20: no `self`,
//! only primitive args; no field captured across iterations):
//!
//!   * `integrate_motion`         — Transform.position += Velocity * dt
//!   * `integrate_aabbs`          — BoxBounds (min, max) += Velocity * dt
//!   * `aabb_overlap_count`       — N² broadphase, counts (i, j) pairs
//!   * `aabb_overlap_count_range` — sharded variant for parallel jobs
//!
//! Pass 4.4 status of the broadphase pair
//! --------------------------------------
//! `aabb_overlap_count` and `aabb_overlap_count_range` are no
//! longer on the Phase 4 sim gate's hot path — the bench drives
//! the SAP broadphase from `sim/broadphase.zig` instead, because
//! the N² algorithm cannot fit 4096²/2 ≈ 8.4 M comparisons into
//! the 1 ms budget even across 8 P-cores. The N² functions stay
//! here as the *reference oracle* the SAP tests in
//! `sim/broadphase.zig` compare against, and as the "obviously
//! correct" implementation any future broadphase change can diff
//! against. They remain `pub` and tested so the oracle role is
//! load-bearing, not vestigial. CLAUDE rule 16: say why.
//!
//! The Pass 3 budget gate ("4096 entities in < 1 ms") is what
//! these functions originally existed for. They are tested here
//! in isolation against locally-built arrays — no World, no ECS
//! — so Pass 4.4 can verify SAP byte-for-byte against them with
//! confidence that the oracle itself is correct.
//!
//! Why pass `[*]Transform` and not `[*]Vec3`
//! -----------------------------------------
//! `integrate_motion` moves only the `position` field of `Transform`,
//! and `integrate_aabbs` ignores the rotation entirely. We could
//! decompose into pure-Vec3 functions, but the ECS chunk layout
//! stores `Transform` as a contiguous SoA section (one `[*]Transform`
//! base pointer per chunk). Decomposing would force the caller to
//! either keep two parallel arrays (extra storage + write-back cost)
//! or take a stride-aware loop (extra arithmetic per iteration). The
//! Transform pointer is what `componentArrayT` already returns — we
//! trust the compiler to fold `&transforms[i].position.v` into a
//! single 16-byte load on M-series.
//!
//! Vector lane discipline
//! ----------------------
//! `Vec3` is an aligned `[4]f32` (SIMD via `vec()`) with a w lane that we keep at 0
//! (see `core/math.zig` Vec3.init). Every operation below is
//! whole-vector arithmetic on the underlying `.v` field, which means
//! the w lane participates — but `0 + 0*dt = 0`, so it stays a zero
//! through every integration. The AABB overlap test reads `.x()/.y()
//! /.z()` so the w lane is never compared. CLAUDE rule 21 (buffer
//! bleeds): the w lane is asserted zero in tests so a future code
//! path that smuggles non-zero into it lights up here, not in the
//! Phase 8 wire format.

const std = @import("std");
const assert = std.debug.assert;

const components = @import("components.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");

// =============================================================================
// Motion integration
// =============================================================================

/// Integrate position from velocity over `dt_seconds` for `count`
/// entities. Reads `velocities[i].linear`, writes
/// `transforms[i].position`. Rotation is untouched.
///
/// `dt_seconds` is permissively bounded — the substep budget that
/// production sim runs under (`MAX_SUBSTEPS_PER_FRAME * TICK_PERIOD_S
/// ≈ 31 ms`) is enforced by `sim/tick.zig`'s `tickOnce`, not here.
/// These primitives also serve the determinism harness (Pass 3) and
/// the bench, both of which legitimately step large `dt` values
/// across short integrations. The assertions below catch only
/// nonsense (negative, NaN, Inf).
///
/// Hot loop — primitive args, no `self`. The two pointers must
/// alias *separate* arrays (asserted nowhere in release because the
/// ECS guarantees this; debug builds would catch overlap via the
/// allocator's bookkeeping if it were violated).
pub fn integrate_motion(
    transforms: [*]components.Transform,
    velocities: [*]const components.Velocity,
    count: u32,
    dt_seconds: f32,
) void {
    assert(dt_seconds >= 0.0);
    assert(std.math.isFinite(dt_seconds));
    // Pair with the writer in `movement.integrateChunk`, which sources
    // `count` from `view.entity_count` (`<= ENTITIES_PER_CHUNK`). A
    // bad count would walk past the chunk's SoA section into the next
    // archetype's memory; catch it here before the loop (CLAUDE rule
    // 3/11). One SoA chunk holds at most `ENTITIES_PER_CHUNK` entities.
    assert(count <= limits.ENTITIES_PER_CHUNK);

    const dt_splat: @Vector(4, f32) = @splat(dt_seconds);
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        // The arithmetic is `position += velocity * dt`. Operating
        // on the underlying `@Vector(4, f32)` lets the compiler
        // emit a single FMLA on aarch64 (one instruction per entity)
        // when ReleaseFast is on; Debug emits a load/store pair
        // around a vector multiply.
        transforms[i].position.v = transforms[i].position.vec() + velocities[i].linear.vec() * dt_splat;
    }
}

/// Translate world-space AABBs by velocity over `dt_seconds`. Does
/// not rotate the box (v1 has no angular velocity, PLAN §10).
///
/// Why we maintain world-space `min/max` rather than recomputing
/// from `(center, half_extent)` every tick: the broadphase below
/// reads min/max directly. Two FADD per entity here saves six
/// FMA + three FSUB per entity in the broadphase, which runs N²
/// rather than N. CLAUDE rule 7 (back-of-envelope): for 4096
/// entities the broadphase is ~8 M comparisons; the integration
/// is 4 K. Pay the integration cost, save the broadphase cost.
pub fn integrate_aabbs(
    bounds: [*]components.BoxBounds,
    velocities: [*]const components.Velocity,
    count: u32,
    dt_seconds: f32,
) void {
    assert(dt_seconds >= 0.0);
    assert(std.math.isFinite(dt_seconds));
    // Same paired cap as `integrate_motion`: `count` comes from a
    // single chunk's `entity_count`, never above `ENTITIES_PER_CHUNK`.
    // Catches a bad count before the SoA walk (CLAUDE rule 3/11).
    assert(count <= limits.ENTITIES_PER_CHUNK);

    const dt_splat: @Vector(4, f32) = @splat(dt_seconds);
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const delta = velocities[i].linear.vec() * dt_splat;
        bounds[i].min.v = bounds[i].min.vec() + delta;
        bounds[i].max.v = bounds[i].max.vec() + delta;
    }
}

// =============================================================================
// Broadphase — N² AABB overlap count
// =============================================================================

/// Count overlapping (i, j) pairs with j > i. Pure N².
/// Pass 4.4 moved the Phase 4 budget gate off this function and
/// onto `sim/broadphase.zig`'s SAP variant — N²'s 8 M comparisons
/// at 4096 entities couldn't fit the 1 ms budget. This function
/// stays as the *oracle* SAP's tests compare against. Worst case
/// is ~8 M comparisons → < 30 ns
/// per comparison amortised. M2 P-core does ~3 cycles per AABB
/// test (3 SIMD compares + a popcount-style reduce); at 3.5 GHz
/// that's 0.85 ns per test, giving ~3× headroom.
pub fn aabb_overlap_count(
    bounds: [*]const components.BoxBounds,
    count: u32,
) u32 {
    return aabb_overlap_count_range(bounds, count, 0, count);
}

/// Sharded variant — counts pairs (i, j) with `i_first <= i < i_last`
/// and `i < j < count`. Originally used by the parallel N² fan-out
/// in the bench; Pass 4.4 retired that path in favour of SAP, but
/// the function stays because (1) the sum-of-shards-equals-whole
/// invariant is a useful oracle property the test below pins, and
/// (2) a future re-introduction of a sharded broadphase (e.g. SAP
/// with per-axis-bin parallelism) would re-use the same shape.
///
/// Note the upper-triangular structure: each shard's `i` range tests
/// against j > i across the *whole* `count`. Splitting `i` evenly
/// is therefore not work-balanced (the i=0 shard runs N tests, the
/// i=count-1 shard runs 0). The retired bench fan-out used small
/// enough tiles that the imbalance amortised. CLAUDE rule 7: a
/// future "balanced" sharding pass would split work proportional to
/// `count - i_first`, but that adds complexity for a Pass 4 problem.
pub fn aabb_overlap_count_range(
    bounds: [*]const components.BoxBounds,
    count: u32,
    i_first: u32,
    i_last: u32,
) u32 {
    assert(i_first <= i_last);
    assert(i_last <= count);

    var pairs: u32 = 0;
    var i: u32 = i_first;
    while (i < i_last) : (i += 1) {
        const ai = bounds[i];
        var j: u32 = i + 1;
        while (j < count) : (j += 1) {
            if (aabbsOverlap(ai, bounds[j])) pairs += 1;
        }
    }
    return pairs;
}

/// Single AABB-vs-AABB overlap. `inline` so the compiler can hoist
/// `ai`'s loads outside the inner loop in `aabb_overlap_count_range`.
///
/// We use `.x()/.y()/.z()` accessors rather than vector compare +
/// reduce because:
///   1. The early-out structure (`return false` on first miss) is
///      faster than computing all six comparisons unconditionally
///      for typical sparse contact graphs.
///   2. Vector-compare + `@reduce(.And, ...)` would also have to
///      mask out the w lane to avoid 0-vs-0 always succeeding.
///      Easier to skip it.
inline fn aabbsOverlap(a: components.BoxBounds, b: components.BoxBounds) bool {
    if (a.max.x() < b.min.x()) return false;
    if (a.min.x() > b.max.x()) return false;
    if (a.max.y() < b.min.y()) return false;
    if (a.min.y() > b.max.y()) return false;
    if (a.max.z() < b.min.z()) return false;
    if (a.min.z() > b.max.z()) return false;
    return true;
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "integrate_motion: zero velocity is a no-op" {
    var transforms = [_]components.Transform{
        .{ .position = math.Vec3.init(1, 2, 3), .rotation = math.Quat.identity },
        .{ .position = math.Vec3.init(-5, 0, 7), .rotation = math.Quat.identity },
    };
    const velocities = [_]components.Velocity{
        .{ .linear = math.Vec3.zero },
        .{ .linear = math.Vec3.zero },
    };

    integrate_motion(&transforms, &velocities, 2, 0.1);

    try testing.expectEqual(@as(f32, 1), transforms[0].position.x());
    try testing.expectEqual(@as(f32, 2), transforms[0].position.y());
    try testing.expectEqual(@as(f32, 3), transforms[0].position.z());
    try testing.expectEqual(@as(f32, -5), transforms[1].position.x());
    try testing.expectEqual(@as(f32, 7), transforms[1].position.z());
}

test "integrate_motion: position advances by velocity * dt" {
    var transforms = [_]components.Transform{
        .{ .position = math.Vec3.init(0, 0, 0), .rotation = math.Quat.identity },
    };
    const velocities = [_]components.Velocity{
        .{ .linear = math.Vec3.init(10, -5, 2) },
    };

    integrate_motion(&transforms, &velocities, 1, 0.5);

    // 0 + 10 * 0.5 = 5; 0 + (-5) * 0.5 = -2.5; 0 + 2 * 0.5 = 1.
    try testing.expectEqual(@as(f32, 5), transforms[0].position.x());
    try testing.expectEqual(@as(f32, -2.5), transforms[0].position.y());
    try testing.expectEqual(@as(f32, 1), transforms[0].position.z());
}

test "integrate_motion: w lane stays zero (CLAUDE rule 21)" {
    // Sentinel: a Vec3 built via Vec3.init has w=0; verify the hot
    // loop preserves that across many iterations.
    var transforms: [16]components.Transform = undefined;
    var velocities: [16]components.Velocity = undefined;
    var i: u32 = 0;
    while (i < 16) : (i += 1) {
        transforms[i] = .{
            .position = math.Vec3.init(@floatFromInt(i), 0, 0),
            .rotation = math.Quat.identity,
        };
        velocities[i] = .{ .linear = math.Vec3.init(1, 1, 1) };
    }

    integrate_motion(&transforms, &velocities, 16, 0.125);

    var k: u32 = 0;
    while (k < 16) : (k += 1) {
        const arr: [4]f32 = transforms[k].position.v;
        try testing.expectEqual(@as(f32, 0), arr[3]);
    }
}

test "integrate_aabbs: AABB translates without changing extent" {
    var bounds = [_]components.BoxBounds{
        .{ .min = math.Vec3.init(-1, -1, -1), .max = math.Vec3.init(1, 1, 1) },
    };
    const velocities = [_]components.Velocity{
        .{ .linear = math.Vec3.init(2, 0, 0) },
    };

    integrate_aabbs(&bounds, &velocities, 1, 0.5);

    // Original extent: 2 × 2 × 2; translated by (1, 0, 0).
    try testing.expectEqual(@as(f32, 0), bounds[0].min.x()); // -1 + 1
    try testing.expectEqual(@as(f32, 2), bounds[0].max.x()); //  1 + 1
    try testing.expectEqual(@as(f32, -1), bounds[0].min.y());
    try testing.expectEqual(@as(f32, 1), bounds[0].max.y());
}

test "aabb_overlap_count: two boxes that overlap report 1 pair" {
    const bounds = [_]components.BoxBounds{
        .{ .min = math.Vec3.init(0, 0, 0), .max = math.Vec3.init(2, 2, 2) },
        .{ .min = math.Vec3.init(1, 1, 1), .max = math.Vec3.init(3, 3, 3) },
    };
    try testing.expectEqual(@as(u32, 1), aabb_overlap_count(&bounds, 2));
}

test "aabb_overlap_count: disjoint boxes report 0 pairs" {
    const bounds = [_]components.BoxBounds{
        .{ .min = math.Vec3.init(0, 0, 0), .max = math.Vec3.init(1, 1, 1) },
        .{ .min = math.Vec3.init(2, 2, 2), .max = math.Vec3.init(3, 3, 3) },
    };
    try testing.expectEqual(@as(u32, 0), aabb_overlap_count(&bounds, 2));
}

test "aabb_overlap_count: touching boundaries count as overlap" {
    // Two boxes that share a face — the broadphase's job is to
    // surface candidates for the narrowphase, so "touching" is
    // a hit. CLAUDE rule 11 (state invariants positively): the
    // contract is `>=` / `<=`, not strict.
    const bounds = [_]components.BoxBounds{
        .{ .min = math.Vec3.init(0, 0, 0), .max = math.Vec3.init(1, 1, 1) },
        .{ .min = math.Vec3.init(1, 0, 0), .max = math.Vec3.init(2, 1, 1) },
    };
    try testing.expectEqual(@as(u32, 1), aabb_overlap_count(&bounds, 2));
}

test "aabb_overlap_count: dense cluster of N=8 produces N*(N-1)/2 pairs" {
    // All eight boxes contain the origin → every pair overlaps.
    var bounds: [8]components.BoxBounds = undefined;
    var i: u32 = 0;
    while (i < 8) : (i += 1) {
        const f: f32 = @floatFromInt(i + 1);
        bounds[i] = .{
            .min = math.Vec3.init(-f, -f, -f),
            .max = math.Vec3.init(f, f, f),
        };
    }
    // C(8, 2) = 28.
    try testing.expectEqual(@as(u32, 28), aabb_overlap_count(&bounds, 8));
}

test "aabb_overlap_count_range: shards sum to the whole" {
    // Same dense-cluster setup as above, but split into shards and
    // verify the sum equals the unsharded total. This invariant
    // is what made the function useful as a parallel-fanout shard,
    // and remains useful for any future re-introduction of a
    // sharded broadphase.
    var bounds: [16]components.BoxBounds = undefined;
    var i: u32 = 0;
    while (i < 16) : (i += 1) {
        const f: f32 = @floatFromInt(i + 1);
        bounds[i] = .{
            .min = math.Vec3.init(-f, -f, -f),
            .max = math.Vec3.init(f, f, f),
        };
    }
    const total = aabb_overlap_count(&bounds, 16);

    // Split into 4 shards of 4. Each shard tests its own range of i
    // against ALL j > i, so the sum is the total.
    const a = aabb_overlap_count_range(&bounds, 16, 0, 4);
    const b = aabb_overlap_count_range(&bounds, 16, 4, 8);
    const c = aabb_overlap_count_range(&bounds, 16, 8, 12);
    const d = aabb_overlap_count_range(&bounds, 16, 12, 16);

    try testing.expectEqual(total, a + b + c + d);
    // Also confirm the grand total is C(16, 2) = 120.
    try testing.expectEqual(@as(u32, 120), total);
}

test "aabb_overlap_count_range: empty range returns 0" {
    const bounds = [_]components.BoxBounds{
        .{ .min = math.Vec3.init(0, 0, 0), .max = math.Vec3.init(1, 1, 1) },
        .{ .min = math.Vec3.init(0, 0, 0), .max = math.Vec3.init(1, 1, 1) },
    };
    try testing.expectEqual(@as(u32, 0), aabb_overlap_count_range(&bounds, 2, 0, 0));
    try testing.expectEqual(@as(u32, 0), aabb_overlap_count_range(&bounds, 2, 2, 2));
}

test "integrate + broadphase: linear sweep-through preserves transient overlap" {
    // Two boxes on a collision course — initially disjoint, advance
    // one by velocity until they overlap. Validates that the two hot
    // loops compose correctly: the same `dt` applied to motion +
    // bounds keeps them in sync.
    var transforms = [_]components.Transform{
        .{ .position = math.Vec3.init(0, 0, 0), .rotation = math.Quat.identity },
        .{ .position = math.Vec3.init(10, 0, 0), .rotation = math.Quat.identity },
    };
    var bounds = [_]components.BoxBounds{
        .{ .min = math.Vec3.init(-1, -1, -1), .max = math.Vec3.init(1, 1, 1) },
        .{ .min = math.Vec3.init(9, -1, -1), .max = math.Vec3.init(11, 1, 1) },
    };
    const velocities = [_]components.Velocity{
        .{ .linear = math.Vec3.init(5, 0, 0) }, // entity 0 chasing
        .{ .linear = math.Vec3.zero },
    };

    // Initially disjoint.
    try testing.expectEqual(@as(u32, 0), aabb_overlap_count(&bounds, 2));

    // dt=0.5s → entity 0 advances 2.5 m. New AABB: (1.5, -1, -1) →
    // (3.5, 1, 1). Still disjoint from (9, -1, -1) → (11, 1, 1).
    integrate_motion(&transforms, &velocities, 2, 0.5);
    integrate_aabbs(&bounds, &velocities, 2, 0.5);
    try testing.expectEqual(@as(u32, 0), aabb_overlap_count(&bounds, 2));

    // Another dt=1.5s (advance 7.5 m). New AABB: (9, -1, -1) →
    // (11, 1, 1). Now touching the second box.
    integrate_motion(&transforms, &velocities, 2, 1.5);
    integrate_aabbs(&bounds, &velocities, 2, 1.5);
    try testing.expectEqual(@as(u32, 1), aabb_overlap_count(&bounds, 2));
}

// Compile-time bookkeeping. CLAUDE rule 4: cap everything that has
// a meaningful upper bound. The N² broadphase is bounded by the
// number of moving collidables, which itself is bounded by
// `MAX_ENTITIES`. The pair count fits in u32 because
// `MAX_ENTITIES * (MAX_ENTITIES - 1) / 2 < 2^32` for our 4096 cap.
comptime {
    const max_pairs: u64 = @as(u64, limits.MAX_ENTITIES) *
        @as(u64, limits.MAX_ENTITIES - 1) / 2;
    assert(max_pairs <= std.math.maxInt(u32));
}
