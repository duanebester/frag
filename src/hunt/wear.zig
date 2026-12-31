//! How long suppressors last. Everybody has one for each day, and it muffles
//! so many shots, on whichever gun, before it is worn out. So it pays to keep
//! it for the level where it helps most.
//!
//! Whoever hosts counts for everybody and has the last word. A guest counts too,
//! to show how many shots are left, and hears in the news when none are. A new
//! life brings a new gun but not a new suppressor, which is why the count is
//! here and not in the gun.

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");
const weapons = @import("../sim/weapons.zig");

/// About what a level takes, out of the four in a day.
pub const SHOTS: u8 = 60;
/// The player at this machine, then the slots that a server gives to people.
pub const HUNTERS: u32 = 1 + limits.MAX_HUNTERS;

pub const Wear = struct {
    /// Shots that each hunter's suppressor still muffles.
    left: [HUNTERS]u8,
    /// Shots of each gun that are counted already.
    seen: [HUNTERS]u32,

    pub fn initInPlace(self: *Wear) void {
        self.left = @splat(SHOTS);
        self.seen = @splat(0);
        assert(self.left[0] > 0);
    }

    /// Hand out new ones.
    pub fn renew(self: *Wear) void {
        self.left = @splat(SHOTS);
        assert(self.left[HUNTERS - 1] == SHOTS);
    }

    /// Count what this hunter's gun fired since the last call, and take a worn
    /// suppressor off it. Without a gun nobody has this place, and whoever
    /// comes next gets a new one.
    pub fn count(self: *Wear, index: u32, gun: ?*weapons.Weapon) void {
        assert(index < HUNTERS);
        const weapon = gun orelse {
            self.left[index] = SHOTS;
            self.seen[index] = 0;
            return;
        };
        // A lower count is a new life, which clears it.
        const seen = if (weapon.shots_fired >= self.seen[index]) self.seen[index] else 0;
        const fired: u8 = @intCast(@min(weapon.shots_fired - seen, SHOTS));
        self.seen[index] = weapon.shots_fired;
        if (weapon.suppressed) self.left[index] -|= fired;
        weapon.suppressor_worn = self.left[index] == 0;
        assert(self.left[index] <= SHOTS);
    }

    /// The same for a guest's own gun, where the host says whether the
    /// suppressor is worn out.
    pub fn countAsGuest(self: *Wear, weapon: *weapons.Weapon, worn: bool) void {
        self.count(0, weapon);
        // A lost packet may have cost the host a shot, or this phone may have
        // been away and got a new one.
        self.left[0] = if (worn) 0 else @max(self.left[0], 1);
        weapon.suppressor_worn = worn;
        assert(worn == (self.left[0] == 0));
    }
};

const testing = std.testing;

test "wear: only muffled shots count, a new life keeps the count, and a new day clears it" {
    var wear: Wear = undefined;
    wear.initInPlace();
    var weapon: weapons.Weapon = undefined;
    weapons.initInPlace(&weapon);
    weapon.shots_fired = 7;
    wear.count(1, &weapon);
    try testing.expectEqual(SHOTS, wear.left[1]);
    weapon.suppressed = true;
    weapon.shots_fired = 7 + SHOTS - 2;
    wear.count(1, &weapon);
    try testing.expectEqual(2, wear.left[1]);
    try testing.expectEqual(SHOTS, wear.left[0]);
    // Killed and back, with one shot already.
    weapons.initInPlace(&weapon);
    weapon.suppressed = true;
    weapon.shots_fired = 1;
    wear.count(1, &weapon);
    try testing.expectEqual(1, wear.left[1]);
    try testing.expect(!weapon.suppressor_worn);
    // More at once than are left.
    weapon.shots_fired = 4;
    wear.count(1, &weapon);
    try testing.expect(weapon.suppressor_worn);
    wear.renew();
    wear.count(1, &weapon);
    try testing.expect(!weapon.suppressor_worn);
}

test "wear: a guest counts for itself, and the host decides when it is over" {
    var wear: Wear = undefined;
    wear.initInPlace();
    var weapon: weapons.Weapon = undefined;
    weapons.initInPlace(&weapon);
    weapon.suppressed = true;
    weapon.shots_fired = 5;
    wear.countAsGuest(&weapon, false);
    try testing.expectEqual(SHOTS - 5, wear.left[0]);
    weapon.shots_fired = SHOTS + 3;
    wear.countAsGuest(&weapon, false);
    try testing.expectEqual(1, wear.left[0]);
    try testing.expect(!weapon.suppressor_worn);
    wear.countAsGuest(&weapon, true);
    try testing.expectEqual(0, wear.left[0]);
    try testing.expect(weapon.suppressor_worn);
}
