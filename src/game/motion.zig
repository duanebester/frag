//! Aiming by turning the phone.
//!
//! The phone is a window onto the field. Turning it about the vertical turns
//! the view, and tilting it raises or lowers the view. Gravity says which way
//! the vertical is, so both work however the phone is held: upright, leaning
//! back or a little crooked.
//!
//! Nobody can turn all the way around on a couch, so a thumb turns the view as
//! well (`touch.zig`). While it does, the phone moves nothing, like a mouse in
//! the air. The player swings it back to where it is comfortable and lifts the
//! thumb, and the view has not jumped. Only changes count, so there is no
//! center to return to.
//!
//! What comes out are the events of a mouse, as from `touch.zig`. The scope
//! slows them down and the player's sensitivity applies.

const std = @import("std");
const assert = std.debug.assert;

const input = @import("../platform/input.zig");
const math = @import("../core/math.zig");
const pawn = @import("player.zig");

const MS: u64 = std.time.ns_per_ms;

/// The view turns this much further than the phone.
const TURN_GAIN: f32 = 1.5;
/// Below this many radians per second it is mostly a trembling hand, and
/// counts for less and less.
const TREMOR: f32 = 0.05;
/// Samples further apart than this are not one movement.
const GAP_NS: u64 = 100 * MS;

/// What the sensors felt at one moment, in the phone's own axes. See
/// `platform/motion.zig`, which exists only on an iPhone.
pub const Feeling = struct {
    timestamp_ns: u64,
    turn: math.Vec3,
    gravity: math.Vec3,
    /// Which way the right side of the picture points.
    right: math.Vec3,
};

const Step = struct { x: f32, y: f32 };

pub const Motion = struct {
    /// The last sample, or 0 for none.
    felt_ns: u64,

    pub fn initInPlace(self: *Motion) void {
        self.felt_ns = 0;
        assert(self.felt_ns == 0);
    }

    /// Turn one sample into aim, unless the phone does not aim right now.
    pub fn feel(self: *Motion, ring: *input.EventRing, feeling: *const Feeling, aims: bool) void {
        assert(feeling.timestamp_ns > 0);
        assert(feeling.turn.isFinite());
        const spent_ns = feeling.timestamp_ns -| self.felt_ns;
        const follows = self.felt_ns != 0 and spent_ns > 0 and spent_ns < GAP_NS;
        self.felt_ns = feeling.timestamp_ns;
        if (!aims or !follows) return;
        const seconds = @as(f32, @floatFromInt(spent_ns)) / std.time.ns_per_s;
        sendStep(ring, stepOf(turnOf(feeling), seconds), feeling.timestamp_ns);
    }
};

/// Radians per second about the vertical, and about the level line that the
/// picture's right side points along.
const Turn = struct { left: f32 = 0, raised: f32 = 0 };

fn turnOf(feeling: *const Feeling) Turn {
    assert(@abs(feeling.right.length() - 1) < 1e-3);
    const weight = feeling.gravity.length();
    // In free fall there is no down.
    if (weight < 0.5) return .{};
    const up = feeling.gravity.scale(-1 / weight);
    // Level, even if the phone is held crooked.
    const side = feeling.right.sub(up.scale(feeling.right.dot(up)));
    return .{
        .left = feeling.turn.dot(up),
        // On its end the phone has no level side, and only turning works.
        .raised = if (side.length() > 0.2) feeling.turn.dot(side.normalize()) else 0,
    };
}

/// As points of a mouse.
fn stepOf(turn: Turn, seconds: f32) Step {
    assert(seconds > 0);
    const speed = @sqrt(turn.left * turn.left + turn.raised * turn.raised);
    const scale = TURN_GAIN * @min(speed / TREMOR, 1) * seconds / pawn.MOUSE_SENSITIVITY_RAD_PER_POINT;
    return .{ .x = -turn.left * scale, .y = -turn.raised * scale };
}

fn sendStep(ring: *input.EventRing, step: Step, now_ns: u64) void {
    assert(std.math.isFinite(step.x));
    assert(std.math.isFinite(step.y));
    if (step.x == 0 and step.y == 0) return;
    ring.push(.{ .tag = .mouse_move, .timestamp_ns = now_ns, .data = .{ .mouse_move = .{ .x = 0, .y = 0, .delta_x = step.x, .delta_y = step.y } } });
}

// =============================================================================
// Tests
// =============================================================================
//
// A made-up hand turns a phone whose pose is known, and the view that comes
// out of the real input state is checked. The phone's pose is given by where its axes point in the room, so the expected
// signs come from the room and not from the code above.

const testing = std.testing;
const keys = @import("input_state.zig");
const v = math.Vec3.init;

/// The room: x is to the player's right, y ahead of them and z up.
const Hand = struct {
    motion: Motion,
    ring: input.EventRing,
    state: keys.InputState,
    now_ns: u64,
    /// The phone's x, y and z in the room.
    axes: [3]math.Vec3,
    /// The picture's right in the phone.
    right: math.Vec3,
    yaw: f32,
    pitch: f32,
    aims: bool,

    const SAMPLE_NS: u64 = 10 * MS;

    /// On its side with the bottom to the right, `lean` radians back from
    /// upright and `crooked` radians clockwise as the player sees it.
    fn initInPlace(self: *Hand, lean: f32, crooked: f32) void {
        self.motion.initInPlace();
        self.ring = .{};
        keys.initInPlace(&self.state);
        self.state.look_captured = true;
        self.now_ns = std.time.ns_per_s;
        // Upright: the phone's x points up, its y to the left and its z back
        // to the player.
        self.axes = .{ v(0, 0, 1), v(-1, 0, 0), v(0, -1, 0) };
        self.right = v(0, -1, 0);
        for (&self.axes) |*axis| axis.* = turned(turned(axis.*, v(0, 1, 0), crooked), v(1, 0, 0), -lean);
        self.yaw = 0;
        self.pitch = 0;
        self.aims = true;
    }

    fn turned(p: math.Vec3, axis: math.Vec3, angle: f32) math.Vec3 {
        return p.scale(@cos(angle)).add(axis.cross(p).scale(@sin(angle))).add(axis.scale(axis.dot(p) * (1 - @cos(angle))));
    }

    fn inPhone(self: *const Hand, room: math.Vec3) math.Vec3 {
        return v(room.dot(self.axes[0]), room.dot(self.axes[1]), room.dot(self.axes[2]));
    }

    /// One sample later. `turn` is in the room.
    fn sample(self: *Hand, turn: math.Vec3) void {
        const angle = turn.length() * @as(f32, SAMPLE_NS) / std.time.ns_per_s;
        if (angle > 0) for (&self.axes) |*axis| {
            axis.* = turned(axis.*, turn.normalize(), angle);
        };
        self.now_ns += SAMPLE_NS;
        self.motion.feel(&self.ring, &.{ .timestamp_ns = self.now_ns, .turn = self.inPhone(turn), .gravity = self.inPhone(v(0, 0, -1)), .right = self.right }, self.aims);
        while (self.ring.pop()) |event| keys.applyEvent(&self.state, event);
        const command = keys.takeFrame(&self.state);
        pawn.integrateLook(&self.yaw, &self.pitch, command.mouse_delta_x, command.mouse_delta_y);
    }

    fn rest(self: *Hand, samples: u32) void {
        for (0..samples) |_| self.sample(math.Vec3.zero);
    }

    /// At one radian per second, to the left if positive.
    fn turnBy(self: *Hand, radians: f32) void {
        const samples: u32 = @intFromFloat(@round(@abs(radians) * 100));
        for (0..samples) |_| self.sample(v(0, 0, std.math.sign(radians)));
    }
};

test "motion: the view turns and rises with the phone, however it is held" {
    // Upright, far back, crooked, and flat on a table.
    for ([_][2]f32{ .{ 0, 0 }, .{ 1, 0 }, .{ 0.4, 0.5 }, .{ std.math.pi / 2.0, 0 } }) |pose| {
        var hand: Hand = undefined;
        hand.initInPlace(pose[0], pose[1]);
        hand.rest(5);
        // 0.2 radians to the left, seen from above.
        for (0..20) |_| hand.sample(v(0, 0, 1));
        try testing.expectApproxEqAbs(0.2 * TURN_GAIN, hand.yaw, 1e-3);
        try testing.expectApproxEqAbs(0, hand.pitch, 1e-3);
        // The right hand's thumb to the right: the far edge comes up.
        const side = Hand.turned(v(1, 0, 0), v(0, 0, 1), 0.2);
        for (0..10) |_| hand.sample(side);
        // Crooked and leaning at once, the picture's right side also points a
        // little away from the player, which costs two percent.
        try testing.expectApproxEqAbs(0.1 * TURN_GAIN, hand.pitch, 5e-3);
        try testing.expectApproxEqAbs(0.2 * TURN_GAIN, hand.yaw, 1e-3);
    }
}

test "motion: turned to the other side, the picture still moves the same way" {
    var hand: Hand = undefined;
    hand.initInPlace(0.3, 0);
    // iOS turns the picture with the phone.
    for (&hand.axes) |*axis| axis.* = Hand.turned(axis.*, Hand.turned(v(0, 1, 0), v(1, 0, 0), -0.3), std.math.pi);
    hand.right = v(0, 1, 0);
    hand.rest(2);
    for (0..10) |_| hand.sample(v(1, 0, 0));
    try testing.expectApproxEqAbs(0.1 * TURN_GAIN, hand.pitch, 1e-3);
    for (0..10) |_| hand.sample(v(0, 0, 1));
    try testing.expectApproxEqAbs(0.1 * TURN_GAIN, hand.yaw, 1e-3);
}

test "motion: paused, the phone swings back and the view stays" {
    var hand: Hand = undefined;
    hand.initInPlace(0.3, 0);
    hand.rest(5);
    hand.turnBy(0.3);
    const yaw = hand.yaw;
    const pitch = hand.pitch;
    hand.aims = false;
    hand.turnBy(-0.9);
    for (0..10) |_| hand.sample(v(1, 0, 0));
    try testing.expectEqual(yaw, hand.yaw);
    try testing.expectEqual(pitch, hand.pitch);
    // It goes on from there, without a jump for what it missed.
    hand.aims = true;
    hand.turnBy(0.2);
    try testing.expectApproxEqAbs(yaw + 0.2 * TURN_GAIN, hand.yaw, 1e-3);
}

test "motion: coming back to the app does not turn the view" {
    var hand: Hand = undefined;
    hand.initInPlace(0.3, 0);
    hand.rest(5);
    hand.turnBy(0.3);
    const yaw = hand.yaw;
    hand.now_ns += 5 * std.time.ns_per_s;
    hand.sample(v(0, 0, 2));
    try testing.expectApproxEqAbs(yaw, hand.yaw, 1e-5);
}
