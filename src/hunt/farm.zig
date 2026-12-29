//! What the herd has wrecked on this level, and whether that is enough to win.
//!
//! The herd wins as a team: it does not matter which hog broke what. The
//! goods stand where the plan says (`plan.zig`), and this counts how much each
//! can still take.

const std = @import("std");
const assert = std.debug.assert;

const plans = @import("plan.zig");

/// Rams that a good withstands, less one. One hog needs a few seconds for
/// them, which is the hunter's chance to save it.
pub const RAMS: u8 = 8;
/// The farm is lost with this many goods. The others give the herd a choice
/// of where to strike.
pub const WRECKS_TO_WIN: u32 = 5;

comptime {
    assert(WRECKS_TO_WIN < plans.GOODS);
    assert(RAMS > 1);
}

pub const Farm = struct {
    /// Rams until each good breaks. Zero is a wreck.
    left: [plans.GOODS]u8,

    pub fn initInPlace(self: *Farm) void {
        self.left = @splat(RAMS);
        assert(self.wrecked() == 0);
    }

    pub fn stands(self: *const Farm, index: usize) bool {
        assert(index < plans.GOODS);
        return self.left[index] > 0;
    }

    /// A hog rams a good. Returns whether that broke it.
    pub fn ram(self: *Farm, index: usize) bool {
        assert(self.stands(index));
        self.left[index] -= 1;
        return self.left[index] == 0;
    }

    pub fn wrecked(self: *const Farm) u32 {
        const count: u32 = @intCast(std.mem.countScalar(u8, &self.left, 0));
        assert(count <= plans.GOODS);
        return count;
    }

    pub fn lost(self: *const Farm) bool {
        return self.wrecked() >= WRECKS_TO_WIN;
    }
};

const testing = std.testing;

test "hog farm: it is lost with the fifth wreck, and half-broken goods do not count" {
    var farm: Farm = undefined;
    farm.initInPlace();
    // Every good is hurt, none is broken.
    for (0..plans.GOODS) |index| for (0..RAMS - 1) |_| try testing.expect(!farm.ram(index));
    try testing.expectEqual(0, farm.wrecked());
    for ([_]usize{ 6, 0, 3, 7 }) |index| try testing.expect(farm.ram(index));
    try testing.expect(!farm.lost());
    try testing.expect(!farm.stands(3));
    try testing.expect(farm.stands(1));
    try testing.expect(farm.ram(1));
    try testing.expect(farm.lost());
}
