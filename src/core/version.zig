//! Which other builds this one can share a game with.
//!
//! Every build says two numbers when it joins a game, answers somebody who
//! joins, or announces its own: the version it speaks, and the oldest one it
//! still plays with. Both ends work out the same answer from them, so whoever
//! has to update is told before anything goes wrong.
//!
//! What changes them:
//!
//! - More at the end of an input, or of a snapshot section that may grow, or
//!   a new section, a new bit or a new kind of event: raise `SPEAKS`. Older
//!   builds pass over what they do not know.
//! - Anything that makes a client predict something else than the server does,
//!   such as how fast people run or guns fire, or that gives an old byte a new
//!   meaning: raise `SPEAKS`, and `OLDEST` to the same.
//!
//! What only the server decides, such as hogs, damage and scores, changes
//! neither. `hunt/recording_test.zig` plays games that older builds recorded,
//! and fails when `OLDEST` should have been raised.

const std = @import("std");
const assert = std.debug.assert;

pub const SPEAKS: u16 = 1;
pub const OLDEST: u16 = 1;

comptime {
    // 0 stands for the builds from before there were versions.
    assert(OLDEST > 0);
    assert(OLDEST <= SPEAKS);
}

/// As somebody else said it, so nothing about it is certain.
pub const Version = struct { speaks: u16, oldest: u16 };

pub const ours: Version = .{ .speaks = SPEAKS, .oldest = OLDEST };
/// What a build that says nothing has.
pub const none: Version = .{ .speaks = 0, .oldest = 0 };

pub const Fit = enum { plays, guest_is_old, host_is_old };

/// Whether two builds can share a game, and which of them is too old if not.
pub fn fit(guest: Version, host: Version) Fit {
    if (guest.speaks < host.oldest) return .guest_is_old;
    if (host.speaks < guest.oldest) return .host_is_old;
    return .plays;
}

pub const BYTES: u32 = 4;

pub fn write(version: Version, out: *[BYTES]u8) void {
    assert(version.speaks > 0);
    std.mem.writeInt(u16, out[0..2], version.speaks, .little);
    std.mem.writeInt(u16, out[2..4], version.oldest, .little);
}

/// More may follow, from a build that has more to say.
pub fn read(wire: []const u8) Version {
    if (wire.len < BYTES) return none;
    return .{ .speaks = std.mem.readInt(u16, wire[0..2], .little), .oldest = std.mem.readInt(u16, wire[2..4], .little) };
}

/// The same for an announcement, whose record is a list of texts, each after
/// a byte with its length.
pub const record = std.fmt.comptimePrint("{c}{s}", .{ @as(u8, @intCast(words.len)), words });
const KEY = "version=";
const words = std.fmt.comptimePrint(KEY ++ "{d},{d}", .{ SPEAKS, OLDEST });

/// Anybody can announce anything, so whatever makes no sense is no version.
pub fn readRecord(text: []const u8) Version {
    var rest = text;
    // Each turn takes at least one byte of a record that has 64 KiB at most.
    while (rest.len > 0) {
        const length: usize = rest[0];
        if (rest.len < 1 + length) return none;
        const entry = rest[1..][0..length];
        rest = rest[1 + length ..];
        if (!std.mem.startsWith(u8, entry, KEY)) continue;
        var numbers = std.mem.splitScalar(u8, entry[KEY.len..], ',');
        const speaks = std.fmt.parseInt(u16, numbers.first(), 10) catch return none;
        const oldest = std.fmt.parseInt(u16, numbers.next() orelse return none, 10) catch return none;
        return .{ .speaks = speaks, .oldest = oldest };
    }
    return none;
}

const testing = std.testing;

test "version: builds play as far back as both allow, and it is clear who is too old" {
    const Case = struct { guest: Version, host: Version, wanted: Fit };
    for ([_]Case{
        .{ .guest = .{ .speaks = 3, .oldest = 2 }, .host = .{ .speaks = 3, .oldest = 2 }, .wanted = .plays },
        .{ .guest = .{ .speaks = 2, .oldest = 1 }, .host = .{ .speaks = 3, .oldest = 2 }, .wanted = .plays },
        .{ .guest = .{ .speaks = 3, .oldest = 2 }, .host = .{ .speaks = 2, .oldest = 1 }, .wanted = .plays },
        .{ .guest = .{ .speaks = 1, .oldest = 1 }, .host = .{ .speaks = 3, .oldest = 2 }, .wanted = .guest_is_old },
        .{ .guest = .{ .speaks = 3, .oldest = 2 }, .host = .{ .speaks = 1, .oldest = 1 }, .wanted = .host_is_old },
        .{ .guest = none, .host = ours, .wanted = .guest_is_old },
        .{ .guest = ours, .host = none, .wanted = .host_is_old },
    }) |case| try testing.expectEqual(case.wanted, fit(case.guest, case.host));
}

test "version: it is read back from a packet and from an announcement, with more around it" {
    var wire: [BYTES + 1]u8 = @splat(9);
    write(.{ .speaks = 513, .oldest = 2 }, wire[0..BYTES]);
    try testing.expectEqual(Version{ .speaks = 513, .oldest = 2 }, read(&wire));
    try testing.expectEqual(none, read(wire[0..3]));
    try testing.expectEqual(none, read(""));

    try testing.expectEqual(ours, readRecord(record));
    try testing.expectEqual(ours, readRecord("\x03a=b" ++ record ++ "\x01c"));
    // iOS announces a single empty text where there is no record.
    for ([_][]const u8{ "", "\x00", "\x09version=1", "\x0aversion=1,", "\x0bversion=x,1", "\xffversion=1,1", "\x0fversion=70000,1" }) |bad| {
        try testing.expectEqual(none, readRecord(bad));
    }
}
