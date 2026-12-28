//! The iPhone's motion sensors, as CoreMotion reports them.
//!
//! CoreMotion already merges the gyroscope with the accelerometer. It says how
//! fast the phone turns, without the gyroscope's own drift, which way is
//! down, and how hard something pushes it besides. `game/motion.zig` makes aim
//! and taps of that. This file only hands the samples over.
//!
//! They come through a handler, because a poll would miss some of them, and with
//! them some of the turn. The handler has a queue of its own:
//! the main one starts only one sample per frame, so below 100 frames per
//! second the aim would fall further and further behind. Every frame takes all
//! that have come since the last one.

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

const math = @import("../core/math.zig");
const limits = @import("../limits.zig");
const objc = @import("objc.zig");

comptime {
    assert(builtin.target.os.tag == .ios);
}

/// All in the phone's own axes: held upright, x is right, y is up and z comes
/// out of the screen.
pub const Sample = struct {
    /// On the clock of `clock.zig`.
    timestamp_ns: u64,
    /// Radians per second about each axis, by the right-hand rule.
    turn: math.Vec3,
    /// In g, toward the ground.
    gravity: math.Vec3,
    /// In g, without gravity.
    push: math.Vec3,
};

/// As often as the phone can. iOS lowers it to what the sensors manage.
const INTERVAL_S: f64 = 1.0 / 200.0;

/// `NSQualityOfServiceUserInteractive`.
const QOS_USER_INTERACTIVE: c_long = 0x21;

/// `CMRotationRate` and `CMAcceleration`.
const Triple = extern struct { x: f64, y: f64, z: f64 };

/// The block ABI, as `gfx/present_timer.zig` explains it.
const BLOCK_IS_GLOBAL: c_int = 1 << 28;
extern var _NSConcreteGlobalBlock: anyopaque;
const BlockDescriptor = extern struct { reserved: c_ulong, size: c_ulong };
const Block = extern struct {
    isa: ?*anyopaque,
    flags: c_int,
    reserved: c_int,
    invoke: *const fn (?*anyopaque, objc.Id, objc.Id) callconv(.c) void,
    descriptor: *const BlockDescriptor,
};
var block_descriptor: BlockDescriptor = .{ .reserved = 0, .size = @sizeOf(Block) };
var block: Block = .{ .isa = null, .flags = BLOCK_IS_GLOBAL, .reserved = 0, .invoke = onSample, .descriptor = &block_descriptor };

/// Resolved up front, because the cache of `objc.sel` belongs to the main thread.
const Selectors = struct { timestamp: objc.Sel, turn: objc.Sel, gravity: objc.Sel, push: objc.Sel };

var selectors: Selectors = undefined;
var manager: objc.Id = null;
var queue: objc.Id = null;
var running: bool = false;

/// The handler writes and the main thread reads. Both counts only grow, and
/// each has one writer, so no lock is needed.
var samples: [limits.MAX_MOTION_SAMPLES]Sample = undefined;
var written: std.atomic.Value(u32) = .init(0);
var taken: std.atomic.Value(u32) = .init(0);

/// Make the one manager an app should have. False if the phone has no sensors.
pub fn init() bool {
    assert(manager == null);
    assert(queue == null);
    manager = objc.msg0(objc.Id, objc.cls("CMMotionManager"), objc.sel("new"));
    assert(manager != null);
    if (!objc.msg0(bool, manager, objc.sel("isDeviceMotionAvailable"))) return false;
    objc.msg(void, manager, objc.sel("setDeviceMotionUpdateInterval:"), .{INTERVAL_S});
    selectors = .{
        .timestamp = objc.sel("timestamp"),
        .turn = objc.sel("rotationRate"),
        .gravity = objc.sel("gravity"),
        .push = objc.sel("userAcceleration"),
    };
    block.isa = @ptrCast(&_NSConcreteGlobalBlock);
    queue = objc.msg0(objc.Id, objc.cls("NSOperationQueue"), objc.sel("new"));
    assert(queue != null);
    // One at a time, or the samples could change places.
    objc.msg(void, queue, objc.sel("setMaxConcurrentOperationCount:"), .{@as(c_long, 1)});
    objc.msg(void, queue, objc.sel("setQualityOfService:"), .{QOS_USER_INTERACTIVE});
    return true;
}

/// Start or stop the samples. UIKit repeats itself, so asking twice is fine.
pub fn setRunning(on: bool) void {
    if (queue == null or on == running) return;
    assert(manager != null);
    running = on;
    if (on) {
        objc.msg(void, manager, objc.sel("startDeviceMotionUpdatesToQueue:withHandler:"), .{ queue, @as(objc.Id, @ptrCast(&block)) });
    } else {
        objc.msg0(void, manager, objc.sel("stopDeviceMotionUpdates"));
    }
}

/// The oldest sample nobody has taken yet.
pub fn take() ?Sample {
    const index = taken.load(.monotonic);
    const waiting = written.load(.acquire) -% index;
    assert(waiting <= limits.MAX_MOTION_SAMPLES);
    if (waiting == 0) return null;
    const sample = samples[index % limits.MAX_MOTION_SAMPLES];
    taken.store(index +% 1, .release);
    return sample;
}

fn onSample(_: ?*anyopaque, motion: objc.Id, _: objc.Id) callconv(.c) void {
    // Null with an error. The next sample may be fine.
    if (motion == null) return;
    const index = written.load(.monotonic);
    const waiting = index -% taken.load(.acquire);
    assert(waiting <= limits.MAX_MOTION_SAMPLES);
    // Nobody has drawn for a while, and what the phone did meanwhile was not aiming.
    if (waiting == limits.MAX_MOTION_SAMPLES) return;
    const seconds = objc.msg0(f64, motion, selectors.timestamp);
    assert(seconds >= 0);
    samples[index % limits.MAX_MOTION_SAMPLES] = .{
        .timestamp_ns = @intFromFloat(seconds * std.time.ns_per_s),
        .turn = vector(objc.msg0(Triple, motion, selectors.turn)),
        .gravity = vector(objc.msg0(Triple, motion, selectors.gravity)),
        .push = vector(objc.msg0(Triple, motion, selectors.push)),
    };
    written.store(index +% 1, .release);
}

fn vector(triple: Triple) math.Vec3 {
    return math.Vec3.init(@floatCast(triple.x), @floatCast(triple.y), @floatCast(triple.z));
}
