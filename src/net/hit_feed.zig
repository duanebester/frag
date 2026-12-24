//! The hits a server tells each client about.
//!
//! Only the server knows who was hit. A client hears of the hits it dealt,
//! the hits it took and every kill, which is what its hit mark, its damage
//! arcs and its kill feed show.
//!
//! A snapshot may get lost, and a hit happens once. So each peer has a
//! queue, and its oldest hits ride at the end of every snapshot until the
//! peer has confirmed one that carried them. Hits are numbered, so a client
//! that receives one several times counts it once.
//!
//! Layout, behind the snapshot delta, little-endian:
//!
//!   hits   : count x 9 B  (attacker u8, victim u8, kind and kill u8,
//!                          where it came from 3 x i16 in 1/64 m)
//!   first  : u32          (number of the first hit; absent without hits)
//!   count  : u8
//!
//! The count comes last so that a reader can cut the feed off without
//! knowing where the delta ends. Without hits the feed is a single byte.

const std = @import("std");
const assert = std.debug.assert;

const combat_log = @import("../sim/combat_log.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const snapshot_delta = @import("snapshot_delta.zig");
const vitals = @import("../sim/health.zig");

const HIT_BYTES: u32 = 9;
/// What a full server's largest snapshot leaves room for.
const HITS_PER_PACKET: u32 = 8;
const FIRST_BYTES: u32 = 4;
pub const MAX_FEED_BYTES: u32 = HITS_PER_PACKET * HIT_BYTES + FIRST_BYTES + 1;

const KIND_MASK: u8 = 3;
const KILLED_BIT: u8 = 1 << 2;
/// Finer than anyone can tell from an arc on the screen, and reaches 512 m.
const STEPS_PER_M: f32 = 64;

comptime {
    assert(@sizeOf([HIT_BYTES]u8) == 3 + 3 * @sizeOf(i16));
    assert(std.enums.values(combat_log.Kind).len == KIND_MASK + 1);
    assert(vitals.HEALTH_TABLE_SIZE <= std.math.maxInt(u8));
    assert(snapshot_delta.MAX_DELTA_BYTES + MAX_FEED_BYTES <= limits.MAX_PACKET_PAYLOAD_BYTES);
}

const Pending = struct {
    wire: [HIT_BYTES]u8,
    /// Snapshot tick that first carried it, 0 before that. Every later
    /// snapshot carries it too, so confirming any of them will do.
    sent_tick: u32,
};

/// One peer's queue on the server.
pub const HitFeed = struct {
    /// Hit number `n` is at `n % HITS_PENDING_MAX`.
    pending: [limits.HITS_PENDING_MAX]Pending,
    /// Number of the oldest hit still pending, and of the next one.
    first: u32,
    next: u32,
    /// Given up because the peer confirmed nothing for too long.
    dropped_total: u32,

    pub fn init(self: *HitFeed) void {
        self.first = 0;
        self.next = 0;
        self.dropped_total = 0;
        assert(self.first == self.next);
    }

    pub fn push(self: *HitFeed, hit: *const combat_log.Hit) void {
        assert(self.next - self.first <= limits.HITS_PENDING_MAX);
        // A peer that hears nothing cannot make the server wait. The newest
        // hits matter most to it when it is back.
        if (self.next - self.first == limits.HITS_PENDING_MAX) {
            self.first += 1;
            self.dropped_total += 1;
        }
        self.pending[self.next % limits.HITS_PENDING_MAX] = .{ .wire = pack(hit), .sent_tick = 0 };
        self.next += 1;
        assert(self.first < self.next);
    }

    /// The peer has the snapshot of `tick`, and so every hit in it.
    pub fn confirm(self: *HitFeed, tick: u32) void {
        assert(tick > 0);
        assert(self.first <= self.next);
        while (self.first < self.next) : (self.first += 1) {
            const sent_tick = self.pending[self.first % limits.HITS_PENDING_MAX].sent_tick;
            if (sent_tick == 0 or sent_tick > tick) return;
        }
    }

    /// Append the oldest hits to the snapshot of `tick`. Returns the size.
    pub fn write(self: *HitFeed, tick: u32, out: []u8) u32 {
        assert(tick > 0);
        assert(out.len >= MAX_FEED_BYTES);
        const count = @min(self.next - self.first, HITS_PER_PACKET);
        var length: u32 = 0;
        for (0..count) |offset| {
            const entry = &self.pending[(self.first + offset) % limits.HITS_PENDING_MAX];
            if (entry.sent_tick == 0) entry.sent_tick = tick;
            out[length..][0..HIT_BYTES].* = entry.wire;
            length += HIT_BYTES;
        }
        if (count > 0) {
            std.mem.writeInt(u32, out[length..][0..FIRST_BYTES], self.first, .little);
            length += FIRST_BYTES;
        }
        out[length] = @intCast(count);
        length += 1;
        assert(length <= MAX_FEED_BYTES);
        return length;
    }
};

pub const ReadError = error{ FeedTruncated, BadHit };

/// A feed as received. Every hit in it has been checked.
pub const Received = struct {
    hits: [HITS_PER_PACKET]combat_log.Hit,
    count: u32,
    /// Number of `hits[0]`.
    first: u32,
    /// What stood in front of the feed: the snapshot delta.
    rest: []const u8,
};

pub fn read(payload: []const u8, out: *Received) ReadError!void {
    if (payload.len == 0) return ReadError.FeedTruncated;
    out.count = payload[payload.len - 1];
    out.first = 0;
    if (out.count > HITS_PER_PACKET) return ReadError.BadHit;
    const length = 1 + if (out.count > 0) out.count * HIT_BYTES + FIRST_BYTES else 0;
    if (payload.len < length) return ReadError.FeedTruncated;
    out.rest = payload[0 .. payload.len - length];
    if (out.count == 0) return;
    const feed = payload[payload.len - length ..];
    for (out.hits[0..out.count], 0..) |*hit, index| hit.* = try unpack(feed[index * HIT_BYTES ..][0..HIT_BYTES]);
    out.first = std.mem.readInt(u32, feed[out.count * HIT_BYTES ..][0..FIRST_BYTES], .little);
    // No server counts this far, and the client adds to it.
    if (out.first > std.math.maxInt(u32) - HITS_PER_PACKET) return ReadError.BadHit;
    assert(out.rest.len + length == payload.len);
}

fn pack(hit: *const combat_log.Hit) [HIT_BYTES]u8 {
    assert(hit.attacker < vitals.HEALTH_TABLE_SIZE);
    assert(hit.victim < vitals.HEALTH_TABLE_SIZE);
    assert(hit.from.isFinite());
    var wire: [HIT_BYTES]u8 = undefined;
    wire[0] = hit.attacker;
    wire[1] = hit.victim;
    wire[2] = @backingInt(hit.kind) | if (hit.killed) KILLED_BIT else 0;
    for ([_]f32{ hit.from.x(), hit.from.y(), hit.from.z() }, 0..) |metres, axis| {
        const steps = std.math.clamp(@round(metres * STEPS_PER_M), std.math.minInt(i16), std.math.maxInt(i16));
        std.mem.writeInt(i16, wire[3 + axis * 2 ..][0..2], @intFromFloat(steps), .little);
    }
    return wire;
}

/// The packet decides every byte, so nothing here is asserted.
fn unpack(wire: *const [HIT_BYTES]u8) ReadError!combat_log.Hit {
    if (wire[0] >= vitals.HEALTH_TABLE_SIZE) return ReadError.BadHit;
    if (wire[1] >= vitals.HEALTH_TABLE_SIZE) return ReadError.BadHit;
    if (wire[2] & ~(KIND_MASK | KILLED_BIT) != 0) return ReadError.BadHit;
    const kind: combat_log.Kind = @fromBackingInt(wire[2] & KIND_MASK);
    // Only a grenade hurts whoever used it.
    if (wire[0] == wire[1] and kind != .grenade) return ReadError.BadHit;
    var metres: [3]f32 = undefined;
    for (&metres, 0..) |*value, axis| {
        value.* = @as(f32, @floatFromInt(std.mem.readInt(i16, wire[3 + axis * 2 ..][0..2], .little))) / STEPS_PER_M;
    }
    return .{
        .from = math.Vec3.init(metres[0], metres[1], metres[2]),
        .attacker = wire[0],
        .victim = wire[1],
        .kind = kind,
        .killed = wire[2] & KILLED_BIT != 0,
    };
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

fn sample(number: u32) combat_log.Hit {
    return .{
        .from = math.Vec3.init(@floatFromInt(number), -20.5, 3.25),
        .attacker = @intCast(number % 32),
        .victim = vitals.HOST_INDEX,
        .kind = @fromBackingInt(@intCast(number % 4)),
        .killed = number % 3 == 0,
    };
}

test "hit feed: a full packet arrives as it was sent, in front of nothing else" {
    var feed: HitFeed = undefined;
    feed.init();
    var buffer: [3 + MAX_FEED_BYTES]u8 = undefined;
    @memcpy(buffer[0..3], "abc");
    var received: Received = undefined;

    try testing.expectEqual(1, feed.write(5, buffer[3..]));
    try read(buffer[0..4], &received);
    try testing.expectEqual(0, received.count);
    try testing.expectEqualStrings("abc", received.rest);

    for (0..HITS_PER_PACKET + 2) |number| feed.push(&sample(@intCast(number)));
    try testing.expectEqual(MAX_FEED_BYTES, feed.write(6, buffer[3..]));
    try read(&buffer, &received);
    try testing.expectEqualStrings("abc", received.rest);
    try testing.expectEqual(0, received.first);
    try testing.expectEqual(HITS_PER_PACKET, received.count);
    for (received.hits, 0..) |hit, number| try testing.expectEqualDeep(sample(@intCast(number)), hit);
}

test "hit feed: a hit is repeated until a snapshot that carried it is confirmed" {
    var feed: HitFeed = undefined;
    feed.init();
    var buffer: [MAX_FEED_BYTES]u8 = undefined;
    var received: Received = undefined;

    feed.push(&sample(1));
    _ = feed.write(10, &buffer);
    feed.push(&sample(2));
    // Snapshot 9 left before the first hit, and 10 carried only that one.
    feed.confirm(9);
    try read(buffer[0..feed.write(11, &buffer)], &received);
    try testing.expectEqual(2, received.count);
    feed.confirm(10);
    try read(buffer[0..feed.write(12, &buffer)], &received);
    try testing.expectEqual(1, received.count);
    try testing.expectEqual(1, received.first);
    try testing.expectEqualDeep(sample(2), received.hits[0]);
    feed.confirm(11);
    try testing.expectEqual(1, feed.write(13, &buffer));

    // Nobody listens: the oldest go, and the numbers show the gap.
    for (0..limits.HITS_PENDING_MAX + 5) |number| feed.push(&sample(@intCast(number)));
    try testing.expectEqual(5, feed.dropped_total);
    try read(buffer[0..feed.write(14, &buffer)], &received);
    try testing.expectEqual(2 + 5, received.first);
    try testing.expectEqualDeep(sample(5), received.hits[0]);
}

test "hit feed: damaged bytes are refused, or read as a hit that can be shown" {
    var feed: HitFeed = undefined;
    feed.init();
    for (0..3) |number| feed.push(&sample(@intCast(number)));
    var clean: [MAX_FEED_BYTES]u8 = undefined;
    const length = feed.write(1, &clean);
    const log = try testing.allocator.create(combat_log.CombatLog);
    defer testing.allocator.destroy(log);
    log.initInPlace();
    var refused: u32 = 0;
    var received: Received = undefined;
    for (0..length) |index| {
        for (0..256) |value| {
            var damaged = clean;
            damaged[index] = @intCast(value);
            read(damaged[0..length], &received) catch {
                refused += 1;
                continue;
            };
            // The log asserts what the HUD relies on.
            for (received.hits[0..received.count]) |hit| log.push(hit);
        }
    }
    try testing.expect(refused > 256);
    try testing.expect(log.total > 256);
    try testing.expectError(ReadError.FeedTruncated, read("", &received));
    try testing.expectError(ReadError.FeedTruncated, read(clean[length - 6 .. length], &received));
}
