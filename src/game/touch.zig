//! Playing with two thumbs.
//!
//! The left thumb walks: a stick appears wherever it lands. Every other
//! finger turns the view as it drags, also one that is on a button, so the
//! thumb that fires can keep aiming.
//!
//! Fingers become the events a keyboard and mouse send (`platform/input.zig`),
//! so nothing after the input ring knows that this is a phone. All lengths
//! are in points, which are the same size on every phone.

const std = @import("std");
const assert = std.debug.assert;

const input = @import("../platform/input.zig");
const keys = @import("input_state.zig");
const limits = @import("../limits.zig");

pub const Point = struct { x: f32, y: f32 };

pub const Button = enum { fire, zoom, jump, reload, grenade, melee, stats };
pub const BUTTONS: u32 = @typeInfo(Button).@"enum".field_names.len;

pub const Disc = struct { center: Point, radius: f32 };

/// How far the stick's knob travels.
pub const STICK_RADIUS: f32 = 52;
/// A thumb is never quite still.
const STICK_DEAD: f32 = 8;
/// The part of the screen, from the left, where a thumb walks.
const STICK_SHARE: f32 = 0.42;
/// A thumb has less room than a mouse, so each point turns the view further.
const LOOK_GAIN: f32 = 2.6;
/// A thumb that misses a button by this much still presses it.
const BUTTON_SLACK: f32 = 6;

/// The usable part of the screen.
pub const Area = struct {
    width: f32,
    height: f32,
    left: f32 = 0,
    right: f32 = 0,
    top: f32 = 0,
    bottom: f32 = 0,
};

const Role = union(enum) { stick, look, button: Button };
const Finger = struct { id: usize, role: Role, at: Point };

pub const Controls = struct {
    area: Area,
    fingers: [limits.MAX_TOUCHES]Finger,
    finger_count: u32,
    /// Where the walking thumb landed.
    stick_origin: Point,

    pub fn initInPlace(self: *Controls, area: Area) void {
        assert(area.width > 0);
        assert(area.height > 0);
        self.area = area;
        self.finger_count = 0;
        self.stick_origin = .{ .x = 0, .y = 0 };
    }

    /// A finger landed.
    pub fn press(self: *Controls, ring: *input.EventRing, id: usize, at: Point, now_ns: u64) void {
        assert(id != 0);
        // UIKit ends a touch before it uses its address again.
        assert(self.find(id) == null);
        if (self.finger_count == limits.MAX_TOUCHES) return;
        const role = self.roleAt(at);
        self.fingers[self.finger_count] = .{ .id = id, .role = role, .at = at };
        self.finger_count += 1;
        switch (role) {
            .stick => self.stick_origin = at,
            .look => {},
            .button => |button| sendButton(ring, button, true, now_ns),
        }
    }

    pub fn move(self: *Controls, ring: *input.EventRing, id: usize, at: Point, now_ns: u64) void {
        const index = self.find(id) orelse return;
        const finger = &self.fingers[index];
        const before = finger.at;
        finger.at = at;
        if (finger.role == .stick) {
            sendStick(ring, self.walk(), now_ns);
        } else {
            ring.push(.{ .tag = .mouse_move, .timestamp_ns = now_ns, .data = .{ .mouse_move = .{
                .x = at.x,
                .y = at.y,
                .delta_x = LOOK_GAIN * (at.x - before.x),
                .delta_y = LOOK_GAIN * (at.y - before.y),
            } } });
        }
    }

    pub fn lift(self: *Controls, ring: *input.EventRing, id: usize, now_ns: u64) void {
        const index = self.find(id) orelse return;
        assert(index < self.finger_count);
        const role = self.fingers[index].role;
        self.finger_count -= 1;
        self.fingers[index] = self.fingers[self.finger_count];
        switch (role) {
            .stick => sendStick(ring, .{ .x = 0, .y = 0 }, now_ns),
            .look => {},
            .button => |button| sendButton(ring, button, false, now_ns),
        }
    }

    /// Let go of everything, because the app is no longer in front.
    pub fn liftAll(self: *Controls, ring: *input.EventRing, now_ns: u64) void {
        while (self.finger_count > 0) self.lift(ring, self.fingers[0].id, now_ns);
        assert(self.finger_count == 0);
    }

    /// Which way the stick points: x to the right and y ahead, at most 1 long.
    pub fn walk(self: *const Controls) Point {
        const thumb = self.stickThumb() orelse return .{ .x = 0, .y = 0 };
        const x = thumb.x - self.stick_origin.x;
        const y = self.stick_origin.y - thumb.y;
        const length = @sqrt(x * x + y * y);
        if (length <= STICK_DEAD) return .{ .x = 0, .y = 0 };
        const scale = 1 / @max(length, STICK_RADIUS);
        return .{ .x = std.math.clamp(x * scale, -1, 1), .y = std.math.clamp(y * scale, -1, 1) };
    }

    pub fn stickThumb(self: *const Controls) ?Point {
        for (self.fingers[0..self.finger_count]) |*finger| if (finger.role == .stick) return finger.at;
        return null;
    }

    pub fn isHeld(self: *const Controls, button: Button) bool {
        for (self.fingers[0..self.finger_count]) |*finger| switch (finger.role) {
            .button => |held| if (held == button) return true,
            else => {},
        };
        return false;
    }

    /// Where a button is. They fan out around the right thumb's resting
    /// place, with the ones pressed in a fight closest to it.
    pub fn place(self: *const Controls, button: Button) Disc {
        const area = &self.area;
        const right = area.width - @max(area.right, 20);
        const bottom = area.height - @max(area.bottom, 16);
        return switch (button) {
            .fire => .{ .center = .{ .x = right - 92, .y = bottom - 92 }, .radius = 40 },
            .jump => .{ .center = .{ .x = right - 28, .y = bottom - 32 }, .radius = 28 },
            .zoom => .{ .center = .{ .x = right - 28, .y = bottom - 148 }, .radius = 28 },
            .reload => .{ .center = .{ .x = right - 104, .y = bottom - 176 }, .radius = 24 },
            .melee => .{ .center = .{ .x = right - 176, .y = bottom - 112 }, .radius = 24 },
            .grenade => .{ .center = .{ .x = right - 164, .y = bottom - 40 }, .radius = 24 },
            .stats => .{ .center = .{ .x = right - 24, .y = @max(area.top, 16) + 24 }, .radius = 22 },
        };
    }

    fn roleAt(self: *const Controls, at: Point) Role {
        for (std.enums.values(Button)) |button| {
            const disc = self.place(button);
            const x = at.x - disc.center.x;
            const y = at.y - disc.center.y;
            const reach = disc.radius + BUTTON_SLACK;
            if (x * x + y * y <= reach * reach) return .{ .button = button };
        }
        const walks = at.x < self.area.width * STICK_SHARE and self.stickThumb() == null;
        return if (walks) .stick else .look;
    }

    fn find(self: *const Controls, id: usize) ?u32 {
        assert(self.finger_count <= limits.MAX_TOUCHES);
        for (self.fingers[0..self.finger_count], 0..) |*finger, index| if (finger.id == id) return @intCast(index);
        return null;
    }
};

fn sendStick(ring: *input.EventRing, way: Point, now_ns: u64) void {
    assert(@abs(way.x) <= 1);
    assert(@abs(way.y) <= 1);
    ring.push(.{ .tag = .stick, .timestamp_ns = now_ns, .data = .{ .stick = .{ .right = way.x, .forward = way.y } } });
}

fn sendButton(ring: *input.EventRing, button: Button, down: bool, now_ns: u64) void {
    switch (button) {
        .fire => sendMouse(ring, .left, down, now_ns),
        .zoom => sendMouse(ring, .middle, down, now_ns),
        .jump => sendKey(ring, keys.KEY_SPACE, down, now_ns),
        .reload => sendKey(ring, keys.KEY_R, down, now_ns),
        .grenade => sendKey(ring, keys.KEY_G, down, now_ns),
        .melee => sendKey(ring, keys.KEY_F, down, now_ns),
        .stats => sendKey(ring, keys.KEY_TAB, down, now_ns),
    }
}

fn sendMouse(ring: *input.EventRing, button: input.MouseButton, down: bool, now_ns: u64) void {
    ring.push(.{
        .tag = if (down) .mouse_button_down else .mouse_button_up,
        .timestamp_ns = now_ns,
        .data = .{ .mouse_button = .{ .button = button, .x = 0, .y = 0, .click_count = 1 } },
    });
}

fn sendKey(ring: *input.EventRing, key_code: u16, down: bool, now_ns: u64) void {
    ring.push(.{
        .tag = if (down) .key_down else .key_up,
        .timestamp_ns = now_ns,
        .data = .{ .key = .{ .key_code = key_code, .is_repeat = false, .modifiers = 0 } },
    });
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

/// An iPhone on its side, and the input state its fingers drive.
const Phone = struct {
    controls: Controls,
    ring: input.EventRing,
    state: keys.InputState,

    fn initInPlace(self: *Phone) void {
        self.controls.initInPlace(.{ .width = 874, .height = 402, .left = 62, .right = 62, .bottom = 20 });
        self.ring = .{};
        keys.initInPlace(&self.state);
        self.state.look_captured = true;
    }

    fn take(self: *Phone) keys.FrameCommand {
        while (self.ring.pop()) |event| keys.applyEvent(&self.state, event);
        return keys.takeFrame(&self.state);
    }
};

test "touch: the stick walks the way the thumb went, until it lifts" {
    var phone: Phone = undefined;
    phone.initInPlace();
    phone.controls.press(&phone.ring, 1, .{ .x = 150, .y = 250 }, 1);
    try testing.expectEqual(0, phone.take().move_forward);
    // Up the screen is ahead, and further than the knob goes is no faster.
    phone.controls.move(&phone.ring, 1, .{ .x = 150, .y = 150 }, 2);
    var command = phone.take();
    try testing.expectApproxEqAbs(1, command.move_forward, 1e-6);
    try testing.expectApproxEqAbs(0, command.move_right, 1e-6);
    // Three right for four back keeps that direction. Eight keys could not.
    phone.controls.move(&phone.ring, 1, .{ .x = 210, .y = 330 }, 3);
    command = phone.take();
    try testing.expectApproxEqAbs(0.6, command.move_right, 1e-6);
    try testing.expectApproxEqAbs(-0.8, command.move_forward, 1e-6);
    // It is still held in the next frame, although nothing moved.
    try testing.expectApproxEqAbs(0.6, phone.take().move_right, 1e-6);
    phone.controls.lift(&phone.ring, 1, 4);
    command = phone.take();
    try testing.expectEqual(0, command.move_right);
    try testing.expectEqual(0, command.move_forward);
}

test "touch: the thumb that fires also aims, while the other one walks" {
    var phone: Phone = undefined;
    phone.initInPlace();
    const fire = phone.controls.place(.fire).center;
    phone.controls.press(&phone.ring, 1, .{ .x = 150, .y = 250 }, 1);
    phone.controls.press(&phone.ring, 2, fire, 1);
    phone.controls.move(&phone.ring, 1, .{ .x = 150, .y = 190 }, 2);
    phone.controls.move(&phone.ring, 2, .{ .x = fire.x + 10, .y = fire.y - 5 }, 2);
    const command = phone.take();
    try testing.expectEqual(1, command.fire);
    try testing.expectApproxEqAbs(1, command.move_forward, 1e-6);
    try testing.expectApproxEqAbs(10 * LOOK_GAIN, command.mouse_delta_x, 1e-4);
    try testing.expectApproxEqAbs(-5 * LOOK_GAIN, command.mouse_delta_y, 1e-4);
    // The walking thumb lifts first, which moves the other in the table.
    phone.controls.lift(&phone.ring, 1, 3);
    try testing.expectEqual(1, phone.take().fire);
    phone.controls.lift(&phone.ring, 2, 4);
    try testing.expectEqual(0, phone.take().fire);
}

test "touch: leaving the app lets go of everything" {
    var phone: Phone = undefined;
    phone.initInPlace();
    phone.controls.press(&phone.ring, 1, .{ .x = 150, .y = 250 }, 1);
    phone.controls.move(&phone.ring, 1, .{ .x = 150, .y = 190 }, 1);
    phone.controls.press(&phone.ring, 2, phone.controls.place(.fire).center, 1);
    phone.controls.press(&phone.ring, 3, phone.controls.place(.jump).center, 1);
    phone.controls.liftAll(&phone.ring, 2);
    // A tap that short still jumps once.
    _ = phone.take();
    const command = phone.take();
    try testing.expectEqual(0, command.fire);
    try testing.expectEqual(0, command.jump);
    try testing.expectEqual(0, command.move_forward);
    // UIKit may still report the same fingers afterwards.
    phone.controls.move(&phone.ring, 1, .{ .x = 10, .y = 10 }, 3);
    phone.controls.lift(&phone.ring, 2, 3);
    try testing.expect(phone.ring.pop() == null);
}

test "touch: no two buttons overlap, and all are on the smallest phone" {
    var controls: Controls = undefined;
    controls.initInPlace(.{ .width = 667, .height = 375 });
    for (std.enums.values(Button), 0..) |button, index| {
        const disc = controls.place(button);
        try testing.expect(disc.center.x - disc.radius > controls.area.width * STICK_SHARE);
        try testing.expect(disc.center.x + disc.radius <= controls.area.width);
        try testing.expect(disc.center.y - disc.radius >= 0);
        try testing.expect(disc.center.y + disc.radius <= controls.area.height);
        for (std.enums.values(Button)[index + 1 ..]) |other| {
            const next = controls.place(other);
            const gap = std.math.hypot(disc.center.x - next.center.x, disc.center.y - next.center.y);
            try testing.expect(gap >= disc.radius + next.radius);
        }
    }
}
