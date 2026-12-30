//! What a snapshot packet is made of: a row of sections, each with its kind and
//! its length in front.
//!
//! This is what lets builds of different age share a game. A client passes over
//! a kind of section it has never heard of, and reads only the part it knows of
//! one that has grown at its end. The rules that keep it so are in
//! `core/version.zig`.
//!
//! The players' section is the one that cannot grow (`snapshot_delta.zig`):
//! more about players goes into a section of its own.
//!
//! Layout of each, little-endian:
//!
//!   kind   : u8
//!   length : u16   (bytes that follow)

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");

/// The numbers go over the wire, so one is never used for anything else.
pub const Kind = enum(u8) {
    /// Everybody's place and state (`snapshot_delta.zig`). Always first.
    players = 1,
    /// The round and its score (`match_board.zig`).
    match = 2,
    /// Hits and throws the client may not have heard of (`hit_feed.zig`).
    hits = 3,
    /// What the game says in every snapshot. Only the game can read it.
    news = 4,
    /// What the game is played on, until the client has it. The same.
    terrain = 5,
};

const KINDS: u32 = std.enums.values(Kind).len;
pub const HEAD_BYTES: u32 = 3;
/// A newer server may send kinds that this build has not heard of.
const SECTIONS_MAX: u32 = 32;

/// Put the head in front of a section whose `length` bytes stand at
/// `at + HEAD_BYTES` already. Returns where the next one starts.
pub fn close(out: []u8, at: u32, kind: Kind, length: u32) u32 {
    assert(length > 0);
    assert(at + HEAD_BYTES + length <= out.len);
    out[at] = @backingInt(kind);
    std.mem.writeInt(u16, out[at + 1 ..][0..2], @intCast(length), .little);
    return at + HEAD_BYTES + length;
}

/// Append a section that is written somewhere else.
pub fn append(out: []u8, at: u32, kind: Kind, body: []const u8) u32 {
    assert(at + HEAD_BYTES + body.len <= out.len);
    @memcpy(out[at + HEAD_BYTES ..][0..body.len], body);
    return close(out, at, kind, @intCast(body.len));
}

pub const ReadError = error{BadSections};

/// The sections of one packet, each empty if it was not there.
pub const Sections = struct {
    bodies: [KINDS][]const u8,

    pub fn get(self: *const Sections, kind: Kind) []const u8 {
        return self.bodies[@backingInt(kind) - 1];
    }
};

comptime {
    for (std.enums.values(Kind), 1..) |kind, number| assert(@backingInt(kind) == number);
}

/// The packet decides every byte, so nothing in it is asserted.
pub fn read(payload: []const u8) ReadError!Sections {
    assert(payload.len <= limits.MAX_PACKET_PAYLOAD_BYTES);
    var sections: Sections = .{ .bodies = @splat("") };
    var rest = payload;
    for (0..SECTIONS_MAX) |_| {
        if (rest.len == 0) return sections;
        if (rest.len < HEAD_BYTES) return ReadError.BadSections;
        const length: usize = std.mem.readInt(u16, rest[1..3], .little);
        if (length == 0 or rest.len < HEAD_BYTES + length) return ReadError.BadSections;
        const body = rest[HEAD_BYTES..][0..length];
        const kind = std.enums.fromInt(Kind, rest[0]);
        rest = rest[HEAD_BYTES + length ..];
        const place = &sections.bodies[@backingInt(kind orelse continue) - 1];
        if (place.len > 0) return ReadError.BadSections;
        place.* = body;
    }
    return if (rest.len == 0) sections else ReadError.BadSections;
}

const testing = std.testing;

test "sections: each is found, and one from a newer build is passed over" {
    var wire: [64]u8 = @splat(0xAA);
    var end = append(&wire, 0, .players, "where");
    @memcpy(wire[end..][0..5], &[_]u8{ 200, 2, 0, 1, 2 });
    end = append(&wire, end + 5, .news, "hog");
    const found = try read(wire[0..end]);
    try testing.expectEqualStrings("where", found.get(.players));
    try testing.expectEqualStrings("hog", found.get(.news));
    try testing.expectEqualStrings("", found.get(.match));

    // Cut anywhere but between two of them, it is refused.
    for (1..end) |length| {
        if (length == 8 or length == 13) continue;
        try testing.expectError(ReadError.BadSections, read(wire[0..length]));
    }
    // Which of the two would count?
    end = append(&wire, end, .news, "pig");
    try testing.expectError(ReadError.BadSections, read(wire[0..end]));
}
