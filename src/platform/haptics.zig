//! The iPhone's vibration, as UIKit offers it.
//!
//! One generator for each kind of blow, made up front and kept warm, because a
//! cold one answers late. The player can turn all of them off in the iPhone's
//! own settings, and then these calls do nothing.

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

const objc = @import("objc.zig");

comptime {
    assert(builtin.target.os.tag == .ios);
}

/// `UIImpactFeedbackStyle`.
pub const Style = enum(c_long) { light = 0, heavy = 2, rigid = 4 };

var generators: std.EnumArray(Style, objc.Id) = .initFill(null);

/// Main thread only, like everything here.
pub fn init() void {
    for (std.enums.values(Style)) |style| {
        assert(generators.get(style) == null);
        const made = objc.msg(objc.Id, objc.msg0(objc.Id, objc.cls("UIImpactFeedbackGenerator"), objc.sel("alloc")), objc.sel("initWithStyle:"), .{@as(c_long, @backingInt(style))});
        assert(made != null);
        objc.msg0(void, made, objc.sel("prepare"));
        generators.set(style, made);
    }
}

/// One blow, with a strength from 0 to 1.
pub fn play(style: Style, strength: f64) void {
    assert(strength > 0);
    assert(strength <= 1);
    const generator = generators.get(style);
    assert(generator != null);
    objc.msg(void, generator, objc.sel("impactOccurredWithIntensity:"), .{strength});
    // For the next one.
    objc.msg0(void, generator, objc.sel("prepare"));
}
