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
//! Layout, little-endian, and nothing at all without events:
//!
//!   first  : u32            (number of the first event)
//!   events : a hit, 10 B    (head, attacker u8, victim u8, kind and kill u8,
//!                            where it came from 3 x i16 in 1/64 m)
//!            a throw, 16 B  (head, thrower u8, low half of its tick u16,
//!                            position 3 x i16 in 1/64 m,
//!                            velocity 3 x i16 in 1/1024 m/s)
//!
//! The head is a byte: the type of event in the top three bits, and in the
//! others how many bytes follow. So a client can count an event of a type it
//! has not heard of, and go on to the next.

const std = @import("std");
const assert = std.debug.assert;

const combat_log = @import("../sim/combat_log.zig");
const grenade = @import("../sim/systems/grenade.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const snapshot = @import("../core/snapshot.zig");
const snapshot_delta = @import("snapshot_delta.zig");
const vitals = @import("../sim/health.zig");

const HIT_BYTES: u32 = 10;
const THROW_BYTES: u32 = 16;
/// What a full server's largest snapshot and the match board leave room for,
/// within a hit or two.
const EVENTS_BYTES_MAX: u32 = 2 * THROW_BYTES + 5 * HIT_BYTES;
/// Events that a client takes from one packet. A newer server may have smaller
/// ones than we do.
const EVENTS_READ_MAX: u32 = 32;
const FIRST_BYTES: u32 = 4;
pub const MAX_FEED_BYTES: u32 = FIRST_BYTES + EVENTS_BYTES_MAX;

/// The top bits of the head, never used for anything else.
const Type = enum(u3) { hit = 0, throw = 1 };
const Head = packed struct(u8) { bytes: u5, type: u3 };

const KIND_MASK: u8 = 7;
const KILLED_BIT: u8 = 1 << 3;
const KINDS: u8 = std.enums.values(combat_log.Kind).len;
/// Finer than anyone can tell from an arc on the screen, and reaches 512 m.
const STEPS_PER_M: f32 = 64;

comptime {
    assert(HIT_BYTES == 1 + 3 + 3 * @sizeOf(i16));
    assert(THROW_BYTES == 1 + 1 + @sizeOf(u16) + 6 * @sizeOf(i16));
    assert(THROW_BYTES > HIT_BYTES);
    assert(KINDS <= KIND_MASK + 1);
    assert(THROW_BYTES - 1 <= std.math.maxInt(u5));
    assert(EVENTS_BYTES_MAX < EVENTS_READ_MAX * HIT_BYTES);
    assert(snapshot_delta.MAX_DELTA_BYTES + MAX_FEED_BYTES <= limits.MAX_PACKET_PAYLOAD_BYTES);
}

/// `unknown` is one of a type that only a newer server has.
pub const Event = union(enum) { hit: combat_log.Hit, throw: grenade.Throw, unknown };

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

    /// Write the oldest events for the snapshot of `tick`. Returns the size, 0
    /// if there are none.
    pub fn write(self: *HitFeed, tick: u32, out: []u8) u32 {
        assert(tick > 0);
        assert(out.len >= MAX_FEED_BYTES);
        if (self.first == self.next) return 0;
        std.mem.writeInt(u32, out[0..FIRST_BYTES], self.first, .little);
        var length = FIRST_BYTES;
        // What fits now still fits once older ones are confirmed, so an event
        // that was sent is in every later snapshot, as `sent_tick` needs.
        for (self.first..self.next) |number| {
            const entry = &self.pending[number % limits.HITS_PENDING_MAX];
            const size = eventBytes(entry.wire[0]);
            if (length + size > MAX_FEED_BYTES) break;
            if (entry.sent_tick == 0) entry.sent_tick = tick;
            @memcpy(out[length..][0..size], entry.wire[0..size]);
            length += size;
        }
        assert(length > FIRST_BYTES);
        assert(length <= MAX_FEED_BYTES);
        return length;
    }
};

pub const ReadError = error{ FeedTruncated, BadEvent };

/// A feed as received. Every event in it has been checked.
pub const Received = struct {
    events: [EVENTS_READ_MAX]Event,
    count: u32,
    /// Number of `events[0]`.
    first: u32,
};

/// `snapshot_tick` is the tick of the snapshot that carries the feed.
pub fn read(feed: []const u8, snapshot_tick: u32, out: *Received) ReadError!void {
    out.count = 0;
    out.first = 0;
    if (feed.len == 0) return;
    if (feed.len <= FIRST_BYTES) return ReadError.FeedTruncated;
    out.first = std.mem.readInt(u32, feed[0..FIRST_BYTES], .little);
    // No server counts this far, and the client adds to it.
    if (out.first > std.math.maxInt(u32) - EVENTS_READ_MAX) return ReadError.BadEvent;
    var rest = feed[FIRST_BYTES..];
    while (rest.len > 0) {
        const size = eventBytes(rest[0]);
        if (size > rest.len) return ReadError.FeedTruncated;
        if (out.count == EVENTS_READ_MAX) return ReadError.BadEvent;
        out.events[out.count] = try unpack(rest[0..size], snapshot_tick);
        out.count += 1;
        rest = rest[size..];
    }
    assert(out.count > 0);
}

/// With the head itself.
fn eventBytes(head: u8) u32 {
    return 1 + @as(u32, @as(Head, @bitCast(head)).bytes);
}

fn headOf(what: Type, bytes: u32) u8 {
    assert(bytes > 1);
    return @bitCast(Head{ .bytes = @intCast(bytes - 1), .type = @backingInt(what) });
}

fn pack(event: *const Event) [THROW_BYTES]u8 {
    var wire: [THROW_BYTES]u8 = @splat(0);
    switch (event.*) {
        .hit => |*hit| {
            assert(hit.attacker < vitals.HEALTH_TABLE_SIZE);
            assert(hit.victim < vitals.HEALTH_TABLE_SIZE);
            wire[0] = headOf(.hit, HIT_BYTES);
            wire[1] = hit.attacker;
            wire[2] = hit.victim;
            wire[3] = @backingInt(hit.kind) | if (hit.killed) KILLED_BIT else 0;
            writeSteps(wire[4..10], snapshot.toSteps(hit.from, STEPS_PER_M));
        },
        .throw => |*throw| {
            assert(throw.owner < vitals.HEALTH_TABLE_SIZE);
            wire[0] = headOf(.throw, THROW_BYTES);
            wire[1] = throw.owner;
            std.mem.writeInt(u16, wire[2..4], @truncate(throw.tick), .little);
            writeSteps(wire[4..10], snapshot.toSteps(throw.position, grenade.POSITION_STEPS));
            writeSteps(wire[10..16], snapshot.toSteps(throw.velocity, grenade.VELOCITY_STEPS));
        },
        // Only a client meets one.
        .unknown => unreachable,
    }
    return wire;
}

/// The packet decides every byte, so nothing here is asserted. More may stand
/// behind what we know of an event.
fn unpack(wire: []const u8, snapshot_tick: u32) ReadError!Event {
    const head: Head = @bitCast(wire[0]);
    const what = std.enums.fromInt(Type, head.type) orelse return .unknown;
    if (wire.len < @as(u32, if (what == .hit) HIT_BYTES else THROW_BYTES)) return ReadError.BadEvent;
    const slot = wire[1];
    if (slot >= vitals.HEALTH_TABLE_SIZE) return ReadError.BadEvent;
    if (what == .throw) {
        // Thrown at most 65,535 ticks before the snapshot, over 8 minutes.
        const age = @as(u16, @truncate(snapshot_tick)) -% std.mem.readInt(u16, wire[2..4], .little);
        return .{ .throw = .{
            .position = snapshot.fromSteps(readSteps(wire[4..10]), grenade.POSITION_STEPS),
            .velocity = snapshot.fromSteps(readSteps(wire[10..16]), grenade.VELOCITY_STEPS),
            .owner = slot,
            .tick = snapshot_tick -| age,
        } };
    }
    const victim = wire[2];
    if (victim >= vitals.HEALTH_TABLE_SIZE) return ReadError.BadEvent;
    // A newer server may know more ways to be hurt. Any will do to show it.
    const other: combat_log.Kind = if (slot == victim) .grenade else .body;
    const kind = std.enums.fromInt(combat_log.Kind, wire[3] & KIND_MASK) orelse other;
    // Only a grenade hurts whoever used it, and only a fall has nobody else
    // to blame.
    if (slot == victim and kind != .grenade and kind != .fall) return ReadError.BadEvent;
    return .{ .hit = .{
        .from = snapshot.fromSteps(readSteps(wire[4..10]), STEPS_PER_M),
        .attacker = slot,
        .victim = victim,
        .kind = kind,
        .killed = wire[3] & KILLED_BIT != 0,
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

test "hit feed: a full packet arrives as it was sent, and nothing is nothing" {
    var feed: HitFeed = undefined;
    feed.init();
    var buffer: [MAX_FEED_BYTES]u8 = undefined;
    var received: Received = undefined;

    try testing.expectEqual(0, feed.write(5, &buffer));
    try read("", 5, &received);
    try testing.expectEqual(0, received.count);

    // Two throws and five hits fill it. The low half of the tick wraps
    // between the first throw and the snapshot.
    const now: u32 = 3 * 65536 + 10;
    const sent = [_]Event{
        sampleHit(0), sampleThrow(1, now - 40), sampleHit(2), sampleThrow(32, now),
        sampleHit(4), sampleHit(5),             sampleHit(6), sampleHit(7),
    };
    for (&sent) |*event| feed.push(event);
    try testing.expectEqual(MAX_FEED_BYTES, feed.write(now, &buffer));
    try read(&buffer, now, &received);
    try testing.expectEqual(0, received.first);
    try testing.expectEqual(7, received.count);
    for (sent[0..7], received.events[0..7]) |expected, event| try testing.expectEqualDeep(expected, event);
}

test "hit feed: what a newer server adds to events costs a client nothing else" {
    // A type nobody knows yet, then a hit that has grown by two bytes and was
    // dealt in a new way, then one as we know it.
    var wire: [4 + 3 + 12 + 10]u8 = undefined;
    std.mem.writeInt(u32, wire[0..4], 40, .little);
    wire[4..7].* = .{ @bitCast(Head{ .bytes = 2, .type = 7 }), 0xAA, 0xBB };
    wire[7..17].* = pack(&sampleHit(1))[0..10].*;
    wire[7] = headOf(.hit, 12);
    wire[10] |= KIND_MASK;
    wire[17..19].* = .{ 0xCC, 0xDD };
    wire[19..29].* = pack(&sampleHit(2))[0..10].*;
    var received: Received = undefined;
    try read(&wire, 9, &received);
    try testing.expectEqual(40, received.first);
    try testing.expectEqual(3, received.count);
    try testing.expectEqual(.unknown, received.events[0]);
    var grown = sampleHit(1);
    grown.hit.kind = .body;
    try testing.expectEqualDeep(grown, received.events[1]);
    try testing.expectEqualDeep(sampleHit(2), received.events[2]);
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
    try testing.expectEqual(0, feed.write(13, &buffer));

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
                .unknown => {},
            };
        }
    }
    try testing.expect(refused > 256);
    try testing.expect(log.total > 256);
    try testing.expect(throws.total > 256);
    for (1..5) |cut| try testing.expectError(ReadError.FeedTruncated, read(clean[0..cut], 1, &received));
    try testing.expectError(ReadError.FeedTruncated, read(clean[0 .. length - 1], 1, &received));
}
