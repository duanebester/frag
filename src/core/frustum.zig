//! View-frustum extraction and AABB intersection tests.
//!
//! Algorithm: Gribb & Hartmann, "Fast Extraction of Viewing Frustum
//! Planes from the World-View-Projection Matrix" (2001). Six planes
//! are derived directly from the rows of the column-major
//! view-projection matrix without ever forming the inverse — cheap,
//! numerically stable, and matches the convention `Mat4.cols[c].v[r]`
//! in `core/math.zig`.
//!
//! Plane orientation
//! -----------------
//! Each plane's `normal` points *into* the frustum, so a point with
//! `plane.distanceToPoint(p) >= 0` lies inside (or on) the plane.
//! For AABB tests we use the standard "p-vertex" trick: pick the box
//! corner farthest along each plane normal; if that corner is on the
//! negative side, the box is fully outside.
//!
//! Z-clip range
//! ------------
//! Matches `Mat4.perspectiveRH_ZO` — `[0, 1]` clip space (Metal /
//! Vulkan / D3D), not OpenGL's `[-1, 1]`. The near-plane row is
//! `row3` and the far-plane row is `row3 - row2`.

const std = @import("std");
const assert = std.debug.assert;

const math = @import("math.zig");

pub const PlaneIndex = enum(u3) {
    left = 0,
    right = 1,
    bottom = 2,
    top = 3,
    near = 4,
    far = 5,
};

pub const Frustum = struct {
    /// Planes in `(nx, ny, nz, d)` form: a point is inside if
    /// `nx*x + ny*y + nz*z + d >= 0`. We keep them as raw `Vec4` (not
    /// `math.Plane`) because the SIMD path treats `(nx, ny, nz, d)` as
    /// a single 4-wide multiply-add against `(px, py, pz, 1)` — and
    /// that is also why the normals are not unit length: scaling them
    /// would force a per-plane sqrt without changing the sign of the
    /// dot product. AABB tests below tolerate the non-unit norms.
    planes: [6]math.Vec4,
};

/// Extract the six clip planes from a column-major view-projection.
/// `view_proj` is whatever `Mat4.perspectiveRH_ZO * Mat4.lookAtRH`
/// returns — *not* its inverse.
///
/// Note: the planes' normals are not normalised. AABB-vs-frustum tests
/// only care about the sign of the signed distance, so we save 6 sqrt
/// calls per camera. If a future caller wants unit normals (e.g. for
/// distance culling) we can add a `normalize()` helper.
pub fn fromViewProjection(view_proj: math.Mat4) Frustum {
    // Pull the four row-vectors out of the column-major matrix. The
    // ColMajor `Mat4.cols[c].v[r]` lookup needs to coerce to an array
    // first because Zig 0.16 forbids runtime indexing into `@Vector`
    // (see ZIG_0_16_NOTES.md §5).
    const c0: [4]f32 = view_proj.cols[0].v;
    const c1: [4]f32 = view_proj.cols[1].v;
    const c2: [4]f32 = view_proj.cols[2].v;
    const c3: [4]f32 = view_proj.cols[3].v;

    const row0 = math.Vec4.init(c0[0], c1[0], c2[0], c3[0]);
    const row1 = math.Vec4.init(c0[1], c1[1], c2[1], c3[1]);
    const row2 = math.Vec4.init(c0[2], c1[2], c2[2], c3[2]);
    const row3 = math.Vec4.init(c0[3], c1[3], c2[3], c3[3]);

    const frustum: Frustum = .{
        .planes = .{
            // left   = row3 + row0
            row3.add(row0),
            // right  = row3 - row0
            row3.sub(row0),
            // bottom = row3 + row1
            row3.add(row1),
            // top    = row3 - row1
            row3.sub(row1),
            // near   = row3 + row2 in [-1,1]; row2 in [0,1]. We use [0,1].
            row2,
            // far    = row3 - row2
            row3.sub(row2),
        },
    };

    // A finite view-projection must yield finite plane coefficients. A NaN
    // here means a degenerate or uninitialised matrix slipped in upstream —
    // fail now rather than silently culling everything (CLAUDE rule 11).
    assert(std.math.isFinite(frustum.planes[@backingInt(PlaneIndex.near)].x()));
    assert(std.math.isFinite(frustum.planes[@backingInt(PlaneIndex.far)].w()));
    return frustum;
}

/// True if any part of `box` is inside (or on the boundary of) the
/// frustum. False positives are allowed (a "maybe" box is treated as
/// "yes" — that's the conservative half of the test); false negatives
/// are not.
pub fn containsAabb(self: *const Frustum, box: math.AABB) bool {
    // A well-formed AABB has min <= max on every axis; the p-vertex trick
    // below silently mis-selects corners on an inverted box (CLAUDE rule 11).
    assert(box.min.x() <= box.max.x());
    assert(box.min.y() <= box.max.y());
    assert(box.min.z() <= box.max.z());

    const min_a: [4]f32 = box.min.v;
    const max_a: [4]f32 = box.max.v;

    var i: u32 = 0;
    while (i < self.planes.len) : (i += 1) {
        const plane: [4]f32 = self.planes[i].v;
        const nx = plane[0];
        const ny = plane[1];
        const nz = plane[2];
        const d = plane[3];

        // P-vertex: the corner of the AABB farthest along +n. If it's
        // on the negative side of the plane, the entire box is outside
        // and we can early-out. We don't track the N-vertex here
        // because we don't return an "intersects" status — only
        // inside / outside / maybe-inside.
        const px: f32 = if (nx >= 0) max_a[0] else min_a[0];
        const py: f32 = if (ny >= 0) max_a[1] else min_a[1];
        const pz: f32 = if (nz >= 0) max_a[2] else min_a[2];

        const signed_dist = nx * px + ny * py + nz * pz + d;
        if (signed_dist < 0) return false;
    }
    return true;
}

// =============================================================================
// Tests
// =============================================================================

test "Frustum: AABB at the origin is inside a basic projection" {
    // A 90-degree FOV camera at the origin looking down -Z, near=1 far=100.
    const proj = math.Mat4.perspectiveRH_ZO(std.math.pi * 0.5, 16.0 / 9.0, 1.0, 100.0);
    // No view rotation: camera at origin looking at -Z, up = +Y.
    // lookAtRH(eye, target, up) — eye = origin, target = -Z.
    const view = math.Mat4.lookAtRH(
        math.Vec3.init(0, 0, 0),
        math.Vec3.init(0, 0, -1),
        math.Vec3.y_axis,
    );
    const view_proj = proj.mul(view);
    const fr = fromViewProjection(view_proj);

    // A box in front of the camera (negative Z is "in front" with
    // RH lookAtRH towards -Z) must be visible.
    const visible = math.AABB.init(
        math.Vec3.init(-1, -1, -10),
        math.Vec3.init(1, 1, -5),
    );
    try std.testing.expect(containsAabb(&fr, visible));

    // A box behind the camera must not be visible.
    const behind = math.AABB.init(
        math.Vec3.init(-1, -1, 5),
        math.Vec3.init(1, 1, 10),
    );
    try std.testing.expect(!containsAabb(&fr, behind));

    // A box past the far plane is not visible.
    const too_far = math.AABB.init(
        math.Vec3.init(-1, -1, -1000),
        math.Vec3.init(1, 1, -200),
    );
    try std.testing.expect(!containsAabb(&fr, too_far));
}

test "Frustum: a box straddling the near plane is treated as inside" {
    const proj = math.Mat4.perspectiveRH_ZO(std.math.pi * 0.5, 1.0, 1.0, 100.0);
    const view = math.Mat4.lookAtRH(
        math.Vec3.init(0, 0, 0),
        math.Vec3.init(0, 0, -1),
        math.Vec3.y_axis,
    );
    const fr = fromViewProjection(proj.mul(view));

    const straddle = math.AABB.init(
        math.Vec3.init(-1, -1, -2),
        math.Vec3.init(1, 1, 0.5),
    );
    try std.testing.expect(containsAabb(&fr, straddle));
}
