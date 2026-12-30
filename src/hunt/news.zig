//! What a hunt's server tells everybody besides the players and the match:
//! which field is being played, what is left of the farm, who squealed, and whose
//! suppressor is worn out.
//!
//! It goes out with every snapshot and says how things are, never what
//! changed, so a lost packet costs nothing.
//!
//! Layout, little-endian:
//!
//!   seed    : u64      (0 is the first level's field)
//!   level   : u16      (from 1 to `HUNT_LEVELS`)
//!   farm    : 4 x u8   (rams that each good still takes, two in a byte)
//!   squeals : 8 x u8   (how often each hog has squealed, modulo 256)
//!   field   : u32      (a hash of the finished field)
//!   worn    : u8       (a bit for each guest whose suppressor is worn out)

const std = @import("std");
const assert = std.debug.assert;

const farms = @import("farm.zig");
const limits = @import("../limits.zig");
const plans = @import("plan.zig");

pub const BYTES: u32 = 27;

comptime {
    assert(BYTES <= limits.MAX_NEWS_BYTES);
    assert(plans.GOODS == 8);
    assert(limits.MAX_HOGS == 8);
    assert(limits.MAX_HUNTERS == 8);
    assert(farms.RAMS <= 15);
}

pub const News = struct {
    seed: u64,
    level: u16,
    farm: farms.Farm,
    squeals: [limits.MAX_HOGS]u8,
    field: u32,
    /// Without the host, who knows. There is no room for how many shots are
    /// left, so a guest counts its own.
    worn: u8,
};

pub fn write(news: *const News) [BYTES]u8 {
    assert(news.level > 0);
    assert(news.level <= limits.HUNT_LEVELS);
    var wire: [BYTES]u8 = undefined;
    std.mem.writeInt(u64, wire[0..8], news.seed, .little);
    std.mem.writeInt(u16, wire[8..10], news.level, .little);
    for (wire[10..14], 0..) |*pair, index| {
        const low = news.farm.left[2 * index];
        const high = news.farm.left[2 * index + 1];
        assert(low <= farms.RAMS);
        assert(high <= farms.RAMS);
        pair.* = low | high << 4;
    }
    wire[14..22].* = news.squeals;
    std.mem.writeInt(u32, wire[22..26], news.field, .little);
    wire[26] = news.worn;
    return wire;
}

/// Null for anything a server would not send. The packet decides every byte,
/// so nothing in it is asserted.
pub fn read(wire: []const u8) ?News {
    if (wire.len != BYTES) return null;
    var news: News = .{
        .seed = std.mem.readInt(u64, wire[0..8], .little),
        .level = std.mem.readInt(u16, wire[8..10], .little),
        .farm = undefined,
        .squeals = wire[14..22].*,
        .field = std.mem.readInt(u32, wire[22..26], .little),
        .worn = wire[26],
    };
    if (news.level == 0 or news.level > limits.HUNT_LEVELS) return null;
    for (wire[10..14], 0..) |pair, index| {
        news.farm.left[2 * index] = pair & 15;
        news.farm.left[2 * index + 1] = pair >> 4;
    }
    for (news.farm.left) |left| if (left > farms.RAMS) return null;
    return news;
}

const testing = std.testing;

test "hunt news: what was written is read back, and a packet nobody would send is refused" {
    var news: News = .{ .seed = 0xFEDC_BA98_7654_3210, .level = limits.HUNT_LEVELS, .farm = .{ .left = .{ 8, 0, 1, 2, 3, 4, 5, 7 } }, .squeals = .{ 1, 2, 3, 4, 5, 6, 7, 255 }, .field = 0x89AB_CDEF, .worn = 0b0100_0001 };
    var wire = write(&news);
    try testing.expectEqualDeep(news, read(&wire).?);
    try testing.expectEqual(null, read(wire[0 .. BYTES - 1]));
    // A good that takes more rams than a whole one.
    wire[11] = 0x90;
    try testing.expectEqual(null, read(&wire));
    wire[11] = 0;
    for ([_]u8{ 0, limits.HUNT_LEVELS + 1 }) |level| {
        wire[8..10].* = .{ level, 0 };
        try testing.expectEqual(null, read(&wire));
    }
}
