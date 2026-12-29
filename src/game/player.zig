//! Kinematic first-person player capsule controller.
//!
//! What it does
//! ------------
//!   * yaw + pitch derived from accumulated mouse delta
//!   * walk velocity from WASD relative to yaw (pitch ignored —
//!     walking is on the horizontal plane), reached through Halo-style
//!     momentum: quick ground acceleration, steerable air control
//!   * gravity + jump impulse on `Space`
//!   * capsule-vs-mesh motion resolved against the static BVH via
//!     `capsule.moveAndSlide`, which sweeps the capsule and pushes it
//!     out of penetrations so the player walks the box map without
//!     falling through the floor or clipping through walls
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
//! `update` is a pure function of `(Player, FrameCommand, dt, bvh)`
//! with no hidden state, so two clients running the same input stream
//! at the same dt against the same BVH produce bit-identical Player
//! states. Phase 8's client-prediction / server-reconciliation depends
//! on this. CLAUDE rule 20: extracted as a free function with
//! primitive args so the compiler keeps `cmd` in registers.

const std = @import("std");
const assert = std.debug.assert;

const test_arena = @import("../maps/test_arena.zig");
const accel = @import("../core/bvh.zig");
const capsule = @import("../core/capsule.zig");
const figure = @import("../geom/figure.zig");
const geom = @import("../geom/comptime.zig");
const input_state = @import("input_state.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const updraft = @import("../core/updraft.zig");

// =============================================================================
// Figure dimensions — re-exported from `geom/figure.zig`
// =============================================================================
//
// The player's body/head measurements (height, radii, the two hit-cylinder
// z-offsets) are *geometry*, and they used to live here. They now live in
// `geom/figure.zig`: the rendered proxy (`geom/bot_proxy.zig`) needs them
// too, and reaching up from `geom` into `game/` for them was the lone
// `geom → game` import that trapped `geom` in the mid-tier cycle (see
// `tools/check_layers.zig`). `geom` is the lowest layer all consumers —
// render, hit volumes, FX, and this controller — can reach *downward*, so
// the figure spec belongs there.
//
// These re-exports keep the names that every `pawn.PLAYER_HEIGHT`-style
// call site (sim, telemetry, tests) already uses. They are compile-time
// aliases to the single `figure` definition — one value, two namespaces —
// so they cannot drift from the source (CLAUDE rule 10). The behaviour
// tunables below (walk speed, gravity, eye height, …) stay here because
// they are player *dynamics*, not figure geometry.
pub const PLAYER_HEIGHT = figure.PLAYER_HEIGHT;
pub const PLAYER_RADIUS = figure.PLAYER_RADIUS;
pub const SPAWN_ABOVE_FLOOR_M = figure.SPAWN_ABOVE_FLOOR_M;
pub const standingAt = figure.standingAt;
pub const HEAD_RADIUS_M = figure.HEAD_RADIUS_M;
pub const HEAD_HEIGHT_M = figure.HEAD_HEIGHT_M;
pub const BODY_RADIUS_M = figure.BODY_RADIUS_M;
pub const BODY_HEIGHT_M = figure.BODY_HEIGHT_M;
pub const BODY_CENTER_Z_OFFSET_M = figure.BODY_CENTER_Z_OFFSET_M;
pub const HEAD_CENTER_Z_OFFSET_M = figure.HEAD_CENTER_Z_OFFSET_M;

// =============================================================================
// Tunables — player dynamics
// =============================================================================

/// Eye height above the *capsule centre*, not above the feet. The
/// capsule centre sits at z = PLAYER_HEIGHT/2 = 0.9 m when standing,
/// so the eye is at 0.9 + 0.7 = 1.6 m above the floor — the
/// canonical FPS eye height.
pub const EYE_HEIGHT_FROM_CENTER: f32 = 0.7;

/// Horizontal run speed in m/s, the speed the wish velocity asks for.
pub const WALK_SPEED_M_S: f32 = 6.0;
/// The most that a command may ask for, as a share of that. No key does.
pub const SPRINT_MAX: f32 = 1.5;

/// A wish shorter than this is a walk at that share of the speed.
const WALK_SHARE_MAX: f32 = 0.95;

/// Ground acceleration toward the wish velocity, m/s². 60 reaches full
/// speed, and stops from it, in 0.1 s (13 ticks). That is Halo's
/// responsive ground feel, but a strafe now ramps instead of snapping,
/// so a shooter can read and lead it.
const GROUND_ACCEL_M_S2: f32 = 60.0;

/// Air acceleration toward the wish velocity, m/s². 24 reverses a
/// full-speed run in 0.5 s of the ~1 s jump: a jump keeps its takeoff
/// momentum but stays steerable, Halo's floaty air control rather than
/// CS's near-zero one.
const AIR_ACCEL_M_S2: f32 = 24.0;

/// Vertical takeoff speed when jumping, m/s. With `GRAVITY_M_S2 = 12`
/// the apex is `v² / 2g = 33.64 / 24 ≈ 1.40 m` and the air time is
/// `2v / g ≈ 0.97 s`: a Halo jump that clears the 1.2 m cover boxes,
/// so jumping onto cover is a move, not a wall.
const JUMP_SPEED_M_S: f32 = 5.8;

/// Gravitational acceleration, m/s². Lower than CS's 18 so jumps hang
/// long enough to aim mid-air, the Halo arc. Tunable.
const GRAVITY_M_S2: f32 = 12.0;

/// How long a jump press waits for the ground, and how long after leaving a
/// ledge a jump still works, both 94 ms. People press a little early or late
/// and remember only that the game ignored them.
const JUMP_WAIT_TICKS: u8 = 12;
const LEDGE_TICKS: u8 = 12;

/// Slack for finding the ground underfoot, on top of what a slope can drop.
const GROUND_REACH_M: f32 = 0.01;

/// The eyes sink when a fall ends and come back up within 0.28 s. The dip
/// belongs to the eye and not to the picture, so shots leave from where the
/// player sees them leave. Slower landings than the minimum show nothing.
const LAND_TICKS: u8 = 36;
const LAND_DOWN_TICKS: f32 = 8;
const LAND_SPEED_MIN_M_S: f32 = 2.5;
const LAND_DROP_MM_PER_M_S: f32 = 20;
const LAND_DROP_MAX_MM: f32 = 100;

/// A melee swing, start to finish: 0.7 s, which is also the shortest time
/// between two.
pub const MELEE_TICKS: u8 = 90;
/// It opens with a dash along the view, about 1.2 m. The dash carries no
/// speed out of it and is followed by a slow stretch, so that crossing a
/// map by swinging is no faster than running.
const LUNGE_TICKS: u8 = 14;
const LUNGE_SPEED_M_S: f32 = 11.0;
const SLOW_TICKS: u8 = 50;
const SLOW_SHARE: f32 = 0.5;
/// The rifle is the weapon being swung, so it cannot fire until 0.35 s in.
const NO_FIRE_TICKS: u8 = 45;

/// Maximum pitch in radians. Just under 90° so the camera's `up`
/// vector never collapses against the look direction (which would
/// make `lookAtRH`'s cross-product degenerate).
pub const MAX_PITCH_RAD: f32 = std.math.pi * 0.5 - 0.01;

/// Mouse sensitivity: how many radians of yaw/pitch per point of
/// `[NSEvent deltaX/Y]`. 0.0025 rad/point ≈ a 90° turn for a 12 cm
/// cursor sweep (typical mid-DPI mouse). Tunable; future settings
/// menu reads/writes this.
pub const MOUSE_SENSITIVITY_RAD_PER_POINT: f32 = 0.0025;

comptime {
    // `wrapYaw` undoes one turn, so no accepted input may turn further.
    assert(limits.MAX_LOOK_POINTS_PER_TICK * MOUSE_SENSITIVITY_RAD_PER_POINT < 2.0 * std.math.pi);
}

// =============================================================================
// Player state
// =============================================================================

/// Kinematic player capsule. Lives inside `tick.SimState`; written
/// every tick by `update`, snapshotted into `WorldSnapshot.players[0]`.
///
/// `extern struct` for a stable layout — the BVH sweep hands
/// pointer-to-Player to a hot loop, and Phase 8's net delta will
/// encode (position, yaw, pitch, on_ground) into the snapshot
/// directly. Pinning the layout now means the wire format is stable.
pub const Player = extern struct {
    /// World-space capsule centre (metres). Standing: z = 0.9 (feet
    /// on the floor at z = 0; centre = HEIGHT/2). `update` integrates
    /// this through the capsule-vs-BVH sweep each tick.
    position: math.Vec3,

    /// Linear velocity (m/s). Carries between ticks: the horizontal
    /// lanes steer toward the WASD wish velocity (`steerHorizontal`),
    /// and the vertical lane is integrated with gravity.
    velocity: math.Vec3,

    /// Yaw around +Z in radians, normalised to (-π, π]. 0 ≡ facing
    /// +X; CCW positive when looking down (right-hand rule).
    yaw: f32,
    /// Pitch around the camera-right axis in radians. Clamped to
    /// `[-MAX_PITCH_RAD, +MAX_PITCH_RAD]`. Positive = looking up.
    pitch: f32,

    /// True iff the capsule is resting on the floor. Derived each tick
    /// from the `capsule.moveAndSlide` sweep result; cleared by jump or
    /// by walking off an edge (no edges in v1, but the bit drives
    /// jump-suppression).
    on_ground: bool,

    /// Ticks left of a melee swing, 0 when none is under way. Snapshots do
    /// not carry it: a client restores its own record (`net/reconcile.zig`).
    melee_ticks: u8 = 0,
    /// This swing has hit somebody. Set by the simulation that decides hits
    /// and never read by movement, so clients need not know it.
    melee_spent: bool = false,

    /// Ticks left in which a jump press still counts.
    jump_wait_ticks: u8 = 0,
    /// Ticks left in which a jump works without ground underfoot.
    ledge_ticks: u8 = 0,
    /// Ticks left of the dip after a landing, and its depth. Snapshots
    /// leave these four out as well.
    land_ticks: u8 = 0,
    land_drop_mm: u8 = 0,

    /// 17 bytes of pad. Vec3's 16-byte natural alignment forces the
    /// struct to a 64-byte total; spelling out every byte (one
    /// `_pad*` field per power-of-two boundary) per CLAUDE rule 21.
    _pad1: u8 = 0,
    _pad3: u64 = 0,
    _pad4: u64 = 0,
};

comptime {
    // 16 (position) + 16 (velocity) + 4 (yaw) + 4 (pitch) + 1
    // (on_ground) + 2 (melee) + 4 (jump, landing) + 1 + 8 + 8 (pads) = 64. The trailing 8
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
/// `spawn` is `SPAWN_ABOVE_FLOOR_M` above the floor to stand on. The feet
/// go exactly onto that floor (see `standingAt`).
pub fn initInPlace(self: *Player, spawn: math.Vec3, yaw: f32) void {
    assert(spawn.isFinite());
    assert(std.math.isFinite(yaw));
    self.position = standingAt(spawn);
    self.velocity = math.Vec3.zero;
    self.yaw = yaw;
    self.pitch = 0;
    self.on_ground = true;
    self.melee_ticks = 0;
    self.melee_spent = false;
    self.jump_wait_ticks = 0;
    self.ledge_ticks = 0;
    self.land_ticks = 0;
    self.land_drop_mm = 0;
    self._pad1 = 0;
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
///   3. Build target horizontal velocity from `cmd.move_*`, or dash
///      while a melee swing opens.
///   4. Apply the jump impulse if a jump is due (`takeJump`).
///   5. Apply gravity, unless the player walks or a lift carries them.
///   6. Compute motion vector and pass to `capsule.moveAndSlide`,
///      which integrates position and resolves penetrations against
///      the static BVH.
///   7. Update on_ground from the sweep, and keep a walker's feet on
///      the floor; zero vertical velocity on ground contact.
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

    // 3. Steer the carried horizontal velocity toward the wish
    // velocity (diagonals normalised, so W+D is not 41% faster).
    const wish = horizontalVelocity(forward, right, cmd.move_forward, cmd.move_right);
    advanceSwing(self, cmd.melee != 0);
    const horizontal = swingHorizontal(self, forward, wish, dt_seconds);

    // 4. Vertical: jump impulse.
    const late_ticks = takeJump(self, cmd.jump > 0.5);
    const lifted = updraft.carries(bvh.updrafts, self.position, self.velocity.z());
    const walking = self.on_ground and late_ticks == null and !lifted;
    // A late jump gets the speed it would have left had it been on time, so
    // it stays below that jump's arc and never reaches farther. Full speed
    // would add half a metre, enough to jump off maps that are safe now.
    var vz = if (late_ticks) |late| JUMP_SPEED_M_S - GRAVITY_M_S2 * dt_seconds * @as(f32, @floatFromInt(late)) else self.velocity.z();
    // 5. Gravity, in the air only. On the ground it would press the
    // capsule into a slope, and the push back out would carry it downhill.
    vz = if (lifted) updraft.rise(vz, dt_seconds) else if (walking) 0 else vz - GRAVITY_M_S2 * dt_seconds;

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
    // The farthest a slope can fall away under one level step.
    const drop_max = horizontal.length() * dt_seconds * capsule.GROUND_SLOPE_MAX + GROUND_REACH_M;
    if (walking and !sweep.on_ground) keepFooting(self, drop_max, bvh);
    self.land_ticks -|= 1;
    if (self.on_ground and vz < 0) touchDown(self, -vz);
}

/// Put a walker back on ground at most `drop_max` below. Without this a
/// runner left the ground, fell onto the ramp, and left it again all the way
/// down.
fn keepFooting(self: *Player, drop_max: f32, bvh: *const accel.Bvh) void {
    assert(!self.on_ground);
    assert(self.velocity.z() == 0);
    const standing = capsule.snapToGround(self.position, drop_max, PLAYER_HEIGHT, PLAYER_RADIUS, bvh) orelse return;
    self.position = standing;
    self.on_ground = true;
}

/// End a fall at `speed` m/s, with a dip if it was hard enough.
fn touchDown(self: *Player, speed: f32) void {
    assert(self.on_ground);
    assert(speed > 0);
    self.velocity = math.Vec3.init(self.velocity.x(), self.velocity.y(), 0);
    if (speed <= LAND_SPEED_MIN_M_S) return;
    self.land_ticks = LAND_TICKS;
    self.land_drop_mm = @intFromFloat(@min((speed - LAND_SPEED_MIN_M_S) * LAND_DROP_MM_PER_M_S, LAND_DROP_MAX_MM));
}

/// How many ticks after leaving the ground the player takes off, 0 from the
/// ground, or null for no jump this tick. Counts down both kinds of
/// forgiveness, so call it once per tick.
fn takeJump(self: *Player, pressed: bool) ?u8 {
    assert(self.jump_wait_ticks <= JUMP_WAIT_TICKS);
    assert(self.ledge_ticks <= LEDGE_TICKS);
    self.jump_wait_ticks = if (pressed) JUMP_WAIT_TICKS else self.jump_wait_ticks -| 1;
    self.ledge_ticks = if (self.on_ground) LEDGE_TICKS else self.ledge_ticks -| 1;
    if (self.jump_wait_ticks == 0 or self.ledge_ticks == 0) return null;
    const late = LEDGE_TICKS - self.ledge_ticks;
    // Both are spent, so one press cannot jump twice.
    self.jump_wait_ticks = 0;
    self.ledge_ticks = 0;
    return late;
}

/// How far the eyes are below their usual height, in metres. `lead_ticks`
/// reaches back into the last tick, for a frame drawn between two.
pub fn landingDip(self: *const Player, lead_ticks: f32) f32 {
    assert(lead_ticks <= 0);
    assert(self.land_ticks <= LAND_TICKS);
    if (self.land_ticks == 0) return 0;
    const age = @max(@as(f32, @floatFromInt(LAND_TICKS - self.land_ticks)) + lead_ticks, 0);
    const share = if (age < LAND_DOWN_TICKS) age / LAND_DOWN_TICKS else (LAND_TICKS - age) / (LAND_TICKS - LAND_DOWN_TICKS);
    assert(share >= 0);
    assert(share <= 1);
    return share * share * (3 - 2 * share) * @as(f32, @floatFromInt(self.land_drop_mm)) / 1000;
}

/// Ticks since the current swing began, or null without one.
pub fn swingAge(self: *const Player) ?u8 {
    assert(self.melee_ticks <= MELEE_TICKS);
    if (self.melee_ticks == 0) return null;
    return MELEE_TICKS - self.melee_ticks;
}

/// Whether a swing keeps the rifle from firing.
pub fn swingBlocksFire(self: *const Player) bool {
    comptime assert(NO_FIRE_TICKS < MELEE_TICKS);
    const age = swingAge(self) orelse return false;
    return age < NO_FIRE_TICKS;
}

// =============================================================================
// Eye + look helpers (read-only)
// =============================================================================

/// World-space eye position derived from the capsule centre, which is
/// where shots start. The renderer interpolates the same point.
pub fn eyePosition(self: *const Player) math.Vec3 {
    assert(self.position.isFinite());
    const eye = math.Vec3.init(
        self.position.x(),
        self.position.y(),
        self.position.z() + EYE_HEIGHT_FROM_CENTER - landingDip(self, 0),
    );
    assert(eye.isFinite());
    return eye;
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
    assert(self.position.isFinite());
    const body_center = math.Vec3.init(
        self.position.x(),
        self.position.y(),
        self.position.z() + BODY_CENTER_Z_OFFSET_M,
    );
    assert(body_center.isFinite());
    return body_center;
}

/// Unit-length look direction (forward axis of the camera). Combines
/// yaw + pitch.
pub fn lookDirection(self: *const Player) math.Vec3 {
    assert(std.math.isFinite(self.yaw));
    assert(std.math.isFinite(self.pitch));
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
/// renderer's render-rate view angle (Lever 4).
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
    assert(std.math.isFinite(yaw));
    assert(std.math.isFinite(pitch));
    const cy = std.math.cos(yaw);
    const sy = std.math.sin(yaw);
    const cp = std.math.cos(pitch);
    const sp = std.math.sin(pitch);
    const dir = math.Vec3.init(cy * cp, sy * cp, sp);
    // Post-condition: a (yaw, pitch) spherical direction is unit length
    // by construction, and callers (view matrix, aim rays) rely on it.
    assert(dir.isFinite());
    assert(@abs(dir.lengthSquared() - 1.0) < 1e-3);
    return dir;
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
    assert(std.math.isFinite(yaw.*));
    const tau: f32 = 2.0 * std.math.pi;
    if (yaw.* > std.math.pi) yaw.* -= tau;
    if (yaw.* <= -std.math.pi) yaw.* += tau;
    // Post-condition: a single wrap lands in [-π, π] given the
    // per-tick caller never arrives more than one full turn out of
    // range. Bounds are inclusive because -3π wraps onto exactly -π.
    assert(yaw.* >= -std.math.pi);
    assert(yaw.* <= std.math.pi);
}

/// Count the swing down, or start one. A held button swings again as soon
/// as the last swing ends.
fn advanceSwing(self: *Player, pressed: bool) void {
    assert(self.melee_ticks <= MELEE_TICKS);
    if (self.melee_ticks > 0) {
        self.melee_ticks -= 1;
    } else if (pressed) {
        self.melee_ticks = MELEE_TICKS;
        self.melee_spent = false;
    }
    assert(self.melee_ticks <= MELEE_TICKS);
}

/// The horizontal velocity, with what a swing does to it.
fn swingHorizontal(self: *const Player, forward: math.Vec3, wish: math.Vec3, dt_seconds: f32) math.Vec3 {
    assert(@abs(forward.lengthSquared() - 1.0) < 1e-3);
    comptime assert(LUNGE_TICKS < SLOW_TICKS);
    const age = swingAge(self) orelse return steerHorizontal(self.velocity, wish, self.on_ground, dt_seconds);
    if (age < LUNGE_TICKS) return forward.scale(LUNGE_SPEED_M_S);
    // Cut the dash off, or a jump would carry its speed across the map.
    const start = if (age == LUNGE_TICKS) forward.scale(WALK_SPEED_M_S) else self.velocity;
    const share: f32 = if (age < SLOW_TICKS) SLOW_SHARE else 1;
    const result = steerHorizontal(start, wish.scale(share), self.on_ground, dt_seconds);
    assert(result.length() < LUNGE_SPEED_M_S);
    return result;
}

/// Build the target horizontal velocity from the basis + axis
/// commands. Diagonal-normalisation lives here so the caller doesn't
/// have to think about it. Hot-loop-friendly: pure function, all
/// primitive args (CLAUDE rule 20).
///
/// Directions worked out from an angle miss length 1 by a rounding error, so
/// only what is clearly shorter counts as a slower walk.
fn horizontalVelocity(forward: math.Vec3, right: math.Vec3, axis_forward: f32, axis_right: f32) math.Vec3 {
    assert(forward.isFinite());
    assert(right.isFinite());
    assert(std.math.isFinite(axis_forward));
    assert(std.math.isFinite(axis_right));
    const summed = forward.scale(axis_forward).add(right.scale(axis_right));
    const len_sq = summed.lengthSquared();
    // Idle case is the common one; early-out keeps the sqrt out of
    // the no-input frame.
    if (len_sq < 1e-6) return math.Vec3.zero;
    // Keys always ask for full speed. A hog at a walk asks for less, and one
    // that attacks for more. A packet that did would not be read.
    const sprint = @max(axis_forward, 1);
    assert(sprint <= SPRINT_MAX);
    if (len_sq < WALK_SHARE_MAX * WALK_SHARE_MAX) return summed.scale(WALK_SPEED_M_S);
    const inv = 1.0 / std.math.sqrt(len_sq);
    const result = summed.scale(WALK_SPEED_M_S * inv * sprint);
    // Post-condition: re-normalised to exactly that speed, so a
    // diagonal never outruns a cardinal move.
    assert(@abs(result.length() - WALK_SPEED_M_S * sprint) < 1e-2);
    return result;
}

/// Move the horizontal velocity toward `wish` by at most
/// `accel * dt`: quick on the ground, slower in the air, so a jump
/// carries its takeoff speed yet can still be steered. A constant-rate
/// approach (not a lerp) reaches the wish exactly, so a held key
/// settles on `WALK_SPEED_M_S` instead of creeping toward it forever.
/// The vertical lane is dropped here; gravity owns it.
fn steerHorizontal(velocity: math.Vec3, wish: math.Vec3, on_ground: bool, dt_seconds: f32) math.Vec3 {
    assert(velocity.isFinite());
    assert(wish.isFinite());
    assert(wish.z() == 0);
    assert(dt_seconds > 0);
    const accel_m_s2: f32 = if (on_ground) GROUND_ACCEL_M_S2 else AIR_ACCEL_M_S2;
    const step_max = accel_m_s2 * dt_seconds;
    const current = math.Vec3.init(velocity.x(), velocity.y(), 0);
    const delta = wish.sub(current);
    const delta_length = delta.length();
    if (delta_length <= step_max) return wish;
    const result = current.add(delta.scale(step_max / delta_length));
    assert(result.isFinite());
    return result;
}

// =============================================================================
// Tests
// =============================================================================
//
// `update()` requires a BVH pointer. Tests that don't depend on
// collision response use `emptyBvh()` — a stack-friendly,
// `tri_count == 0` Bvh that `moveAndSlide` short-circuits past.
// Tests that *do* depend on the box-map walls build a real BVH on
// the test allocator.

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
fn testArenaBvh() !*accel.Bvh {
    const b = try testing.allocator.create(accel.Bvh);
    accel.initInPlace(b);
    accel.buildFromMesh(b, test_arena.map.vertices, test_arena.map.indices);
    return b;
}

test "initInPlace: feet on the spawn's own floor, exactly so at zero" {
    var p: Player = undefined;
    initInPlace(&p, math.Vec3.init(-10, 0, 1), 0);
    try testing.expectEqual(@as(f32, -10), p.position.x());
    try testing.expectEqual(@as(f32, 0), p.position.y());
    try testing.expectEqual(@as(f32, PLAYER_HEIGHT * 0.5), p.position.z());
    try testing.expect(p.on_ground);
    initInPlace(&p, math.Vec3.init(0, 0, 5.5), 0);
    try testing.expectApproxEqAbs(@as(f32, 4.5), p.position.z() - PLAYER_HEIGHT * 0.5, 1e-5);
}

test "eyePosition lifts capsule centre by EYE_HEIGHT_FROM_CENTER" {
    var p: Player = undefined;
    initInPlace(&p, math.Vec3.init(0, 0, 1), 0);
    const eye = eyePosition(&p);
    try testing.expectEqual(@as(f32, PLAYER_HEIGHT * 0.5 + EYE_HEIGHT_FROM_CENTER), eye.z());
}

test "lookDirection at yaw=0, pitch=0 points along +X" {
    var p: Player = undefined;
    initInPlace(&p, math.Vec3.z_axis, 0);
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
    initInPlace(&p, math.Vec3.z_axis, 0);
    update(&p, &input_state.zero_command, 1.0 / 128.0, bvh);
    try testing.expectEqual(@as(f32, 0), p.position.x());
    try testing.expectEqual(@as(f32, 0), p.position.y());
}

test "update with W (move_forward=1) advances along forward axis" {
    const bvh = try emptyBvh();
    defer testing.allocator.destroy(bvh);

    var p: Player = undefined;
    initInPlace(&p, math.Vec3.z_axis, 0); // Facing +X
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
    initInPlace(&p, math.Vec3.z_axis, 0); // Facing +X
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

test "update ramps to walk speed on the ground and coasts in the air" {
    // Goal: pin the momentum contract. Methodology: from rest, one
    // tick of W must give exactly GROUND_ACCEL * dt of speed (an
    // instant-velocity controller gives the full 6 m/s); 13 ticks
    // (0.1016 s) must land exactly on WALK_SPEED, not past it. Then,
    // airborne at full speed with W released, one tick must shed only
    // AIR_ACCEL * dt, the slower rate that makes jumps carry.
    const bvh = try emptyBvh();
    defer testing.allocator.destroy(bvh);
    const dt: f32 = 1.0 / 128.0;

    var p: Player = undefined;
    initInPlace(&p, math.Vec3.z_axis, 0); // Facing +X
    var cmd = input_state.zero_command;
    cmd.move_forward = 1;
    update(&p, &cmd, dt, bvh);
    try testing.expectApproxEqAbs(GROUND_ACCEL_M_S2 * dt, p.velocity.x(), 1e-4);
    var tick: u32 = 1;
    // The empty BVH has no floor, so pin `on_ground` each tick to keep
    // the ground rate.
    while (tick < 13) : (tick += 1) {
        p.on_ground = true;
        update(&p, &cmd, dt, bvh);
    }
    try testing.expectApproxEqAbs(WALK_SPEED_M_S, p.velocity.x(), 1e-4);

    p.position = math.Vec3.init(0, 0, PLAYER_HEIGHT * 0.5 + 4);
    p.on_ground = false;
    update(&p, &input_state.zero_command, dt, bvh);
    try testing.expectApproxEqAbs(WALK_SPEED_M_S - AIR_ACCEL_M_S2 * dt, p.velocity.x(), 1e-4);
}

test "update with mouse_delta_x rotates yaw" {
    const bvh = try emptyBvh();
    defer testing.allocator.destroy(bvh);

    var p: Player = undefined;
    initInPlace(&p, math.Vec3.z_axis, 0);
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
    initInPlace(&p, math.Vec3.z_axis, 0);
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
    initInPlace(&p, math.Vec3.z_axis, 0);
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
    initInPlace(&p, math.Vec3.z_axis, 0);
    p.position = math.Vec3.init(0, 0, PLAYER_HEIGHT * 0.5 + 4); // 4 m above floor
    p.on_ground = false;

    update(&p, &input_state.zero_command, 0.1, bvh);
    // After 0.1 s of free-fall, vz = -gravity * 0.1.
    try testing.expectApproxEqAbs(-GRAVITY_M_S2 * 0.1, p.velocity.z(), 0.01);
    try testing.expect(p.position.z() < PLAYER_HEIGHT * 0.5 + 4);
}

test "capsule sweep keeps the player inside the arena (Pass 7.2 replacement for AABB clamp)" {
    // Spawn the player at a position deep inside the wall and run
    // one tick. The capsule push-out should restore the centre to
    // a position no more than `ARENA_HALF` from the origin in any
    // axis, with `on_ground = true` for the floor contact.
    const bvh = try testArenaBvh();
    defer testing.allocator.destroy(bvh);

    var p: Player = undefined;
    initInPlace(&p, math.Vec3.init(test_arena.ARENA_HALF - 1.0, 0, 1), 0);
    // Walk into the +X wall hard — should be stopped by push-out.
    var cmd = input_state.zero_command;
    cmd.move_forward = 1;
    update(&p, &cmd, 1.0 / 128.0, bvh);
    try testing.expect(p.position.x() < test_arena.ARENA_HALF);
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
    const bvh = try testArenaBvh();
    defer testing.allocator.destroy(bvh);

    var p: Player = undefined;
    initInPlace(&p, math.Vec3.init(test_arena.ARENA_HALF - 1.0, 0, 1), 0);
    var cmd = input_state.zero_command;
    cmd.move_forward = 1;
    // Multi-tick walk so the capsule definitely reaches the wall.
    var i: u32 = 0;
    while (i < 64) : (i += 1) update(&p, &cmd, 1.0 / 128.0, bvh);
    try testing.expect(p.position.x() < test_arena.ARENA_HALF);
    try testing.expect(p.position.x() > test_arena.ARENA_HALF - 2.0); // got close
}

test "capsule sweep stays grounded on a flat floor across many ticks" {
    // Resting player + zero command + 64 ticks: the capsule should
    // remain at PLAYER_HEIGHT/2 with on_ground true the whole time.
    // Without the on-ground vz=0 zeroing in `update`, gravity would
    // keep accumulating downward velocity each tick and the
    // closest-distance test would oscillate.
    const bvh = try testArenaBvh();
    defer testing.allocator.destroy(bvh);

    var p: Player = undefined;
    initInPlace(&p, math.Vec3.z_axis, 0);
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
    initInPlace(&p, math.Vec3.z_axis, 0.3);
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

/// Metres covered in `seconds` of holding W, with or without melee held.
fn runDistance(bvh: *const accel.Bvh, seconds: u32, melee: u8) f32 {
    var p: Player = undefined;
    initInPlace(&p, math.Vec3.init(-14, 0, 1), 0);
    var cmd = input_state.zero_command;
    cmd.move_forward = 1;
    cmd.melee = melee;
    for (0..seconds * 128) |_| update(&p, &cmd, 1.0 / 128.0, bvh);
    return p.position.x() + 14;
}

test "a melee dashes at once, and swinging never outruns running" {
    const bvh = try emptyBvh();
    defer testing.allocator.destroy(bvh);
    var p: Player = undefined;
    initInPlace(&p, math.Vec3.z_axis, std.math.pi / 2.0);
    var cmd = input_state.zero_command;
    cmd.melee = 1;
    for (0..LUNGE_TICKS) |_| update(&p, &cmd, 1.0 / 128.0, bvh);
    // Along the view, which is +Y here.
    try testing.expectApproxEqAbs(@as(f32, 0), p.position.x(), 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 1.2), p.position.y(), 0.05);
    try testing.expect(swingBlocksFire(&p));

    // The empty BVH has no floor, so this falls: the air is the case where
    // speed lasts longest.
    try testing.expect(runDistance(bvh, 4, 1) <= runDistance(bvh, 4, 0));
}

test "a held melee button swings again only when the swing is over" {
    const bvh = try emptyBvh();
    defer testing.allocator.destroy(bvh);
    var p: Player = undefined;
    initInPlace(&p, math.Vec3.z_axis, 0);
    var cmd = input_state.zero_command;
    cmd.melee = 1;
    var starts: u32 = 0;
    for (0..2 * @as(u32, MELEE_TICKS) + 2) |_| {
        update(&p, &cmd, 1.0 / 128.0, bvh);
        starts += @intFromBool(swingAge(&p) == 0);
        if (swingAge(&p) == 0) p.melee_spent = true;
    }
    try testing.expectEqual(2, starts);
}

/// A 10 m floor up to x = 5 with a ramp down from it, 2 m over 6 m, onto a
/// lower floor.
fn slopeBvh() !*accel.Bvh {
    const Slope = struct {
        const top: f32 = 2;
        const vertices = [_]geom.Vertex{
            corner(-5, -4, top), corner(5, -4, top), corner(5, 4, top), corner(-5, 4, top),
            corner(11, -4, 0),   corner(11, 4, 0),   corner(30, -4, 0), corner(30, 4, 0),
        };
        const indices = [_]u32{ 0, 1, 2, 0, 2, 3, 1, 4, 5, 1, 5, 2, 4, 6, 7, 4, 7, 5 };
        fn corner(x: f32, y: f32, z: f32) geom.Vertex {
            return .{ .position = math.Vec3.init(x, y, z), .normal = math.Vec3.z_axis };
        }
    };
    const b = try testing.allocator.create(accel.Bvh);
    accel.initInPlace(b);
    accel.buildFromMesh(b, &Slope.vertices, &Slope.indices);
    return b;
}

fn standOnSlope(x: f32, floor: f32) Player {
    var p: Player = undefined;
    initInPlace(&p, math.Vec3.init(x, 0, 1), 0);
    p.position = math.Vec3.init(x, 0, floor + PLAYER_HEIGHT * 0.5);
    return p;
}

test "a runner keeps to a ramp on the way down, at running speed" {
    // Runs from the top floor, down the ramp and onto the lower floor. A
    // runner who left the ramp could not jump and would steer like a leaf.
    const bvh = try slopeBvh();
    defer testing.allocator.destroy(bvh);
    var p = standOnSlope(2, 2);
    var cmd = input_state.zero_command;
    cmd.move_forward = 1;
    for (0..13) |_| update(&p, &cmd, 1.0 / 128.0, bvh);
    const start = p.position.x();
    for (0..256) |_| {
        update(&p, &cmd, 1.0 / 128.0, bvh);
        try testing.expect(p.on_ground);
        try testing.expectEqual(0, p.land_ticks);
    }
    try testing.expectApproxEqAbs(start + 2 * WALK_SPEED_M_S, p.position.x(), 0.02);
    try testing.expectApproxEqAbs(PLAYER_HEIGHT * 0.5, p.position.z(), 1e-2);
}

test "someone in a gap narrower than themselves still stands, jumps and walks out" {
    // A floor along y between two walls 5 cm too close, 1 m high and open
    // at both ends. Skyline has such a gap between a crate and a ramp.
    const Gap = struct {
        fn at(x: f32, y: f32, z: f32) geom.Vertex {
            return .{ .position = math.Vec3.init(x, y, z), .normal = math.Vec3.z_axis };
        }
        const side = PLAYER_RADIUS - 0.025;
        const vertices = [_]geom.Vertex{
            at(-5, -5, 0),    at(5, -5, 0),    at(5, 5, 0),     at(-5, 5, 0),
            at(-side, -1, 0), at(-side, 1, 0), at(-side, 1, 1), at(-side, -1, 1),
            at(side, -1, 0),  at(side, 1, 0),  at(side, 1, 1),  at(side, -1, 1),
        };
        const indices = [_]u32{ 0, 1, 2, 0, 2, 3, 4, 5, 6, 4, 6, 7, 8, 9, 10, 8, 10, 11 };
    };
    const bvh = try testing.allocator.create(accel.Bvh);
    defer testing.allocator.destroy(bvh);
    accel.initInPlace(bvh);
    accel.buildFromMesh(bvh, &Gap.vertices, &Gap.indices);

    var p: Player = undefined;
    initInPlace(&p, math.Vec3.z_axis, 0);
    p.position = math.Vec3.init(0, 0, PLAYER_HEIGHT * 0.5 + 0.2);
    p.on_ground = false;
    var cmd = input_state.zero_command;
    for (0..64) |_| update(&p, &cmd, 1.0 / 128.0, bvh);
    for (0..128) |_| {
        update(&p, &cmd, 1.0 / 128.0, bvh);
        try testing.expect(p.on_ground);
        try testing.expectApproxEqAbs(PLAYER_HEIGHT * 0.5, p.position.z(), 1e-2);
    }
    cmd.jump = 1;
    update(&p, &cmd, 1.0 / 128.0, bvh);
    cmd.jump = 0;
    var top: f32 = 0;
    for (0..128) |_| {
        update(&p, &cmd, 1.0 / 128.0, bvh);
        top = @max(top, p.position.z());
    }
    try testing.expect(top > PLAYER_HEIGHT * 0.5 + 1);
    p.yaw = std.math.pi / 2.0;
    cmd.move_forward = 1;
    for (0..128) |_| update(&p, &cmd, 1.0 / 128.0, bvh);
    try testing.expect(p.position.y() > 2);
}

test "standing on a ramp does not creep down it" {
    const bvh = try slopeBvh();
    defer testing.allocator.destroy(bvh);
    var p = standOnSlope(8, 1.05);
    for (0..64) |_| update(&p, &input_state.zero_command, 1.0 / 128.0, bvh);
    const rest = p.position;
    try testing.expect(p.on_ground);
    for (0..256) |_| update(&p, &input_state.zero_command, 1.0 / 128.0, bvh);
    try testing.expect(p.position.sub(rest).length() < 1e-3);
}

test "a lift carries feet a metre above a floor 1.5 m over its top" {
    // Maps are built to this height. Lower strands riders below the floor,
    // and higher throws them over walls the map relies on. Whoever jumps in,
    // falls in, or barely sinks into the top must get there too, and soon.
    const bvh = try emptyBvh();
    defer testing.allocator.destroy(bvh);
    bvh.updrafts = &.{.{ .min = math.Vec3.init(-1, -1, 0), .max = math.Vec3.init(1, 1, 3) }};
    const floor = 4.5;
    for ([_]struct { height: f32, speed: f32, jump: f32 }{
        .{ .height = 0.9, .speed = 0, .jump = 0 },
        .{ .height = 0.9, .speed = 0, .jump = 1 },
        .{ .height = 2.9, .speed = -7, .jump = 0 },
        .{ .height = 3, .speed = -0.1, .jump = 0 },
    }) |entry| {
        var p: Player = undefined;
        initInPlace(&p, math.Vec3.z_axis, 0);
        p.position = math.Vec3.init(0, 0, entry.height);
        p.velocity = math.Vec3.init(0, 0, entry.speed);
        p.on_ground = entry.speed == 0;
        var cmd = input_state.zero_command;
        cmd.jump = entry.jump;
        var feet: f32 = 0;
        for (0..256) |_| {
            update(&p, &cmd, 1.0 / 128.0, bvh);
            feet = @max(feet, p.position.z() - PLAYER_HEIGHT * 0.5);
        }
        try testing.expectApproxEqAbs(floor + 1, feet, 0.15);
    }
}

/// Step off into empty air and press jump for the one tick `press`. Writes
/// the height after each tick.
fn ledgeArc(bvh: *const accel.Bvh, press: u32, out: *[128]f32) void {
    var p: Player = undefined;
    initInPlace(&p, math.Vec3.z_axis, 0);
    for (out, 0..) |*height, tick| {
        var cmd = input_state.zero_command;
        cmd.jump = if (tick == press) 1 else 0;
        update(&p, &cmd, 1.0 / 128.0, bvh);
        height.* = p.position.z();
    }
}

test "a jump just after a ledge works, but never beats one from the ledge" {
    // Without a floor the first tick is the last one on the ground, so a
    // press at tick 0 is on time. Reaching higher or farther with a late
    // press would open ways off maps that were checked with on-time jumps.
    const bvh = try emptyBvh();
    defer testing.allocator.destroy(bvh);
    var on_time: [128]f32 = undefined;
    ledgeArc(bvh, 0, &on_time);
    var fall: [128]f32 = undefined;
    ledgeArc(bvh, 1000, &fall);
    for ([_]u32{ 1, 6, LEDGE_TICKS - 1 }) |press| {
        var late: [128]f32 = undefined;
        ledgeArc(bvh, press, &late);
        try testing.expect(late[60] > fall[60] + 1.5);
        for (late, on_time) |height, best| try testing.expect(height <= best + 1e-3);
    }
    var missed: [128]f32 = undefined;
    ledgeArc(bvh, LEDGE_TICKS, &missed);
    try testing.expectEqual(fall, missed);
}

test "a jump pressed just before landing happens on landing, once" {
    const bvh = try slopeBvh();
    defer testing.allocator.destroy(bvh);
    for ([_]u32{ 8, 40 }, [_]u32{ 1, 0 }) |ticks_early, jumps_expected| {
        // Find when an untouched fall lands, then press before that.
        var landing: u32 = 0;
        var p = standOnSlope(0, 3);
        p.on_ground = false;
        while (!p.on_ground) : (landing += 1) update(&p, &input_state.zero_command, 1.0 / 128.0, bvh);
        p = standOnSlope(0, 3);
        p.on_ground = false;
        var jumps: u32 = 0;
        for (0..landing + 256) |tick| {
            var cmd = input_state.zero_command;
            cmd.jump = if (tick + ticks_early == landing) 1 else 0;
            const before = p.velocity.z();
            update(&p, &cmd, 1.0 / 128.0, bvh);
            if (p.velocity.z() > before + 1 and p.velocity.z() > 0) jumps += 1;
        }
        try testing.expectEqual(jumps_expected, jumps);
    }
}

test "the eyes dip after a hard landing, smoothly, and come back" {
    const bvh = try slopeBvh();
    defer testing.allocator.destroy(bvh);
    var p = standOnSlope(0, 2);
    var cmd = input_state.zero_command;
    cmd.jump = 1;
    update(&p, &cmd, 1.0 / 128.0, bvh);
    for (0..200) |_| {
        if (p.on_ground) break;
        update(&p, &input_state.zero_command, 1.0 / 128.0, bvh);
    }
    try testing.expect(p.on_ground);
    var deepest: f32 = 0;
    var last: f32 = 0;
    for (0..LAND_TICKS + 1) |_| {
        const dip = landingDip(&p, 0);
        try testing.expectApproxEqAbs(p.position.z() + EYE_HEIGHT_FROM_CENTER - dip, eyePosition(&p).z(), 1e-6);
        // No jolt: under 2 cm between two ticks.
        try testing.expect(@abs(dip - last) < 0.02);
        deepest = @max(deepest, dip);
        last = dip;
        update(&p, &input_state.zero_command, 1.0 / 128.0, bvh);
    }
    try testing.expect(deepest > 0.04);
    try testing.expect(deepest < 0.10);
    try testing.expectEqual(0, landingDip(&p, 0));
}
