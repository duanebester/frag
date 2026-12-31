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
//! A hard tap on the left or right side of the phone switches the goggles, and
//! one on its upper or lower edge switches the gun. A tap is a jolt that comes
//! out of nowhere, while swinging the phone builds up over many samples. It also
//! knocks the aim off, so the aim goes back to where it was just before and holds
//! still for a moment. A thumb that lands hard on the glass jolts the phone too,
//! and iOS reports it only afterwards, so a tap waits a moment to see whether one
//! did.
//!
//! Flicking the right side of the phone away swings the gun, like the melee
//! key. That is also a turn to the left, only faster than anyone aims. The view
//! goes back to where it was before the flick, so the swing lands on what the
//! player was looking at, and waits there until the phone is back.
//!
//! The phone also vibrates, which its sensors feel as well. For that moment
//! nothing is a tap, and the aim follows the average of the last few samples,
//! in which a tremor cancels out. A flick goes too far to be mistaken for one.
//!
//! What comes out are the events of a mouse and a key, as from `touch.zig`.
//! The scope slows the mouse down and the player's sensitivity applies.

const std = @import("std");
const assert = std.debug.assert;

const input = @import("../platform/input.zig");
const keys = @import("input_state.zig");
const log = @import("../core/log.zig");
const math = @import("../core/math.zig");
const pawn = @import("player.zig");

const MS: u64 = std.time.ns_per_ms;

/// The view turns this much further than the phone.
const TURN_GAIN: f32 = 1.5;
/// In the scope a hand should be steadier than on the open field, on top of what
/// the zoom slows down.
const SCOPE_GAIN: f32 = 0.6;
/// Below this many radians per second it is mostly a trembling hand, and
/// counts for less and less.
const TREMOR: f32 = 0.05;
/// Samples further apart than this are not one movement.
const GAP_NS: u64 = 100 * MS;

/// How much the push has to change from one sample to the next, in g, and how
/// many times more than it did lately. An iPhone 18 Pro gives 100 samples a
/// second and no more. Nine taps on its sides peaked at 1.5 to 4.5 g, and in the
/// two minutes around them nothing else passed 0.4 g sideways or 0.7 g upward.
const SIDE_JOLT: f32 = 0.8;
const EDGE_JOLT: f32 = 1.0;
const TAP_CONTRAST: f32 = 4;
/// How fast the past is forgotten, for `TAP_CONTRAST`.
const RUMBLE_NS: u64 = 100 * MS;
/// A thumb that landed this close to a jolt, before or after, caused it.
const THUMB_NS: u64 = 40 * MS;
/// The aim holds still this long after a tap.
const STILL_NS: u64 = 150 * MS;
/// The phone shakes on for a while. One tap is one switch.
const AGAIN_NS: u64 = 500 * MS;
/// The phone may shake this long after it was told to vibrate. A guess: nobody
/// has recorded it yet.
const BUZZ_NS: u64 = 200 * MS;
/// What a new sample adds to the average of the last ones. A tremor that turns
/// around with every sample keeps a sixth of its size.
const CALM_SHARE: f32 = 0.3;
/// The samples whose turns a tap takes back.
const TAKEN_BACK: u32 = 2;

/// A flick is this fast, in radians per second, once it has gone this far. In
/// two and a half minutes of play on the phone the fastest turn that way was
/// 3.2, and it went 0.5 radians. Nobody has recorded a flick yet.
const FLICK_SPEED: f32 = 4.5;
const FLICK_ANGLE: f32 = 0.2;
/// A turn this fast is worth a note even if it was no flick, to see how close
/// it came.
const FLICK_NOTE: f32 = 2.5;
/// Slower than this the phone rests, or has turned around.
const FLICK_REST: f32 = 0.5;
/// How much of the turn has to be about the picture's upright axis.
const FLICK_SHARE: f32 = 0.75;
/// The view waits for the phone to come back, but no longer than this. A swing
/// takes as long, so the next flick cannot come sooner either.
const FLICK_NS: u64 = 700 * MS;

comptime {
    assert(FLICK_SPEED > FLICK_REST);
    assert(THUMB_NS < STILL_NS);
    assert(STILL_NS < AGAIN_NS);
}

/// What the sensors felt at one moment, in the phone's own axes. See
/// `platform/motion.zig`, which exists only on an iPhone.
pub const Feeling = struct {
    timestamp_ns: u64,
    turn: math.Vec3,
    gravity: math.Vec3,
    /// In g, without gravity.
    push: math.Vec3,
    /// When a thumb last landed on the glass, or 0 for never.
    landed_ns: u64,
    zoomed: bool,
    /// Which way the right side of the picture points.
    right: math.Vec3,
};

const Step = struct { x: f32 = 0, y: f32 = 0 };

/// A turn of the phone's right side away from the player, while it lasts: how
/// far, how fast at most, and what the view made of it.
const Flick = struct { angle: f32 = 0, fastest: f32 = 0, step: Step = .{} };

/// `waiting` for a thumb to be reported, then `resting` until the phone is still.
const Tap = enum { ready, waiting, resting };

pub const Motion = struct {
    /// The last sample, or 0 for none.
    felt_ns: u64,
    push: math.Vec3,
    /// The average turn of the last few samples.
    turn: math.Vec3,
    /// Until when the phone's own vibration shakes it.
    buzzes_until_ns: u64,
    /// The usual size of a jolt lately, in g.
    rumble: f32,
    tap: Tap,
    /// When the last tap was. Counts unless `tap` is `ready`.
    tapped_ns: u64,
    /// The key it presses.
    tap_key: u16,
    /// Until when the aim holds still.
    still_ns: u64,
    /// The turns sent last, the newest first.
    steps: [TAKEN_BACK]Step,
    flick: Flick,
    /// When the last flick counted, or 0 for never.
    flicked_ns: u64,
    /// How far the phone still is from where that flick began, in radians.
    away: f32,

    pub fn initInPlace(self: *Motion) void {
        self.felt_ns = 0;
        self.push = math.Vec3.zero;
        self.turn = math.Vec3.zero;
        self.buzzes_until_ns = 0;
        self.rumble = 0;
        self.tap = .ready;
        self.tapped_ns = 0;
        self.tap_key = keys.KEY_N;
        self.still_ns = 0;
        self.steps = @splat(.{});
        self.flick = .{};
        self.flicked_ns = 0;
        self.away = 0;
        assert(self.felt_ns == 0);
    }

    /// The phone is about to vibrate.
    pub fn expectBuzz(self: *Motion, now_ns: u64) void {
        assert(now_ns > 0);
        self.buzzes_until_ns = now_ns + BUZZ_NS;
        assert(self.buzzes_until_ns > now_ns);
    }

    /// Turn one sample into aim, unless the phone does not aim right now.
    pub fn feel(self: *Motion, ring: *input.EventRing, feeling: *const Feeling, aims: bool) void {
        assert(feeling.timestamp_ns > 0);
        assert(feeling.turn.isFinite());
        const spent_ns = feeling.timestamp_ns -| self.felt_ns;
        const follows = self.felt_ns != 0 and spent_ns > 0 and spent_ns < GAP_NS;
        const jolt = feeling.push.sub(self.push);
        self.felt_ns = feeling.timestamp_ns;
        self.push = feeling.push;
        self.turn = if (follows) self.turn.lerp(feeling.turn, CALM_SHARE) else feeling.turn;
        self.settleTap(ring, feeling);
        if (!follows) return;
        self.feelJolt(ring, feeling, jolt, spent_ns);
        const seconds = @as(f32, @floatFromInt(spent_ns)) / std.time.ns_per_s;
        const still = feeling.timestamp_ns < self.still_ns or self.away > 0;
        const step: Step = if (aims and !still) stepOf(turnOf(feeling, if (feeling.timestamp_ns < self.buzzes_until_ns) self.turn else feeling.turn), if (feeling.zoomed) SCOPE_GAIN else TURN_GAIN, seconds) else .{};
        self.steps = .{ step, self.steps[0] };
        sendStep(ring, step, feeling.timestamp_ns);
        self.feelFlick(ring, feeling, step, seconds);
    }

    /// Does this turn look like a flick?
    fn feelFlick(self: *Motion, ring: *input.EventRing, feeling: *const Feeling, step: Step, seconds: f32) void {
        assert(seconds > 0);
        assert(self.away >= 0);
        const now_ns = feeling.timestamp_ns;
        const speed = feeling.turn.dot(math.Vec3.z_axis.cross(feeling.right));
        const resting = self.flicked_ns != 0 and now_ns - self.flicked_ns < FLICK_NS;
        if (self.away > 0) self.away = if (resting) @max(self.away + speed * seconds, 0) else 0;
        if (speed < FLICK_REST) {
            if (self.flick.fastest > FLICK_NOTE and !resting) log.note("[motion] no flick: {d:.1} rad/s at most, {d:.2} rad\n", .{ self.flick.fastest, self.flick.angle });
            self.flick = .{};
            return;
        }
        self.flick.angle += speed * seconds;
        self.flick.fastest = @max(self.flick.fastest, speed);
        self.flick.step.x += step.x;
        self.flick.step.y += step.y;
        const quick = speed > FLICK_SPEED and speed > FLICK_SHARE * feeling.turn.length();
        if (!quick or self.flick.angle < FLICK_ANGLE or resting) return;
        log.note("[motion] flick at {d:.1} rad/s after {d:.2} rad\n", .{ speed, self.flick.angle });
        sendStep(ring, .{ .x = -self.flick.step.x, .y = -self.flick.step.y }, now_ns);
        sendKey(ring, keys.KEY_F, now_ns);
        self.flicked_ns = now_ns;
        self.away = self.flick.angle;
        self.flick = .{};
        self.steps = @splat(.{});
        // The phone stops as hard as a tap hits.
        self.tap = .resting;
        self.tapped_ns = now_ns;
    }

    /// Does this jolt look like a tap?
    fn feelJolt(self: *Motion, ring: *input.EventRing, feeling: *const Feeling, jolt: math.Vec3, spent_ns: u64) void {
        assert(spent_ns > 0);
        assert(jolt.isFinite());
        const now_ns = feeling.timestamp_ns;
        const size = jolt.length();
        const sideways = @abs(jolt.dot(feeling.right));
        const upward = @abs(jolt.dot(math.Vec3.z_axis.cross(feeling.right)));
        // Mostly along one of the two, so a tap on the back is neither.
        const mostly = size * std.math.sqrt1_2;
        const side = sideways > SIDE_JOLT and sideways > mostly;
        const edge = upward > EDGE_JOLT and upward > mostly;
        const buzzes = now_ns < self.buzzes_until_ns;
        if ((side or edge) and !buzzes and size > TAP_CONTRAST * self.rumble and self.tap == .ready) {
            assert(!(side and edge));
            self.tap = .waiting;
            self.tap_key = if (side) keys.KEY_N else keys.KEY_Q;
            self.tapped_ns = now_ns;
            self.still_ns = now_ns + STILL_NS;
            for (&self.steps) |*step| {
                sendStep(ring, .{ .x = -step.x, .y = -step.y }, now_ns);
                step.* = .{};
            }
            log.note("[motion] tap of {d:.2} g sideways, {d:.2} g upward, over {d:.3} g\n", .{ sideways, upward, self.rumble });
        }
        const fresh = @min(@as(f32, @floatFromInt(spent_ns)) / @as(f32, @floatFromInt(RUMBLE_NS)), 1);
        self.rumble += (size - self.rumble) * fresh;
    }

    fn settleTap(self: *Motion, ring: *input.EventRing, feeling: *const Feeling) void {
        const now_ns = feeling.timestamp_ns;
        const since_ns = now_ns -| self.tapped_ns;
        switch (self.tap) {
            .ready => {},
            .waiting => {
                const apart_ns = @max(feeling.landed_ns, self.tapped_ns) - @min(feeling.landed_ns, self.tapped_ns);
                if (apart_ns < THUMB_NS) {
                    self.tap = .resting;
                    // Nothing switches, so whoever fires aims on at once.
                    self.still_ns = now_ns;
                    log.note("[motion] no tap: a thumb landed\n", .{});
                } else if (since_ns >= THUMB_NS) {
                    self.tap = .resting;
                    sendKey(ring, self.tap_key, now_ns);
                }
            },
            .resting => if (since_ns >= AGAIN_NS) {
                self.tap = .ready;
            },
        }
    }
};

/// Radians per second about the vertical, and about the level line that the
/// picture's right side points along.
const Turn = struct { left: f32 = 0, raised: f32 = 0 };

fn turnOf(feeling: *const Feeling, turn: math.Vec3) Turn {
    assert(@abs(feeling.right.length() - 1) < 1e-3);
    const weight = feeling.gravity.length();
    // In free fall there is no down.
    if (weight < 0.5) return .{};
    const up = feeling.gravity.scale(-1 / weight);
    // Level, even if the phone is held crooked.
    const side = feeling.right.sub(up.scale(feeling.right.dot(up)));
    return .{
        .left = turn.dot(up),
        // On its end the phone has no level side, and only turning works.
        .raised = if (side.length() > 0.2) turn.dot(side.normalize()) else 0,
    };
}

/// As points of a mouse.
fn stepOf(turn: Turn, gain: f32, seconds: f32) Step {
    assert(seconds > 0);
    const speed = @sqrt(turn.left * turn.left + turn.raised * turn.raised);
    const scale = gain * @min(speed / TREMOR, 1) * seconds / pawn.MOUSE_SENSITIVITY_RAD_PER_POINT;
    return .{ .x = -turn.left * scale, .y = -turn.raised * scale };
}

/// Press the key that does the same on a Mac.
fn sendKey(ring: *input.EventRing, key_code: u16, now_ns: u64) void {
    assert(now_ns > 0);
    for ([_]bool{ true, false }) |down| ring.push(.{
        .tag = if (down) .key_down else .key_up,
        .timestamp_ns = now_ns,
        .data = .{ .key = .{ .key_code = key_code, .is_repeat = false, .modifiers = 0 } },
    });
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
// out of the real input state is checked. The phone's pose is given by where
// its axes point in the room, so the expected signs come from the room and not
// from the code above.

const testing = std.testing;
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
    landed_ns: u64,
    /// How often the goggles switched.
    switches: u32,
    /// And how often the gun did.
    swaps: u32,
    /// How many swings the phone asked for.
    swings: u32,
    zoomed: bool,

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
        self.landed_ns = 0;
        self.switches = 0;
        self.swaps = 0;
        self.swings = 0;
        self.zoomed = false;
    }

    fn turned(p: math.Vec3, axis: math.Vec3, angle: f32) math.Vec3 {
        return p.scale(@cos(angle)).add(axis.cross(p).scale(@sin(angle))).add(axis.scale(axis.dot(p) * (1 - @cos(angle))));
    }

    fn inPhone(self: *const Hand, room: math.Vec3) math.Vec3 {
        return v(room.dot(self.axes[0]), room.dot(self.axes[1]), room.dot(self.axes[2]));
    }

    /// One sample later. `turn` is in the room.
    fn sample(self: *Hand, turn: math.Vec3) void {
        self.shake(turn, math.Vec3.zero);
    }

    /// The same with a push, in g: x to the picture's right, y up the picture
    /// and z out of it.
    fn shake(self: *Hand, turn: math.Vec3, push: math.Vec3) void {
        const up = v(0, 0, 1).cross(self.right);
        const pushed = self.right.scale(push.x()).add(up.scale(push.y())).add(v(0, 0, push.z()));
        const angle = turn.length() * @as(f32, SAMPLE_NS) / std.time.ns_per_s;
        if (angle > 0) for (&self.axes) |*axis| {
            axis.* = turned(axis.*, turn.normalize(), angle);
        };
        self.now_ns += SAMPLE_NS;
        self.motion.feel(&self.ring, &.{ .timestamp_ns = self.now_ns, .turn = self.inPhone(turn), .gravity = self.inPhone(v(0, 0, -1)), .push = pushed, .landed_ns = self.landed_ns, .zoomed = self.zoomed, .right = self.right }, self.aims);
        while (self.ring.pop()) |event| keys.applyEvent(&self.state, event);
        self.switches += @intFromBool(self.state.vision_tapped);
        self.state.vision_tapped = false;
        self.swaps += @intFromBool(self.state.gun_tapped);
        self.state.gun_tapped = false;
        const command = keys.takeFrame(&self.state);
        self.swings += command.melee;
        pawn.integrateLook(&self.yaw, &self.pitch, command.mouse_delta_x, command.mouse_delta_y);
    }

    fn rest(self: *Hand, samples: u32) void {
        for (0..samples) |_| self.sample(math.Vec3.zero);
    }

    /// A knuckle on the left side: a jolt that twists the phone and rings.
    fn knock(self: *Hand) void {
        self.shake(v(0.8, 0, 1.2), v(1.4, 0.2, 0.4));
        self.shake(v(-0.5, 0, -0.9), v(-0.9, 0.1, -0.3));
        self.shake(v(0.3, 0, 0.4), v(0.7, 0, 0.1));
    }

    /// Turn by `radians` at up to `speed`, gathering it and losing it again as
    /// an arm does. To the left if positive, which takes the right side away.
    fn sweep(self: *Hand, radians: f32, speed: f32) void {
        const samples: u32 = @intFromFloat(@round(@abs(radians) / speed * 100 * std.math.pi / 2.0));
        const count: f32 = @floatFromInt(samples);
        // The sines below add up to this, so the angle is exact.
        const most = radians * 100 * @sin(std.math.pi / (2 * count));
        for (0..samples) |index| {
            const share = (@as(f32, @floatFromInt(index)) + 0.5) / count;
            self.sample(self.axes[0].scale(-self.right.y() * most * @sin(share * std.math.pi)));
        }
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

test "motion: a tap on the side switches the goggles once and leaves the aim where it was" {
    var hand: Hand = undefined;
    hand.initInPlace(0.3, 0);
    hand.rest(20);
    for (1..4) |taps| {
        hand.knock();
        hand.rest(60);
        try testing.expectEqual(taps, hand.switches);
    }
    try testing.expectApproxEqAbs(0, hand.yaw, 1e-4);
    try testing.expectApproxEqAbs(0, hand.pitch, 1e-4);
    // And it aims on afterwards.
    hand.turnBy(0.1);
    try testing.expectApproxEqAbs(0.1 * TURN_GAIN, hand.yaw, 1e-3);
    // A second tap comes too soon, and one after half a second does not.
    hand.knock();
    hand.rest(30);
    hand.knock();
    hand.rest(60);
    try testing.expectEqual(4, hand.switches);
}

test "motion: a tap on the upper or lower edge switches the gun, whichever way up the phone is" {
    for ([_]f32{ -1, 1 }) |way| {
        var hand: Hand = undefined;
        hand.initInPlace(0.3, 0);
        hand.right = v(0, way, 0);
        hand.rest(20);
        // Struck from below, then from above. Each rings sideways afterwards.
        for ([_]f32{ 1, -1 }) |from| {
            hand.shake(v(0.5, 0, 0), v(0.3, 1.6 * from, 0.4));
            hand.shake(v(-0.4, 0, 0), v(-0.9, -1.1 * from, 0));
            hand.rest(60);
        }
        try testing.expectEqual(2, hand.swaps);
        try testing.expectEqual(0, hand.switches);
        try testing.expectApproxEqAbs(0, hand.pitch, 1e-4);
    }
}

test "motion: a flick of the right side away swings once and the view stays, whichever way up the phone is" {
    for ([_]f32{ -1, 1 }) |way| for ([_]f32{ 0, 0.8 }) |lean| {
        var hand: Hand = undefined;
        hand.initInPlace(lean, 0);
        if (way > 0) for (&hand.axes) |*axis| {
            axis.* = Hand.turned(axis.*, Hand.turned(v(0, 1, 0), v(1, 0, 0), -lean), std.math.pi);
        };
        hand.right = v(0, way, 0);
        hand.rest(20);
        for (1..3) |flicks| {
            hand.sweep(0.6, 7);
            hand.sweep(-0.6, 4);
            hand.rest(60);
            try testing.expectEqual(flicks, hand.swings);
        }
        try testing.expectApproxEqAbs(0, hand.yaw, 0.03);
        try testing.expectApproxEqAbs(0, hand.pitch, 0.03);
        try testing.expectEqual(0, hand.switches + hand.swaps);
        // And it aims on afterwards.
        const yaw = hand.yaw;
        for (0..10) |_| hand.sample(v(0, 0, 1));
        try testing.expectApproxEqAbs(yaw + 0.1 * TURN_GAIN, hand.yaw, 1e-3);
    };
}

test "motion: fast aiming, and a flick the other way, swing nothing" {
    // The recorded 3.2 radians per second and a little more, then the left
    // side away, and last a short twitch.
    var hand: Hand = undefined;
    hand.initInPlace(0.3, 0);
    hand.rest(20);
    hand.sweep(0.9, 4);
    try testing.expectApproxEqAbs(0.9 * TURN_GAIN * @cos(0.3), hand.yaw, 0.03);
    hand.sweep(-0.9, 9);
    hand.sweep(0.12, 7);
    hand.rest(60);
    try testing.expectEqual(0, hand.swings);
}

test "motion: the phone's own vibration is no tap, and the aim follows the hand through it" {
    // As hard as a knuckle, and twisting the phone with every sample, while the
    // hand turns 0.19 radians to the left.
    var swings: [2]f32 = undefined;
    for (&swings, [_]bool{ false, true }) |*most, told| {
        var hand: Hand = undefined;
        hand.initInPlace(0.3, 0);
        hand.rest(20);
        if (told) hand.motion.expectBuzz(hand.now_ns);
        most.* = 0;
        // One sample less than it may last.
        for (0..BUZZ_NS / Hand.SAMPLE_NS - 1) |index| {
            const way: f32 = if (index % 2 == 0) 1 else -1;
            const before = hand.pitch;
            hand.shake(v(1.5 * way, 0, 1), v(1.4 * way, 0.3 * way, 0));
            most.* = @max(most.*, @abs(hand.pitch - before));
        }
        hand.rest(60);
        // Untold, it takes the first jolt for a tap and holds the aim still.
        try testing.expectEqual(@intFromBool(!told), hand.switches);
        if (!told) continue;
        try testing.expectApproxEqAbs(0.19 * TURN_GAIN, hand.yaw, 0.05);
        // A tremor of 1.5 radians per second would swing it by 0.022 each time.
        try testing.expect(most.* < 0.008);
        // The vibration is over, and a tap is a tap again.
        hand.knock();
        hand.rest(60);
        try testing.expectEqual(1, hand.switches);
        // A flick swings even while it lasts.
        hand.motion.expectBuzz(hand.now_ns);
        hand.sweep(0.6, 7);
        hand.sweep(-0.6, 4);
        hand.rest(60);
        try testing.expectEqual(1, hand.swings);
    }
}

test "motion: the scope steadies the hand" {
    var hand: Hand = undefined;
    hand.initInPlace(0.3, 0);
    hand.rest(5);
    hand.zoomed = true;
    hand.turnBy(0.2);
    try testing.expectApproxEqAbs(0.2 * SCOPE_GAIN, hand.yaw, 1e-3);
}

test "motion: swinging the phone or tapping its back is no tap" {
    var hand: Hand = undefined;
    hand.initInPlace(0.3, 0);
    hand.rest(20);
    // Back and forth twice a second at up to 1.5 g, harder than anyone aims.
    for (0..300) |index| {
        const phase = @as(f32, @floatFromInt(index)) * 0.01 * 2 * std.math.tau;
        hand.shake(v(0, 0, 3 * @cos(phase)), v(1.5 * @sin(phase), 0, 0.2 * @cos(phase)));
    }
    hand.rest(60);
    for ([_]math.Vec3{ v(0.9, 0.2, 1.5), v(0.1, 1.1, -2) }) |push| {
        hand.shake(math.Vec3.zero, push);
        hand.rest(60);
    }
    try testing.expectEqual(0, hand.switches);
    try testing.expectEqual(0, hand.swaps);
}

test "motion: a thumb that lands is no tap, whichever is reported first" {
    var hand: Hand = undefined;
    hand.initInPlace(0.3, 0);
    hand.rest(20);
    hand.landed_ns = hand.now_ns;
    hand.knock();
    hand.rest(60);
    hand.knock();
    hand.landed_ns = hand.now_ns;
    hand.rest(60);
    try testing.expectEqual(0, hand.switches);
    // It may stay there. The next tap is a tap again.
    hand.knock();
    hand.rest(60);
    try testing.expectEqual(1, hand.switches);
}
