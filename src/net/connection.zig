//! Per-peer connection record.
//!
//! One slot in the transport's fixed-cap connection table corresponds
//! to one of these. **Pure data plus tiny init/reset helpers** — no
//! I/O, no socket calls, no allocator. Mechanism for keeping each
//! peer's ack window, sequence counter, and freshness timestamps;
//! the transport layer owns the table that contains these records.
//!
//! Why split this from `transport.zig`? Two reasons:
//!
//!   * The snapshot delta encoder reads `latest_acked_outgoing_*`
//!     to pick a baseline. That logic is pure data manipulation —
//!     keeping it next to the data instead of buried inside
//!     `transport.zig` makes the read-side surface easy to test in
//!     isolation.
//!
//!   * `transport.zig` already owns socket I/O, the parse/dispatch
//!     loop, and the connection table. Spreading the per-record
//!     reset / ack-absorb / endpoint-equality helpers into a
//!     sibling file keeps each file under ~300 lines and each
//!     function well under the 70-line cap (CLAUDE rule 5).
//!
//! This file holds only the data structure and its pure helpers. The
//! handshake state machine that walks `pending → connected → …` lives
//! in `handshake.zig` alongside the four-message handshake protocol.

const std = @import("std");
const assert = std.debug.assert;

const socket = @import("../platform/socket.zig");
const packet = @import("packet.zig");

// =============================================================================
// State enum
// =============================================================================

/// Per-connection lifecycle. Three-bit semantic space (`invalid`,
/// `pending`, `connected`, `disconnected`); pinned to `u8` because
/// the value lives in a per-peer struct that's already padded out
/// and a `u2` would not save space.
///
/// The progression is:
///
///   `invalid` --(transportCreateConnection)--> `pending`
///   `pending` --(handshake completed; Pass 8.3)--> `connected`
///   `connected` --(disconnect packet OR timeoutSweep)--> `disconnected`
///   `disconnected` --(transportCreateConnection on this slot)--> `pending`
///
/// `invalid` and `disconnected` are both "free" from the
/// allocator's perspective — the difference is purely diagnostic
/// (was this slot ever used?).
pub const ConnectionState = enum(u8) {
    invalid = 0,
    pending = 1,
    connected = 2,
    disconnected = 3,
};

// =============================================================================
// Connection record
// =============================================================================

/// Everything the transport needs to know about one peer.
///
/// Field ordering: hot-path fields first (the ack tracker and
/// sequence counter are touched on every send/recv), then bookkeeping,
/// then state. CLAUDE rule 9 says fields-then-types-then-methods, but
/// methods for this struct live as free functions in this file
/// because they take a `*Connection` plus other arguments — there's
/// no value in coupling them via method syntax.
pub const Connection = struct {
    /// Remote peer (host-order IPv4 + host-order port). The
    /// connection table indexes by the (host_addr, host_port)
    /// pair — see `connectionEndpointEquals`.
    endpoint: socket.Endpoint,

    /// Tracks which of the *peer's* sequences we've received.
    /// Source of `(ack, ack_bits)` for outgoing packet headers
    /// to this peer. Initialised to "never received" by
    /// `connectionReset`.
    ack_tracker: packet.AckTracker,

    /// Next sequence number to assign to an outgoing packet to
    /// this peer. Strictly monotonic — wraps modulo `u32` by
    /// design, which is fine because the wrap-aware
    /// `sequenceGreaterThan` handles the wrap correctly.
    outgoing_sequence: u32,

    /// Highest *peer's-ack* we've seen — i.e. the latest sequence
    /// of *ours* the peer has confirmed receiving. Pass 8.3's
    /// snapshot delta encoder picks the baseline using this.
    /// `received_anything` distinguishes the initial state from
    /// a legitimate `ack == 0` after wrap.
    latest_acked_outgoing_sequence: u32,
    latest_acked_outgoing_bits: u32,
    latest_acked_received_anything: bool,

    /// Last sim tick on which we received anything from this peer.
    /// Updated by `transportPollOnce` whenever a packet is accepted.
    /// `transportTimeoutSweep` reads it to declare stale peers
    /// `disconnected`.
    last_recv_tick: u32,

    /// Last sim tick on which we sent anything to this peer.
    /// Updated by `transportSendTo`. Pass 8.3 will use this to
    /// schedule keep-alives when sim has no payload to send.
    last_send_tick: u32,

    /// Lifecycle state — see `ConnectionState`.
    state: ConnectionState,
};

// CLAUDE rule 14 (stack budget) sanity: 32 connections * sizeof
// must fit comfortably in the Transport struct so a future heap-
// vs-stack decision is informed. Pinned at compile time so a
// future field addition that pushes us over a cache line lights up
// here.
comptime {
    // Auto-layout (this struct is not `extern`) gives Zig
    // permission to reorder the fields and to pack the two single-
    // byte values (`latest_acked_received_anything` bool and the
    // u8-backed `state` enum) into the same trailing slot. The
    // result on aarch64 is 44 bytes:
    //
    //   8  endpoint
    //  12  ack_tracker (u32 + u32 + bool padded to 12)
    //   4  outgoing_sequence
    //   4  latest_acked_outgoing_sequence
    //   4  latest_acked_outgoing_bits
    //   4  last_recv_tick
    //   4  last_send_tick
    //   1  latest_acked_received_anything
    //   1  state
    //   2  trailing align-to-4 pad
    //  --
    //  44 total
    //
    // Pinning the size catches a future field addition that bumps
    // it across a cache-line boundary (64 B). CLAUDE rule 21
    // (buffer bleeds): the trailing pad is benign here because the
    // Connection lives in memory only — it is never serialised on
    // the wire (`packet.Header` owns the wire-side fields).
    assert(@sizeOf(Connection) == 44);
    // 32 connections = 1408 B — well under any stack budget we
    // care about. The whole `Transport` struct (Connection table +
    // socket + counters) sits around 1.5 KiB.
    assert(@sizeOf(Connection) * 32 == 1408);
}

// =============================================================================
// Pure helpers
// =============================================================================

/// Reset a connection slot to the "free" / never-used state.
/// Idempotent — safe to call on an already-reset slot.
///
/// CLAUDE rule 5: 12 lines.
pub fn connectionReset(self: *Connection) void {
    self.endpoint = .{ .host_addr = 0, .host_port = 0, ._pad = 0 };
    packet.ackTrackerInit(&self.ack_tracker);
    self.outgoing_sequence = 0;
    self.latest_acked_outgoing_sequence = 0;
    self.latest_acked_outgoing_bits = 0;
    self.latest_acked_received_anything = false;
    self.last_recv_tick = 0;
    self.last_send_tick = 0;
    self.state = .invalid;
    // Two assertions per CLAUDE rule 3.
    assert(self.state == .invalid);
    assert(self.outgoing_sequence == 0);
}

/// Bring an `invalid` (or `disconnected`) slot up as a `pending`
/// peer. The transport layer's `createConnection` is the only
/// caller — never call directly from outside the `net/` module.
///
/// `now_tick` seeds both `last_recv_tick` and `last_send_tick` so
/// the timeout sweep on tick `now_tick + timeout_ticks` won't
/// instantly disconnect a freshly-created peer that hasn't sent
/// any packets yet.
///
/// CLAUDE rule 5: 10 lines.
pub fn connectionInit(
    self: *Connection,
    peer: socket.Endpoint,
    now_tick: u32,
) void {
    // Pre: caller has already established that this slot is
    // free (state == invalid or disconnected).
    assert(self.state == .invalid or self.state == .disconnected);
    // Source endpoints from `recvfrom` always carry a non-zero
    // port (the kernel auto-binds one even on implicit-bind
    // senders). A zero peer port here is a caller bug.
    assert(peer.host_port != 0);

    connectionReset(self);
    self.endpoint = peer;
    self.last_recv_tick = now_tick;
    self.last_send_tick = now_tick;
    self.state = .pending;

    // Post: state moved to pending; endpoint pinned.
    assert(self.state == .pending);
    assert(self.endpoint.host_port == peer.host_port);
}

/// Absorb the `(ack, ack_bits)` carried in an incoming packet
/// header into this connection's "latest peer-side ack" record.
///
/// The contract: keep the freshest `(ack, ack_bits)` pair we've
/// seen, where "fresh" is defined by the wrap-aware
/// `sequenceGreaterThan`. Older-or-equal acks are dropped on the
/// floor — they'd only roll back a baseline the snapshot encoder
/// already picked.
///
/// CLAUDE rule 5: 16 lines.
pub fn connectionAbsorbAckPair(
    self: *Connection,
    ack: u32,
    ack_bits: u32,
) void {
    // Two assertions per CLAUDE rule 3: we only absorb acks for
    // a live peer, and the bits/sequence pair must be self-
    // consistent (a `received_anything == false` peer can't have
    // bits set — the peer's tracker invariant from packet.zig).
    assert(self.state == .pending or self.state == .connected);
    if (!self.latest_acked_received_anything) {
        assert(self.latest_acked_outgoing_bits == 0);
    }

    if (!self.latest_acked_received_anything) {
        self.latest_acked_outgoing_sequence = ack;
        self.latest_acked_outgoing_bits = ack_bits;
        self.latest_acked_received_anything = true;
        return;
    }

    if (packet.sequenceGreaterThan(ack, self.latest_acked_outgoing_sequence)) {
        self.latest_acked_outgoing_sequence = ack;
        self.latest_acked_outgoing_bits = ack_bits;
    }
    // Older-or-equal acks are dropped — we keep the freshest pair.
}

/// Endpoint equality: hash by `(host_addr, host_port)`. We don't
/// take the `_pad` field into account because it's reserved
/// padding (CLAUDE rule 21 — set to zero on construction, never
/// read at the syscall edge).
///
/// `inline` because the connection table's linear scan calls this
/// in a hot loop bounded by `MAX_NET_CONNECTIONS = 32`.
pub inline fn connectionEndpointEquals(
    a: socket.Endpoint,
    b: socket.Endpoint,
) bool {
    // A pure, total comparator: every input is valid and `_pad` is
    // deliberately excluded (the test below feeds a non-zero pad to
    // prove it). There is no precondition to assert here, so this
    // leaf intentionally sits under the rule-3 floor rather than
    // carry a contract-contradicting `_pad == 0` check.
    return a.host_addr == b.host_addr and a.host_port == b.host_port;
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "Connection size pinned at 44 bytes (auto-layout, see comptime block above)" {
    try testing.expectEqual(@as(usize, 44), @sizeOf(Connection));
}

test "connectionReset puts a freshly-zeroed slot into the invalid state" {
    var c: Connection = undefined;
    connectionReset(&c);
    try testing.expectEqual(ConnectionState.invalid, c.state);
    try testing.expectEqual(@as(u32, 0), c.outgoing_sequence);
    try testing.expectEqual(@as(u32, 0), c.latest_acked_outgoing_sequence);
    try testing.expectEqual(@as(u32, 0), c.latest_acked_outgoing_bits);
    try testing.expectEqual(false, c.latest_acked_received_anything);
    try testing.expectEqual(@as(u32, 0), c.endpoint.host_addr);
    try testing.expectEqual(@as(u16, 0), c.endpoint.host_port);
    try testing.expectEqual(false, c.ack_tracker.received_anything);
}

test "connectionReset is idempotent" {
    var c: Connection = undefined;
    connectionReset(&c);
    connectionReset(&c);
    try testing.expectEqual(ConnectionState.invalid, c.state);
}

test "connectionInit transitions invalid -> pending and pins the endpoint" {
    var c: Connection = undefined;
    connectionReset(&c);

    const peer = socket.Endpoint{
        .host_addr = 0x7F000001,
        .host_port = 27015,
        ._pad = 0,
    };
    connectionInit(&c, peer, 100);

    try testing.expectEqual(ConnectionState.pending, c.state);
    try testing.expectEqual(@as(u32, 0x7F000001), c.endpoint.host_addr);
    try testing.expectEqual(@as(u16, 27015), c.endpoint.host_port);
    try testing.expectEqual(@as(u32, 100), c.last_recv_tick);
    try testing.expectEqual(@as(u32, 100), c.last_send_tick);
    try testing.expectEqual(@as(u32, 0), c.outgoing_sequence);
    // The ack_tracker is reset by connectionInit -> connectionReset.
    try testing.expectEqual(false, c.ack_tracker.received_anything);
}

test "connectionInit can recycle a disconnected slot" {
    var c: Connection = undefined;
    connectionReset(&c);
    const first = socket.Endpoint{ .host_addr = 0x0A000001, .host_port = 1234, ._pad = 0 };
    connectionInit(&c, first, 50);
    // Simulate a disconnect.
    c.state = .disconnected;
    c.outgoing_sequence = 9999;

    const second = socket.Endpoint{ .host_addr = 0x0A000002, .host_port = 5678, ._pad = 0 };
    connectionInit(&c, second, 200);

    try testing.expectEqual(ConnectionState.pending, c.state);
    try testing.expectEqual(@as(u32, 0x0A000002), c.endpoint.host_addr);
    try testing.expectEqual(@as(u16, 5678), c.endpoint.host_port);
    // outgoing_sequence reset to 0; sequence numbers don't carry
    // across a recycle (the peer is a different host).
    try testing.expectEqual(@as(u32, 0), c.outgoing_sequence);
    try testing.expectEqual(@as(u32, 200), c.last_recv_tick);
}

test "connectionAbsorbAckPair: first ack pair seen wins unconditionally" {
    var c: Connection = undefined;
    connectionReset(&c);
    const peer = socket.Endpoint{ .host_addr = 0x7F000001, .host_port = 1, ._pad = 0 };
    connectionInit(&c, peer, 0);

    connectionAbsorbAckPair(&c, 42, 0xDEAD_BEEF);
    try testing.expectEqual(true, c.latest_acked_received_anything);
    try testing.expectEqual(@as(u32, 42), c.latest_acked_outgoing_sequence);
    try testing.expectEqual(@as(u32, 0xDEAD_BEEF), c.latest_acked_outgoing_bits);
}

test "connectionAbsorbAckPair: keeps the freshest ack" {
    var c: Connection = undefined;
    connectionReset(&c);
    const peer = socket.Endpoint{ .host_addr = 0x7F000001, .host_port = 1, ._pad = 0 };
    connectionInit(&c, peer, 0);

    connectionAbsorbAckPair(&c, 100, 0x0000_0001);
    connectionAbsorbAckPair(&c, 200, 0x0000_00FF); // newer
    try testing.expectEqual(@as(u32, 200), c.latest_acked_outgoing_sequence);
    try testing.expectEqual(@as(u32, 0x0000_00FF), c.latest_acked_outgoing_bits);

    // Older ack does not roll back state (out-of-order delivery).
    connectionAbsorbAckPair(&c, 150, 0xFFFF_FFFF);
    try testing.expectEqual(@as(u32, 200), c.latest_acked_outgoing_sequence);
    try testing.expectEqual(@as(u32, 0x0000_00FF), c.latest_acked_outgoing_bits);

    // Duplicate ack (==latest) is also a no-op.
    connectionAbsorbAckPair(&c, 200, 0x1111_1111);
    try testing.expectEqual(@as(u32, 0x0000_00FF), c.latest_acked_outgoing_bits);
}

test "connectionAbsorbAckPair: handles wrap across the u32 boundary" {
    var c: Connection = undefined;
    connectionReset(&c);
    const peer = socket.Endpoint{ .host_addr = 0x7F000001, .host_port = 1, ._pad = 0 };
    connectionInit(&c, peer, 0);

    // Latest seen near the top of the u32 range.
    connectionAbsorbAckPair(&c, 0xFFFF_FFF0, 0xAAAA_AAAA);
    // A newer sequence wraps past zero.
    connectionAbsorbAckPair(&c, 0x0000_0005, 0x5555_5555);
    try testing.expectEqual(@as(u32, 0x0000_0005), c.latest_acked_outgoing_sequence);
    try testing.expectEqual(@as(u32, 0x5555_5555), c.latest_acked_outgoing_bits);
}

test "connectionEndpointEquals: same addr+port, padding ignored" {
    const a = socket.Endpoint{ .host_addr = 0x0A000001, .host_port = 27015, ._pad = 0 };
    const b = socket.Endpoint{ .host_addr = 0x0A000001, .host_port = 27015, ._pad = 0xBEEF };
    try testing.expectEqual(true, connectionEndpointEquals(a, b));
}

test "connectionEndpointEquals: different port -> not equal" {
    const a = socket.Endpoint{ .host_addr = 0x0A000001, .host_port = 27015, ._pad = 0 };
    const b = socket.Endpoint{ .host_addr = 0x0A000001, .host_port = 27016, ._pad = 0 };
    try testing.expectEqual(false, connectionEndpointEquals(a, b));
}

test "connectionEndpointEquals: different host_addr -> not equal" {
    const a = socket.Endpoint{ .host_addr = 0x0A000001, .host_port = 27015, ._pad = 0 };
    const b = socket.Endpoint{ .host_addr = 0x0A000002, .host_port = 27015, ._pad = 0 };
    try testing.expectEqual(false, connectionEndpointEquals(a, b));
}
