//! Snapshot delta encoder/decoder.
//!
//! Encodes a `WorldSnapshot.players[]` payload into a UDP-ready byte
//! blob, optionally delta-encoded against a baseline snapshot the
//! receiver still has. This is the "data plane" half of Phase 8;
//! the "control plane" (handshake, heartbeat, retransmit) lives in
//! `net/handshake.zig` and is unchanged.
//!
//! What this module covers
//! -----------------------
//! **In scope**:
//!
//!   * Wire format for `players[]` only.
//!   * Field-level change masks so an unchanged field is one bit on
//!     the wire, not 4+ bytes.
//!   * Pure functions — no allocation, no I/O, no state. Both
//!     `encodeDelta` and `decodeDelta` take an explicit `out` buffer.
//!
//! **Deferred**:
//!
//!   * Projectile / decal / tracer deltas. They carry per-tick FX
//!     state that's largely append-only and isn't subject to the
//!     same predict/reconcile flow as the player view — when those
//!     join the payload, they live behind a separate wire-format
//!     section so a future patch never silently re-quantises the
//!     player block.
//!
//! Baseline lookup (which acked tick to diff against) and the
//! per-tick send/recv wiring have shipped: `pickBaseline` below joins
//! the `baseline_ring`/`snapshot_history` rings, and
//! `net/server.zig`/`client.zig` drive the encode/decode each tick.
//!
//! Wire format (v1, players only)
//! ------------------------------
//!
//! ```
//!   [ Header (16 B, little-endian throughout) ]
//!     tick_latest    : u32  (sim tick of the snapshot being encoded)
//!     baseline_tick  : u32  (0 = full snapshot; else baseline.tick)
//!     player_count   : u32  (latest.player_count, ≤ MAX_PLAYERS)
//!     present_mask   : u32  (bit i set → slot i is encoded below)
//!
//!   [ player_ids block (32 B) ]
//!     player_ids[0..MAX_PLAYERS] : [32]u8 (full copy of
//!       `latest.player_ids`; trailing slots carry
//!       `PLAYER_ID_NONE`). Always present — not delta-encoded
//!       because the values rarely change and the fixed-position
//!       block keeps the encoder/decoder branch-free at this
//!       boundary.
//!
//!   [ Per-encoded-player block, in slot-index ascending order ]
//!     changed_mask   : u8   (which fields are present in this block)
//!       bit 0 (FIELD_POSITION) : 3 × i32 = 12 B   (1/4096 m units)
//!       bit 1 (FIELD_ROTATION) : 1 × u48 = 6 B    (smallest-three)
//!       bit 2 (FIELD_VELOCITY) : 3 × i16 = 6 B    (1/256 m/s units)
//!       bit 3 (FIELD_HEALTH)   : 1 × u16 = 2 B
//!       bit 4 (FIELD_FLAGS)    : 1 × u16 = 2 B
//!       bit 5 (FIELD_YAW)      : 1 × i16 = 2 B    (π/32768 rad units)
//!       bit 6 (FIELD_PITCH)    : 1 × i16 = 2 B    (π/32768 rad units)
//!       bit 7 (FIELD_SHOTS)    : 1 × u32 = 4 B    (Weapon.shots_fired mirror)
//!     <field bytes in bit-ascending order>
//! ```
//!
//! Worst case size (full snapshot, 32 players, all fields):
//!   `16 (header) + 32 (player_ids) +
//!    32 × (1 + 12 + 6 + 6 + 2 + 2 + 2 + 2 + 4)`
//!   `= 16 + 32 + 32 × 37`
//!   `= 1232 B`
//!
//! Comfortably under `MAX_PACKET_PAYLOAD_BYTES = 1376 B`. Asserted
//! at comptime so a future field bump that breaks the budget
//! lights up at build time.
//!
//! Endianness
//! ----------
//! All multibyte integers are written little-endian. The current
//! engine is aarch64 macOS (always LE), but using
//! `std.mem.writeInt(.little)` keeps the wire format portable to a
//! hypothetical future BE peer without a single-bit divergence.
//!
//! Determinism
//! ------------------------------
//! Two senders encoding the same `(latest, baseline)` pair must
//! produce byte-identical wire blobs so a server can authoritatively
//! check a client's prediction. This module guarantees that
//! property by:
//!
//!   * Using only the in-tree `quantise.zig` (no libm float-to-int
//!     drift across platforms).
//!   * Comparing fields with bit-exact equality, not
//!     `approxEqAbs` — two snapshots that quantise to the same wire
//!     bytes can still differ in the source f32, and we'd rather
//!     occasionally send a no-op delta than have two senders disagree
//!     on whether to send a field.
//!   * Writing field bytes in ascending bit order, every time.
//!
//! Allocator: zero. Caller supplies the `out` buffer; the encoder
//! refuses to write to a too-small buffer with `error.BufferTooSmall`.
//! CLAUDE rule 2.

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const quantise = @import("quantise.zig");
const rng = @import("../core/rng.zig");
const snapshot = @import("../core/snapshot.zig");
const transport = @import("transport.zig");
const packet = @import("packet.zig");
const socket = @import("../platform/socket.zig");
const connection = @import("connection.zig");
const baseline_ring = @import("baseline_ring.zig");
const snapshot_history = @import("snapshot_history.zig");

// =============================================================================
// Wire-format constants
// =============================================================================

/// 16-byte little-endian header at the top of every encoded delta.
pub const HEADER_BYTES: u32 = 16;

/// Size of the fixed-position `player_ids` block immediately after
/// the header. One byte per `MAX_PLAYERS` slot — the full array is
/// always present on the wire (not delta-encoded) because the
/// values change rarely (peer connect / disconnect events) and 32
/// bytes is a small fixed overhead compared to the per-tick player
/// blocks.
///
/// Pass 8.7.4: introduced for stable peer identity. Pre-8.7.4 the
/// client used a hardcoded `my_slot = 1` heuristic; the ids block
/// lets the client locate its slot by scanning for its own
/// handshake-assigned connection slot index.
const IDS_BYTES: u32 = limits.MAX_PLAYERS;

/// Offset (in bytes) where the first per-player block begins.
/// Equals `HEADER_BYTES + IDS_BYTES` — named so callers reading
/// the encoded buffer don't have to recompute it. Public so tests can
/// size a header-plus-ids buffer without restating the layout.
pub const PLAYER_BLOCKS_OFFSET: u32 = HEADER_BYTES + IDS_BYTES;

/// Maximum bytes a single player block can occupy (changed_mask=0xFF,
/// every field present). 1 (mask) + 12 + 6 + 6 + 2 + 2 + 2 + 2 + 4 = 37.
const MAX_PLAYER_BLOCK_BYTES: u32 = 1 + 12 + 6 + 6 + 2 + 2 + 2 + 2 + 4;

/// Hard cap on an encoded delta blob. Pinned for the per-packet
/// budget assertion below. CLAUDE rule 4.
pub const MAX_DELTA_BYTES: u32 = deltaBytesMax(limits.MAX_PLAYERS);

/// The same for a game with fewer players.
pub fn deltaBytesMax(player_count: u32) u32 {
    assert(player_count <= limits.MAX_PLAYERS);
    return PLAYER_BLOCKS_OFFSET + player_count * MAX_PLAYER_BLOCK_BYTES;
}

comptime {
    // Sized the per-player block by hand; assert the maths still
    // adds up so a future field-list edit can't drift the constants
    // out of sync.
    assert(MAX_PLAYER_BLOCK_BYTES == 37);
    assert(IDS_BYTES == 32);
    assert(PLAYER_BLOCKS_OFFSET == 48);
    assert(MAX_DELTA_BYTES == 16 + 32 + 32 * 37);
    assert(MAX_DELTA_BYTES == 1232);
    // Wire-MTU budget (CLAUDE rule 7, back-of-envelope). The delta
    // payload travels behind a 24-byte packet header (`net/packet.zig`),
    // so we need `HEADER_BYTES + payload <= MAX_PACKET_BYTES`. The
    // packet layer's own assertion gates `payload <=
    // MAX_PACKET_PAYLOAD_BYTES`; we mirror it here so a wire-format
    // bump that breaks the budget lights up *here*, in the encoder
    // that would issue the over-sized payload.
    assert(MAX_DELTA_BYTES <= limits.MAX_PACKET_PAYLOAD_BYTES);
}

/// Field bits inside a per-player `changed_mask`. The order is the
/// wire order — fields are emitted in ascending bit position.
/// Module-private: the masks are a wire-internal detail with no
/// external consumer (CLAUDE rule 10).
const FIELD_POSITION: u8 = 1 << 0;
const FIELD_ROTATION: u8 = 1 << 1;
const FIELD_VELOCITY: u8 = 1 << 2;
const FIELD_HEALTH: u8 = 1 << 3;
const FIELD_FLAGS: u8 = 1 << 4;
const FIELD_YAW: u8 = 1 << 5;
const FIELD_PITCH: u8 = 1 << 6;
const FIELD_SHOTS: u8 = 1 << 7;

/// Convenience: every field set. Used for the no-baseline (full
/// snapshot) case where every present player carries every field.
const FIELD_ALL: u8 = 0xFF;

// =============================================================================
// Errors
// =============================================================================

pub const EncodeError = error{
    /// `out.len < MAX_DELTA_BYTES`. The encoder pre-reserves the
    /// worst case so its inner loop is free of per-field bounds
    /// checks. CLAUDE rule 4: caller must size buffers correctly.
    BufferTooSmall,
    /// `latest.player_count > MAX_PLAYERS`. Asserted in debug; this
    /// surface exists for release builds where the assertion is
    /// elided.
    TooManyPlayers,
};

pub const DecodeError = error{
    /// `buf.len < HEADER_BYTES`. Header parse failed.
    BufferTooShort,
    /// Header said `baseline_tick != 0` but caller passed `null` for
    /// `baseline`. Caller's connection layer is responsible for
    /// looking up the right baseline before calling the decoder.
    BaselineMissing,
    /// Header said `baseline_tick == N` but caller's baseline has
    /// `baseline.tick != N`. Most likely the engine's baseline ring
    /// evicted the right snapshot before the decoder got to it; the
    /// transport's contract is "if you have the ack, you must
    /// still have the baseline".
    BaselineTickMismatch,
    /// Header's `player_count` exceeded `MAX_PLAYERS`. Wire format
    /// or a malicious peer.
    BadPlayerCount,
    /// Header's `present_mask` has a bit set at a slot index >=
    /// player_count. Wire format or a malicious peer.
    BadPresentMask,
    /// Body ran out before the present_mask + changed_mask
    /// arithmetic said it should. Truncated packet.
    BodyTruncated,
    /// A rotation has bits set that no encoder sets.
    BadRotation,
    /// Body had trailing bytes after the last expected field.
    /// Almost always a wire-format version mismatch.
    UnexpectedTrailingBytes,
};

// =============================================================================
// Encoder
// =============================================================================

/// Compute the field-level change mask between two player snapshots.
///
/// Bit-exact equality, not approxEqAbs (see module-level
/// determinism note): two f32 values that quantise to the same wire
/// bytes are still allowed to flag as different here. The cost is a
/// (very) occasional no-op field on the wire; the benefit is that
/// two senders with the same f32 inputs always produce the same
/// wire output. CLAUDE rule 9 (don't overload names): `changed`,
/// not `diff`, because this function is about *what to send*, not
/// about computing a numeric difference.
fn changedFields(latest: snapshot.PlayerSnapshot, baseline: snapshot.PlayerSnapshot) u8 {
    var mask: u8 = 0;
    if (!vec3BitsEqual(latest.transform.position, baseline.transform.position)) {
        mask |= FIELD_POSITION;
    }
    if (!quatBitsEqual(latest.transform.rotation, baseline.transform.rotation)) {
        mask |= FIELD_ROTATION;
    }
    if (!vec3BitsEqual(latest.velocity.linear, baseline.velocity.linear)) {
        mask |= FIELD_VELOCITY;
    }
    if (latest.health != baseline.health) mask |= FIELD_HEALTH;
    if (latest.flags != baseline.flags) mask |= FIELD_FLAGS;
    // Angles are f32; compare the raw bits, not the values, so NaN
    // wouldn't pretend to be equal (sim never produces NaN, but the
    // rule of "bit-equal == same wire" is the simpler invariant).
    if (@as(u32, @bitCast(latest.look_yaw)) != @as(u32, @bitCast(baseline.look_yaw))) {
        mask |= FIELD_YAW;
    }
    if (@as(u32, @bitCast(latest.look_pitch)) != @as(u32, @bitCast(baseline.look_pitch))) {
        mask |= FIELD_PITCH;
    }
    if (latest.shots_fired != baseline.shots_fired) mask |= FIELD_SHOTS;
    return mask;
}

inline fn vec3BitsEqual(a: math.Vec3, b: math.Vec3) bool {
    return @as(u32, @bitCast(a.x())) == @as(u32, @bitCast(b.x())) and
        @as(u32, @bitCast(a.y())) == @as(u32, @bitCast(b.y())) and
        @as(u32, @bitCast(a.z())) == @as(u32, @bitCast(b.z()));
}

inline fn quatBitsEqual(a: math.Quat, b: math.Quat) bool {
    return @as(u32, @bitCast(a.x())) == @as(u32, @bitCast(b.x())) and
        @as(u32, @bitCast(a.y())) == @as(u32, @bitCast(b.y())) and
        @as(u32, @bitCast(a.z())) == @as(u32, @bitCast(b.z())) and
        @as(u32, @bitCast(a.w())) == @as(u32, @bitCast(b.w()));
}

/// Encode `latest` (optionally delta against `baseline`) into `out`.
/// Returns the byte count written, which the caller passes to
/// `transportSendTo` as the payload.
///
/// Pre: `out.len >= MAX_DELTA_BYTES`. The cap is a constant — every
/// caller sites a `[MAX_DELTA_BYTES]u8` on its stack. Refusing to
/// write to a too-small buffer keeps the body free of per-field
/// bounds checks.
///
/// CLAUDE rule 5: 30 lines of body.
pub fn encodeDelta(
    latest: *const snapshot.WorldSnapshot,
    baseline: ?*const snapshot.WorldSnapshot,
    out: []u8,
) EncodeError!u32 {
    if (out.len < MAX_DELTA_BYTES) return EncodeError.BufferTooSmall;
    if (latest.player_count > limits.MAX_PLAYERS) return EncodeError.TooManyPlayers;
    assert(latest.player_count <= limits.MAX_PLAYERS);

    // Pass 1: compute the present mask (which slots will be encoded).
    var present_mask: u32 = 0;
    var slot: u32 = 0;
    while (slot < latest.player_count) : (slot += 1) {
        const cm = computePlayerChangedMask(latest, baseline, slot);
        if (cm != 0) present_mask |= @as(u32, 1) << @as(u5, @intCast(slot));
    }

    // Write the 16-byte header in fixed field order, little-endian.
    const baseline_tick: u32 = if (baseline) |b| @intCast(b.tick) else 0;
    std.mem.writeInt(u32, out[0..4], @intCast(latest.tick), .little);
    std.mem.writeInt(u32, out[4..8], baseline_tick, .little);
    std.mem.writeInt(u32, out[8..12], latest.player_count, .little);
    std.mem.writeInt(u32, out[12..16], present_mask, .little);

    // Pass 8.7.4: copy the full 32-byte `player_ids` block right
    // after the header. The producer (sim's `writePlayers`) keeps
    // trailing slots at `PLAYER_ID_NONE`, so the receiver doesn't
    // need to know `player_count` to interpret the block.
    @memcpy(out[HEADER_BYTES..PLAYER_BLOCKS_OFFSET], &latest.player_ids);

    // Pass 2: emit per-player blocks for set bits, lowest index first.
    var write_at: u32 = PLAYER_BLOCKS_OFFSET;
    slot = 0;
    while (slot < latest.player_count) : (slot += 1) {
        const bit: u32 = @as(u32, 1) << @as(u5, @intCast(slot));
        if ((present_mask & bit) == 0) continue;
        const cm = computePlayerChangedMask(latest, baseline, slot);
        assert(cm != 0); // Pass 1 already filtered this case.
        write_at = writePlayerBlock(&latest.players[slot], cm, out, write_at);
    }

    assert(write_at <= MAX_DELTA_BYTES);
    return write_at;
}

/// Compute the changed-fields mask for a single slot.
///
/// If `baseline` is null OR the slot index is beyond
/// `baseline.player_count` (the slot didn't exist in the baseline),
/// every field is "changed" and the block emits the full record.
/// Otherwise compute the per-field diff.
fn computePlayerChangedMask(
    latest: *const snapshot.WorldSnapshot,
    baseline: ?*const snapshot.WorldSnapshot,
    slot: u32,
) u8 {
    // `slot` indexes both player arrays; the caller's loop bounds it
    // by `player_count <= MAX_PLAYERS` (CLAUDE rule 3/11).
    assert(slot < limits.MAX_PLAYERS);
    if (baseline) |b| assert(b.player_count <= limits.MAX_PLAYERS);
    if (baseline) |b| {
        if (slot < b.player_count) {
            return changedFields(latest.players[slot], b.players[slot]);
        }
    }
    return FIELD_ALL;
}

/// Write a single per-player block at `write_at`. Returns the new
/// write offset. CLAUDE rule 5: 24 lines.
fn writePlayerBlock(
    p: *const snapshot.PlayerSnapshot,
    changed_mask: u8,
    out: []u8,
    write_at_in: u32,
) u32 {
    assert(changed_mask != 0);
    var w: u32 = write_at_in;

    out[w] = changed_mask;
    w += 1;

    if ((changed_mask & FIELD_POSITION) != 0) {
        std.mem.writeInt(i32, out[w..][0..4], quantise.encodePos(p.transform.position.x()), .little);
        std.mem.writeInt(i32, out[w + 4 ..][0..4], quantise.encodePos(p.transform.position.y()), .little);
        std.mem.writeInt(i32, out[w + 8 ..][0..4], quantise.encodePos(p.transform.position.z()), .little);
        w += 12;
    }
    if ((changed_mask & FIELD_ROTATION) != 0) {
        // The packing leaves the top two bytes empty.
        std.mem.writeInt(u48, out[w..][0..6], @intCast(quantise.encodeQuat(p.transform.rotation)), .little);
        w += 6;
    }
    if ((changed_mask & FIELD_VELOCITY) != 0) {
        std.mem.writeInt(i16, out[w..][0..2], quantise.encodeVel(p.velocity.linear.x()), .little);
        std.mem.writeInt(i16, out[w + 2 ..][0..2], quantise.encodeVel(p.velocity.linear.y()), .little);
        std.mem.writeInt(i16, out[w + 4 ..][0..2], quantise.encodeVel(p.velocity.linear.z()), .little);
        w += 6;
    }
    if ((changed_mask & FIELD_HEALTH) != 0) {
        std.mem.writeInt(u16, out[w..][0..2], p.health, .little);
        w += 2;
    }
    if ((changed_mask & FIELD_FLAGS) != 0) {
        std.mem.writeInt(u16, out[w..][0..2], p.flags, .little);
        w += 2;
    }
    if ((changed_mask & FIELD_YAW) != 0) {
        std.mem.writeInt(i16, out[w..][0..2], quantise.encodeAngle(p.look_yaw), .little);
        w += 2;
    }
    if ((changed_mask & FIELD_PITCH) != 0) {
        std.mem.writeInt(i16, out[w..][0..2], quantise.encodeAngle(p.look_pitch), .little);
        w += 2;
    }
    if ((changed_mask & FIELD_SHOTS) != 0) {
        std.mem.writeInt(u32, out[w..][0..4], p.shots_fired, .little);
        w += 4;
    }
    return w;
}

// =============================================================================
// Decoder
// =============================================================================

/// Decode a wire-encoded delta into `out`.
///
/// The decoder zeroes the trailing slots in `out.players` past
/// `player_count` so a previously-populated `out` cannot leak stale
/// data through to the caller (CLAUDE rule 21: buffer bleeds).
/// Projectile / decal / tracer arrays are NOT touched — Pass 8.4
/// only encodes players.
///
/// CLAUDE rule 5: 38 lines.
pub fn decodeDelta(
    buf: []const u8,
    baseline: ?*const snapshot.WorldSnapshot,
    out: *snapshot.WorldSnapshot,
) DecodeError!void {
    // Pass 8.7.4: every encoded delta carries the 16-byte header
    // *and* the 32-byte `player_ids` block, even for an
    // empty-payload snapshot. A buffer that doesn't cover both is
    // truncated regardless of `player_count`.
    if (buf.len < PLAYER_BLOCKS_OFFSET) return DecodeError.BufferTooShort;

    const tick_latest = std.mem.readInt(u32, buf[0..4], .little);
    const baseline_tick = std.mem.readInt(u32, buf[4..8], .little);
    const player_count = std.mem.readInt(u32, buf[8..12], .little);
    const present_mask = std.mem.readInt(u32, buf[12..16], .little);

    if (player_count > limits.MAX_PLAYERS) return DecodeError.BadPlayerCount;

    if ((present_mask & ~slotMask(player_count)) != 0) return DecodeError.BadPresentMask;

    // Baseline contract: caller must supply the right baseline.
    if (baseline_tick != 0) {
        if (baseline == null) return DecodeError.BaselineMissing;
        if (baseline.?.tick != baseline_tick) return DecodeError.BaselineTickMismatch;
    }

    // Seed `out` from the baseline (full memcpy of the player array)
    // or from zero. This implements "fields absent in this delta
    // keep their baseline value" without per-field branches in the
    // inner loop.
    seedPlayersFromBaseline(out, baseline);

    out.tick = tick_latest;
    out.player_count = player_count;
    // Paired with the `BadPlayerCount` guard above (CLAUDE rule 3/11).
    assert(out.player_count <= limits.MAX_PLAYERS);

    // Identity always comes from the fresh snapshot, never the baseline.
    @memcpy(&out.player_ids, buf[HEADER_BYTES..PLAYER_BLOCKS_OFFSET]);

    // Walk the present_mask in ascending slot order and apply blocks.
    var read_at: u32 = PLAYER_BLOCKS_OFFSET;
    var slot: u32 = 0;
    while (slot < player_count) : (slot += 1) {
        const bit: u32 = @as(u32, 1) << @as(u5, @intCast(slot));
        if ((present_mask & bit) == 0) continue;
        read_at = try readPlayerBlock(buf, read_at, &out.players[slot]);
    }
    // At most `MAX_PLAYERS` blocks of `MAX_PLAYER_BLOCK_BYTES` each
    // sit behind the header+ids block, so the cursor can never pass
    // the worst-case blob size (CLAUDE rule 3/4 — internal invariant,
    // distinct from the untrusted-length checks above).
    assert(read_at <= MAX_DELTA_BYTES);

    // Zero the trailing player slots (slot >= player_count). This
    // catches the "player_count decreased between latest and
    // baseline" case where slots seeded from baseline must not
    // leak forward.
    var trailing = player_count;
    while (trailing < limits.MAX_PLAYERS) : (trailing += 1) {
        out.players[trailing] = std.mem.zeroes(snapshot.PlayerSnapshot);
    }

    if (read_at != buf.len) return DecodeError.UnexpectedTrailingBytes;
}

/// The bits a present mask may use for `player_count` slots.
fn slotMask(player_count: u32) u32 {
    assert(player_count <= limits.MAX_PLAYERS);
    comptime assert(limits.MAX_PLAYERS <= 32);
    // A shift by 32 does not fit the shift type, so a full table is apart.
    if (player_count == 32) return std.math.maxInt(u32);
    return (@as(u32, 1) << @as(u5, @intCast(player_count))) - 1;
}

/// Seed `out.players[]` from `baseline.players[]` (memcpy) or zero
/// (no baseline / full snapshot). Trailing slots past
/// `baseline.player_count` are zeroed so a present-mask bit on an
/// out-of-baseline slot still starts from a clean record.
fn seedPlayersFromBaseline(
    out: *snapshot.WorldSnapshot,
    baseline: ?*const snapshot.WorldSnapshot,
) void {
    if (baseline) |b| {
        assert(b.player_count <= limits.MAX_PLAYERS);
        // Seeding a buffer from itself would zero nothing.
        assert(b != out);
        var i: u32 = 0;
        while (i < b.player_count) : (i += 1) {
            out.players[i] = b.players[i];
        }
        while (i < limits.MAX_PLAYERS) : (i += 1) {
            out.players[i] = std.mem.zeroes(snapshot.PlayerSnapshot);
        }
    } else {
        var i: u32 = 0;
        while (i < limits.MAX_PLAYERS) : (i += 1) {
            out.players[i] = std.mem.zeroes(snapshot.PlayerSnapshot);
        }
    }
}

/// Parse a single per-player block starting at `read_at_in`.
/// Returns the new read offset. CLAUDE rule 5: 34 lines.
fn readPlayerBlock(
    buf: []const u8,
    read_at_in: u32,
    p: *snapshot.PlayerSnapshot,
) DecodeError!u32 {
    if (buf.len < read_at_in + 1) return DecodeError.BodyTruncated;
    // Negation of the guard above; documents the post-guard state
    // (CLAUDE rule 11).
    assert(read_at_in + 1 <= buf.len);
    var r: u32 = read_at_in;
    const changed_mask: u8 = buf[r];
    r += 1;
    // Compute expected block size from the mask and bounds-check
    // once instead of per field. Each bit contributes a fixed cost.
    const need: u32 = blockFieldBytes(changed_mask);
    if (buf.len < r + need) return DecodeError.BodyTruncated;

    if ((changed_mask & FIELD_POSITION) != 0) {
        const px = std.mem.readInt(i32, buf[r..][0..4], .little);
        const py = std.mem.readInt(i32, buf[r + 4 ..][0..4], .little);
        const pz = std.mem.readInt(i32, buf[r + 8 ..][0..4], .little);
        p.transform.position = math.Vec3.init(
            quantise.decodePos(px),
            quantise.decodePos(py),
            quantise.decodePos(pz),
        );
        r += 12;
    }
    if ((changed_mask & FIELD_ROTATION) != 0) {
        const packed_q = std.mem.readInt(u48, buf[r..][0..6], .little);
        if (!quantise.isPackedQuat(packed_q)) return DecodeError.BadRotation;
        p.transform.rotation = quantise.decodeQuat(packed_q);
        r += 6;
    }
    if ((changed_mask & FIELD_VELOCITY) != 0) {
        const vx = std.mem.readInt(i16, buf[r..][0..2], .little);
        const vy = std.mem.readInt(i16, buf[r + 2 ..][0..2], .little);
        const vz = std.mem.readInt(i16, buf[r + 4 ..][0..2], .little);
        p.velocity.linear = math.Vec3.init(
            quantise.decodeVel(vx),
            quantise.decodeVel(vy),
            quantise.decodeVel(vz),
        );
        r += 6;
    }
    if ((changed_mask & FIELD_HEALTH) != 0) {
        p.health = std.mem.readInt(u16, buf[r..][0..2], .little);
        r += 2;
    }
    if ((changed_mask & FIELD_FLAGS) != 0) {
        p.flags = std.mem.readInt(u16, buf[r..][0..2], .little);
        r += 2;
    }
    if ((changed_mask & FIELD_YAW) != 0) {
        p.look_yaw = quantise.decodeAngle(std.mem.readInt(i16, buf[r..][0..2], .little));
        r += 2;
    }
    if ((changed_mask & FIELD_PITCH) != 0) {
        p.look_pitch = quantise.decodeAngle(std.mem.readInt(i16, buf[r..][0..2], .little));
        r += 2;
    }
    if ((changed_mask & FIELD_SHOTS) != 0) {
        p.shots_fired = std.mem.readInt(u32, buf[r..][0..4], .little);
        r += 4;
    }
    // Post: the cursor advanced by exactly the mask byte plus the
    // mask-derived field bytes — paired with `blockFieldBytes`
    // (CLAUDE rule 3/11).
    assert(r == read_at_in + 1 + need);
    return r;
}

/// Byte count contributed by a given `changed_mask` (not counting
/// the mask byte itself). Used by the decoder for a single bounds
/// check per block.
inline fn blockFieldBytes(changed_mask: u8) u32 {
    var n: u32 = 0;
    if ((changed_mask & FIELD_POSITION) != 0) n += 12;
    if ((changed_mask & FIELD_ROTATION) != 0) n += 6;
    if ((changed_mask & FIELD_VELOCITY) != 0) n += 6;
    if ((changed_mask & FIELD_HEALTH) != 0) n += 2;
    if ((changed_mask & FIELD_FLAGS) != 0) n += 2;
    if ((changed_mask & FIELD_YAW) != 0) n += 2;
    if ((changed_mask & FIELD_PITCH) != 0) n += 2;
    if ((changed_mask & FIELD_SHOTS) != 0) n += 4;
    // A single block never exceeds the worst-case field byte count
    // (the mask byte itself is counted separately by the caller).
    // Pins the wire budget at the leaf (CLAUDE rule 3/4).
    assert(n <= MAX_PLAYER_BLOCK_BYTES - 1);
    return n;
}

// =============================================================================
// pickBaseline — composition helper
// =============================================================================

/// Outcome of `pickBaseline`. Two-arm sum type so the caller can
/// pattern-match on "baseline available" vs "send a full snapshot".
///
/// Why a sum type and not just `?*const WorldSnapshot`: the
/// distinction "the peer has acked nothing yet" vs "the peer has
/// acked a sequence we no longer have the snapshot for" is
/// diagnostically interesting (the former is normal during
/// connection warm-up; the latter is a sign that the history is
/// undersized or the network RTT is unusually high). The
/// `BaselineMissReason` field lets a future debug HUD or test
/// harness surface the cause without re-running the lookup.
pub const BaselineDecision = struct {
    /// The snapshot to delta against, or `null` to encode a full
    /// snapshot. When `null`, `miss_reason` records why.
    baseline: ?*const snapshot.WorldSnapshot,
    /// Diagnostic: why was no baseline picked? `none` when
    /// `baseline != null`. CLAUDE rule 17: surface every reason
    /// individually so a counter on the call site can attribute
    /// fall-back behaviour to its cause.
    miss_reason: BaselineMissReason,
};

pub const BaselineMissReason = enum(u8) {
    /// `baseline != null`. Sentinel for the success path.
    none = 0,
    /// Peer has not yet acked any of our sends. Normal during
    /// the first ~1 RTT of a connection.
    peer_never_acked = 1,
    /// Peer's latest acked sequence isn't in our per-connection
    /// `BaselineRing`. Means either (a) we never recorded that
    /// sequence (caller bug), or (b) the ring evicted it (RTT
    /// outgrew `BASELINE_RING_CAPACITY`). For (b) the right
    /// remedy is bumping the ring cap; for (a) it's a code-review
    /// event.
    sequence_not_in_baseline_ring = 2,
    /// `BaselineRing` told us the peer acked tick T, but the
    /// engine's `SnapshotHistory` no longer holds T. Means RTT
    /// outgrew `SNAPSHOT_HISTORY_CAPACITY` — same remedy as
    /// above.
    tick_not_in_history = 3,
};

/// Pick the right baseline snapshot to delta-encode against for a
/// given peer.
///
/// Composition path:
///
///   1. If the peer has never acked anything (the connection's
///      `latest_acked_received_anything == false`), there's no
///      baseline — send a full snapshot.
///   2. Otherwise, look up the peer's latest-acked outgoing
///      sequence in `ring`. The ring maps `sequence → tick` for
///      every snapshot we recently sent this peer.
///   3. If the ring has the entry, look up the tick in `history`.
///      The history maps `tick → *const WorldSnapshot`.
///   4. On any miss, fall back to a full snapshot. The encoder
///      handles a `null` baseline correctly (`encodeDelta` emits
///      every player slot with `FIELD_ALL` set).
///
/// This is the only place in the codebase that joins the three
/// data sources (per-connection ack tracking, per-connection
/// outgoing-sequence ring, per-engine snapshot history). Pass 8.6's
/// engine wiring will call it once per outgoing snapshot per peer,
/// just before `encodeDelta`.
///
/// CLAUDE rule 5: 22 lines of body.
pub fn pickBaseline(
    conn: *const connection.Connection,
    ring: *const baseline_ring.BaselineRing,
    history: *const snapshot_history.SnapshotHistory,
) BaselineDecision {
    // Pre: caller is asking about a live peer. Picking a baseline
    // for a disconnected peer is a no-op caller bug — they
    // shouldn't be sending more snapshots to that slot at all.
    assert(conn.state == .pending or conn.state == .connected);

    if (!conn.latest_acked_received_anything) {
        return .{ .baseline = null, .miss_reason = .peer_never_acked };
    }

    const acked_sequence = conn.latest_acked_outgoing_sequence;
    const tick_opt = baseline_ring.lookup(ring, acked_sequence);
    if (tick_opt == null) {
        return .{ .baseline = null, .miss_reason = .sequence_not_in_baseline_ring };
    }
    const tick = tick_opt.?;
    // The ring's `tick != 0` invariant is enforced at
    // `record` entry; assert it here so a corrupt
    // ring lights up at the join boundary.
    assert(tick != 0);

    const baseline_opt = snapshot_history.lookup(history, tick);
    if (baseline_opt == null) {
        return .{ .baseline = null, .miss_reason = .tick_not_in_history };
    }
    return .{ .baseline = baseline_opt, .miss_reason = .none };
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

/// Build a deterministic player snapshot for tests. `seed` lets us
/// generate distinct-but-reproducible records.
fn samplePlayer(seed: u32) snapshot.PlayerSnapshot {
    var p = std.mem.zeroes(snapshot.PlayerSnapshot);
    const s: f32 = @floatFromInt(seed);
    p.transform.position = math.Vec3.init(s * 0.5, s * 0.25 - 1.0, s * 0.125);
    p.transform.rotation = math.Quat.fromAxisAngle(math.Vec3.y_axis, s * 0.05);
    p.velocity.linear = math.Vec3.init(s * 0.01, 0.0, -s * 0.02);
    p.health = @intCast(100 -% (seed % 30));
    p.flags = @intCast(seed & 0x7);
    p.look_yaw = s * 0.013;
    p.look_pitch = -s * 0.007;
    p.shots_fired = seed * 3;
    return p;
}

/// Heap-allocate a `WorldSnapshot` zeroed-out. The struct is ~75
/// KiB which is too big for a test stack frame on macOS workers
/// (CLAUDE rule 14).
fn freshSnapshot(allocator: std.mem.Allocator) !*snapshot.WorldSnapshot {
    const s = try allocator.create(snapshot.WorldSnapshot);
    s.* = std.mem.zeroes(snapshot.WorldSnapshot);
    return s;
}

/// Compare two player records by raw bit pattern. Robust to NaN
/// (which sim never produces but the round-trip math can flirt with
/// for empty inputs).
fn playerBitsEqual(a: snapshot.PlayerSnapshot, b: snapshot.PlayerSnapshot) bool {
    // Zig 0.17 forbids `@bitCast` of extern structs; compare the raw
    // bytes through `asBytes` instead.
    return std.mem.eql(u8, std.mem.asBytes(&a), std.mem.asBytes(&b));
}

/// Compare two player records allowing per-field quantisation drift.
/// The wire round-trip introduces up to one quantum of error on
/// position / velocity / angle and a few ULPs on the quaternion;
/// tests use this for the post-decode comparison.
fn playerApproxEqual(a: snapshot.PlayerSnapshot, b: snapshot.PlayerSnapshot) bool {
    const pos_q: f32 = 1.0 / 4096.0;
    const vel_q: f32 = 1.0 / 256.0;
    const ang_q: f32 = std.math.pi / 32768.0;
    if (@abs(a.transform.position.x() - b.transform.position.x()) > pos_q) return false;
    if (@abs(a.transform.position.y() - b.transform.position.y()) > pos_q) return false;
    if (@abs(a.transform.position.z() - b.transform.position.z()) > pos_q) return false;
    if (@abs(a.velocity.linear.x() - b.velocity.linear.x()) > vel_q) return false;
    if (@abs(a.velocity.linear.y() - b.velocity.linear.y()) > vel_q) return false;
    if (@abs(a.velocity.linear.z() - b.velocity.linear.z()) > vel_q) return false;
    if (@abs(a.look_yaw - b.look_yaw) > ang_q) return false;
    if (@abs(a.look_pitch - b.look_pitch) > ang_q) return false;
    if (a.health != b.health) return false;
    if (a.flags != b.flags) return false;
    if (a.shots_fired != b.shots_fired) return false;
    // Quat: smallest-three is good to ~2e-3 per component, but `q`
    // and `-q` represent the same rotation. The encoder
    // canonicalises so the largest-magnitude component is positive;
    // align hemispheres via the sign of the dot product before the
    // component-wise compare so the test doesn't false-positive on
    // sign-equivalent rotations.
    const qa = a.transform.rotation;
    var qb = b.transform.rotation;
    const dot = qa.x() * qb.x() + qa.y() * qb.y() +
        qa.z() * qb.z() + qa.w() * qb.w();
    if (dot < 0.0) qb = math.Quat.init(-qb.x(), -qb.y(), -qb.z(), -qb.w());
    if (@abs(qa.x() - qb.x()) > 2e-3) return false;
    if (@abs(qa.y() - qb.y()) > 2e-3) return false;
    if (@abs(qa.z() - qb.z()) > 2e-3) return false;
    if (@abs(qa.w() - qb.w()) > 2e-3) return false;
    return true;
}

test "MAX_DELTA_BYTES sized to fit MAX_PACKET_PAYLOAD_BYTES" {
    // Asserted in comptime above; this test surfaces the value at
    // run time for a future bump to be visible in test output.
    //
    // The match board and the hit feed share what it leaves of the
    // 1376-byte packet payload budget.
    try testing.expectEqual(@as(u32, 1232), MAX_DELTA_BYTES);
    try testing.expect(MAX_DELTA_BYTES <= limits.MAX_PACKET_PAYLOAD_BYTES);
}

test "encode: empty snapshot is just the header + ids block" {
    const gpa = testing.allocator;
    const s = try freshSnapshot(gpa);
    defer gpa.destroy(s);

    s.tick = 1;
    s.player_count = 0;

    var buf: [MAX_DELTA_BYTES]u8 = undefined;
    const n = try encodeDelta(s, null, &buf);
    // Pass 8.7.4: empty snapshot still emits the 32-byte
    // `player_ids` block (filled with `PLAYER_ID_NONE` by
    // `zeroSnapshot`), so the minimum encoded size is
    // `PLAYER_BLOCKS_OFFSET = HEADER_BYTES + IDS_BYTES = 48`.
    try testing.expectEqual(PLAYER_BLOCKS_OFFSET, n);
    // Header content matches: tick=1, baseline=0, count=0, mask=0.
    try testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, buf[0..4], .little));
    try testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, buf[4..8], .little));
    try testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, buf[8..12], .little));
    try testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, buf[12..16], .little));
}

test "encode: refuses an undersized output buffer" {
    const gpa = testing.allocator;
    const s = try freshSnapshot(gpa);
    defer gpa.destroy(s);

    var small: [HEADER_BYTES]u8 = undefined;
    const result = encodeDelta(s, null, &small);
    try testing.expectError(EncodeError.BufferTooSmall, result);
}

test "round-trip: full snapshot with 8 players, no baseline" {
    const gpa = testing.allocator;
    const latest = try freshSnapshot(gpa);
    defer gpa.destroy(latest);
    const decoded = try freshSnapshot(gpa);
    defer gpa.destroy(decoded);

    latest.tick = 42;
    latest.player_count = 8;
    var i: u32 = 0;
    while (i < 8) : (i += 1) {
        latest.players[i] = samplePlayer(i + 1);
    }

    var buf: [MAX_DELTA_BYTES]u8 = undefined;
    const n = try encodeDelta(latest, null, &buf);
    try testing.expect(n > PLAYER_BLOCKS_OFFSET);
    try testing.expect(n <= MAX_DELTA_BYTES);

    try decodeDelta(buf[0..n], null, decoded);

    try testing.expectEqual(@as(u64, 42), decoded.tick);
    try testing.expectEqual(@as(u32, 8), decoded.player_count);

    i = 0;
    while (i < 8) : (i += 1) {
        try testing.expect(playerApproxEqual(latest.players[i], decoded.players[i]));
    }
}

test "round-trip: full snapshot with all MAX_PLAYERS players (worst-case size)" {
    const gpa = testing.allocator;
    const latest = try freshSnapshot(gpa);
    defer gpa.destroy(latest);
    const decoded = try freshSnapshot(gpa);
    defer gpa.destroy(decoded);

    latest.tick = 99;
    latest.player_count = limits.MAX_PLAYERS;
    var i: u32 = 0;
    while (i < limits.MAX_PLAYERS) : (i += 1) {
        latest.players[i] = samplePlayer(i + 1);
    }

    var buf: [MAX_DELTA_BYTES]u8 = undefined;
    const n = try encodeDelta(latest, null, &buf);
    try testing.expectEqual(MAX_DELTA_BYTES, n);

    try decodeDelta(buf[0..n], null, decoded);
    try testing.expectEqual(@as(u32, limits.MAX_PLAYERS), decoded.player_count);
}

test "round-trip: delta against identical baseline emits no per-player blocks" {
    const gpa = testing.allocator;
    const latest = try freshSnapshot(gpa);
    defer gpa.destroy(latest);
    const baseline = try freshSnapshot(gpa);
    defer gpa.destroy(baseline);
    const decoded = try freshSnapshot(gpa);
    defer gpa.destroy(decoded);

    latest.tick = 100;
    baseline.tick = 99;
    latest.player_count = 4;
    baseline.player_count = 4;
    var i: u32 = 0;
    while (i < 4) : (i += 1) {
        const p = samplePlayer(i + 1);
        latest.players[i] = p;
        baseline.players[i] = p;
    }

    var buf: [MAX_DELTA_BYTES]u8 = undefined;
    const n = try encodeDelta(latest, baseline, &buf);
    // No changes → header + ids-block only.
    try testing.expectEqual(PLAYER_BLOCKS_OFFSET, n);
    // present_mask should be zero.
    try testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, buf[12..16], .little));

    try decodeDelta(buf[0..n], baseline, decoded);
    // All four players were re-seeded from the baseline.
    i = 0;
    while (i < 4) : (i += 1) {
        try testing.expect(playerBitsEqual(baseline.players[i], decoded.players[i]));
    }
    try testing.expectEqual(@as(u64, 100), decoded.tick);
    try testing.expectEqual(@as(u32, 4), decoded.player_count);
}

test "round-trip: delta with single-field changes emits only those fields" {
    const gpa = testing.allocator;
    const latest = try freshSnapshot(gpa);
    defer gpa.destroy(latest);
    const baseline = try freshSnapshot(gpa);
    defer gpa.destroy(baseline);
    const decoded = try freshSnapshot(gpa);
    defer gpa.destroy(decoded);

    latest.tick = 200;
    baseline.tick = 199;
    latest.player_count = 2;
    baseline.player_count = 2;

    const p0 = samplePlayer(7);
    baseline.players[0] = p0;
    baseline.players[1] = samplePlayer(8);

    // Player 0: only health changes.
    latest.players[0] = p0;
    latest.players[0].health = 50;
    // Player 1: unchanged.
    latest.players[1] = baseline.players[1];

    var buf: [MAX_DELTA_BYTES]u8 = undefined;
    const n = try encodeDelta(latest, baseline, &buf);
    // Header (16) + ids block (32) + 1 mask byte + 2 health bytes = 51.
    try testing.expectEqual(@as(u32, PLAYER_BLOCKS_OFFSET + 1 + 2), n);
    // Verify the changed_mask byte is exactly FIELD_HEALTH.
    try testing.expectEqual(FIELD_HEALTH, buf[PLAYER_BLOCKS_OFFSET]);

    try decodeDelta(buf[0..n], baseline, decoded);
    try testing.expectEqual(@as(u16, 50), decoded.players[0].health);
    // Player 0's position carried over from baseline (the position
    // field was not in the delta). Bit-exact: the seed-from-baseline
    // path is a struct copy, not a re-encode.
    try testing.expectEqual(
        @as(u32, @bitCast(baseline.players[0].transform.position.x())),
        @as(u32, @bitCast(decoded.players[0].transform.position.x())),
    );
    try testing.expectEqual(
        @as(u32, @bitCast(baseline.players[0].transform.position.y())),
        @as(u32, @bitCast(decoded.players[0].transform.position.y())),
    );
    // Player 1 untouched.
    try testing.expect(playerBitsEqual(baseline.players[1], decoded.players[1]));
}

test "round-trip: player_count increase encodes new slot with FIELD_ALL" {
    const gpa = testing.allocator;
    const latest = try freshSnapshot(gpa);
    defer gpa.destroy(latest);
    const baseline = try freshSnapshot(gpa);
    defer gpa.destroy(baseline);
    const decoded = try freshSnapshot(gpa);
    defer gpa.destroy(decoded);

    latest.tick = 300;
    baseline.tick = 299;
    latest.player_count = 3;
    baseline.player_count = 2;

    // Slots 0/1 unchanged.
    baseline.players[0] = samplePlayer(1);
    baseline.players[1] = samplePlayer(2);
    latest.players[0] = baseline.players[0];
    latest.players[1] = baseline.players[1];
    // Slot 2 is new in latest.
    latest.players[2] = samplePlayer(99);

    var buf: [MAX_DELTA_BYTES]u8 = undefined;
    const n = try encodeDelta(latest, baseline, &buf);
    // Header (16) + one full per-player block (37 = mask byte +
    // every field) = 37. `MAX_PLAYER_BLOCK_BYTES` already counts
    // the mask byte, so the constant slots in directly.
    //
    // Total: 16 (header) + 32 (ids block) + 37 (block) = 85.
    try testing.expectEqual(PLAYER_BLOCKS_OFFSET + MAX_PLAYER_BLOCK_BYTES, n);
    // present_mask = bit 2 only.
    try testing.expectEqual(@as(u32, 1 << 2), std.mem.readInt(u32, buf[12..16], .little));
    // changed_mask byte at slot 2 must be FIELD_ALL. The first
    // per-player block sits at `PLAYER_BLOCKS_OFFSET` (right after
    // the ids block).
    try testing.expectEqual(FIELD_ALL, buf[PLAYER_BLOCKS_OFFSET]);

    try decodeDelta(buf[0..n], baseline, decoded);
    try testing.expectEqual(@as(u32, 3), decoded.player_count);
    try testing.expect(playerApproxEqual(latest.players[2], decoded.players[2]));
    // Slots 0/1 carried from baseline.
    try testing.expect(playerBitsEqual(baseline.players[0], decoded.players[0]));
    try testing.expect(playerBitsEqual(baseline.players[1], decoded.players[1]));
}

test "round-trip: player_count decrease zeroes trailing slots on decode" {
    const gpa = testing.allocator;
    const latest = try freshSnapshot(gpa);
    defer gpa.destroy(latest);
    const baseline = try freshSnapshot(gpa);
    defer gpa.destroy(baseline);
    const decoded = try freshSnapshot(gpa);
    defer gpa.destroy(decoded);

    latest.tick = 400;
    baseline.tick = 399;
    latest.player_count = 1;
    baseline.player_count = 3;

    baseline.players[0] = samplePlayer(1);
    baseline.players[1] = samplePlayer(2);
    baseline.players[2] = samplePlayer(3);
    // Slot 0 unchanged in latest; slots 1/2 disappear.
    latest.players[0] = baseline.players[0];

    var buf: [MAX_DELTA_BYTES]u8 = undefined;
    const n = try encodeDelta(latest, baseline, &buf);
    // No changes in slot 0 + slot 1/2 disappear → header + ids only.
    try testing.expectEqual(PLAYER_BLOCKS_OFFSET, n);

    // Seed `decoded` with garbage in trailing slots to make the zero
    // check meaningful.
    decoded.players[1] = samplePlayer(77);
    decoded.players[2] = samplePlayer(88);
    decoded.player_count = 3;

    try decodeDelta(buf[0..n], baseline, decoded);
    try testing.expectEqual(@as(u32, 1), decoded.player_count);
    // Slot 0 reseeded from baseline.
    try testing.expect(playerBitsEqual(baseline.players[0], decoded.players[0]));
    // Trailing slots zeroed.
    const zero_player = std.mem.zeroes(snapshot.PlayerSnapshot);
    try testing.expect(playerBitsEqual(zero_player, decoded.players[1]));
    try testing.expect(playerBitsEqual(zero_player, decoded.players[2]));
}

test "decode: a damaged blob gives an error or a finite world, never a crash" {
    // Flip a few bits of a full snapshot, many times over. The packet
    // checksum keeps honest damage out, so this is about a hostile server.
    const gpa = testing.allocator;
    const world = try freshSnapshot(gpa);
    defer gpa.destroy(world);
    const decoded = try freshSnapshot(gpa);
    defer gpa.destroy(decoded);
    world.tick = 9;
    world.player_count = 8;
    for (world.players[0..8], 0..) |*player, index| player.* = samplePlayer(@intCast(index));
    var clean: [MAX_DELTA_BYTES]u8 = undefined;
    const length = try encodeDelta(world, null, &clean);

    var random = rng.init(0xDA_3A6E);
    var refused: u32 = 0;
    for (0..4096) |_| {
        var buf = clean;
        for (0..1 + rng.next_u32_below(&random, 4)) |_| {
            const bit = rng.next_u32_below(&random, length * 8);
            buf[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
        }
        decodeDelta(buf[0..length], null, decoded) catch {
            refused += 1;
            continue;
        };
        for (decoded.players[0..decoded.player_count]) |*player| {
            try testing.expect(player.transform.position.isFinite());
        }
    }
    try testing.expect(refused > 0);
    try testing.expect(refused < 4096);
}

test "decode: rejects buffer shorter than header" {
    const gpa = testing.allocator;
    const out = try freshSnapshot(gpa);
    defer gpa.destroy(out);

    const tiny: [4]u8 = .{ 0, 0, 0, 0 };
    try testing.expectError(DecodeError.BufferTooShort, decodeDelta(&tiny, null, out));
}

test "decode: rejects baseline_tick != 0 with null baseline" {
    const gpa = testing.allocator;
    const out = try freshSnapshot(gpa);
    defer gpa.destroy(out);

    // Pass 8.7.4: every encoded delta carries the header (16 B)
    // *and* the `player_ids` block (32 B). Test buffers exercising
    // the per-field error paths must cover both, otherwise the
    // initial length check returns `BufferTooShort` and shadows the
    // error path under test.
    var buf: [PLAYER_BLOCKS_OFFSET]u8 = @splat(0);
    std.mem.writeInt(u32, buf[0..4], 10, .little); // tick_latest
    std.mem.writeInt(u32, buf[4..8], 5, .little); // baseline_tick
    std.mem.writeInt(u32, buf[8..12], 0, .little); // player_count
    std.mem.writeInt(u32, buf[12..16], 0, .little); // present_mask

    try testing.expectError(DecodeError.BaselineMissing, decodeDelta(&buf, null, out));
}

test "decode: rejects baseline_tick mismatch" {
    const gpa = testing.allocator;
    const out = try freshSnapshot(gpa);
    defer gpa.destroy(out);
    const baseline = try freshSnapshot(gpa);
    defer gpa.destroy(baseline);
    baseline.tick = 7; // Doesn't match wire's 5.

    var buf: [PLAYER_BLOCKS_OFFSET]u8 = @splat(0);
    std.mem.writeInt(u32, buf[0..4], 10, .little);
    std.mem.writeInt(u32, buf[4..8], 5, .little);
    std.mem.writeInt(u32, buf[8..12], 0, .little);
    std.mem.writeInt(u32, buf[12..16], 0, .little);

    try testing.expectError(DecodeError.BaselineTickMismatch, decodeDelta(&buf, baseline, out));
}

test "decode: rejects player_count > MAX_PLAYERS" {
    const gpa = testing.allocator;
    const out = try freshSnapshot(gpa);
    defer gpa.destroy(out);

    var buf: [PLAYER_BLOCKS_OFFSET]u8 = @splat(0);
    std.mem.writeInt(u32, buf[0..4], 1, .little);
    std.mem.writeInt(u32, buf[4..8], 0, .little);
    std.mem.writeInt(u32, buf[8..12], limits.MAX_PLAYERS + 1, .little);
    std.mem.writeInt(u32, buf[12..16], 0, .little);

    try testing.expectError(DecodeError.BadPlayerCount, decodeDelta(&buf, null, out));
}

test "decode: rejects present_mask bit beyond player_count" {
    const gpa = testing.allocator;
    const out = try freshSnapshot(gpa);
    defer gpa.destroy(out);

    var buf: [PLAYER_BLOCKS_OFFSET]u8 = @splat(0);
    std.mem.writeInt(u32, buf[0..4], 1, .little);
    std.mem.writeInt(u32, buf[4..8], 0, .little);
    std.mem.writeInt(u32, buf[8..12], 2, .little); // player_count = 2
    std.mem.writeInt(u32, buf[12..16], 1 << 5, .little); // bit 5 set

    try testing.expectError(DecodeError.BadPresentMask, decodeDelta(&buf, null, out));
}

test "decode: rejects truncated body" {
    const gpa = testing.allocator;
    const latest = try freshSnapshot(gpa);
    defer gpa.destroy(latest);
    const out = try freshSnapshot(gpa);
    defer gpa.destroy(out);

    latest.tick = 1;
    latest.player_count = 1;
    latest.players[0] = samplePlayer(1);

    var buf: [MAX_DELTA_BYTES]u8 = undefined;
    const n = try encodeDelta(latest, null, &buf);
    // Lop off the last byte and expect a truncation error.
    try testing.expectError(DecodeError.BodyTruncated, decodeDelta(buf[0 .. n - 1], null, out));
}

test "decode: rejects trailing junk bytes" {
    const gpa = testing.allocator;
    const latest = try freshSnapshot(gpa);
    defer gpa.destroy(latest);
    const out = try freshSnapshot(gpa);
    defer gpa.destroy(out);

    latest.tick = 1;
    latest.player_count = 0;

    // Encode into a full-size encoder buffer (the encoder refuses
    // anything smaller; CLAUDE rule 4), then build a fresh blob with
    // the encoded prefix plus trailing junk to feed the decoder.
    var enc_buf: [MAX_DELTA_BYTES]u8 = undefined;
    const n = try encodeDelta(latest, null, &enc_buf);
    try testing.expectEqual(PLAYER_BLOCKS_OFFSET, n);

    var with_junk: [PLAYER_BLOCKS_OFFSET + 8]u8 = undefined;
    @memcpy(with_junk[0..n], enc_buf[0..n]);
    @memset(with_junk[n..], 0xCC);

    try testing.expectError(
        DecodeError.UnexpectedTrailingBytes,
        decodeDelta(with_junk[0..], null, out),
    );
}

// -----------------------------------------------------------------------------
// Transport round-trip
// -----------------------------------------------------------------------------

/// Drain a transport until the recorded packet count reaches the
/// target, with a hard retry cap (CLAUDE rule 4). Loopback delivery
/// is fast but not instant.
const STEP_RETRY_CAP: u32 = 10_000;

const TransportRecordingCtx = struct {
    payload: [MAX_DELTA_BYTES]u8,
    payload_len: u32,
    captured_header: packet.Header,
    captured_conn_index: ?u32,
    received_count: u32,
};

fn recordingTransportHandler(
    ctx: ?*anyopaque,
    source: socket.Endpoint,
    conn_index: ?u32,
    header: packet.Header,
    payload: []const u8,
) void {
    _ = source;
    const rec: *TransportRecordingCtx = @ptrCast(@alignCast(ctx.?));
    assert(payload.len <= rec.payload.len);
    @memcpy(rec.payload[0..payload.len], payload);
    rec.payload_len = @intCast(payload.len);
    rec.captured_header = header;
    rec.captured_conn_index = conn_index;
    rec.received_count += 1;
}

test "transport round-trip: encoded delta survives sendto/recvfrom intact" {
    const gpa = testing.allocator;

    // Build a non-trivial snapshot.
    const latest = try freshSnapshot(gpa);
    defer gpa.destroy(latest);
    const decoded = try freshSnapshot(gpa);
    defer gpa.destroy(decoded);

    latest.tick = 1234;
    latest.player_count = 3;
    var i: u32 = 0;
    while (i < 3) : (i += 1) latest.players[i] = samplePlayer(i + 1);

    // Encode locally.
    var encoded_buf: [MAX_DELTA_BYTES]u8 = undefined;
    const encoded_n = try encodeDelta(latest, null, &encoded_buf);
    try testing.expect(encoded_n > PLAYER_BLOCKS_OFFSET);
    try testing.expect(encoded_n <= limits.MAX_PACKET_PAYLOAD_BYTES);

    // Spin up two transports on loopback. We bind *both* to
    // INADDR_LOOPBACK so the auto-discovered local endpoints have a
    // routable address — `transportInitClient` binds INADDR_ANY,
    // and `sendto` on a 0.0.0.0 target endpoint fails. The role
    // distinction (server/client) is policy that the handshake
    // module enforces; at the transport level both sides are
    // peers, so using `transportInitServer` for both is correct
    // for a mechanism-level test.
    var server: transport.Transport = undefined;
    try transport.transportInitServer(&server, .{
        .host_addr = socket.INADDR_LOOPBACK,
        .host_port = 0,
        ._pad = 0,
    });
    defer transport.transportDeinit(&server);

    var client: transport.Transport = undefined;
    try transport.transportInitServer(&client, .{
        .host_addr = socket.INADDR_LOOPBACK,
        .host_port = 0,
        ._pad = 0,
    });
    defer transport.transportDeinit(&client);

    const server_endpoint = try transport.transportLocalEndpoint(&server);

    // Server allocates a client slot manually (skipping handshake
    // for this mechanism-level test — the handshake's own tests
    // exercise that path).
    const client_endpoint = try transport.transportLocalEndpoint(&client);
    const server_slot = try transport.transportCreateConnection(&server, client_endpoint, 0);
    const client_slot = try transport.transportCreateConnection(&client, server_endpoint, 0);

    // Server sends the encoded delta as a snapshot-typed packet.
    try transport.transportSendTo(
        &server,
        server_slot,
        packet.PacketType.snapshot,
        encoded_buf[0..encoded_n],
        @intCast(latest.tick),
    );

    // Client drains until it sees the packet.
    var ctx = TransportRecordingCtx{
        .payload = undefined,
        .payload_len = 0,
        .captured_header = undefined,
        .captured_conn_index = null,
        .received_count = 0,
    };
    var attempts: u32 = 0;
    while (attempts < STEP_RETRY_CAP and ctx.received_count == 0) : (attempts += 1) {
        _ = transport.transportPollOnce(&client, 0, &ctx, recordingTransportHandler);
    }
    try testing.expectEqual(@as(u32, 1), ctx.received_count);
    try testing.expectEqual(@backingInt(packet.PacketType.snapshot), ctx.captured_header.packet_type);
    try testing.expectEqual(client_slot, ctx.captured_conn_index.?);
    try testing.expectEqual(encoded_n, ctx.payload_len);

    // Decode on the client side; verify it matches the original.
    try decodeDelta(ctx.payload[0..ctx.payload_len], null, decoded);
    try testing.expectEqual(latest.tick, decoded.tick);
    try testing.expectEqual(latest.player_count, decoded.player_count);
    i = 0;
    while (i < latest.player_count) : (i += 1) {
        try testing.expect(playerApproxEqual(latest.players[i], decoded.players[i]));
    }
}

test "determinism: two encodes of the same (latest, baseline) produce byte-identical bytes" {
    const gpa = testing.allocator;
    const latest = try freshSnapshot(gpa);
    defer gpa.destroy(latest);
    const baseline = try freshSnapshot(gpa);
    defer gpa.destroy(baseline);

    latest.tick = 500;
    baseline.tick = 499;
    latest.player_count = 4;
    baseline.player_count = 4;
    var i: u32 = 0;
    while (i < 4) : (i += 1) {
        baseline.players[i] = samplePlayer(i);
        latest.players[i] = samplePlayer(i + 1); // Different from baseline.
    }

    var buf_a: [MAX_DELTA_BYTES]u8 = undefined;
    var buf_b: [MAX_DELTA_BYTES]u8 = undefined;
    const n_a = try encodeDelta(latest, baseline, &buf_a);
    const n_b = try encodeDelta(latest, baseline, &buf_b);
    try testing.expectEqual(n_a, n_b);
    try testing.expect(std.mem.eql(u8, buf_a[0..n_a], buf_b[0..n_b]));
}

// -----------------------------------------------------------------------------
// pickBaseline tests
// -----------------------------------------------------------------------------

/// Build a freshly-zeroed `Connection` in the `connected` state,
/// suitable for `pickBaseline` tests. The endpoint is a sentinel
/// loopback value — no real socket, no actual peer.
fn samplePeerConnection(received_anything: bool, acked_seq: u32) connection.Connection {
    var c = std.mem.zeroes(connection.Connection);
    // The `socket.Endpoint` zero-init is a valid "unbound"
    // sentinel; bumping the port to 1 satisfies the
    // `transportLookupConnection` invariant that disconnected /
    // invalid slots have `host_port == 0`. We never call any
    // transport function on this struct — it's purely test
    // input for `pickBaseline`.
    c.endpoint = .{ .host_addr = 0x7F000001, .host_port = 1, ._pad = 0 };
    c.state = .connected;
    c.latest_acked_received_anything = received_anything;
    c.latest_acked_outgoing_sequence = acked_seq;
    c.latest_acked_outgoing_bits = 0;
    return c;
}

test "pickBaseline: peer never acked anything → full snapshot" {
    const gpa = testing.allocator;
    const history = try gpa.create(snapshot_history.SnapshotHistory);
    defer gpa.destroy(history);
    snapshot_history.initInPlace(history);

    var ring: baseline_ring.BaselineRing = undefined;
    baseline_ring.init(&ring);

    // Even with a fully-populated history and ring, the peer's
    // "never acked" flag is the dominant signal.
    const src = try gpa.create(snapshot.WorldSnapshot);
    defer gpa.destroy(src);
    src.* = std.mem.zeroes(snapshot.WorldSnapshot);
    src.tick = 50;
    snapshot_history.record(history, src);
    baseline_ring.record(&ring, 7, 50);

    const conn = samplePeerConnection(false, 0);
    const decision = pickBaseline(&conn, &ring, history);
    try testing.expect(decision.baseline == null);
    try testing.expectEqual(BaselineMissReason.peer_never_acked, decision.miss_reason);
}

test "pickBaseline: ack present but sequence not in ring → fallback + correct miss reason" {
    const gpa = testing.allocator;
    const history = try gpa.create(snapshot_history.SnapshotHistory);
    defer gpa.destroy(history);
    snapshot_history.initInPlace(history);

    var ring: baseline_ring.BaselineRing = undefined;
    baseline_ring.init(&ring);
    // Ring has *some* pair, but not for `acked_seq = 999`.
    baseline_ring.record(&ring, 7, 50);

    const conn = samplePeerConnection(true, 999);
    const decision = pickBaseline(&conn, &ring, history);
    try testing.expect(decision.baseline == null);
    try testing.expectEqual(
        BaselineMissReason.sequence_not_in_baseline_ring,
        decision.miss_reason,
    );
}

test "pickBaseline: sequence in ring but tick not in history → fallback + correct miss reason" {
    const gpa = testing.allocator;
    const history = try gpa.create(snapshot_history.SnapshotHistory);
    defer gpa.destroy(history);
    snapshot_history.initInPlace(history);

    var ring: baseline_ring.BaselineRing = undefined;
    baseline_ring.init(&ring);
    // Peer acked sequence=7, which we recorded for tick=50 — but
    // we never inserted tick=50 into the history.
    baseline_ring.record(&ring, 7, 50);

    const conn = samplePeerConnection(true, 7);
    const decision = pickBaseline(&conn, &ring, history);
    try testing.expect(decision.baseline == null);
    try testing.expectEqual(BaselineMissReason.tick_not_in_history, decision.miss_reason);
}

test "pickBaseline: success path returns the right history pointer" {
    const gpa = testing.allocator;
    const history = try gpa.create(snapshot_history.SnapshotHistory);
    defer gpa.destroy(history);
    snapshot_history.initInPlace(history);

    var ring: baseline_ring.BaselineRing = undefined;
    baseline_ring.init(&ring);

    // Populate history at three distinct ticks; record matching
    // (sequence, tick) pairs in the ring so `pickBaseline` finds
    // the middle one cleanly.
    const src = try gpa.create(snapshot.WorldSnapshot);
    defer gpa.destroy(src);
    var t: u32 = 0;
    while (t < 3) : (t += 1) {
        src.* = std.mem.zeroes(snapshot.WorldSnapshot);
        src.tick = 100 + t;
        src.player_count = t + 1;
        snapshot_history.record(history, src);
        baseline_ring.record(&ring, 50 + t, 100 + t);
    }

    const conn = samplePeerConnection(true, 51); // middle pair
    const decision = pickBaseline(&conn, &ring, history);
    try testing.expect(decision.baseline != null);
    try testing.expectEqual(BaselineMissReason.none, decision.miss_reason);
    try testing.expectEqual(@as(u64, 101), decision.baseline.?.tick);
    try testing.expectEqual(@as(u32, 2), decision.baseline.?.player_count);
}

test "pickBaseline + encodeDelta + decodeDelta: end-to-end with a real baseline" {
    // The motivating round-trip: a server-side encode picks the
    // baseline through `pickBaseline`, ships the delta over a
    // notional wire, and the client decodes against the same
    // baseline (which the test fixture stands in for). Verifies
    // the three modules compose correctly.
    const gpa = testing.allocator;
    const history = try gpa.create(snapshot_history.SnapshotHistory);
    defer gpa.destroy(history);
    snapshot_history.initInPlace(history);

    var ring: baseline_ring.BaselineRing = undefined;
    baseline_ring.init(&ring);

    // Server's snapshot at tick 200, sent under sequence 88.
    const baseline = try freshSnapshot(gpa);
    defer gpa.destroy(baseline);
    baseline.tick = 200;
    baseline.player_count = 3;
    var i: u32 = 0;
    while (i < 3) : (i += 1) baseline.players[i] = samplePlayer(i + 1);

    snapshot_history.record(history, baseline);
    baseline_ring.record(&ring, 88, 200);

    // Server's next snapshot at tick 201: player 0's health
    // changed; everyone else identical to baseline.
    const latest = try freshSnapshot(gpa);
    defer gpa.destroy(latest);
    latest.* = baseline.*;
    latest.tick = 201;
    latest.players[0].health = 42;

    // Peer acked sequence 88. `pickBaseline` should select the
    // tick-200 history slot.
    const conn = samplePeerConnection(true, 88);
    const decision = pickBaseline(&conn, &ring, history);
    try testing.expect(decision.baseline != null);
    try testing.expectEqual(BaselineMissReason.none, decision.miss_reason);
    try testing.expectEqual(@as(u64, 200), decision.baseline.?.tick);

    // Encode against the picked baseline.
    var enc_buf: [MAX_DELTA_BYTES]u8 = undefined;
    const n = try encodeDelta(latest, decision.baseline, &enc_buf);
    // One per-player block (player 0, FIELD_HEALTH only) =
    // 16 (header) + 32 (ids block) + 1 (mask byte) + 2 (health) = 51.
    try testing.expectEqual(@as(u32, PLAYER_BLOCKS_OFFSET + 1 + 2), n);

    // Decode on the receiver side, also using the picked baseline
    // (the receiver looks up by `baseline_tick` field in the
    // header; here we pass it directly since we know the test
    // fixture).
    const decoded = try freshSnapshot(gpa);
    defer gpa.destroy(decoded);
    try decodeDelta(enc_buf[0..n], decision.baseline, decoded);
    try testing.expectEqual(@as(u64, 201), decoded.tick);
    try testing.expectEqual(@as(u32, 3), decoded.player_count);
    try testing.expectEqual(@as(u16, 42), decoded.players[0].health);
    // Players 1 and 2 carried over from baseline bit-exact (struct copy).
    try testing.expect(playerBitsEqual(baseline.players[1], decoded.players[1]));
    try testing.expect(playerBitsEqual(baseline.players[2], decoded.players[2]));
}

test "pickBaseline: ring eviction simulates a long-RTT peer correctly" {
    // Stress: send `BASELINE_RING_CAPACITY + 1` snapshots into the
    // baseline ring; the first sequence is evicted from the ring.
    // A peer that acks that evicted sequence triggers the
    // `sequence_not_in_baseline_ring` fallback — the ring miss is
    // the dominant signal regardless of history state.
    //
    // We deliberately record ONLY into the ring, not into the
    // history, so the test attributes the fallback to the ring's
    // eviction policy and not to the (separately-tested) history
    // lookup. The composition's job is to surface the *first*
    // miss reason it hits, and ring lookup precedes history
    // lookup in the call chain.
    var ring: baseline_ring.BaselineRing = undefined;
    baseline_ring.init(&ring);

    const gpa = testing.allocator;
    const history = try gpa.create(snapshot_history.SnapshotHistory);
    defer gpa.destroy(history);
    snapshot_history.initInPlace(history);

    // Fill the ring exactly with (sequence=i+1, tick=i+1) pairs.
    var i: u32 = 0;
    while (i < baseline_ring.BASELINE_RING_CAPACITY) : (i += 1) {
        baseline_ring.record(&ring, i + 1, i + 1);
    }
    // sequence=1 is in the ring at this point. Lookup returns its
    // tick (1), and the history miss path will fire because we
    // didn't populate history — confirms that the ring lookup
    // succeeded and the fallback is attributed to the *next*
    // step (history), not to the ring.
    {
        const conn = samplePeerConnection(true, 1);
        const decision = pickBaseline(&conn, &ring, history);
        try testing.expect(decision.baseline == null);
        try testing.expectEqual(
            BaselineMissReason.tick_not_in_history,
            decision.miss_reason,
        );
    }

    // One more record evicts (sequence=1, tick=1) from the ring.
    // The peer that still references seq=1 now sees the ring miss
    // *before* the history is even consulted — the miss reason
    // changes from `tick_not_in_history` (history was empty) to
    // `sequence_not_in_baseline_ring` (ring lost the entry).
    baseline_ring.record(
        &ring,
        baseline_ring.BASELINE_RING_CAPACITY + 1,
        baseline_ring.BASELINE_RING_CAPACITY + 1,
    );

    const conn = samplePeerConnection(true, 1);
    const decision = pickBaseline(&conn, &ring, history);
    try testing.expect(decision.baseline == null);
    try testing.expectEqual(
        BaselineMissReason.sequence_not_in_baseline_ring,
        decision.miss_reason,
    );
}

// =============================================================================
// Pass 8.7.4 — player_ids wire-format round-trip
// =============================================================================
//
// These tests pin the wire format for the `player_ids` block:
// always 32 bytes immediately after the 16-byte header, always
// fully transmitted (never delta-encoded), and the decoder copies
// it verbatim into `out.player_ids`.

test "player_ids: round-trip preserves host sentinel at slot 0" {
    const gpa = testing.allocator;
    const latest = try freshSnapshot(gpa);
    defer gpa.destroy(latest);
    const decoded = try freshSnapshot(gpa);
    defer gpa.destroy(decoded);

    latest.tick = 7;
    latest.player_count = 1;
    latest.players[0] = samplePlayer(1);
    latest.player_ids[0] = snapshot.PLAYER_ID_HOST;
    // Trailing slots intentionally left at the producer hygiene
    // value so the round-trip can verify them.
    var i: u32 = 1;
    while (i < limits.MAX_PLAYERS) : (i += 1) {
        latest.player_ids[i] = snapshot.PLAYER_ID_NONE;
    }

    var buf: [MAX_DELTA_BYTES]u8 = undefined;
    const n = try encodeDelta(latest, null, &buf);
    try testing.expectEqual(PLAYER_BLOCKS_OFFSET + MAX_PLAYER_BLOCK_BYTES, n);

    try decodeDelta(buf[0..n], null, decoded);
    try testing.expectEqual(snapshot.PLAYER_ID_HOST, decoded.player_ids[0]);
    // Trailing slots match the producer's sentinel.
    try testing.expectEqual(snapshot.PLAYER_ID_NONE, decoded.player_ids[1]);
    try testing.expectEqual(
        snapshot.PLAYER_ID_NONE,
        decoded.player_ids[limits.MAX_PLAYERS - 1],
    );
}

test "player_ids: round-trip preserves multi-peer ids in slot order" {
    const gpa = testing.allocator;
    const latest = try freshSnapshot(gpa);
    defer gpa.destroy(latest);
    const decoded = try freshSnapshot(gpa);
    defer gpa.destroy(decoded);

    latest.tick = 50;
    latest.player_count = 5;
    // Host + four peers at connection slots 3, 8, 12, 17.
    latest.player_ids[0] = snapshot.PLAYER_ID_HOST;
    latest.player_ids[1] = 3;
    latest.player_ids[2] = 8;
    latest.player_ids[3] = 12;
    latest.player_ids[4] = 17;
    var i: u32 = 5;
    while (i < limits.MAX_PLAYERS) : (i += 1) {
        latest.player_ids[i] = snapshot.PLAYER_ID_NONE;
    }
    i = 0;
    while (i < 5) : (i += 1) {
        latest.players[i] = samplePlayer(i + 1);
    }

    var buf: [MAX_DELTA_BYTES]u8 = undefined;
    const n = try encodeDelta(latest, null, &buf);
    try decodeDelta(buf[0..n], null, decoded);

    try testing.expectEqual(snapshot.PLAYER_ID_HOST, decoded.player_ids[0]);
    try testing.expectEqual(@as(u8, 3), decoded.player_ids[1]);
    try testing.expectEqual(@as(u8, 8), decoded.player_ids[2]);
    try testing.expectEqual(@as(u8, 12), decoded.player_ids[3]);
    try testing.expectEqual(@as(u8, 17), decoded.player_ids[4]);
    try testing.expectEqual(snapshot.PLAYER_ID_NONE, decoded.player_ids[5]);
}

test "player_ids: decode overwrites stale ids in `out`" {
    // Pin the "wire format is authoritative for identity" rule.
    // If `out.player_ids[]` carried stale values from a previous
    // snapshot decode, the decoder must overwrite them with the
    // wire copy. Otherwise the client's slot-by-id lookup would
    // see a phantom peer.
    const gpa = testing.allocator;
    const latest = try freshSnapshot(gpa);
    defer gpa.destroy(latest);
    const decoded = try freshSnapshot(gpa);
    defer gpa.destroy(decoded);

    // Pre-populate `decoded.player_ids` with garbage so a no-op
    // decode would leave them in place.
    decoded.* = std.mem.zeroes(snapshot.WorldSnapshot);
    var i: u32 = 0;
    while (i < limits.MAX_PLAYERS) : (i += 1) {
        decoded.player_ids[i] = 0xAB;
    }

    latest.tick = 1;
    latest.player_count = 2;
    latest.player_ids[0] = snapshot.PLAYER_ID_HOST;
    latest.player_ids[1] = 6;
    i = 2;
    while (i < limits.MAX_PLAYERS) : (i += 1) {
        latest.player_ids[i] = snapshot.PLAYER_ID_NONE;
    }
    latest.players[0] = samplePlayer(1);
    latest.players[1] = samplePlayer(2);

    var buf: [MAX_DELTA_BYTES]u8 = undefined;
    const n = try encodeDelta(latest, null, &buf);
    try decodeDelta(buf[0..n], null, decoded);

    try testing.expectEqual(snapshot.PLAYER_ID_HOST, decoded.player_ids[0]);
    try testing.expectEqual(@as(u8, 6), decoded.player_ids[1]);
    // The 0xAB garbage was replaced with PLAYER_ID_NONE everywhere
    // past `player_count`.
    try testing.expectEqual(snapshot.PLAYER_ID_NONE, decoded.player_ids[2]);
    try testing.expectEqual(
        snapshot.PLAYER_ID_NONE,
        decoded.player_ids[limits.MAX_PLAYERS - 1],
    );
}

test "player_ids: ids block is always present even when no fields change" {
    // Steady-state heartbeat: latest == baseline content-wise but
    // the `player_ids[]` block still ships on every encoded delta.
    // The receiver's identity lookup must work even on the all-
    // baseline-redundant path.
    const gpa = testing.allocator;
    const latest = try freshSnapshot(gpa);
    defer gpa.destroy(latest);
    const baseline = try freshSnapshot(gpa);
    defer gpa.destroy(baseline);
    const decoded = try freshSnapshot(gpa);
    defer gpa.destroy(decoded);

    latest.tick = 100;
    baseline.tick = 99;
    latest.player_count = 3;
    baseline.player_count = 3;
    var i: u32 = 0;
    while (i < 3) : (i += 1) {
        const p = samplePlayer(i + 1);
        latest.players[i] = p;
        baseline.players[i] = p;
    }
    latest.player_ids[0] = snapshot.PLAYER_ID_HOST;
    latest.player_ids[1] = 2;
    latest.player_ids[2] = 5;
    i = 3;
    while (i < limits.MAX_PLAYERS) : (i += 1) {
        latest.player_ids[i] = snapshot.PLAYER_ID_NONE;
    }

    var buf: [MAX_DELTA_BYTES]u8 = undefined;
    const n = try encodeDelta(latest, baseline, &buf);
    // Header + ids — no per-player blocks.
    try testing.expectEqual(PLAYER_BLOCKS_OFFSET, n);

    try decodeDelta(buf[0..n], baseline, decoded);
    try testing.expectEqual(@as(u8, 2), decoded.player_ids[1]);
    try testing.expectEqual(@as(u8, 5), decoded.player_ids[2]);
}
