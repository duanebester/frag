//! The first-person rifle's motion: recoil, sway, bob, raise, and aim, and
//! what the player's body does to the camera.
//!
//! Everything here is for show. Shots leave the eye along the crosshair in
//! `sim/weapons.zig` and never read this state, so the kick you see cannot
//! change where a bullet lands, and two machines cannot disagree about it.
//! The camera only rolls and zooms, both about the crosshair, so what is
//! under the crosshair stays there.
//!
//! The rifle is placed relative to the camera, not in the world. Its depth
//! is squeezed toward the near plane, so it never cuts into a wall the
//! player stands against, and it needs no depth clear, which would end the
//! encoder all passes share.
//!
//! Rifle space: +X forward, +Y left, +Z up, as in `geom/rifle.zig`.

const std = @import("std");
const assert = std.debug.assert;

const buffers = @import("buffers.zig");
const gfx_camera = @import("camera.zig");
const guns = @import("../guns/guns.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const objc = @import("../platform/objc.zig");
const rifle = @import("../geom/rifle.zig");
const shaders = @import("shaders.zig");
const snapshot = @import("../core/snapshot.zig");
const weapons = @import("../sim/weapons.zig");

/// Share of the depth range the rifle uses. The world's nearest surface is
/// a body radius away, which lands far behind this.
const DEPTH_SHARE: f32 = 0.1;

/// One shot adds this much kick at once, then `KICK_PUSH` more over the
/// next ~40 ms, so the gun snaps back rather than easing back.
const KICK_SNAP: f32 = 0.6;
const KICK_PUSH: f32 = 24.0;
/// How fast the kick settles, per second. A three-round burst stacks to
/// about twice one shot; `KICK_MAX` bounds anything faster.
const KICK_SETTLE: f32 = 22.0;
const KICK_MAX: f32 = 2.2;
/// What one unit of kick does to the gun.
const KICK_BACK_M: f32 = 0.030;
const KICK_CLIMB_RAD: f32 = 0.030;
const KICK_ROLL_RAD: f32 = 0.030;
const BOLT_TRAVEL_M: f32 = 0.045;

/// The sniper kicks as hard with one shot as the rifle does with a burst.
const SNIPER_KICK: f32 = 1.8;

const FLASH_SECONDS: f32 = 0.050;

/// The gun trails a turn by this share of it, up to a limit.
const SWAY_SHARE: f32 = 0.30;
const SWAY_SETTLE: f32 = 10.0;
const SWAY_MAX_RAD: f32 = 0.09;

/// Ground covered by one left-right swing, matching the runners' stride.
const STRIDE_LENGTH_M: f32 = 2.6;
const FULL_BOB_MPS: f32 = 6.0;
/// Small, because the rifle is close: a centimetre moves the muzzle about
/// 27 pixels on a 5K screen. The drop goes twice per swing, so it has to be
/// smaller yet or a run reads as jitter.
const BOB_SIDE_M: f32 = 0.005;
const BOB_DROP_M: f32 = 0.0025;
/// Falling floats the gun up, and rising presses it down.
const FLOAT_PER_MPS: f32 = 0.004;
const FLOAT_MAX_M: f32 = 0.030;

/// The arms carry the rifle like a weight on a spring: it trails when the
/// player speeds up, and swings past its rest when they stop or land.
const CARRY_RATE: f32 = 14.0;
/// Below 1 the spring overshoots, here by about a fifth.
const CARRY_DAMPING: f32 = 0.45;
const TRAIL_PER_MPS: f32 = 0.003;
/// Downward speed the rifle gets from each m/s of a landing.
const LAND_PUSH: f32 = 0.10;

/// Running sideways leans the head into it, 1.1 degrees at full speed.
const LEAN_PER_MPS: f32 = 0.0033;
const LEAN_SETTLE: f32 = 9.0;
/// One unit of kick turns the picture 0.3 degrees and draws it 1.2% closer.
const HEAD_ROLL_RAD: f32 = 0.005;
const HEAD_PUNCH: f32 = 0.012;
/// A blast nearby rattles the head for a moment. It only rolls and zooms,
/// so even then the crosshair stays on what the shots will hit.
const BLAST_FELT_M: f32 = 20;
const BLAST_SHAKE_S: f32 = 0.50;
const BLAST_ROLL_RAD: f32 = 0.030;
const BLAST_PUNCH: f32 = 0.045;

/// A melee swing drives the rifle across the view, barrel to the left. It
/// is out when the simulation's hits land and back when it can fire.
const SWING_OUT_S: f32 = 0.07;
const SWING_BACK_FROM_S: f32 = 0.17;
const SWING_BACK_BY_S: f32 = 0.42;
const SWING_MOVE_M: math.Vec3 = math.Vec3.init(0.10, 0.20, 0.05);
const SWING_TURN_RAD: f32 = 1.05;
const SWING_ROLL_RAD: f32 = -0.65;

/// A throw needs the front hand, so the rifle dips out of its way.
const TOSS_OUT_S: f32 = 0.08;
const TOSS_BACK_FROM_S: f32 = 0.14;
const TOSS_BACK_BY_S: f32 = 0.34;
const TOSS_MOVE_M: math.Vec3 = math.Vec3.init(-0.06, -0.07, -0.13);
const TOSS_ROLL_RAD: f32 = 0.55;
const TOSS_DROP_RAD: f32 = 0.30;

/// A reload swings the barrel to the left and leans the top away, which
/// brings the magazine into view below the crosshair. It is level again when
/// the simulation lets it fire.
const RELOAD_TIPPED_S: f32 = 1.22;
const RELOAD_SETTLE: f32 = 13.0;
const RELOAD_TURN_RAD: f32 = 0.45;
const RELOAD_ROLL_RAD: f32 = 0.50;
const RELOAD_RAISE_RAD: f32 = 0.10;
/// The same with a suppressor on, whose far end would cover the crosshair.
const RELOAD_RAISE_LONG_RAD: f32 = 0;
/// Where that puts the underside of the magazine from the eye. Fixed on the
/// screen and not on the rifle, because guns carry their magazines in front
/// of the grip or behind it.
const RELOAD_SHOWS_M: math.Vec3 = math.Vec3.init(0.50, -0.13, -0.28);

/// The old magazine falls free while the hand goes down for a new one. Both
/// are out of sight when the magazine drawn becomes the new one.
const MAGAZINE_FREE_S: f32 = 0.10;
const MAGAZINE_PUSH_MPS: f32 = 0.3;
const MAGAZINE_FALL_MPS2: f32 = 9.0;
const MAGAZINE_NEW_S: f32 = 0.40;
const HAND_DOWN_FROM_S: f32 = 0.04;
const HAND_DOWN_BY_S: f32 = 0.34;
/// It stops just under the well, then pushes the magazine home.
const HAND_UP_BY_S: f32 = 0.68;
const SEAT_FROM_S: f32 = 0.74;
const SEAT_BY_S: f32 = 0.82;
const HAND_BACK_FROM_S: f32 = 0.92;
const HAND_BACK_BY_S: f32 = 1.20;
/// Far enough to leave the screen, sleeve included.
const HAND_DROP_M: f32 = 0.42;
const SEAT_M: f32 = 0.045;
/// Turns the arm on the magazine so that it comes from the player's left.
const HAND_TURN_RAD: f32 = -0.45;
/// How far the push lifts the rifle, and how fast it settles, per second.
const SEAT_LIFT_M: f32 = 0.012;
const SEAT_SETTLE: f32 = 14.0;
/// A swing or a throw ends the reload at once, but the hand still has to
/// travel back.
const CANCEL_SETTLE: f32 = 20.0;

/// Share of the flash that still leaves a suppressor.
const SUPPRESSED_FLASH: f32 = 0.25;

const AIM_SECONDS: f32 = 0.12;
/// How far up the rifle is when the view through the scope takes over. It
/// is no longer drawn from there, or its own scope would fill the screen.
const SCOPE_FROM: f32 = 0.6;
/// How far in front of the eye the window of an open sight is held. At arm's
/// length it would be too small to look through.
const HOLO_RELIEF_M: f32 = 0.13;
/// Share of the kick left there. All of it would push the sight into the eye.
const HOLO_KICK: f32 = 0.35;
/// Share of the lean, the jolt of a shot and the rifle's own motion left
/// while zoomed, because the scope magnifies all of it.
const AIM_LOOSE: f32 = 0.2;

/// Lowered pose the rifle comes up from at spawn.
const LOWER_M: f32 = 0.22;
const LOWER_RAD: f32 = 0.7;
const RAISE_SETTLE: f32 = 9.0;
/// The rifle takes about a tenth of a second to go from sun to shade, as
/// long as it takes to carry it across the line at a run.
const SHADE_SETTLE: f32 = 18.0;

pub const Viewmodel = struct {
    /// The gun held, which is the only thing here that outlives a frame of
    /// motion unchanged.
    fit: rifle.Fit,
    last_ns: u64,
    seen_fire_ns: u64,
    shots: u32,
    kick: f32,
    kick_speed: f32,
    yaw: f32,
    pitch: f32,
    sway_yaw: f32,
    sway_pitch: f32,
    bob_angle: f32,
    bob_size: f32,
    /// Where the arms hold the rifle against its rest, forward, left and
    /// up, and how fast it moves there.
    carry: math.Vec3,
    carry_speed: math.Vec3,
    /// Vertical speed of a player in the air, 0 on the ground.
    rise: f32,
    /// Head roll, positive to the right.
    lean: f32,
    /// How a blast rolls the head, and how far it punches the view in.
    shake_roll: f32,
    shake_punch: f32,
    /// 0 lowered out of sight, 1 held ready.
    raised: f32,
    /// 0 held ready, 1 fully across the view.
    swing: f32,
    /// 0 held ready, 1 out of the throwing hand's way.
    toss: f32,
    /// 0 held level, 1 tipped for a reload.
    tipped: f32,
    swap: Swap,
    /// 0 in the sun, 1 in the level's shade.
    shade: f32,
    /// 0 held ready, 1 sighted. Moves at a steady rate, so it reaches both
    /// ends exactly; `aimed` smooths it.
    aim: f32,
    rounds: u8,
    low_rounds: u8,
    /// Whether the gun wears a suppressor.
    suppressed: bool,
};

/// How far a reload has moved the parts it moves. All 0 while the rifle is
/// loaded.
const Swap = struct {
    /// How far the magazine and the front hand are below their places.
    magazine_m: f32 = 0,
    hand_m: f32 = 0,
    /// 0 with the hand under the handguard, 1 under the magazine.
    reach: f32 = 0,
    /// The push that seats the magazine, felt by the whole rifle.
    lift_m: f32 = 0,
};

pub fn initInPlace(self: *Viewmodel, fit: *const rifle.Fit) void {
    self.* = std.mem.zeroes(Viewmodel);
    self.fit = fit.*;
    assert(self.raised == 0);
    assert(self.kick == 0);
}

/// Hold another gun. It comes up from below, as after a respawn.
pub fn takeUp(self: *Viewmodel, fit: *const rifle.Fit) void {
    assert(fit.zoom >= 1);
    self.fit = fit.*;
    self.raised = 0;
    self.aim = 0;
    self.swap = .{};
    self.tipped = 0;
    assert(lensScale(self) == 1);
}

/// Build and upload the gun once at startup.
pub noinline fn meshInitInPlace(self: *buffers.StaticMesh, device: objc.Id, gpa: std.mem.Allocator, gun: *const rifle.Gun) !void {
    assert(device != null);
    const bench = try gpa.create(rifle.Workbench);
    defer gpa.destroy(bench);

    const model = rifle.build(bench, gun);
    // `StaticMesh` carries occlusion for the level. A gun has none baked.
    const unoccluded = try gpa.alloc(f32, model.vertices.len);
    defer gpa.free(unoccluded);

    @memset(unoccluded, 1.0);
    assert(model.vertices.len == unoccluded.len);
    buffers.initInPlace(self, device, model.vertices, model.indices, unoccluded);
}

pub const UpdateInputs = struct {
    now_ns: u64,
    /// Time of the newest local shot, 0 for never.
    last_fire_ns: u64,
    view_yaw: f32,
    view_pitch: f32,
    velocity: math.Vec3,
    on_ground: bool,
    dead: bool,
    /// Something in the level is between the eye and the sun.
    shaded: bool,
    /// Seconds into a melee swing, null without one.
    swing_s: ?f32,
    /// The same for a throw.
    throw_s: ?f32,
    /// The same for a reload.
    reload_s: ?f32,
    /// The player wants the scope. See `canAim`.
    aiming: bool,
    /// Shown on the rifle.
    rounds: u8,
    weapon: snapshot.WeaponKind,
    suppressed: bool,
};

/// Step the motion by one rendered frame.
pub fn update(self: *Viewmodel, inputs: UpdateInputs) void {
    assert(inputs.velocity.isFinite());
    assert(inputs.last_fire_ns <= inputs.now_ns);
    // A stall must not throw the gun, so one frame counts for 0.1 s at most.
    const step_s = @min(secondsSince(self.last_ns, inputs.now_ns), 0.1);
    self.last_ns = inputs.now_ns;

    settleKick(self, step_s);
    if (inputs.last_fire_ns != self.seen_fire_ns) {
        self.seen_fire_ns = inputs.last_fire_ns;
        self.shots +%= 1;
        const heft: f32 = switch (inputs.weapon) {
            .rifle => 1,
            .sniper => SNIPER_KICK,
            // Lighter than a rifle, and nothing at the shoulder.
            .pistol => 1.4,
        };
        self.kick = @min(self.kick + KICK_SNAP * heft, KICK_MAX);
        self.kick_speed += KICK_PUSH * heft;
    }

    const turn = 2.0 * std.math.pi;
    const yaw_change = @mod(inputs.view_yaw - self.yaw + std.math.pi, turn) - std.math.pi;
    self.sway_yaw = trail(self.sway_yaw, yaw_change, step_s);
    self.sway_pitch = trail(self.sway_pitch, inputs.view_pitch - self.pitch, step_s);
    self.yaw = inputs.view_yaw;
    self.pitch = inputs.view_pitch;

    const velocity = inputs.velocity;
    const speed = @sqrt(velocity.x() * velocity.x() + velocity.y() * velocity.y());
    self.bob_angle = @mod(self.bob_angle + speed * step_s / STRIDE_LENGTH_M * turn, turn);
    const bob_target = if (inputs.on_ground) @min(speed / FULL_BOB_MPS, 1.0) else 0.0;
    self.bob_size += (bob_target - self.bob_size) * settled(10.0, step_s);
    carryRifle(self, inputs, step_s);

    self.swing = outAndBack(inputs.swing_s, .{ .out = SWING_OUT_S, .back_from = SWING_BACK_FROM_S, .back_by = SWING_BACK_BY_S });
    self.toss = outAndBack(inputs.throw_s, .{ .out = TOSS_OUT_S, .back_from = TOSS_BACK_FROM_S, .back_by = TOSS_BACK_BY_S });
    self.swap = if (inputs.reload_s) |age| swapAt(age) else swapEased(self.swap, 1.0 - settled(CANCEL_SETTLE, step_s));
    // Eased and not timed, because a swing or a throw can end it at any moment.
    const tip_target: f32 = if (inputs.reload_s) |age| (if (age < RELOAD_TIPPED_S) 1 else 0) else 0;
    self.tipped += (tip_target - self.tipped) * settled(RELOAD_SETTLE, step_s);
    self.shade += (@as(f32, if (inputs.shaded) 1 else 0) - self.shade) * settled(SHADE_SETTLE, step_s);
    self.rounds = inputs.rounds;
    self.suppressed = inputs.suppressed;
    self.low_rounds = weapons.specOf(inputs.weapon).low_rounds;

    const aim_step = step_s / AIM_SECONDS;
    self.aim = std.math.clamp(if (inputs.aiming and canAim(&inputs)) self.aim + aim_step else self.aim - aim_step, 0, 1);

    // Dropped at once on death, so a respawn always raises it again.
    self.raised = if (inputs.dead) 0.0 else self.raised + (1.0 - self.raised) * settled(RAISE_SETTLE, step_s);
    assert(self.raised >= 0);
    assert(self.raised <= 1);
}

/// Whether the rifle is on the shoulder. A swing, a throw, a reload or a
/// death takes it off.
pub fn canAim(inputs: *const UpdateInputs) bool {
    if (inputs.swing_s) |age| assert(age >= 0);
    if (inputs.reload_s) |age| assert(age >= 0);
    return !inputs.dead and inputs.swing_s == null and inputs.throw_s == null and inputs.reload_s == null;
}

/// How much of the view through the scope to show, 0 to 1. Above 0 the
/// rifle itself is not drawn. An open sight always shows the rifle.
pub fn scopeShare(self: *const Viewmodel) f32 {
    return if (self.fit.sight == .scope) sightShare(self) else 0;
}

/// Whether the red ring of an open sight takes the crosshair's place.
pub fn showsRing(self: *const Viewmodel) bool {
    return self.fit.sight == .holo and sightShare(self) > 0;
}

/// How far the sight has come up to the eye, once it is close enough to use.
fn sightShare(self: *const Viewmodel) f32 {
    const share = std.math.clamp((ramp(self.aim) - SCOPE_FROM) / (1.0 - SCOPE_FROM), 0, 1);
    assert(share >= 0);
    assert(share <= 1);
    return share;
}

/// Size of the picture's half height against the unzoomed view, for
/// `Camera.zoom` and the mouse. Exactly 1 when not aiming.
pub fn lensScale(self: *const Viewmodel) f32 {
    assert(self.fit.zoom >= 1);
    const zoomed = 1.0 / self.fit.zoom;
    const scale = 1.0 - (1.0 - zoomed) * ramp(self.aim);
    assert(scale >= zoomed - 1e-6);
    assert(scale <= 1);
    return scale;
}

/// Roll and zoom `camera` for this frame: the sight's lens, the lean of a
/// strafe and the jolt of a shot.
pub fn moveHead(self: *const Viewmodel, camera: *gfx_camera.Camera) void {
    const loose = looseness(self);
    const roll = (self.lean + self.kick * HEAD_ROLL_RAD * shotSide(self) + self.shake_roll) * loose;
    assert(@abs(roll) < 0.1);
    const axes = viewAxes(camera);
    camera.up = axes.up.scale(@cos(roll)).sub(axes.left.scale(@sin(roll)));
    camera.zoom(lensScale(self) * (1.0 - (self.kick * HEAD_PUNCH + self.shake_punch) * loose));
    assert(camera.up.isFinite());
}

/// Shake the head for the blasts in `snap`. Each shake is a formula of the
/// blast's age and distance, so it is the same at any frame rate. The
/// strongest one counts, or a pile of grenades would turn the view over.
pub fn feelBlasts(self: *Viewmodel, snap: *const snapshot.WorldSnapshot, eye: math.Vec3, alpha: f32) void {
    assert(eye.isFinite());
    assert(alpha >= 0);
    var strongest: f32 = 0;
    self.shake_roll = 0;
    self.shake_punch = 0;
    for (snap.projectiles[0..snap.projectile_count]) |*shown| {
        if (shown.state != .burst) continue;
        const age_s = (@as(f32, @floatFromInt(shown.ticks)) + alpha) / limits.SIM_HZ;
        const near = @max(1 - shown.position.sub(eye).length() / BLAST_FELT_M, 0);
        const fade = @max(1 - age_s / BLAST_SHAKE_S, 0);
        const strength = near * fade * fade;
        if (strength <= strongest) continue;
        strongest = strength;
        self.shake_roll = BLAST_ROLL_RAD * strength * @sin(age_s * 48);
        self.shake_punch = BLAST_PUNCH * strength * @cos(age_s * 36);
    }
    assert(@abs(self.shake_roll) <= BLAST_ROLL_RAD);
    assert(@abs(self.shake_punch) <= BLAST_PUNCH);
}

/// Where shots leave the gun, in its own space.
fn muzzleOf(self: *const Viewmodel) math.Vec3 {
    assert(self.fit.muzzle.isFinite());
    return if (self.suppressed) self.fit.muzzle.add(math.Vec3.x_axis.scale(rifle.SUPPRESSOR_M)) else self.fit.muzzle;
}

/// How far the barrel is from where the sim starts tracers, in the world.
/// The sim does not know who is aiming, how the rifle swings, or where the
/// barrel of this one ends.
pub fn barrelShift(self: *const Viewmodel, camera: *const gfx_camera.Camera) math.Vec3 {
    assert(self.aim >= 0);
    assert(self.aim <= 1);
    const axes = viewAxes(camera);
    const move = aimMove(self).scale(ramp(self.aim)).add(self.carry.scale(looseness(self))).add(muzzleOf(self).sub(rifle.MUZZLE));
    return axes.forward.scale(move.x()).add(axes.left.scale(move.y())).add(axes.up.scale(move.z()));
}

/// This frame's shader inputs for the rifle, seen from `camera`.
/// `sun_dir` points from the sun toward the world.
pub fn uniforms(self: *const Viewmodel, camera: *const gfx_camera.Camera, aspect: f32, sun_dir: math.Vec3) shaders.ViewmodelUniforms {
    assert(aspect > 0);
    assert(@abs(sun_dir.length() - 1.0) < 1e-2);
    const pose = currentPose(self);
    const back = pose.turn.conjugate();

    var projection = camera.projection(aspect);
    for (&projection.cols) |*col| col.v[2] *= DEPTH_SHARE;
    // Rifle axes to view axes: forward is -Z, left is -X, up is +Y.
    const view_from_rifle: math.Mat4 = .{ .cols = .{
        math.Vec4.init(0, 0, -1, 0),
        math.Vec4.init(-1, 0, 0, 0),
        math.Vec4.init(0, 1, 0, 0),
        math.Vec4.init(0, 0, 0, 1),
    } };
    const place = math.Mat4.translation(pose.offset).mul(pose.turn.toMat4());

    const axes = viewAxes(camera);
    const sun = math.Vec3.init(sun_dir.dot(axes.forward), sun_dir.dot(axes.left), sun_dir.dot(axes.up));
    const world_up = math.Vec3.init(axes.forward.z(), axes.left.z(), axes.up.z());

    const flash = if (self.seen_fire_ns == 0) 0.0 else 1.0 - @min(secondsSince(self.seen_fire_ns, self.last_ns) / FLASH_SECONDS, 1.0);
    return .{
        .clip = projection.mul(view_from_rifle).mul(place),
        .hand = handMove(self),
        .magazine = math.Mat4.translation(math.Vec3.z_axis.scale(-self.swap.magazine_m)),
        .sun = math.Vec4.fromVec3(back.rotate(sun), shaders.default_ambient),
        .up = math.Vec4.fromVec3(back.rotate(world_up), if (self.suppressed) rifle.SUPPRESSOR_M else 0),
        .eye = math.Vec4.fromVec3(back.rotate(pose.offset.neg()), @floatFromInt(self.low_rounds)),
        // A new roll each shot, by the golden angle so no two look alike.
        .state = math.Vec4.init(@sqrt(flash) * @as(f32, if (self.suppressed) SUPPRESSED_FLASH else 1), @as(f32, @floatFromInt(self.shots % 64)) * 2.4, @min(self.kick, 1.0) * BOLT_TRAVEL_M, @floatFromInt(self.rounds)),
        .muzzle = math.Vec4.fromVec3(muzzleOf(self), 1.0 - self.shade),
        .display = self.fit.display,
        .tints = self.fit.tints,
    };
}

// =============================================================================
// Internals
// =============================================================================

const Axes = struct { forward: math.Vec3, left: math.Vec3, up: math.Vec3 };

/// The camera's own axes in the world, in the order rifle space uses.
fn viewAxes(camera: *const gfx_camera.Camera) Axes {
    const forward = camera.target.sub(camera.eye).normalize();
    const left = camera.up.cross(forward).normalize();
    assert(@abs(forward.dot(left)) < 1e-3);
    assert(left.isFinite());
    return .{ .forward = forward, .left = left, .up = forward.cross(left) };
}

fn secondsSince(then_ns: u64, now_ns: u64) f32 {
    const elapsed: f32 = @floatFromInt(now_ns -| then_ns);
    assert(elapsed >= 0);
    return elapsed / std.time.ns_per_s;
}

/// Share of a gap closed in `step_s` at `rate` per second. Taking the
/// exponential keeps the motion the same at 60 and 240 Hz.
fn settled(rate: f32, step_s: f32) f32 {
    assert(rate > 0);
    assert(step_s >= 0);
    return 1.0 - @exp(-rate * step_s);
}

/// 0 to 1 and back to 0. Times are in seconds from the start of the move.
fn outAndBack(age_s: ?f32, times: struct { out: f32, back_from: f32, back_by: f32 }) f32 {
    assert(times.out <= times.back_from);
    assert(times.back_from < times.back_by);
    const age = age_s orelse return 0;
    return ramp(age / times.out) * (1.0 - ramp((age - times.back_from) / (times.back_by - times.back_from)));
}

/// 0 to 1 with no jolt at either end.
fn ramp(share: f32) f32 {
    assert(std.math.isFinite(share));
    const t = std.math.clamp(share, 0, 1);
    return t * t * (3 - 2 * t);
}

/// The exchange of magazines `age` seconds into a reload.
fn swapAt(age: f32) Swap {
    assert(age >= 0);
    const down = ramp((age - HAND_DOWN_FROM_S) / (HAND_DOWN_BY_S - HAND_DOWN_FROM_S));
    const up = ramp((age - MAGAZINE_NEW_S) / (HAND_UP_BY_S - MAGAZINE_NEW_S));
    const seated = ramp((age - SEAT_FROM_S) / (SEAT_BY_S - SEAT_FROM_S));
    const back = ramp((age - HAND_BACK_FROM_S) / (HAND_BACK_BY_S - HAND_BACK_FROM_S));
    // The hand turns to the magazine on its way down and back out of sight.
    const hand_m = if (age < MAGAZINE_NEW_S) down * HAND_DROP_M else (1.0 - up) * (HAND_DROP_M - SEAT_M) + (1.0 - seated) * SEAT_M;
    const falling_s = @max(age - MAGAZINE_FREE_S, 0);
    const fallen_m = falling_s * (MAGAZINE_PUSH_MPS + falling_s * MAGAZINE_FALL_MPS2 / 2.0);
    const since_seated_s = age - SEAT_BY_S;
    const lift = if (since_seated_s < 0) seated else @exp(-SEAT_SETTLE * since_seated_s);
    assert(hand_m >= 0);
    return .{
        .magazine_m = if (age < MAGAZINE_NEW_S) fallen_m else hand_m,
        .hand_m = hand_m,
        .reach = down * (1.0 - back),
        .lift_m = lift * SEAT_LIFT_M,
    };
}

/// What `share` of the way from the loaded rifle leaves of `swap`.
fn swapEased(swap: Swap, share: f32) Swap {
    assert(share >= 0);
    assert(share <= 1);
    return .{
        .magazine_m = swap.magazine_m * share,
        .hand_m = swap.hand_m * share,
        .reach = swap.reach * share,
        .lift_m = swap.lift_m * share,
    };
}

/// The front hand's way from the handguard to the magazine and below it.
fn handMove(self: *const Viewmodel) math.Mat4 {
    assert(self.swap.reach >= 0);
    assert(self.swap.reach <= 1);
    const palm = self.fit.front_hand;
    const place = palm.lerp(self.fit.magazine, self.swap.reach).sub(math.Vec3.z_axis.scale(self.swap.hand_m));
    const turn = math.Quat.fromAxisAngle(math.Vec3.z_axis, HAND_TURN_RAD * self.swap.reach);
    return math.Mat4.translation(place).mul(turn.toMat4()).mul(math.Mat4.translation(palm.neg()));
}

/// Critically damped return to rest, solved exactly for the step.
fn settleKick(self: *Viewmodel, step_s: f32) void {
    assert(step_s >= 0);
    const pull = self.kick_speed + KICK_SETTLE * self.kick;
    const fade = @exp(-KICK_SETTLE * step_s);
    self.kick = std.math.clamp((self.kick + pull * step_s) * fade, 0, KICK_MAX);
    self.kick_speed = (self.kick_speed - KICK_SETTLE * pull * step_s) * fade;
    assert(std.math.isFinite(self.kick_speed));
}

/// Step the spring that holds the rifle, and the lean of the head.
fn carryRifle(self: *Viewmodel, inputs: UpdateInputs, step_s: f32) void {
    assert(step_s >= 0);
    const velocity = inputs.velocity;
    const cos_yaw = @cos(inputs.view_yaw);
    const sin_yaw = @sin(inputs.view_yaw);
    const ahead = velocity.x() * cos_yaw + velocity.y() * sin_yaw;
    const right = velocity.x() * sin_yaw - velocity.y() * cos_yaw;
    const rise = if (inputs.on_ground) 0.0 else velocity.z();
    if (inputs.on_ground and self.rise < 0) {
        self.carry_speed = self.carry_speed.add(math.Vec3.init(0, 0, self.rise * LAND_PUSH));
    }
    self.rise = rise;
    const target = math.Vec3.init(
        -ahead * TRAIL_PER_MPS,
        right * TRAIL_PER_MPS,
        std.math.clamp(-rise * FLOAT_PER_MPS, -FLOAT_MAX_M, FLOAT_MAX_M),
    );
    // The spring's exact solution, so it moves the same at any frame rate.
    const swing = CARRY_RATE * @sqrt(1.0 - CARRY_DAMPING * CARRY_DAMPING);
    const decay = CARRY_RATE * CARRY_DAMPING;
    const fade = @exp(-decay * step_s);
    const c = @cos(swing * step_s);
    const s = @sin(swing * step_s) / swing;
    const gap = self.carry.sub(target);
    const speed = self.carry_speed;
    self.carry = target.add(gap.scale(c + decay * s).add(speed.scale(s)).scale(fade));
    self.carry_speed = speed.scale(c - decay * s).sub(gap.scale(CARRY_RATE * CARRY_RATE * s)).scale(fade);
    self.lean += (if (inputs.dead) -self.lean else right * LEAN_PER_MPS - self.lean) * settled(LEAN_SETTLE, step_s);
    assert(self.carry.isFinite());
    assert(self.carry.length() < 0.2);
}

/// Zooming lifts the scope to the eye, straight ahead, and pulls an open sight
/// closer as well.
fn aimMove(self: *const Viewmodel) math.Vec3 {
    const resting = rifle.HOLD.add(self.fit.scope);
    assert(resting.isFinite());
    const closer = if (self.fit.sight == .holo) HOLO_RELIEF_M - resting.x() else 0;
    return math.Vec3.init(closer, -resting.y(), -resting.z());
}

/// Share of the loose motion left while aiming.
fn looseness(self: *const Viewmodel) f32 {
    const loose = 1.0 - (1.0 - AIM_LOOSE) * ramp(self.aim);
    assert(loose >= AIM_LOOSE - 1e-6);
    assert(loose <= 1);
    return loose;
}

/// Rolls alternate sides, so a burst rattles instead of leaning.
fn shotSide(self: *const Viewmodel) f32 {
    return if (self.shots % 2 == 0) 1.0 else -1.0;
}

fn trail(sway: f32, change: f32, step_s: f32) f32 {
    assert(std.math.isFinite(change));
    const next = (sway - change * SWAY_SHARE) * (1.0 - settled(SWAY_SETTLE, step_s));
    assert(std.math.isFinite(next));
    return std.math.clamp(next, -SWAY_MAX_RAD, SWAY_MAX_RAD);
}

const Pose = struct { offset: math.Vec3, turn: math.Quat };

fn currentPose(self: *const Viewmodel) Pose {
    assert(self.kick >= 0);
    assert(self.kick <= KICK_MAX);
    const lowered = 1.0 - self.raised;
    const aimed = ramp(self.aim);
    const loose = looseness(self);
    const kick = self.kick * if (self.fit.sight == .holo) 1.0 - (1.0 - HOLO_KICK) * aimed else 1.0;
    const bob_side = @sin(self.bob_angle) * BOB_SIDE_M * self.bob_size * loose;
    const bob_drop = @cos(2.0 * self.bob_angle) * BOB_DROP_M * self.bob_size * loose;
    const sway_yaw = self.sway_yaw * loose;
    // Turning about +Y by a positive angle points the barrel down.
    const climb = kick * KICK_CLIMB_RAD + self.sway_pitch * loose - lowered * LOWER_RAD - self.toss * TOSS_DROP_RAD + self.tipped * @as(f32, if (self.suppressed) RELOAD_RAISE_LONG_RAD else RELOAD_RAISE_RAD);
    const roll = kick * KICK_ROLL_RAD * shotSide(self) + sway_yaw * 0.8 + self.swing * SWING_ROLL_RAD + self.toss * TOSS_ROLL_RAD + self.tipped * RELOAD_ROLL_RAD;
    const turn = math.Quat.fromAxisAngle(math.Vec3.z_axis, sway_yaw + self.swing * SWING_TURN_RAD + self.tipped * RELOAD_TURN_RAD)
        .mul(math.Quat.fromAxisAngle(math.Vec3.y_axis, -climb))
        .mul(math.Quat.fromAxisAngle(math.Vec3.x_axis, roll));
    const tipped_hold = RELOAD_SHOWS_M.sub(turn.rotate(self.fit.magazine));
    const offset = rifle.HOLD.lerp(tipped_hold, self.tipped).add(math.Vec3.init(
        -kick * KICK_BACK_M,
        bob_side,
        bob_drop - lowered * LOWER_M + self.swap.lift_m,
    )).add(self.carry.scale(loose)).add(SWING_MOVE_M.scale(self.swing)).add(TOSS_MOVE_M.scale(self.toss)).add(aimMove(self).scale(aimed));
    return .{ .offset = offset, .turn = turn };
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

fn testInputs(now_ms: u64) UpdateInputs {
    return .{
        .now_ns = now_ms * std.time.ns_per_ms,
        .last_fire_ns = 0,
        .view_yaw = 0,
        .view_pitch = 0,
        .velocity = math.Vec3.zero,
        .on_ground = true,
        .dead = false,
        .swing_s = null,
        .throw_s = null,
        .reload_s = null,
        .aiming = false,
        .shaded = false,
        .rounds = 36,
        .weapon = .rifle,
        .suppressed = false,
    };
}

/// Unlike any built-in gun, and off centre, so nothing passes by relying on
/// one gun's numbers.
const test_fit: rifle.Fit = .{
    .muzzle = math.Vec3.init(0.41, 0.012, -0.02),
    .scope = math.Vec3.init(0.07, -0.015, 0.083),
    .zoom = 8,
    .display = math.Vec4.init(0.06, 0, 0.05, 0.012),
};

/// A rifle that has been held still for two seconds.
fn restingViewmodel() Viewmodel {
    var self: Viewmodel = undefined;
    initInPlace(&self, &test_fit);
    var ms: u64 = 0;
    while (ms <= 2000) : (ms += 10) update(&self, testInputs(ms));
    return self;
}

fn testCamera(yaw: f32, pitch: f32) gfx_camera.Camera {
    var player = std.mem.zeroes(snapshot.PlayerSnapshot);
    player.transform.position = math.Vec3.init(12, -7, 3);
    return gfx_camera.fromSnapshotEyeWithViewAngles(&player, &player, 1, yaw, pitch);
}

fn screenPoint(clip: math.Vec4) [2]f32 {
    assert(clip.w() > 0);
    return .{ clip.x() / clip.w(), clip.y() / clip.w() };
}

test "the resting barrel is drawn where the sim starts tracers" {
    // Projects both ends of the promise with a turned, tilted camera: the
    // mesh's muzzle through the rifle matrix, and the sim's muzzle through
    // the world's. A wrong axis or sign in either shows as a gap.
    const self = restingViewmodel();
    const yaw: f32 = 0.7;
    const pitch: f32 = -0.5;
    const camera = testCamera(yaw, pitch);
    const drawn = uniforms(&self, &camera, 1.6, math.Vec3.init(0, 0, -1));
    const barrel = screenPoint(drawn.clip.mulVec4(math.Vec4.fromVec3(test_fit.muzzle, 1)));

    const look = camera.target.sub(camera.eye);
    const muzzle = weapons.muzzlePosition(yaw, camera.eye, look).add(barrelShift(&self, &camera));
    const tracer = screenPoint(camera.viewProj(1.6).mulVec4(math.Vec4.fromVec3(muzzle, 1)));
    try testing.expectApproxEqAbs(tracer[0], barrel[0], 1e-3);
    try testing.expectApproxEqAbs(tracer[1], barrel[1], 1e-3);
    // Lower right of the crosshair, and clear of it.
    try testing.expect(barrel[0] > 0.05);
    try testing.expect(barrel[1] < -0.10);
}

test "zooming centres the scope, and tracers still leave the barrel" {
    // The same projection check as above, for the raised rifle and the
    // zoomed lens. The tracer gets the shift that `gfx/fx.zig` gives it.
    var self = restingViewmodel();
    var inputs = testInputs(2000);
    inputs.aiming = true;
    for (0..30) |_| {
        inputs.now_ns += 10 * std.time.ns_per_ms;
        update(&self, inputs);
    }
    const yaw: f32 = 0.7;
    var camera = testCamera(yaw, -0.5);
    camera.zoom(lensScale(&self));
    const drawn = uniforms(&self, &camera, 1.6, math.Vec3.init(0, 0, -1));
    const sight = screenPoint(drawn.clip.mulVec4(math.Vec4.fromVec3(test_fit.scope, 1)));
    try testing.expectApproxEqAbs(@as(f32, 0), sight[0], 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 0), sight[1], 1e-3);

    const barrel = screenPoint(drawn.clip.mulVec4(math.Vec4.fromVec3(test_fit.muzzle, 1)));
    const muzzle = weapons.muzzlePosition(yaw, camera.eye, camera.target.sub(camera.eye)).add(barrelShift(&self, &camera));
    const tracer = screenPoint(camera.viewProj(1.6).mulVec4(math.Vec4.fromVec3(muzzle, 1)));
    try testing.expectApproxEqAbs(tracer[0], barrel[0], 1e-3);
    try testing.expectApproxEqAbs(tracer[1], barrel[1], 1e-3);
}

test "a reload takes the scope off the eye, and both ends are exact" {
    // Also that both ends are reached exactly: a lens stuck at 0.999 would
    // leave the mouse slowed for the rest of the match.
    var self = restingViewmodel();
    try testing.expectEqual(@as(f32, 1), lensScale(&self));
    var inputs = testInputs(2000);
    inputs.aiming = true;
    for ([_]?f32{ null, 0.2, null }, [_]f32{ 0.125, 1, 0.125 }) |reload_s, lens| {
        inputs.reload_s = reload_s;
        for (0..30) |_| {
            inputs.now_ns += 10 * std.time.ns_per_ms;
            update(&self, inputs);
        }
        try testing.expectApproxEqAbs(lens, lensScale(&self), 1e-6);
        try testing.expectEqual(@as(f32, if (reload_s == null) 1 else 0), scopeShare(&self));
    }
    inputs.aiming = false;
    for (0..30) |_| {
        inputs.now_ns += 10 * std.time.ns_per_ms;
        update(&self, inputs);
    }
    try testing.expectEqual(@as(f32, 1), lensScale(&self));
}

/// Where one box of a drawn gun is on a 16:10 screen, by its corners. Working
/// before the division also holds for corners behind the eye.
const Seen = struct {
    /// Every corner is beyond the bottom edge.
    below: bool = true,
    /// Every corner is inside all four edges.
    inside: bool = true,
    /// Every corner is beyond the same side of a square around the crosshair.
    beside: [4]bool = @splat(true),

    fn of(drawn: *const shaders.ViewmodelUniforms, box: anytype) Seen {
        // As in `geom/rifle.zig`: tangent 0.06, under half of a 75 degree view.
        const clear_y: f32 = 0.06 / @tan(std.math.degreesToRadians(37.5));
        var seen: Seen = .{};
        for (box) |vertex| {
            const joint: rifle.Joint = @fromBackingInt(@as(u8, @intFromFloat(vertex.position.v[3])));
            const at = math.Vec4.fromVec3(vertex.position, 1);
            const c = drawn.clip.mulVec4(switch (joint) {
                .hand => drawn.hand.mulVec4(at),
                .magazine => drawn.magazine.mulVec4(at),
                else => at,
            });
            seen.below = seen.below and c.y() < -c.w();
            seen.inside = seen.inside and @abs(c.y()) < c.w() and @abs(c.x()) < c.w();
            const sides = [_]f32{ c.x() * 1.6, -c.x() * 1.6, c.y(), -c.y() };
            for (&seen.beside, sides) |*beside, reach| beside.* = beside.* and reach >= clear_y * c.w();
        }
        return seen;
    }
};

test "a reload shows the magazine leave and the hand bring one, on every gun" {
    // Draws each built-in gun through a whole reload and follows its boxes.
    // Once a remodelled gun carried its magazine where the screen ends, and
    // nobody saw the change any more. The other way to fail is to hold the
    // gun so high that it hides an enemy.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const bench = try arena.allocator().create(rifle.Workbench);
    const camera = testCamera(0.7, -0.2);
    const exchange: usize = @intFromFloat(@ceil(MAGAZINE_NEW_S * 100.0));
    for (guns.named) |entry| for ([_]bool{ false, true }) |suppressed| {
        errdefer std.debug.print("gun: {s} suppressed: {}\n", .{ entry.name, suppressed });
        var diagnostics: std.zon.parse.Diagnostics = undefined;
        var fault: guns.Fault = undefined;
        const gun = try guns.parse(testing.allocator, arena.allocator(), entry.source, &diagnostics, &fault);
        const model = rifle.build(bench, &gun);
        var self = restingViewmodel();
        self.fit = gun.fit;
        var inputs = testInputs(2000);
        inputs.suppressed = suppressed;
        // Frames that show the whole magazine before and after the exchange.
        var shown = [_]u32{ 0, 0 };
        for (0..180) |step| {
            inputs.now_ns += 10 * std.time.ns_per_ms;
            inputs.reload_s = if (step < 150) @as(f32, @floatFromInt(step)) / 100.0 else null;
            update(&self, inputs);
            const drawn = uniforms(&self, &camera, 1.6, math.Vec3.init(0, 0, -1));
            const drop_m = -drawn.magazine.cols[3].z();
            var whole = true;
            var at: usize = 0;
            while (at < model.vertices.len) : (at += 24) {
                const joint: rifle.Joint = @fromBackingInt(@as(u8, @intFromFloat(model.vertices[at].position.v[3])));
                if (joint == .flash or (joint == .suppressor and !suppressed)) continue;
                const seen = Seen.of(&drawn, model.vertices[at..][0..24]);
                try testing.expect(!std.mem.allEqual(bool, &seen.beside, false));
                if (joint == .magazine) whole = whole and seen.inside;
                // One magazine is drawn, so it may only jump out of sight.
                if ((step + 1 == exchange or step == exchange) and (joint == .magazine or joint == .hand)) try testing.expect(seen.below);
            }
            if (whole and drop_m > 0.005) shown[if (step < exchange) 0 else 1] += 1;
            if (step == 179) try testing.expectApproxEqAbs(@as(f32, 0), drop_m, 1e-3);
        }
        // At least 50 ms each, so three frames at 60 Hz.
        try testing.expect(shown[0] >= 5);
        try testing.expect(shown[1] >= 5);
    };
}

test "a swing during a reload sends the hand and the magazine home smoothly" {
    // The simulation ends the reload at once. The parts must not jump, and
    // must not stay out of the rifle either.
    var self = restingViewmodel();
    var inputs = testInputs(2000);
    inputs.reload_s = 0.6;
    update(&self, inputs);
    const out = self.swap;
    try testing.expect(out.magazine_m > 0.1);
    inputs.reload_s = null;
    inputs.swing_s = 0;
    inputs.now_ns += 4 * std.time.ns_per_ms;
    update(&self, inputs);
    try testing.expect(self.swap.magazine_m > out.magazine_m * 0.9);
    try testing.expect(self.swap.reach > out.reach * 0.9);
    for (0..40) |_| {
        inputs.now_ns += 10 * std.time.ns_per_ms;
        update(&self, inputs);
    }
    try testing.expect(self.swap.magazine_m < 1e-3);
    try testing.expect(self.swap.reach < 1e-2);
}

test "lights follow the camera into rifle space" {
    // Looking along +Y with the sun shining along +Y, light comes from
    // behind the shooter: down the barrel, which is rifle +X.
    const self = restingViewmodel();
    const camera = testCamera(std.math.pi / 2.0, 0);
    const drawn = uniforms(&self, &camera, 1.6, math.Vec3.y_axis);
    try testing.expectApproxEqAbs(@as(f32, 1), drawn.sun.x(), 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 1), drawn.up.z(), 1e-3);
}

test "a shot kicks, flashes, and settles the same at any frame rate" {
    // Two rifles fire at the same moment, one stepped at 250 Hz and one at
    // 50 Hz, and are compared 100 ms later.
    var kicks: [2]f32 = undefined;
    for ([_]u64{ 4, 20 }, &kicks) |step_ms, *kick| {
        var self = restingViewmodel();
        var inputs = testInputs(2000);
        inputs.last_fire_ns = inputs.now_ns;
        update(&self, inputs);
        try testing.expect(self.kick >= KICK_SNAP);
        const camera = testCamera(0, 0);
        try testing.expectEqual(@as(f32, 1), uniforms(&self, &camera, 1.6, math.Vec3.x_axis).state.x());
        var elapsed_ms: u64 = 0;
        while (elapsed_ms < 100) {
            elapsed_ms += step_ms;
            inputs.now_ns = (2000 + elapsed_ms) * std.time.ns_per_ms;
            update(&self, inputs);
        }
        kick.* = self.kick;
        try testing.expectEqual(@as(f32, 0), uniforms(&self, &camera, 1.6, math.Vec3.x_axis).state.x());
        inputs.now_ns += 90 * std.time.ns_per_ms;
        for (0..10) |_| {
            inputs.now_ns += 90 * std.time.ns_per_ms;
            update(&self, inputs);
        }
        try testing.expectApproxEqAbs(@as(f32, 0), self.kick, 1e-3);
    }
    try testing.expect(kicks[0] > 0.05);
    try testing.expectApproxEqRel(kicks[0], kicks[1], 1e-2);
}

test "turning across the yaw seam does not fling the rifle" {
    // Yaw wraps from pi to -pi. A 0.02 rad turn over the seam must look
    // like 0.02 rad, not like a full spin.
    var self = restingViewmodel();
    var inputs = testInputs(2010);
    inputs.view_yaw = std.math.pi - 0.01;
    update(&self, inputs);
    for (0..100) |_| {
        inputs.now_ns += 10 * std.time.ns_per_ms;
        update(&self, inputs);
    }
    inputs.now_ns += 10 * std.time.ns_per_ms;
    inputs.view_yaw = -std.math.pi + 0.01;
    update(&self, inputs);
    try testing.expect(self.sway_yaw < 0); // Turned left, so it trails right.
    try testing.expect(self.sway_yaw > -0.02);
}

test "the rifle drops on death and comes back up after it" {
    var self = restingViewmodel();
    try testing.expect(self.raised > 0.99);
    var inputs = testInputs(2010);
    inputs.dead = true;
    update(&self, inputs);
    try testing.expectEqual(@as(f32, 0), self.raised);
    inputs.dead = false;
    inputs.now_ns += 10 * std.time.ns_per_ms;
    update(&self, inputs);
    try testing.expect(self.raised > 0);
    try testing.expect(self.raised < 0.5);
}

/// Strafes right for a second, stops, and lands, stepped at `step_ms`.
fn restlessViewmodel(step_ms: u64) Viewmodel {
    var self = restingViewmodel();
    var inputs = testInputs(2000);
    var elapsed_ms: u64 = 0;
    while (elapsed_ms < 1100) {
        elapsed_ms += step_ms;
        inputs.now_ns = (2000 + elapsed_ms) * std.time.ns_per_ms;
        // Facing +X, so right is -Y.
        inputs.velocity = if (elapsed_ms <= 1000) math.Vec3.init(0, -6, 0) else math.Vec3.zero;
        update(&self, inputs);
    }
    return self;
}

test "leaning and shooting never move what is under the crosshair" {
    // The promise that lets the camera react at all: a point straight ahead
    // stays in the middle of the picture, however hard the head is thrown.
    var self = restlessViewmodel(10);
    self.lean = 0.02;
    self.kick = KICK_MAX;
    self.shake_roll = BLAST_ROLL_RAD;
    self.shake_punch = BLAST_PUNCH;
    var camera = testCamera(0.7, -0.5);
    const before = camera.viewProj(1.6);
    const ahead = camera.eye.add(camera.target.sub(camera.eye).scale(30));
    const side = ahead.add(math.Vec3.init(0, 0, 5));
    moveHead(&self, &camera);
    const middle = screenPoint(camera.viewProj(1.6).mulVec4(math.Vec4.fromVec3(ahead, 1)));
    try testing.expectApproxEqAbs(@as(f32, 0), middle[0], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0), middle[1], 1e-4);
    // While the rest of the picture does move.
    const still = screenPoint(before.mulVec4(math.Vec4.fromVec3(side, 1)));
    const thrown = screenPoint(camera.viewProj(1.6).mulVec4(math.Vec4.fromVec3(side, 1)));
    try testing.expect(@abs(still[0] - thrown[0]) > 1e-3);
}

test "a blast at the player's feet rattles the view both ways and then stops" {
    var self = restingViewmodel();
    const snap = try testing.allocator.create(snapshot.WorldSnapshot);
    defer testing.allocator.destroy(snap);
    @memset(std.mem.asBytes(snap), 0);
    snap.projectile_count = 1;
    snap.projectiles[0].state = .burst;

    const calm = testCamera(0, 0).fov_y_rad;
    var narrowest = calm;
    var widest = calm;
    for (0..limits.SIM_HZ) |age| {
        snap.projectiles[0].ticks = @intCast(age);
        feelBlasts(&self, snap, math.Vec3.zero, 0);
        var camera = testCamera(0, 0);
        moveHead(&self, &camera);
        narrowest = @min(narrowest, camera.fov_y_rad);
        widest = @max(widest, camera.fov_y_rad);
        if (age == limits.SIM_HZ - 1) try testing.expectApproxEqAbs(calm, camera.fov_y_rad, 1e-5);
    }
    try testing.expect(narrowest < calm * 0.98);
    try testing.expect(widest > calm * 1.01);
}

test "a strafe leans to its own side and trails the rifle, at any frame rate" {
    const fast = restlessViewmodel(4);
    const slow = restlessViewmodel(20);
    // 0.1 s after the stop: still leaning right, the rifle swinging back.
    try testing.expect(fast.lean > 0.002);
    try testing.expectApproxEqAbs(fast.lean, slow.lean, 1e-4);
    try testing.expectApproxEqAbs(fast.carry.y(), slow.carry.y(), 1e-4);
    // The top of the head goes right, which is -Y.
    var camera = testCamera(0, 0);
    moveHead(&fast, &camera);
    try testing.expect(camera.up.y() < 0);

    var self = fast;
    var inputs = testInputs(3100);
    for (0..200) |_| {
        inputs.now_ns += 10 * std.time.ns_per_ms;
        update(&self, inputs);
    }
    try testing.expect(self.carry.length() < 1e-4);
    try testing.expect(@abs(self.lean) < 1e-4);
}
