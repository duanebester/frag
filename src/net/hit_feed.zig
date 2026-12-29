//! The hits and throws a server tells each client about.
//!
//! Only the server knows who was hit. A client hears of the hits it dealt,
//! the hits it took and every kill, which is what its hit mark, its damage
//! arcs and its kill feed show. It also hears of everybody else's grenades
//! as they are thrown, and flies them itself (`grenade.showThrow`).
//!
//! A snapshot may get lost, and these events happen once. So each peer has a
//! queue, and its oldest events ride at the end of every snapshot until the
//! peer has confirmed one that carried them. Events are numbered, so a client
//! that receives one several times counts it once.
//!
//! Layout, behind the snapshot delta, the match board and the news, little-endian:
//!
//!   events : a hit, 9 B    (attacker u8, victim u8, kind and kill u8,
//!                           where it came from 3 x i16 in 1/64 m)
//!            a throw, 15 B (thrower u8 with the top bit set, low half of
//!                           its tick u16, position 3 x i16 in 1/64 m,
//!                           velocity 3 x i16 in 1/1024 m/s)
//!   first  : u32           (number of the first event; absent without any)
//!   length : u8            (bytes of events)
//!
//! The length comes last so that a reader can cut the feed off without
//! knowing where the delta ends. Without events the feed is a single byte.

const std = @import("std");
const assert = std.debug.assert;

const combat_log = @import("../sim/combat_log.zig");
const grenade = @import("../sim/systems/grenade.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const snapshot = @import("../core/snapshot.zig");
const snapshot_delta = @import("snapshot_delta.zig");
const vitals = @import("../sim/health.zig");

const HIT_BYTES: u32 = 9;
const THROW_BYTES: u32 = 15;
/// What a full server's largest snapshot, the match board and the news leave room for,
/// within a hit or two.
const EVENTS_BYTES_MAX: u32 = 5 * THROW_BYTES;
const EVENTS_PER_PACKET: u32 = @divFloor(EVENTS_BYTES_MAX, HIT_BYTES);
const FIRST_BYTES: u32 = 4;
pub const MAX_FEED_BYTES: u32 = EVENTS_BYTES_MAX + FIRST_BYTES + 1;

/// In the first byte, which otherwise is a slot.
const THROW_BIT: u8 = 1 << 7;

const KIND_MASK: u8 = 7;
const KILLED_BIT: u8 = 1 << 3;
const KINDS: u8 = std.enums.values(combat_log.Kind).len;
/// Finer than anyone can tell from an arc on the screen, and reaches 512 m.
const STEPS_PER_M: f32 = 64;

comptime {
    assert(HIT_BYTES == 3 + 3 * @sizeOf(i16));
    assert(THROW_BYTES == 1 + @sizeOf(u16) + 6 * @sizeOf(i16));
    assert(THROW_BYTES > HIT_BYTES);
    assert(KINDS <= KIND_MASK + 1);
    assert(vitals.HEALTH_TABLE_SIZE <= THROW_BIT);
    assert(snapshot_delta.MAX_DELTA_BYTES + MAX_FEED_BYTES <= limits.MAX_PACKET_PAYLOAD_BYTES);
}

pub const Event = union(enum) { hit: combat_log.Hit, throw: grenade.Throw };

const Pending = struct {
    /// Only the first `eventBytes` count.
    wire: [THROW_BYTES]u8,
    /// Snapshot tick that first carried it, 0 before that. Every later
    /// snapshot carries it too, so confirming any of them will do.
    sent_tick: u32,
};

/// One peer's queue on the server.
pub const HitFeed = struct {
    /// Event number `n` is at `n % HITS_PENDING_MAX`.
    pending: [limits.HITS_PENDING_MAX]Pending,
    /// Number of the oldest event still pending, and of the next one.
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

    pub fn push(self: *HitFeed, event: *const Event) void {
        assert(self.next - self.first <= limits.HITS_PENDING_MAX);
        // A peer that hears nothing cannot make the server wait. The newest
        // hits matter most to it when it is back.
        if (self.next - self.first == limits.HITS_PENDING_MAX) {
            self.first += 1;
            self.dropped_total += 1;
        }
        self.pending[self.next % limits.HITS_PENDING_MAX] = .{ .wire = pack(event), .sent_tick = 0 };
        self.next += 1;
        assert(self.first < self.next);
    }

    /// The peer has the snapshot of `tick`, and so every event in it.
    pub fn confirm(self: *HitFeed, tick: u32) void {
        assert(tick > 0);
        assert(self.first <= self.next);
        while (self.first < self.next) : (self.first += 1) {
            const sent_tick = self.pending[self.first % limits.HITS_PENDING_MAX].sent_tick;
            if (sent_tick == 0 or sent_tick > tick) return;
        }
    }

    /// Append the oldest events to the snapshot of `tick`. Returns the size.
    pub fn write(self: *HitFeed, tick: u32, out: []u8) u32 {
        assert(tick > 0);
        assert(out.len >= MAX_FEED_BYTES);
        var events_bytes: u32 = 0;
        // What fits now still fits once older ones are confirmed, so an event
        // that was sent is in every later snapshot, as `sent_tick` needs.
        for (self.first..self.next) |number| {
            const entry = &self.pending[number % limits.HITS_PENDING_MAX];
            const size = eventBytes(entry.wire[0]);
            if (events_bytes + size > EVENTS_BYTES_MAX) break;
            if (entry.sent_tick == 0) entry.sent_tick = tick;
            @memcpy(out[events_bytes..][0..size], entry.wire[0..size]);
            events_bytes += size;
        }
        var length = events_bytes;
        if (events_bytes > 0) {
            std.mem.writeInt(u32, out[length..][0..FIRST_BYTES], self.first, .little);
            length += FIRST_BYTES;
        }
        out[length] = @intCast(events_bytes);
        length += 1;
        assert(length <= MAX_FEED_BYTES);
        return length;
    }
};

pub const ReadError = error{ FeedTruncated, BadEvent };

/// A feed as received. Every event in it has been checked.
pub const Received = struct {
    events: [EVENTS_PER_PACKET]Event,
    count: u32,
    /// Number of `events[0]`.
    first: u32,
    /// What stood in front of the feed: the snapshot delta, the board and the
    /// news.
    rest: []const u8,
};

/// `snapshot_tick` is the tick of the snapshot that carries the feed.
pub fn read(payload: []const u8, snapshot_tick: u32, out: *Received) ReadError!void {
    if (payload.len == 0) return ReadError.FeedTruncated;
    const events_bytes: u32 = payload[payload.len - 1];
    out.count = 0;
    out.first = 0;
    if (events_bytes > EVENTS_BYTES_MAX) return ReadError.BadEvent;
    const length = 1 + if (events_bytes > 0) events_bytes + FIRST_BYTES else 0;
    if (payload.len < length) return ReadError.FeedTruncated;
    out.rest = payload[0 .. payload.len - length];
    if (events_bytes == 0) return;
    const events = payload[out.rest.len..][0..events_bytes];
    var at: u32 = 0;
    while (at < events_bytes) {
        const size = eventBytes(events[at]);
        if (at + size > events_bytes) return ReadError.BadEvent;
        out.events[out.count] = try unpack(events[at..][0..size], snapshot_tick);
        out.count += 1;
        at += size;
    }
    out.first = std.mem.readInt(u32, payload[out.rest.len + events_bytes ..][0..FIRST_BYTES], .little);
    // No server counts this far, and the client adds to it.
    if (out.first > std.math.maxInt(u32) - EVENTS_PER_PACKET) return ReadError.BadEvent;
    assert(out.count <= EVENTS_PER_PACKET);
    assert(out.rest.len + length == payload.len);
}

fn eventBytes(first_byte: u8) u32 {
    return if (first_byte & THROW_BIT != 0) THROW_BYTES else HIT_BYTES;
}

fn pack(event: *const Event) [THROW_BYTES]u8 {
    var wire: [THROW_BYTES]u8 = @splat(0);
    switch (event.*) {
        .hit => |*hit| {
            assert(hit.attacker < vitals.HEALTH_TABLE_SIZE);
            assert(hit.victim < vitals.HEALTH_TABLE_SIZE);
            wire[0] = hit.attacker;
            wire[1] = hit.victim;
            wire[2] = @backingInt(hit.kind) | if (hit.killed) KILLED_BIT else 0;
            writeSteps(wire[3..9], snapshot.toSteps(hit.from, STEPS_PER_M));
        },
        .throw => |*throw| {
            assert(throw.owner < vitals.HEALTH_TABLE_SIZE);
            wire[0] = throw.owner | THROW_BIT;
            std.mem.writeInt(u16, wire[1..3], @truncate(throw.tick), .little);
            writeSteps(wire[3..9], snapshot.toSteps(throw.position, grenade.POSITION_STEPS));
            writeSteps(wire[9..15], snapshot.toSteps(throw.velocity, grenade.VELOCITY_STEPS));
        },
    }
    return wire;
}

/// The packet decides every byte, so nothing here is asserted.
fn unpack(wire: []const u8, snapshot_tick: u32) ReadError!Event {
    const slot = wire[0] & ~THROW_BIT;
    if (slot >= vitals.HEALTH_TABLE_SIZE) return ReadError.BadEvent;
    if (wire[0] & THROW_BIT != 0) {
        // Thrown at most 65,535 ticks before the snapshot, over 8 minutes.
        const age = @as(u16, @truncate(snapshot_tick)) -% std.mem.readInt(u16, wire[1..3], .little);
        return .{ .throw = .{
            .position = snapshot.fromSteps(readSteps(wire[3..9]), grenade.POSITION_STEPS),
            .velocity = snapshot.fromSteps(readSteps(wire[9..15]), grenade.VELOCITY_STEPS),
            .owner = slot,
            .tick = snapshot_tick -| age,
        } };
    }
    if (wire[1] >= vitals.HEALTH_TABLE_SIZE) return ReadError.BadEvent;
    if (wire[2] & ~(KIND_MASK | KILLED_BIT) != 0) return ReadError.BadEvent;
    if (wire[2] & KIND_MASK >= KINDS) return ReadError.BadEvent;
    const kind: combat_log.Kind = @fromBackingInt(wire[2] & KIND_MASK);
    // Only a grenade hurts whoever used it, and only a fall has nobody else
    // to blame.
    if (slot == wire[1] and kind != .grenade and kind != .fall) return ReadError.BadEvent;
    return .{ .hit = .{
        .from = snapshot.fromSteps(readSteps(wire[3..9]), STEPS_PER_M),
        .attacker = slot,
        .victim = wire[1],
        .kind = kind,
        .killed = wire[2] & KILLED_BIT != 0,
    } };
}

fn writeSteps(out: *[6]u8, steps: [3]i16) void {
    for (steps, 0..) |step, axis| std.mem.writeInt(i16, out[axis * 2 ..][0..2], step, .little);
}

fn readSteps(wire: *const [6]u8) [3]i16 {
    var steps: [3]i16 = undefined;
    for (&steps, 0..) |*step, axis| step.* = std.mem.readInt(i16, wire[axis * 2 ..][0..2], .little);
    return steps;
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

fn sampleHit(number: u32) Event {
    return .{ .hit = .{
        .from = math.Vec3.init(@floatFromInt(number), -20.5, 3.25),
        .attacker = @intCast(number % 32),
        .victim = vitals.HOST_INDEX,
        .kind = @fromBackingInt(@intCast(number % KINDS)),
        .killed = number % 3 == 0,
    } };
}

fn sampleThrow(number: u32, tick: u32) Event {
    return .{ .throw = .{
        .position = math.Vec3.init(@floatFromInt(number), -7.25, 1.015625),
        .velocity = math.Vec3.init(-17.0009765625, 3.5, -@as(f32, @floatFromInt(number)) / 4),
        .owner = @intCast(number % vitals.HEALTH_TABLE_SIZE),
        .tick = tick,
    } };
}

test "hit feed: a full packet arrives as it was sent, in front of nothing else" {
    var feed: HitFeed = undefined;
    feed.init();
    var buffer: [3 + MAX_FEED_BYTES]u8 = undefined;
    @memcpy(buffer[0..3], "abc");
    var received: Received = undefined;

    try testing.expectEqual(1, feed.write(5, buffer[3..]));
    try read(buffer[0..4], 5, &received);
    try testing.expectEqual(0, received.count);
    try testing.expectEqualStrings("abc", received.rest);

    // Two throws and five hits fill it. The low half of the tick wraps
    // between the first throw and the snapshot.
    const now: u32 = 3 * 65536 + 10;
    const sent = [_]Event{
        sampleHit(0), sampleThrow(1, now - 40), sampleHit(2), sampleThrow(32, now),
        sampleHit(4), sampleHit(5),             sampleHit(6), sampleHit(7),
    };
    for (&sent) |*event| feed.push(event);
    try testing.expectEqual(MAX_FEED_BYTES, feed.write(now, buffer[3..]));
    try read(&buffer, now, &received);
    try testing.expectEqualStrings("abc", received.rest);
    try testing.expectEqual(0, received.first);
    try testing.expectEqual(7, received.count);
    for (sent[0..7], received.events[0..7]) |expected, event| try testing.expectEqualDeep(expected, event);
}

test "hit feed: an event is repeated until a snapshot that carried it is confirmed" {
    var feed: HitFeed = undefined;
    feed.init();
    var buffer: [MAX_FEED_BYTES]u8 = undefined;
    var received: Received = undefined;

    feed.push(&sampleHit(1));
    _ = feed.write(10, &buffer);
    feed.push(&sampleThrow(2, 11));
    // Snapshot 9 left before the first event, and 10 carried only that one.
    feed.confirm(9);
    try read(buffer[0..feed.write(11, &buffer)], 11, &received);
    try testing.expectEqual(2, received.count);
    feed.confirm(10);
    try read(buffer[0..feed.write(12, &buffer)], 12, &received);
    try testing.expectEqual(1, received.count);
    try testing.expectEqual(1, received.first);
    try testing.expectEqualDeep(sampleThrow(2, 11), received.events[0]);
    feed.confirm(11);
    try testing.expectEqual(1, feed.write(13, &buffer));

    // Nobody listens: the oldest go, and the numbers show the gap.
    for (0..limits.HITS_PENDING_MAX + 5) |number| feed.push(&sampleHit(@intCast(number)));
    try testing.expectEqual(5, feed.dropped_total);
    try read(buffer[0..feed.write(14, &buffer)], 14, &received);
    try testing.expectEqual(2 + 5, received.first);
    try testing.expectEqualDeep(sampleHit(5), received.events[0]);
}

test "hit feed: damaged bytes are refused, or read as an event that can be shown" {
    var feed: HitFeed = undefined;
    feed.init();
    for (0..3) |number| feed.push(&sampleHit(@intCast(number)));
    feed.push(&sampleThrow(3, 1));
    var clean: [MAX_FEED_BYTES]u8 = undefined;
    const length = feed.write(1, &clean);
    const log = try testing.allocator.create(combat_log.CombatLog);
    defer testing.allocator.destroy(log);
    log.initInPlace();
    var throws: grenade.ThrowLog = undefined;
    throws.initInPlace();
    var refused: u32 = 0;
    var received: Received = undefined;
    for (0..length) |index| {
        for (0..256) |value| {
            var damaged = clean;
            damaged[index] = @intCast(value);
            read(damaged[0..length], 1, &received) catch {
                refused += 1;
                continue;
            };
            // The logs assert what their readers rely on.
            for (received.events[0..received.count]) |event| switch (event) {
                .hit => |hit| log.push(hit),
                .throw => |throw| throws.push(throw),
            };
        }
    }
    try testing.expect(refused > 256);
    try testing.expect(log.total > 256);
    try testing.expect(throws.total > 256);
    try testing.expectError(ReadError.FeedTruncated, read("", 1, &received));
    try testing.expectError(ReadError.FeedTruncated, read(clean[length - 6 .. length], 1, &received));
}
