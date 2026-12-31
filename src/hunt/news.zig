//! What a hunt's server tells everybody besides the players and the match:
//! which field is being played, what is left of the farm, who squealed, whose
//! suppressor is worn out, whether the first hog is the boss or all of them are
//! undead, and how far along a trail the hunters are.
//!
//! It goes out with every snapshot and says how things are, never what
//! changed, so a lost packet costs nothing.
//!
//! Layout, little-endian. A newer server may add to the end:
//!
//!   level   : u16      (from 1)
//!   farm    : 4 x u8   (rams that each good still takes, two in a byte)
//!   squeals : 8 x u8   (how often each hog has squealed, modulo 256)
//!   field   : u32      (a hash of the finished field)
//!   worn    : u8       (a bit for each guest whose suppressor is worn out)
//!   kind    : u8       (1 if the first hog is the boss. The lowest two bits
//!                       are 2 if the hogs are undead, the next two how often
//!                       the hunters may still die, and the rest how many
//!                       zombies are left)
//!   trail   : u8       (0 without one. The lowest three bits are the stretch,
//!                       the next two how often the hunters may still die, and
//!                       the rest how many of them the others wait for)

const std = @import("std");
const assert = std.debug.assert;

const farms = @import("farm.zig");
const limits = @import("../limits.zig");
const plans = @import("plan.zig");
const trails = @import("trail.zig");

pub const BYTES: u32 = 21;

comptime {
    assert(BYTES <= limits.MAX_NEWS_BYTES);
    assert(plans.GOODS == 8);
    assert(limits.MAX_HOGS == 8);
    assert(limits.MAX_HUNTERS == 8);
    assert(farms.RAMS <= 15);
}

pub const News = struct {
    level: u16,
    farm: farms.Farm,
    squeals: [limits.MAX_HOGS]u8,
    field: u32,
    /// Without the host, who knows. A guest counts its own shots.
    worn: u8,
    boss: bool,
    /// Null for hogs that live.
    zombies: ?Zombies,
    /// Null on a level that is no trail.
    trail: ?Trail,
};

/// `chances` are as for the zombies.
pub const Trail = packed struct(u8) { stretch: u3, chances: u2, waiting: u3 };

pub const Zombies = struct {
    /// How many more deaths the hunters can afford, the one that ends the level
    /// included.
    chances: u2,
    /// Those that will get up again count.
    left: u4,
};
const BOSS: u8 = 1;
const UNDEAD: u2 = 2;

fn kindOf(news: *const News) u8 {
    const zombies = news.zombies orelse return if (news.boss) BOSS else 0;
    assert(!news.boss);
    assert(zombies.left <= limits.MAX_HOGS);
    return @as(u8, UNDEAD) | @as(u8, zombies.chances) << 2 | @as(u8, zombies.left) << 4;
}

pub fn write(news: *const News) [BYTES]u8 {
    assert(news.level > 0);
    assert(news.level <= limits.ZOMBIE_LEVEL);
    var wire: [BYTES]u8 = undefined;
    std.mem.writeInt(u16, wire[0..2], news.level, .little);
    for (wire[2..6], 0..) |*pair, index| {
        const low = news.farm.left[2 * index];
        const high = news.farm.left[2 * index + 1];
        assert(low <= farms.RAMS);
        assert(high <= farms.RAMS);
        pair.* = low | high << 4;
    }
    wire[6..14].* = news.squeals;
    std.mem.writeInt(u32, wire[14..18], news.field, .little);
    wire[18] = news.worn;
    wire[19] = kindOf(news);
    wire[20] = if (news.trail) |trail| @bitCast(trail) else 0;
    if (news.trail) |trail| assert(trail.stretch > 0);
    return wire;
}

/// Null for anything a server would not send. The packet decides every byte,
/// so nothing in it is asserted.
pub fn read(wire: []const u8) ?News {
    if (wire.len < BYTES) return null;
    const kind = wire[19];
    const trail: Trail = @bitCast(wire[20]);
    var news: News = .{
        .level = std.mem.readInt(u16, wire[0..2], .little),
        .farm = undefined,
        .squeals = wire[6..14].*,
        .field = std.mem.readInt(u32, wire[14..18], .little),
        .worn = wire[18],
        .boss = kind == BOSS,
        .zombies = if (kind & 3 == UNDEAD) .{ .chances = @truncate(kind >> 2), .left = @truncate(kind >> 4) } else null,
        .trail = if (trail.stretch > 0) trail else null,
    };
    if (news.level == 0 or trail.stretch > trails.LAST) return null;
    if (news.zombies) |zombies| if (zombies.left > limits.MAX_HOGS) return null;
    for (wire[2..6], 0..) |pair, index| {
        news.farm.left[2 * index] = pair & 15;
        news.farm.left[2 * index + 1] = pair >> 4;
    }
    for (news.farm.left) |left| if (left > farms.RAMS) return null;
    return news;
}

const testing = std.testing;

test "hunt news: what was written is read back, and a packet nobody would send is refused" {
    var news: News = .{ .level = limits.HUNT_LEVELS, .farm = .{ .left = .{ 8, 0, 1, 2, 3, 4, 5, 7 } }, .squeals = .{ 1, 2, 3, 4, 5, 6, 7, 255 }, .field = 0x89AB_CDEF, .worn = 0b0100_0001, .boss = true, .zombies = null, .trail = null };
    var wire = write(&news);
    try testing.expectEqualDeep(news, read(&wire).?);
    try testing.expectEqual(null, read(wire[0 .. BYTES - 1]));
    news.boss = false;
    news.trail = .{ .stretch = trails.LAST, .chances = 3, .waiting = 7 };
    wire = write(&news);
    try testing.expectEqualDeep(news, read(&wire).?);
    // Past the end of the trail.
    wire[20] = trails.LAST + 1;
    try testing.expectEqual(null, read(&wire));
    news.trail = null;
    news.zombies = .{ .chances = 3, .left = limits.MAX_HOGS };
    wire = write(&news);
    try testing.expectEqualDeep(news, read(&wire).?);
    wire[19] = 0x92;
    try testing.expectEqual(null, read(&wire));
    wire[19] = 0;
    // A good that takes more rams than a whole one.
    wire[3] = 0x90;
    try testing.expectEqual(null, read(&wire));
    wire[3] = 0;
    // A newer server may have more levels, and more to say.
    wire[0..2].* = .{ limits.ZOMBIE_LEVEL + 1, 0 };
    const longer = wire ++ [_]u8{ 0xAA, 0xBB };
    try testing.expectEqual(limits.ZOMBIE_LEVEL + 1, read(&longer).?.level);
    wire[0] = 0;
    try testing.expectEqual(null, read(&wire));
}
