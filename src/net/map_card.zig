//! Which map a server plays, and how a client finds out.
//!
//! A map is installed once per process, before anything else starts, so the
//! client has to know its name before it can join. It asks with a
//! `map_request`, which the server answers without giving the asker a place
//! in the match, so looking costs nobody a slot.
//!
//! The name alone is not enough: two builds of the game may disagree about
//! what a name or a seed stands for, and a client that collides with other
//! walls than the server's never stops being corrected. The card therefore
//! also carries a hash of the finished map, and the handshake compares it
//! (`handshake.zig`).

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");
const packet = @import("packet.zig");
const socket = @import("../platform/socket.zig");

pub const NAME_BYTES: u32 = 32;
/// A request is padded to the size of its answer. A server that sent back
/// more than it got could be used to flood somebody else.
pub const CARD_BYTES: u32 = 8 + NAME_BYTES;

pub const MapCard = struct {
    /// `maps.fingerprint`. 0 on both ends of a match that never set it.
    id: u64 = 0,
    /// Padded with zeroes.
    name: [NAME_BYTES]u8 = @splat(0),

    pub fn text(self: *const MapCard) []const u8 {
        const end = std.mem.indexOfScalar(u8, &self.name, 0) orelse NAME_BYTES;
        assert(end <= NAME_BYTES);
        return self.name[0..end];
    }

    /// `name` comes from the list of maps or is a number.
    pub fn setName(self: *MapCard, name: []const u8) void {
        assert(name.len > 0);
        assert(name.len <= NAME_BYTES);
        self.name = @splat(0);
        @memcpy(self.name[0..name.len], name);
    }
};

pub fn encode(card: *const MapCard, out: *[CARD_BYTES]u8) void {
    assert(card.text().len > 0);
    std.mem.writeInt(u64, out[0..8], card.id, .little);
    out[8..].* = card.name;
}

/// Null for anything a server would not send. The name is printed and looked
/// up, so it may only hold what map names are made of.
pub fn decode(payload: []const u8) ?MapCard {
    // A newer server may have more to say.
    if (payload.len < CARD_BYTES) return null;
    const card: MapCard = .{ .id = std.mem.readInt(u64, payload[0..8], .little), .name = payload[8..CARD_BYTES].* };
    const name = card.text();
    if (name.len == 0) return null;
    for (name) |letter| if (!std.ascii.isAlphanumeric(letter) and letter != '_') return null;
    for (card.name[name.len..]) |rest| if (rest != 0) return null;
    return card;
}

/// How long to wait for each answer, and how often to look for it.
const ANSWER_MS: u32 = 250;
const LOOK_MS: u32 = 5;

pub const AskError = error{ SocketFailed, NoAnswer };

/// Ask `server` for its card up to `tries` times. Blocks, so only for before
/// the game starts.
pub fn ask(server: socket.Endpoint, tries: u32) AskError!MapCard {
    assert(server.host_port != 0);
    assert(tries > 0);
    var line = socket.open() catch return error.SocketFailed;
    defer socket.close_(&line);

    socket.bindAny(&line, 0) catch return error.SocketFailed;
    socket.setNonBlocking(&line) catch return error.SocketFailed;
    for (0..tries) |_| {
        // Nobody may be listening yet, which some sends report. Then the
        // next try is as good as any.
        send(&line, server) catch {};
        for (0..ANSWER_MS / LOOK_MS) |_| {
            if (hear(&line, server)) |card| return card;
            const pause: std.c.timespec = .{ .sec = 0, .nsec = LOOK_MS * std.time.ns_per_ms };
            _ = std.c.nanosleep(&pause, null); // Waking early only looks sooner.
        }
    }
    return error.NoAnswer;
}

fn send(line: *socket.Socket, server: socket.Endpoint) socket.SendError!void {
    const blank: [CARD_BYTES]u8 = @splat(0);
    var wire: [limits.MAX_PACKET_BYTES]u8 = undefined;
    const length = packet.serializeHeader(packet.looseHeader(.map_request, CARD_BYTES), &blank, &wire);
    assert(length == packet.HEADER_BYTES + CARD_BYTES);
    return socket.send(line, wire[0..length], server);
}

/// The first good answer waiting on `line`, if there is one.
fn hear(line: *socket.Socket, server: socket.Endpoint) ?MapCard {
    var buffer: [limits.MAX_PACKET_BYTES]u8 = undefined;
    for (0..limits.MAX_NET_CONNECTIONS) |_| {
        const got = socket.recv(line, &buffer) catch return null;
        assert(got.bytes_received <= buffer.len);
        if (got.source.host_addr != server.host_addr or got.source.host_port != server.host_port) continue;
        const parsed = packet.deserializeHeader(buffer[0..got.bytes_received]) catch continue;
        if (packet.typeOf(parsed.header) != .map_response) continue;
        if (decode(parsed.payload)) |card| return card;
    }
    return null;
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "a map card survives the wire, and damaged ones do not" {
    // The name reaches a terminal and the map list, so anything but letters,
    // digits and underscores has to be refused, and so does a gap in it.
    var card: MapCard = .{ .id = 0x0123_4567_89AB_CDEF };
    card.setName("skyline");
    var wire: [CARD_BYTES]u8 = undefined;
    encode(&card, &wire);
    const back = decode(&wire).?;
    try testing.expectEqual(card.id, back.id);
    try testing.expectEqualStrings("skyline", back.text());

    try testing.expectEqual(null, decode(wire[0 .. CARD_BYTES - 1]));
    for ([_]struct { at: usize, byte: u8 }{ .{ .at = 8, .byte = 0 }, .{ .at = 10, .byte = 0x1B }, .{ .at = 10, .byte = '/' }, .{ .at = CARD_BYTES - 1, .byte = 'x' } }) |damage| {
        var bad = wire;
        bad[damage.at] = damage.byte;
        try testing.expectEqual(null, decode(&bad));
    }

    card.setName(&@as([NAME_BYTES]u8, @splat('a')));
    encode(&card, &wire);
    try testing.expectEqual(@as(usize, NAME_BYTES), decode(&wire).?.text().len);
}
