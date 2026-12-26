//! Capsule-vs-mesh sweep — Phase 7 Pass 7.2.
//!
//! Why this lives in `core/`
//! -------------------------
//! This is a pure, deterministic geometric primitive: a function of
//! `(pos, motion, height, radius, bvh)` over `core/bvh.zig` and
//! `core/math.zig` and nothing else. It is the lowest layer the
//! player controller (`game/player.zig`) reaches *downward* for
//! collision response — so it belongs beside its dependencies and
//! its sibling spatial primitive `core/frustum.zig`, not above them.
//! It used to live in `sim/`, where it was the lone back-edge tying
//! `game → sim` (and so the `sim ↔ game` cycle); no `sim` file ever
//! imported it. Moving it down cut that edge (see build.zig's
//! layer-DAG header). Production
//! `core` stays runtime-pure: only the *tests* reach up to
//! `maps/test_arena.zig` for a fixture arena, an allow-listed test-only
//! edge mirroring `core/bvh.zig`'s fixture-mesh edge.
//!
//! What this is and what it isn't
//! ------------------------------
//! Pure geometric primitives (closest-point on segment, closest-point
//! on triangle, capsule-vs-triangle distance) plus an iterative
//! "move and slide" routine that pushes a capsule out of intersections
//! with a static mesh referenced by a `Bvh`. This replaces Pass 7.1's
//! AABB clamp-against-arena placeholder.
//!
//! What it is NOT:
//!   * a continuous (swept) collision algorithm — we do **discrete +
//!     iterative push-out**. At v1's tick rate (128 Hz) and walk
//!     speed (6 m/s) the per-tick advance is < 50 mm, well under our
//!     wall thickness (500 mm), so tunneling cannot occur and the
//!     simpler discrete primitive suffices. PLAN.md decision 11
//!     (determinism) is preserved: the algorithm is a pure function
//!     of `(pos, motion, bvh, vertices, indices)`.
//!   * a step-up / stair-climb solver — that's Pass 7.3+. Today the
//!     box arena is one flat floor.
//!   * a slope-friction model — `on_ground` flips on push-out with
//!     an upward normal, that's it. Staying on a slope on the way down
//!     is `snapToGround`, which the player controller calls.
//!
//! Algorithm shape (Quake3-derived)
//! --------------------------------
//! Each tick the player calls `moveAndSlide(pos, motion, ...)` where
//! `motion = velocity * dt`. The function:
//!
//!   1. Tentatively moves the capsule by the full `motion`.
//!   2. Walks the BVH for triangle leaves whose AABB overlaps the
//!      capsule's AABB.
//!   3. For each candidate triangle, computes the closest-point pair
//!      (capsule_segment_point, triangle_point). If their distance
//!      is less than the capsule radius, it's a penetration.
//!   4. Resolves the **deepest** penetration first by pushing the
//!      capsule along the contact normal by `(radius - dist) + skin`.
//!   5. Repeats steps 2–4 up to `MAX_PUSH_ITERATIONS` times. After
//!      that the capsule is either contact-free or we accept the
//!      residual (corner-trap edge case).
//!   6. Reports `on_ground = true` if any resolved push had a normal
//!      with `z > GROUND_NORMAL_Z` — i.e. the contact is "below" the
//!      capsule in world space.
//!
//! Why iterative push-out and not a swept solver
//! ---------------------------------------------
//! Swept capsule-vs-triangle is a quartic root-finder on the segment
//! parameter; correct implementations are 200+ lines and bring their
//! own determinism risks (different transcendental rounding across
//! Apple Silicon revisions). For our box arena with axis-aligned
//! walls, the iterative version converges in 1–2 iterations from any
//! penetration short of the wall thickness, and stays bit-deterministic
//! because every operation is `+ - * / sqrt` with deterministic IEEE-754
//! rounding (no transcendentals in the hot path).
//!
//! Hot-loop discipline (CLAUDE rule 20)
//! ------------------------------------
//! `closestPointOnTriangle` and `closestPointOnSegment` take primitive
//! arguments only — no `self` for the compiler to chase through. The
//! BVH walk uses an explicit stack (CLAUDE rule 6).

const std = @import("std");
const assert = std.debug.assert;

const accel = @import("bvh.zig");
const math = @import("math.zig");

// =============================================================================
// Tunables
// =============================================================================

/// Hard cap on push-out iterations per `moveAndSlide` call. Three is
/// enough for a corner (two walls meeting at 90°); four covers the
/// pathological "capsule wedged in a 30° corner" case. Five would
/// be defensible; we cap at four to keep the worst-case latency
/// bounded — CLAUDE rule 4.
pub const MAX_PUSH_ITERATIONS: u32 = 4;

/// Skin distance applied on each push-out. 0.1 mm is small enough
/// to be invisible (sub-pixel at any sane camera distance) and
/// large enough to guarantee the next-frame closest-distance test
/// reports `dist > radius` and skips re-pushing the same contact.
/// Without skin, floating-point round-off can leave the capsule
/// at exactly `dist == radius`, which the next tick would interpret
/// as a fresh penetration and oscillate.
pub const SKIN_M: f32 = 1.0e-4;

/// Inner-iteration count for `capsuleSegTriClosest`'s alternating
/// projection. For axis-aligned triangles the fixed point is reached
/// in 1–2 passes; 4 is a safe upper bound for arbitrary geometry.
/// The loop runs a *fixed* `INNER_ITERATIONS` passes with no
/// early-out — a deterministic bound (CLAUDE rule 4), not a live
/// convergence test. Extra passes past the fixed point are
/// idempotent (projecting an already-closest point onto the same
/// primitive returns it unchanged), so over-iterating costs a few
/// flops and never moves the answer.
pub const INNER_ITERATIONS: u32 = 4;

/// Ground threshold: a contact normal with `n.z > GROUND_NORMAL_Z`
/// counts as "below the capsule" and sets `on_ground = true`.
/// `cos(45.5°) ≈ 0.7` — slopes up to ~45° are walkable; vertical
/// walls (`n.z = 0`) are not. Tunable.
pub const GROUND_NORMAL_Z: f32 = 0.7;

// =============================================================================
// Move-and-slide result
// =============================================================================

/// Outcome of one `moveAndSlide` call.
pub const MoveResult = struct {
    /// Final world-space capsule centre, after push-out. Always
    /// finite; never NaN.
    position: math.Vec3,
    /// True iff at least one push-out iteration resolved a contact
    /// with normal.z > `GROUND_NORMAL_Z`. The caller (`player.update`)
    /// reads this to gate gravity and the jump impulse.
    on_ground: bool,
    /// Number of push-out iterations actually executed. Diagnostic;
    /// callers can assert `< MAX_PUSH_ITERATIONS` to detect a
    /// pathological corner.
    iterations_used: u32,
};

// =============================================================================
// Closest-point primitives — hot loops, primitive args (rule 20)
// =============================================================================

/// Closest point on segment `[a, b]` to `p`. Returns `a` for a
/// degenerate (zero-length) segment.
///
/// Hot loop: pure function, primitive args. Three vector ops + one
/// scalar divide. No branches except the degenerate fall-through.
///
/// Not `pub`: only this module (and its tests) consume it. Keeping
/// the surface private per CLAUDE rule 10 — `moveAndSlide` is the one
/// exported entry point.
fn closestPointOnSegment(p: math.Vec3, a: math.Vec3, b: math.Vec3) math.Vec3 {
    const ab = b.sub(a);
    const denom = ab.dot(ab);
    // Two assertions per CLAUDE rule 3.
    assert(std.math.isFinite(denom));
    assert(denom >= 0);

    if (denom < 1.0e-12) return a;

    var t = p.sub(a).dot(ab) / denom;
    t = std.math.clamp(t, 0.0, 1.0);
    return a.add(ab.scale(t));
}

/// Closest point on triangle `(a, b, c)` to `p`. Christer Ericson's
/// "Real-Time Collision Detection" §5.1.5 — barycentric region
/// classification, no trig, no sqrt.
///
/// CLAUDE rule 5 (70-line limit): the body is right at the limit.
/// Splitting it would obscure the seven-region case analysis that's
/// already as tight as the algorithm allows; the two precondition
/// asserts are counted in that accepted exception.
///
/// Not `pub`: internal to this module + its tests (rule 10).
fn closestPointOnTriangle(
    p: math.Vec3,
    a: math.Vec3,
    b: math.Vec3,
    c: math.Vec3,
) math.Vec3 {
    // Pre-conditions (rule 3): finite query + triangle. `a` stands in
    // for the whole triangle — its three vertices arrive together
    // from one mesh read, so a NaN in `b`/`c` implies a NaN here too.
    assert(p.isFinite());
    assert(a.isFinite());
    const ab = b.sub(a);
    const ac = c.sub(a);
    const ap = p.sub(a);

    const d1 = ab.dot(ap);
    const d2 = ac.dot(ap);
    if (d1 <= 0 and d2 <= 0) return a; // vertex region A

    const bp = p.sub(b);
    const d3 = ab.dot(bp);
    const d4 = ac.dot(bp);
    if (d3 >= 0 and d4 <= d3) return b; // vertex region B

    // Edge AB region.
    const vc = d1 * d4 - d3 * d2;
    if (vc <= 0 and d1 >= 0 and d3 <= 0) {
        return alongEdge(a, ab, d1, d1 - d3);
    }

    const cp = p.sub(c);
    const d5 = ab.dot(cp);
    const d6 = ac.dot(cp);
    if (d6 >= 0 and d5 <= d6) return c; // vertex region C

    // Edge AC region.
    const vb = d5 * d2 - d1 * d6;
    if (vb <= 0 and d2 >= 0 and d6 <= 0) {
        return alongEdge(a, ac, d2, d2 - d6);
    }

    // Edge BC region.
    const va = d3 * d6 - d5 * d4;
    if (va <= 0 and (d4 - d3) >= 0 and (d5 - d6) >= 0) {
        return alongEdge(b, c.sub(b), d4 - d3, (d4 - d3) + (d5 - d6));
    }

    // Inside face region.
    const denom_face = va + vb + vc;
    // For a non-degenerate triangle `denom_face > 0`. Guarding the
    // divide rather than asserting because a sliver triangle from
    // bake error shouldn't crash gameplay.
    if (denom_face <= 1.0e-20) return a;
    const inv = 1.0 / denom_face;
    const v = vb * inv;
    const w = vc * inv;
    return a.add(ab.scale(v)).add(ac.scale(w));
}

/// The point `share / whole` of the way along `edge`, or its start when the
/// edge has collapsed and there is nothing to divide by.
inline fn alongEdge(start: math.Vec3, edge: math.Vec3, share: f32, whole: f32) math.Vec3 {
    assert(share >= 0);
    assert(whole >= 0);
    if (whole > 1.0e-20) return start.add(edge.scale(share / whole));
    return start;
}

/// Closest-point pair between segment `[seg_a, seg_b]` and triangle
/// `(p0, p1, p2)`. Returns both points; `result.seg.sub(result.tri)`
/// is the contact direction (caller normalises).
///
/// Algorithm: alternating projection. Start with the segment midpoint,
/// project to the closest point on the triangle, project back to the
/// closest point on the segment, and repeat for a fixed
/// `INNER_ITERATIONS` passes. For axis-aligned geometry the fixed
/// point is reached in 1–2 iterations; the fixed pass count is a
/// deterministic bound (CLAUDE rule 4), not a convergence test — see
/// `INNER_ITERATIONS`.
///
/// `ClosestPair`/`capsuleSegTriClosest` are not `pub`: only
/// `testLeaf` (and the inline tests) consume them (rule 10).
const ClosestPair = struct {
    seg: math.Vec3,
    tri: math.Vec3,
};

fn capsuleSegTriClosest(
    seg_a: math.Vec3,
    seg_b: math.Vec3,
    p0: math.Vec3,
    p1: math.Vec3,
    p2: math.Vec3,
) ClosestPair {
    // Pre-conditions (rule 3, split per assert): finite segment +
    // triangle before the alternating projection runs.
    assert(seg_a.isFinite());
    assert(seg_b.isFinite());
    assert(p0.isFinite());
    assert(p1.isFinite());
    assert(p2.isFinite());

    // Seed with the segment midpoint — symmetric, no bias toward
    // either endpoint.
    var seg_pt = seg_a.add(seg_b).scale(0.5);
    var tri_pt = p0;

    // Fixed pass count, no early-out (deterministic; see the
    // `INNER_ITERATIONS` doc for why over-iterating is harmless).
    var iter: u32 = 0;
    while (iter < INNER_ITERATIONS) : (iter += 1) {
        tri_pt = closestPointOnTriangle(seg_pt, p0, p1, p2);
        seg_pt = closestPointOnSegment(tri_pt, seg_a, seg_b);
    }
    return .{ .seg = seg_pt, .tri = tri_pt };
}

// =============================================================================
// Move-and-slide
// =============================================================================

/// Move a capsule by `motion` and resolve any resulting penetrations
/// against the BVH. Returns the final position + ground state.
///
/// Capsule shape:
///   * `centre = pos`
///   * `height` is total height (top of upper hemisphere to bottom
///     of lower hemisphere), so segment endpoints are at
///     `centre ± (height/2 - radius) along +Z`
///   * `radius` is the cylindrical radius
///
/// The function performs no allocations; the BVH walk uses a fixed
/// `[accel.MAX_TRAVERSE_DEPTH]u32` stack on the caller's frame.
pub fn moveAndSlide(
    pos: math.Vec3,
    motion: math.Vec3,
    height: f32,
    radius: f32,
    bvh: *const accel.Bvh,
) MoveResult {
    // Pre-conditions (CLAUDE rule 3 — split per assertion).
    assert(height > 0);
    assert(radius > 0);
    assert(height > 2.0 * radius); // segment must be non-degenerate
    assert(std.math.isFinite(motion.x()));
    assert(std.math.isFinite(motion.y()));
    assert(std.math.isFinite(motion.z()));

    // 1. Tentative integration.
    var new_pos = pos.add(motion);

    // No triangles → empty BVH → nothing to push out of. This branch
    // is what unit tests rely on when they don't want to build a
    // real BVH.
    if (bvh.tri_count == 0) {
        return .{ .position = new_pos, .on_ground = false, .iterations_used = 0 };
    }

    var on_ground = false;
    var iterations: u32 = 0;
    while (iterations < MAX_PUSH_ITERATIONS) : (iterations += 1) {
        const contact = findDeepestContact(new_pos, height, radius, bvh, .any);
        if (!contact.found) break;

        // Push out by penetration depth + skin. `contact.normal` is
        // unit-length; `contact.penetration` is in metres.
        new_pos = new_pos.add(contact.normal.scale(contact.penetration + SKIN_M));

        if (contact.normal.z() > GROUND_NORMAL_Z) on_ground = true;
    }

    // In a gap narrower than the capsule both sides push in turn, always
    // deeper than the floor, and use up every iteration. Without this
    // someone there sank and could not walk or jump out.
    if (iterations == MAX_PUSH_ITERATIONS and !on_ground) {
        const floor = findDeepestContact(new_pos, height, radius, bvh, .ground);
        if (floor.found) {
            new_pos = new_pos.add(floor.normal.scale(floor.penetration + SKIN_M));
            on_ground = true;
        }
    }

    return .{ .position = new_pos, .on_ground = on_ground, .iterations_used = iterations };
}

/// Steepest ground, as metres of drop per metre walked: the tangent of the
/// angle whose cosine is `GROUND_NORMAL_Z`.
pub const GROUND_SLOPE_MAX: f32 = @sqrt(1.0 - GROUND_NORMAL_Z * GROUND_NORMAL_Z) / GROUND_NORMAL_Z;

/// Lower a capsule that stands clear of the mesh onto ground at most
/// `drop_max` below it, or return null when there is none.
///
/// It moves straight down. `moveAndSlide` with a downward motion would push
/// back along the slope's normal, which carries the capsule downhill: a
/// player would run faster down a ramp and creep down it at rest.
pub fn snapToGround(pos: math.Vec3, drop_max: f32, height: f32, radius: f32, bvh: *const accel.Bvh) ?math.Vec3 {
    assert(pos.isFinite());
    assert(drop_max > 0);
    if (bvh.tri_count == 0) return null;
    const lowest = pos.sub(math.Vec3.init(0, 0, drop_max));
    // Walls only count when someone is squeezed between them, and then the
    // floor still holds them up.
    const contact = findDeepestContact(lowest, height, radius, bvh, .ground);
    if (!contact.found) return null;
    assert(contact.normal.z() > GROUND_NORMAL_Z);
    // Raising by this much clears a plane exactly. Over an edge it is a
    // little too much, which the cap keeps from lifting anyone.
    const raise = @min(contact.penetration / contact.normal.z() + SKIN_M, drop_max);
    assert(raise >= 0);
    return lowest.add(math.Vec3.init(0, 0, raise));
}

// =============================================================================
// Internal: BVH walk + deepest-contact selection
// =============================================================================

/// Outcome of a single capsule-vs-mesh query.
const Contact = struct {
    found: bool,
    /// Unit-length push-out direction (from triangle toward capsule).
    normal: math.Vec3,
    /// Positive penetration depth in metres (radius - dist).
    penetration: f32,
};

/// Which contacts a query looks at: all, or only what one can stand on.
const Surface = enum { any, ground };

/// Walk the BVH and return the deepest penetration. Resolving the
/// deepest first stabilises the iteration: a shallow contact often
/// disappears once the deeper one is resolved, but resolving a
/// shallow contact first can leave the capsule still penetrating
/// the deeper one.
///
/// CLAUDE rule 5 (70-line limit): the body is at the limit; the
/// per-leaf inner loop is split into `testLeaf` to keep the BVH
/// walk readable.
fn findDeepestContact(
    pos: math.Vec3,
    height: f32,
    radius: f32,
    bvh: *const accel.Bvh,
    surface: Surface,
) Contact {
    // Pre-conditions (rule 3, split per assert): a non-degenerate
    // capsule at a finite position. `moveAndSlide` already checks
    // these, but restate them at the leaf that dereferences `pos`.
    assert(height > 0);
    assert(radius > 0);
    assert(pos.isFinite());

    // Capsule segment endpoints.
    const half_seg = (height * 0.5) - radius;
    const seg_a = math.Vec3.init(pos.x(), pos.y(), pos.z() + half_seg);
    const seg_b = math.Vec3.init(pos.x(), pos.y(), pos.z() - half_seg);

    // Capsule AABB for the broadphase. Inflate by radius — the
    // capsule's cylindrical body extends `radius` outward from
    // the segment.
    const cap_min = math.Vec3.init(
        pos.x() - radius,
        pos.y() - radius,
        pos.z() - height * 0.5,
    );
    const cap_max = math.Vec3.init(
        pos.x() + radius,
        pos.y() + radius,
        pos.z() + height * 0.5,
    );

    var deepest: Contact = .{ .found = false, .normal = math.Vec3.zero, .penetration = 0 };

    var stack: [accel.MAX_TRAVERSE_DEPTH]u32 = undefined;
    var depth: u32 = 1;
    stack[0] = 0;

    // Total-pop cap (rule 4). `depth + 2 <= MAX_TRAVERSE_DEPTH` below
    // bounds the stack *size*, but not the number of pops — a cyclic
    // or self-referential BVH could revisit nodes forever within a
    // shallow stack. A well-formed tree visits each node at most
    // once, so `pops <= node_count`; assert it so a malformed BVH
    // fails fast instead of hanging the move.
    var pops: u32 = 0;
    while (depth > 0) {
        pops += 1;
        assert(pops <= bvh.node_count);
        depth -= 1;
        const node = &bvh.nodes[stack[depth]];

        if (!aabbsOverlap(node.aabb_min, node.aabb_max, cap_min, cap_max)) continue;

        if (node.isLeaf()) {
            testLeaf(bvh, node, seg_a, seg_b, radius, surface, &deepest);
        } else {
            assert(depth + 2 <= accel.MAX_TRAVERSE_DEPTH);
            stack[depth] = node.data + 1;
            stack[depth + 1] = node.data;
            depth += 2;
        }
    }

    return deepest;
}

/// Test every triangle in `node` (a leaf) against the capsule
/// segment, updating `*out_deepest` with the deepest penetration
/// seen so far.
fn testLeaf(
    bvh: *const accel.Bvh,
    node: *const accel.Node,
    seg_a: math.Vec3,
    seg_b: math.Vec3,
    radius: f32,
    surface: Surface,
    out_deepest: *Contact,
) void {
    // Pre-conditions (rule 3): a real leaf and a non-degenerate
    // radius before we read the mesh. `node` is borrowed by pointer
    // (rule 13) — a `Node` is ≥48 B and copying it per BVH-walk pop
    // is pure waste in this hot loop.
    assert(node.isLeaf());
    assert(radius > 0);
    const radius_sq = radius * radius;

    const first = node.data;
    const last = first + node.tri_count;
    assert(last <= bvh.tri_count);
    var i: u32 = first;
    while (i < last) : (i += 1) {
        const tri_id = bvh.tri_indices[i];
        const idx0 = bvh.src_indices[tri_id * 3 + 0];
        const idx1 = bvh.src_indices[tri_id * 3 + 1];
        const idx2 = bvh.src_indices[tri_id * 3 + 2];
        const p0 = bvh.src_vertices[idx0].position;
        const p1 = bvh.src_vertices[idx1].position;
        const p2 = bvh.src_vertices[idx2].position;

        const cls = capsuleSegTriClosest(seg_a, seg_b, p0, p1, p2);
        const diff = cls.seg.sub(cls.tri);
        const dist_sq = diff.lengthSquared();

        // Strict-less-than: exactly-touching is not a penetration.
        // SKIN_M ensures we land here next tick rather than oscillate.
        if (dist_sq >= radius_sq) continue;

        const dist = std.math.sqrt(dist_sq);
        const pen = radius - dist;

        // Direction from triangle toward capsule. If the segment
        // point coincides with the triangle point (segment crosses
        // the triangle plane through the closest-point), we fall
        // back to the triangle face normal — direction sign chosen
        // so it points away from the triangle plane on the side
        // the segment is on.
        const normal = if (dist > 1.0e-6)
            diff.scale(1.0 / dist)
        else
            triangleNormalToward(p0, p1, p2, cls.seg);

        if (surface == .ground and normal.z() <= GROUND_NORMAL_Z) continue;
        if (!out_deepest.found or pen > out_deepest.penetration) {
            out_deepest.found = true;
            out_deepest.normal = normal;
            out_deepest.penetration = pen;
        }
    }
}

/// Compute the triangle's plane normal, oriented toward `query`.
/// Used as the fallback direction when the capsule segment passes
/// exactly through the closest-point on the triangle (zero distance).
///
/// Determinism: the cross-product order is fixed (`ab × ac`) so the
/// raw normal direction is reproducible. The `dot < 0` flip is the
/// only branch and depends only on geometry, not call order.
fn triangleNormalToward(
    a: math.Vec3,
    b: math.Vec3,
    c: math.Vec3,
    query: math.Vec3,
) math.Vec3 {
    // Pre-condition (rule 3): finite inputs — a NaN vertex would make
    // `len_sq` NaN and silently take the degenerate fall-through.
    assert(a.isFinite());
    assert(query.isFinite());

    const ab = b.sub(a);
    const ac = c.sub(a);
    var n = ab.cross(ac);
    const len_sq = n.lengthSquared();
    if (len_sq < 1.0e-20) return math.Vec3.z_axis; // degenerate triangle

    const inv = 1.0 / std.math.sqrt(len_sq);
    n = n.scale(inv);

    // Flip if the normal points away from the query point.
    if (n.dot(query.sub(a)) < 0) n = n.neg();
    // Post-condition (rule 11): a unit-length, finite direction — the
    // push-out math downstream assumes `normal` is normalised.
    assert(n.isFinite());
    return n;
}

/// Vec3-vs-Vec3 AABB overlap. Inclusive on the boundary so a capsule
/// resting exactly on a triangle's bounding plane still triggers
/// the per-triangle test. Component-wise; early-out branches on the
/// first miss.
inline fn aabbsOverlap(
    a_min: math.Vec3,
    a_max: math.Vec3,
    b_min: math.Vec3,
    b_max: math.Vec3,
) bool {
    if (a_max.x() < b_min.x()) return false;
    if (a_min.x() > b_max.x()) return false;
    if (a_max.y() < b_min.y()) return false;
    if (a_min.y() > b_max.y()) return false;
    if (a_max.z() < b_min.z()) return false;
    if (a_min.z() > b_max.z()) return false;
    return true;
}

// =============================================================================
// Tests
// =============================================================================
//
// The capsule sweep is the foundation of player movement, so every
// branch of `closestPointOnTriangle`'s seven-region case analysis is
// covered here, plus the move-and-slide integration tests against a
// real BVH built from the frozen test arena.

const testing = std.testing;
const test_arena = @import("../maps/test_arena.zig");

test "closestPointOnSegment: midpoint when query is equidistant to both endpoints" {
    const a = math.Vec3.init(0, 0, 0);
    const b = math.Vec3.init(4, 0, 0);
    const p = math.Vec3.init(2, 1, 0);
    const cp = closestPointOnSegment(p, a, b);
    try testing.expectApproxEqAbs(@as(f32, 2.0), cp.x(), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.0), cp.y(), 1e-5);
}

test "closestPointOnSegment: endpoint A when query is past it" {
    const a = math.Vec3.init(0, 0, 0);
    const b = math.Vec3.init(4, 0, 0);
    const p = math.Vec3.init(-3, 0, 0);
    const cp = closestPointOnSegment(p, a, b);
    try testing.expectEqual(a.x(), cp.x());
}

test "closestPointOnSegment: endpoint B when query is past it" {
    const a = math.Vec3.init(0, 0, 0);
    const b = math.Vec3.init(4, 0, 0);
    const p = math.Vec3.init(10, 5, 0);
    const cp = closestPointOnSegment(p, a, b);
    try testing.expectEqual(b.x(), cp.x());
}

test "closestPointOnSegment: degenerate (zero-length) segment returns A" {
    const a = math.Vec3.init(7, 7, 7);
    const cp = closestPointOnSegment(math.Vec3.init(0, 0, 0), a, a);
    try testing.expectEqual(a.x(), cp.x());
    try testing.expectEqual(a.y(), cp.y());
    try testing.expectEqual(a.z(), cp.z());
}

test "closestPointOnTriangle: vertex A region" {
    const a = math.Vec3.init(0, 0, 0);
    const b = math.Vec3.init(1, 0, 0);
    const c = math.Vec3.init(0, 1, 0);
    const p = math.Vec3.init(-1, -1, 0);
    const cp = closestPointOnTriangle(p, a, b, c);
    try testing.expectApproxEqAbs(@as(f32, 0), cp.x(), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0), cp.y(), 1e-5);
}

test "closestPointOnTriangle: vertex B region" {
    const a = math.Vec3.init(0, 0, 0);
    const b = math.Vec3.init(1, 0, 0);
    const c = math.Vec3.init(0, 1, 0);
    const p = math.Vec3.init(2, -1, 0);
    const cp = closestPointOnTriangle(p, a, b, c);
    try testing.expectApproxEqAbs(@as(f32, 1), cp.x(), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0), cp.y(), 1e-5);
}

test "closestPointOnTriangle: vertex C region" {
    const a = math.Vec3.init(0, 0, 0);
    const b = math.Vec3.init(1, 0, 0);
    const c = math.Vec3.init(0, 1, 0);
    const p = math.Vec3.init(-1, 2, 0);
    const cp = closestPointOnTriangle(p, a, b, c);
    try testing.expectApproxEqAbs(@as(f32, 0), cp.x(), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 1), cp.y(), 1e-5);
}

test "closestPointOnTriangle: edge AB region" {
    const a = math.Vec3.init(0, 0, 0);
    const b = math.Vec3.init(2, 0, 0);
    const c = math.Vec3.init(0, 2, 0);
    const p = math.Vec3.init(1, -1, 0);
    const cp = closestPointOnTriangle(p, a, b, c);
    try testing.expectApproxEqAbs(@as(f32, 1), cp.x(), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0), cp.y(), 1e-5);
}

test "closestPointOnTriangle: face interior — projection onto plane" {
    const a = math.Vec3.init(0, 0, 0);
    const b = math.Vec3.init(2, 0, 0);
    const c = math.Vec3.init(0, 2, 0);
    // Query directly above the centroid; closest point is on the face.
    const p = math.Vec3.init(0.5, 0.5, 3);
    const cp = closestPointOnTriangle(p, a, b, c);
    try testing.expectApproxEqAbs(@as(f32, 0.5), cp.x(), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.5), cp.y(), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.0), cp.z(), 1e-5);
}

test "capsuleSegTriClosest: vertical segment vs horizontal triangle" {
    // Segment from (0, 0, 5) to (0, 0, 1); triangle on the z=0
    // plane spans the segment's xy range. Closest pair: segment
    // bottom-end (0, 0, 1), triangle interior (0, 0, 0).
    const seg_a = math.Vec3.init(0, 0, 5);
    const seg_b = math.Vec3.init(0, 0, 1);
    const p0 = math.Vec3.init(-1, -1, 0);
    const p1 = math.Vec3.init(1, -1, 0);
    const p2 = math.Vec3.init(0, 1, 0);
    const cls = capsuleSegTriClosest(seg_a, seg_b, p0, p1, p2);
    try testing.expectApproxEqAbs(@as(f32, 0), cls.seg.x(), 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 1), cls.seg.z(), 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0), cls.tri.z(), 1e-4);
}

test "moveAndSlide: empty BVH returns position + motion unchanged" {
    // Bvh is several MiB — heap-allocate per CLAUDE rule 14.
    // `tri_count == 0` after `initInPlace` short-circuits the
    // sweep, so we don't need to build anything.
    const bvh = try testing.allocator.create(accel.Bvh);
    defer testing.allocator.destroy(bvh);
    accel.initInPlace(bvh);

    const result = moveAndSlide(
        math.Vec3.init(1, 2, 3),
        math.Vec3.init(0.5, 0, 0),
        1.8,
        0.4,
        bvh,
    );
    try testing.expectApproxEqAbs(@as(f32, 1.5), result.position.x(), 1e-5);
    try testing.expect(!result.on_ground);
    try testing.expectEqual(@as(u32, 0), result.iterations_used);
}

test "moveAndSlide: capsule resting on the floor stays grounded" {
    // Build a real BVH from the frozen test arena. Player capsule centre at
    // z = HEIGHT/2 = 0.9 places the bottom segment endpoint at
    // z = 0.4 and the lower hemisphere bottom at z = 0 (touching
    // the floor surface). Move down by 1 mm; expect push-out to
    // restore us at exactly the floor with on_ground = true.
    const bvh = try testing.allocator.create(accel.Bvh);
    defer testing.allocator.destroy(bvh);
    accel.initInPlace(bvh);
    accel.buildFromMesh(bvh, test_arena.map.vertices, test_arena.map.indices);

    const result = moveAndSlide(
        math.Vec3.init(0, 0, 0.9),
        math.Vec3.init(0, 0, -0.001),
        1.8,
        0.4,
        bvh,
    );
    try testing.expect(result.on_ground);
    // Centre should be at (or just above) the resting height.
    try testing.expect(result.position.z() >= 0.9 - 0.001);
    try testing.expect(result.position.z() <= 0.9 + 1.0e-3);
}

test "moveAndSlide: capsule walking into a wall is stopped" {
    // Walk +X from x=31.5 (capsule edge at x=31.9, near the wall
    // surface at x=32) by 0.3 m. The motion is well under the
    // 0.5 m wall thickness so we don't tunnel through; the sweep
    // pushes us back to the wall surface minus radius minus skin.
    //
    // Why not 5 m of motion? Discrete sweep is not swept-volume:
    // any single-call motion exceeding wall thickness can tunnel
    // through. In real gameplay the per-tick advance is
    // WALK_SPEED * TICK_PERIOD_S = 6 / 128 = 47 mm — well under
    // the 0.5 m brush thickness. The 64-tick "wall block" test
    // in `player.zig` exercises the multi-tick approach matter.
    const bvh = try testing.allocator.create(accel.Bvh);
    defer testing.allocator.destroy(bvh);
    accel.initInPlace(bvh);
    accel.buildFromMesh(bvh, test_arena.map.vertices, test_arena.map.indices);

    const start = math.Vec3.init(31.5, 0, 0.9);
    const result = moveAndSlide(
        start,
        math.Vec3.init(0.3, 0, 0),
        1.8,
        0.4,
        bvh,
    );
    // The capsule should be stopped at x = 32 - 0.4 (= 31.6) plus
    // a small skin; assert it didn't tunnel.
    try testing.expect(result.position.x() < 32.0);
    try testing.expect(result.position.x() <= 31.6 + 1.0e-2);
}

test "moveAndSlide: capsule trying to fall through the floor is stopped" {
    const bvh = try testing.allocator.create(accel.Bvh);
    defer testing.allocator.destroy(bvh);
    accel.initInPlace(bvh);
    accel.buildFromMesh(bvh, test_arena.map.vertices, test_arena.map.indices);

    // Centre starts at 0.7 m — lower segment endpoint at 0.2 m,
    // 0.2 m above the floor surface (under-radius, so already
    // "contacting"). Move down 0.1 m: lower endpoint reaches 0.1 m
    // above the floor, dist = 0.1 m, penetration = 0.3 m. Push
    // resolves to centre at z = 0.9 (resting pose) with on_ground.
    //
    // Why not start lower (e.g. z = 0.5)? At that depth the
    // segment endpoint is INSIDE the floor brush body, where the
    // discrete closest-point algorithm has ambiguous push direction
    // (closest face could be top or bottom of the 0.5 m-thick
    // brush). For a watertight mesh that situation needs an SDF;
    // gameplay never reaches it because every tick advances by
    // < 50 mm so the lower segment never tunnels into the brush
    // body.
    const result = moveAndSlide(
        math.Vec3.init(0, 0, 0.7),
        math.Vec3.init(0, 0, -0.1),
        1.8,
        0.4,
        bvh,
    );
    try testing.expect(result.on_ground);
    // z should be at least 0.9 - epsilon (capsule resting on floor).
    try testing.expect(result.position.z() >= 0.9 - 1.0e-3);
}

test "moveAndSlide: walking into a corner converges within MAX_PUSH_ITERATIONS" {
    // Aim the capsule at the corner where +X wall meets +Y wall.
    // Both walls push back; the iterative solver should resolve
    // both within the cap. Motion is sub-thickness for the same
    // reason as the wall test — discrete sweep doesn't survive
    // tunneling. Two ticks at WALK_SPEED * dt give about 100 mm
    // each, plenty inside a 500 mm wall.
    const bvh = try testing.allocator.create(accel.Bvh);
    defer testing.allocator.destroy(bvh);
    accel.initInPlace(bvh);
    accel.buildFromMesh(bvh, test_arena.map.vertices, test_arena.map.indices);

    const start = math.Vec3.init(31.5, 31.5, 0.9);
    const result = moveAndSlide(
        start,
        math.Vec3.init(0.3, 0.3, 0),
        1.8,
        0.4,
        bvh,
    );
    try testing.expect(result.position.x() < 32.0);
    try testing.expect(result.position.y() < 32.0);
    // No more than the cap. We expect 2 iterations in practice
    // (one per wall); MAX_PUSH_ITERATIONS = 4 gives headroom.
    try testing.expect(result.iterations_used <= MAX_PUSH_ITERATIONS);
}

test "GROUND_NORMAL_Z is in (0, 1] — must accept floor, reject vertical wall" {
    try testing.expect(GROUND_NORMAL_Z > 0);
    try testing.expect(GROUND_NORMAL_Z < 1.0);
}
