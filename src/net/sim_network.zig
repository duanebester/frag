//! Deterministic simulated network: the UDP stand-in for the VOPR and
//! for net tests that must not flake.
//!
//! Why it exists
//! -------------
//! The sim is already deterministic (`sim/replay.zig`), and the net layer
//! counts ticks rather than reading a clock. The last nondeterministic
//! input is the kernel: real UDP sockets on loopback deliver whenever the
//! scheduler lets them, so a test that drains "16 ticks" sometimes sees a
//! packet and sometimes does not, and a failing run cannot be replayed.
//! This module replaces the socket with an in-memory queue whose every
//! decision (latency, loss, duplication, and so reordering) comes from
//! one seed. Same seed, same calls → same deliveries, byte for byte.
//!
//! Model
//! -----
//! The owner drives time with `advance(now_ns)`. `send` stamps each
//! datagram with `now_ns` plus a seeded latency in
//! `[latency_ns_min, latency_ns_max]`, may drop it, and may enqueue a
//! second copy with its own latency, and may damage the bytes on the way.
//! An endpoint's link can also be cut, in one direction or both, for the
//! outages a real player has. Jitter wider than the send interval
//! reorders packets, as a real path does. `recv` returns the target's
//! earliest due datagram, ordered by (due time, send order) so ties
//! break the same way every run, and `WouldBlock` when none is due,
//! matching a non-blocking socket.
//!
//! Each endpoint's inbox is a list kept sorted on insert, threaded
//! through one fixed pool, so `recv` is O(1) and `send` costs one walk
//! of the target's inbox (tens of entries in practice).
//!
//! Every delivery folds into `trace_hash`. Two runs of the same seed
//! must end with the same hash; the VOPR uses that as its replay check.
//!
//! Allocation: none after init. The pool is inline, so the struct is
//! ~5.8 MiB and the caller heap-allocates it (CLAUDE rule 14).
//! Threading: single-threaded, owned by whoever drives the simulation.

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");
const rng = @import("../core/rng.zig");
const socket = @import("../platform/socket.zig");

/// Fault model for one simulation. Every field is spelled out at each
/// call site (CLAUDE rule 19); `FAULTS_NONE` is the perfect network.
pub const Faults = struct {
    /// One-way latency bounds. Jitter is the spread between them.
    latency_ns_min: u64,
    latency_ns_max: u64,
    /// Drop and duplicate probabilities, as thresholds out of 65536.
    drop_u16: u16,
    duplicate_u16: u16,
    /// Chance that a datagram arrives with bits flipped or its end missing.
    corrupt_u16: u16,
};

/// What gets through between one endpoint and everybody else.
pub const Link = struct { sends: bool, hears: bool };
pub const LINK_UP: Link = .{ .sends = true, .hears = true };

/// Instant delivery, no loss, no duplicates: the behaviour net tests
/// assumed of loopback UDP, minus the scheduler.
pub const FAULTS_NONE: Faults = .{
    .latency_ns_min = 0,
    .latency_ns_max = 0,
    .drop_u16 = 0,
    .duplicate_u16 = 0,
    .corrupt_u16 = 0,
};

/// Simulated addresses live in 10.0.0.0/8 so they can never be confused
/// with a real loopback endpoint in a log.
const HOST_BASE: u32 = 0x0A00_0001;
/// Ephemeral ports start here, as on macOS.
const EPHEMERAL_PORT_BASE: u16 = 49152;
/// End-of-list marker for the pool's index links.
const NONE: u32 = std.math.maxInt(u32);

comptime {
    assert(limits.SIM_NETWORK_MAX_DATAGRAMS < NONE);
    assert(limits.SIM_NETWORK_MAX_ENDPOINTS <= std.math.maxInt(u16) - EPHEMERAL_PORT_BASE);
}

const Datagram = struct {
    /// Next datagram in the same inbox, or in the free list.
    next: u32,
    due_ns: u64,
    /// Global send order; breaks due-time ties deterministically.
    sequence: u64,
    source: socket.Endpoint,
    length: u32,
    bytes: [limits.MAX_PACKET_BYTES]u8,
};

pub const Counters = struct {
    sent_total: u64,
    delivered_total: u64,
    dropped_total: u64,
    duplicated_total: u64,
    corrupted_total: u64,
    /// Queued for an endpoint that closed before reading them.
    abandoned_total: u64,
    /// Sends to an endpoint nobody bound. Lost, as UDP to a closed port.
    unroutable_total: u64,
    /// Sends refused because the pool was full (`WouldBlock`).
    queue_full_total: u64,
};

pub const SimNetwork = struct {
    now_ns: u64,
    faults: Faults,
    random: rng.Rng,
    send_sequence: u64,
    /// Fold of every delivery (time, target, source, bytes).
    trace_hash: u64,
    counters: Counters,

    /// Endpoints ever bound, so that a reused slot gets a new address.
    binds_total: u32,
    endpoint_count: u32,
    /// Port 0 marks a slot whose endpoint closed.
    endpoints: [limits.SIM_NETWORK_MAX_ENDPOINTS]socket.Endpoint,
    links: [limits.SIM_NETWORK_MAX_ENDPOINTS]Link,
    /// Head of each endpoint's inbox, sorted by (due_ns, sequence).
    inbox_heads: [limits.SIM_NETWORK_MAX_ENDPOINTS]u32,

    free_head: u32,
    datagrams: [limits.SIM_NETWORK_MAX_DATAGRAMS]Datagram,
};

/// `noinline` and field-by-field (CLAUDE rule 14): the pool is ~5.8 MiB.
pub noinline fn initInPlace(self: *SimNetwork, seed: u64, faults: Faults) void {
    assert(faults.latency_ns_min <= faults.latency_ns_max);
    assert(faults.latency_ns_max < std.time.ns_per_s); // A sane one-way latency.

    self.now_ns = 0;
    self.faults = faults;
    rng.initInPlace(&self.random, seed);
    self.send_sequence = 0;
    self.trace_hash = seed;
    self.counters = std.mem.zeroes(Counters);

    self.binds_total = 0;
    self.endpoint_count = 0;
    self.links = @splat(LINK_UP);
    self.endpoints = @splat(std.mem.zeroes(socket.Endpoint));
    self.inbox_heads = @splat(NONE);

    // Thread every slot onto the free list. Payload bytes stay undefined:
    // `send` writes `length` bytes and `recv` copies back only those.
    for (&self.datagrams, 0..) |*datagram, index| {
        datagram.next = if (index + 1 < self.datagrams.len) @intCast(index + 1) else NONE;
    }
    self.free_head = 0;
    assert(self.datagrams[self.datagrams.len - 1].next == NONE);
}

/// Bind a new endpoint. `host_port == 0` picks an ephemeral port, as
/// `bind(0)` does. Each call gets its own host address, so a server and
/// its clients never collide, and nobody inherits a closed one's traffic.
pub fn bind(self: *SimNetwork, host_port: u16) socket.Endpoint {
    assert(self.binds_total < std.math.maxInt(u16) - EPHEMERAL_PORT_BASE);
    const index = for (self.endpoints[0..self.endpoint_count], 0..) |closed, index| {
        if (closed.host_port == 0) break @as(u32, @intCast(index));
    } else self.endpoint_count;
    assert(index < limits.SIM_NETWORK_MAX_ENDPOINTS);
    const port: u16 = if (host_port == 0) EPHEMERAL_PORT_BASE + @as(u16, @intCast(self.binds_total)) else host_port;
    const endpoint: socket.Endpoint = .{ .host_addr = HOST_BASE + self.binds_total, .host_port = port, ._pad = 0 };
    self.endpoints[index] = endpoint;
    self.links[index] = LINK_UP;
    self.binds_total += 1;
    self.endpoint_count = @max(self.endpoint_count, index + 1);
    assert(endpointIndex(self, endpoint) == index);
    return endpoint;
}

/// Close an endpoint, as a crash or a quit does. What it already sent
/// still arrives; what was on its way to it is gone.
pub fn unbind(self: *SimNetwork, endpoint: socket.Endpoint) void {
    assert(endpoint.host_port != 0);
    const index = endpointIndex(self, endpoint).?;
    var steps: u32 = 0;
    while (self.inbox_heads[index] != NONE) : (steps += 1) {
        assert(steps < limits.SIM_NETWORK_MAX_DATAGRAMS);
        const slot = self.inbox_heads[index];
        self.inbox_heads[index] = self.datagrams[slot].next;
        self.datagrams[slot].next = self.free_head;
        self.free_head = slot;
    }
    self.counters.abandoned_total += steps;
    self.endpoints[index] = std.mem.zeroes(socket.Endpoint);
    assert(endpointIndex(self, endpoint) == null);
}

/// Give a new endpoint the address of a closed one, as a program has that starts
/// again on the same machine. What others send there reaches it from now on.
pub fn takeOver(self: *SimNetwork, endpoint: socket.Endpoint, closed: socket.Endpoint) void {
    assert(closed.host_port != 0);
    assert(endpointIndex(self, closed) == null);
    const index = endpointIndex(self, endpoint).?;
    assert(self.inbox_heads[index] == NONE);
    self.endpoints[index] = closed;
}

/// Trade an endpoint for a new one on the same machine. A cut link stays
/// cut: a new socket does not mend the line it goes out on.
pub fn rebind(self: *SimNetwork, endpoint: socket.Endpoint) socket.Endpoint {
    assert(endpoint.host_port != 0);
    const link = self.links[endpointIndex(self, endpoint).?];
    unbind(self, endpoint);
    const fresh = bind(self, 0);
    setLink(self, fresh, link);
    assert(fresh.host_port != endpoint.host_port);
    return fresh;
}

/// Cut or restore an endpoint's link. Datagrams already queued arrive.
pub fn setLink(self: *SimNetwork, endpoint: socket.Endpoint, link: Link) void {
    assert(endpoint.host_port != 0);
    self.links[endpointIndex(self, endpoint).?] = link;
}

/// Replace the fault model mid-run, e.g. to heal the network before a
/// convergence check. Datagrams already queued keep their due times.
pub fn setFaults(self: *SimNetwork, faults: Faults) void {
    assert(faults.latency_ns_min <= faults.latency_ns_max);
    assert(faults.latency_ns_max < std.time.ns_per_s);
    self.faults = faults;
}

/// Move simulated time forward. Datagrams due at or before `now_ns`
/// become receivable.
pub fn advance(self: *SimNetwork, now_ns: u64) void {
    assert(now_ns >= self.now_ns);
    self.now_ns = now_ns;
}

/// Queue `bytes` from `source` to `target`, applying the fault model.
pub fn send(
    self: *SimNetwork,
    source: socket.Endpoint,
    target: socket.Endpoint,
    bytes: []const u8,
) socket.SendError!void {
    const source_index = endpointIndex(self, source).?;
    if (bytes.len > limits.MAX_PACKET_BYTES) return error.MessageTooLarge;
    self.counters.sent_total += 1;

    const target_index = endpointIndex(self, target) orelse {
        self.counters.unroutable_total += 1;
        return;
    };
    if (!self.links[source_index].sends or !self.links[target_index].hears) {
        self.counters.dropped_total += 1;
        return;
    }
    if (roll(&self.random, self.faults.drop_u16)) {
        self.counters.dropped_total += 1;
        return;
    }
    var damaged: [limits.MAX_PACKET_BYTES]u8 = undefined;
    var wire = bytes;
    if (bytes.len > 0 and roll(&self.random, self.faults.corrupt_u16)) {
        self.counters.corrupted_total += 1;
        @memcpy(damaged[0..bytes.len], bytes);
        wire = damage(&self.random, damaged[0..bytes.len]);
    }
    try enqueue(self, target_index, source, wire);
    if (roll(&self.random, self.faults.duplicate_u16)) {
        self.counters.duplicated_total += 1;
        try enqueue(self, target_index, source, wire);
    }
}

/// Flip up to eight bits, or cut the end off. Returns what is left.
fn damage(random: *rng.Rng, bytes: []u8) []const u8 {
    assert(bytes.len > 0);
    assert(bytes.len <= limits.MAX_PACKET_BYTES);
    const length: u32 = @intCast(bytes.len);
    if (rng.next_u32_below(random, 4) == 0) return bytes[0..rng.next_u32_below(random, length)];
    for (0..1 + rng.next_u32_below(random, 8)) |_| {
        const bit = rng.next_u32_below(random, length * 8);
        bytes[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
    }
    return bytes;
}

/// Pop the target's earliest due datagram into `buffer`.
pub fn recv(self: *SimNetwork, target: socket.Endpoint, buffer: []u8) socket.RecvError!socket.RecvResult {
    assert(buffer.len >= limits.MAX_PACKET_BYTES);
    const target_index = endpointIndex(self, target) orelse return error.BadFileDescriptor;

    const head = self.inbox_heads[target_index];
    if (head == NONE) return error.WouldBlock;
    const datagram = &self.datagrams[head];
    if (datagram.due_ns > self.now_ns) return error.WouldBlock;

    @memcpy(buffer[0..datagram.length], datagram.bytes[0..datagram.length]);
    const result: socket.RecvResult = .{ .bytes_received = datagram.length, .source = datagram.source };

    self.inbox_heads[target_index] = datagram.next;
    datagram.next = self.free_head;
    self.free_head = head;

    self.counters.delivered_total += 1;
    self.trace_hash = traceFold(self.trace_hash, self.now_ns, target_index, &result, buffer[0..result.bytes_received]);
    assert(result.bytes_received <= limits.MAX_PACKET_BYTES);
    return result;
}

/// Datagrams queued and not yet received, across every inbox.
pub fn inFlightCount(self: *const SimNetwork) u32 {
    const in_flight = self.counters.sent_total - self.counters.dropped_total -
        self.counters.unroutable_total - self.counters.queue_full_total +
        self.counters.duplicated_total - self.counters.delivered_total - self.counters.abandoned_total;
    assert(in_flight <= limits.SIM_NETWORK_MAX_DATAGRAMS);
    return @intCast(in_flight);
}

fn endpointIndex(self: *const SimNetwork, endpoint: socket.Endpoint) ?u32 {
    assert(self.endpoint_count <= limits.SIM_NETWORK_MAX_ENDPOINTS);
    for (self.endpoints[0..self.endpoint_count], 0..) |bound, index| {
        if (bound.host_addr == endpoint.host_addr and bound.host_port == endpoint.host_port) {
            return @intCast(index);
        }
    }
    return null;
}

/// Take a free slot, stamp it, and insert it into the target's inbox in
/// (due_ns, sequence) order.
fn enqueue(self: *SimNetwork, target_index: u32, source: socket.Endpoint, bytes: []const u8) socket.SendError!void {
    assert(target_index < self.endpoint_count);
    const slot = self.free_head;
    if (slot == NONE) {
        self.counters.queue_full_total += 1;
        return error.WouldBlock;
    }
    const datagram = &self.datagrams[slot];
    self.free_head = datagram.next;

    datagram.due_ns = self.now_ns + latencyNs(&self.random, &self.faults);
    datagram.sequence = self.send_sequence;
    self.send_sequence += 1;
    datagram.source = source;
    datagram.length = @intCast(bytes.len);
    @memcpy(datagram.bytes[0..bytes.len], bytes);

    // Walk to the first entry due strictly later. Equal due times keep
    // send order because every earlier send has a smaller sequence.
    var link: *u32 = &self.inbox_heads[target_index];
    var steps: u32 = 0;
    while (link.* != NONE and self.datagrams[link.*].due_ns <= datagram.due_ns) : (steps += 1) {
        assert(steps < limits.SIM_NETWORK_MAX_DATAGRAMS);
        link = &self.datagrams[link.*].next;
    }
    datagram.next = link.*;
    link.* = slot;
}

fn latencyNs(random: *rng.Rng, faults: *const Faults) u64 {
    assert(faults.latency_ns_min <= faults.latency_ns_max);
    const spread = faults.latency_ns_max - faults.latency_ns_min;
    if (spread == 0) return faults.latency_ns_min;
    return faults.latency_ns_min + rng.next_u64(random) % (spread + 1);
}

/// A Bernoulli trial out of 65536. `threshold == 0` never touches the
/// generator, so a fault that is off cannot shift the other rolls.
fn roll(random: *rng.Rng, threshold: u16) bool {
    if (threshold == 0) return false;
    const value: u16 = @truncate(rng.next_u64(random));
    return value < threshold;
}

fn traceFold(
    trace: u64,
    now_ns: u64,
    target_index: u32,
    result: *const socket.RecvResult,
    bytes: []const u8,
) u64 {
    assert(bytes.len == result.bytes_received);
    const header = [_]u64{ now_ns, target_index, result.source.host_addr, result.source.host_port };
    const seed = std.hash.XxHash3.hash(trace, std.mem.asBytes(&header));
    return std.hash.XxHash3.hash(seed, bytes);
}

// =============================================================================
// Tests
// =============================================================================
//
// Each test builds a small network, sends tagged one-byte datagrams, and
// checks the deliveries against what the model promises: the due-time
// order, the fault rates within statistical bounds, and byte-identical
// replays for one seed.

const testing = std.testing;

fn create(seed: u64, faults: Faults) !*SimNetwork {
    const network = try testing.allocator.create(SimNetwork);
    initInPlace(network, seed, faults);
    return network;
}

fn receiveTag(network: *SimNetwork, target: socket.Endpoint) ?u8 {
    var buffer: [limits.MAX_PACKET_BYTES]u8 = undefined;
    const result = recv(network, target, &buffer) catch |err| {
        assert(err == error.WouldBlock);
        return null;
    };
    assert(result.bytes_received <= 1);
    // Damage can cut a one-byte datagram down to nothing.
    return if (result.bytes_received == 0) 0 else buffer[0];
}

test "nothing is receivable before its latency elapses, then it arrives once" {
    const faults: Faults = .{ .latency_ns_min = 10, .latency_ns_max = 10, .drop_u16 = 0, .duplicate_u16 = 0, .corrupt_u16 = 0 };
    const network = try create(1, faults);
    defer testing.allocator.destroy(network);
    const a = bind(network, 0);
    const b = bind(network, 27015);
    try testing.expectEqual(@as(u16, 27015), b.host_port);

    try send(network, a, b, &.{7});
    try testing.expectEqual(@as(?u8, null), receiveTag(network, b));
    advance(network, 9);
    try testing.expectEqual(@as(?u8, null), receiveTag(network, b));
    advance(network, 10);
    try testing.expectEqual(@as(?u8, 7), receiveTag(network, b));
    try testing.expectEqual(@as(?u8, null), receiveTag(network, b));
    // The sender's own inbox never saw it.
    try testing.expectEqual(@as(?u8, null), receiveTag(network, a));
}

test "jitter reorders, and delivery follows due time, not send order" {
    // With 0..1000 ns of jitter and all sends at t=0, the receive order is
    // the sort of the drawn latencies. Over 64 sends at least one pair must
    // invert (the chance they all land sorted is 1/64!).
    const faults: Faults = .{ .latency_ns_min = 0, .latency_ns_max = 1000, .drop_u16 = 0, .duplicate_u16 = 0, .corrupt_u16 = 0 };
    const network = try create(42, faults);
    defer testing.allocator.destroy(network);
    const a = bind(network, 0);
    const b = bind(network, 0);
    for (0..64) |tag| try send(network, a, b, &.{@intCast(tag)});
    advance(network, 1000);

    var inversions: u32 = 0;
    var previous: u8 = 0;
    for (0..64) |position| {
        const tag = receiveTag(network, b).?;
        if (position > 0 and tag < previous) inversions += 1;
        previous = tag;
    }
    try testing.expect(inversions > 0);
    try testing.expectEqual(@as(u32, 0), inFlightCount(network));
}

test "drop and duplicate rates land near their thresholds" {
    // 25% drop, 25% duplicate over 4096 sends. Expected deliveries are
    // 4096 × 0.75 × 1.25 = 3840; ±256 is about seven standard deviations.
    const faults: Faults = .{ .latency_ns_min = 0, .latency_ns_max = 0, .drop_u16 = 16384, .duplicate_u16 = 16384, .corrupt_u16 = 0 };
    const network = try create(7, faults);
    defer testing.allocator.destroy(network);
    const a = bind(network, 0);
    const b = bind(network, 0);
    var delivered: u32 = 0;
    for (0..4096) |_| {
        try send(network, a, b, &.{1});
        while (receiveTag(network, b) != null) delivered += 1;
    }
    try testing.expect(delivered > 3840 - 256);
    try testing.expect(delivered < 3840 + 256);
    try testing.expectEqual(@as(u64, delivered), network.counters.delivered_total);
}

test "one seed replays byte-identically; another seed diverges" {
    const faults: Faults = .{ .latency_ns_min = 0, .latency_ns_max = 5000, .drop_u16 = 3277, .duplicate_u16 = 3277, .corrupt_u16 = 3277 };
    var traces: [3]u64 = undefined;
    for (&traces, [_]u64{ 99, 99, 100 }) |*trace, seed| {
        const network = try create(seed, faults);
        defer testing.allocator.destroy(network);
        const a = bind(network, 0);
        const b = bind(network, 0);
        for (0..512) |step| {
            try send(network, a, b, &.{@truncate(step)});
            try send(network, b, a, &.{@truncate(step ^ 0xFF)});
            advance(network, step * 100);
            while (receiveTag(network, b) != null) {}
            while (receiveTag(network, a) != null) {}
        }
        trace.* = network.trace_hash;
    }
    try testing.expectEqual(traces[0], traces[1]);
    try testing.expect(traces[0] != traces[2]);
}

test "a full pool refuses with WouldBlock; unbound targets are lost quietly" {
    const network = try create(3, FAULTS_NONE);
    defer testing.allocator.destroy(network);
    const a = bind(network, 0);
    const b = bind(network, 0);
    for (0..limits.SIM_NETWORK_MAX_DATAGRAMS) |_| try send(network, a, b, &.{0});
    try testing.expectError(error.WouldBlock, send(network, a, b, &.{0}));
    try testing.expectEqual(@as(u64, 1), network.counters.queue_full_total);

    const stranger: socket.Endpoint = .{ .host_addr = 0x7F00_0001, .host_port = 1, ._pad = 0 };
    try send(network, a, stranger, &.{0});
    try testing.expectEqual(@as(u64, 1), network.counters.unroutable_total);
    try testing.expectEqual(limits.SIM_NETWORK_MAX_DATAGRAMS, inFlightCount(network));
}

test "a cut link blocks one direction, and a closed endpoint's successor is a stranger" {
    // Each step sends one tag both ways and names what must arrive.
    const network = try create(5, FAULTS_NONE);
    defer testing.allocator.destroy(network);
    const a = bind(network, 0);
    const b = bind(network, 0);
    const Case = struct { link: Link, at_a: ?u8, at_b: ?u8 };
    for ([_]Case{
        .{ .link = .{ .sends = false, .hears = true }, .at_a = 2, .at_b = null },
        .{ .link = .{ .sends = true, .hears = false }, .at_a = null, .at_b = 1 },
        .{ .link = LINK_UP, .at_a = 2, .at_b = 1 },
    }) |case| {
        setLink(network, a, case.link);
        try send(network, a, b, &.{1});
        try send(network, b, a, &.{2});
        try testing.expectEqual(case.at_a, receiveTag(network, a));
        try testing.expectEqual(case.at_b, receiveTag(network, b));
    }

    try send(network, b, a, &.{3});
    unbind(network, a);
    try testing.expectEqual(@as(u32, 0), inFlightCount(network));
    const successor = bind(network, 0);
    try testing.expectEqual(@as(u32, 2), network.endpoint_count);
    try testing.expect(successor.host_port != a.host_port);
    try send(network, b, a, &.{4});
    try testing.expectEqual(@as(?u8, null), receiveTag(network, successor));
}
