//! Sweep-and-prune broadphase — Pass 4.4 (PLAN.md §7 follow-up).
//!
//! Replaces the N² broadphase in `physics.zig` for the Phase 4 sim
//! budget gate ("4096 entities in < 1 ms"). The N² implementation
//! in `physics.zig` is intentionally kept: it remains the oracle
//! the SAP tests below compare against, and the "obviously
//! correct" reference any future broadphase change can diff
//! against. The bench (`parallel_for_bench.zig`) drives SAP
//! because the algorithmic floor of an upper-triangular AABB
//! comparison cannot fit `4096² / 2 ≈ 8.4 M` tests into 1 ms even
//! across 8 P-cores on Apple Silicon.
//!
//! Algorithm
//! ---------
//! Project every AABB onto the X axis as two `(coord, kind, index)`
//! endpoints, sort the 2N endpoints by `coord` (ties broken so min
//! events precede max events at the same coord — see
//! `lessByCoord`), then sweep:
//!
//!   * `.min` event: AABB-test the entity against every entity in
//!     the *active* set (those whose `.min` has been seen but
//!     whose `.max` has not yet been seen), then add it to the
//!     active set.
//!   * `.max` event: remove the entity from the active set
//!     (swap-with-last; SAP doesn't care about active-list order).
//!
//! Pairs returned: `(i, j)` with `i < j` such that all three AABB
//! axes overlap. Bytes-for-bytes the same contract as
//! `physics.aabb_overlap_count` — the SAP tests pin this.
//!
//! Why min events sort before max events on coord ties
//! ---------------------------------------------------
//! Touching AABBs count as overlap (the existing
//! `physics.aabb_overlap_count` test "touching boundaries count as
//! overlap" pins this). For a pair `(a, b)` with `a.max.x ==
//! b.min.x`, the sweep must put b's `.min` event before a's `.max`
//! event so b sees a in the active set. The encoding makes this
//! free: the kind bit is the high bit of `index_and_kind`, so for
//! tied coords, mins (kind=0) are numerically less than maxes
//! (kind=1) and a lexicographic `(coord, index_and_kind)` compare
//! gives the right order. CLAUDE rule 11 (positive invariant): the
//! comparator is written as "smaller-key-first", not "min-event-
//! before-max-event"; the latter is an *implication* of the
//! former + the encoding.
//!
//! Expected cost on the Phase 4 workload
//! -------------------------------------
//! 4096 entities → 8192 endpoints. `std.mem.sort` is introsort
//! (`O(N log N)`); 8192 elements on randomised input is ~25 µs
//! single-threaded on M-series at ~3.5 GHz. The sweep walks 8192
//! endpoints; the active-set size for a uniformly-distributed
//! sparse cluster (the bench's seed pattern with 0.5 m AABBs in a
//! 64 m arena) is `O(N * AABB_extent / arena_extent) ≈ 32`. So the
//! sweep does ~8192 × 32 = 262 K AABB tests, ~80 µs.
//!
//! Total estimated cost: ~100–150 µs single-threaded vs the 1 ms
//! budget. ~7× headroom even without parallel fan-out, leaving
//! room for whatever else a real sim tick wants to do alongside.
//!
//! Why no parallel sharding
//! ------------------------
//! SAP's sweep is inherently serial — the active-set state at
//! endpoint `i` depends on every endpoint at `j < i`. Splitting
//! the sorted stream across workers cuts pairs at the seam unless
//! per-worker active sets are merged at boundaries; the algorithm
//! exists but doubles the code surface for a 2× win. Single-
//! threaded SAP already beats the budget; CLAUDE rule 7 says
//! don't pay for parallelism we don't need.
//!
//! Why no warm-start across frames
//! -------------------------------
//! v1 has no persistent endpoint state — every tick re-sorts from
//! scratch. A future warm-start would store the previous frame's
//! permutation and insertion-sort against it; on typical FPS
//! workloads (entities move by < 0.1 m/tick, AABBs barely shift)
//! the warm-start case is `O(N)` and beats introsort by ~5×. Not
//! in v1 because v1 doesn't persist endpoint state across calls.
//! The Scratch struct is sized to accommodate a future
//! `prev_permutation` field without re-budgeting.
//!
//! Why X axis, not "axis with widest extent variance"
//! --------------------------------------------------
//! Picking the spreadiest axis minimises the active-set size and
//! is the standard SAP optimisation. For v1's seeded distribution
//! (uniform across all 3 axes in a cube arena), all three axes
//! have identical variance, so X is as good as any. A future map
//! with a wide-but-shallow layout (corridor along X, narrow Y/Z)
//! would benefit from picking dynamically — a one-pass extent
//! computation on the AABBs is ~5 µs; CLAUDE rule 7 says don't
//! pay for it until the bench shows the active-set blowing up.
//!
//! Allocator
//! ---------
//! Zero post-init. `Scratch` is heap-allocated once by the bench;
//! the sweep touches only its pre-sized arrays. CLAUDE rule 2.

const std = @import("std");
const assert = std.debug.assert;

const components = @import("components.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const physics = @import("physics.zig");

// =============================================================================
// Endpoint encoding
// =============================================================================

/// One axis-projected endpoint of one entity's AABB. Packed to
/// 8 bytes — `f32` coord + `u32` kind+index — so the sort touches
/// half the cache footprint of a naive `(f32, u32, bool)` triple.
///
/// Encoding: bit 31 of `index_and_kind` is the kind flag
/// (0 = min endpoint, 1 = max endpoint); bits 0..30 are the entity
/// index. With `MAX_ENTITIES = 4096` the index fits in 12 bits,
/// leaving 19 bits of headroom if a future cap bump is needed.
///
/// CLAUDE rule 15 (explicitly-sized): both fields are pinned at
/// 4 bytes. CLAUDE rule 21 (buffer bleeds): the field count
/// matches the byte budget exactly — no padding to zero.
pub const Endpoint = extern struct {
    coord: f32,
    /// Bit 31: kind (0 = min, 1 = max). Bits 0..30: entity index.
    index_and_kind: u32,
};

comptime {
    // Pin the wire shape — a future field addition would invalidate
    // the `index_and_kind` encoding's "kind bit is high bit of a u32"
    // assumption that `lessByCoord` relies on.
    assert(@sizeOf(Endpoint) == 8);
    assert(@alignOf(Endpoint) == 4);
}

const KIND_BIT: u32 = 1 << 31;
const INDEX_MASK: u32 = ~KIND_BIT;

inline fn encodeMin(index: u32) u32 {
    assert(index <= INDEX_MASK);
    assert(index < limits.MAX_ENTITIES);
    return index;
}

inline fn encodeMax(index: u32) u32 {
    assert(index <= INDEX_MASK);
    assert(index < limits.MAX_ENTITIES);
    return index | KIND_BIT;
}

inline fn endpointIndex(e: Endpoint) u32 {
    return e.index_and_kind & INDEX_MASK;
}

inline fn endpointIsMax(e: Endpoint) bool {
    return (e.index_and_kind & KIND_BIT) != 0;
}

// =============================================================================
// Scratch — pre-allocated working set
// =============================================================================

/// Per-broadphase-call scratch. Sized for `MAX_ENTITIES`. Heap-
/// allocated by the caller (bench owns it today; a future sim
/// integration would put it on `SimState`).
///
/// Total size: 2N × 8 (endpoints) + N × 4 (active set) = 80 KiB
/// for N=4096. Above CLAUDE rule 14's 50 KiB inline-OK threshold,
/// so the in-place init pattern is mandatory.
pub const Scratch = struct {
    /// `2 × count` endpoints, sorted in-place per SAP call.
    endpoints: [2 * limits.MAX_ENTITIES]Endpoint,
    /// Indices of currently-active entities during the sweep.
    /// Capacity is `MAX_ENTITIES` — the active set can never grow
    /// past the entity count (every entity contributes at most
    /// one active-set slot between its min and max events).
    active: [limits.MAX_ENTITIES]u32,

    /// In-place init. Caller must `gpa.create(Scratch)` first —
    /// the struct is too large for the stack (CLAUDE rule 14).
    /// Marked `noinline` to dodge ReleaseSmall stack accumulation.
    pub noinline fn initInPlace(self: *Scratch) void {
        // Field-by-field to dodge ReleaseSmall stack-temp combine
        // (CLAUDE rule 13). The `@memset` is over byte buffers so
        // the call is a memset-libc-call under the hood, not a
        // 80 KiB stack temp.
        @memset(std.mem.asBytes(&self.endpoints), 0);
        @memset(std.mem.asBytes(&self.active), 0);
    }
};

comptime {
    // Pin the size near the ~80 KiB design budget. A future bump
    // to `MAX_ENTITIES` that pushes Scratch over an L1-cache
    // boundary is a code-review event.
    assert(@sizeOf(Scratch) >= 64 * 1024);
    assert(@sizeOf(Scratch) <= 128 * 1024);
}

// =============================================================================
// SAP — count overlapping pairs
// =============================================================================

/// Count overlapping `(i, j)` pairs with `j > i` in
/// `bounds[0..count]` using sweep-and-prune on the X axis.
/// Contract: same return value as `physics.aabb_overlap_count`
/// for every input (pinned by the oracle tests below).
///
/// Hot loop — primitive args, no `self` (CLAUDE rule 20).
/// `scratch` is a pre-allocated working set; the function never
/// touches the allocator (CLAUDE rule 2).
pub fn aabb_overlap_count_sap(
    scratch: *Scratch,
    bounds: [*]const components.BoxBounds,
    count: u32,
) u32 {
    assert(count <= limits.MAX_ENTITIES);
    // Positive invariant on the scratch sizing (CLAUDE rule 11).
    // Split from the cap check (CLAUDE rule 3).
    assert(scratch.endpoints.len >= 2 * count);

    // Trivial cases. The sort + sweep below also handle these,
    // but the early-out keeps the all-empty case at zero cost.
    if (count < 2) return 0;

    packEndpoints(&scratch.endpoints, bounds, count);

    const endpoint_count = 2 * count;
    const endpoints_slice = scratch.endpoints[0..endpoint_count];
    std.mem.sort(Endpoint, endpoints_slice, {}, lessByCoord);

    return sweepActivePairs(
        endpoints_slice,
        &scratch.active,
        bounds,
        count,
    );
}

/// Walk `bounds[0..count]` and pack two endpoints per entity into
/// `dst`. Always emits `2 × count` endpoints — the slice must
/// have at least that capacity (asserted by the caller).
///
/// Extracted from `aabb_overlap_count_sap` for CLAUDE rule 20
/// (primitive args, no `self`) and to keep the parent under the
/// 70-line cap.
fn packEndpoints(
    dst: *[2 * limits.MAX_ENTITIES]Endpoint,
    bounds: [*]const components.BoxBounds,
    count: u32,
) void {
    assert(count > 0);
    assert(count <= limits.MAX_ENTITIES);

    var i: u32 = 0;
    while (i < count) : (i += 1) {
        // The compiler folds `bounds[i].min.x()` into a single f32
        // load on M-series (no @Vector lane extract because Vec3.x
        // already coerces through `[4]f32`).
        dst[2 * i] = .{
            .coord = bounds[i].min.x(),
            .index_and_kind = encodeMin(i),
        };
        dst[2 * i + 1] = .{
            .coord = bounds[i].max.x(),
            .index_and_kind = encodeMax(i),
        };
    }
}

/// Sweep the sorted endpoints, maintain the active set, count
/// pairs. Same primitive-args shape as `packEndpoints`.
///
/// The Y/Z compare inside the inner loop is what saves the
/// algorithm: by the time we reach a `.min` event for entity `i`,
/// the X axis is *already* known to overlap with every entity
/// currently in the active set (their `.min` came first and
/// their `.max` hasn't fired yet → their X interval straddles
/// `i.min.x`). So the AABB test only has 4 compares (Y and Z)
/// instead of 6. CLAUDE rule 7.
fn sweepActivePairs(
    endpoints: []const Endpoint,
    active: *[limits.MAX_ENTITIES]u32,
    bounds: [*]const components.BoxBounds,
    count: u32,
) u32 {
    assert(endpoints.len == 2 * count);
    assert(count >= 2);

    var pairs: u32 = 0;
    var active_count: u32 = 0;
    var e: u32 = 0;
    while (e < endpoints.len) : (e += 1) {
        const ep = endpoints[e];
        const idx = endpointIndex(ep);
        if (endpointIsMax(ep)) {
            removeFromActive(active, &active_count, idx);
        } else {
            const ai = bounds[idx];
            var a: u32 = 0;
            while (a < active_count) : (a += 1) {
                if (aabbsOverlapYZ(ai, bounds[active[a]])) pairs += 1;
            }
            active[active_count] = idx;
            active_count += 1;
            assert(active_count <= count);
        }
    }

    // At the end of the sweep every `.min` must have been paired
    // with a `.max` — the encoding guarantees one of each per
    // entity. CLAUDE rule 11 (positive invariant).
    assert(active_count == 0);
    return pairs;
}

/// Linear-scan swap-remove. The active set is unordered (SAP
/// doesn't care about active-list ordering), so swap-with-last
/// is O(1) on the swap itself; the scan is O(active_count) and
/// is what dominates on dense workloads.
inline fn removeFromActive(
    active: *[limits.MAX_ENTITIES]u32,
    active_count: *u32,
    index: u32,
) void {
    assert(active_count.* > 0);
    assert(active_count.* <= limits.MAX_ENTITIES);

    var a: u32 = 0;
    while (a < active_count.*) : (a += 1) {
        if (active[a] == index) {
            active[a] = active[active_count.* - 1];
            active_count.* -= 1;
            return;
        }
    }
    // Every `.max` event must find its `.min` in the active set —
    // the encoding pairs them 1:1 and the sort preserves that.
    unreachable;
}

/// Sort key: primarily by coord, ties broken so min events
/// precede max events at the same coord. The kind bit is the
/// high bit of `index_and_kind`, so a plain `<` on the u32
/// orders mins (bit 31 = 0) before maxes (bit 31 = 1).
///
/// NOT `inline` because `std.mem.sort` takes a `fn` with default
/// callconv; an `inline` callconv on the comparator fails to
/// coerce (Zig 0.16). The compiler still inlines it at the sort
/// site through comptime instantiation of `std.sort.block`.
fn lessByCoord(_: void, a: Endpoint, b: Endpoint) bool {
    if (a.coord != b.coord) return a.coord < b.coord;
    return a.index_and_kind < b.index_and_kind;
}

/// 2D AABB overlap on Y and Z. X is implicit via active-set
/// membership. Symmetric to `physics.aabbsOverlap` minus the X
/// compare — CLAUDE rule 7's saving.
inline fn aabbsOverlapYZ(a: components.BoxBounds, b: components.BoxBounds) bool {
    if (a.max.y() < b.min.y()) return false;
    if (a.min.y() > b.max.y()) return false;
    if (a.max.z() < b.min.z()) return false;
    if (a.min.z() > b.max.z()) return false;
    return true;
}

// =============================================================================
// Tests
// =============================================================================
//
// SAP must match the N² oracle (`physics.aabb_overlap_count`) on
// every input. We pin the contract on edge cases (touching,
// disjoint, dense cluster, single entity, empty) and then fuzz
// against a randomised population to catch any subtle regressions
// in sort-tie handling or active-set bookkeeping.

const testing = std.testing;
const rng_mod = @import("../core/rng.zig");

test "SAP: zero entities returns 0" {
    var scratch: Scratch = undefined;
    scratch.initInPlace();
    const bounds = [_]components.BoxBounds{};
    try testing.expectEqual(@as(u32, 0), aabb_overlap_count_sap(&scratch, &bounds, 0));
}

test "SAP: one entity returns 0" {
    var scratch: Scratch = undefined;
    scratch.initInPlace();
    const bounds = [_]components.BoxBounds{
        .{ .min = math.Vec3.init(0, 0, 0), .max = math.Vec3.init(1, 1, 1) },
    };
    try testing.expectEqual(@as(u32, 0), aabb_overlap_count_sap(&scratch, &bounds, 1));
}

test "SAP: two overlapping boxes report 1 pair" {
    var scratch: Scratch = undefined;
    scratch.initInPlace();
    const bounds = [_]components.BoxBounds{
        .{ .min = math.Vec3.init(0, 0, 0), .max = math.Vec3.init(2, 2, 2) },
        .{ .min = math.Vec3.init(1, 1, 1), .max = math.Vec3.init(3, 3, 3) },
    };
    try testing.expectEqual(@as(u32, 1), aabb_overlap_count_sap(&scratch, &bounds, 2));
}

test "SAP: two disjoint boxes report 0 pairs" {
    var scratch: Scratch = undefined;
    scratch.initInPlace();
    const bounds = [_]components.BoxBounds{
        .{ .min = math.Vec3.init(0, 0, 0), .max = math.Vec3.init(1, 1, 1) },
        .{ .min = math.Vec3.init(2, 2, 2), .max = math.Vec3.init(3, 3, 3) },
    };
    try testing.expectEqual(@as(u32, 0), aabb_overlap_count_sap(&scratch, &bounds, 2));
}

test "SAP: X-disjoint, Y/Z-overlapping boxes report 0 pairs" {
    // Catches an "X compare was elided" bug: the sweep order means
    // entity 1 never enters the active set while entity 0 is active,
    // so the YZ test is never run. If the sort or active-set
    // bookkeeping were wrong, we'd get a 1 here.
    var scratch: Scratch = undefined;
    scratch.initInPlace();
    const bounds = [_]components.BoxBounds{
        .{ .min = math.Vec3.init(0, 0, 0), .max = math.Vec3.init(1, 10, 10) },
        .{ .min = math.Vec3.init(2, 0, 0), .max = math.Vec3.init(3, 10, 10) },
    };
    try testing.expectEqual(@as(u32, 0), aabb_overlap_count_sap(&scratch, &bounds, 2));
}

test "SAP: touching boundaries count as overlap (X-axis tie)" {
    // The kind-bit-in-high-bit encoding makes mins sort before
    // maxes at tied coords, so entity 1's `.min` event fires
    // *before* entity 0's `.max` event — entity 0 is still active
    // and the YZ test runs. CLAUDE rule 21: pin this load-bearing
    // edge case.
    var scratch: Scratch = undefined;
    scratch.initInPlace();
    const bounds = [_]components.BoxBounds{
        .{ .min = math.Vec3.init(0, 0, 0), .max = math.Vec3.init(1, 1, 1) },
        .{ .min = math.Vec3.init(1, 0, 0), .max = math.Vec3.init(2, 1, 1) },
    };
    try testing.expectEqual(@as(u32, 1), aabb_overlap_count_sap(&scratch, &bounds, 2));
}

test "SAP: touching boundaries — three boxes in a row" {
    // a.max.x == b.min.x and b.max.x == c.min.x. All three pairs
    // touch on X; their Y/Z are coincident. Expected: 2 pairs
    // (a-b and b-c; a-c are X-disjoint and never co-active).
    var scratch: Scratch = undefined;
    scratch.initInPlace();
    const bounds = [_]components.BoxBounds{
        .{ .min = math.Vec3.init(0, 0, 0), .max = math.Vec3.init(1, 1, 1) },
        .{ .min = math.Vec3.init(1, 0, 0), .max = math.Vec3.init(2, 1, 1) },
        .{ .min = math.Vec3.init(2, 0, 0), .max = math.Vec3.init(3, 1, 1) },
    };
    try testing.expectEqual(@as(u32, 2), aabb_overlap_count_sap(&scratch, &bounds, 3));
}

test "SAP: dense cluster of N=8 produces N*(N-1)/2 pairs" {
    // Mirror of `physics.aabb_overlap_count`'s dense-cluster test.
    var scratch: Scratch = undefined;
    scratch.initInPlace();
    var bounds: [8]components.BoxBounds = undefined;
    var i: u32 = 0;
    while (i < 8) : (i += 1) {
        const f: f32 = @floatFromInt(i + 1);
        bounds[i] = .{
            .min = math.Vec3.init(-f, -f, -f),
            .max = math.Vec3.init(f, f, f),
        };
    }
    try testing.expectEqual(@as(u32, 28), aabb_overlap_count_sap(&scratch, &bounds, 8));
}

test "SAP: oracle parity on randomised dense workload (N=64)" {
    // The active-set size on a dense cluster approaches N, so this
    // exercises the inner loop's removal scan and the sort's
    // tie-break behaviour under heavy contention.
    const gpa = testing.allocator;
    const scratch = try gpa.create(Scratch);
    defer gpa.destroy(scratch);
    scratch.initInPlace();

    var r: rng_mod.Rng = undefined;
    rng_mod.initInPlace(&r, 0xDEADBEEF_CAFE);
    const n: u32 = 64;
    var bounds: [64]components.BoxBounds = undefined;
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const cx = rng_mod.next_range_f32(&r, -4.0, 4.0);
        const cy = rng_mod.next_range_f32(&r, -4.0, 4.0);
        const cz = rng_mod.next_range_f32(&r, -4.0, 4.0);
        const hx = rng_mod.next_range_f32(&r, 0.5, 2.0);
        const hy = rng_mod.next_range_f32(&r, 0.5, 2.0);
        const hz = rng_mod.next_range_f32(&r, 0.5, 2.0);
        bounds[i] = .{
            .min = math.Vec3.init(cx - hx, cy - hy, cz - hz),
            .max = math.Vec3.init(cx + hx, cy + hy, cz + hz),
        };
    }

    const oracle = physics.aabb_overlap_count(&bounds, n);
    const sap = aabb_overlap_count_sap(scratch, &bounds, n);
    try testing.expectEqual(oracle, sap);
}

test "SAP: oracle parity on randomised sparse workload (N=512)" {
    // Sparse arena — active set size stays ~sqrt(N), exercises
    // the typical-FPS-scene shape the bench seeds with. Three
    // seeds so a single unlucky distribution can't hide a bug.
    const gpa = testing.allocator;
    const scratch = try gpa.create(Scratch);
    defer gpa.destroy(scratch);
    scratch.initInPlace();

    const seeds = [_]u64{ 0xA11_C0DE, 0xBADF00D_1, 0x1337_5EED };
    for (seeds) |seed| {
        var r: rng_mod.Rng = undefined;
        rng_mod.initInPlace(&r, seed);
        const n: u32 = 512;
        var bounds: [512]components.BoxBounds = undefined;
        const arena_half: f32 = 32.0;
        const entity_half: f32 = 0.5;
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            const cx = rng_mod.next_range_f32(&r, -arena_half, arena_half);
            const cy = rng_mod.next_range_f32(&r, -arena_half, arena_half);
            const cz = rng_mod.next_range_f32(&r, -arena_half, arena_half);
            bounds[i] = .{
                .min = math.Vec3.init(cx - entity_half, cy - entity_half, cz - entity_half),
                .max = math.Vec3.init(cx + entity_half, cy + entity_half, cz + entity_half),
            };
        }
        const oracle = physics.aabb_overlap_count(&bounds, n);
        const sap = aabb_overlap_count_sap(scratch, &bounds, n);
        try testing.expectEqual(oracle, sap);
    }
}

test "SAP: oracle parity on all-disjoint workload (column of boxes)" {
    // Active set never has more than one entity — exercises the
    // remove-from-active path on every iteration.
    const gpa = testing.allocator;
    const scratch = try gpa.create(Scratch);
    defer gpa.destroy(scratch);
    scratch.initInPlace();

    const n: u32 = 128;
    var bounds: [128]components.BoxBounds = undefined;
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const f: f32 = @floatFromInt(i);
        bounds[i] = .{
            .min = math.Vec3.init(f * 2.0, 0, 0),
            .max = math.Vec3.init(f * 2.0 + 1.0, 1, 1),
        };
    }
    const oracle = physics.aabb_overlap_count(&bounds, n);
    const sap = aabb_overlap_count_sap(scratch, &bounds, n);
    try testing.expectEqual(@as(u32, 0), oracle);
    try testing.expectEqual(oracle, sap);
}

test "SAP: oracle parity on all-overlapping workload (concentric)" {
    // Active set grows monotonically to N before any max events
    // fire — exercises the active-list append + the eventual
    // remove-from-front path.
    const gpa = testing.allocator;
    const scratch = try gpa.create(Scratch);
    defer gpa.destroy(scratch);
    scratch.initInPlace();

    const n: u32 = 100;
    var bounds: [100]components.BoxBounds = undefined;
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const f: f32 = @floatFromInt(i + 1);
        bounds[i] = .{
            .min = math.Vec3.init(-f, -f, -f),
            .max = math.Vec3.init(f, f, f),
        };
    }
    const oracle = physics.aabb_overlap_count(&bounds, n);
    const sap = aabb_overlap_count_sap(scratch, &bounds, n);
    // Expected: C(100, 2) = 4950 pairs.
    try testing.expectEqual(@as(u32, 4950), oracle);
    try testing.expectEqual(oracle, sap);
}

test "Endpoint encoding: kind bit round-trips, index round-trips" {
    // Pin the encoding invariant. CLAUDE rule 16: a future
    // tweak to `INDEX_MASK` or `KIND_BIT` would break the
    // sort tie-break logic silently without this test.
    const min0 = Endpoint{ .coord = 0.0, .index_and_kind = encodeMin(0) };
    const max0 = Endpoint{ .coord = 0.0, .index_and_kind = encodeMax(0) };
    const min4095 = Endpoint{ .coord = 0.0, .index_and_kind = encodeMin(4095) };
    const max4095 = Endpoint{ .coord = 0.0, .index_and_kind = encodeMax(4095) };

    try testing.expect(!endpointIsMax(min0));
    try testing.expect(endpointIsMax(max0));
    try testing.expect(!endpointIsMax(min4095));
    try testing.expect(endpointIsMax(max4095));
    try testing.expectEqual(@as(u32, 0), endpointIndex(min0));
    try testing.expectEqual(@as(u32, 0), endpointIndex(max0));
    try testing.expectEqual(@as(u32, 4095), endpointIndex(min4095));
    try testing.expectEqual(@as(u32, 4095), endpointIndex(max4095));

    // Tie-break invariant: at equal coord, mins sort before maxes
    // for the same index. The encoding makes this a plain u32 compare.
    try testing.expect(lessByCoord({}, min0, max0));
    try testing.expect(lessByCoord({}, min4095, max4095));
    // And mins sort by entity index (deterministic within a coord
    // tie at the same kind).
    try testing.expect(lessByCoord({}, min0, min4095));
}
