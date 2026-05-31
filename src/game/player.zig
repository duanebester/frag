//! Player capsule controller — Phase 7 Pass 7.1.
//!
//! What this is and what it isn't
//! ------------------------------
//! This is the *kinematic* first cut of the FPS player capsule:
//!
//!   * yaw + pitch derived from accumulated mouse delta
//!   * walk velocity from WASD relative to yaw (pitch ignored —
//!     CS-style: walking is on the horizontal plane)
//!   * gravity + jump impulse on `Space`
//!   * **AABB clamp** against the arena bounds for collision
//!
//! The AABB clamp is a placeholder for proper capsule-vs-mesh sweep
//! against the BVH (PLAN §7 Phase 7), which lands in Pass 7.2. The
//! placeholder is enough to walk around the box map without falling
//! through the floor, which is the gate for Pass 7.1.
//!
//! Why a separate `Player` struct (not an ECS entity)
//! --------------------------------------------------
//! v1 has exactly one local player. The ECS is best at "iterate N
//! homogeneous instances"; for a single hero the indirection costs
//! more than it saves. When Phase 8 (networking) lands the player
//! becomes one of `MAX_PLAYERS` ECS entities and this struct moves
//! into `WorldSnapshot.players[]` shape — the snapshot ABI is
//! already pinned at 64 B per player precisely so this transition
//! is mechanical.
//!
//! Determinism
//! -----------
//! `update` is a pure function of `(Player, FrameCommand, dt)` with
//! no hidden state, so two clients running the same input stream
//! at the same dt produce bit-identical Player states. Phase 8's
//! client-prediction / server-reconciliation depends on this.
//! CLAUDE rule 20: extracted as a free function with primitive args
//! so the compiler keeps `cmd` in registers.

const std = @import("std");
const assert = std.debug.assert;

const box_map = @import("../maps/box_map.zig");
const accel = @import("../core/bvh.zig");
const capsule = @import("../sim/capsule.zig");
const input_state = @import("input_state.zig");
const math = @import("../core/math.zig");

// =============================================================================
// Tunables
// =============================================================================

/// Total capsule height in metres. CS uses 1.8 m for the standing
/// model; we keep the same so player-vs-player line-of-sight tests
/// match a familiar mental model.
pub const PLAYER_HEIGHT: f32 = 1.8;

/// Capsule radius in metres. 0.4 m is the CS-class "shoulders" radius.
/// Affects clamp distance from walls and (Pass 7.2) capsule sweep.
pub const PLAYER_RADIUS: f32 = 0.4;

// =============================================================================
// Two-cylinder bot model — body + head
// =============================================================================
//
// The rendered peer/bot proxy (`geom/bot_proxy.zig`) and the hitscan hit
// volumes (`sim/tick.zig` builds two `weapons.CapsuleTarget`s per player)
// share these constants so the silhouette the player aims at and the
// volume the bullet tests are the same shape. Both live in model space
// with z = 0 at the *capsule centre* (= `Player.position`): the feet sit
// at `-PLAYER_HEIGHT/2`, the crown at `+PLAYER_HEIGHT/2`.
//
// Why two volumes rather than one full-height capsule plus a z-threshold:
// the head is deliberately *narrower* than the body, so a z-only test on a
// full-width capsule would register "phantom" headshots beside the visible
// head. Separate volumes keep the hitbox honest to the model (CLAUDE
// rule 1: solve it correctly the first time).

/// Head cylinder radius. Under half the body radius — a clearly smaller
/// target that rewards precise aim. Drives both the rendered head and the
/// head hit-volume.
pub const HEAD_RADIUS_M: f32 = 0.18;

/// Head cylinder height (vertical extent of the small top cylinder).
/// Pinned to `2 * HEAD_RADIUS_M` so the head hit-capsule's central segment
/// collapses to a point (a sphere of `HEAD_RADIUS_M`): the hit volume then
/// never bulges above the rendered cylinder's crown. CLAUDE rule 18 — the
/// `2 *` shows the radius→diameter intent explicitly.
pub const HEAD_HEIGHT_M: f32 = 2.0 * HEAD_RADIUS_M;

/// Body cylinder radius. Reuses `PLAYER_RADIUS` so the wide lower hitbox
/// matches the movement capsule the BVH sweep already uses.
pub const BODY_RADIUS_M: f32 = PLAYER_RADIUS;

/// Body cylinder height — the rest of the standing height under the head.
pub const BODY_HEIGHT_M: f32 = PLAYER_HEIGHT - HEAD_HEIGHT_M;

/// Model-space z of the *body* hit-capsule centre, relative to the player
/// capsule centre. The body occupies `[-H/2, H/2 - HEAD_HEIGHT_M]`, whose
/// midpoint is `-HEAD_HEIGHT_M/2`.
pub const BODY_CENTER_Z_OFFSET_M: f32 = -(HEAD_HEIGHT_M / 2.0);

/// Model-space z of the *head* hit-capsule centre, relative to the player
/// capsule centre. The head occupies `[H/2 - HEAD_HEIGHT_M, H/2]`, whose
/// midpoint is `(H - HEAD_HEIGHT_M)/2`.
pub const HEAD_CENTER_Z_OFFSET_M: f32 = (PLAYER_HEIGHT - HEAD_HEIGHT_M) / 2.0;

comptime {
    // CLAUDE rule 3 — split assertions, one invariant each.
    // The head must be a strictly smaller target than the body, else the
    // "small one on top" framing (and the headshot reward) is meaningless.
    assert(HEAD_RADIUS_M < BODY_RADIUS_M);
    // Body must be a valid capsule (height >= 2*radius) for the hit trace.
    assert(BODY_HEIGHT_M > 2.0 * BODY_RADIUS_M);
    // Head hit-capsule degenerates to a sphere; its segment half-length is
    // exactly zero, which `weapons.traceShotWithCapsules` accepts (>= 0).
    assert(HEAD_HEIGHT_M >= 2.0 * HEAD_RADIUS_M);
    // The two stacked cylinders must reconstruct the full standing height
    // with no gap or overlap. CLAUDE rule 11: positive form.
    assert(BODY_HEIGHT_M + HEAD_HEIGHT_M == PLAYER_HEIGHT);
    // Head sits above the body: its centre is higher than the body's.
    assert(HEAD_CENTER_Z_OFFSET_M > BODY_CENTER_Z_OFFSET_M);
}

/// Eye height above the *capsule centre*, not above the feet. The
/// capsule centre sits at z = PLAYER_HEIGHT/2 = 0.9 m when standing,
/// so the eye is at 0.9 + 0.7 = 1.6 m above the floor — the
/// canonical FPS eye height.
pub const EYE_HEIGHT_FROM_CENTER: f32 = 0.7;

/// Horizontal walk speed in m/s. Round-number CS-class default.
pub const WALK_SPEED_M_S: f32 = 6.0;

/// Vertical takeoff speed when jumping, m/s. Combined with
/// `GRAVITY_M_S2 = 18`, peak jump height is `v² / 2g = 25 / 36 ≈
/// 0.69 m` — enough to clear shin-height debris but well under the
/// arena's 8 m ceiling.
pub const JUMP_SPEED_M_S: f32 = 5.0;

/// Gravitational acceleration, m/s². Apple-arcade-y rather than
/// realistic 9.81 — matches CS-source's `sv_gravity 800` (in
/// units/s² where 1 unit ≈ 1 inch). Tunable.
pub const GRAVITY_M_S2: f32 = 18.0;

/// Maximum pitch in radians. Just under 90° so the camera's `up`
/// vector never collapses against the look direction (which would
/// make `lookAtRH`'s cross-product degenerate).
pub const MAX_PITCH_RAD: f32 = std.math.pi * 0.5 - 0.01;

/// Mouse sensitivity: how many radians of yaw/pitch per point of
/// `[NSEvent deltaX/Y]`. 0.0025 rad/point ≈ a 90° turn for a 12 cm
/// cursor sweep (typical mid-DPI mouse). Tunable; future settings
/// menu reads/writes this.
pub const MOUSE_SENSITIVITY_RAD_PER_POINT: f32 = 0.0025;

// =============================================================================
// Player state
// =============================================================================

/// Kinematic player capsule. Lives inside `tick.SimState`; written
/// every tick by `update`, snapshotted into `WorldSnapshot.players[0]`.
///
/// `extern struct` for a stable layout — Pass 7.2's BVH sweep will
/// hand pointer-to-Player to a hot loop, and Phase 8's net delta
/// will encode (position, yaw, pitch, on_ground) into the snapshot
/// directly. Pinning the layout now means the wire format is stable.
pub const Player = extern struct {
    /// World-space capsule centre (metres). Standing: z = 0.9 (feet
    /// on the floor at z = 0; centre = HEIGHT/2). Pass 7.2 will
    /// integrate this through capsule-vs-BVH sweep instead of the
    /// AABB clamp used here.
    position: math.Vec3,

    /// Linear velocity (m/s). Horizontal lanes get overwritten each
    /// tick (no air-drag in v1); vertical lane is integrated with
    /// gravity. Stored as a Vec3 even though only z is "memory" so
    /// Pass 7.2 can swap in proper sweep-and-slide without changing
    /// the field layout.
    velocity: math.Vec3,

    /// Yaw around +Z in radians, normalised to (-π, π]. 0 ≡ facing
    /// +X; CCW positive when looking down (right-hand rule).
    yaw: f32,
    /// Pitch around the camera-right axis in radians. Clamped to
    /// `[-MAX_PITCH_RAD, +MAX_PITCH_RAD]`. Positive = looking up.
    pitch: f32,

    /// True iff the capsule is resting on the floor. Set by the
    /// AABB clamp when z is at or below the floor and the velocity
    /// has been zeroed; cleared by jump or by walking off an edge
    /// (no edges in v1, but the bit drives jump-suppression).
    on_ground: bool,

    /// 23 bytes of pad. Vec3's 16-byte natural alignment forces the
    /// struct to a 64-byte total; spelling out every byte (one
    /// `_pad*` field per power-of-two boundary) per CLAUDE rule 21.
    _pad0: u8 = 0,
    _pad1: u16 = 0,
    _pad2: u32 = 0,
    _pad3: u64 = 0,
    _pad4: u64 = 0,
};

comptime {
    // 16 (position) + 16 (velocity) + 4 (yaw) + 4 (pitch) + 1
    // (on_ground) + 1 + 2 + 4 + 8 + 8 (pads) = 64. The trailing 8
    // bytes (pad4) are mandatory — Vec3 is 16-aligned which forces
    // the struct's size to a multiple of 16. Pinning so a future
    // field add is a code-review event.
    assert(@sizeOf(Player) == 64);
    assert(@alignOf(Player) == 16);
}

// =============================================================================
// Init
// =============================================================================

/// Initialise a player at the given spawn point, facing the given
/// yaw. Out-pointer per CLAUDE rule 13.
///
/// The spawn point is treated as "floor-level standing position";
/// we lift the capsule centre to PLAYER_HEIGHT/2 above the floor
/// (z = 0) regardless of the spawn's z, because the box map's
/// spawns sit at z = 1 m for *eye* clearance, not foot position.
/// Putting the capsule centre at z = 0.9 places the feet exactly
/// on the floor and the eye at z = 1.6 — the canonical pose.
pub fn initInPlace(self: *Player, spawn_xy: math.Vec3, yaw: f32) void {
    assert(std.math.isFinite(spawn_xy.x()));
    assert(std.math.isFinite(spawn_xy.y()));
    assert(std.math.isFinite(yaw));
    self.position = math.Vec3.init(spawn_xy.x(), spawn_xy.y(), PLAYER_HEIGHT * 0.5);
    self.velocity = math.Vec3.zero;
    self.yaw = yaw;
    self.pitch = 0;
    self.on_ground = true;
    self._pad0 = 0;
    self._pad1 = 0;
    self._pad2 = 0;
    self._pad3 = 0;
    self._pad4 = 0;
}

// =============================================================================
// Per-tick update
// =============================================================================

/// Run one tick of player simulation. Pure function of `(self, cmd,
/// dt, bvh)`; no hidden state; called from `tick.tickOnce`.
///
/// Order of operations (load-bearing):
///
///   1. Integrate look (yaw + pitch from mouse delta).
///   2. Compute movement basis (forward/right) from yaw.
///   3. Build target horizontal velocity from `cmd.move_*`.
///   4. Apply jump impulse if on_ground & jump.
///   5. Apply gravity if !on_ground.
///   6. Compute motion vector and pass to `capsule.moveAndSlide`,
///      which integrates position and resolves penetrations against
///      the static BVH (Pass 7.2 replaced Pass 7.1's AABB clamp).
///   7. Update on_ground from the sweep result; zero vertical
///      velocity on ground contact.
///
/// CLAUDE rule 5 (70-line limit): the body sits inside the limit
/// because step 7's sweep is delegated to `capsule.zig`. Step 6's
/// motion blending logic lives here so the parent function keeps
/// all velocity/position state visible.
pub fn update(
    self: *Player,
    cmd: *const input_state.FrameCommand,
    dt_seconds: f32,
    bvh: *const accel.Bvh,
) void {
    assert(dt_seconds > 0);
    assert(std.math.isFinite(dt_seconds));

    // 1. Look — integrate the mouse delta into yaw/pitch. Shared with
    // the renderer's render-rate view angle (Lever 4) so the decoupled
    // camera applies bit-identical sensitivity / clamp / wrap; see
    // `integrateLook`.
    integrateLook(&self.yaw, &self.pitch, cmd.mouse_delta_x, cmd.mouse_delta_y);

    // 2. Movement basis. Forward is the projection of look onto the
    // horizontal plane; right is forward × up.
    const cos_y = std.math.cos(self.yaw);
    const sin_y = std.math.sin(self.yaw);
    const forward = math.Vec3.init(cos_y, sin_y, 0);
    // forward × z = (sin_y, -cos_y, 0). Right is "to the player's
    // right when facing forward" — ideal for D-strafe.
    const right = math.Vec3.init(sin_y, -cos_y, 0);

    // 3. Target horizontal velocity. Diagonals get normalised so
    // the corner case of W+D doesn't move 41% faster than W alone.
    const horizontal = horizontalVelocity(forward, right, cmd.move_forward, cmd.move_right);

    // 4. Vertical: jump impulse on rising edge of (on_ground & jump).
    var vz = self.velocity.z();
    if (self.on_ground and cmd.jump > 0.5) {
        vz = JUMP_SPEED_M_S;
        self.on_ground = false;
    }
    // 5. Gravity. Always applied — even on the ground, so the
    // capsule re-touches the floor each tick and the sweep can
    // re-derive `on_ground` via push-out. The post-sweep zeroing
    // below cancels the tiny accumulation when grounded. Without
    // this, a grounded capsule with vz=0 would never penetrate the
    // floor, the sweep would return `on_ground=false`, and the
    // next tick gravity would suddenly kick in — producing a
    // visible flicker. Pass 7.1 dodged this by clamping z directly;
    // 7.2's sweep needs the contact each tick.
    vz -= GRAVITY_M_S2 * dt_seconds;

    self.velocity = math.Vec3.init(horizontal.x(), horizontal.y(), vz);

    // 6. Sweep + slide. The capsule module integrates position,
    // walks the BVH, and pushes out of any penetrations. Returns
    // the final position + ground state. Empty BVH (e.g. unit
    // tests) is a pass-through that just adds motion.
    const motion = self.velocity.scale(dt_seconds);
    const sweep = capsule.moveAndSlide(
        self.position,
        motion,
        PLAYER_HEIGHT,
        PLAYER_RADIUS,
        bvh,
    );

    // 7. Apply sweep result. Zero vertical velocity on ground
    // contact so gravity doesn't accumulate while standing still
    // (the inverse case — hitting a ceiling — is rare in v1's
    // 8 m arena and we let the next tick re-derive vz from gravity).
    self.position = sweep.position;
    self.on_ground = sweep.on_ground;
    if (sweep.on_ground and self.velocity.z() < 0) {
        self.velocity = math.Vec3.init(self.velocity.x(), self.velocity.y(), 0);
    }
}

// =============================================================================
// Eye + look helpers (read-only)
// =============================================================================

/// World-space eye position derived from the capsule centre. Used
/// by the renderer to build the view matrix.
pub fn eyePosition(self: *const Player) math.Vec3 {
    return math.Vec3.init(
        self.position.x(),
        self.position.y(),
        self.position.z() + EYE_HEIGHT_FROM_CENTER,
    );
}

/// World-space centre of the *body* hit-volume (the wide lower
/// cylinder of the two-cylinder model). The AI aims here rather than
/// at the eye: the eye line (1.6 m) falls inside the head band, so
/// aiming at the eye would make bots land one-tap headshots. Aiming
/// at the torso gives the standard 4-shot body TTK and leaves
/// headshots as a player-skill reward. Shares `BODY_CENTER_Z_OFFSET_M`
/// with the hitbox so the aim point and the volume it targets can't
/// drift apart.
pub fn bodyCenterPosition(self: *const Player) math.Vec3 {
    return math.Vec3.init(
        self.position.x(),
        self.position.y(),
        self.position.z() + BODY_CENTER_Z_OFFSET_M,
    );
}

/// Unit-length look direction (forward axis of the camera). Combines
/// yaw + pitch.
pub fn lookDirection(self: *const Player) math.Vec3 {
    return lookDirectionFromAngles(self.yaw, self.pitch);
}

/// Integrate one frame/tick of mouse delta into `yaw`/`pitch` in
/// place. Negate dx so a rightward mouse = right turn (yaw decreases
/// with our +Z-up, CCW-positive convention); pitch is clamped just
/// short of vertical so the camera `up` never collapses, and yaw is
/// wrapped into (-π, π] to keep the float bounded over a long session.
///
/// Shared by two callers that MUST agree bit-for-bit (CLAUDE rule 10):
/// the authoritative 128 Hz sim tick (`update` step 1) and the
/// renderer's render-rate view angle (Lever 4 — PERF_FINDINGS §11).
/// Lever 4 rotates the camera every presented frame from the live
/// mouse delta, off the sim tick, so flick aim reflects the freshest
/// input at render rate instead of waiting up to one 7.81 ms tick.
/// Because both paths route through here, the decoupled view angle
/// tracks the authoritative angle without drifting in sensitivity,
/// clamp boundary, or wrap point. Pure over primitives (CLAUDE rule
/// 20) so neither caller needs a `Player`.
pub fn integrateLook(yaw: *f32, pitch: *f32, mouse_delta_x: f32, mouse_delta_y: f32) void {
    assert(std.math.isFinite(mouse_delta_x));
    assert(std.math.isFinite(mouse_delta_y));
    yaw.* -= mouse_delta_x * MOUSE_SENSITIVITY_RAD_PER_POINT;
    pitch.* -= mouse_delta_y * MOUSE_SENSITIVITY_RAD_PER_POINT;
    pitch.* = std.math.clamp(pitch.*, -MAX_PITCH_RAD, MAX_PITCH_RAD);
    wrapYaw(yaw);
    // Post-conditions: the clamp + wrap leave both angles in range.
    assert(pitch.* >= -MAX_PITCH_RAD);
    assert(pitch.* <= MAX_PITCH_RAD);
}

/// Free-function form for the renderer's interp path: it lerps yaw
/// and pitch separately between two snapshots, then needs a look
/// direction from the lerped angles without a `Player` instance.
pub fn lookDirectionFromAngles(yaw: f32, pitch: f32) math.Vec3 {
    const cy = std.math.cos(yaw);
    const sy = std.math.sin(yaw);
    const cp = std.math.cos(pitch);
    const sp = std.math.sin(pitch);
    return math.Vec3.init(cy * cp, sy * cp, sp);
}

// =============================================================================
// Internals
// =============================================================================

/// Wrap `yaw` into (-π, π] in place. Stops the yaw float from blowing
/// up over a long session of constant rotation. Two if-statements
/// rather than `@mod` because `@mod` is more expensive on aarch64
/// and the worst-case branch count here is bounded by how fast the
/// player can spin (one wrap per ~2π / dt-of-spin).
fn wrapYaw(yaw: *f32) void {
    const tau: f32 = 2.0 * std.math.pi;
    if (yaw.* > std.math.pi) yaw.* -= tau;
    if (yaw.* <= -std.math.pi) yaw.* += tau;
}

/// Build the target horizontal velocity from the basis + axis
/// commands. Diagonal-normalisation lives here so the caller doesn't
/// have to think about it. Hot-loop-friendly: pure function, all
/// primitive args (CLAUDE rule 20).
fn horizontalVelocity(forward: math.Vec3, right: math.Vec3, axis_forward: f32, axis_right: f32) math.Vec3 {
    const summed = forward.scale(axis_forward).add(right.scale(axis_right));
    const len_sq = summed.lengthSquared();
    // Idle case is the common one; early-out keeps the sqrt out of
    // the no-input frame.
    if (len_sq < 1e-6) return math.Vec3.zero;
    const inv = 1.0 / std.math.sqrt(len_sq);
    return summed.scale(WALK_SPEED_M_S * inv);
}

// =============================================================================
// Tests
// =============================================================================
//
// `update()` requires a BVH pointer. Tests that don't depend on
// collision response use `emptyBvh()` — a stack-friendly,
// `tri_count == 0` Bvh that `moveAndSlide` short-circuits past.
// Tests that *do* depend on the box-map walls (the new Pass 7.2
// integration tests at the bottom) build a real BVH on the test
// allocator.

const testing = std.testing;

/// Allocate + return a heap-allocated empty Bvh whose `moveAndSlide`
/// path is the no-collision pass-through. Tests free it via
/// `defer testing.allocator.destroy(bvh)`. Heap allocation is
/// required because `Bvh` is several MiB (CLAUDE rule 14).
fn emptyBvh() !*accel.Bvh {
    const b = try testing.allocator.create(accel.Bvh);
    accel.initInPlace(b);
    return b;
}

/// Allocate + build a real Bvh from the box map for collision
/// integration tests.
fn boxMapBvh() !*accel.Bvh {
    const b = try testing.allocator.create(accel.Bvh);
    accel.initInPlace(b);
    accel.buildFromMesh(b, box_map.map.vertices, box_map.map.indices);
    return b;
}

test "initInPlace places the capsule centre at HEIGHT/2 regardless of spawn z" {
    var p: Player = undefined;
    initInPlace(&p, math.Vec3.init(-10, 0, 1), 0);
    try testing.expectEqual(@as(f32, -10), p.position.x());
    try testing.expectEqual(@as(f32, 0), p.position.y());
    try testing.expectEqual(@as(f32, PLAYER_HEIGHT * 0.5), p.position.z());
    try testing.expect(p.on_ground);
}

test "eyePosition lifts capsule centre by EYE_HEIGHT_FROM_CENTER" {
    var p: Player = undefined;
    initInPlace(&p, math.Vec3.init(0, 0, 0), 0);
    const eye = eyePosition(&p);
    try testing.expectEqual(@as(f32, PLAYER_HEIGHT * 0.5 + EYE_HEIGHT_FROM_CENTER), eye.z());
}

test "lookDirection at yaw=0, pitch=0 points along +X" {
    var p: Player = undefined;
    initInPlace(&p, math.Vec3.zero, 0);
    const dir = lookDirection(&p);
    try testing.expectApproxEqAbs(@as(f32, 1), dir.x(), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0), dir.y(), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0), dir.z(), 1e-6);
}

test "lookDirection rotates with yaw (yaw=π/2 → +Y)" {
    const dir = lookDirectionFromAngles(std.math.pi * 0.5, 0);
    try testing.expectApproxEqAbs(@as(f32, 0), dir.x(), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 1), dir.y(), 1e-6);
}

test "update with no input doesn't move the player horizontally" {
    const bvh = try emptyBvh();
    defer testing.allocator.destroy(bvh);

    var p: Player = undefined;
    initInPlace(&p, math.Vec3.zero, 0);
    update(&p, &input_state.zero_command, 1.0 / 128.0, bvh);
    try testing.expectEqual(@as(f32, 0), p.position.x());
    try testing.expectEqual(@as(f32, 0), p.position.y());
}

test "update with W (move_forward=1) advances along forward axis" {
    const bvh = try emptyBvh();
    defer testing.allocator.destroy(bvh);

    var p: Player = undefined;
    initInPlace(&p, math.Vec3.zero, 0); // Facing +X
    var cmd = input_state.zero_command;
    cmd.move_forward = 1;
    // Run for 0.5 s; expect ~3 m of motion (WALK_SPEED * 0.5).
    update(&p, &cmd, 0.5, bvh);
    try testing.expect(p.position.x() > 2.9);
    try testing.expect(p.position.x() < 3.1);
    try testing.expectApproxEqAbs(@as(f32, 0), p.position.y(), 1e-3);
}

test "update with W+D normalises diagonal speed (no √2 boost)" {
    const bvh = try emptyBvh();
    defer testing.allocator.destroy(bvh);

    var p: Player = undefined;
    initInPlace(&p, math.Vec3.zero, 0); // Facing +X
    var cmd = input_state.zero_command;
    cmd.move_forward = 1;
    cmd.move_right = 1;
    update(&p, &cmd, 0.5, bvh);
    // Speed should be WALK_SPEED, not WALK_SPEED * √2. Measure
    // horizontal displacement only — the z lane sits at
    // PLAYER_HEIGHT/2 throughout (capsule centre on the floor)
    // and including it in the magnitude would inflate by the
    // capsule's standing height.
    const dx = p.position.x();
    const dy = p.position.y();
    const horizontal_speed = std.math.sqrt(dx * dx + dy * dy) / 0.5;
    try testing.expectApproxEqAbs(@as(f32, WALK_SPEED_M_S), horizontal_speed, 0.05);
}

test "update with mouse_delta_x rotates yaw" {
    const bvh = try emptyBvh();
    defer testing.allocator.destroy(bvh);

    var p: Player = undefined;
    initInPlace(&p, math.Vec3.zero, 0);
    var cmd = input_state.zero_command;
    cmd.mouse_delta_x = 100; // 100 points right ≈ 0.25 rad left turn
    update(&p, &cmd, 1.0 / 128.0, bvh);
    const expected: f32 = -100 * MOUSE_SENSITIVITY_RAD_PER_POINT;
    try testing.expectApproxEqAbs(expected, p.yaw, 1e-6);
}

test "update with mouse_delta_y clamps pitch at MAX_PITCH" {
    const bvh = try emptyBvh();
    defer testing.allocator.destroy(bvh);

    var p: Player = undefined;
    initInPlace(&p, math.Vec3.zero, 0);
    var cmd = input_state.zero_command;
    cmd.mouse_delta_y = -100000; // Way over the clamp threshold
    update(&p, &cmd, 1.0 / 128.0, bvh);
    try testing.expectEqual(MAX_PITCH_RAD, p.pitch);
    cmd.mouse_delta_y = 100000;
    update(&p, &cmd, 1.0 / 128.0, bvh);
    try testing.expectEqual(-MAX_PITCH_RAD, p.pitch);
}

test "update with jump on ground gives upward velocity and flips on_ground" {
    const bvh = try emptyBvh();
    defer testing.allocator.destroy(bvh);

    var p: Player = undefined;
    initInPlace(&p, math.Vec3.zero, 0);
    try testing.expect(p.on_ground);
    var cmd = input_state.zero_command;
    cmd.jump = 1;
    update(&p, &cmd, 1.0 / 128.0, bvh);
    // After jump impulse + one tick of gravity, vz < JUMP_SPEED but
    // > 0. on_ground is false because we just left the floor.
    try testing.expect(p.velocity.z() > 0);
    try testing.expect(p.velocity.z() < JUMP_SPEED_M_S);
    try testing.expect(!p.on_ground);
}

test "update with no jump while airborne accumulates gravity" {
    const bvh = try emptyBvh();
    defer testing.allocator.destroy(bvh);

    var p: Player = undefined;
    initInPlace(&p, math.Vec3.zero, 0);
    p.position = math.Vec3.init(0, 0, PLAYER_HEIGHT * 0.5 + 4); // 4 m above floor
    p.on_ground = false;

    update(&p, &input_state.zero_command, 0.1, bvh);
    // After 0.1 s of free-fall, vz ≈ -1.8 m/s (gravity*0.1).
    try testing.expectApproxEqAbs(@as(f32, -1.8), p.velocity.z(), 0.01);
    try testing.expect(p.position.z() < PLAYER_HEIGHT * 0.5 + 4);
}

test "capsule sweep keeps the player inside the arena (Pass 7.2 replacement for AABB clamp)" {
    // Spawn the player at a position deep inside the wall and run
    // one tick. The capsule push-out should restore the centre to
    // a position no more than `ARENA_HALF` from the origin in any
    // axis, with `on_ground = true` for the floor contact.
    const bvh = try boxMapBvh();
    defer testing.allocator.destroy(bvh);

    var p: Player = undefined;
    initInPlace(&p, math.Vec3.init(box_map.ARENA_HALF - 1.0, 0, 0), 0);
    // Walk into the +X wall hard — should be stopped by push-out.
    var cmd = input_state.zero_command;
    cmd.move_forward = 1;
    update(&p, &cmd, 1.0 / 128.0, bvh);
    try testing.expect(p.position.x() < box_map.ARENA_HALF);
    // Floor contact restores the centre to PLAYER_HEIGHT/2.
    try testing.expectApproxEqAbs(@as(f32, PLAYER_HEIGHT * 0.5), p.position.z(), 1e-2);
    try testing.expect(p.on_ground);
    // vz zeroed by the on-ground contact.
    try testing.expectEqual(@as(f32, 0), p.velocity.z());
}

test "capsule sweep blocks horizontal motion at a wall" {
    // Stand a metre from the +X wall (x = 32) and try to walk +X
    // for half a second (would otherwise advance 3 m). The push-out
    // should arrest us at the wall — final x < ARENA_HALF, no
    // tunneling.
    const bvh = try boxMapBvh();
    defer testing.allocator.destroy(bvh);

    var p: Player = undefined;
    initInPlace(&p, math.Vec3.init(box_map.ARENA_HALF - 1.0, 0, 0), 0);
    var cmd = input_state.zero_command;
    cmd.move_forward = 1;
    // Multi-tick walk so the capsule definitely reaches the wall.
    var i: u32 = 0;
    while (i < 64) : (i += 1) update(&p, &cmd, 1.0 / 128.0, bvh);
    try testing.expect(p.position.x() < box_map.ARENA_HALF);
    try testing.expect(p.position.x() > box_map.ARENA_HALF - 2.0); // got close
}

test "capsule sweep stays grounded on a flat floor across many ticks" {
    // Resting player + zero command + 64 ticks: the capsule should
    // remain at PLAYER_HEIGHT/2 with on_ground true the whole time.
    // Without the on-ground vz=0 zeroing in `update`, gravity would
    // keep accumulating downward velocity each tick and the
    // closest-distance test would oscillate.
    const bvh = try boxMapBvh();
    defer testing.allocator.destroy(bvh);

    var p: Player = undefined;
    initInPlace(&p, math.Vec3.zero, 0);
    var i: u32 = 0;
    while (i < 64) : (i += 1) {
        update(&p, &input_state.zero_command, 1.0 / 128.0, bvh);
        try testing.expect(p.on_ground);
    }
    try testing.expectApproxEqAbs(@as(f32, PLAYER_HEIGHT * 0.5), p.position.z(), 1e-2);
}

test "wrapYaw normalises into (-π, π]" {
    var y: f32 = std.math.pi * 3.0;
    wrapYaw(&y);
    try testing.expectApproxEqAbs(std.math.pi, y, 1e-6);
    var y2: f32 = -std.math.pi * 3.0;
    wrapYaw(&y2);
    try testing.expectApproxEqAbs(-std.math.pi, y2, 1e-6);
}

test "Player size and alignment are wire-format-stable" {
    try testing.expectEqual(@as(usize, 64), @sizeOf(Player));
    try testing.expectEqual(@as(usize, 16), @alignOf(Player));
}

test "integrateLook matches the per-tick look math (yaw negates dx)" {
    // The render-rate view angle (Lever 4) and the authoritative tick
    // must apply identical math; `update` step 1 routes through this
    // helper. Verify the sign + sensitivity directly.
    var yaw: f32 = 0;
    var pitch: f32 = 0;
    integrateLook(&yaw, &pitch, 100, 40);
    try testing.expectApproxEqAbs(-100 * MOUSE_SENSITIVITY_RAD_PER_POINT, yaw, 1e-6);
    try testing.expectApproxEqAbs(-40 * MOUSE_SENSITIVITY_RAD_PER_POINT, pitch, 1e-6);
}

test "integrateLook clamps pitch and wraps yaw" {
    // Pitch saturates at ±MAX_PITCH_RAD; yaw stays bounded across a
    // huge sweep (the long-session-spin guard).
    var yaw: f32 = 0;
    var pitch: f32 = 0;
    integrateLook(&yaw, &pitch, 0, -100000); // look way up
    try testing.expectEqual(MAX_PITCH_RAD, pitch);
    integrateLook(&yaw, &pitch, 0, 100000); // look way down
    try testing.expectEqual(-MAX_PITCH_RAD, pitch);

    // A yaw step that crosses +π wraps back into (-π, π]. `wrapYaw`
    // does a single ±2π correction (per-frame deltas are small), so we
    // start near +π and nudge just past it. dx is negated into yaw, so a
    // negative dx of -200 adds +0.5 rad: 3.0 → 3.5 → 3.5 - 2π ≈ -2.78.
    yaw = 3.0;
    pitch = 0;
    integrateLook(&yaw, &pitch, -200, 0);
    try testing.expect(yaw > -std.math.pi);
    try testing.expect(yaw <= std.math.pi);
    try testing.expectApproxEqAbs(@as(f32, 3.5 - 2.0 * std.math.pi), yaw, 1e-5);
}

test "integrateLook agrees with update step 1 for the same delta" {
    // Cross-check: the standalone helper and the full `update` path
    // produce the same yaw/pitch for the same input, so the decoupled
    // camera cannot drift from the authoritative angle in the look math.
    const bvh = try emptyBvh();
    defer testing.allocator.destroy(bvh);

    var p: Player = undefined;
    initInPlace(&p, math.Vec3.zero, 0.3);
    var cmd = input_state.zero_command;
    cmd.mouse_delta_x = 73;
    cmd.mouse_delta_y = -21;
    update(&p, &cmd, 1.0 / 128.0, bvh);

    var yaw: f32 = 0.3;
    var pitch: f32 = 0;
    integrateLook(&yaw, &pitch, 73, -21);
    try testing.expectApproxEqAbs(p.yaw, yaw, 1e-6);
    try testing.expectApproxEqAbs(p.pitch, pitch, 1e-6);
}
