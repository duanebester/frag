//! The people in an online VOPR match, and what happens to them.
//!
//! In a steady match everyone joins at the start and stays. In a messy one
//! the seed decides who joins late, whose game crashes, whose line goes
//! dead (both ways, or only one), and when it comes back. A crashed game is
//! started again. A game that lost the server has to find its own way back:
//! nobody here helps it. Some people had the game open long before the
//! server started, so their clocks are ahead of it.
//!
//! Everybody, the server's own player too, now and then asks for a side.
//!
//! The crowd also judges every lost connection: only a long outage may cost
//! somebody their place.

const std = @import("std");
const assert = std.debug.assert;

const accel = @import("../core/bvh.zig");
const handshake = @import("../net/handshake.zig");
const input_packet = @import("../net/input_packet.zig");
const input_state = @import("../game/input_state.zig");
const limits = @import("../limits.zig");
const versions = @import("../core/version.zig");
const packet = @import("../net/packet.zig");
const rng = @import("../core/rng.zig");
const script = @import("scenario.zig");
const sim_network = @import("../net/sim_network.zig");
const soak_peer = @import("soak_peer.zig");
const socket = @import("../platform/socket.zig");
const teams = @import("../sim/teams.zig");
const transport = @import("../net/transport.zig");

/// An outage this long may cost the connection: the timeout, less the
/// silence that latency and lost packets add around the outage.
const COSTLY_OUTAGE_TICKS: u32 = handshake.DEFAULT_CONFIG.timeout_ticks - limits.SIM_HZ / 2;
/// How long after an outage the loss may show. When only one direction was
/// cut, the server gives up first and the client a timeout later.
pub const EXCUSE_TICKS: u32 = handshake.DEFAULT_CONFIG.timeout_ticks + limits.SIM_HZ;

comptime {
    assert(COSTLY_OUTAGE_TICKS < handshake.DEFAULT_CONFIG.timeout_ticks);
    assert(script.MAX_CLIENTS < limits.SIM_NETWORK_MAX_ENDPOINTS);
}

pub const Seat = struct {
    /// Null while this person is not playing.
    client: ?*soak_peer.SoakPeer,
    /// When something next happens to them.
    next_tick: u32,
    line: Line,
};

/// Somebody's line to the server: its outages, and whether one explains each
/// connection it lost.
pub const Line = struct {
    /// When it comes back, during an outage.
    back_tick: ?u32 = null,
    /// A lost connection is explained up to here.
    excused_until: u32 = 0,
    /// Lost connections of this client judged so far.
    losses_judged: u64 = 0,

    pub const Loss = enum { none, explained, unexplained };

    /// Cut it, in one direction or both. Usually the outage is short enough to
    /// survive. Returns how many ticks it lasts.
    pub fn cut(self: *Line, sim_net: *sim_network.SimNetwork, client: *const soak_peer.SoakPeer, random: *rng.Rng, t: u32) u32 {
        assert(!client.is_host);
        assert(self.back_tick == null);
        const long = rng.next_u32_below(random, 3) == 0;
        const length = if (long) 5 * limits.SIM_HZ + secondsBelow(random, 5) else secondsBelow(random, 4);
        const directions = [_]sim_network.Link{
            .{ .sends = false, .hears = false },
            .{ .sends = false, .hears = true },
            .{ .sends = true, .hears = false },
        };
        sim_network.setLink(sim_net, client.net.transport.sim_endpoint, directions[rng.next_u32_below(random, directions.len)]);
        self.back_tick = t + length;
        if (length >= COSTLY_OUTAGE_TICKS) self.excused_until = t + length + EXCUSE_TICKS;
        return length;
    }

    /// Restore it once its outage is over, and judge a connection lost since the
    /// last call.
    pub fn mend(self: *Line, sim_net: *sim_network.SimNetwork, client: *const soak_peer.SoakPeer, t: u32) Loss {
        assert(!client.is_host);
        if (self.back_tick) |back| {
            if (t >= back) {
                sim_network.setLink(sim_net, client.net.transport.sim_endpoint, sim_network.LINK_UP);
                self.back_tick = null;
                self.excused_until = @min(self.excused_until, t + EXCUSE_TICKS);
            }
        }
        const lost = client.net.counters.reconnects_total;
        if (lost == self.losses_judged) return .none;
        assert(lost == self.losses_judged + 1);
        self.losses_judged = lost;
        return if (t <= self.excused_until) .explained else .unexplained;
    }

    /// End an outage at `t`, if it would last longer.
    pub fn hurry(self: *Line, t: u32) void {
        if (self.back_tick) |back| self.back_tick = @min(back, t);
        assert(self.back_tick == null or self.back_tick.? <= t);
    }
};

/// Up to `seconds`, in ticks, and never none.
pub fn secondsBelow(random: *rng.Rng, seconds: u32) u32 {
    assert(seconds > 0);
    assert(seconds <= 60);
    return 1 + rng.next_u32_below(random, seconds * limits.SIM_HZ);
}

pub const Tally = struct {
    joins: u32 = 0,
    /// Joins with a clock ahead of the server's.
    early: u32 = 0,
    crashes: u32 = 0,
    outages: u32 = 0,
    /// Connections lost to a long outage.
    losses: u32 = 0,
    /// And those nothing explains.
    losses_unexplained: u32 = 0,
    /// Snapshots that clients who have left could not decode.
    decode_errors: u64 = 0,
    forged: u64 = 0,
};

pub const Crowd = struct {
    gpa: std.mem.Allocator,
    bvh: *const accel.Bvh,
    sim_net: *sim_network.SimNetwork,
    server: *soak_peer.SoakPeer,
    seed: u64,
    random: rng.Rng,
    /// For the sides people ask for.
    whims: rng.Rng,
    count: u32,
    seats: [script.MAX_CLIENTS]Seat,
    vandal: ?Vandal,
    tally: Tally,

    pub fn initInPlace(
        self: *Crowd,
        gpa: std.mem.Allocator,
        server: *soak_peer.SoakPeer,
        sim_net: *sim_network.SimNetwork,
        count: u32,
        seed: u64,
    ) void {
        assert(server.is_host);
        assert(count > 0);
        assert(count <= script.MAX_CLIENTS);
        self.gpa = gpa;
        self.bvh = server.bvh;
        self.sim_net = sim_net;
        self.server = server;
        self.seed = seed;
        // Its own stream, so comings and goings do not shift the routes.
        rng.initInPlace(&self.random, seed ^ 0xC203_DC20_3DC2_03DC);
        rng.initInPlace(&self.whims, seed ^ 0x51DE_0F_51DE_0F);
        self.count = count;
        self.seats = @splat(.{ .client = null, .next_tick = 0, .line = .{} });
        self.vandal = null;
        self.tally = .{};
    }

    pub fn deinit(self: *Crowd) void {
        assert(self.count <= self.seats.len);
        for (self.seats[0..self.count]) |*seat| {
            if (seat.client != null) self.leave(seat);
        }
        if (self.vandal) |vandal| sim_network.unbind(self.sim_net, vandal.endpoint);
        self.vandal = null;
    }

    /// Start this person's game and connect. Its clock reads `start_tick`.
    pub fn join(self: *Crowd, index: u32, start_tick: u32) !void {
        assert(index < self.count);
        const seat = &self.seats[index];
        assert(seat.client == null);
        const client = try self.gpa.create(soak_peer.SoakPeer);
        errdefer self.gpa.destroy(client);
        try soak_peer.soakPeerInitInPlaceSimulated(client, self.gpa, self.bvh, .{
            .mode = .client,
            .listen_endpoint = std.mem.zeroes(socket.Endpoint),
            .connect_endpoint = try transport.transportLocalEndpoint(&self.server.net.transport),
            .side = self.whim(),
        }, index + 1, self.seed, self.sim_net, start_tick);
        seat.client = client;
        seat.line = .{};
        self.tally.joins += 1;
        self.tally.early += @intFromBool(start_tick > self.server.sim.tick_index);
    }

    /// Most start the game to join. One in four had it open, up to a
    /// minute longer than the server has been up.
    fn startTick(self: *Crowd) u32 {
        assert(self.server.is_host);
        if (rng.next_u32_below(&self.random, 4) > 0) return 0;
        const tick = @as(u32, @intCast(self.server.sim.tick_index)) + secondsBelow(&self.random, 60);
        assert(tick > self.server.sim.tick_index);
        return tick;
    }

    /// End their game without a word to the server, as a crash does.
    fn leave(self: *Crowd, seat: *Seat) void {
        const client = seat.client.?;
        assert(!client.is_host);
        self.tally.decode_errors += client.net.counters.delta_decode_errors_total;
        soak_peer.soakPeerDeinit(client);
        self.gpa.destroy(client);
        seat.client = null;
        seat.line = .{};
        assert(seat.client == null);
    }

    /// Half the people do not mind where they play.
    fn whim(self: *Crowd) ?teams.Side {
        assert(self.count > 0);
        if (rng.next_u32_below(&self.whims, 2) == 0) return null;
        return if (rng.next_u32_below(&self.whims, 2) == 0) .west else .east;
    }

    /// One tick of people changing their minds, each about every 5 s.
    pub fn wish(self: *Crowd) void {
        assert(self.server.is_host);
        const often = 5 * limits.SIM_HZ;
        if (rng.next_u32_below(&self.whims, often) == 0) self.server.net.side_wish = self.whim();
        for (self.seats[0..self.count]) |*seat| {
            if (rng.next_u32_below(&self.whims, often) != 0) continue;
            const side = self.whim();
            if (seat.client) |client| client.net.side_wish = side;
        }
    }

    /// Half the people are there at the start. The rest trickle in.
    pub fn arrive(self: *Crowd, with_vandal: bool) !void {
        assert(self.tally.joins == 0);
        for (0..self.count) |index| {
            const late = rng.next_u32_below(&self.random, 2) == 0;
            if (!late) try self.join(@intCast(index), self.startTick());
            self.seats[index].next_tick = 1 + if (late) secondsBelow(&self.random, 15) else self.calmTicks();
        }
        if (with_vandal) self.vandal = .{ .endpoint = sim_network.bind(self.sim_net, 0), .random = rng.init(self.seed ^ 0xBAD) };
        assert(self.vandal != null or !with_vandal);
    }

    /// One tick of a messy match.
    pub fn step(self: *Crowd, t: u32) !void {
        assert(t > 0);
        for (self.seats[0..self.count], 0..) |*seat, index| {
            self.mend(seat, t);
            if (t < seat.next_tick) continue;
            if (seat.client == null) {
                try self.join(@intCast(index), self.startTick());
                seat.next_tick = t + self.calmTicks();
            } else {
                self.trouble(seat, t);
            }
        }
        if (self.vandal) |*vandal| self.tally.forged += vandal.step(self.sim_net, self.server, t);
    }

    /// One tick after the match. All lines work, and everybody comes back.
    pub fn settle(self: *Crowd, t: u32) !void {
        assert(t > 0);
        if (self.vandal) |*vandal| vandal.drain(self.sim_net);
        for (self.seats[0..self.count], 0..) |*seat, index| {
            seat.line.hurry(t);
            self.mend(seat, t);
            if (seat.client == null) try self.join(@intCast(index), self.startTick());
        }
    }

    /// Restore a line whose outage is over, and judge a lost connection.
    fn mend(self: *Crowd, seat: *Seat, t: u32) void {
        const client = seat.client orelse return;
        switch (seat.line.mend(self.sim_net, client, t)) {
            .none => {},
            .explained => self.tally.losses += 1,
            .unexplained => self.tally.losses_unexplained += 1,
        }
    }

    /// A crash, or an outage that is usually short enough to survive.
    fn trouble(self: *Crowd, seat: *Seat, t: u32) void {
        const client = seat.client.?;
        assert(t >= seat.next_tick);
        if (rng.next_u32_below(&self.random, 3) == 0) {
            self.tally.crashes += 1;
            self.leave(seat);
            seat.next_tick = t + secondsBelow(&self.random, 8);
            return;
        }
        self.tally.outages += 1;
        const length = seat.line.cut(self.sim_net, client, &self.random, t);
        seat.next_tick = t + length + secondsBelow(&self.random, 8);
    }

    /// How long someone who just joined is left alone. Often not long: while
    /// the clocks are still settling, trouble does the most harm.
    fn calmTicks(self: *Crowd) u32 {
        const soon = rng.next_u32_below(&self.random, 3) == 0;
        return secondsBelow(&self.random, if (soon) 1 else 10);
    }
};

/// A client that never plays fair. It joins like anyone, and then sends
/// whatever it likes: every field of its packets is well formed on the
/// outside and nonsense on the inside. It must hurt nobody but itself.
const Vandal = struct {
    endpoint: socket.Endpoint,
    random: rng.Rng,

    /// Throw away what the server sends it. Unread, it would fill the
    /// network for everyone.
    fn drain(self: *const Vandal, sim_net: *sim_network.SimNetwork) void {
        var buffer: [limits.MAX_PACKET_BYTES]u8 = undefined;
        for (0..limits.SIM_NETWORK_MAX_DATAGRAMS) |_| {
            _ = sim_network.recv(sim_net, self.endpoint, &buffer) catch |err| {
                assert(err == error.WouldBlock);
                return;
            };
        }
    }

    /// Returns how many packets it sent.
    fn step(self: *Vandal, sim_net: *sim_network.SimNetwork, server: *const soak_peer.SoakPeer, t: u32) u32 {
        assert(server.is_host);
        assert(t > 0);
        self.drain(sim_net);
        const random = &self.random;
        if (rng.next_u32_below(random, 2) == 0) return 0;

        // Mostly inputs: they reach the simulation.
        const kind: packet.PacketType = if (rng.next_u32_below(random, 4) > 0)
            .input
        else
            @fromBackingInt(@intCast(rng.next_u32_below(random, @backingInt(packet.PacketType.map_response) + 1)));
        var payload: [64]u8 = undefined;
        for (&payload) |*byte| byte.* = @truncate(rng.next_u64(random));
        var length = rng.next_u32_below(random, payload.len + 1);
        // Pure noise is nearly always refused, so half the inputs are
        // moves a client could make, at times it could not.
        if (kind == .input) {
            length = input_packet.PACKET_PAYLOAD_BYTES;
            if (rng.next_u32_below(random, 2) == 0) {
                const move = self.command(t);
                // The byte after it stays noise, which is any wish at all.
                _ = input_packet.encodeInput(move, &payload) catch unreachable; // The buffer is twice the size.
            }
        }
        // A build that does not fit never gets in, and could do less harm.
        if (kind == .handshake_request) versions.write(versions.ours, payload[0..versions.BYTES]);
        var wire: [packet.HEADER_BYTES + payload.len]u8 = undefined;
        const header: packet.Header = .{
            .protocol_id = packet.PROTOCOL_ID,
            .sequence = self.number(t),
            .ack = self.number(t),
            .ack_bits = @truncate(rng.next_u64(random)),
            .tick = self.number(t),
            .packet_type = @backingInt(kind),
            .payload_size = @intCast(length),
        };
        const size = packet.serializeHeader(header, payload[0..length], &wire);
        // A full queue is judged at the end of the match.
        sim_network.send(sim_net, self.endpoint, server.net.transport.sim_endpoint, wire[0..size]) catch return 0;
        return 1;
    }

    fn command(self: *Vandal, t: u32) input_state.FrameCommand {
        assert(t > 0);
        const random = &self.random;
        const look = limits.MAX_LOOK_POINTS_PER_TICK;
        return .{
            .move_forward = rng.next_f32(random) * 2 - 1,
            .move_right = rng.next_f32(random) * 2 - 1,
            .jump = rng.next_f32(random),
            .fire = @floatFromInt(rng.next_u32_below(random, 2)),
            .mouse_delta_x = (rng.next_f32(random) * 2 - 1) * look,
            .mouse_delta_y = (rng.next_f32(random) * 2 - 1) * look,
            .view_tick = self.number(t),
            .melee = @intCast(rng.next_u32_below(random, 2)),
            .weapon = if (rng.next_u32_below(random, 2) == 0) .rifle else .sniper,
            .grenade = @intCast(rng.next_u32_below(random, 2)),
            .handling = .{ .reload = rng.next_u32_below(random, 2) == 1 },
        };
    }

    /// Near the present, at an edge of the range, or anything at all.
    fn number(self: *Vandal, t: u32) u32 {
        const random = &self.random;
        const near = rng.next_u32_below(random, 128);
        return switch (rng.next_u32_below(random, 8)) {
            0 => 0,
            1 => std.math.maxInt(u32) - near,
            2 => @truncate(rng.next_u64(random)),
            3 => t -| near,
            else => t + near,
        };
    }
};
