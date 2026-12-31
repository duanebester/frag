//! What a hunt's server tells everybody besides the players and the match:
//! which field is being played, what is left of the farm, who squealed, whose
//! suppressor is worn out, and whether the first hog is the boss.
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
//!   boss    : u8       (1 if the first hog is the boss, since version 4)

const std = @import("std");
const assert = std.debug.assert;

const farms = @import("farm.zig");
const limits = @import("../limits.zig");
const plans = @import("plan.zig");

pub const BYTES: u32 = 20;
/// All that version 3 had to say. It knew no boss.
const BYTES_MIN: u32 = 19;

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
    /// A guest cannot tell from the level, because an older host has none.
    boss: bool,
};

pub fn write(news: *const News) [BYTES]u8 {
    assert(news.level > 0);
    assert(news.level <= limits.HUNT_LEVELS);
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
    wire[19] = @intFromBool(news.boss);
    return wire;
}

/// Null for anything a server would not send. The packet decides every byte,
/// so nothing in it is asserted.
pub fn read(wire: []const u8) ?News {
    if (wire.len < BYTES_MIN) return null;
    var news: News = .{
        .level = std.mem.readInt(u16, wire[0..2], .little),
        .farm = undefined,
        .squeals = wire[6..14].*,
        .field = std.mem.readInt(u32, wire[14..18], .little),
        .worn = wire[18],
        .boss = wire.len > BYTES_MIN and wire[19] == 1,
    };
    if (news.level == 0) return null;
    for (wire[2..6], 0..) |pair, index| {
        news.farm.left[2 * index] = pair & 15;
        news.farm.left[2 * index + 1] = pair >> 4;
    }
    for (news.farm.left) |left| if (left > farms.RAMS) return null;
    return news;
}

const testing = std.testing;

test "hunt news: what was written is read back, and a packet nobody would send is refused" {
    var news: News = .{ .level = limits.HUNT_LEVELS, .farm = .{ .left = .{ 8, 0, 1, 2, 3, 4, 5, 7 } }, .squeals = .{ 1, 2, 3, 4, 5, 6, 7, 255 }, .field = 0x89AB_CDEF, .worn = 0b0100_0001, .boss = true };
    var wire = write(&news);
    try testing.expectEqualDeep(news, read(&wire).?);
    try testing.expectEqual(null, read(wire[0 .. BYTES_MIN - 1]));
    // From a host that knows no boss.
    news.boss = false;
    try testing.expectEqualDeep(news, read(wire[0..BYTES_MIN]).?);
    // A good that takes more rams than a whole one.
    wire[3] = 0x90;
    try testing.expectEqual(null, read(&wire));
    wire[3] = 0;
    // A newer server may have more levels, and more to say.
    wire[0..2].* = .{ limits.HUNT_LEVELS + 1, 0 };
    const longer = wire ++ [_]u8{ 0xAA, 0xBB };
    try testing.expectEqual(limits.HUNT_LEVELS + 1, read(&longer).?.level);
    wire[0] = 0;
    try testing.expectEqual(null, read(&wire));
}
