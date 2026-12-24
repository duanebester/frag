//! Per-vertex ambient occlusion baker — Phase 5 (PLAN.md §7).
//!
//! For every vertex in the comptime-baked level mesh, fire
//! `RAYS_PER_VERTEX` cosine-weighted hemisphere rays oriented around
//! the vertex's normal and count what fraction don't hit anything
//! within `MAX_RAY_DISTANCE`. That fraction is the AO coefficient,
//! `1 - occluded_fraction`. Phase 6's shader will multiply Lambert
//! by AO before adding ambient term to taste.
//!
//! Why per-vertex and not per-pixel
//! --------------------------------
//! frag v1 maps are 100% static brushwork (PLAN.md §1). Per-vertex
//! AO is exactly enough fidelity for hard-edge boxy geometry where
//! the renderer interpolates linearly across each face. Per-pixel
//! SSAO would be ~100× more GPU work for a visible improvement only
//! on curved surfaces (which v1 doesn't have at level scale).
//!
//! Why init time, not comptime
//! ---------------------------
//! Each ray is a BVH walk. For 144 verts × 32 rays = 4608 rays on
//! the v1 box map, the comptime cost would shred Zig's
//! `@setEvalBranchQuota` (every BVH push is one branch). At init it
//! takes ~2 ms in `ReleaseFast`, so paying it once per process is
//! free.
//!
//! Determinism (PLAN decision 11)
//! ------------------------------
//! Two engine processes started with the same seed must compute
//! byte-identical AO values. We seed our `xoshiro256**` from a fixed
//! `BAKE_SEED` and march vertices in index order — no parallel
//! reduction, no randomised work distribution. That means AO bake
//! is single-threaded, which is fine: it's an init-time one-shot.
//! When/if AO becomes the slowest init step we can shard by
//! contiguous vertex ranges with deterministic per-shard seeds (each
//! shard's seed = `splitMix64(BAKE_SEED + shard_index)`). Until
//! then, simplicity wins.
//!
//! Self-shadowing
//! --------------
//! A vertex sits exactly on its own incident triangles. A naive ray
//! cast from the vertex would self-hit at `t = 0+`. We address this
//! two ways:
//!   1. Offset the ray origin by `RAY_EPSILON` along the normal —
//!      cheap, biases the result slightly outward, but cleanly
//!      avoids self-hits.
//!   2. Optionally pass a skip-list of the vertex's incident
//!      triangles to `bvh.traceRaySkippingTris`. v1 uses option (1)
//!      only; building the incident list per-vertex would add a
//!      pre-pass. Phase 7 can revisit if the offset bias shows up
//!      visibly on close-up shots.
//!
//! Cosine-weighted hemisphere sampling
//! -----------------------------------
//! Standard Malley's method: pick a uniform point on the unit disk,
//! lift to the hemisphere via `z = sqrt(1 - r^2)`. The PDF is
//! `cos(theta)/π`, which means the integral
//!   AO = (1/π) ∫_Ω cos(θ) V(ω) dω
//! Monte-Carlo estimates correctly with uniform `1/N` weights.
//! Frisvad's "Building an Orthonormal Basis from a 3D Unit Vector
//! Without Normalization" gives us a branch-free tangent frame.

const std = @import("std");
const assert = std.debug.assert;

const accel = @import("../core/bvh.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const mesh = @import("../core/mesh.zig");
const rng = @import("../core/rng.zig");

// =============================================================================
// Tunables
// =============================================================================

/// Number of cosine-weighted hemisphere rays per vertex. We started
/// at 16 (PLAN's original value) and bumped to 32 because Monte-Carlo
/// variance scales as `1/√N` — the bump cuts noise by ~30 %, which
/// is visible on big flat walls where bilinear AO interpolation
/// amplifies vertex-to-vertex noise into patchiness. Init cost
/// roughly doubles (still well under the 30 ms PLAN budget for AO
/// bake on the v1 map).
///
/// This does **not** fix the corner-seam discontinuity (vertices at
/// coincident positions on different faces have different normals,
/// so they bake different AO values — see file header) or Mach
/// banding at face boundaries. Both of those need a structural fix
/// (tessellate quads into a sub-grid, or move to a lightmap atlas).
/// Bumping past 32 has rapidly diminishing returns on this geometry.
pub const RAYS_PER_VERTEX: u32 = 32;

/// Max ray distance in metres. Beyond this, "occluder" hits don't
/// matter — the world is too open for them to darken the vertex.
/// Tuned for the v1 64×64×8 m box map; smaller values would miss
/// the ceiling-from-floor shadow, larger values would over-darken
/// rooms near the map walls.
pub const MAX_RAY_DISTANCE: f32 = 8.0;

/// Offset along the vertex normal used to nudge the ray origin off
/// the surface. 1 mm is much smaller than any feature size in v1
/// but big enough to clear floating-point rounding on a 64 m map.
pub const RAY_EPSILON: f32 = 1.0e-3;

/// Deterministic seed. `0` would be valid input to `splitMix64`
/// (the seeding helper handles 0 correctly), but pinning a non-zero
/// magic constant makes any replay determinism investigation easier
/// — it shows up in stack traces and core dumps.
pub const BAKE_SEED: u64 = 0xA0A0_BEEF_5EED_5EED;

// =============================================================================
// AoPool — fixed-cap [MAX_DRAW_VERTICES]f32
// =============================================================================

/// Per-vertex AO storage. Parallel to the source mesh's vertex slice:
/// `ao_values[i]` is the AO for `vertices[i]`. Range `[0, 1]` where
/// 1 = fully unoccluded.
///
/// CLAUDE rule 14: ~2 MiB at full capacity, heap-allocated.
pub const AoPool = struct {
    /// Fixed-capacity pool. Slots past `count` are undefined.
    ao_values: [limits.MAX_DRAW_VERTICES]f32,
    /// Number of valid entries; matches the source mesh's
    /// `vertices.len` after `bake()`.
    count: u32,

    /// Read accessor — borrowed slice of valid AO values.
    pub fn slice(self: *const AoPool) []const f32 {
        return self.ao_values[0..self.count];
    }
};

comptime {
    // Pinned size — the pool is intentionally large (2 MiB) and
    // must live on the heap, not on a worker stack.
    assert(@sizeOf(AoPool) >= 2 * 1024 * 1024);
}

// =============================================================================
// Public API
// =============================================================================

pub noinline fn initInPlace(self: *AoPool) void {
    self.count = 0;
    // Don't initialise ao_values — the bake fills exactly `count`
    // entries. Touching all 512K slots here would dominate init
    // time on small maps.
}

/// Bake AO for every vertex in `vertices` against the (already-built)
/// BVH. Writes `vertices.len` entries into `ao_values`. The BVH and
/// the vertex slice must reference the same underlying mesh — the
/// engine wires them up.
///
/// Out-pointer per CLAUDE rule 13. `noinline` per CLAUDE rule 14.
pub noinline fn bakeFromMesh(
    self: *AoPool,
    bvh: *const accel.Bvh,
    vertices: []const mesh.Vertex,
) void {
    assert(vertices.len <= limits.MAX_DRAW_VERTICES);
    self.count = @intCast(vertices.len);

    var rng_state: rng.Rng = undefined;
    rng.initInPlace(&rng_state, BAKE_SEED);

    var v: u32 = 0;
    while (v < self.count) : (v += 1) {
        self.ao_values[v] = bakeOneVertex(bvh, &vertices[v], &rng_state);
    }
}

// =============================================================================
// Per-vertex bake
// =============================================================================

/// Cast `RAYS_PER_VERTEX` cosine-weighted rays from `vertex` and
/// return `1 - occluded_fraction`. Hot loop for a single vertex.
fn bakeOneVertex(
    bvh: *const accel.Bvh,
    vertex: *const mesh.Vertex,
    rng_state: *rng.Rng,
) f32 {
    // Build a tangent frame around the normal. `Frisvad`'s formulae
    // are branch-free except for the `z >= 0` sign flip — see
    // `tangentFrame` below.
    const normal = vertex.normal;
    // The tangent frame and every hemisphere ray assume a unit
    // normal; a non-unit normal would skew the whole sample set and
    // the off-surface nudge below. Source meshes store unit normals,
    // so pin the precondition before we rely on it.
    assert(@abs(normal.lengthSquared() - 1.0) < 1.0e-3);
    const frame = tangentFrame(normal);

    // Nudge the origin off the surface to dodge self-hits.
    const origin = vertex.position.add(normal.scale(RAY_EPSILON));

    var occluded: u32 = 0;
    var i: u32 = 0;
    while (i < RAYS_PER_VERTEX) : (i += 1) {
        // Two uniform [0, 1) values feed Malley's method. Naming
        // them `xi1`/`xi2` (Greek ξ, the standard symbol for
        // canonical uniform variates) instead of `u1`/`u2` because
        // Zig 0.16 reserves `u1` as the 1-bit unsigned int primitive.
        const xi1 = rng.next_f32(rng_state);
        const xi2 = rng.next_f32(rng_state);
        const dir_local = cosineHemisphereSample(xi1, xi2);
        const dir_world = frame.localToWorld(dir_local);
        const ray = math.Ray.init(origin, dir_world);
        const hit = accel.traceRay(bvh, ray, MAX_RAY_DISTANCE);
        if (hit.hit) occluded += 1;
    }

    const fraction_occluded: f32 =
        @as(f32, @floatFromInt(occluded)) / @as(f32, @floatFromInt(RAYS_PER_VERTEX));
    const ao = 1.0 - fraction_occluded;
    // AO is the unoccluded fraction of a fixed ray count, so it must
    // land in [0, 1] before it is stored. A value outside the range
    // means `occluded` overran `RAYS_PER_VERTEX` (a counting bug).
    assert(ao >= 0.0);
    assert(ao <= 1.0);
    return ao;
}

// =============================================================================
// Tangent frame (Frisvad 2012)
// =============================================================================

/// Right-handed orthonormal frame `(t, b, n)` where `n` is the input
/// normal. `localToWorld((x, y, z))` returns `x*t + y*b + z*n`.
const Frame = struct {
    t: math.Vec3,
    b: math.Vec3,
    n: math.Vec3,

    pub fn localToWorld(self: Frame, local: math.Vec3) math.Vec3 {
        const a: [4]f32 = local.v;
        return self.t.scale(a[0]).add(self.b.scale(a[1])).add(self.n.scale(a[2]));
    }
};

/// Frisvad 2012, "Building an Orthonormal Basis from a 3D Unit
/// Vector Without Normalization." Branch-free except for the
/// `z >= 0` sign flip; numerically stable everywhere except the
/// south pole (`n.z ≈ -1`), which is handled by an explicit
/// fallback. Cheaper than the canonical "Gram-Schmidt with a
/// chosen up vector" approach — no dot product, no branch on
/// "is n parallel to up?".
pub fn tangentFrame(n: math.Vec3) Frame {
    // Frisvad's construction is only orthonormal when the seed vector
    // is a unit normal; assert the precondition the callers promise.
    assert(@abs(n.lengthSquared() - 1.0) < 1.0e-3);

    const arr: [4]f32 = n.v;
    const nx = arr[0];
    const ny = arr[1];
    const nz = arr[2];

    const frame: Frame = if (nz < -0.9999999) blk: {
        // Frisvad's formula breaks down when n.z = -1 (singular).
        // Hand-pick a frame for the south pole.
        break :blk .{
            .t = math.Vec3.init(0, -1, 0),
            .b = math.Vec3.init(-1, 0, 0),
            .n = n,
        };
    } else blk: {
        // Mirror the formula for downward normals (Duff et al. 2017).
        // `1 + nz` alone loses its precision long before the pole.
        const sign: f32 = if (nz < 0) -1.0 else 1.0;
        const a = 1.0 / (sign + nz);
        const b = -nx * ny * a;
        break :blk .{
            .t = math.Vec3.init(1.0 - sign * nx * nx * a, sign * b, -sign * nx),
            .b = math.Vec3.init(b, sign - ny * ny * a, -ny),
            .n = n,
        };
    };

    // Post-condition: the basis must be (near) orthonormal or the
    // cosine-weighted samples it rotates would be skewed. Unit length
    // per axis is a cheap proxy the mutual-orthogonality test in this
    // file backs up. CLAUDE rule 3 — one invariant per assertion.
    assert(@abs(frame.t.lengthSquared() - 1.0) < 1.0e-3);
    assert(@abs(frame.b.lengthSquared() - 1.0) < 1.0e-3);
    assert(@abs(frame.n.lengthSquared() - 1.0) < 1.0e-3);
    return frame;
}

// =============================================================================
// Hemisphere sampling
// =============================================================================

/// Cosine-weighted hemisphere sample in tangent-space coords (z up).
/// Malley's method: sample the disk uniformly via `(r * cos(phi),
/// r * sin(phi))`, then lift to the hemisphere with `z = sqrt(1 - r²)`.
/// PDF is `cos(theta) / π`.
pub fn cosineHemisphereSample(xi1: f32, xi2: f32) math.Vec3 {
    assert(xi1 >= 0);
    assert(xi1 < 1);
    assert(xi2 >= 0);
    assert(xi2 < 1);

    const r = std.math.sqrt(xi1);
    const phi = 2.0 * std.math.pi * xi2;
    const x = r * @cos(phi);
    const y = r * @sin(phi);
    // `1 - xi1` not `1 - r²` for one-instruction-fewer codegen on M.
    const z = std.math.sqrt(@max(0.0, 1.0 - xi1));
    return math.Vec3.init(x, y, z);
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;
const geom = @import("comptime.zig");

test "AoPool: an outward-facing vertex outside any geometry has AO ≈ 1" {
    // A single triangle with the normal pointing up — every ray
    // launched into the upper hemisphere from its vertex's position
    // (offset along the normal) misses everything in an empty world.
    const bvh = try testing.allocator.create(accel.Bvh);
    defer testing.allocator.destroy(bvh);
    accel.initInPlace(bvh);

    const verts = [_]mesh.Vertex{
        .{ .position = math.Vec3.init(0, 0, 0), .normal = math.Vec3.init(0, 0, 1) },
        .{ .position = math.Vec3.init(1, 0, 0), .normal = math.Vec3.init(0, 0, 1) },
        .{ .position = math.Vec3.init(0, 1, 0), .normal = math.Vec3.init(0, 0, 1) },
    };
    const idx = [_]u32{ 0, 1, 2 };
    accel.buildFromMesh(bvh, &verts, &idx);

    const ao = try testing.allocator.create(AoPool);
    defer testing.allocator.destroy(ao);
    initInPlace(ao);
    bakeFromMesh(ao, bvh, &verts);

    // Cosine-weighted samples in the upper hemisphere never hit the
    // upper-facing triangle below them (after the epsilon nudge), so
    // every vertex should report AO = 1.
    try testing.expectEqual(@as(u32, 3), ao.count);
    for (ao.slice()) |v| try testing.expectEqual(@as(f32, 1.0), v);
}

test "AoPool: a vertex deeply inside an enclosed box has AO ≈ 0" {
    // Build a closed box with normals pointing INWARD so each
    // vertex's hemisphere covers the box's interior. Every ray
    // should hit the opposite wall → AO ≈ 0.
    const bvh = try testing.allocator.create(accel.Bvh);
    defer testing.allocator.destroy(bvh);
    accel.initInPlace(bvh);

    // Use a generated outward-normal box but bake AO with a vertex
    // whose normal points toward the box interior. We construct a
    // bespoke vertex list rather than reusing the geom output
    // because we want a known-deep interior position with a chosen
    // normal direction.
    const b = comptime geom.box(math.Vec3.init(-1, -1, -1), math.Vec3.init(1, 1, 1));
    accel.buildFromMesh(bvh, b.vertices, b.indices);

    // Probe vertex: at the centre of the box, normal pointing +Z.
    // A cosine-weighted hemisphere around +Z covers the upper half,
    // and the ceiling of the box is < MAX_RAY_DISTANCE away, so
    // every ray hits it.
    const probes = [_]mesh.Vertex{
        .{ .position = math.Vec3.init(0, 0, 0), .normal = math.Vec3.init(0, 0, 1) },
    };

    const ao = try testing.allocator.create(AoPool);
    defer testing.allocator.destroy(ao);
    initInPlace(ao);
    bakeFromMesh(ao, bvh, &probes);

    try testing.expectEqual(@as(u32, 1), ao.count);
    // 16 rays, all of which travel <= 1 m to hit the ceiling.
    // Every ray hits, so AO = 0.
    try testing.expectEqual(@as(f32, 0.0), ao.ao_values[0]);
}

test "AoPool: deterministic across two bakes (PLAN decision 11)" {
    const bvh = try testing.allocator.create(accel.Bvh);
    defer testing.allocator.destroy(bvh);
    accel.initInPlace(bvh);

    const b = comptime geom.box(math.Vec3.init(-1, -1, -1), math.Vec3.init(1, 1, 1));
    accel.buildFromMesh(bvh, b.vertices, b.indices);

    const ao_a = try testing.allocator.create(AoPool);
    defer testing.allocator.destroy(ao_a);
    initInPlace(ao_a);
    bakeFromMesh(ao_a, bvh, b.vertices);

    const ao_b = try testing.allocator.create(AoPool);
    defer testing.allocator.destroy(ao_b);
    initInPlace(ao_b);
    bakeFromMesh(ao_b, bvh, b.vertices);

    try testing.expectEqual(ao_a.count, ao_b.count);
    var i: u32 = 0;
    while (i < ao_a.count) : (i += 1) {
        // Bit-exact equality \u2014 same algorithm, same seed, same
        // input, must produce the same float bits.
        try testing.expectEqual(ao_a.ao_values[i], ao_b.ao_values[i]);
    }
}

test "tangentFrame: produces an orthonormal basis with the requested normal" {
    // Spot-check several normals; especially the south pole
    // (`(0, 0, -1)`) which hits Frisvad's fallback path.
    const cases = [_]math.Vec3{
        math.Vec3.init(0, 0, 1),
        math.Vec3.init(1, 0, 0),
        math.Vec3.init(0, 1, 0),
        math.Vec3.init(0, 0, -1),
        // Just off the south pole, where `1 + n.z` has almost no precision.
        math.Vec3.init(1e-3, 0, -1).normalize(),
        math.Vec3.init(0.5, 0.5, std.math.sqrt(0.5)).normalize(),
    };
    for (cases) |n| {
        const f = tangentFrame(n);
        // `n` slot returns the input normal verbatim.
        try testing.expect(f.n.approxEq(n, 1e-5));
        // Mutually orthogonal.
        try testing.expect(@abs(f.t.dot(f.b)) < 1e-4);
        try testing.expect(@abs(f.t.dot(f.n)) < 1e-4);
        try testing.expect(@abs(f.b.dot(f.n)) < 1e-4);
        // Unit length.
        try testing.expect(@abs(f.t.lengthSquared() - 1.0) < 1e-4);
        try testing.expect(@abs(f.b.lengthSquared() - 1.0) < 1e-4);
    }
}

test "cosineHemisphereSample: never points below the hemisphere" {
    var r = rng.init(42);
    var i: u32 = 0;
    while (i < 4096) : (i += 1) {
        const xi1 = rng.next_f32(&r);
        const xi2 = rng.next_f32(&r);
        const sample = cosineHemisphereSample(xi1, xi2);
        const arr: [4]f32 = sample.v;
        try testing.expect(arr[2] >= 0); // never below the equator
        // Length \u2264 1 (hemisphere is on the unit sphere or inside it).
        try testing.expect(sample.lengthSquared() <= 1.0 + 1e-5);
    }
}
