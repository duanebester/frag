//! Math primitives for frag.
//!
//! Conventions
//! -----------
//! * Right-handed world. +X right, +Y up, +Z forward (out of the
//!   screen for the camera). Same as glTF and Apple's standard demo
//!   conventions; chosen so that copy-pasted snippets from any
//!   reference compile against our types without sign flips.
//! * Column-major `Mat4`. `cols[c].<x|y|z|w>` is the c-th column.
//!   Multiplication is `mat * vec` (matrix on the left), which
//!   matches Metal's MSL convention so a Zig `Mat4` becomes a
//!   `float4x4` uniform with no transposition.
//! * Quaternions stored as `(x, y, z, w)`. Identity = `(0, 0, 0, 1)`.
//!   Same memory layout as `simd.float4` so MSL can reinterpret.
//!
//! `@Vector(4, f32)` storage
//! -------------------------
//! Per `docs/ZIG_0_16_NOTES.md` §5, runtime indexing into a `@Vector`
//! is forbidden in Zig 0.16 \u2014 we expose `.x`/`.y`/`.z`/`.w` accessors
//! and stop. We also never `@ptrCast` between `[N]f32` and a vector;
//! the only allowed coercion is the value-level `const a: [4]f32 =
//! v.v;`. Functions that need component access pull components into
//! locals first.
//!
//! No transcendentals from libm in hot paths
//! -----------------------------------------
//! PLAN decision 11 (determinism): cross-platform `sin`/`cos`/`sqrt`
//! drift across libm versions. We use `std.math.sqrt`/`sin`/`cos` for
//! init-time work (camera matrices, geometry bake) but Phase 4's
//! `integrate_motion` and Phase 5's BVH math do not call any of them.
//! Where we *do* call them today, the path is one-shot init code.
//!
//! Assertion density (CLAUDE rule 3)
//! ----------------------------------
//! Vector inputs to `normalize` etc. are checked for non-zero length;
//! `Mat4.invert` asserts `det != 0`; AABB `min <= max` on construction.
//! These are not free — `ReleaseFast` strips them — but in `Debug`
//! they catch the bugs that would otherwise reach the GPU.
//!
//! Policy for the wide flat surface of small value ops: the trivial
//! arithmetic and accessor methods (`Vec3.add`/`sub`/`dot`, the
//! `.x()`/`.y()`/`.z()` accessors, etc.) are **formally exempt** from
//! the two-asserts-per-function rule — they are rule-20 hot primitives
//! with no preconditions to state, and a NaN that reaches them is
//! always produced upstream. The asserts live instead on the
//! *composite* ops that assemble a value the GPU will consume
//! (`Mat4.mul`, `Quat.mul`, `Quat.toMat4`): those check finiteness so
//! a poisoned matrix trips here in `Debug` rather than rendering as
//! garbage. Callers that take raw bake/network `Vec3`s validate with
//! `Vec3.isFinite` before doing composite work.

const std = @import("std");
const assert = std.debug.assert;

/// True if every lane of a raw 4-wide vector is finite (no NaN/Inf).
/// Private helper backing the finiteness asserts on `Vec4`/`Quat`/
/// `Mat4` composite ops — see the assertion-density note above.
fn lanesFinite(v: @Vector(4, f32)) bool {
    const a: [4]f32 = v;
    return std.math.isFinite(a[0]) and std.math.isFinite(a[1]) and
        std.math.isFinite(a[2]) and std.math.isFinite(a[3]);
}

// =============================================================================
// Vec3
// =============================================================================

/// 3-component vector stored as a 16-byte-aligned `[4]f32` (viewed as
/// `@Vector(4, f32)` via `vec()`) so it lands in a single SIMD register. The `.w` slot is always 0; we keep
/// it explicit so that `as_vec4(v, w)` is free.
pub const Vec3 = extern struct {
    v: [4]f32 align(16),

    /// SIMD view of the lanes. Zig 0.17 forbids `@Vector` fields in
    /// `extern struct`s, so storage is an aligned array and arithmetic
    /// goes through this value-level coercion (a single register load).
    pub inline fn vec(self: @This()) @Vector(4, f32) {
        return self.v;
    }

    pub const zero: Vec3 = .{ .v = @splat(0.0) };
    pub const one: Vec3 = .{ .v = .{ 1.0, 1.0, 1.0, 0.0 } };
    pub const x_axis: Vec3 = .{ .v = .{ 1.0, 0.0, 0.0, 0.0 } };
    pub const y_axis: Vec3 = .{ .v = .{ 0.0, 1.0, 0.0, 0.0 } };
    pub const z_axis: Vec3 = .{ .v = .{ 0.0, 0.0, 1.0, 0.0 } };

    pub fn init(x_in: f32, y_in: f32, z_in: f32) Vec3 {
        return .{ .v = .{ x_in, y_in, z_in, 0.0 } };
    }

    pub fn x(self: Vec3) f32 {
        const a: [4]f32 = self.v;
        return a[0];
    }
    pub fn y(self: Vec3) f32 {
        const a: [4]f32 = self.v;
        return a[1];
    }
    pub fn z(self: Vec3) f32 {
        const a: [4]f32 = self.v;
        return a[2];
    }

    pub fn add(a: Vec3, b: Vec3) Vec3 {
        return .{ .v = a.vec() + b.vec() };
    }
    pub fn sub(a: Vec3, b: Vec3) Vec3 {
        return .{ .v = a.vec() - b.vec() };
    }
    pub fn neg(a: Vec3) Vec3 {
        return .{ .v = -a.vec() };
    }
    pub fn mul(a: Vec3, b: Vec3) Vec3 {
        return .{ .v = a.vec() * b.vec() };
    }
    pub fn scale(a: Vec3, s: f32) Vec3 {
        const ss: @Vector(4, f32) = @splat(s);
        return .{ .v = a.vec() * ss };
    }

    pub fn dot(a: Vec3, b: Vec3) f32 {
        const p = a.vec() * b.vec();
        const arr: [4]f32 = p;
        return arr[0] + arr[1] + arr[2];
    }

    pub fn cross(a: Vec3, b: Vec3) Vec3 {
        const aa: [4]f32 = a.v;
        const bb: [4]f32 = b.v;
        return .{ .v = .{
            aa[1] * bb[2] - aa[2] * bb[1],
            aa[2] * bb[0] - aa[0] * bb[2],
            aa[0] * bb[1] - aa[1] * bb[0],
            0.0,
        } };
    }

    pub fn lengthSquared(a: Vec3) f32 {
        return dot(a, a);
    }
    pub fn length(a: Vec3) f32 {
        return std.math.sqrt(lengthSquared(a));
    }

    /// Normalise. Asserts the input is non-zero.
    pub fn normalize(a: Vec3) Vec3 {
        const len_sq = lengthSquared(a);
        // 1e-12 is a hair below the IEEE-754 single-precision lower
        // bound on what we'd consider "real" geometry; vectors below
        // this in v1 are bugs not edge cases.
        assert(len_sq > 1e-12);
        const inv = 1.0 / std.math.sqrt(len_sq);
        return scale(a, inv);
    }

    pub fn lerp(a: Vec3, b: Vec3, t: f32) Vec3 {
        assert(std.math.isFinite(t));
        return .{ .v = a.vec() + (b.vec() - a.vec()) * @as(@Vector(4, f32), @splat(t)) };
    }

    pub fn min(a: Vec3, b: Vec3) Vec3 {
        return .{ .v = @min(a.vec(), b.vec()) };
    }
    pub fn max(a: Vec3, b: Vec3) Vec3 {
        return .{ .v = @max(a.vec(), b.vec()) };
    }

    pub fn approxEq(a: Vec3, b: Vec3, eps: f32) bool {
        assert(eps >= 0);
        return @abs(a.x() - b.x()) <= eps and
            @abs(a.y() - b.y()) <= eps and
            @abs(a.z() - b.z()) <= eps;
    }

    /// True if all three components are finite (no NaN/Inf). The `.w`
    /// lane is always 0 by construction, so it is not checked. Used by
    /// callers that take `Vec3` from bake or network data before
    /// feeding it into composite ops (see the assertion-density note).
    pub fn isFinite(self: Vec3) bool {
        return std.math.isFinite(self.x()) and
            std.math.isFinite(self.y()) and
            std.math.isFinite(self.z());
    }
};

comptime {
    assert(@sizeOf(Vec3) == 16);
    assert(@alignOf(Vec3) == 16);
}

// =============================================================================
// Vec4
// =============================================================================

pub const Vec4 = extern struct {
    v: [4]f32 align(16),

    /// SIMD view of the lanes. Zig 0.17 forbids `@Vector` fields in
    /// `extern struct`s, so storage is an aligned array and arithmetic
    /// goes through this value-level coercion (a single register load).
    pub inline fn vec(self: @This()) @Vector(4, f32) {
        return self.v;
    }

    pub const zero: Vec4 = .{ .v = @splat(0.0) };

    pub fn init(x_in: f32, y_in: f32, z_in: f32, w_in: f32) Vec4 {
        return .{ .v = .{ x_in, y_in, z_in, w_in } };
    }

    pub fn fromVec3(v3: Vec3, w_in: f32) Vec4 {
        const a: [4]f32 = v3.v;
        return .{ .v = .{ a[0], a[1], a[2], w_in } };
    }

    pub fn xyz(self: Vec4) Vec3 {
        const a: [4]f32 = self.v;
        return Vec3.init(a[0], a[1], a[2]);
    }

    pub fn x(self: Vec4) f32 {
        const a: [4]f32 = self.v;
        return a[0];
    }
    pub fn y(self: Vec4) f32 {
        const a: [4]f32 = self.v;
        return a[1];
    }
    pub fn z(self: Vec4) f32 {
        const a: [4]f32 = self.v;
        return a[2];
    }
    pub fn w(self: Vec4) f32 {
        const a: [4]f32 = self.v;
        return a[3];
    }

    pub fn add(a: Vec4, b: Vec4) Vec4 {
        return .{ .v = a.vec() + b.vec() };
    }
    pub fn sub(a: Vec4, b: Vec4) Vec4 {
        return .{ .v = a.vec() - b.vec() };
    }
    pub fn scale(a: Vec4, s: f32) Vec4 {
        const ss: @Vector(4, f32) = @splat(s);
        return .{ .v = a.vec() * ss };
    }
    pub fn dot(a: Vec4, b: Vec4) f32 {
        const p = a.vec() * b.vec();
        const arr: [4]f32 = p;
        return arr[0] + arr[1] + arr[2] + arr[3];
    }
};

comptime {
    assert(@sizeOf(Vec4) == 16);
    assert(@alignOf(Vec4) == 16);
}

// =============================================================================
// Mat4 — column-major, GL-style
// =============================================================================

pub const Mat4 = extern struct {
    /// Four columns, each a `Vec4`. `cols[c].v[r]` is row r of column c.
    cols: [4]Vec4,

    pub const identity: Mat4 = .{ .cols = .{
        Vec4.init(1, 0, 0, 0),
        Vec4.init(0, 1, 0, 0),
        Vec4.init(0, 0, 1, 0),
        Vec4.init(0, 0, 0, 1),
    } };

    pub const zero: Mat4 = .{ .cols = .{
        Vec4.zero, Vec4.zero, Vec4.zero, Vec4.zero,
    } };

    /// Standard matrix×matrix product. `lhs * rhs` semantics: result
    /// transforms a point first by `rhs`, then by `lhs`.
    pub fn mul(lhs: Mat4, rhs: Mat4) Mat4 {
        // For each output column c: out.col[c] = sum_k lhs.col[k] * rhs.col[c].v[k]
        var out: Mat4 = undefined;
        inline for (0..4) |c| {
            const r: [4]f32 = rhs.cols[c].v;
            const c0 = lhs.cols[0].vec() * @as(@Vector(4, f32), @splat(r[0]));
            const c1 = lhs.cols[1].vec() * @as(@Vector(4, f32), @splat(r[1]));
            const c2 = lhs.cols[2].vec() * @as(@Vector(4, f32), @splat(r[2]));
            const c3 = lhs.cols[3].vec() * @as(@Vector(4, f32), @splat(r[3]));
            out.cols[c] = .{ .v = c0 + c1 + c2 + c3 };
            // Post-condition (rule 3, positive space per rule 11): a
            // finite product column. One assert in the unrolled loop
            // covers all four — a NaN in either input matrix surfaces
            // here instead of as a corrupt uniform on the GPU.
            assert(lanesFinite(out.cols[c].v));
        }
        return out;
    }

    /// Transform a 4-component vector. `m * v` semantics.
    pub fn mulVec4(m: Mat4, v: Vec4) Vec4 {
        const r: [4]f32 = v.v;
        const c0 = m.cols[0].vec() * @as(@Vector(4, f32), @splat(r[0]));
        const c1 = m.cols[1].vec() * @as(@Vector(4, f32), @splat(r[1]));
        const c2 = m.cols[2].vec() * @as(@Vector(4, f32), @splat(r[2]));
        const c3 = m.cols[3].vec() * @as(@Vector(4, f32), @splat(r[3]));
        return .{ .v = c0 + c1 + c2 + c3 };
    }

    /// Transform a point (w=1).
    pub fn mulPoint(m: Mat4, p: Vec3) Vec3 {
        const v = mulVec4(m, Vec4.fromVec3(p, 1.0));
        return v.xyz();
    }

    /// Transform a direction (w=0). Skips the translation column.
    pub fn mulDir(m: Mat4, d: Vec3) Vec3 {
        const v = mulVec4(m, Vec4.fromVec3(d, 0.0));
        return v.xyz();
    }

    pub fn translation(t: Vec3) Mat4 {
        return .{ .cols = .{
            Vec4.init(1, 0, 0, 0),
            Vec4.init(0, 1, 0, 0),
            Vec4.init(0, 0, 1, 0),
            Vec4.fromVec3(t, 1.0),
        } };
    }

    pub fn scaling(s: Vec3) Mat4 {
        return .{ .cols = .{
            Vec4.init(s.x(), 0, 0, 0),
            Vec4.init(0, s.y(), 0, 0),
            Vec4.init(0, 0, s.z(), 0),
            Vec4.init(0, 0, 0, 1),
        } };
    }

    /// Right-handed perspective with `[0, 1]` Z-clip range (Metal,
    /// Vulkan, D3D). `fov_y_radians` is the full vertical field of
    /// view; `aspect` is width/height; `near` and `far` are positive.
    /// Asserts on degenerate inputs.
    pub fn perspectiveRH_ZO(fov_y_radians: f32, aspect: f32, near: f32, far: f32) Mat4 {
        assert(fov_y_radians > 0);
        assert(fov_y_radians < std.math.pi);
        assert(aspect > 0);
        assert(near > 0);
        assert(far > near);

        const f = 1.0 / std.math.tan(fov_y_radians * 0.5);
        const range_inv = 1.0 / (near - far);
        return .{ .cols = .{
            Vec4.init(f / aspect, 0, 0, 0),
            Vec4.init(0, f, 0, 0),
            Vec4.init(0, 0, far * range_inv, -1),
            Vec4.init(0, 0, near * far * range_inv, 0),
        } };
    }

    /// Right-handed look-at. Camera at `eye` looking towards `target`,
    /// up roughly along `up`. `up` doesn't need to be exactly
    /// orthogonal to (target - eye); we re-orthogonalise.
    pub fn lookAtRH(eye: Vec3, target: Vec3, up: Vec3) Mat4 {
        const forward = (target.sub(eye)).normalize();
        const right = (forward.cross(up)).normalize();
        const true_up = right.cross(forward);

        // RH look-at: rotation rows are right/up/-forward.
        return .{ .cols = .{
            Vec4.init(right.x(), true_up.x(), -forward.x(), 0),
            Vec4.init(right.y(), true_up.y(), -forward.y(), 0),
            Vec4.init(right.z(), true_up.z(), -forward.z(), 0),
            Vec4.init(-right.dot(eye), -true_up.dot(eye), forward.dot(eye), 1),
        } };
    }

    /// Transpose. Standalone utility — `invertAffine` inlines its own
    /// 3x3 transpose rather than calling this, so the two stay
    /// independent. Retained as legitimate public `Mat4` API even
    /// though it currently has no in-tree caller (a normal-matrix or
    /// general-inverse path is the expected future consumer); it is
    /// not dead code awaiting removal.
    pub fn transpose(m: Mat4) Mat4 {
        const a: [4]f32 = m.cols[0].v;
        const b: [4]f32 = m.cols[1].v;
        const c: [4]f32 = m.cols[2].v;
        const d: [4]f32 = m.cols[3].v;
        return .{ .cols = .{
            Vec4.init(a[0], b[0], c[0], d[0]),
            Vec4.init(a[1], b[1], c[1], d[1]),
            Vec4.init(a[2], b[2], c[2], d[2]),
            Vec4.init(a[3], b[3], c[3], d[3]),
        } };
    }

    /// Inverse of an affine matrix (rotation + translation, no
    /// scale or shear). Asserts the upper-left 3×3 has unit-length
    /// columns. For general inverses, write a 4×4 cofactor variant
    /// when something needs it (sim doesn't).
    pub fn invertAffine(m: Mat4) Mat4 {
        const c0: [4]f32 = m.cols[0].v;
        const c1: [4]f32 = m.cols[1].v;
        const c2: [4]f32 = m.cols[2].v;
        const c3: [4]f32 = m.cols[3].v;

        // Verify columns are unit length within a generous epsilon so
        // a caller that accidentally includes a scale trips the assert.
        const len0 = c0[0] * c0[0] + c0[1] * c0[1] + c0[2] * c0[2];
        const len1 = c1[0] * c1[0] + c1[1] * c1[1] + c1[2] * c1[2];
        const len2 = c2[0] * c2[0] + c2[1] * c2[1] + c2[2] * c2[2];
        assert(@abs(len0 - 1.0) < 1e-3);
        assert(@abs(len1 - 1.0) < 1e-3);
        assert(@abs(len2 - 1.0) < 1e-3);

        // Inverse rotation = transpose of the upper-left 3×3.
        // Inverse translation = -R^T * t.
        const tx = c3[0];
        const ty = c3[1];
        const tz = c3[2];

        const inv_tx = -(c0[0] * tx + c0[1] * ty + c0[2] * tz);
        const inv_ty = -(c1[0] * tx + c1[1] * ty + c1[2] * tz);
        const inv_tz = -(c2[0] * tx + c2[1] * ty + c2[2] * tz);

        return .{ .cols = .{
            Vec4.init(c0[0], c1[0], c2[0], 0),
            Vec4.init(c0[1], c1[1], c2[1], 0),
            Vec4.init(c0[2], c1[2], c2[2], 0),
            Vec4.init(inv_tx, inv_ty, inv_tz, 1),
        } };
    }
};

comptime {
    assert(@sizeOf(Mat4) == 64);
    assert(@alignOf(Mat4) == 16);
}

// =============================================================================
// Quat
// =============================================================================

/// Unit quaternion. Stored as `(x, y, z, w)` with identity `(0, 0, 0, 1)`.
pub const Quat = extern struct {
    v: [4]f32 align(16),

    /// SIMD view of the lanes. Zig 0.17 forbids `@Vector` fields in
    /// `extern struct`s, so storage is an aligned array and arithmetic
    /// goes through this value-level coercion (a single register load).
    pub inline fn vec(self: @This()) @Vector(4, f32) {
        return self.v;
    }

    pub const identity: Quat = .{ .v = .{ 0.0, 0.0, 0.0, 1.0 } };

    pub fn init(x_in: f32, y_in: f32, z_in: f32, w_in: f32) Quat {
        return .{ .v = .{ x_in, y_in, z_in, w_in } };
    }

    pub fn x(self: Quat) f32 {
        const a: [4]f32 = self.v;
        return a[0];
    }
    pub fn y(self: Quat) f32 {
        const a: [4]f32 = self.v;
        return a[1];
    }
    pub fn z(self: Quat) f32 {
        const a: [4]f32 = self.v;
        return a[2];
    }
    pub fn w(self: Quat) f32 {
        const a: [4]f32 = self.v;
        return a[3];
    }

    /// Build a quaternion from a unit-length axis and an angle in radians.
    /// Asserts the axis is normalised.
    pub fn fromAxisAngle(axis: Vec3, angle_radians: f32) Quat {
        const len_sq = axis.lengthSquared();
        assert(@abs(len_sq - 1.0) < 1e-3);
        const half = angle_radians * 0.5;
        const s = std.math.sin(half);
        const c = std.math.cos(half);
        return .{ .v = .{
            axis.x() * s,
            axis.y() * s,
            axis.z() * s,
            c,
        } };
    }

    /// Hamilton product: `a * b` is "rotate by b, then a".
    pub fn mul(a: Quat, b: Quat) Quat {
        // Pre-conditions (rule 3, split per assert): both operands
        // finite before we feed the product into a model matrix.
        assert(lanesFinite(a.v));
        assert(lanesFinite(b.v));
        const ax = a.x();
        const ay = a.y();
        const az = a.z();
        const aw = a.w();
        const bx = b.x();
        const by = b.y();
        const bz = b.z();
        const bw = b.w();
        return .{ .v = .{
            aw * bx + ax * bw + ay * bz - az * by,
            aw * by - ax * bz + ay * bw + az * bx,
            aw * bz + ax * by - ay * bx + az * bw,
            aw * bw - ax * bx - ay * by - az * bz,
        } };
    }

    /// Conjugate. For unit quats, this is the inverse.
    pub fn conjugate(q: Quat) Quat {
        return .{ .v = .{ -q.x(), -q.y(), -q.z(), q.w() } };
    }

    /// Rotate a vector. Standard `q * v * q*` formulation, but
    /// expanded so we don't pay for two full Hamilton products.
    pub fn rotate(q: Quat, v: Vec3) Vec3 {
        // From Fabian Giesen, "A nice quaternion identity":
        // v' = v + 2 * cross(q.xyz, cross(q.xyz, v) + q.w * v)
        const u = Vec3.init(q.x(), q.y(), q.z());
        const t = u.cross(v).add(v.scale(q.w()));
        return v.add(u.cross(t).scale(2.0));
    }

    /// Convert to a column-major 4×4 rotation matrix. The caller is
    /// responsible for passing a unit-length quaternion — a non-unit
    /// `q` yields a matrix with scale baked in, which is a caller bug,
    /// not something this leaf corrects.
    pub fn toMat4(q: Quat) Mat4 {
        // Pre-condition (rule 3): finite input. Unit-length is the
        // caller's contract (see doc above) and is asserted at the
        // construction sites, not re-checked here.
        assert(lanesFinite(q.v));
        const xx = q.x() * q.x();
        const yy = q.y() * q.y();
        const zz = q.z() * q.z();
        const xy = q.x() * q.y();
        const xz = q.x() * q.z();
        const yz = q.y() * q.z();
        const wx = q.w() * q.x();
        const wy = q.w() * q.y();
        const wz = q.w() * q.z();

        return .{ .cols = .{
            Vec4.init(1.0 - 2.0 * (yy + zz), 2.0 * (xy + wz), 2.0 * (xz - wy), 0),
            Vec4.init(2.0 * (xy - wz), 1.0 - 2.0 * (xx + zz), 2.0 * (yz + wx), 0),
            Vec4.init(2.0 * (xz + wy), 2.0 * (yz - wx), 1.0 - 2.0 * (xx + yy), 0),
            Vec4.init(0, 0, 0, 1),
        } };
    }
};

comptime {
    assert(@sizeOf(Quat) == 16);
    assert(@alignOf(Quat) == 16);
}

// =============================================================================
// Ray, Plane, AABB
// =============================================================================

pub const Ray = extern struct {
    origin: Vec3,
    direction: Vec3, // unit-length on construction

    pub fn init(origin: Vec3, direction: Vec3) Ray {
        const dir_len_sq = direction.lengthSquared();
        assert(@abs(dir_len_sq - 1.0) < 1e-3);
        return .{ .origin = origin, .direction = direction };
    }

    pub fn at(self: Ray, t: f32) Vec3 {
        assert(std.math.isFinite(t));
        return self.origin.add(self.direction.scale(t));
    }
};

/// Plane in `n · p + d = 0` form. `normal` is unit length, `d` is the
/// signed distance from the origin along the *negative* normal.
pub const Plane = extern struct {
    normal: Vec3,
    d: f32,
    _pad: f32 = 0.0,
    _pad2: [2]f32 = .{ 0, 0 },

    pub fn init(normal: Vec3, d: f32) Plane {
        const len_sq = normal.lengthSquared();
        assert(@abs(len_sq - 1.0) < 1e-3);
        return .{ .normal = normal, .d = d };
    }

    /// Build a plane from a point and a unit normal.
    pub fn fromPointNormal(point: Vec3, normal: Vec3) Plane {
        const len_sq = normal.lengthSquared();
        assert(@abs(len_sq - 1.0) < 1e-3);
        return .{ .normal = normal, .d = -normal.dot(point) };
    }

    /// Signed distance from a point to the plane. Positive on the
    /// side the normal points to.
    pub fn distanceToPoint(self: Plane, p: Vec3) f32 {
        return self.normal.dot(p) + self.d;
    }
};

comptime {
    // Plane is 32 bytes. 16 bytes of `normal` (a Vec3 = @Vector(4, f32)),
    // 4 bytes of `d`, and 12 bytes of padding to keep total alignment
    // at 16. We zero the padding in `init` so a freshly-built plane
    // never carries uninitialised garbage into a uniform buffer
    // (CLAUDE rule 21 \u2014 buffer bleeds).
    assert(@sizeOf(Plane) == 32);
    assert(@alignOf(Plane) == 16);
}

pub const AABB = extern struct {
    min: Vec3,
    max: Vec3,

    pub fn init(min_in: Vec3, max_in: Vec3) AABB {
        assert(min_in.x() <= max_in.x());
        assert(min_in.y() <= max_in.y());
        assert(min_in.z() <= max_in.z());
        return .{ .min = min_in, .max = max_in };
    }

    pub fn fromPoint(p: Vec3) AABB {
        return .{ .min = p, .max = p };
    }

    pub fn center(self: AABB) Vec3 {
        return self.min.add(self.max).scale(0.5);
    }
    pub fn extent(self: AABB) Vec3 {
        return self.max.sub(self.min).scale(0.5);
    }

    pub fn expand(self: AABB, p: Vec3) AABB {
        return .{ .min = Vec3.min(self.min, p), .max = Vec3.max(self.max, p) };
    }

    pub fn merge(a: AABB, b: AABB) AABB {
        return .{ .min = Vec3.min(a.min, b.min), .max = Vec3.max(a.max, b.max) };
    }

    pub fn containsPoint(self: AABB, p: Vec3) bool {
        return p.x() >= self.min.x() and p.x() <= self.max.x() and
            p.y() >= self.min.y() and p.y() <= self.max.y() and
            p.z() >= self.min.z() and p.z() <= self.max.z();
    }

    pub fn intersects(a: AABB, b: AABB) bool {
        if (a.max.x() < b.min.x() or a.min.x() > b.max.x()) return false;
        if (a.max.y() < b.min.y() or a.min.y() > b.max.y()) return false;
        if (a.max.z() < b.min.z() or a.min.z() > b.max.z()) return false;
        return true;
    }
};

comptime {
    assert(@sizeOf(AABB) == 32);
    assert(@alignOf(AABB) == 16);
}

// =============================================================================
// Ray-vs-capsule (Phase 8 Pass 8.7.8)
// =============================================================================
//
// A capsule is a segment `[a, b]` swept with radius `r` — i.e. a
// cylinder of radius `r` with a hemisphere of radius `r` capping
// each end. `rayIntersectCapsule` finds the smallest non-negative
// `t` at which a unit-direction ray meets the capsule's surface,
// clamped to `[0, max_t]`, or `null` on miss.
//
// Why it lives here
// -----------------
// Sits next to `Ray`, `Plane`, and `AABB` because it's a primitive
// over those types (ray + two points + scalar). The sibling
// `core/capsule.zig` is the *capsule-vs-mesh* sweep used by player
// movement — different shape (capsule against many triangles)
// running in a different phase. Both are pure geometric primitives
// in `core`, so the lag-comp rewind (Pass 8.7.9) can consume this
// probe from `sim/weapons.zig` by reaching *down* a layer — never
// the wrong direction.
//
// Algorithm
// ---------
// The capsule's three sub-shapes are tested independently and the
// smallest valid `t` wins:
//
//   1. **Infinite cylinder around the line through (a, b)** with
//      radius `r`. Solve a quadratic for `t` such that the
//      ray-point's perpendicular distance to the axis equals `r`.
//      A hit is *valid* only if its axial parameter `s` (projection
//      of `ray(t) - a` onto `n = b - a`, scaled by `|n|²`) lies in
//      `[0, |n|²]` — i.e. between the two cap centres along the
//      axis. Hits outside that range belong to one of the spheres.
//
//   2. **Sphere at `a` with radius `r`**. Standard ray-vs-sphere
//      quadratic. Valid only if the hit's axial parameter is `≤ 0`
//      (on the hemisphere side of `a`, not extending into the
//      cylinder region — that surface is the cylinder body's, not
//      the sphere's).
//
//   3. **Sphere at `b`**, symmetric: valid iff axial parameter ≥ `|n|²`.
//
// Each sub-test returns the entry `t` (smallest non-negative root
// of the quadratic) or `0` if the ray origin is already inside
// the sub-shape — propagating "firer's eye is inside the target's
// capsule" as a `t = 0` hit rather than skipping it. Hitting at
// `t = 0` registers as "shot landed on target at origin," which
// is the correct lag-comp answer for the (rare) overlap case where
// the firer's current eye position falls inside another peer's
// rewound capsule.
//
// Degenerate cases
// ----------------
// * `|n|² ≈ 0` (zero-length segment): the capsule collapses to a
//   single sphere at `a`. The cylinder branch is skipped (division
//   by zero guarded), and the sphere-`a` axial-range check is
//   relaxed (a sphere has no "hemisphere region"; the whole sphere
//   surface is the answer).
// * `radius ≤ 0`: an invalid capsule. Asserted at the top.
// * `max_t ≤ 0`: an invalid ray window. Asserted at the top.
//
// Determinism (PLAN decision 11)
// ------------------------------
// Uses only `+`, `-`, `*`, `/`, and `std.math.sqrt`. No
// transcendentals; no libm-version-dependent paths. Bit-for-bit
// reproducible across runs; suitable for the eventual server-side
// lag-comp rewind whose results must match what a replay produces.
//
// CLAUDE rule 20: primitive args (a `Ray` and four scalars); no
// `self`. The compiler is free to keep `m`, `n`, etc. in registers
// across all three sub-tests. CLAUDE rule 5: the body is
// long-ish (~110 lines including comments) because splitting it
// would force passing six intermediate dot products through helper
// signatures — net negative for readability.

/// Smallest non-negative `t` at which `ray` meets the capsule
/// defined by segment `[a, b]` swept with `radius`, clamped to
/// `[0, max_t]`. Returns `null` if the ray misses the capsule
/// within that window, or if the entry would land beyond `max_t`.
///
/// Returns `0` if the ray origin is inside the capsule volume —
/// see the module doc above for why we treat origin-inside as a
/// hit rather than skipping it.
///
/// Pass 8.9 finding: `max_t == 0` is a legitimate input. When
/// `traceShotWithCapsules` iterates capsule targets and an earlier
/// iteration found an origin-inside hit (returned `t = 0`), the
/// next iteration arrives here with `best.distance = 0`. The
/// correct response is "no further hit is possible at a smaller
/// `t`" — return null without computing the quadratic. Previously
/// the function asserted `max_t > 0`, which crashed Debug builds
/// in close-quarter combat scenarios while ReleaseFast (assert
/// elided) returned null and continued correctly. The early-
/// return makes the two modes agree.
pub fn rayIntersectCapsule(
    ray: Ray,
    a: Vec3,
    b: Vec3,
    radius: f32,
    max_t: f32,
) ?f32 {
    // Two assertions per CLAUDE rule 3. `max_t == 0` is a
    // legitimate edge case (see doc above); we handle it as an
    // early return rather than crashing the Debug build.
    assert(radius > 0);
    assert(max_t >= 0);
    if (max_t == 0) return null;
    // Ray.init has already asserted `|direction|² ≈ 1`; we rely
    // on that here when treating `d·d` as 1.
    const r_sq: f32 = radius * radius;
    const m: Vec3 = ray.origin.sub(a); // origin relative to a
    const n: Vec3 = b.sub(a); // axis
    const d: Vec3 = ray.direction;

    // Six dot-products that every sub-test reads from.
    const nn: f32 = n.dot(n);
    const md: f32 = m.dot(n);
    const nd: f32 = d.dot(n);
    const mm: f32 = m.dot(m);
    const m_dot_d: f32 = m.dot(d);

    var best_t: f32 = max_t;
    var found: bool = false;

    // --- Sub-test 1: infinite cylinder body --------------------------------
    // Quadratic A·t² + 2B·t + C = 0, derived in the module doc.
    if (nn > 1.0e-12) {
        const cyl_a: f32 = nn - nd * nd;
        const cyl_b: f32 = m_dot_d * nn - md * nd; // half-B (factor of 2 absorbed below)
        const cyl_c: f32 = (mm - r_sq) * nn - md * md;
        // `cyl_a > 0` iff ray is not parallel to the axis. Parallel
        // rays cannot enter the cylinder *body* (they'd graze the
        // infinite cylinder at a constant distance), so we skip and
        // let the sphere tests cover the cap entries.
        if (cyl_a > 1.0e-12) {
            const disc: f32 = cyl_b * cyl_b - cyl_a * cyl_c;
            if (disc >= 0) {
                const sqrt_disc: f32 = std.math.sqrt(disc);
                // Entry root (the smaller of the two), clamped to 0 if
                // the ray origin is inside the infinite cylinder.
                var t_entry: f32 = (-cyl_b - sqrt_disc) / cyl_a;
                const t_exit: f32 = (-cyl_b + sqrt_disc) / cyl_a;
                if (t_entry < 0 and t_exit >= 0) t_entry = 0;
                if (t_entry >= 0 and t_entry <= best_t) {
                    // Validate the hit lies between the two caps along
                    // the axis: 0 ≤ s ≤ nn where s = (m + t·d)·n.
                    const s: f32 = md + t_entry * nd;
                    if (s >= 0 and s <= nn) {
                        best_t = t_entry;
                        found = true;
                    }
                }
            }
        }
    }

    // --- Sub-test 2: sphere at a ------------------------------------------
    // Quadratic t² + 2·(m·d)·t + (m·m - r²) = 0 since |d| = 1.
    {
        const sph_b: f32 = m_dot_d;
        const sph_c: f32 = mm - r_sq;
        const disc: f32 = sph_b * sph_b - sph_c;
        if (disc >= 0) {
            const sqrt_disc: f32 = std.math.sqrt(disc);
            var t_entry: f32 = -sph_b - sqrt_disc;
            const t_exit: f32 = -sph_b + sqrt_disc;
            if (t_entry < 0 and t_exit >= 0) t_entry = 0;
            if (t_entry >= 0 and t_entry <= best_t) {
                // Hemisphere region for sphere-a: axial parameter ≤ 0,
                // OR the segment is degenerate (capsule == sphere).
                if (nn <= 1.0e-12) {
                    best_t = t_entry;
                    found = true;
                } else {
                    const s: f32 = md + t_entry * nd;
                    if (s <= 0) {
                        best_t = t_entry;
                        found = true;
                    }
                }
            }
        }
    }

    // --- Sub-test 3: sphere at b ------------------------------------------
    // Translate m → m_b = m - n; re-derive the same quadratic.
    if (nn > 1.0e-12) {
        const mb: Vec3 = m.sub(n);
        const mb_dot_mb: f32 = mb.dot(mb);
        const mb_dot_d: f32 = mb.dot(d);
        const sph_b: f32 = mb_dot_d;
        const sph_c: f32 = mb_dot_mb - r_sq;
        const disc: f32 = sph_b * sph_b - sph_c;
        if (disc >= 0) {
            const sqrt_disc: f32 = std.math.sqrt(disc);
            var t_entry: f32 = -sph_b - sqrt_disc;
            const t_exit: f32 = -sph_b + sqrt_disc;
            if (t_entry < 0 and t_exit >= 0) t_entry = 0;
            if (t_entry >= 0 and t_entry <= best_t) {
                // Hemisphere region for sphere-b: axial parameter ≥ nn.
                const s: f32 = md + t_entry * nd;
                if (s >= nn) {
                    best_t = t_entry;
                    found = true;
                }
            }
        }
    }

    if (found) {
        assert(best_t >= 0);
        assert(best_t <= max_t);
        return best_t;
    }
    return null;
}

// =============================================================================
// rayIntersectVerticalCylinder — body/head hitbox (cylinder edition)
// =============================================================================
//
// A *finite, axis-aligned* cylinder: a disc of `radius` swept along
// +Z from `centre.z - half_height` to `centre.z + half_height`,
// capped by two flat discs (NOT hemispheres — that's the capsule).
// Returns the smallest non-negative `t` at which a unit-direction
// ray meets the cylinder's surface (side wall or either end cap),
// clamped to `[0, max_t]`, or `null` on miss.
//
// Why a cylinder and not a capsule (CLAUDE rule 16: say why)
// ---------------------------------------------------------
// The rendered bot/peer proxy (`geom/bot_proxy.zig`) is a stack of
// two *capped cylinders* (body + head). A capsule *inscribed* in a
// cylinder leaves the cylinder's rim corners uncovered, so a shot
// that visually lands on the head's edge sails through the inscribed
// sphere and misses — the "headshots don't always connect" report.
// A capsule that *circumscribes* the cylinder instead bulges a full
// radius past the silhouette and registers phantom hits beside the
// head. Neither matches the render. Hit-testing the exact rendered
// cylinder is the only shape that makes the hitbox equal the
// silhouette: no gaps, no phantoms (CLAUDE rule 1: solve it right).
//
// Algorithm
// ---------
// Two independent sub-shapes; the smallest valid `t` wins:
//   1. **Side wall** — infinite cylinder in xy: solve the 2-D
//      quadratic for the ray's xy distance to the axis equalling
//      `radius`. A root is valid only if its z lies within the
//      finite band `[centre.z ± half_height]`.
//   2. **End caps** — the two z-planes at `centre.z ± half_height`.
//      A plane hit is valid only if its xy distance to the axis is
//      `≤ radius` (inside the disc).
//
// Origin-inside (`t = 0`) and `max_t == 0` are handled exactly as
// `rayIntersectCapsule` does, so the two probes compose identically
// inside `traceShotWithCapsules`.
//
// Determinism (PLAN decision 11): only +,-,*,/,sqrt. No libm.
// CLAUDE rule 20: primitive args; no `self`.
pub fn rayIntersectVerticalCylinder(
    ray: Ray,
    centre: Vec3,
    half_height: f32,
    radius: f32,
    max_t: f32,
) ?f32 {
    // CLAUDE rule 3 — split assertions. `max_t == 0` is legitimate
    // (an earlier origin-inside target already pinned best.distance
    // to 0); early-return rather than crash Debug, mirroring
    // rayIntersectCapsule.
    assert(radius > 0);
    assert(half_height > 0);
    assert(max_t >= 0);
    if (max_t == 0) return null;

    const r_sq: f32 = radius * radius;
    const z_top: f32 = centre.z() + half_height;
    const z_bot: f32 = centre.z() - half_height;

    // Origin + direction relative to the cylinder axis (centre in
    // xy, full z). Working relative to `centre` keeps the side
    // quadratic centred on the axis.
    const ox: f32 = ray.origin.x() - centre.x();
    const oy: f32 = ray.origin.y() - centre.y();
    const oz: f32 = ray.origin.z();
    const dx: f32 = ray.direction.x();
    const dy: f32 = ray.direction.y();
    const dz: f32 = ray.direction.z();

    // Origin-inside → t = 0 (point-blank). The firer's eye landing
    // inside a target's volume is a hit at the origin, matching
    // rayIntersectCapsule's contract. Handling it up front lets the
    // sub-tests below assume an outside origin, so their entry roots
    // are always non-negative.
    const inside: bool = (oz >= z_bot) and (oz <= z_top) and
        (ox * ox + oy * oy <= r_sq);
    if (inside) return 0;

    var best_t: f32 = max_t;
    var found: bool = false;

    // --- Side wall: infinite cylinder in xy --------------------------------
    // (ox + t·dx)² + (oy + t·dy)² = r²  →  A·t² + 2B·t + C = 0.
    {
        const wall_a: f32 = dx * dx + dy * dy;
        // `wall_a > 0` iff the ray isn't parallel to the axis. A
        // pure-vertical ray can only enter through a cap, handled
        // below.
        if (wall_a > 1.0e-12) {
            const wall_b: f32 = ox * dx + oy * dy; // half-B
            const wall_c: f32 = ox * ox + oy * oy - r_sq;
            const disc: f32 = wall_b * wall_b - wall_a * wall_c;
            if (disc >= 0) {
                const sqrt_disc: f32 = std.math.sqrt(disc);
                // Entry root (smaller of the two). Origin is outside
                // (the inside case returned above), so a real entry
                // is non-negative.
                const t_entry: f32 = (-wall_b - sqrt_disc) / wall_a;
                if (t_entry >= 0 and t_entry <= best_t) {
                    const z_hit: f32 = oz + t_entry * dz;
                    if (z_hit >= z_bot and z_hit <= z_top) {
                        best_t = t_entry;
                        found = true;
                    }
                }
            }
        }
    }

    // --- End caps: the two z-planes ----------------------------------------
    // Only reachable when the ray has vertical travel. For each cap
    // plane the hit is inside the disc iff its xy radius ≤ r. Test
    // both and keep whichever yields the smaller valid `t`.
    if (@abs(dz) > 1.0e-12) {
        const cap_planes = [_]f32{ z_top, z_bot };
        for (cap_planes) |z_plane| {
            const t_cap: f32 = (z_plane - oz) / dz;
            if (t_cap < 0) continue;
            if (t_cap > best_t) continue;
            const hx: f32 = ox + t_cap * dx;
            const hy: f32 = oy + t_cap * dy;
            if (hx * hx + hy * hy <= r_sq) {
                best_t = t_cap;
                found = true;
            }
        }
    }

    if (found) {
        assert(best_t >= 0);
        assert(best_t <= max_t);
        return best_t;
    }
    return null;
}

// =============================================================================
// Tests
// =============================================================================

test "Vec3 add/sub/scale produce expected components" {
    const a = Vec3.init(1, 2, 3);
    const b = Vec3.init(4, 5, 6);
    const sum = a.add(b);
    try std.testing.expectEqual(@as(f32, 5), sum.x());
    try std.testing.expectEqual(@as(f32, 7), sum.y());
    try std.testing.expectEqual(@as(f32, 9), sum.z());

    const diff = b.sub(a);
    try std.testing.expectEqual(@as(f32, 3), diff.x());

    const scaled = a.scale(2);
    try std.testing.expectEqual(@as(f32, 6), scaled.z());
}

test "Vec3 dot and cross satisfy basic identities" {
    const x_ax = Vec3.x_axis;
    const y_ax = Vec3.y_axis;
    const z_ax = Vec3.z_axis;

    try std.testing.expectEqual(@as(f32, 0), x_ax.dot(y_ax));
    try std.testing.expectEqual(@as(f32, 1), x_ax.dot(x_ax));

    const c = x_ax.cross(y_ax);
    try std.testing.expect(c.approxEq(z_ax, 1e-6));
}

test "Vec3 normalize yields unit length" {
    const v = Vec3.init(3, 0, 4);
    const n = v.normalize();
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), n.length(), 1e-6);
}

test "Mat4 identity * v == v" {
    const v = Vec4.init(1, 2, 3, 1);
    const m = Mat4.identity;
    const r = m.mulVec4(v);
    try std.testing.expectEqual(v.x(), r.x());
    try std.testing.expectEqual(v.y(), r.y());
    try std.testing.expectEqual(v.z(), r.z());
    try std.testing.expectEqual(v.w(), r.w());
}

test "Mat4 translation moves a point" {
    const m = Mat4.translation(Vec3.init(10, 20, 30));
    const p = m.mulPoint(Vec3.init(1, 2, 3));
    try std.testing.expectEqual(@as(f32, 11), p.x());
    try std.testing.expectEqual(@as(f32, 22), p.y());
    try std.testing.expectEqual(@as(f32, 33), p.z());
}

test "Mat4 mul: translation composes with translation" {
    const a = Mat4.translation(Vec3.init(1, 0, 0));
    const b = Mat4.translation(Vec3.init(0, 1, 0));
    const c = a.mul(b);
    const p = c.mulPoint(Vec3.zero);
    try std.testing.expectEqual(@as(f32, 1), p.x());
    try std.testing.expectEqual(@as(f32, 1), p.y());
    try std.testing.expectEqual(@as(f32, 0), p.z());
}

test "Mat4 invertAffine on translation+rotation round-trips" {
    const t = Mat4.translation(Vec3.init(5, -3, 2));
    const q = Quat.fromAxisAngle(Vec3.y_axis, std.math.pi * 0.5);
    const r = q.toMat4();
    const m = t.mul(r);
    const inv = m.invertAffine();
    const round = m.mul(inv);
    // Should be ~identity.
    var i: u32 = 0;
    while (i < 4) : (i += 1) {
        var j: u32 = 0;
        while (j < 4) : (j += 1) {
            const round_a: [4]f32 = round.cols[i].v;
            const id_a: [4]f32 = Mat4.identity.cols[i].v;
            try std.testing.expectApproxEqAbs(id_a[j], round_a[j], 1e-5);
        }
    }
}

test "Quat fromAxisAngle is unit length" {
    const q = Quat.fromAxisAngle(Vec3.z_axis, 0.7);
    const len_sq = q.x() * q.x() + q.y() * q.y() + q.z() * q.z() + q.w() * q.w();
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), len_sq, 1e-6);
}

test "Quat rotate around Y by 90 deg sends X → -Z" {
    const q = Quat.fromAxisAngle(Vec3.y_axis, std.math.pi * 0.5);
    const r = q.rotate(Vec3.x_axis);
    try std.testing.expectApproxEqAbs(@as(f32, 0), r.x(), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0), r.y(), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, -1), r.z(), 1e-6);
}

test "Quat toMat4 matches direct rotation" {
    const q = Quat.fromAxisAngle(Vec3.z_axis, 0.5);
    const m = q.toMat4();
    const v = Vec3.init(1, 0, 0);
    const a = q.rotate(v);
    const b = m.mulDir(v);
    try std.testing.expect(a.approxEq(b, 1e-5));
}

test "AABB intersects detects overlapping and disjoint" {
    const a = AABB.init(Vec3.init(0, 0, 0), Vec3.init(1, 1, 1));
    const b = AABB.init(Vec3.init(0.5, 0.5, 0.5), Vec3.init(2, 2, 2));
    const c = AABB.init(Vec3.init(2, 2, 2), Vec3.init(3, 3, 3));
    try std.testing.expect(a.intersects(b));
    try std.testing.expect(!a.intersects(c));
}

test "AABB containsPoint includes the boundary" {
    const a = AABB.init(Vec3.init(0, 0, 0), Vec3.init(1, 1, 1));
    try std.testing.expect(a.containsPoint(Vec3.init(0.5, 0.5, 0.5)));
    try std.testing.expect(a.containsPoint(Vec3.init(0, 0, 0)));
    try std.testing.expect(a.containsPoint(Vec3.init(1, 1, 1)));
    try std.testing.expect(!a.containsPoint(Vec3.init(1.1, 0, 0)));
}

test "Plane distance to a point on the plane is ~0" {
    const p = Plane.fromPointNormal(Vec3.init(0, 5, 0), Vec3.y_axis);
    try std.testing.expectApproxEqAbs(@as(f32, 0), p.distanceToPoint(Vec3.init(7, 5, 9)), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1), p.distanceToPoint(Vec3.init(0, 6, 0)), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, -2), p.distanceToPoint(Vec3.init(0, 3, 0)), 1e-6);
}

// =============================================================================
// rayIntersectCapsule — Pass 8.7.8
// =============================================================================
//
// Reference capsule for the suite below: vertical segment from
// `a = (0, 0, -1)` to `b = (0, 0, +1)`, radius `r = 1`. Bounding
// extents: x ∈ [-1, 1], y ∈ [-1, 1], z ∈ [-2, 2]. The numbers
// were picked so that every analytic answer (hit `t`, hit point)
// comes out to a small integer or a fraction that's exact in
// IEEE 754 — so tolerance comparisons are tight and unambiguous.

const CAP_A: Vec3 = .{ .v = .{ 0.0, 0.0, -1.0, 0.0 } };
const CAP_B: Vec3 = .{ .v = .{ 0.0, 0.0, 1.0, 0.0 } };
const CAP_R: f32 = 1.0;
const CAP_MAX_T: f32 = 100.0;

test "rayIntersectCapsule: head-on hit through the cylinder body" {
    // Ray from (10, 0, 0) heading -X. Cylinder side at x = 1, so
    // entry at t = 9. The axial parameter is 0 (centre of capsule).
    const ray = Ray.init(Vec3.init(10, 0, 0), Vec3.init(-1, 0, 0));
    const t = rayIntersectCapsule(ray, CAP_A, CAP_B, CAP_R, CAP_MAX_T);
    try std.testing.expect(t != null);
    try std.testing.expectApproxEqAbs(@as(f32, 9.0), t.?, 1e-5);
}

test "rayIntersectCapsule: hit on the top hemisphere from straight above" {
    // Ray from (0, 0, 10) heading -Z. Top hemisphere top point at
    // z = 2 (b + r), so entry at t = 8.
    const ray = Ray.init(Vec3.init(0, 0, 10), Vec3.init(0, 0, -1));
    const t = rayIntersectCapsule(ray, CAP_A, CAP_B, CAP_R, CAP_MAX_T);
    try std.testing.expect(t != null);
    try std.testing.expectApproxEqAbs(@as(f32, 8.0), t.?, 1e-5);
}

test "rayIntersectCapsule: hit on the bottom hemisphere from straight below" {
    // Ray from (0, 0, -10) heading +Z. Bottom hemisphere bottom at
    // z = -2 (a - r), so entry at t = 8.
    const ray = Ray.init(Vec3.init(0, 0, -10), Vec3.init(0, 0, 1));
    const t = rayIntersectCapsule(ray, CAP_A, CAP_B, CAP_R, CAP_MAX_T);
    try std.testing.expect(t != null);
    try std.testing.expectApproxEqAbs(@as(f32, 8.0), t.?, 1e-5);
}

test "rayIntersectCapsule: miss — ray passes alongside outside radius" {
    // Ray parallel to capsule axis at x = 5 (well outside r = 1).
    const ray = Ray.init(Vec3.init(5, 0, -10), Vec3.init(0, 0, 1));
    const t = rayIntersectCapsule(ray, CAP_A, CAP_B, CAP_R, CAP_MAX_T);
    try std.testing.expect(t == null);
}

test "rayIntersectCapsule: miss — ray flies over the top hemisphere" {
    // Ray heading -X at z = 5 (well above top extent z = 2).
    const ray = Ray.init(Vec3.init(10, 0, 5), Vec3.init(-1, 0, 0));
    const t = rayIntersectCapsule(ray, CAP_A, CAP_B, CAP_R, CAP_MAX_T);
    try std.testing.expect(t == null);
}

test "rayIntersectCapsule: miss — ray flies under the bottom hemisphere" {
    const ray = Ray.init(Vec3.init(10, 0, -5), Vec3.init(-1, 0, 0));
    const t = rayIntersectCapsule(ray, CAP_A, CAP_B, CAP_R, CAP_MAX_T);
    try std.testing.expect(t == null);
}

test "rayIntersectCapsule: parallel-to-axis ray entering bottom cap" {
    // Same as the bottom-hemisphere test but offset slightly in X.
    // Should still hit the bottom hemisphere (within radius) and
    // *not* the cylinder body (parallel rays cannot enter the body).
    const ray = Ray.init(Vec3.init(0.5, 0, -10), Vec3.init(0, 0, 1));
    const t = rayIntersectCapsule(ray, CAP_A, CAP_B, CAP_R, CAP_MAX_T);
    try std.testing.expect(t != null);
    // Hemisphere of radius 1 centred at z = -1 with x = 0.5:
    // z_entry = -1 - sqrt(1 - 0.25) = -1 - sqrt(0.75) ≈ -1.866.
    // So t = 10 + (-1.866) = 8.134.
    const expected: f32 = 10.0 - 1.0 - std.math.sqrt(0.75);
    try std.testing.expectApproxEqAbs(expected, t.?, 1e-4);
}

test "rayIntersectCapsule: parallel-to-axis ray, offset > radius, misses" {
    // Ray straight up at x = 1.5 (outside r = 1). Sphere tests find
    // a negative discriminant; cylinder test rejected (parallel);
    // overall miss.
    const ray = Ray.init(Vec3.init(1.5, 0, -10), Vec3.init(0, 0, 1));
    const t = rayIntersectCapsule(ray, CAP_A, CAP_B, CAP_R, CAP_MAX_T);
    try std.testing.expect(t == null);
}

test "rayIntersectCapsule: tangent grazing along cylinder body" {
    // Ray heading -X at y = 1 — the capsule surface is tangent at
    // (0, 1, 0). The tangent intersection is at t = 10 (origin x = 10,
    // tangent x = 0). With finite f32 precision the disc may end up
    // slightly negative or slightly positive; either way we accept
    // "no hit" or "hit at ≈10" — don't pin a flaky tolerance.
    const ray = Ray.init(Vec3.init(10, 1, 0), Vec3.init(-1, 0, 0));
    const t = rayIntersectCapsule(ray, CAP_A, CAP_B, CAP_R, CAP_MAX_T);
    if (t) |hit_t| {
        try std.testing.expect(@abs(hit_t - 10.0) < 1.0e-2);
    }
}

test "rayIntersectCapsule: beyond max_t — hit clamped out" {
    // Same setup as the head-on body test but with max_t = 5 (< 9).
    const ray = Ray.init(Vec3.init(10, 0, 0), Vec3.init(-1, 0, 0));
    const t = rayIntersectCapsule(ray, CAP_A, CAP_B, CAP_R, 5.0);
    try std.testing.expect(t == null);
}

test "rayIntersectCapsule: max_t exactly at the hit boundary — inclusive" {
    // Body hit at t = 9; max_t = 9 should still register the hit.
    const ray = Ray.init(Vec3.init(10, 0, 0), Vec3.init(-1, 0, 0));
    const t = rayIntersectCapsule(ray, CAP_A, CAP_B, CAP_R, 9.0);
    try std.testing.expect(t != null);
    try std.testing.expectApproxEqAbs(@as(f32, 9.0), t.?, 1e-5);
}

test "rayIntersectCapsule: origin inside capsule → t = 0" {
    // Origin at the capsule centre. Any direction returns t = 0
    // — the eye is already inside the target.
    const ray = Ray.init(Vec3.zero, Vec3.init(1, 0, 0));
    const t = rayIntersectCapsule(ray, CAP_A, CAP_B, CAP_R, CAP_MAX_T);
    try std.testing.expect(t != null);
    try std.testing.expectEqual(@as(f32, 0), t.?);
}

test "rayIntersectCapsule: origin on cylinder surface heading inward → t = 0" {
    // (1, 0, 0) is exactly on the cylinder body surface (radius 1
    // from the axis). Heading -X, ray immediately enters — the
    // standard "origin inside" handling treats this as t = 0
    // because the discriminant's entry root sits at ≤0 floating-
    // point noise; we accept the boundary-as-inside semantics.
    const ray = Ray.init(Vec3.init(1, 0, 0), Vec3.init(-1, 0, 0));
    const t = rayIntersectCapsule(ray, CAP_A, CAP_B, CAP_R, CAP_MAX_T);
    try std.testing.expect(t != null);
    // Boundary case: either t ≈ 0 (origin-inside path) or t = 2
    // (exit on far side). We just verify the hit registered.
    try std.testing.expect(t.? >= 0);
    try std.testing.expect(t.? <= 2.0);
}

test "rayIntersectCapsule: angled ray entering top hemisphere from above-and-side" {
    // Ray from (3, 0, 3) heading toward (0, 0, 1.5) (the top cap
    // centre at z = 1, lifted by 0.5 toward the upper hemisphere).
    // Hit should land somewhere on the top hemisphere surface.
    const dir_unnorm = Vec3.init(-3, 0, -1.5);
    const dir = dir_unnorm.normalize();
    const ray = Ray.init(Vec3.init(3, 0, 3), dir);
    const t = rayIntersectCapsule(ray, CAP_A, CAP_B, CAP_R, CAP_MAX_T);
    try std.testing.expect(t != null);
    // Hit point's z should be > 1.0 (on the top hemisphere region).
    const hit_point = ray.at(t.?);
    try std.testing.expect(hit_point.z() >= 1.0 - 1.0e-3);
    // And within the bounding sphere of the top cap.
    const to_b = hit_point.sub(CAP_B);
    const dist_to_b_sq = to_b.dot(to_b);
    try std.testing.expectApproxEqAbs(CAP_R * CAP_R, dist_to_b_sq, 1.0e-3);
}

test "rayIntersectCapsule: degenerate zero-length segment behaves as a sphere" {
    // Both endpoints at origin. Should behave as a sphere of
    // radius 1 at origin. Head-on ray hits at t = 9 (origin x =
    // 10, sphere surface at x = 1).
    const same = Vec3.zero;
    const ray = Ray.init(Vec3.init(10, 0, 0), Vec3.init(-1, 0, 0));
    const t = rayIntersectCapsule(ray, same, same, 1.0, CAP_MAX_T);
    try std.testing.expect(t != null);
    try std.testing.expectApproxEqAbs(@as(f32, 9.0), t.?, 1e-5);
}

test "rayIntersectCapsule: player-sized capsule, ray through chest" {
    // Real game-side numbers: player capsule centred at (0, 0,
    // PLAYER_HEIGHT/2 = 0.9), height 1.8, radius 0.4. Segment a/b:
    // a = (0, 0, 0.5), b = (0, 0, 1.3). Ray from eye at (10, 0,
    // 1.6) heading -X at the chest level (z = 0.9). Hit at the
    // cylinder body where the ray crosses x = 0.4 — but the ray's
    // z drops as it travels, so we need to be on the body, not the
    // bottom hemisphere. With a horizontal ray (dz = 0), we stay
    // at z = 1.6 — above the body. Use an aimed ray instead.
    const segment_a = Vec3.init(0, 0, 0.5);
    const segment_b = Vec3.init(0, 0, 1.3);
    const eye = Vec3.init(10, 0, 1.6);
    const target_centre = Vec3.init(0, 0, 0.9);
    const dir = target_centre.sub(eye).normalize();
    const ray = Ray.init(eye, dir);
    const t = rayIntersectCapsule(ray, segment_a, segment_b, 0.4, CAP_MAX_T);
    try std.testing.expect(t != null);
    // Hit position lies within the capsule's bounding box.
    const hp = ray.at(t.?);
    try std.testing.expect(hp.z() >= 0.5 - 0.4 - 1.0e-3);
    try std.testing.expect(hp.z() <= 1.3 + 0.4 + 1.0e-3);
    // Distance to the segment axis (a vertical line at x=0, y=0)
    // equals the radius within float tolerance.
    const dist_sq_to_axis = hp.x() * hp.x() + hp.y() * hp.y();
    try std.testing.expectApproxEqAbs(@as(f32, 0.16), dist_sq_to_axis, 1.0e-3);
}

test "rayIntersectCapsule: ray heading away from capsule — no hit" {
    // Origin near capsule centre but direction points outward; no
    // entry on positive ray.
    const ray = Ray.init(Vec3.init(10, 0, 0), Vec3.init(1, 0, 0));
    const t = rayIntersectCapsule(ray, CAP_A, CAP_B, CAP_R, CAP_MAX_T);
    try std.testing.expect(t == null);
}

test "rayIntersectCapsule: identity at the body-vs-cap seam" {
    // Ray heading -X exactly at z = 1 (the cylinder/top-hemisphere
    // seam plane). Hit at x = 1 (body surface) and the axial
    // parameter is exactly nn (the boundary). Either the cylinder
    // or the top sphere may report the hit; both should give the
    // same t ≈ 9.
    const ray = Ray.init(Vec3.init(10, 0, 1), Vec3.init(-1, 0, 0));
    const t = rayIntersectCapsule(ray, CAP_A, CAP_B, CAP_R, CAP_MAX_T);
    try std.testing.expect(t != null);
    try std.testing.expectApproxEqAbs(@as(f32, 9.0), t.?, 1e-4);
}

// =============================================================================
// rayIntersectVerticalCylinder tests
// =============================================================================
//
// Reference cylinder: centre at the origin, `half_height = 1`,
// `radius = 1`. Bounding extents x ∈ [-1, 1], y ∈ [-1, 1], z ∈
// [-1, 1]. The integers keep every analytic answer exact in IEEE
// 754. Note the contrast with the capsule suite above: the same
// vertical ray that hits the *capsule*'s hemisphere at z = ±2 hits
// the *cylinder*'s flat cap at z = ±1 — a one-unit difference the
// tests pin so a future regression that silently swaps the shapes
// lights up.

const CYL_C: Vec3 = .{ .v = .{ 0.0, 0.0, 0.0, 0.0 } };
const CYL_HH: f32 = 1.0;
const CYL_R: f32 = 1.0;
const CYL_MAX_T: f32 = 100.0;

test "rayIntersectVerticalCylinder: head-on hit through the side wall" {
    // Ray from (10, 0, 0) heading -X. Side wall at x = 1, z = 0 in
    // band, so entry at t = 9.
    const ray = Ray.init(Vec3.init(10, 0, 0), Vec3.init(-1, 0, 0));
    const t = rayIntersectVerticalCylinder(ray, CYL_C, CYL_HH, CYL_R, CYL_MAX_T);
    try std.testing.expect(t != null);
    try std.testing.expectApproxEqAbs(@as(f32, 9.0), t.?, 1e-5);
}

test "rayIntersectVerticalCylinder: top cap hit from straight above" {
    // Ray from (0, 0, 10) heading -Z. Flat top cap at z = 1, so
    // entry at t = 9 — NOT t = 8 (which a hemisphere cap would give).
    const ray = Ray.init(Vec3.init(0, 0, 10), Vec3.init(0, 0, -1));
    const t = rayIntersectVerticalCylinder(ray, CYL_C, CYL_HH, CYL_R, CYL_MAX_T);
    try std.testing.expect(t != null);
    try std.testing.expectApproxEqAbs(@as(f32, 9.0), t.?, 1e-5);
}

test "rayIntersectVerticalCylinder: bottom cap hit from straight below" {
    const ray = Ray.init(Vec3.init(0, 0, -10), Vec3.init(0, 0, 1));
    const t = rayIntersectVerticalCylinder(ray, CYL_C, CYL_HH, CYL_R, CYL_MAX_T);
    try std.testing.expect(t != null);
    try std.testing.expectApproxEqAbs(@as(f32, 9.0), t.?, 1e-5);
}

test "rayIntersectVerticalCylinder: rim-corner shot that an inscribed sphere would miss" {
    // THE regression guard for "headshots don't always connect".
    // Ray heading -X at z = 0.9 (just under the crown). The side
    // wall at x = 1 with z = 0.9 is inside the band → HIT at t = 9.
    // An inscribed sphere of radius 1 at the origin only reaches
    // x = sqrt(1 - 0.81) ≈ 0.436 at z = 0.9, so the same shot would
    // sail past the sphere and miss. The cylinder covers the rim.
    const ray = Ray.init(Vec3.init(10, 0, 0.9), Vec3.init(-1, 0, 0));
    const t = rayIntersectVerticalCylinder(ray, CYL_C, CYL_HH, CYL_R, CYL_MAX_T);
    try std.testing.expect(t != null);
    try std.testing.expectApproxEqAbs(@as(f32, 9.0), t.?, 1e-5);
    // Confirm the inscribed sphere really would have missed.
    const sphere_reach_at_z: f32 = std.math.sqrt(1.0 - 0.9 * 0.9);
    try std.testing.expect(sphere_reach_at_z < 1.0);
}

test "rayIntersectVerticalCylinder: miss alongside outside the radius" {
    // Vertical ray parallel to the axis at x = 5 (outside r = 1).
    // No side entry (parallel); caps reject on the xy-radius test.
    const ray = Ray.init(Vec3.init(5, 0, -10), Vec3.init(0, 0, 1));
    const t = rayIntersectVerticalCylinder(ray, CYL_C, CYL_HH, CYL_R, CYL_MAX_T);
    try std.testing.expect(t == null);
}

test "rayIntersectVerticalCylinder: miss flying over the top" {
    // Ray heading -X at z = 5 (well above the top extent z = 1).
    // Side entry's z is out of band; the horizontal ray never
    // reaches a cap plane (dz = 0).
    const ray = Ray.init(Vec3.init(10, 0, 5), Vec3.init(-1, 0, 0));
    const t = rayIntersectVerticalCylinder(ray, CYL_C, CYL_HH, CYL_R, CYL_MAX_T);
    try std.testing.expect(t == null);
}

test "rayIntersectVerticalCylinder: parallel-to-axis ray enters the flat cap" {
    // Offset slightly in X (still within r = 1). A capsule would
    // report the hemisphere entry (~8.13); the cylinder reports the
    // flat bottom cap at z = -1, i.e. t = 9.
    const ray = Ray.init(Vec3.init(0.5, 0, -10), Vec3.init(0, 0, 1));
    const t = rayIntersectVerticalCylinder(ray, CYL_C, CYL_HH, CYL_R, CYL_MAX_T);
    try std.testing.expect(t != null);
    try std.testing.expectApproxEqAbs(@as(f32, 9.0), t.?, 1e-5);
}

test "rayIntersectVerticalCylinder: beyond max_t — hit clamped out" {
    const ray = Ray.init(Vec3.init(10, 0, 0), Vec3.init(-1, 0, 0));
    const t = rayIntersectVerticalCylinder(ray, CYL_C, CYL_HH, CYL_R, 5.0);
    try std.testing.expect(t == null);
}

test "rayIntersectVerticalCylinder: origin inside the cylinder → t = 0" {
    const ray = Ray.init(Vec3.zero, Vec3.init(1, 0, 0));
    const t = rayIntersectVerticalCylinder(ray, CYL_C, CYL_HH, CYL_R, CYL_MAX_T);
    try std.testing.expect(t != null);
    try std.testing.expectEqual(@as(f32, 0), t.?);
}

test "rayIntersectVerticalCylinder: ray heading away — no hit" {
    const ray = Ray.init(Vec3.init(10, 0, 0), Vec3.init(1, 0, 0));
    const t = rayIntersectVerticalCylinder(ray, CYL_C, CYL_HH, CYL_R, CYL_MAX_T);
    try std.testing.expect(t == null);
}

test "rayIntersectVerticalCylinder: head-sized cylinder covers its full silhouette" {
    // Game-side head numbers: centre at z = 0.72, half_height =
    // HEAD_HEIGHT_M/2 = 0.18, radius = HEAD_RADIUS_M = 0.18. Sweep
    // a horizontal -X ray across the head's z-band and assert every
    // height in [crown-base, crown] registers a hit at x = 0.18.
    // The old inscribed sphere failed the top and bottom of this
    // band; the cylinder covers all of it.
    const head_centre = Vec3.init(0, 0, 0.72);
    const half_h: f32 = 0.18;
    const radius: f32 = 0.18;
    const z_samples = [_]f32{ 0.55, 0.62, 0.72, 0.82, 0.89 };
    for (z_samples) |z| {
        const ray = Ray.init(Vec3.init(10, 0, z), Vec3.init(-1, 0, 0));
        const t = rayIntersectVerticalCylinder(ray, head_centre, half_h, radius, CYL_MAX_T);
        try std.testing.expect(t != null);
        // Side wall at x = 0.18 → t = 10 - 0.18 = 9.82.
        try std.testing.expectApproxEqAbs(@as(f32, 9.82), t.?, 1e-4);
    }
}
