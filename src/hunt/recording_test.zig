//! Whether this build still plays with older ones, and would with newer ones.
//!
//! Every version of the protocol has a short game recorded with it: each packet
//! that its host and its guest sent. Here a guest of this build hears that old
//! host, and a host of this build hears that old guest. Both have to read every
//! packet and come to the same movement and shots, or the two builds would
//! drift apart in a real game.
//!
//! If one of these fails, either undo what broke it, or raise `OLDEST` in
//! `core/version.zig` and drop the recordings that nobody has to play any more.
//! After raising `SPEAKS`, record a game and add it to `recordings`:
//!
//!   RECORD_HUNT=src/hunt/recordings/v4.bin zig build test -Dtest-filter=recording
//!
//! The host and the guest are on two networks, and `play` carries the packets
//! from one to the other. So it can write them down, or change them on the way
//! into what a newer build may send.
//!
//! Layout of a recording, little-endian, one row per packet:
//!
//!   step   : u16   (the tick of the game it was sent in)
//!   to     : u8    (0 the host, 1 the guest)
//!   length : u16
//!   bytes

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const Phone = @import("../bench/phone.zig").Phone;
const commands = @import("../game/input_state.zig");
const limits = @import("../limits.zig");
const maps = @import("../maps/maps.zig");
const network = @import("../net/net.zig");
const packet = @import("../net/packet.zig");
const sections = @import("../net/sections.zig");
const sim_network = @import("../net/sim_network.zig");
const socket = @import("../platform/socket.zig");
const tick = @import("../sim/tick.zig");
const versions = @import("../core/version.zig");

const Recording = struct { version: u16, rows: []const u8 };
const recordings = [_]Recording{
    .{ .version = 6, .rows = @embedFile("recordings/v6.bin") },
    .{ .version = 7, .rows = @embedFile("recordings/v7.bin") },
};

const STEPS: u32 = 8 * limits.SIM_HZ + QUIET;
/// By then the guest has joined and its clock runs with the host's.
const SETTLED: u32 = 2 * limits.SIM_HZ;
/// The last shots have to reach the host before they are counted.
const QUIET: u32 = limits.SIM_HZ / 2;
const HEAD_BYTES: u32 = 5;
const ROWS_MAX: u32 = 8 * STEPS;
/// Ticks that a guest's shots are kept for, more than it is ever ahead.
const AHEAD_MAX: u32 = 64;

/// What the guest's player does. Every recording was made with this, so it can
/// never change: add another script for something new.
fn script(step: u32) commands.FrameCommand {
    var command = commands.zero_command;
    if (step < SETTLED) return command;
    const second = (step - SETTLED) / limits.SIM_HZ;
    const part = (step - SETTLED) % limits.SIM_HZ;
    // Around the stand, into its rail and the host, but never off it: below are
    // hogs, and where those are by now a guest can only guess.
    command.move_forward = if ((step / 28) % 2 == 0) 1 else -1;
    command.move_right = if (part < 24) 1 else if (part < 64) 0 else -1;
    command.mouse_delta_x = if (part < 64) 6 else -2;
    command.mouse_delta_y = if (part < 32) 1 else 0;
    command.jump = if (part == 20 or part == 90) 1 else 0;
    command.melee = @intFromBool(second == 5 and part == 70);
    // Each gun shoots long enough to show how fast it is, the sniper twice.
    command.weapon = if (second < 2) .rifle else if (second < 4) .sniper else .pistol;
    command.handling = .{ .reload = second == 1 and part > 100, .suppressor = second > 0 };
    if (step + QUIET < STEPS) command.fire = 1;
    return command;
}

/// One phone, and the address on its network that stands for the other one.
const End = struct {
    wire: *sim_network.SimNetwork,
    phone: *Phone,
    own: socket.Endpoint,
    other: socket.Endpoint,

    fn host() !End {
        const wire = try quietWire();
        errdefer testing.allocator.destroy(wire);
        const phone = try Phone.init(testing.allocator, wire, null, 0);
        return .{ .wire = wire, .phone = phone, .own = phone.peer.net.transport.sim_endpoint, .other = sim_network.bind(wire, 0) };
    }

    fn guest() !End {
        const wire = try quietWire();
        errdefer testing.allocator.destroy(wire);
        const other = sim_network.bind(wire, 24816);
        const phone = try Phone.init(testing.allocator, wire, other, 0);
        return .{ .wire = wire, .phone = phone, .own = phone.peer.net.transport.sim_endpoint, .other = other };
    }

    fn deinit(self: *const End) void {
        self.phone.deinit();
        testing.allocator.destroy(self.wire);
    }

    fn advance(self: *const End, step: u32) void {
        sim_network.advance(self.wire, @as(u64, step + 1) * tick.TICK_PERIOD_NS);
    }

    fn deliver(self: *const End, bytes: []const u8) !void {
        try sim_network.send(self.wire, self.other, self.own, bytes);
    }

    /// The next packet that this phone sent, or null.
    fn collect(self: *const End, buffer: *[limits.MAX_PACKET_BYTES]u8) !?[]const u8 {
        const got = sim_network.recv(self.wire, self.other, buffer) catch |err| {
            return if (err == error.WouldBlock) null else err;
        };
        return buffer[0..got.bytes_received];
    }
};

fn quietWire() !*sim_network.SimNetwork {
    const wire = try testing.allocator.create(sim_network.SimNetwork);
    sim_network.initInPlace(wire, 1, sim_network.FAULTS_NONE);
    return wire;
}

const Row = struct { step: u32, to_guest: bool, bytes: []const u8 };

const Rows = struct {
    rest: []const u8,

    fn peek(self: *const Rows) ?Row {
        if (self.rest.len == 0) return null;
        const length = std.mem.readInt(u16, self.rest[3..5], .little);
        return .{ .step = std.mem.readInt(u16, self.rest[0..2], .little), .to_guest = self.rest[2] == 1, .bytes = self.rest[HEAD_BYTES..][0..length] };
    }

    /// Deliver what was sent to `end` in this step.
    fn deliver(self: *Rows, end: *const End, step: u32) !void {
        const guest = !end.phone.peer.is_host;
        for (0..ROWS_MAX) |_| {
            const row = self.peek() orelse return;
            if (row.step > step) return;
            self.rest = self.rest[HEAD_BYTES + row.bytes.len ..];
            if (row.to_guest == guest) try end.deliver(row.bytes);
        }
        return error.TooManyRows;
    }
};

const Rewrite = *const fn (bytes: []const u8, out: *[limits.MAX_PACKET_BYTES]u8) []const u8;

/// A whole game between two phones of this build. `rows` gets every packet as
/// it was sent, and `rewrite` may put another in its place.
fn play(host: *const End, guest: *const End, rows: ?*std.ArrayList(u8), rewrite: ?Rewrite) !void {
    var watch: Watch = .{};
    for (0..STEPS) |index| {
        const step: u32 = @intCast(index);
        host.advance(step);
        guest.advance(step);
        host.phone.lead(1 + step, &commands.zero_command);
        try carry(host, guest, step, rows, rewrite);
        guest.phone.follow(&script(step));
        try carry(guest, host, step, rows, rewrite);
        try watch.look(guest, step);
        if (step > SETTLED) try testing.expect(guest.phone.peer.sim.player.position.z() > 3);
    }
    try watch.finish(guest);
    try expectHeard(host, guest.phone.peer.sim.weapon.shots_fired);
    try testing.expectEqualDeep(host.phone.round.level.plan, guest.phone.round.level.plan);
}

fn carry(from: *const End, to: *const End, step: u32, rows: ?*std.ArrayList(u8), rewrite: ?Rewrite) !void {
    var buffer: [limits.MAX_PACKET_BYTES]u8 = undefined;
    var changed: [limits.MAX_PACKET_BYTES]u8 = undefined;
    for (0..ROWS_MAX) |_| {
        const bytes = try from.collect(&buffer) orelse return;
        if (rows) |list| {
            var head: [HEAD_BYTES]u8 = undefined;
            std.mem.writeInt(u16, head[0..2], @intCast(step), .little);
            head[2] = @intFromBool(from.phone.peer.is_host);
            std.mem.writeInt(u16, head[3..5], @intCast(bytes.len), .little);
            try list.appendSlice(testing.allocator, &head);
            try list.appendSlice(testing.allocator, bytes);
        }
        try to.deliver(if (rewrite) |write| write(bytes, &changed) else bytes);
    }
    return error.TooManyRows;
}

/// Compares what the guest predicts with what the host says about it.
const Watch = struct {
    /// How often it had been corrected when its clock was right.
    settled: u64 = 0,
    /// Shots it had fired after each of the last ticks.
    shots: [AHEAD_MAX]u32 = @splat(0),

    /// Call after every step of the guest.
    fn look(self: *Watch, guest: *const End, step: u32) !void {
        const peer = &guest.phone.peer;
        const net = peer.net;
        if (step <= SETTLED) self.settled = net.reconcile_counters.snapped_total;
        const newest: u32 = @intCast(peer.sim.tick_index - 1);
        self.shots[newest % AHEAD_MAX] = peer.sim.weapon.shots_fired;
        if (step <= SETTLED) return;
        const said = net.counters.latest_decoded_tick;
        try testing.expect(said <= newest);
        try testing.expect(newest - said < AHEAD_MAX);
        // Tick by tick, because a gun that is a little faster may well end with
        // as many shots.
        try testing.expectEqual((network.clientPlayer(net) orelse return error.TurnedAway).shots_fired, self.shots[said % AHEAD_MAX]);
        try testing.expectEqual(self.settled, net.reconcile_counters.snapped_total);
    }

    /// The guest read all it was sent, and stands on the host's field.
    fn finish(_: *const Watch, guest: *const End) !void {
        const net = guest.phone.peer.net;
        try testing.expectEqual(0, net.counters.delta_decode_errors_total);
        try testing.expect(net.counters.deltas_decoded_total > STEPS - SETTLED);
        try testing.expectEqual(limits.MAX_HOGS, guest.phone.round.living);
        try testing.expect(!guest.phone.round.astray);
        try testing.expect(net.reconcile_counters.in_sync_total > STEPS - SETTLED - QUIET);
        try testing.expect(guest.phone.peer.sim.weapon.shots_fired > 20);
    }
};

/// The host read all that the guest sent, and let it shoot as often as the
/// guest thinks it did.
fn expectHeard(host: *const End, shots: u32) !void {
    const peer = &host.phone.peer;
    try testing.expectEqual(1, network.connectedPeerCount(peer.net));
    try testing.expectEqual(0, peer.net.counters.input_decode_errors_total);
    try testing.expect(peer.net.counters.inputs_accepted_total > STEPS - SETTLED);
    try testing.expectEqual(shots, peer.peer_players.weapons[limits.MAX_HOGS].shots_fired);
}

fn expectGuestFollows(rows: []const u8) !void {
    const guest = try End.guest();
    defer guest.deinit();
    var old: Rows = .{ .rest = rows };
    var watch: Watch = .{};
    for (0..STEPS) |index| {
        const step: u32 = @intCast(index);
        guest.advance(step);
        try old.deliver(&guest, step);
        guest.phone.follow(&script(step));
        try watch.look(&guest, step);
    }
    try watch.finish(&guest);
}

fn expectHostHears(rows: []const u8, shots: u32) !void {
    const host = try End.host();
    defer host.deinit();
    var old: Rows = .{ .rest = rows };
    for (0..STEPS) |index| {
        const step: u32 = @intCast(index);
        host.advance(step);
        host.phone.lead(1 + step, &commands.zero_command);
        try old.deliver(&host, step);
    }
    try expectHeard(&host, shots);
}

/// How often the old guest shot, by what the old host last told it.
fn shotsIn(rows: []const u8) !u32 {
    const guest = try End.guest();
    defer guest.deinit();
    var old: Rows = .{ .rest = rows };
    for (0..STEPS) |index| {
        guest.advance(@intCast(index));
        try old.deliver(&guest, @intCast(index));
        guest.phone.follow(&commands.zero_command);
    }
    return (network.clientPlayer(guest.phone.peer.net) orelse return error.TurnedAway).shots_fired;
}

test "recording: two phones of this build agree, and what they sent can be kept" {
    const usual_map = maps.active;
    defer maps.active = usual_map;
    var rows: std.ArrayList(u8) = .empty;
    defer rows.deinit(testing.allocator);
    {
        const host = try End.host();
        defer host.deinit();
        const guest = try End.guest();
        defer guest.deinit();
        try play(&host, &guest, &rows, null);
    }
    const path = testing.environ.getPosix("RECORD_HUNT") orelse return;
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = rows.items });
}

test "recording: this build plays with every older one that it says it does" {
    const usual_map = maps.active;
    defer maps.active = usual_map;
    var last: u16 = versions.OLDEST - 1;
    for (recordings) |recording| {
        errdefer std.debug.print("with a build of version {d}\n", .{recording.version});
        try testing.expectEqual(last + 1, recording.version);
        last = recording.version;
        try expectGuestFollows(recording.rows);
        try expectHostHears(recording.rows, try shotsIn(recording.rows));
    }
    // A version without a recording would go unchecked for ever.
    try testing.expectEqual(versions.SPEAKS, last);
}

/// The same packet from a build that has more to say, wherever the rules in
/// `core/version.zig` let it.
fn newer(bytes: []const u8, out: *[limits.MAX_PACKET_BYTES]u8) []const u8 {
    const parsed = packet.deserializeHeader(bytes) catch unreachable;
    var body: [limits.MAX_PACKET_PAYLOAD_BYTES]u8 = undefined;
    var length: u32 = @intCast(parsed.payload.len);
    @memcpy(body[0..length], parsed.payload);
    const next: versions.Version = .{ .speaks = versions.SPEAKS + 1, .oldest = versions.OLDEST };
    switch (packet.typeOf(parsed.header)) {
        .handshake_request => versions.write(next, body[0..versions.BYTES]),
        .handshake_response => versions.write(next, body[length - versions.BYTES ..][0..versions.BYTES]),
        .input => {},
        .snapshot => length = newerSections(parsed.payload, &body),
        else => return bytes,
    }
    if (packet.typeOf(parsed.header) != .snapshot) {
        @memset(body[length..][0..3], 0xEE);
        length += 3;
    }
    var header = parsed.header;
    header.protocol_id = packet.PROTOCOL_ID;
    header.payload_size = @intCast(length);
    return out[0..packet.serializeHeader(header, body[0..length], out)];
}

fn newerSections(payload: []const u8, out: []u8) u32 {
    const NEW_KIND: u8 = 200;
    var rest = payload;
    var at: u32 = 0;
    while (rest.len > 0) {
        const length: u32 = std.mem.readInt(u16, rest[1..3], .little);
        const grows = switch (@as(sections.Kind, @fromBackingInt(@intCast(rest[0])))) {
            .players, .hits => false,
            .match, .news, .terrain => true,
        };
        @memcpy(out[at..][0 .. sections.HEAD_BYTES + length], rest[0 .. sections.HEAD_BYTES + length]);
        const longer = length + @as(u32, if (grows) 4 else 0);
        @memset(out[at + sections.HEAD_BYTES + length ..][0 .. longer - length], 0xEE);
        std.mem.writeInt(u16, out[at + 1 ..][0..2], @intCast(longer), .little);
        at += sections.HEAD_BYTES + longer;
        rest = rest[sections.HEAD_BYTES + length ..];
        // One of a kind that this build does not know, between all others.
        out[at..][0..6].* = .{ NEW_KIND, 3, 0, 1, 2, 3 };
        at += 6;
    }
    assert(at > payload.len);
    return at;
}

test "recording: this build plays with a newer one that says more" {
    const usual_map = maps.active;
    defer maps.active = usual_map;
    const host = try End.host();
    defer host.deinit();
    const guest = try End.guest();
    defer guest.deinit();
    try play(&host, &guest, null, newer);
}
