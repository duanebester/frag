//! Input packet wire format.
//!
//! Encodes a client's per-tick `FrameCommand` (`game/input_state.zig`)
//! into the 32-byte payload of a `PacketType.input` UDP datagram.
//! The header's `tick` field carries the *predicted* client tick the
//! input applies to; this module owns only the body.
//!
//! Scope
//! -----
//!   * Wire format for `FrameCommand`: 6 × f32 + 2 × u32, little-endian.
//!   * Pure functions — no allocator, no I/O, no state.
//!
//! The decoded command drives server-side input application, client
//! prediction + reconciliation, and lag-compensated hitscan rewind
//! (the `view_tick` field below feeds the rewind).
//!
//! Wire format (v1.1)
//! ------------------
//!
//! ```
//!   [ Header (24 B, packet.zig) ]
//!     ...
//!     tick           : u32   (predicted client tick)
//!     packet_type    : u8 = PacketType.input
//!     ...
//!
//!   [ Body (32 B, this module) ]
//!     move_forward   : f32   (-1, 0, +1 — strafe-cancelled by sim)
//!     move_right     : f32   (-1, 0, +1)
//!     jump           : f32   (0 or 1; one-shot impulse on rising edge)
//!     fire           : f32   (0 or 1)
//!     mouse_delta_x  : f32   (points; sim multiplies by sensitivity)
//!     mouse_delta_y  : f32   (points)
//!     view_tick      : u32   (Pass 8.7.7 — the server tick at which the client
//!                              was drawing the others when the input was
//!                              produced; 0 → "no rewind requested")
//!     melee          : u8    (0 or 1)
//!     weapon         : u8    (`WeaponKind`)
//!     grenade        : u8    (0 or 1)
//!     handling       : u8    (bit 0 reload, bit 1 suppressor)
//!
//!   [ Wish (1 B) ]
//!     side           : u8    (0 none, 1 west, 2 east)
//! ```
//!
//! Pass 8.7.7 changed the byte at offset 24 from a `f32` slot
//! (`_pad0`) to a `u32` slot (`view_tick`). The trailing pad, now the buttons,
//! likewise switched from `f32` to `u32` so the trailing 8 bytes
//! are uniformly integer-typed and the decoder doesn't need to
//! finite-check them. Total payload size is unchanged at 32 B,
//! and the first 24 bytes are identical to v1.0 — a v1.0 server
//! parsing a v1.1 packet would see the same six floats it always
//! saw and a previously-ignored "pad" value at offset 24,
//! which v1.0 also ignored. The version is bumped here in the
//! doc but no wire-version byte is added — the rewind is a
//! pure server-side capability and a v1.0 server that doesn't
//! understand `view_tick` simply degenerates to the pre-8.7.7
//! "no rewind" behaviour.
//!
//! Why a fixed 32-byte body (no change mask)
//! -----------------------------------------
//! `FrameCommand` is 32 bytes — *less than the 24-byte packet header*.
//! A change-mask scheme (à la `snapshot_delta.zig`) would shave at
//! most ~20 bytes per packet but cost ~80 lines of encoder/decoder
//! plus a comparison-with-previous-tick on the producer side. At
//! 128 Hz × 32 peers worst case (server-side decode of every peer's
//! input every tick) the wire budget is 32 × 32 × 128 ≈ 128 KiB/s
//! — well under the LAN budget even at 100% load. Fixed-size is
//! simpler, deterministic, and matches the 24-byte input-packet
//! pattern used by Quake 3's `usercmd_t`.
//!
//! Endianness
//! ----------
//! All eight fields are written as `u32` little-endian via
//! `@bitCast(f32 → u32)` + `std.mem.writeInt`. Bit-exact symmetric
//! decode. The engine runs aarch64 (LE), so this is a no-op on the
//! wire for current peers — keeping it explicit guards against any
//! future BE peer drift, same rationale as `snapshot_delta.zig`'s
//! wire-format doc.
//!
//! Determinism
//! -----------
//! Two senders encoding the same `FrameCommand` produce byte-
//! identical wire blobs. The encoder never inspects any state
//! outside its input — required for the Phase 8 predict/reconcile
//! flow (client and server must agree byte-for-byte on what the
//! client sent).
//!
//! Allocator: zero. Caller supplies the `out` buffer; encoder
//! refuses too-small with `error.BufferTooSmall`. CLAUDE rule 2.

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");
const packet = @import("packet.zig");
const input_state = @import("../game/input_state.zig");
const snapshot = @import("../core/snapshot.zig");
const teams = @import("../sim/teams.zig");

// =============================================================================
// Wire-format constants
// =============================================================================

/// Exact byte size of an encoded input packet body. Pinned at 32:
/// `@sizeOf(FrameCommand) == 32` (asserted in `input_state.zig`).
/// A future change to `FrameCommand`'s layout must bump this and
/// the comptime checks below.
pub const INPUT_PAYLOAD_BYTES: u32 = 32;

/// What a client sends: its command, then the side it wishes to be on. The
/// wish rides in every packet, so a lost one cannot lose it. It is no part of
/// the command, because prediction never needs it.
pub const PACKET_PAYLOAD_BYTES: u32 = INPUT_PAYLOAD_BYTES + 1;

pub fn encodeWish(wish: ?teams.Side) u8 {
    const side = wish orelse return 0;
    return 1 + @as(u8, @backingInt(side));
}

/// Any other value is no wish, so nothing here can be malformed.
pub fn decodeWish(byte: u8) ?teams.Side {
    return switch (byte) {
        1 => .west,
        2 => .east,
        else => null,
    };
}

comptime {
    // Two assertions per CLAUDE rule 3, each recording an
    // independent property of the wire-vs-source relationship.
    assert(@sizeOf(input_state.FrameCommand) == INPUT_PAYLOAD_BYTES);
    // 6 × f32 + 2 × u32 = 32 after Pass 8.7.7. Split from the
    // @sizeOf check so a future layout change that adds padding
    // doesn't silently pass.
    assert(INPUT_PAYLOAD_BYTES == 6 * @sizeOf(f32) + 2 * @sizeOf(u32));
    // Body fits inside the per-datagram budget once the wire
    // packet header is accounted for. Sourced from `limits.zig`
    // and `packet.zig` rather than bare literals so an MTU or
    // header-size change lights this up (CLAUDE rule 4/11).
    assert(PACKET_PAYLOAD_BYTES + packet.HEADER_BYTES <= limits.MAX_PACKET_BYTES);
}

// =============================================================================
// Errors
// =============================================================================

/// Decode-side errors. Encode has only `BufferTooSmall` (an
/// `assert` precondition on every internal caller, surfaced as a
/// typed error here so the call site can distinguish caller bug
/// from genuine wire-corruption).
pub const DecodeInputError = error{
    /// Payload was not exactly `INPUT_PAYLOAD_BYTES` bytes long.
    /// Decoder rejects both shorter and longer — fixed-size body
    /// has no future-extension story in v1 (CLAUDE rule 12,
    /// CLAUDE rule 16 always-say-why).
    PayloadSizeMismatch,
    /// At least one field decoded to a non-finite value (NaN or
    /// infinity). A well-behaved client never produces these; a
    /// malicious / corrupt packet would crash sim's integrators
    /// if we let it through. CLAUDE rule 17 (handle every error)
    /// + rule 11 (positive invariant: every field is finite).
    NonFiniteField,
    /// A field is finite but beyond what any client can produce. Sim
    /// asserts these ranges, so letting one through would crash the server.
    OutOfRangeField,
};

pub const EncodeInputError = error{
    /// `out.len < INPUT_PAYLOAD_BYTES`. Caller is expected to
    /// hand in `MAX_PACKET_PAYLOAD_BYTES`-sized buffers; this
    /// error indicates a programming bug, not a runtime
    /// condition.
    BufferTooSmall,
};

// =============================================================================
// Encode
// =============================================================================

/// Serialise `cmd` into `out`. Writes exactly `INPUT_PAYLOAD_BYTES`
/// bytes; returns that count for symmetry with the snapshot
/// delta encoder (`snapshot_delta.encodeDelta` does the same).
///
/// Field order is locked: forward, right, jump, fire, mouse_x,
/// mouse_y, view_tick, melee, weapon, grenade, handling. Changing the order would silently
/// break every deployed client — pinned by the test
/// `encode/decode round-trip` below plus the offset assertions
/// inside `writeFloat32`.
///
/// CLAUDE rule 5: 20 lines.
pub fn encodeInput(cmd: input_state.FrameCommand, out: []u8) EncodeInputError!u32 {
    if (out.len < INPUT_PAYLOAD_BYTES) return EncodeInputError.BufferTooSmall;
    assert(out.len >= INPUT_PAYLOAD_BYTES);

    writeFloat32(out, 0, cmd.move_forward);
    writeFloat32(out, 4, cmd.move_right);
    writeFloat32(out, 8, cmd.jump);
    writeFloat32(out, 12, cmd.fire);
    writeFloat32(out, 16, cmd.mouse_delta_x);
    writeFloat32(out, 20, cmd.mouse_delta_y);
    // Pass 8.7.7 — `view_tick` (u32) replaces the v1.0 `_pad0`
    // (f32) at offset 24. The server reads this on decode to
    // drive lag-comp rewind; a client that never decoded a
    // snapshot writes 0 here, which the server interprets as
    // "no rewind requested."
    writeU32(out, 24, cmd.view_tick);
    assert(cmd.melee <= 1);
    assert(cmd.grenade <= 1);
    out[28] = cmd.melee;
    out[29] = @backingInt(cmd.weapon);
    assert(cmd.handling._pad == 0);
    out[30] = cmd.grenade;
    out[31] = @bitCast(cmd.handling);

    return INPUT_PAYLOAD_BYTES;
}

// =============================================================================
// Decode
// =============================================================================

/// Parse a 32-byte input payload. Caller has already validated
/// the packet header — this just decodes the body and verifies
/// every field is finite (CLAUDE rule 11: positive invariant).
///
/// Rejected with `NonFiniteField` rather than clamped: clamping
/// would silently let a malicious client perturb sim state in
/// undefined ways. A rejected input drops to the floor and the
/// server falls back to "repeat the most recent valid input"
/// (sim policy, not this module's concern).
///
pub fn decodeInput(payload: []const u8) DecodeInputError!input_state.FrameCommand {
    if (payload.len != INPUT_PAYLOAD_BYTES) {
        return DecodeInputError.PayloadSizeMismatch;
    }
    assert(payload.len == INPUT_PAYLOAD_BYTES);

    const cmd: input_state.FrameCommand = .{
        .move_forward = readFloat32(payload, 0),
        .move_right = readFloat32(payload, 4),
        .jump = readFloat32(payload, 8),
        .fire = readFloat32(payload, 12),
        .mouse_delta_x = readFloat32(payload, 16),
        .mouse_delta_y = readFloat32(payload, 20),
        // Pass 8.7.7 — u32 at offset 24, replacing the v1.0 f32
        // pad. No finite-check needed (u32 admits no non-finite
        // values); the rewind path's window-clamp logic in Pass
        // 8.7.8 handles every legal value including 0.
        .view_tick = readU32(payload, 24),
        // Any other value means pressed, so nothing here can be malformed.
        .melee = @intFromBool(payload[28] != 0),
        // A newer client may know weapons this build does not.
        .weapon = std.enums.fromInt(snapshot.WeaponKind, payload[29]) orelse .rifle,
        .grenade = @intFromBool(payload[30] != 0),
        .handling = .{ .reload = payload[31] & 1 != 0, .suppressor = payload[31] & 2 != 0 },
    };

    // Validate every f32 field is finite. NaN propagation through
    // sim's integrators would corrupt every downstream tick;
    // catching it here is cheap. CLAUDE rule 11: split into
    // six checks so the failing field is identifiable by which
    // assertion fires under a debug build. `view_tick` and
    // the buttons are integers, so finiteness is structural, not runtime.
    if (!std.math.isFinite(cmd.move_forward)) return DecodeInputError.NonFiniteField;
    if (!std.math.isFinite(cmd.move_right)) return DecodeInputError.NonFiniteField;
    if (!std.math.isFinite(cmd.jump)) return DecodeInputError.NonFiniteField;
    if (!std.math.isFinite(cmd.fire)) return DecodeInputError.NonFiniteField;
    if (!std.math.isFinite(cmd.mouse_delta_x)) return DecodeInputError.NonFiniteField;
    if (!std.math.isFinite(cmd.mouse_delta_y)) return DecodeInputError.NonFiniteField;

    if (@abs(cmd.move_forward) > 1) return DecodeInputError.OutOfRangeField;
    if (@abs(cmd.move_right) > 1) return DecodeInputError.OutOfRangeField;
    if (cmd.jump < 0 or cmd.jump > 1) return DecodeInputError.OutOfRangeField;
    if (cmd.fire < 0 or cmd.fire > 1) return DecodeInputError.OutOfRangeField;
    if (@abs(cmd.mouse_delta_x) > limits.MAX_LOOK_POINTS_PER_TICK) return DecodeInputError.OutOfRangeField;
    if (@abs(cmd.mouse_delta_y) > limits.MAX_LOOK_POINTS_PER_TICK) return DecodeInputError.OutOfRangeField;

    return cmd;
}

// =============================================================================
// Helpers
// =============================================================================

/// Write `value` at `offset` as a little-endian `u32` via
/// `@bitCast`. Encoder-internal; pulled out so the offset
/// arithmetic lives in one place (CLAUDE rule 18 — show the
/// offsets, don't compute them at every call site).
inline fn writeFloat32(out: []u8, offset: u32, value: f32) void {
    assert(offset + 4 <= out.len);
    const bits: u32 = @bitCast(value);
    std.mem.writeInt(u32, out[offset..][0..4], bits, .little);
}

/// Inverse of `writeFloat32`. Reads 4 LE bytes at `offset` and
/// `@bitCast`s back to `f32`. The `NonFiniteField` check sits
/// in the caller, not here, so this helper stays a pure read.
inline fn readFloat32(payload: []const u8, offset: u32) f32 {
    assert(offset + 4 <= payload.len);
    const bits = std.mem.readInt(u32, payload[offset..][0..4], .little);
    return @bitCast(bits);
}

/// Pass 8.7.7 — write `value` at `offset` as a little-endian
/// `u32`. Symmetric with `writeFloat32` but without the
/// `@bitCast` since the field is already integer-typed.
/// Encoder-internal.
inline fn writeU32(out: []u8, offset: u32, value: u32) void {
    assert(offset + 4 <= out.len);
    std.mem.writeInt(u32, out[offset..][0..4], value, .little);
}

/// Pass 8.7.7 — inverse of `writeU32`. Reads 4 LE bytes at
/// `offset` and returns them as `u32`. Decoder-internal.
inline fn readU32(payload: []const u8, offset: u32) u32 {
    assert(offset + 4 <= payload.len);
    return std.mem.readInt(u32, payload[offset..][0..4], .little);
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "INPUT_PAYLOAD_BYTES == @sizeOf(FrameCommand)" {
    // Pinned by comptime above, but check at runtime too so the
    // size invariant is visible in the test summary. If this
    // ever fails, the wire format and the source struct have
    // drifted and the encoder will start emitting garbage.
    try testing.expectEqual(@as(usize, INPUT_PAYLOAD_BYTES), @sizeOf(input_state.FrameCommand));
}

test "encode/decode round-trip preserves every field bit-exactly" {
    // Goal: verify the wire format is symmetric and field-order
    // stable. A regression here would silently swap two fields
    // on every shipped client. Pass 8.7.7: `view_tick` joins the
    // round-trip surface.
    const original: input_state.FrameCommand = .{
        .move_forward = 0.75,
        .move_right = -0.5,
        .jump = 1.0,
        .fire = 0.0,
        .mouse_delta_x = 12.5,
        .mouse_delta_y = -3.25,
        .view_tick = 4242,
        .melee = 1,
        .weapon = .sniper,
        // Differs from its neighbour `grenade`, so a swap shows.
        .handling = .{ .suppressor = true },
    };

    var buf: [INPUT_PAYLOAD_BYTES]u8 = undefined;
    const written = try encodeInput(original, &buf);
    try testing.expectEqual(@as(u32, INPUT_PAYLOAD_BYTES), written);

    const decoded = try decodeInput(&buf);
    try testing.expectEqual(original.move_forward, decoded.move_forward);
    try testing.expectEqual(original.move_right, decoded.move_right);
    try testing.expectEqual(original.jump, decoded.jump);
    try testing.expectEqual(original.fire, decoded.fire);
    try testing.expectEqual(original.mouse_delta_x, decoded.mouse_delta_x);
    try testing.expectEqual(original.mouse_delta_y, decoded.mouse_delta_y);
    try testing.expectEqual(original.view_tick, decoded.view_tick);
    try testing.expectEqual(original.melee, decoded.melee);
    try testing.expectEqual(original.weapon, decoded.weapon);
    // A byte that names no weapon must not become an invalid enum.
    buf[29] = 200;
    try testing.expectEqual(.rifle, (try decodeInput(&buf)).weapon);
    try testing.expectEqual(original.grenade, decoded.grenade);
    try testing.expectEqual(original.handling, decoded.handling);
}

test "a wish for a side survives the wire, and nonsense is no wish" {
    for ([_]?teams.Side{ null, .west, .east }) |wish| {
        try testing.expectEqual(wish, decodeWish(encodeWish(wish)));
    }
    try testing.expectEqual(null, decodeWish(3));
    try testing.expectEqual(null, decodeWish(255));
}

test "encode writes exactly INPUT_PAYLOAD_BYTES into a larger buffer" {
    // The engine reuses a `MAX_PACKET_PAYLOAD_BYTES` buffer for
    // every encode; verify trailing bytes are left untouched so
    // a future "encode then append" pattern wouldn't accidentally
    // overwrite them. (Today there's no append, but the
    // discipline is good — CLAUDE rule 21.)
    var buf: [64]u8 = @splat(0xAA);
    const cmd = input_state.zero_command;
    const written = try encodeInput(cmd, &buf);
    try testing.expectEqual(@as(u32, INPUT_PAYLOAD_BYTES), written);
    // Trailing bytes (32..64) unchanged.
    for (buf[INPUT_PAYLOAD_BYTES..]) |b| {
        try testing.expectEqual(@as(u8, 0xAA), b);
    }
}

test "encode rejects too-small buffer" {
    // Buffer-too-small is a caller bug (the engine always passes
    // a MAX_PACKET_PAYLOAD_BYTES buffer) but we surface it as a
    // typed error rather than asserting, so a future debug
    // surface can attribute the cause without a panic.
    var buf: [16]u8 = undefined;
    const err = encodeInput(input_state.zero_command, &buf);
    try testing.expectError(EncodeInputError.BufferTooSmall, err);
}

test "decode rejects payload smaller than INPUT_PAYLOAD_BYTES" {
    // 31 bytes is one short — the most likely wire-corruption
    // case. Decoder must refuse rather than read uninitialised
    // memory.
    var buf: [31]u8 = @splat(0);
    const err = decodeInput(&buf);
    try testing.expectError(DecodeInputError.PayloadSizeMismatch, err);
}

test "decode rejects payload larger than INPUT_PAYLOAD_BYTES" {
    // 33 bytes is one over — the most likely future-extension
    // case. v1 has no extension story so we refuse; a future
    // major version bump would change `INPUT_PAYLOAD_BYTES` and
    // both sides simultaneously.
    var buf: [33]u8 = @splat(0);
    const err = decodeInput(&buf);
    try testing.expectError(DecodeInputError.PayloadSizeMismatch, err);
}

test "decode rejects NaN in any f32 field" {
    // Inject NaN into each f32 field slot in turn; decode must
    // reject every variant. This is what protects sim's
    // integrators from a malicious / corrupt client. Pass 8.7.7:
    // the `view_tick` (offset 24) and `melee` (offset 28) slots
    // are now u32, and a `0x7FC00000` bit pattern in either
    // decodes to a finite integer (2_143_289_344) — not a
    // NaN — so they are deliberately excluded from this scan.
    const fields: [6]u32 = .{ 0, 4, 8, 12, 16, 20 };
    for (fields) |field_offset| {
        var buf: [INPUT_PAYLOAD_BYTES]u8 = @splat(0);
        const nan_bits: u32 = 0x7FC00000; // canonical quiet NaN
        std.mem.writeInt(u32, buf[field_offset..][0..4], nan_bits, .little);
        const err = decodeInput(&buf);
        try testing.expectError(DecodeInputError.NonFiniteField, err);
    }
}

test "decode rejects +infinity in any f32 field" {
    // Same as NaN but with +inf. Sim's `velocity += inf * dt`
    // would saturate the integrator on the first frame and
    // teleport the player to the map's far corner. Same
    // exclusion as the NaN test: u32 fields (view_tick, melee)
    // can't be non-finite by construction.
    const fields: [6]u32 = .{ 0, 4, 8, 12, 16, 20 };
    for (fields) |field_offset| {
        var buf: [INPUT_PAYLOAD_BYTES]u8 = @splat(0);
        const inf_bits: u32 = 0x7F800000; // +inf
        std.mem.writeInt(u32, buf[field_offset..][0..4], inf_bits, .little);
        const err = decodeInput(&buf);
        try testing.expectError(DecodeInputError.NonFiniteField, err);
    }
}

test "decode rejects finite values no client can produce" {
    // One such packet used to stop the server: a look of a million points
    // turns further than `wrapYaw` can undo. Each field is tried just past
    // its limit, and at it.
    const look = limits.MAX_LOOK_POINTS_PER_TICK;
    const tops: [6]f32 = .{ 1, 1, 1, 1, look, look };
    for (tops, 0..) |top, field| {
        var buf: [INPUT_PAYLOAD_BYTES]u8 = @splat(0);
        const slot = buf[field * 4 ..][0..4];
        std.mem.writeInt(u32, slot, @bitCast(top), .little);
        _ = try decodeInput(&buf);
        std.mem.writeInt(u32, slot, @bitCast(std.math.nextAfter(f32, top, std.math.inf(f32))), .little);
        try testing.expectError(DecodeInputError.OutOfRangeField, decodeInput(&buf));
        std.mem.writeInt(u32, slot, @bitCast(@as(f32, -1.0e30)), .little);
        try testing.expectError(DecodeInputError.OutOfRangeField, decodeInput(&buf));
    }
}

test "decode accepts arbitrary u32 patterns in view_tick (Pass 8.7.7)" {
    // The lag-comp rewind path treats `view_tick` as an opaque
    // u32 — the firer's reported snapshot tick. Any 32-bit value
    // is legal here, including bit patterns that would have been
    // rejected as non-finite under the v1.0 f32 typing. This test
    // exercises 0 (the sentinel), maxInt(u32) (the rewind path's
    // far-future clamp target), and the NaN bit pattern (which
    // is a valid integer when typed as u32). CLAUDE rule 11:
    // positive form ("every legal u32 round-trips").
    const cases: [4]u32 = .{ 0, 1, std.math.maxInt(u32), 0x7FC00000 };
    for (cases) |view_tick| {
        const cmd: input_state.FrameCommand = .{
            .move_forward = 0,
            .move_right = 0,
            .jump = 0,
            .fire = 0,
            .mouse_delta_x = 0,
            .mouse_delta_y = 0,
            .view_tick = view_tick,
            .melee = 0,
        };
        var buf: [INPUT_PAYLOAD_BYTES]u8 = undefined;
        _ = try encodeInput(cmd, &buf);
        const decoded = try decodeInput(&buf);
        try testing.expectEqual(view_tick, decoded.view_tick);
    }
}

test "view_tick wire bytes are little-endian (Pass 8.7.7)" {
    // Pin the exact byte pattern at offset 24 so an endianness
    // flip in `writeU32` would fail loudly. 0x12345678 LE =
    // 0x78 0x56 0x34 0x12. Matches the f32 little-endian test
    // below in spirit but on the new u32 field.
    const cmd: input_state.FrameCommand = .{
        .move_forward = 0,
        .move_right = 0,
        .jump = 0,
        .fire = 0,
        .mouse_delta_x = 0,
        .mouse_delta_y = 0,
        .view_tick = 0x1234_5678,
        .melee = 0,
    };
    var buf: [INPUT_PAYLOAD_BYTES]u8 = undefined;
    _ = try encodeInput(cmd, &buf);
    try testing.expectEqual(@as(u8, 0x78), buf[24]);
    try testing.expectEqual(@as(u8, 0x56), buf[25]);
    try testing.expectEqual(@as(u8, 0x34), buf[26]);
    try testing.expectEqual(@as(u8, 0x12), buf[27]);
    // `melee` (offset 28) is not pressed.
    try testing.expectEqual(@as(u8, 0x00), buf[28]);
    try testing.expectEqual(@as(u8, 0x00), buf[29]);
    try testing.expectEqual(@as(u8, 0x00), buf[30]);
    try testing.expectEqual(@as(u8, 0x00), buf[31]);
}

test "decode accepts the zero command (every field 0.0)" {
    // The all-zeros baseline — every legal `FrameCommand` is
    // bounded between zero and one in absolute value (except
    // mouse delta), so this is a representative "idle" input.
    var buf: [INPUT_PAYLOAD_BYTES]u8 = undefined;
    _ = try encodeInput(input_state.zero_command, &buf);
    const decoded = try decodeInput(&buf);
    try testing.expectEqual(input_state.zero_command, decoded);
}

test "wire bytes are little-endian (move_forward = 1.0 → 0x3F800000)" {
    // Pinning the exact byte pattern catches any future
    // accidental endianness flip in `writeFloat32`. The IEEE-754
    // bit pattern for 1.0f is 0x3F800000.
    const cmd: input_state.FrameCommand = .{
        .move_forward = 1.0,
        .move_right = 0,
        .jump = 0,
        .fire = 0,
        .mouse_delta_x = 0,
        .mouse_delta_y = 0,
        .view_tick = 0,
        .melee = 0,
    };
    var buf: [INPUT_PAYLOAD_BYTES]u8 = undefined;
    _ = try encodeInput(cmd, &buf);
    // 0x3F800000 little-endian = 0x00 0x00 0x80 0x3F.
    try testing.expectEqual(@as(u8, 0x00), buf[0]);
    try testing.expectEqual(@as(u8, 0x00), buf[1]);
    try testing.expectEqual(@as(u8, 0x80), buf[2]);
    try testing.expectEqual(@as(u8, 0x3F), buf[3]);
}
