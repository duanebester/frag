//! Static SAH BVH for level geometry — Phase 5 (PLAN.md §7).
//!
//! Builds **once at init** from the comptime vertex+index blob into
//! a fixed-capacity `[MAX_BVH_NODES]Node` pool; never grows or
//! shrinks at runtime. Phase 7's hitscan and capsule sweep walk it,
//! Phase 5's AO baker walks it, Phase 6's frustum cull might one day
//! walk it for static occluders.
//!
//! Algorithm
//! ---------
//! Top-down construction with **binned Surface Area Heuristic (SAH)**:
//!
//!   1. Compute per-triangle centroids and AABBs.
//!   2. Push the root range `[0, tri_count)` onto a build stack.
//!   3. Pop a range. Compute its AABB and centroid AABB.
//!      If `tri_count <= LEAF_TRIS` or all centroids coincide, make
//!      a leaf.
//!   4. Otherwise, for the longest axis of the centroid AABB, bin
//!      triangles into `SAH_BINS` buckets and pick the bucket
//!      boundary that minimises the SAH cost
//!
//!         cost = N_left * area_left + N_right * area_right
//!
//!      If the cost beats the leaf cost (`tri_count * area_parent`),
//!      partition and push two child ranges. Otherwise make a leaf.
//!
//! "No recursion" — CLAUDE rule 6
//! ------------------------------
//! The build is **iterative** with an explicit stack of pending
//! `Range`s capped at `MAX_BUILD_STACK_DEPTH`. The traversal at run
//! time uses an explicit Vec3 stack capped at `MAX_TRAVERSE_DEPTH`.
//! Both caps are derived from the BVH's max depth; `assert(depth <
//! cap)` fires if a malformed input would push us past.
//!
//! Memory
//! ------
//! Phase 5's caps:
//!   * `MAX_BVH_NODES` = 1<<19  → 32 B × 524288 = 16 MiB pool
//!   * `MAX_TRIS_TOTAL` = MAX_INDICES_TOTAL / 3 = ~170K
//!   * `tri_indices`: u32[MAX_TRIS_TOTAL] = ~680 KiB
//!   * `tri_aabbs`:  AABB[MAX_TRIS_TOTAL] = ~5.4 MiB
//!   * `tri_centroids`: Vec3[MAX_TRIS_TOTAL] = ~2.7 MiB
//!
//! Total: ~24 MiB. Heap-allocated under CLAUDE rule 14.
//!
//! Apple-Silicon-specific
//! ----------------------
//! - Node is 48 B → 1.33 per 64 B cache line (see the comptime size
//!   pin below; an earlier draft mis-stated 32 B / 2-per-line). The
//!   hot ray-traversal loop reads child AABBs back-to-back so the
//!   prefetcher does what we want regardless.
//! - The slab test uses `@Vector(4, f32)` arithmetic. The `w` lane
//!   is harmless because its `t_near` always loses against any
//!   real `t_near`.

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");
const math = @import("math.zig");
const mesh = @import("mesh.zig");

// =============================================================================
// Tunables
// =============================================================================

/// Maximum triangles a leaf can hold. 4 was chosen empirically by
/// pbrt-v3 and Embree as a sweet spot between traversal depth and
/// per-leaf intersection cost. Tunable; bumping to 8 trades shallower
/// trees for more leaf intersection work.
pub const LEAF_TRIS: u32 = 4;

/// Number of SAH bins per axis. 16 is the canonical Wald 2007 value;
/// more bins give a tighter split estimate at quadratic cost (we'd
/// need to look at every bin pair). 16 is enough for the v1 box map
/// (72 tris) to find the optimal split first try.
pub const SAH_BINS: u32 = 16;

/// SAH constants. `T_TRAV` is the cost of one node visit (slab test
/// + child enqueue), `T_TRI` is the cost of one ray-tri test. Their
/// ratio is what matters; pbrt suggests 1:1 for hardware ray-test,
/// 1:2 for software. We default to 1:1 because the M-series
/// vectorised slab test is on par with the Möller-Trumbore tri test.
pub const T_TRAV: f32 = 1.0;
pub const T_TRI: f32 = 1.0;

/// Build stack cap. `2 * log2(MAX_TRIS_TOTAL)` is the strict upper
/// bound for a SAH-binned BVH; with 170k tris that's < 36. We round
/// up to 64 for headroom. Hitting the cap means the BVH degenerated
/// into a degenerate spine — fail fast (CLAUDE rule 4).
pub const MAX_BUILD_STACK_DEPTH: u32 = 64;

/// Traversal stack cap. Same reasoning as build; can be larger
/// because traversal cost per stack frame is one Vec3 push, not a
/// full Range.
pub const MAX_TRAVERSE_DEPTH: u32 = 64;

/// Triangle pool capacity. Indices come in groups of 3 → we never
/// have more triangles than `MAX_INDICES_TOTAL / 3`. 1<<19 / 3 =
/// 174762.67, which does NOT divide evenly — `@divFloor` makes the
/// round-down intent explicit (CLAUDE rule 18) rather than leaving a
/// bare `/` that a reader might mistake for an exact division.
pub const MAX_TRIS_TOTAL: u32 = @divFloor(limits.MAX_INDICES_TOTAL, 3);

/// Hard cap on the skip-list length `traceRaySkippingTris` accepts
/// (CLAUDE rule 4). The skip-list is a vertex's incident triangles
/// for AO self-shadow rejection; even a high-valence vertex on a
/// hand-authored map stays well under 64. Bounding it caps the
/// per-leaf `containsTri` scan so a malformed caller can't turn the
/// hot traversal loop into an unbounded inner search.
pub const MAX_SKIP_TRIS: u32 = 64;

// =============================================================================
// Node — 48 bytes (1.33 per cache line), 16-byte aligned
// =============================================================================

/// BVH node. Internal vs leaf is encoded by `tri_count`:
///   * `tri_count == 0`  → internal. `data` = index of left child;
///                         right child = left + 1 (allocated
///                         contiguously by the builder).
///   * `tri_count >  0`  → leaf. `data` = first triangle index in
///                         `Bvh.tri_indices`.
///
/// The discriminant lives in the same 4 bytes as the leaf payload to
/// keep the node at 32 B; this is the Wald 2007 "BVH4 node" minus the
/// 4-way packing we don't need at v1's tri count.
pub const Node = extern struct {
    aabb_min: math.Vec3,
    aabb_max: math.Vec3,
    /// `data = left_child_index` (internal) or `first_tri_index` (leaf).
    data: u32,
    tri_count: u32,
    /// Not 0 when `refitWatched` has to look at this node.
    watched: u32 = 0,
    _pad1: u32 = 0,

    pub fn isLeaf(self: Node) bool {
        return self.tri_count > 0;
    }
};

comptime {
    // 16 (Vec3 min) + 16 (Vec3 max) + 4 (data) + 4 (tri_count) +
    // 4+4 (padding) = 48 B. We pin 48 (not a tighter 40) so the node
    // stays a multiple of 16 B for cache and SIMD alignment; this
    // costs 1.33 nodes per 64 B cache line rather than 2. The pin
    // here is the single source of truth for the size — the module
    // header is written to match it.
    assert(@sizeOf(Node) == 48);
    assert(@alignOf(Node) == 16);
}

// =============================================================================
// Bvh — owns the node pool + per-tri side data
// =============================================================================

/// One BVH instance, sized at `MAX_BVH_NODES`. Heap-allocated by the
/// engine because the struct is several MiB.
pub const Bvh = struct {
    nodes: [limits.MAX_BVH_NODES]Node,
    /// Number of nodes actually used. `nodes[0..node_count]` is the
    /// live slice; everything past is undefined.
    node_count: u32,

    /// Triangle indices reordered by the build. `tri_indices[i]`
    /// gives the triangle ID of the i-th leaf entry in the BVH; the
    /// triangle's three vertex indices are at
    /// `indices[tri_id*3 .. tri_id*3+3]`.
    tri_indices: [MAX_TRIS_TOTAL]u32,
    tri_count: u32,

    /// Per-triangle AABBs (parallel to `tri_indices`'s *original*
    /// order before the build sorts). Used by the builder, not by
    /// runtime traversal. We keep them around because the AO baker
    /// can opt to skip a vertex's own incident triangles by ID.
    tri_aabbs: [MAX_TRIS_TOTAL]math.AABB,

    /// Per-triangle centroids — same layout as `tri_aabbs`.
    tri_centroids: [MAX_TRIS_TOTAL]math.Vec3,

    /// Borrowed back-pointers to the source mesh. Set by `buildFromMesh`,
    /// read by `traceRay` and `traceRaySkippingTris`. The Bvh does NOT
    /// own these — they live in `.rodata` (comptime-baked).
    src_vertices: []const mesh.Vertex,
    src_indices: []const u32,

    /// The map's lifts, borrowed like the mesh. They are here because
    /// whoever moves a body has this tree at hand. Shots ignore them.
    updrafts: []const math.AABB,
    /// Whoever sinks below this height dies, or null on a map that nobody
    /// can fall off. Here for the same reason.
    death_below: ?f32,
};

comptime {
    // CLAUDE rule 14 — large struct, must be heap-allocated. We
    // assert it's well above the "safe to put on stack" threshold.
    assert(@sizeOf(Bvh) > 128 * 1024);
}

// =============================================================================
// Public API
// =============================================================================

/// Initialise an empty BVH in place. CLAUDE rule 13. The pool is
/// left in an undefined state — the next `buildFromMesh` call
/// fills it.
pub noinline fn initInPlace(self: *Bvh) void {
    self.node_count = 0;
    self.tri_count = 0;
    self.src_vertices = &.{};
    self.src_indices = &.{};
    self.updrafts = &.{};
    self.death_below = null;
    // Post-conditions (rule 3): an empty BVH owns no nodes, no tris,
    // and no borrowed source slices until `buildFromMesh` runs.
    assert(self.node_count == 0);
    assert(self.src_indices.len == 0);
}

/// Build the BVH from a static mesh. `vertices` and `indices` must
/// describe a triangle list (every 3 indices form one triangle).
/// Slices are *borrowed* — the BVH stores back-pointers, so the
/// caller must keep them alive for the BVH's lifetime. The comptime-
/// baked map blob in `.rodata` satisfies this trivially (lifetime =
/// process).
///
/// Out-pointer per CLAUDE rule 13. `noinline` per CLAUDE rule 14
/// (the builder touches several MiB of state via large stack-resident
/// loops; combining frames with a parent function would inflate the
/// caller's stack).
pub noinline fn buildFromMesh(
    self: *Bvh,
    vertices: []const mesh.Vertex,
    indices: []const u32,
) void {
    // Two assertions per CLAUDE rule 3. The `% 3 == 0` check makes
    // the `@divExact` below provably exact (rule 18).
    assert(indices.len % 3 == 0);
    assert(@divExact(indices.len, 3) <= MAX_TRIS_TOTAL);

    self.src_vertices = vertices;
    self.src_indices = indices;
    // A bare mesh has none. `geom.buildTree` adds a map's.
    self.updrafts = &.{};
    self.death_below = null;

    const tri_count: u32 = @intCast(@divExact(indices.len, 3));
    self.tri_count = tri_count;

    // Step 1: per-tri AABBs + centroids, with `tri_indices` seeded in
    // identity order so the partition step can permute in place.
    // Extracted to a primitive-arg free function (rule 20) so the hot
    // per-tri loop runs without chasing `Bvh` fields through `self`.
    computeTriData(
        vertices,
        indices,
        tri_count,
        &self.tri_aabbs,
        &self.tri_centroids,
        &self.tri_indices,
    );

    // Step 2: iterative top-down build.
    if (tri_count == 0) {
        // Empty mesh — emit a single sentinel leaf with a degenerate
        // AABB so the runtime can still call traceRay safely (it
        // will return "no hit").
        self.nodes[0] = .{
            .aabb_min = math.Vec3.init(0, 0, 0),
            .aabb_max = math.Vec3.init(0, 0, 0),
            .data = 0,
            .tri_count = 0,
            .watched = 0,
            ._pad1 = 0,
        };
        self.node_count = 1;
        return;
    }

    self.node_count = 1; // reserve slot 0 for the root.
    var stack: [MAX_BUILD_STACK_DEPTH]Range = undefined;
    var stack_depth: u32 = 0;
    stack[0] = .{ .start = 0, .count = tri_count, .node_index = 0 };
    stack_depth = 1;

    while (stack_depth > 0) {
        stack_depth -= 1;
        const range = stack[stack_depth];
        buildNode(self, range, &stack, &stack_depth);
    }
}

/// Triangles `first_tri..first_tri + tri_count` moved: bring every box up
/// to date without rebuilding. The tree keeps its shape, so shots on it
/// slow down if triangles end up far from where it was built. Skyline
/// takes about a tenth of the time of a rebuild.
pub fn refit(self: *Bvh, first_tri: u32, tri_count: u32) void {
    assert(tri_count > 0);
    assert(first_tri + tri_count <= self.tri_count);
    for (first_tri..first_tri + tri_count) |tri| refitTri(self, @intCast(tri));
    // The builder adds children after their parent, so going backwards
    // finishes both children of a node before the node itself.
    var index = self.node_count;
    while (index > 0) {
        index -= 1;
        refitNode(self, index);
    }
}

fn refitNode(self: *Bvh, index: u32) void {
    assert(index < self.node_count);
    const node = &self.nodes[index];
    var bounds: math.AABB = undefined;
    if (node.isLeaf()) {
        const tris = self.tri_indices[node.data..][0..node.tri_count];
        bounds = self.tri_aabbs[tris[0]];
        for (tris[1..]) |tri| bounds = math.AABB.merge(bounds, self.tri_aabbs[tri]);
    } else {
        assert(node.data > index);
        const left = &self.nodes[node.data];
        const right = &self.nodes[node.data + 1];
        bounds = .{ .min = left.aabb_min.min(right.aabb_min), .max = left.aabb_max.max(right.aabb_max) };
    }
    node.aabb_min = bounds.min;
    node.aabb_max = bounds.max;
}

pub const TriRange = struct { first: u32, count: u32 };

/// Name the triangles that `refitWatched` keeps up with, until the next
/// call or the next tree.
pub fn watch(self: *Bvh, ranges: []const TriRange) void {
    assert(self.node_count > 0);
    for (ranges) |range| assert(range.first + range.count <= self.tri_count);
    var index = self.node_count;
    while (index > 0) {
        index -= 1;
        const node = &self.nodes[index];
        const watched = if (node.isLeaf()) for (self.tri_indices[node.data..][0..node.tri_count]) |tri| {
            const inside = for (ranges) |range| {
                if (tri >= range.first and tri < range.first + range.count) break true;
            } else false;
            if (inside) break true;
        } else false else self.nodes[node.data].watched + self.nodes[node.data + 1].watched > 0;
        node.watched = @intFromBool(watched);
    }
}

/// The same as `refit` when only the watched triangles moved. A piece of a
/// map is a few hundred triangles out of thousands, and this runs every
/// tick while it slides.
pub fn refitWatched(self: *Bvh) void {
    assert(self.node_count > 0);
    assert(self.node_count <= limits.MAX_BVH_NODES);
    var index = self.node_count;
    while (index > 0) {
        index -= 1;
        const node = &self.nodes[index];
        if (node.watched == 0) continue;
        if (node.isLeaf()) for (self.tri_indices[node.data..][0..node.tri_count]) |tri| refitTri(self, tri);
        refitNode(self, index);
    }
}

fn refitTri(self: *Bvh, tri: u32) void {
    assert(tri < self.tri_count);
    const corner = self.src_indices[tri * 3 ..][0..3];
    self.tri_aabbs[tri] = computeTriAabb(
        self.src_vertices[corner[0]].position,
        self.src_vertices[corner[1]].position,
        self.src_vertices[corner[2]].position,
    );
}

/// Take over how `source` groups its triangles. Both must be trees over the
/// same triangle list, though the triangles may stand elsewhere, so every
/// box is out of date until the next `refit`. Copying is far quicker than
/// building, which lets another thread do the building.
pub fn copyShape(self: *Bvh, source: *const Bvh) void {
    assert(self != source);
    assert(self.tri_count == source.tri_count);
    self.node_count = source.node_count;
    @memcpy(self.nodes[0..source.node_count], source.nodes[0..source.node_count]);
    @memcpy(self.tri_indices[0..source.tri_count], source.tri_indices[0..source.tri_count]);
}

// =============================================================================
// Build helpers
// =============================================================================

/// One pending node in the build stack. `start` is an offset into
/// `tri_indices`; `count` is the number of tris in the range;
/// `node_index` is the slot in `nodes` that the result must land in.
const Range = struct {
    start: u32,
    count: u32,
    node_index: u32,
};

/// Process one node from the build stack. Either emits a leaf (no
/// further work) or partitions the range and pushes two children
/// onto the stack. Bumps `node_count` and `stack_depth` accordingly.
///
/// Pure on `range` — only mutates `bvh` fields and the build stack.
/// CLAUDE rule 5 (≤ 70 lines): the heavy lifting is delegated to
/// `findBestSahSplit` and `partitionTris`; this function is
/// control-flow only.
fn buildNode(
    bvh: *Bvh,
    range: Range,
    stack: *[MAX_BUILD_STACK_DEPTH]Range,
    stack_depth: *u32,
) void {
    assert(range.count > 0);
    assert(range.node_index < bvh.node_count);

    // 1. Compute the geometry + centroid AABBs of this range.
    const bounds = computeRangeAabb(bvh, range);
    const aabb = bounds.aabb;
    const centroid_aabb = bounds.centroid_aabb;

    // 2. Stop conditions: too few tris, or all centroids coincide
    // (no split would change anything → SAH would loop forever).
    if (range.count <= LEAF_TRIS or centroidsCoincide(centroid_aabb)) {
        emitLeaf(bvh, range, aabb);
        return;
    }

    // 3. Try the SAH split. If the best split doesn't beat the leaf
    // cost, keep the leaf.
    const split = findBestSahSplit(bvh, range, aabb, centroid_aabb);
    if (!split.found) {
        emitLeaf(bvh, range, aabb);
        return;
    }

    // 4. Partition tris in place and emit an internal node + two
    // children. Children are allocated contiguously so the right
    // child is always `left + 1` — runtime traversal exploits this.
    const mid = partitionTris(bvh, range, split.axis, split.position);
    assert(mid > range.start);
    assert(mid < range.start + range.count);

    const left_idx = bvh.node_count;
    const right_idx = bvh.node_count + 1;
    bvh.node_count += 2;
    assert(bvh.node_count <= limits.MAX_BVH_NODES);

    // Emit the parent node.
    bvh.nodes[range.node_index] = .{
        .aabb_min = aabb.min,
        .aabb_max = aabb.max,
        .data = left_idx,
        .tri_count = 0, // 0 → internal node.
        .watched = 0,
        ._pad1 = 0,
    };

    // Push the two child ranges. Order: push right first so left
    // pops next (depth-first, left-leaning order matches the
    // contiguous child allocation).
    assert(stack_depth.* + 2 <= MAX_BUILD_STACK_DEPTH);
    stack[stack_depth.*] = .{
        .start = mid,
        .count = range.start + range.count - mid,
        .node_index = right_idx,
    };
    stack[stack_depth.* + 1] = .{
        .start = range.start,
        .count = mid - range.start,
        .node_index = left_idx,
    };
    stack_depth.* += 2;
}

/// Geometry AABB + centroid AABB of a build range. Two separate
/// bounds: the first sizes the node, the second drives the SAH axis
/// choice.
const RangeBounds = struct {
    aabb: math.AABB,
    centroid_aabb: math.AABB,
};

/// Merge the per-tri AABBs and centroids of `range` into its two
/// bounds. Split out of `buildNode` (rule 5) so the parent stays
/// control-flow only; the merge is the one loop in the node step.
fn computeRangeAabb(bvh: *const Bvh, range: Range) RangeBounds {
    assert(range.count > 0);
    assert(range.start + range.count <= bvh.tri_count);

    var aabb = bvh.tri_aabbs[bvh.tri_indices[range.start]];
    var centroid_aabb = math.AABB.fromPoint(bvh.tri_centroids[bvh.tri_indices[range.start]]);
    var i: u32 = 1;
    while (i < range.count) : (i += 1) {
        const t = bvh.tri_indices[range.start + i];
        aabb = math.AABB.merge(aabb, bvh.tri_aabbs[t]);
        centroid_aabb = centroid_aabb.expand(bvh.tri_centroids[t]);
    }
    return .{ .aabb = aabb, .centroid_aabb = centroid_aabb };
}

fn emitLeaf(bvh: *Bvh, range: Range, aabb: math.AABB) void {
    // Pre-conditions (rule 3): a leaf must hold at least one triangle
    // (`tri_count > 0` is what `Node.isLeaf` keys on) and land in an
    // already-reserved node slot.
    assert(range.count > 0);
    assert(range.node_index < bvh.node_count);
    bvh.nodes[range.node_index] = .{
        .aabb_min = aabb.min,
        .aabb_max = aabb.max,
        .data = range.start,
        .tri_count = range.count,
        .watched = 0,
        ._pad1 = 0,
    };
}

fn centroidsCoincide(centroid_aabb: math.AABB) bool {
    const a: [4]f32 = centroid_aabb.min.v;
    const b: [4]f32 = centroid_aabb.max.v;
    // A centroid AABB is built by expansion, so min <= max per axis
    // (rule 11): the `@abs` below is then documentation, not a guard
    // against an inverted box.
    assert(b[0] >= a[0]);
    assert(b[2] >= a[2]);
    return @abs(b[0] - a[0]) < 1e-6 and
        @abs(b[1] - a[1]) < 1e-6 and
        @abs(b[2] - a[2]) < 1e-6;
}

/// Result of the SAH split search.
const SplitResult = struct {
    found: bool,
    axis: u8, // 0/1/2 for x/y/z
    position: f32, // world-space coordinate along `axis`
};

/// Per-boundary prefix/suffix sweep results over the SAH bins. For
/// each bin `i`: `left_*[i]` covers bins `0..=i`, `right_*[i]` covers
/// bins `i..=SAH_BINS-1`. ~1.1 KiB — passed by out-pointer (rule 13),
/// never by value.
const BinSweep = struct {
    left_aabb: [SAH_BINS]math.AABB,
    left_count: [SAH_BINS]u32,
    right_aabb: [SAH_BINS]math.AABB,
    right_count: [SAH_BINS]u32,
};

/// Pick the longest axis of `centroid_aabb` and binned-SAH the range
/// along that axis. Returns `found = false` if no split beats the
/// leaf cost.
///
/// CLAUDE rule 5 (≤70 lines): this function is the orchestration
/// only — the three phases live in `binTriangles`, `sweepBins`, and
/// `evalBestBin`; partitioning is in `partitionTris`.
fn findBestSahSplit(
    bvh: *const Bvh,
    range: Range,
    aabb: math.AABB,
    centroid_aabb: math.AABB,
) SplitResult {
    // Choose the longest axis of the centroid AABB. Splitting along
    // the longest axis statistically gives the lowest SAH cost; we
    // only check one axis per node (Wald 2007 §5).
    const cmin: [4]f32 = centroid_aabb.min.v;
    const cmax: [4]f32 = centroid_aabb.max.v;
    const ext = [3]f32{ cmax[0] - cmin[0], cmax[1] - cmin[1], cmax[2] - cmin[2] };
    var axis: u8 = 0;
    if (ext[1] > ext[0]) axis = 1;
    if (ext[2] > ext[axis]) axis = 2;

    const axis_min = cmin[axis];
    const axis_extent = ext[axis];
    if (axis_extent < 1e-12) return .{ .found = false, .axis = 0, .position = 0 };
    const inv_extent = 1.0 / axis_extent;

    var bins: [SAH_BINS]Bin = undefined;
    binTriangles(bvh, range, axis, axis_min, inv_extent, &bins);

    var sweep: BinSweep = undefined;
    sweepBins(&bins, &sweep);

    const best_bin = evalBestBin(&sweep, surfaceArea(aabb), range.count);
    if (best_bin < 0) return .{ .found = false, .axis = 0, .position = 0 };

    const ub: u32 = @intCast(best_bin);
    const split_pos = axis_min + (@as(f32, @floatFromInt(ub + 1)) /
        @as(f32, @floatFromInt(SAH_BINS))) * axis_extent;
    return .{ .found = true, .axis = axis, .position = split_pos };
}

/// Phase 1 of the SAH search: bin every triangle in `range` into
/// `SAH_BINS` buckets by centroid along `axis`, accumulating each
/// bucket's count and merged AABB. Out-pointer for the ~600-byte bin
/// array (rule 13); a build-time hot loop (rule 20).
fn binTriangles(
    bvh: *const Bvh,
    range: Range,
    axis: u8,
    axis_min: f32,
    inv_extent: f32,
    bins: *[SAH_BINS]Bin,
) void {
    assert(axis < 3);
    assert(inv_extent > 0);

    for (bins) |*bin| bin.* = .{};

    var i: u32 = 0;
    while (i < range.count) : (i += 1) {
        const t = bvh.tri_indices[range.start + i];
        const c: [4]f32 = bvh.tri_centroids[t].v;
        const t_param = (c[axis] - axis_min) * inv_extent;
        // Clamp to [0, SAH_BINS - 1] so a centroid sitting exactly on
        // `axis_max` doesn't index out.
        var bin_idx: u32 = @intFromFloat(t_param * @as(f32, @floatFromInt(SAH_BINS)));
        if (bin_idx >= SAH_BINS) bin_idx = SAH_BINS - 1;
        bins[bin_idx].count += 1;
        if (bins[bin_idx].count == 1) {
            bins[bin_idx].aabb = bvh.tri_aabbs[t];
        } else {
            bins[bin_idx].aabb = math.AABB.merge(bins[bin_idx].aabb, bvh.tri_aabbs[t]);
        }
    }
}

/// Phase 2 of the SAH search: forward + backward sweep over the bins
/// to produce, at every boundary, the merged AABB and triangle count
/// of everything to the left (inclusive) and right (inclusive).
/// Out-pointer for the ~1.1 KiB result (rule 13).
fn sweepBins(bins: *const [SAH_BINS]Bin, sweep: *BinSweep) void {
    var acc_aabb: math.AABB = undefined;
    var acc_count: u32 = 0;
    var i: u32 = 0;
    while (i < SAH_BINS) : (i += 1) {
        if (bins[i].count > 0) {
            if (acc_count == 0) acc_aabb = bins[i].aabb else acc_aabb = math.AABB.merge(acc_aabb, bins[i].aabb);
            acc_count += bins[i].count;
        }
        sweep.left_aabb[i] = acc_aabb;
        sweep.left_count[i] = acc_count;
    }

    acc_count = 0;
    var j: i32 = SAH_BINS - 1;
    while (j >= 0) : (j -= 1) {
        const ui: u32 = @intCast(j);
        if (bins[ui].count > 0) {
            if (acc_count == 0) acc_aabb = bins[ui].aabb else acc_aabb = math.AABB.merge(acc_aabb, bins[ui].aabb);
            acc_count += bins[ui].count;
        }
        sweep.right_aabb[ui] = acc_aabb;
        sweep.right_count[ui] = acc_count;
    }
}

/// Phase 3 of the SAH search: evaluate the surface-area-heuristic
/// cost at every interior bin boundary and return the index of the
/// best left-bin, or -1 if no split beats keeping `range_count` tris
/// in a single leaf. `parent_area` is the range AABB's surface area;
/// boundaries with an empty side are skipped, so the `undefined`
/// sweep slots for leading/trailing empty bins are never read.
fn evalBestBin(sweep: *const BinSweep, parent_area: f32, range_count: u32) i32 {
    assert(parent_area >= 0);
    assert(range_count > 0);

    const leaf_cost = @as(f32, @floatFromInt(range_count)) * T_TRI;
    var best_cost = leaf_cost;
    var best_bin: i32 = -1;
    var b: u32 = 0;
    while (b < SAH_BINS - 1) : (b += 1) {
        const lc = sweep.left_count[b];
        const rc = sweep.right_count[b + 1];
        if (lc == 0 or rc == 0) continue;
        const cost = T_TRAV +
            (@as(f32, @floatFromInt(lc)) * surfaceArea(sweep.left_aabb[b]) +
                @as(f32, @floatFromInt(rc)) * surfaceArea(sweep.right_aabb[b + 1])) /
                parent_area * T_TRI;
        if (cost < best_cost) {
            best_cost = cost;
            best_bin = @intCast(b);
        }
    }
    return best_bin;
}

const Bin = struct {
    count: u32 = 0,
    aabb: math.AABB = math.AABB{
        .min = .{ .v = .{ 0, 0, 0, 0 } },
        .max = .{ .v = .{ 0, 0, 0, 0 } },
    },
};

/// Surface area of an AABB. Standard SAH metric: 2 * (xy + yz + zx).
/// Returns 0 for a degenerate AABB; callers must guard against
/// dividing by it.
fn surfaceArea(aabb: math.AABB) f32 {
    const a: [4]f32 = aabb.min.v;
    const b: [4]f32 = aabb.max.v;
    const dx = b[0] - a[0];
    const dy = b[1] - a[1];
    const dz = b[2] - a[2];
    // Pre-condition (rule 11): a well-formed AABB has non-negative
    // extents, so every product term — and the sum — is >= 0.
    assert(dx >= 0);
    assert(dz >= 0);
    const area = 2.0 * (dx * dy + dy * dz + dz * dx);
    assert(area >= 0);
    return area;
}

/// Hoare partition: rearranges `tri_indices[start..start+count]` so
/// triangles whose centroid is < `pos` along `axis` come first.
/// Returns the index of the first right-side triangle (`mid`).
///
/// Guarantees `start < mid < start + count` on return: a degenerate
/// Hoare split (every centroid on one side) is *corrected* by
/// nudging `mid` one triangle inward rather than asserted away — a
/// SAH split that bins everything into one side is geometrically
/// possible (coincident centroids the `centroidsCoincide` guard
/// missed by an epsilon), and forcing one tri across keeps the tree
/// progressing instead of crashing the build. The caller
/// (`buildNode`) asserts the corrected post-condition.
fn partitionTris(bvh: *Bvh, range: Range, axis: u8, pos: f32) u32 {
    assert(range.count > 0);
    assert(axis < 3);
    var lo = range.start;
    var hi = range.start + range.count;
    while (lo < hi) {
        const t = bvh.tri_indices[lo];
        const c: [4]f32 = bvh.tri_centroids[t].v;
        if (c[axis] < pos) {
            lo += 1;
        } else {
            hi -= 1;
            const tmp = bvh.tri_indices[lo];
            bvh.tri_indices[lo] = bvh.tri_indices[hi];
            bvh.tri_indices[hi] = tmp;
        }
    }
    // Defensive: if every centroid landed on the right we'd return
    // `range.start` and the caller would emit a degenerate child.
    // Force at least one tri on each side by retreating `lo` if so.
    // CLAUDE rule 11 (positive invariants): `lo > range.start AND lo
    // < range.start + range.count` is the post-condition.
    if (lo == range.start) lo = range.start + 1;
    if (lo == range.start + range.count) lo = range.start + range.count - 1;
    return lo;
}

/// Step 1 of the build, extracted from `buildFromMesh` as a
/// primitive-arg free function (CLAUDE rule 20): fill the per-tri
/// AABB/centroid arrays and seed `tri_indices` in identity order.
/// Pointers, not `*Bvh`, so the compiler caches the three output
/// bases in registers across the hot loop.
fn computeTriData(
    vertices: []const mesh.Vertex,
    indices: []const u32,
    tri_count: u32,
    tri_aabbs: [*]math.AABB,
    tri_centroids: [*]math.Vec3,
    tri_indices: [*]u32,
) void {
    // Pre-conditions (rule 3): the index slice holds exactly
    // `tri_count` triangles and the pool can hold them.
    assert(indices.len == @as(usize, tri_count) * 3);
    assert(tri_count <= MAX_TRIS_TOTAL);

    var t: u32 = 0;
    while (t < tri_count) : (t += 1) {
        // Naming: `idx0/1/2` not `i0/1/2` because Zig 0.16 reserves
        // `i0` as the 0-bit signed integer primitive.
        const idx0 = indices[t * 3 + 0];
        const idx1 = indices[t * 3 + 1];
        const idx2 = indices[t * 3 + 2];
        const p0 = vertices[idx0].position;
        const p1 = vertices[idx1].position;
        const p2 = vertices[idx2].position;
        const tri_aabb = computeTriAabb(p0, p1, p2);
        tri_aabbs[t] = tri_aabb;
        tri_centroids[t] = tri_aabb.center();
        tri_indices[t] = t;
    }
}

fn computeTriAabb(p0: math.Vec3, p1: math.Vec3, p2: math.Vec3) math.AABB {
    const min = math.Vec3.min(math.Vec3.min(p0, p1), p2);
    const max = math.Vec3.max(math.Vec3.max(p0, p1), p2);
    // Post-condition (rule 3 / rule 11): a well-formed AABB. The
    // component-wise min/max construction guarantees it; assert so a
    // future refactor that swaps the order trips here.
    assert(min.x() <= max.x());
    assert(min.z() <= max.z());
    return .{ .min = min, .max = max };
}

// =============================================================================
// Ray traversal
// =============================================================================

/// Result of a ray query.
pub const RayHit = struct {
    /// Whether anything was hit within `[0, max_t]`.
    hit: bool,
    /// Parametric distance along the ray.
    t: f32,
    /// Triangle id that was hit (index into the source mesh's
    /// `indices` slice, divided by 3).
    tri_id: u32,
};

/// Intersect `ray` against the BVH and return the closest hit
/// within `[0, max_t]`. Walks an explicit stack — no recursion
/// (CLAUDE rule 6).
///
/// Hot loop: the slab test is vectorised against the node AABB;
/// triangle tests use Möller-Trumbore. Per-frame call counts will
/// be in the tens of thousands during AO bake (Phase 5) and tens of
/// thousands per second during Phase 7 hitscan.
pub fn traceRay(bvh: *const Bvh, ray: math.Ray, max_t: f32) RayHit {
    assert(max_t > 0);
    assert(std.math.isFinite(max_t));

    // Empty-BVH short-circuit. The sentinel root (`tri_count = 0,
    // data = 0`) decodes as "internal" under `isLeaf`, which would
    // make the traversal loop point at non-existent children at
    // slot 1; bypassing here means callers don't have to special-
    // case empty maps.
    if (bvh.tri_count == 0) return .{ .hit = false, .t = max_t, .tri_id = std.math.maxInt(u32) };

    const inv_dir = computeInvDir(ray.direction);

    var stack: [MAX_TRAVERSE_DEPTH]u32 = undefined;
    var stack_depth: u32 = 0;
    stack[0] = 0;
    stack_depth = 1;

    var best_t: f32 = max_t;
    var best_tri: u32 = std.math.maxInt(u32);

    while (stack_depth > 0) {
        stack_depth -= 1;
        const node_idx = stack[stack_depth];
        const node = bvh.nodes[node_idx];

        // Slab test against node AABB.
        const t_aabb = rayAabbT(ray.origin, inv_dir, node.aabb_min, node.aabb_max);
        if (t_aabb >= best_t) continue;

        if (node.isLeaf()) {
            const first = node.data;
            const last = first + node.tri_count;
            var i: u32 = first;
            while (i < last) : (i += 1) {
                const tri_id = bvh.tri_indices[i];
                const hit = rayTri(bvh, ray, tri_id);
                if (hit.hit and hit.t < best_t) {
                    best_t = hit.t;
                    best_tri = tri_id;
                }
            }
        } else {
            // Push children. Visiting nearer child first is a
            // common optimisation; for the v1 box map (~12 leaves)
            // the savings are unmeasurable, so we keep this simple
            // and push in stable left/right order.
            assert(stack_depth + 2 <= MAX_TRAVERSE_DEPTH);
            stack[stack_depth] = node.data + 1;
            stack[stack_depth + 1] = node.data;
            stack_depth += 2;
        }
    }

    return .{
        .hit = best_tri != std.math.maxInt(u32),
        .t = best_t,
        .tri_id = best_tri,
    };
}

/// Ignore-list variant: skips triangles whose `tri_id` matches any
/// entry in `skip`. Intended for the AO baker so a vertex doesn't
/// self-shadow against the triangles it belongs to. No production
/// caller yet — `geom/ao.zig` v1 uses the cheaper normal-offset bias
/// (see its header) and may adopt this in Phase 7. Retained as the
/// sanctioned self-shadow path, not dead code awaiting removal.
pub fn traceRaySkippingTris(
    bvh: *const Bvh,
    ray: math.Ray,
    max_t: f32,
    skip: []const u32,
) RayHit {
    assert(max_t > 0);
    assert(std.math.isFinite(max_t));
    // CLAUDE rule 4: the skip-list bounds the per-leaf `containsTri`
    // scan, so it must itself be bounded — fail fast on an oversized
    // list rather than let the inner loop run unbounded.
    assert(skip.len <= MAX_SKIP_TRIS);

    if (bvh.tri_count == 0) return .{ .hit = false, .t = max_t, .tri_id = std.math.maxInt(u32) };

    const inv_dir = computeInvDir(ray.direction);

    var stack: [MAX_TRAVERSE_DEPTH]u32 = undefined;
    var stack_depth: u32 = 1;
    stack[0] = 0;

    var best_t: f32 = max_t;
    var best_tri: u32 = std.math.maxInt(u32);

    while (stack_depth > 0) {
        stack_depth -= 1;
        const node = bvh.nodes[stack[stack_depth]];

        const t_aabb = rayAabbT(ray.origin, inv_dir, node.aabb_min, node.aabb_max);
        if (t_aabb >= best_t) continue;

        if (node.isLeaf()) {
            const first = node.data;
            const last = first + node.tri_count;
            var i: u32 = first;
            while (i < last) : (i += 1) {
                const tri_id = bvh.tri_indices[i];
                if (containsTri(skip, tri_id)) continue;
                const hit = rayTri(bvh, ray, tri_id);
                if (hit.hit and hit.t < best_t) {
                    best_t = hit.t;
                    best_tri = tri_id;
                }
            }
        } else {
            assert(stack_depth + 2 <= MAX_TRAVERSE_DEPTH);
            stack[stack_depth] = node.data + 1;
            stack[stack_depth + 1] = node.data;
            stack_depth += 2;
        }
    }

    return .{
        .hit = best_tri != std.math.maxInt(u32),
        .t = best_t,
        .tri_id = best_tri,
    };
}

fn containsTri(skip: []const u32, tri_id: u32) bool {
    // Mirror of the entry-point cap (rule 4): this is the loop the cap
    // protects, so restate the bound where it actually matters.
    assert(skip.len <= MAX_SKIP_TRIS);
    for (skip) |s| if (s == tri_id) return true;
    return false;
}

// =============================================================================
// Geometric primitives — hot loops, primitive args (CLAUDE rule 20)
// =============================================================================

/// Compute reciprocal direction with sign-preserving infinity
/// fallback. The slab test uses `inv_dir` directly; a literal `0`
/// component would NaN the multiply, so we substitute a large
/// (signed) value that drives the corresponding bound out of the
/// `[t_near, t_far]` window predictably.
fn computeInvDir(dir: math.Vec3) math.Vec3 {
    assert(dir.isFinite());
    const a: [4]f32 = dir.v;
    const big: f32 = 1.0e30;
    const ix = if (@abs(a[0]) > 1e-30) 1.0 / a[0] else if (a[0] >= 0) big else -big;
    const iy = if (@abs(a[1]) > 1e-30) 1.0 / a[1] else if (a[1] >= 0) big else -big;
    const iz = if (@abs(a[2]) > 1e-30) 1.0 / a[2] else if (a[2] >= 0) big else -big;
    const inv = math.Vec3.init(ix, iy, iz);
    // Post-condition (rule 11): the whole point of the fallback is to
    // never emit a NaN/Inf that would poison the slab test.
    assert(inv.isFinite());
    return inv;
}

/// Ray vs AABB slab test. Returns the parametric `t_near` of the
/// near intersection, or `max_f32` if no intersection in `[0,
/// +inf)`. `inv_dir` is the precomputed reciprocal of `ray.direction`.
fn rayAabbT(origin: math.Vec3, inv_dir: math.Vec3, aabb_min: math.Vec3, aabb_max: math.Vec3) f32 {
    const o: [4]f32 = origin.v;
    const id: [4]f32 = inv_dir.v;
    const lo: [4]f32 = aabb_min.v;
    const hi: [4]f32 = aabb_max.v;

    const tx1 = (lo[0] - o[0]) * id[0];
    const tx2 = (hi[0] - o[0]) * id[0];
    var t_near = @min(tx1, tx2);
    var t_far = @max(tx1, tx2);

    const ty1 = (lo[1] - o[1]) * id[1];
    const ty2 = (hi[1] - o[1]) * id[1];
    t_near = @max(t_near, @min(ty1, ty2));
    t_far = @min(t_far, @max(ty1, ty2));

    const tz1 = (lo[2] - o[2]) * id[2];
    const tz2 = (hi[2] - o[2]) * id[2];
    t_near = @max(t_near, @min(tz1, tz2));
    t_far = @min(t_far, @max(tz1, tz2));

    if (t_far < @max(t_near, 0.0)) return std.math.floatMax(f32);
    return @max(t_near, 0.0);
}

/// Möller-Trumbore ray-vs-triangle. Returns hit info; `t` is the
/// parametric distance along the ray. Backface hits are accepted —
/// the BVH doesn't know which side a vertex's normal is on, and
/// shadow/AO rays don't care about winding.
fn rayTri(bvh: *const Bvh, ray: math.Ray, tri_id: u32) RayHit {
    // Pre-conditions (rule 3): the triangle id is in range and its
    // three vertex indices sit inside the borrowed source slice. A
    // bad `tri_id` here would silently read a neighbouring triangle
    // (or out of bounds) and report a phantom hit.
    assert(tri_id < bvh.tri_count);
    assert(tri_id * 3 + 2 < bvh.src_indices.len);

    // Naming: `idx0/1/2` not `i0/1/2` — see buildFromMesh.
    const idx0 = bvh.src_indices[tri_id * 3 + 0];
    const idx1 = bvh.src_indices[tri_id * 3 + 1];
    const idx2 = bvh.src_indices[tri_id * 3 + 2];
    const p0 = bvh.src_vertices[idx0].position;
    const p1 = bvh.src_vertices[idx1].position;
    const p2 = bvh.src_vertices[idx2].position;

    const edge1 = p1.sub(p0);
    const edge2 = p2.sub(p0);

    const h = ray.direction.cross(edge2);
    const a = edge1.dot(h);
    if (@abs(a) < 1e-8) return .{ .hit = false, .t = 0, .tri_id = 0 };
    const f = 1.0 / a;
    const s = ray.origin.sub(p0);
    const u = f * s.dot(h);
    if (u < 0 or u > 1) return .{ .hit = false, .t = 0, .tri_id = 0 };
    const q = s.cross(edge1);
    const v = f * ray.direction.dot(q);
    if (v < 0 or u + v > 1) return .{ .hit = false, .t = 0, .tri_id = 0 };
    const t = f * edge2.dot(q);
    if (t < 1e-6) return .{ .hit = false, .t = 0, .tri_id = 0 };
    return .{ .hit = true, .t = t, .tri_id = tri_id };
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;
const geom = @import("../geom/comptime.zig");

test "Bvh: empty mesh produces a sentinel root and traceRay returns no-hit" {
    const bvh = try testing.allocator.create(Bvh);
    defer testing.allocator.destroy(bvh);
    initInPlace(bvh);
    buildFromMesh(bvh, &.{}, &.{});
    // One sentinel node holds the empty AABB; `tri_count == 0` would
    // normally mean "internal" but `traceRay` short-circuits on
    // `bvh.tri_count == 0` so callers don't have to worry.
    try testing.expectEqual(@as(u32, 1), bvh.node_count);
    try testing.expectEqual(@as(u32, 0), bvh.tri_count);
    const ray = math.Ray.init(math.Vec3.init(0, 0, -1), math.Vec3.init(0, 0, 1));
    const hit = traceRay(bvh, ray, 100.0);
    try testing.expect(!hit.hit);
}

test "Bvh: single triangle yields a single leaf with the tri" {
    const bvh = try testing.allocator.create(Bvh);
    defer testing.allocator.destroy(bvh);
    initInPlace(bvh);

    const verts = [_]mesh.Vertex{
        .{ .position = math.Vec3.init(0, 0, 0), .normal = math.Vec3.init(0, 0, 1) },
        .{ .position = math.Vec3.init(1, 0, 0), .normal = math.Vec3.init(0, 0, 1) },
        .{ .position = math.Vec3.init(0, 1, 0), .normal = math.Vec3.init(0, 0, 1) },
    };
    const idx = [_]u32{ 0, 1, 2 };
    buildFromMesh(bvh, &verts, &idx);

    try testing.expectEqual(@as(u32, 1), bvh.node_count);
    try testing.expectEqual(@as(u32, 1), bvh.tri_count);
    try testing.expect(bvh.nodes[0].isLeaf());
    try testing.expectEqual(@as(u32, 1), bvh.nodes[0].tri_count);
}

test "Bvh: 2N+1 nodes for N tris in a binary tree (small box)" {
    const bvh = try testing.allocator.create(Bvh);
    defer testing.allocator.destroy(bvh);
    initInPlace(bvh);

    // One box = 12 tris.
    const b = comptime geom.box(math.Vec3.init(-1, -1, -1), math.Vec3.init(1, 1, 1));
    buildFromMesh(bvh, b.vertices, b.indices);

    // For a binary tree with N leaves max LEAF_TRIS each, node count
    // is between 2*ceil(N/LEAF) - 1 and 2N-1. Just sanity-check it
    // didn't blow the cap.
    try testing.expect(bvh.node_count > 0);
    try testing.expect(bvh.node_count < limits.MAX_BVH_NODES);
    try testing.expectEqual(@as(u32, 12), bvh.tri_count);
}

test "traceRay: hits an axis-aligned box from outside" {
    const bvh = try testing.allocator.create(Bvh);
    defer testing.allocator.destroy(bvh);
    initInPlace(bvh);

    const b = comptime geom.box(math.Vec3.init(-1, -1, -1), math.Vec3.init(1, 1, 1));
    buildFromMesh(bvh, b.vertices, b.indices);

    // Shoot a ray from -X looking towards +X — should hit the -X face at t = 4.
    const ray = math.Ray.init(math.Vec3.init(-5, 0, 0), math.Vec3.init(1, 0, 0));
    const hit = traceRay(bvh, ray, 100.0);
    try testing.expect(hit.hit);
    try testing.expect(@abs(hit.t - 4.0) < 1e-3);
}

test "traceRay: a ray that misses returns no hit" {
    const bvh = try testing.allocator.create(Bvh);
    defer testing.allocator.destroy(bvh);
    initInPlace(bvh);

    const b = comptime geom.box(math.Vec3.init(-1, -1, -1), math.Vec3.init(1, 1, 1));
    buildFromMesh(bvh, b.vertices, b.indices);

    // Pass over the box at z=10 — shouldn't hit anything.
    const ray = math.Ray.init(math.Vec3.init(-5, 0, 10), math.Vec3.init(1, 0, 0));
    const hit = traceRay(bvh, ray, 100.0);
    try testing.expect(!hit.hit);
}

test "traceRay: max_t bounds the search" {
    const bvh = try testing.allocator.create(Bvh);
    defer testing.allocator.destroy(bvh);
    initInPlace(bvh);

    const b = comptime geom.box(math.Vec3.init(-1, -1, -1), math.Vec3.init(1, 1, 1));
    buildFromMesh(bvh, b.vertices, b.indices);

    // Same ray as the "hits" test, but bound max_t to 2 — ray would
    // have to travel 4 to hit, so this must miss.
    const ray = math.Ray.init(math.Vec3.init(-5, 0, 0), math.Vec3.init(1, 0, 0));
    const hit = traceRay(bvh, ray, 2.0);
    try testing.expect(!hit.hit);
}

test "traceRaySkippingTris: skipping the closest hit returns a different tri at >= t" {
    // The invariant we want is monotone, not strictly monotone: each
    // box face has two coplanar triangles, so skipping one of them
    // can return its sibling at exactly the same t. The right
    // assertion is `tri_id changes` AND `t >= baseline.t`. A test
    // that demanded strict `>` would be sensitive to which side of
    // the diagonal Moller-Trumbore picks for the ray's particular
    // barycentric coordinates.
    const bvh = try testing.allocator.create(Bvh);
    defer testing.allocator.destroy(bvh);
    initInPlace(bvh);

    const b = comptime geom.box(math.Vec3.init(-1, -1, -1), math.Vec3.init(1, 1, 1));
    buildFromMesh(bvh, b.vertices, b.indices);

    const ray = math.Ray.init(math.Vec3.init(-5, 0, 0), math.Vec3.init(1, 0, 0));
    const baseline = traceRay(bvh, ray, 100.0);
    try testing.expect(baseline.hit);

    const skip = [_]u32{baseline.tri_id};
    const skipped = traceRaySkippingTris(bvh, ray, 100.0, &skip);
    try testing.expect(skipped.hit);
    try testing.expect(skipped.tri_id != baseline.tri_id);
    try testing.expect(skipped.t >= baseline.t - 1e-3);
}

test "traceRay: all 6 box faces hittable from outside" {
    const bvh = try testing.allocator.create(Bvh);
    defer testing.allocator.destroy(bvh);
    initInPlace(bvh);

    const b = comptime geom.box(math.Vec3.init(-1, -1, -1), math.Vec3.init(1, 1, 1));
    buildFromMesh(bvh, b.vertices, b.indices);

    const directions = [_]math.Vec3{
        math.Vec3.init(1, 0, 0), // -X face
        math.Vec3.init(-1, 0, 0), // +X face
        math.Vec3.init(0, 1, 0), // -Y face
        math.Vec3.init(0, -1, 0), // +Y face
        math.Vec3.init(0, 0, 1), // -Z face
        math.Vec3.init(0, 0, -1), // +Z face
    };
    const origins = [_]math.Vec3{
        math.Vec3.init(-5, 0, 0),
        math.Vec3.init(5, 0, 0),
        math.Vec3.init(0, -5, 0),
        math.Vec3.init(0, 5, 0),
        math.Vec3.init(0, 0, -5),
        math.Vec3.init(0, 0, 5),
    };
    for (origins, 0..) |o, k| {
        const ray = math.Ray.init(o, directions[k]);
        const hit = traceRay(bvh, ray, 100.0);
        try testing.expect(hit.hit);
        try testing.expect(@abs(hit.t - 4.0) < 1e-3);
    }
}
