//! Wire packet header + reliable-ack book-keeping — Phase 8 Pass 8.1.
//!
//! What this module owns
//! ---------------------
//! * The 24-byte UDP packet header that precedes every payload on
//!   the wire (`Header` / `serializeHeader` / `deserializeHeader`).
//! * The `PacketType` discriminator that tells the receiver how to
//!   interpret the bytes after the header.
//! * The Glenn-Fiedler reliable-ack scheme (`AckTracker`): a 32-bit
//!   rolling bitmask that lets the peer learn which of the most
//!   recent 33 of our sends made it (the ack field + 32 bits before
//!   it).
//! * Wrap-aware sequence compare (`sequenceGreaterThan`) — the one
//!   primitive every other ack helper builds on.
//!
//! What this module does NOT own
//! -----------------------------
//! * The socket layer — that's `platform/socket.zig`. Packet bytes
//!   are produced here, sent there.
//! * Per-peer connection state (RTT, last-recv timestamp, peer
//!   endpoint). Phase 8.2's `net/connection.zig` will own that
//!   on top of an `AckTracker` per connection.
//! * Snapshot / input payload encoding. Phase 8.2 (snapshot) and
//!   Phase 8.4 (input commands) own those wire formats.
//!
//! Wire byte order: native little-endian
//! -------------------------------------
//! Both client and server are arm64 macOS in v1, both little-endian.
//! Pinning the wire to native order means the header serialise/
//! deserialise is a single 24-byte memcpy with no per-field
//! byte-swap. The kernel's `htons`/`htonl` calls in `socket.zig`
//! still byte-swap port and address into network order — that's
//! the BSD-ABI requirement, separate from our payload's byte order.
//!
//! A future Linux/x86_64 server would still be little-endian, so
//! this assumption holds for any plausible port. A big-endian
//! port (e.g. AIX/POWER) would have to byte-swap explicitly; the
//! `comptime` assert below catches the silent-misuse path.
//!
//! Determinism
//! -----------
//! Header serialisation is byte-deterministic: the same `Header`
//! struct produces the same 24-byte wire image on every host of
//! the same endianness. Phase 8's net-reconciliation path depends
//! on this — a header byte drift would desync ack tracking on
//! every connected client.
//!
//! References
//! ----------
//! * Glenn Fiedler, "Reliability and Flow Control" (2008) —
//!   gafferongames.com/post/reliability_ordering_and_congestion_avoidance_over_udp/
//!   The 32-bit ack-bitfield scheme is canonical and what every
//!   modern Quake-style netcode uses.
//! * Quake 3 source — `net_chan.c`'s `Netchan_Process` is the
//!   industrial reference for the same idea with a 32-bit ack.

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

const limits = @import("../limits.zig");

comptime {
    // Wire format is native little-endian — see module doc.
    assert(builtin.cpu.arch.endian() == .little);
}

// =============================================================================
// Protocol id
// =============================================================================

/// 4-byte magic that prefixes every packet. Lets a recvfrom that
/// somehow caught a stray broadcast / port-scan probe drop the
/// packet without misinterpreting random bytes as a sequence.
///
/// "GE3D" = `0x4445_3347` little-endian. Pinned for the lifetime
/// of the protocol — any change is a major version bump and would
/// break field-deployed clients (none are shipped yet, but the discipline is correct).
pub const PROTOCOL_ID: u32 = (@as(u32, 'G')) |
    (@as(u32, 'E') << 8) |
    (@as(u32, '3') << 16) |
    (@as(u32, 'D') << 24);

comptime {
    // Pinned bytewise — change is a major-version event.
    assert(PROTOCOL_ID == 0x44_33_45_47);
}

// =============================================================================
// Packet types
// =============================================================================

/// Top-level packet discriminator. The receiver branches on this
/// before parsing the payload. `u8` because we have plenty of
/// header headroom and `u8` makes the wire byte position explicit.
///
/// CLAUDE rule 9: nouns over participles. `Snapshot` not "Snapshotting".
pub const PacketType = enum(u8) {
    /// Reserved sentinel — a zero `packet_type` byte is always a
    /// drop. Catches uninitialised buffers, padding bleed, and
    /// stray 0-byte UDP datagrams that the kernel can deliver if
    /// a peer sent an empty `sendto`.
    invalid = 0,

    /// Client → server, "I want to join". Payload: which versions the client
    /// plays with (`core/version.zig`). It was empty before there were any.
    handshake_request = 1,

    /// Server → client, "Welcome, your client_id is N". Payload:
    /// see `handshake.HandshakeResponse`.
    handshake_response = 2,

    /// Client → server, "I'm leaving cleanly". Payload: empty.
    /// The server still drops the connection on inactivity even
    /// without this — disconnect packets are a politeness, not a
    /// correctness requirement.
    disconnect = 3,

    /// Client → server, predicted input command for tick N.
    /// Payload: phase-8.4 input command struct. Sent on every
    /// client tick, includes wish_dir + look angles + button
    /// bitmask + the predicted tick number.
    input = 4,

    /// Server → client, world snapshot for tick N (delta-encoded
    /// against the last acked baseline). Payload: phase-8.3
    /// snapshot delta blob.
    snapshot = 5,

    /// Either direction, latency probe. Payload: empty (the
    /// header's `tick` field doubles as the ping id — the peer
    /// echoes it in a `pong`).
    ping = 6,

    /// Either direction, latency response. Payload: empty.
    pong = 7,

    /// Anyone → server, "which map do you play?". Payload: `CARD_BYTES` of
    /// padding. Asking does not join (`map_card.zig`).
    map_request = 8,

    /// Server → whoever asked. Payload: a `map_card.MapCard`.
    map_response = 9,
};

// =============================================================================
// Header
// =============================================================================

/// 24-byte fixed-layout packet header. Every UDP datagram on the
/// wire begins with these bytes, in this order.
///
/// Layout (offsets relative to start of UDP payload):
///
///     offset  size  field
///       0      4    protocol_id   u32 (on the wire: checksum, see below)
///       4      4    sequence      u32  (sender's local seq)
///       8      4    ack           u32  (latest seq from peer we've seen)
///      12      4    ack_bits      u32  (rolling 32-bit ack mask)
///      16      4    tick          u32  (sim tick this packet refers to)
///      20      1    packet_type   u8   (PacketType discriminator)
///      21      1    _pad0         u8   (always 0)
///      22      2    payload_size  u16  (bytes following header)
///
/// The first four bytes on the wire are not the protocol id itself but a
/// checksum of everything after them, seeded with it. A stray packet fails
/// that check as surely as it failed the id, and so does a damaged one.
/// UDP's own checksum is 16 bits and misses one damaged packet in 65,536.
/// One is enough: a flipped bit in a position reads as a real position,
/// and later deltas build on it.
///
/// CLAUDE rule 21: `_pad0` is explicit so a future field addition
/// has an obvious place to land instead of growing the header
/// silently.
pub const Header = extern struct {
    protocol_id: u32,
    sequence: u32,
    ack: u32,
    ack_bits: u32,
    tick: u32,
    packet_type: u8,
    _pad0: u8 = 0,
    payload_size: u16,
};

pub const HEADER_BYTES: u32 = @sizeOf(Header);

/// The header of a packet that belongs to no connection, so there is nothing
/// to count or acknowledge.
pub fn looseHeader(kind: PacketType, payload_bytes: u16) Header {
    // A `handshake_response` without a connection turns somebody away.
    assert(kind == .map_request or kind == .map_response or kind == .handshake_response);
    return .{
        .protocol_id = PROTOCOL_ID,
        .sequence = 0,
        .ack = 0,
        .ack_bits = 0,
        .tick = 0,
        .packet_type = @backingInt(kind),
        ._pad0 = 0,
        .payload_size = payload_bytes,
    };
}

comptime {
    // Pinned size — Phase 8.2 ties payload-size budgeting to this
    // exact value. A silent layout change would desync server and
    // client by exactly the drift amount, and the symptom (every
    // packet's first sequence appearing in the ack field) is
    // hard to debug from the wire alone.
    assert(@sizeOf(Header) == 24);
    assert(@alignOf(Header) == 4);
    // Field offsets — pinned because the wire is positional.
    // CLAUDE rule 21: assert each offset on its own line so a
    // future regression trips the right one.
    assert(@offsetOf(Header, "protocol_id") == 0);
    assert(@offsetOf(Header, "sequence") == 4);
    assert(@offsetOf(Header, "ack") == 8);
    assert(@offsetOf(Header, "ack_bits") == 12);
    assert(@offsetOf(Header, "tick") == 16);
    assert(@offsetOf(Header, "packet_type") == 20);
    assert(@offsetOf(Header, "_pad0") == 21);
    assert(@offsetOf(Header, "payload_size") == 22);
}

// =============================================================================
// Serialise / deserialise
// =============================================================================

pub const DeserializeError = error{
    BufferTooShort,
    BadProtocolId,
    BadPacketType,
    PayloadSizeMismatch,
};

/// Write `header` and `payload` into `out` as one contiguous
/// `HEADER_BYTES + payload.len` byte buffer. Returns the number
/// of bytes written.
///
/// `out` must have capacity ≥ `HEADER_BYTES + payload.len`. We
/// don't grow it — caller pre-sizes against `MAX_PACKET_BYTES`.
///
/// Why memcpy and not @ptrCast: the header struct is `extern`
/// with explicit padding, so the in-memory image already matches
/// the wire image bit-for-bit. `@memcpy` is the cleanest way to
/// say "treat this struct as bytes" without taking an aliasing
/// pointer. The compiler emits a single 24-byte copy under
/// ReleaseFast.
pub fn serializeHeader(
    header: Header,
    payload: []const u8,
    out: []u8,
) u32 {
    assert(payload.len <= limits.MAX_PACKET_PAYLOAD_BYTES);
    assert(out.len >= HEADER_BYTES + payload.len);
    assert(header.protocol_id == PROTOCOL_ID);
    // CLAUDE rule 21 (buffer bleeds): `_pad0` must be zero on
    // the wire. We don't trust the caller to have constructed a
    // zero-padded header; assert it here instead of patching the
    // bytes silently.
    assert(header._pad0 == 0);
    // Payload size on the wire matches the actual payload length.
    assert(@as(u32, header.payload_size) == @as(u32, @intCast(payload.len)));

    const header_bytes = std.mem.asBytes(&header);
    @memcpy(out[0..HEADER_BYTES], header_bytes);
    if (payload.len > 0) {
        @memcpy(out[HEADER_BYTES..][0..payload.len], payload);
    }
    const written = HEADER_BYTES + @as(u32, @intCast(payload.len));
    std.mem.writeInt(u32, out[0..4], checksum(out[4..written]), .little);
    return written;
}

/// Over a packet's bytes after the checksum itself. Fast enough to ignore:
/// a full packet takes well under a microsecond.
fn checksum(bytes: []const u8) u32 {
    assert(bytes.len >= HEADER_BYTES - 4);
    assert(bytes.len <= limits.MAX_PACKET_BYTES);
    return @truncate(std.hash.XxHash3.hash(PROTOCOL_ID, bytes));
}

/// Parsed packet view. `payload` is a slice into the original
/// buffer — caller owns the lifetime.
pub const ParsedPacket = struct {
    header: Header,
    payload: []const u8,
};

/// Parse a wire buffer into a `Header` + payload slice. Returns
/// errors for the four canonical malformed cases:
///
///   * `BufferTooShort`: fewer than 24 bytes — can't even read
///     the header. Drop and increment a counter.
///   * `BadProtocolId`: the checksum doesn't match. Either a stray
///     packet (port scan, foreign protocol on the same port) or one
///     of ours that was damaged on the way.
///   * `BadPacketType`: header parsed, magic matched, but the
///     `packet_type` byte is not a known enum value. Either a
///     version skew (peer is on a newer protocol) or corruption.
///   * `PayloadSizeMismatch`: header's `payload_size` says N
///     bytes follow, but the buffer doesn't carry N bytes. UDP
///     datagrams are atomic — a partial datagram is a kernel-
///     level corruption we never expect, but assert defensively.
///
/// CLAUDE rule 17: every malformed-input branch is explicit.
/// Phase 8.2 increments per-error counters so a packet flood
/// of one type narrows quickly during a debug session.
pub fn deserializeHeader(buffer: []const u8) DeserializeError!ParsedPacket {
    assert(buffer.len <= limits.NETWORK_MTU);

    if (buffer.len < HEADER_BYTES) return DeserializeError.BufferTooShort;

    var header: Header = undefined;
    const header_bytes = std.mem.asBytes(&header);
    @memcpy(header_bytes, buffer[0..HEADER_BYTES]);

    // Longer than anything we send, so not ours.
    if (buffer.len > limits.MAX_PACKET_BYTES) return DeserializeError.BadProtocolId;
    if (header.protocol_id != checksum(buffer[4..])) return DeserializeError.BadProtocolId;
    header.protocol_id = PROTOCOL_ID;

    // Validate `packet_type` against the enum without taking a
    // hard cast (which would silently wrap an out-of-range byte
    // into the highest known variant).
    const valid_type = switch (header.packet_type) {
        @backingInt(PacketType.invalid),
        @backingInt(PacketType.handshake_request),
        @backingInt(PacketType.handshake_response),
        @backingInt(PacketType.disconnect),
        @backingInt(PacketType.input),
        @backingInt(PacketType.snapshot),
        @backingInt(PacketType.ping),
        @backingInt(PacketType.pong),
        @backingInt(PacketType.map_request),
        @backingInt(PacketType.map_response),
        => true,
        else => false,
    };
    if (!valid_type) return DeserializeError.BadPacketType;

    const expected_total: u32 = HEADER_BYTES + @as(u32, header.payload_size);
    if (buffer.len != @as(usize, expected_total)) {
        return DeserializeError.PayloadSizeMismatch;
    }

    return .{
        .header = header,
        .payload = buffer[HEADER_BYTES..expected_total],
    };
}

/// Convenience: read the `PacketType` enum from a successfully
/// validated header. Returns the enum value; the byte is already
/// known to be a valid variant by the time this is called.
pub fn typeOf(header: Header) PacketType {
    // Pre: header has passed `deserializeHeader` validation, so
    // the byte maps cleanly onto the enum. Assert it here to pair
    // that validation (CLAUDE rule 3/11) — an unchecked
    // `@enumFromInt` on an out-of-range byte is illegal behaviour
    // under ReleaseFast. `map_response` is the highest variant.
    assert(header.packet_type <= @backingInt(PacketType.map_response));
    return @fromBackingInt(@intCast(header.packet_type));
}

// =============================================================================
// Wrap-aware sequence comparison
// =============================================================================

/// Returns true iff `a` is "later" than `b` on a circular u32
/// number line. Standard form using a signed-diff trick: the
/// 32-bit subtraction wraps modulo 2^32, and reinterpreting the
/// result as `i32` gives a value in [-2^31, 2^31) that's positive
/// exactly when `a` is the more recent of the two.
///
/// This is the one primitive every ack helper depends on. Bug
/// here means every ack is wrong.
///
/// CLAUDE rule 5: 4 lines.
pub fn sequenceGreaterThan(a: u32, b: u32) bool {
    // Modular subtraction in u32, then signed reinterpret.
    const diff_unsigned: u32 = a -% b;
    const diff_signed: i32 = @bitCast(diff_unsigned);
    return diff_signed > 0;
}

// =============================================================================
// Ack tracker (Glenn-Fiedler 32-bit bitmask)
// =============================================================================

/// 32-bit window — `ack_bits` is `u32`, so we can confirm at most
/// 33 sequences (the `ack` itself + 32 bits before it). Pinned
/// here so `ackTrackerOnReceive` knows when to drop a too-old
/// packet's ack record. Module-private: only the ack tracker
/// reads it (CLAUDE rule 10).
const ACK_WINDOW: u32 = 32;

/// Tracks "which of my peer's sends have arrived" for one peer.
/// Updated on every received packet via `onReceive`; queried by
/// the send path to fill in the `ack` and `ack_bits` of outgoing
/// packets via `latestAckPair`.
///
/// Initial state: `latest_remote_sequence = 0xFFFFFFFF` (the
/// sentinel meaning "never received a packet"), `ack_bits = 0`.
/// The first received packet bypasses the `sequenceGreaterThan`
/// branch via `received_anything = false`.
pub const AckTracker = struct {
    /// Highest remote sequence we've seen so far. The sentinel
    /// `0xFFFFFFFF` paired with `received_anything == false`
    /// represents "no packets yet".
    latest_remote_sequence: u32,
    /// Bit `i` is set iff remote sequence `latest_remote_sequence
    /// - i - 1` was received. Bit 0 = the sequence immediately
    /// before `latest`; bit 31 = the sequence 32 before `latest`.
    ack_bits: u32,
    /// Have we received any packet from this peer? Distinguishes
    /// the initial state from a wrapped-around `latest = 0`.
    received_anything: bool,
};

/// Initialise an `AckTracker` to the "never received" state.
/// Idempotent — safe to call on a tracker mid-life as a reset.
pub fn ackTrackerInit(self: *AckTracker) void {
    self.latest_remote_sequence = 0;
    self.ack_bits = 0;
    self.received_anything = false;
    // Two assertions per CLAUDE rule 3.
    assert(self.ack_bits == 0);
    assert(self.received_anything == false);
}

/// Record receipt of a remote sequence. Updates `latest_remote_sequence`
/// and `ack_bits` per the standard scheme (Glenn Fiedler 2008).
///
/// The three branches (CLAUDE rule 6 — explicit control flow):
///
///   * First packet ever — record it as the new latest, no bits set.
///   * Newer than latest — shift the old bits left by `diff`,
///     mark the previous latest as received (bit `diff - 1`),
///     set new latest.
///   * Older than latest — set the appropriate bit if the gap is
///     within the 32-bit window; else drop the ack record (the
///     packet is still "received" semantically, just not
///     reportable in our 32-bit window).
///
/// Duplicate sequences (a == latest after we've already received)
/// fall into the "older or equal, gap = 0, bit_index = -1" case
/// which we early-out — the packet was already acked, no
/// additional bookkeeping needed. Phase 8.2 handles the duplicate
/// detection at the connection layer (the producer drops the
/// payload), this layer just keeps the ack window correct.
///
/// CLAUDE rule 5: 30 lines of body.
pub fn ackTrackerOnReceive(self: *AckTracker, remote_sequence: u32) void {
    if (!self.received_anything) {
        self.latest_remote_sequence = remote_sequence;
        self.ack_bits = 0;
        self.received_anything = true;
        return;
    }

    if (sequenceGreaterThan(remote_sequence, self.latest_remote_sequence)) {
        // Newer: shift old bits left by gap, mark old latest.
        const diff: u32 = remote_sequence -% self.latest_remote_sequence;
        // CLAUDE rule 4: diff must be > 0 here per the
        // sequenceGreaterThan precondition.
        assert(diff > 0);

        if (diff >= ACK_WINDOW) {
            // The old window is entirely outside the new window —
            // every previously-tracked bit falls off the left edge.
            // Set ack_bits to mark only "the old latest is now
            // outside the window", which means zero new bits.
            self.ack_bits = 0;
        } else {
            const shift: u5 = @intCast(diff);
            // Shift the bitmask left, then set bit (diff - 1) to
            // mark the *old* latest as received.
            self.ack_bits = self.ack_bits << shift;
            const old_latest_bit: u5 = @intCast(diff - 1);
            self.ack_bits |= (@as(u32, 1) << old_latest_bit);
        }
        self.latest_remote_sequence = remote_sequence;
        return;
    }

    // Older or equal. Compute how far back this sequence is.
    const gap: u32 = self.latest_remote_sequence -% remote_sequence;
    // gap == 0 means duplicate (remote_sequence == latest); already
    // implicitly acked, nothing to do.
    if (gap == 0) return;
    // gap > ACK_WINDOW means the sequence is older than our 32-bit
    // window; we received it, but can't represent the ack.
    if (gap > ACK_WINDOW) return;

    // Bit index is gap - 1.
    assert(gap >= 1);
    assert(gap <= ACK_WINDOW);
    const bit: u5 = @intCast(gap - 1);
    self.ack_bits |= (@as(u32, 1) << bit);
}

/// The (ack, ack_bits) pair to write into the *next* outgoing
/// packet to the same peer. If we haven't received anything yet,
/// `ack` is the sentinel — peer will see it and ignore the field.
pub const AckPair = struct {
    ack: u32,
    ack_bits: u32,
};

pub fn ackTrackerLatestAckPair(self: *const AckTracker) AckPair {
    // Two assertions per CLAUDE rule 3: `received_anything`
    // gates the meaningfulness of `latest_remote_sequence`, and
    // bits-without-anything-received is impossible.
    if (!self.received_anything) {
        assert(self.ack_bits == 0);
        return .{ .ack = 0, .ack_bits = 0 };
    }
    return .{
        .ack = self.latest_remote_sequence,
        .ack_bits = self.ack_bits,
    };
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "Header is 24 bytes with correct field offsets" {
    try testing.expectEqual(@as(u32, 24), HEADER_BYTES);
    try testing.expectEqual(@as(usize, 0), @offsetOf(Header, "protocol_id"));
    try testing.expectEqual(@as(usize, 22), @offsetOf(Header, "payload_size"));
}

test "PROTOCOL_ID encodes 'GE3D' little-endian" {
    // First byte on the wire is 'G' = 0x47.
    const bytes = std.mem.asBytes(&PROTOCOL_ID);
    try testing.expectEqual(@as(u8, 'G'), bytes[0]);
    try testing.expectEqual(@as(u8, 'E'), bytes[1]);
    try testing.expectEqual(@as(u8, '3'), bytes[2]);
    try testing.expectEqual(@as(u8, 'D'), bytes[3]);
}

test "serialise/deserialise round-trip with empty payload (handshake_request)" {
    const original: Header = .{
        .protocol_id = PROTOCOL_ID,
        .sequence = 42,
        .ack = 0,
        .ack_bits = 0,
        .tick = 1024,
        .packet_type = @backingInt(PacketType.handshake_request),
        .payload_size = 0,
    };
    var buf: [HEADER_BYTES]u8 = undefined;
    const written = serializeHeader(original, &.{}, buf[0..]);
    try testing.expectEqual(HEADER_BYTES, written);

    const parsed = try deserializeHeader(buf[0..written]);
    try testing.expectEqual(original.sequence, parsed.header.sequence);
    try testing.expectEqual(original.tick, parsed.header.tick);
    try testing.expectEqual(@as(usize, 0), parsed.payload.len);
    try testing.expectEqual(PacketType.handshake_request, typeOf(parsed.header));
}

test "serialise/deserialise round-trip with non-empty payload" {
    const payload = "hello-world-payload";
    const original: Header = .{
        .protocol_id = PROTOCOL_ID,
        .sequence = 7,
        .ack = 6,
        .ack_bits = 0xDEAD_BEEF,
        .tick = 256,
        .packet_type = @backingInt(PacketType.snapshot),
        .payload_size = @intCast(payload.len),
    };
    var buf: [HEADER_BYTES + 64]u8 = undefined;
    const written = serializeHeader(original, payload, buf[0..]);
    try testing.expectEqual(HEADER_BYTES + payload.len, written);

    const parsed = try deserializeHeader(buf[0..written]);
    try testing.expectEqualSlices(u8, payload, parsed.payload);
    try testing.expectEqual(@as(u32, 0xDEAD_BEEF), parsed.header.ack_bits);
}

test "deserialise fails on too-short buffer" {
    var buf: [10]u8 = @splat(0);
    try testing.expectError(DeserializeError.BufferTooShort, deserializeHeader(buf[0..]));
}

test "deserialise fails on bad protocol id" {
    var buf: [HEADER_BYTES]u8 = @splat(0);
    // Header is all zeroes -> protocol_id is zero, not PROTOCOL_ID.
    try testing.expectError(DeserializeError.BadProtocolId, deserializeHeader(buf[0..]));
}

test "deserialise refuses a packet with any one bit flipped" {
    const payload = "position";
    const header: Header = .{
        .protocol_id = PROTOCOL_ID,
        .sequence = 7,
        .ack = 6,
        .ack_bits = 5,
        .tick = 256,
        .packet_type = @backingInt(PacketType.snapshot),
        .payload_size = payload.len,
    };
    var buf: [HEADER_BYTES + payload.len]u8 = undefined;
    _ = serializeHeader(header, payload, &buf);
    for (0..buf.len * 8) |bit| {
        const mask = @as(u8, 1) << @intCast(bit % 8);
        buf[bit / 8] ^= mask;
        try testing.expectError(DeserializeError.BadProtocolId, deserializeHeader(&buf));
        buf[bit / 8] ^= mask;
    }
    _ = try deserializeHeader(&buf);
}

test "deserialise fails on unknown packet type" {
    const original: Header = .{
        .protocol_id = PROTOCOL_ID,
        .sequence = 0,
        .ack = 0,
        .ack_bits = 0,
        .tick = 0,
        .packet_type = 99,
        .payload_size = 0,
    };
    var buf: [HEADER_BYTES]u8 = undefined;
    _ = serializeHeader_unsafe(original, &.{}, buf[0..]);
    try testing.expectError(DeserializeError.BadPacketType, deserializeHeader(buf[0..]));
}

test "deserialise fails on payload size mismatch" {
    const original: Header = .{
        .protocol_id = PROTOCOL_ID,
        .sequence = 0,
        .ack = 0,
        .ack_bits = 0,
        .tick = 0,
        .packet_type = @backingInt(PacketType.ping),
        // Claims 100 bytes follow; we'll feed only the header.
        .payload_size = 100,
    };
    var buf: [HEADER_BYTES]u8 = undefined;
    _ = serializeHeader_unsafe(original, &.{}, buf[0..]);
    try testing.expectError(DeserializeError.PayloadSizeMismatch, deserializeHeader(buf[0..]));
}

/// Like `serializeHeader` but without the payload-size assertion.
/// Test-only: lets us craft deliberately malformed packets to feed
/// into `deserializeHeader`'s error paths without tripping a
/// debug-only assert.
fn serializeHeader_unsafe(header: Header, payload: []const u8, out: []u8) u32 {
    assert(out.len >= HEADER_BYTES + payload.len);
    const header_bytes = std.mem.asBytes(&header);
    @memcpy(out[0..HEADER_BYTES], header_bytes);
    if (payload.len > 0) @memcpy(out[HEADER_BYTES..][0..payload.len], payload);
    const written = HEADER_BYTES + @as(u32, @intCast(payload.len));
    std.mem.writeInt(u32, out[0..4], checksum(out[4..written]), .little);
    return written;
}

test "sequenceGreaterThan: simple in-range cases" {
    try testing.expect(sequenceGreaterThan(5, 4));
    try testing.expect(!sequenceGreaterThan(4, 5));
    try testing.expect(!sequenceGreaterThan(5, 5));
}

test "sequenceGreaterThan: wrap-around cases" {
    // 1 is "later than" 0xFFFFFFFE (we just wrapped through 0).
    try testing.expect(sequenceGreaterThan(1, 0xFFFFFFFE));
    try testing.expect(!sequenceGreaterThan(0xFFFFFFFE, 1));
    // 0 is "later than" 0xFFFFFFFF (immediate wrap).
    try testing.expect(sequenceGreaterThan(0, 0xFFFFFFFF));
    // Halfway boundary at 0x80000000. The signed-diff trick
    // treats values whose unsigned diff falls in (0, 2^31) as
    // "a is later than b". So:
    //   0 vs 0x7FFFFFFF: |diff| = 0x80000001, signed-diff = INT_MIN+1
    //                    < 0 -> 0 is OLDER, 0x7FFFFFFF is later.
    //   0 vs 0x80000000: signed-diff = INT_MIN -> NOT greater.
    //   0 vs 0x80000001: |diff| = 0x7FFFFFFF, signed-diff > 0 -> 0
    //                    IS later (we just wrapped past halfway).
    try testing.expect(!sequenceGreaterThan(0, 0x7FFFFFFF));
    try testing.expect(sequenceGreaterThan(0x7FFFFFFF, 0));
    try testing.expect(!sequenceGreaterThan(0, 0x80000000));
    try testing.expect(sequenceGreaterThan(0, 0x80000001));
}

test "AckTracker init: never-received state" {
    var tr: AckTracker = undefined;
    ackTrackerInit(&tr);
    try testing.expect(!tr.received_anything);
    try testing.expectEqual(@as(u32, 0), tr.ack_bits);

    const pair = ackTrackerLatestAckPair(&tr);
    try testing.expectEqual(@as(u32, 0), pair.ack);
    try testing.expectEqual(@as(u32, 0), pair.ack_bits);
}

test "AckTracker: first packet sets latest, leaves bits zero" {
    var tr: AckTracker = undefined;
    ackTrackerInit(&tr);
    ackTrackerOnReceive(&tr, 100);
    try testing.expect(tr.received_anything);
    try testing.expectEqual(@as(u32, 100), tr.latest_remote_sequence);
    try testing.expectEqual(@as(u32, 0), tr.ack_bits);
}

test "AckTracker: monotonic in-order receives mark each prior bit" {
    var tr: AckTracker = undefined;
    ackTrackerInit(&tr);
    ackTrackerOnReceive(&tr, 100);
    ackTrackerOnReceive(&tr, 101);
    // Latest is 101; bit 0 marks "100 received".
    try testing.expectEqual(@as(u32, 101), tr.latest_remote_sequence);
    try testing.expectEqual(@as(u32, 0b1), tr.ack_bits);

    ackTrackerOnReceive(&tr, 102);
    // Latest is 102; bit 0 marks 101, bit 1 marks 100.
    try testing.expectEqual(@as(u32, 102), tr.latest_remote_sequence);
    try testing.expectEqual(@as(u32, 0b11), tr.ack_bits);

    ackTrackerOnReceive(&tr, 103);
    // bit 0 = 102, bit 1 = 101, bit 2 = 100.
    try testing.expectEqual(@as(u32, 0b111), tr.ack_bits);
}

test "AckTracker: out-of-order older packet sets the right bit" {
    var tr: AckTracker = undefined;
    ackTrackerInit(&tr);
    ackTrackerOnReceive(&tr, 100);
    ackTrackerOnReceive(&tr, 105); // skip 101, 102, 103, 104
    // Latest = 105, bit 4 marks "100 received" (gap = 5, bit = 4).
    try testing.expectEqual(@as(u32, 105), tr.latest_remote_sequence);
    try testing.expectEqual(@as(u32, 1 << 4), tr.ack_bits);

    // Late delivery of 102. gap = 3, bit = 2.
    ackTrackerOnReceive(&tr, 102);
    try testing.expectEqual(@as(u32, (1 << 4) | (1 << 2)), tr.ack_bits);
}

test "AckTracker: skip larger than window resets bits" {
    var tr: AckTracker = undefined;
    ackTrackerInit(&tr);
    ackTrackerOnReceive(&tr, 100);
    ackTrackerOnReceive(&tr, 101);
    ackTrackerOnReceive(&tr, 102); // bits = 0b11
    // Now jump ahead by exactly ACK_WINDOW. 102 + 32 = 134.
    ackTrackerOnReceive(&tr, 134);
    // The old bits represented 100, 101 (2 bits set); with diff = 32
    // they all fall outside the new window. ack_bits resets to 0.
    try testing.expectEqual(@as(u32, 134), tr.latest_remote_sequence);
    try testing.expectEqual(@as(u32, 0), tr.ack_bits);
}

test "AckTracker: out-of-order older-than-window is silently dropped" {
    var tr: AckTracker = undefined;
    ackTrackerInit(&tr);
    ackTrackerOnReceive(&tr, 100);
    ackTrackerOnReceive(&tr, 200);
    // Late 100 + something — gap = 100 > 32, must not change bits.
    const before = tr.ack_bits;
    ackTrackerOnReceive(&tr, 50);
    try testing.expectEqual(before, tr.ack_bits);
}

test "AckTracker: duplicate (a == latest) is a no-op" {
    var tr: AckTracker = undefined;
    ackTrackerInit(&tr);
    ackTrackerOnReceive(&tr, 50);
    ackTrackerOnReceive(&tr, 50);
    try testing.expectEqual(@as(u32, 50), tr.latest_remote_sequence);
    try testing.expectEqual(@as(u32, 0), tr.ack_bits);
}

test "AckTracker: wrap-around across u32 boundary works" {
    var tr: AckTracker = undefined;
    ackTrackerInit(&tr);
    ackTrackerOnReceive(&tr, 0xFFFFFFFE);
    ackTrackerOnReceive(&tr, 0xFFFFFFFF);
    ackTrackerOnReceive(&tr, 0); // wrapped
    // After wrap: latest = 0, bit 0 = 0xFFFFFFFF, bit 1 = 0xFFFFFFFE.
    try testing.expectEqual(@as(u32, 0), tr.latest_remote_sequence);
    try testing.expectEqual(@as(u32, 0b11), tr.ack_bits);
}
