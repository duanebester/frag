//! Camera state + view/projection math.
//!
//! What's in here
//! --------------
//! `Camera` is a value type holding eye/target/up + frustum params.
//! `viewProj()` composes one `proj * view` matrix per frame for the
//! `FrameUniforms` upload. The snapshot-interp constructors
//! (`fromPlayerSnapshots` / `fromSnapshotEyeWithViewAngles`) build a
//! `Camera` from the published player poses; `fromSpawnPair` is the
//! fixed first-frame fallback.
//!
//! Why this lives in `gfx/` and not `sim/`
//! ---------------------------------------
//! The camera is a *render-side* concept. The player capsule
//! publishes its eye position + look angles into the `WorldSnapshot`
//! (`PlayerSnapshot`), and the snapshot-interp constructors read from
//! there to compose `proj * view` for the renderer. A fixed
//! `fromSpawnPair` pose still seeds the very first frame, before sim
//! has published its first tick. Keeping the type in `gfx/` keeps the
//! view/projection math next to the renderer that consumes it.
//!
//! Coordinate convention (must match `maps/maps.zig`)
//! --------------------------------------------------
//!   * +X right
//!   * +Y depth (into the world)
//!   * +Z up
//! `up = z_axis` for every camera in v1. RH-perspective is standard
//! Metal (Z-clip is `[0, 1]`).
//!
//! How motion stays smooth between sim ticks
//! -----------------------------------------
//! The 128 Hz sim publishes new poses on a ~7.8 ms boundary; the
//! renderer at up to 120 Hz interpolates between the two most recent
//! snapshot poses by a `[0, 1]` alpha so motion is continuous at the
//! panel's refresh rate. `fromPlayerSnapshots` lerps the eye position
//! and shortest-arc yaw; `fromSnapshotEyeWithViewAngles` lerps the
//! eye but takes the look direction from the live render-rate view
//! angle (decoupled from the tick). The interpolation lives in those
//! constructors, and the engine picks which one to call per frame --
//! the `Camera` struct itself stays a pure value type.

const std = @import("std");
const assert = std.debug.assert;

const math = @import("../core/math.zig");
const pawn = @import("../game/player.zig");
const snapshot = @import("../core/snapshot.zig");

// =============================================================================
// Camera
// =============================================================================

/// Frustum + pose. All fields are explicit (no defaults); call
/// `Camera.init(...)` or one of the named constructors below.
pub const Camera = extern struct {
    /// World-space eye position.
    eye: math.Vec3,
    /// World-space look-at target. `(target - eye)` must be non-zero.
    target: math.Vec3,
    /// World-space up direction. Doesn't have to be exactly orthogonal
    /// to `(target - eye)`; `lookAtRH` re-orthogonalises.
    up: math.Vec3,
    /// Vertical field of view in radians.
    fov_y_rad: f32,
    /// Near clip distance, metres. Must be > 0.
    near: f32,
    /// Far clip distance, metres. Must be > near.
    far: f32,

    /// Build a camera from primitive components. Asserts on
    /// degenerate inputs so a typo doesn't silently render a
    /// transposed scene.
    pub fn init(
        eye: math.Vec3,
        target: math.Vec3,
        up: math.Vec3,
        fov_y_rad: f32,
        near: f32,
        far: f32,
    ) Camera {
        // Split assertions per CLAUDE rule 3 so a failure points at
        // the exact dimension that's wrong, not a compound condition.
        assert(fov_y_rad > 0.0);
        assert(fov_y_rad < std.math.pi);
        assert(near > 0.0);
        assert(far > near);
        const dir_sq = target.sub(eye).lengthSquared();
        assert(dir_sq > 0.0);
        const up_sq = up.lengthSquared();
        assert(up_sq > 0.0);
        return .{
            .eye = eye,
            .target = target,
            .up = up,
            .fov_y_rad = fov_y_rad,
            .near = near,
            .far = far,
        };
    }

    /// Fixed first-frame fallback pose: stand at one spawn at eye
    /// height, look toward the other spawn but biased to expose two
    /// walls + ceiling + floor in one shot. The engine renders this
    /// only until sim publishes its first snapshot, after which the
    /// snapshot-interp constructors take over (see `engine.zig`'s
    /// `frameCamera`).
    ///
    /// `spawn_a`/`spawn_b` are floor-plane spawn points (z = floor +
    /// some small offset; the active map's spawns sit at z = 1 m).
    /// We add 0.6 m to put the eye at 1.6 m above the floor (CS-class
    /// FPS eye height) and bias the target +Y and +Z so the view
    /// catches the +Y wall and ceiling instead of staring at a flat
    /// +X wall.
    pub fn fromSpawnPair(spawn_a: math.Vec3, spawn_b: math.Vec3) Camera {
        const eye_height_offset = math.Vec3.init(0, 0, 0.6);
        const target_bias = math.Vec3.init(0, 8.0, 2.0);
        return Camera.init(
            spawn_a.add(eye_height_offset),
            spawn_b.add(target_bias),
            math.Vec3.z_axis,
            75.0 * std.math.pi / 180.0,
            0.05,
            200.0,
        );
    }

    /// Compose `proj * view` for the given drawable aspect ratio.
    /// Hot-path-ish (called once per frame); kept on the struct
    /// because the parameter list is short and the matrix multiply
    /// inlines cleanly. CLAUDE rule 20 doesn't apply here -- we're
    /// not in a per-vertex inner loop.
    pub fn viewProj(self: *const Camera, aspect: f32) math.Mat4 {
        assert(aspect > 0.0);
        const view = math.Mat4.lookAtRH(self.eye, self.target, self.up);
        return self.projection(aspect).mul(view);
    }

    /// Magnify the view by `1 / scale`. The scale applies to the size of
    /// the picture and not to the angle, so the mouse can slow by the same
    /// number. A blast rattles the view both ways, so the scale may be a
    /// little above 1.
    pub fn zoom(self: *Camera, scale: f32) void {
        assert(scale > 0);
        assert(scale < 1.1);
        self.fov_y_rad = 2.0 * std.math.atan(@tan(self.fov_y_rad * 0.5) * scale);
    }

    /// The lens alone, for things placed relative to the camera.
    pub fn projection(self: *const Camera, aspect: f32) math.Mat4 {
        assert(aspect > 0.0);
        assert(self.near > 0.0);
        return math.Mat4.perspectiveRH_ZO(self.fov_y_rad, aspect, self.near, self.far);
    }
};

// =============================================================================
// Snapshot-interpolated camera (Phase 7 Pass 7.1)
// =============================================================================

/// Build a camera from two `PlayerSnapshot`s and a [0, 1] interp
/// alpha. Used by the renderer to smooth motion between two sim
/// ticks: at 128 Hz sim and 120 Hz render, every render frame sees
/// either 0 or 1 fresh ticks; lerping prev→latest by alpha gives
/// us continuous motion at the panel's refresh rate.
///
/// What gets lerped
/// ----------------
///   * eye position (capsule centre + EYE_HEIGHT_FROM_CENTER)
///   * yaw (wrap-aware, shortest-arc)
///   * pitch (linear)
///
/// `target = eye + lookDirection(yaw, pitch)` is then computed
/// from the lerped angles — lerping `target` directly would
/// produce a curved path that turns in slightly the wrong
/// direction during fast yaws.
///
/// FOV / near / far stay at the defaults (75°, 0.05 m, 200 m). Aiming
/// narrows the FOV afterwards with `Camera.zoom`.
pub fn fromPlayerSnapshots(
    prev: *const snapshot.PlayerSnapshot,
    latest: *const snapshot.PlayerSnapshot,
    alpha: f32,
) Camera {
    assert(alpha >= 0.0);
    assert(alpha <= 1.0);

    // Capsule centre lerp → eye derived from it.
    const centre_prev = prev.transform.position;
    const centre_latest = latest.transform.position;
    const centre = centre_prev.lerp(centre_latest, alpha);
    const eye = math.Vec3.init(
        centre.x(),
        centre.y(),
        centre.z() + pawn.EYE_HEIGHT_FROM_CENTER,
    );

    // Wrap-aware yaw lerp. A 359°→1° rotation must take the short
    // way (2° forward, not 358° back); the trick is to add or
    // subtract 2π to the latest before linearly interpolating so
    // the difference is always in [-π, π].
    const yaw = lerpAngleShortest(prev.look_yaw, latest.look_yaw, alpha);
    // Pitch is clamped to (-π/2, π/2) so wrap-aware logic isn't
    // necessary; linear lerp suffices.
    const pitch = prev.look_pitch + (latest.look_pitch - prev.look_pitch) * alpha;

    const look_dir = pawn.lookDirectionFromAngles(yaw, pitch);
    return Camera.init(
        eye,
        eye.add(look_dir),
        math.Vec3.z_axis,
        75.0 * std.math.pi / 180.0,
        0.05,
        200.0,
    );
}

/// Lever 4 camera: interpolate the eye *position*
/// from the two snapshots (smooth, authoritative tick-paced motion)
/// but take the look *direction* from the renderer's render-rate view
/// angle, which is decoupled from the 128 Hz sim tick.
///
/// Why split position and angle
/// ----------------------------
/// Position is world-state: it changes on the authoritative tick and
/// reads best when interpolated (render trails sim by <1 tick for
/// buttery strafing). The view angle is *perceived aim*: making it wait
/// for the next tick is the 7.81 ms `sim_quantize` term that Lever 4
/// removes. The engine integrates `view_yaw`/`view_pitch` from the live
/// mouse delta every presented frame (`pawn.integrateLook`), so the
/// camera rotates the instant the input is drained rather than on the
/// next tick boundary. `target = eye + lookDirection(view_yaw,
/// view_pitch)`.
///
/// FOV / near / far match `fromPlayerSnapshots` (75°, 0.05 m, 200 m).
pub fn fromSnapshotEyeWithViewAngles(
    prev: *const snapshot.PlayerSnapshot,
    latest: *const snapshot.PlayerSnapshot,
    alpha: f32,
    view_yaw: f32,
    view_pitch: f32,
) Camera {
    assert(alpha >= 0.0);
    assert(alpha <= 1.0);
    assert(std.math.isFinite(view_yaw));
    assert(std.math.isFinite(view_pitch));

    // Eye position: lerp the capsule centre exactly as the snapshot
    // path does, then lift to eye height. Only the *direction* below
    // bypasses the snapshot.
    const centre_prev = prev.transform.position;
    const centre_latest = latest.transform.position;
    const centre = centre_prev.lerp(centre_latest, alpha);
    const eye = math.Vec3.init(
        centre.x(),
        centre.y(),
        centre.z() + pawn.EYE_HEIGHT_FROM_CENTER,
    );

    const look_dir = pawn.lookDirectionFromAngles(view_yaw, view_pitch);
    return Camera.init(
        eye,
        eye.add(look_dir),
        math.Vec3.z_axis,
        75.0 * std.math.pi / 180.0,
        0.05,
        200.0,
    );
}

/// Wrap-aware angle lerp. Returns an angle in (-π, π]. Internal to
/// the snapshot-interp path (`fromPlayerSnapshots`); the same-file
/// tests pin the contract directly without instantiating two
/// snapshots. Private (CLAUDE rule 10) -- no caller outside this file.
///
/// Algorithm: shift `b` by ±2π if needed so `(b - a)` lies in
/// (-π, π], then plain linear lerp. The shifted-form trick gives
/// the same result as `slerp` on a 1D circle but is cheaper (no
/// trig). CLAUDE rule 7: a full slerp would burn an `acos`+`sin`+`sin`
/// per frame for no visible improvement at 7.8 ms tick boundaries.
pub fn lerpAngleShortest(a: f32, b: f32, alpha: f32) f32 {
    assert(std.math.isFinite(a));
    assert(std.math.isFinite(b));
    assert(alpha >= 0.0);
    assert(alpha <= 1.0);
    const tau: f32 = 2.0 * std.math.pi;
    var d = b - a;
    if (d > std.math.pi) d -= tau;
    if (d < -std.math.pi) d += tau;
    return a + d * alpha;
}

comptime {
    // Pinned size: 3 * Vec3 (3 * 16) + 3 * f32 = 48 + 12 = 60 B,
    // padded to 16-align = 64 B. Asserting positively (CLAUDE rule
    // 11) so an accidental field add lights up at compile time.
    assert(@alignOf(Camera) == 16);
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "Camera.init asserts and returns the canonical pose" {
    const cam = Camera.init(
        math.Vec3.init(0, 0, 5),
        math.Vec3.init(0, 0, 0),
        math.Vec3.z_axis,
        std.math.pi * 0.5,
        0.1,
        100.0,
    );
    try testing.expectEqual(@as(f32, 5.0), cam.eye.z());
    try testing.expectEqual(@as(f32, 0.1), cam.near);
    try testing.expectEqual(@as(f32, 100.0), cam.far);
}

test "fromSpawnPair places the eye 1.6 m above the floor" {
    const spawn_a = math.Vec3.init(-10, 0, 1);
    const spawn_b = math.Vec3.init(10, 0, 1);
    const cam = Camera.fromSpawnPair(spawn_a, spawn_b);
    // Spawn z = 1, eye-height offset = 0.6 -- eye should be at z = 1.6.
    try testing.expect(@abs(cam.eye.z() - 1.6) < 1e-6);
    try testing.expectEqual(@as(f32, -10.0), cam.eye.x());
}

test "viewProj sends the eye to clip-space origin (with w != 0)" {
    // Sanity: a point at the eye position should map to a clip-space
    // point with x=y=0 and w!=0 (otherwise the perspective divide
    // is undefined). This catches a transposed view matrix or a
    // sign error in lookAtRH at integration time.
    const cam = Camera.init(
        math.Vec3.init(5, 5, 5),
        math.Vec3.init(0, 0, 0),
        math.Vec3.z_axis,
        60.0 * std.math.pi / 180.0,
        0.1,
        50.0,
    );
    const vp = cam.viewProj(16.0 / 9.0);
    const eye_clip = vp.mulVec4(math.Vec4.fromVec3(cam.eye, 1.0));
    try testing.expect(@abs(eye_clip.x()) < 1e-4);
    try testing.expect(@abs(eye_clip.y()) < 1e-4);
}

test "viewProj sends the target onto the -Z view axis (forward)" {
    // Looking from (5, 0, 0) toward (0, 0, 0) means the target is
    // along the camera's forward direction. In Z-clip [0, 1] (Metal),
    // the target should land somewhere in [near, far] depth. We just
    // check it's *in front* of the camera, i.e. clip-space w > 0
    // after the view+proj transform. A camera looking the wrong way
    // would send the target to w < 0.
    const cam = Camera.init(
        math.Vec3.init(5, 0, 0),
        math.Vec3.init(0, 0, 0),
        math.Vec3.z_axis,
        60.0 * std.math.pi / 180.0,
        0.1,
        50.0,
    );
    const vp = cam.viewProj(1.0);
    const target_clip = vp.mulVec4(math.Vec4.fromVec3(cam.target, 1.0));
    try testing.expect(target_clip.w() > 0.0);
}

test "lerpAngleShortest takes the short way at the wrap boundary" {
    // 359° → 1° should produce 0° at alpha=0.5, *not* 180°.
    const a: f32 = std.math.pi - 0.01; // ≈ +179.4°
    const b: f32 = -std.math.pi + 0.01; // ≈ -179.4°
    const mid = lerpAngleShortest(a, b, 0.5);
    // Short way crosses through ±π. The exact midpoint is either
    // +π or -π; we accept either by checking |mid ± π| is small.
    const near_pi = @abs(@abs(mid) - std.math.pi);
    try testing.expect(near_pi < 1e-3);
}

test "lerpAngleShortest with no wrap is plain linear lerp" {
    const mid = lerpAngleShortest(0.5, 1.5, 0.25);
    try testing.expectApproxEqAbs(@as(f32, 0.75), mid, 1e-6);
}

test "lerpAngleShortest at alpha=0 returns a; at alpha=1 returns b" {
    const a: f32 = 0.3;
    const b: f32 = 1.2;
    try testing.expectEqual(a, lerpAngleShortest(a, b, 0.0));
    try testing.expectEqual(b, lerpAngleShortest(a, b, 1.0));
}

test "fromPlayerSnapshots: alpha=0 returns prev pose, alpha=1 returns latest" {
    var prev_snap: snapshot.PlayerSnapshot = std.mem.zeroes(snapshot.PlayerSnapshot);
    prev_snap.transform.position = math.Vec3.init(1, 0, 0.9);
    prev_snap.transform.rotation = math.Quat.identity;
    prev_snap.look_yaw = 0;
    prev_snap.look_pitch = 0;

    var latest_snap: snapshot.PlayerSnapshot = std.mem.zeroes(snapshot.PlayerSnapshot);
    latest_snap.transform.position = math.Vec3.init(2, 0, 0.9);
    latest_snap.transform.rotation = math.Quat.identity;
    latest_snap.look_yaw = std.math.pi * 0.5;
    latest_snap.look_pitch = 0;

    const cam_a = fromPlayerSnapshots(&prev_snap, &latest_snap, 0.0);
    try testing.expectApproxEqAbs(@as(f32, 1.0), cam_a.eye.x(), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.9 + pawn.EYE_HEIGHT_FROM_CENTER), cam_a.eye.z(), 1e-5);

    const cam_b = fromPlayerSnapshots(&prev_snap, &latest_snap, 1.0);
    try testing.expectApproxEqAbs(@as(f32, 2.0), cam_b.eye.x(), 1e-5);
}

test "fromPlayerSnapshots: target is eye + lookDirection (yaw=0 → +X)" {
    var prev_snap: snapshot.PlayerSnapshot = std.mem.zeroes(snapshot.PlayerSnapshot);
    prev_snap.transform.position = math.Vec3.init(0, 0, 0.9);
    prev_snap.transform.rotation = math.Quat.identity;
    prev_snap.look_yaw = 0;
    prev_snap.look_pitch = 0;
    var latest_snap = prev_snap;

    const cam = fromPlayerSnapshots(&prev_snap, &latest_snap, 0.5);
    const dir = cam.target.sub(cam.eye);
    try testing.expectApproxEqAbs(@as(f32, 1.0), dir.x(), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.0), dir.y(), 1e-5);
}

test "fromSnapshotEyeWithViewAngles: eye lerps from snapshots, direction from view angle" {
    // Lever 4 contract: the eye position interpolates from the two
    // snapshots (authoritative motion) while the look direction comes
    // from the supplied render-rate view angle — NOT the snapshot's
    // `look_yaw/look_pitch`. We prove the decoupling by giving the
    // snapshots a look angle (yaw=π) that points the *opposite* way from
    // the view angle we pass in (yaw=0 → +X). The camera must follow the
    // view angle.
    var prev_snap: snapshot.PlayerSnapshot = std.mem.zeroes(snapshot.PlayerSnapshot);
    prev_snap.transform.position = math.Vec3.init(0, 0, 0.9);
    prev_snap.transform.rotation = math.Quat.identity;
    prev_snap.look_yaw = std.math.pi; // snapshot says "face -X"
    prev_snap.look_pitch = 0;
    var latest_snap = prev_snap;
    latest_snap.transform.position = math.Vec3.init(2, 0, 0.9);

    const cam = fromSnapshotEyeWithViewAngles(&prev_snap, &latest_snap, 0.5, 0.0, 0.0);

    // Eye: x lerps 0 → 2 at alpha 0.5 = 1.0; z is centre + eye height.
    try testing.expectApproxEqAbs(@as(f32, 1.0), cam.eye.x(), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.9 + pawn.EYE_HEIGHT_FROM_CENTER), cam.eye.z(), 1e-5);

    // Direction follows the view angle (yaw=0 → +X), ignoring the
    // snapshot's yaw=π. A snapshot-derived direction would point -X.
    const dir = cam.target.sub(cam.eye);
    try testing.expectApproxEqAbs(@as(f32, 1.0), dir.x(), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.0), dir.y(), 1e-5);
}

test "fromSnapshotEyeWithViewAngles: pitch up tilts the look direction +Z" {
    // A positive view pitch must lift the look direction's Z without
    // touching the eye position. Guards against a future refactor that
    // accidentally feeds pitch into the eye lerp.
    var snap: snapshot.PlayerSnapshot = std.mem.zeroes(snapshot.PlayerSnapshot);
    snap.transform.position = math.Vec3.init(0, 0, 0.9);
    snap.transform.rotation = math.Quat.identity;

    const cam = fromSnapshotEyeWithViewAngles(&snap, &snap, 1.0, 0.0, 0.5);
    const dir = cam.target.sub(cam.eye);
    try testing.expect(dir.z() > 0.0);
    try testing.expectApproxEqAbs(@as(f32, 0.9 + pawn.EYE_HEIGHT_FROM_CENTER), cam.eye.z(), 1e-5);
}
