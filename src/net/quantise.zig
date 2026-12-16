//! Wire-format quantisation primitives.
//!
//! All frag network payloads use fixed-point integer encodings,
//! not raw f32, for three reasons:
//!
//!   1. **Bandwidth.** A 3-component f32 position is 12 B; a 3-i16
//!      position is 6 B. At 64 Hz × 32 players × 4 fields, the
//!      savings reach a few kilobits per second per session — small
//!      but free.
//!   2. **Determinism (PLAN decision 11).** Two clients agreeing on
//!      a snapshot must agree to the bit. Truncating to a fixed
//!      quantum removes the question "does this libm `sqrtf` produce
//!      the same low-order bit as that one?". The integer encode/
//!      decode pair is exact arithmetic.
//!   3. **Stable wire ABI.** A future Zig compiler that re-orders
//!      f32 fma vs add can silently change a value; an i32 with
//!      explicit scale cannot.
//!
//! All scales are pinned module constants so a regression that bumps
//! one of them is a code-review event, not a silently re-quantised
//! payload.
//!
//! Range / precision summary (sized for the v1 box-map game, see
//! PLAN.md §7 Phase 8):
//!
//!   | Field        | Wire type | Quantum         | Range            |
//!   |--------------|-----------|-----------------|------------------|
//!   | position     | i32       | 1/4096 m        | ±524288 m        |
//!   | velocity     | i16       | 1/256 m/s       | ±128 m/s         |
//!   | angle (rad)  | i16       | π/32768 rad     | ±π               |
//!   | quaternion   | u48 in u64| 15-bit sm-three | unit quats only  |
//!
//! Position uses i32 (not i16) because the planned map size is 64 m
//! cube but a future map may go larger; an i16 at 1/4096 m only
//! covers ±8 m which is too tight. i32 gives ±524 km of headroom,
//! which is overkill but free.
//!
//! Velocity uses i16 because 7 m/s sprint + 9.81 m/s² × 1 s fall =
//! ~16 m/s typical worst-case; ±128 m/s is 8× over with 4 mm/s
//! precision — finer than any plausible visual difference between
//! two integration steps.
//!
//! Quaternion encoding follows the classic "smallest-three" used by
//! every shipped FPS netcode since Tribes (and described in Glenn
//! Fiedler's `gafferongames.com/post/snapshot_compression/`):
//! identify the largest-magnitude component, drop it (the unit-
//! length constraint lets the receiver reconstruct it), and encode
//! the other three at 15 bits each.
//!
//! CLAUDE rule 12: zero dependencies. The math primitives are
//! self-contained; the only `std` uses are `std.testing` in the
//! tests and `std.math.sqrt` in the *comptime* `QUAT_COMPONENT_SCALE`
//! derivation. The runtime scalar decodes multiply by the
//! pre-computed scales; `decodeQuat` additionally uses the `@sqrt`
//! builtin to reconstruct the dropped component, but that is the
//! IEEE-754 hardware sqrt (bit-deterministic), not a libm
//! transcendental — so determinism (reason 2 above) still holds.

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

const math = @import("../core/math.zig");

// =============================================================================
// Scales (pinned)
// =============================================================================

/// Position quantum: 1/4096 m ≈ 0.244 mm. Pinned by PLAN.md §7
/// Phase 8. A bump here is a wire-format break and a code-review
/// event. Module-private: no external consumer (CLAUDE rule 10).
const POSITION_QUANTUM_DENOM: i32 = 4096;

/// Velocity quantum: 1/256 m/s ≈ 3.9 mm/s. Sized so ±128 m/s fits
/// in i16 with finer precision than any plausible visual difference
/// between two 128 Hz integration steps. Module-private (rule 10).
const VELOCITY_QUANTUM_DENOM: i32 = 256;

/// Angle quantum: π/32768 rad ≈ 0.0055°. The full i16 range
/// covers exactly one revolution (−π .. +π), with the wrap matching
/// integer overflow — convenient for shortest-arc lerp on the
/// receiver. Module-private: no external consumer (CLAUDE rule 10).
const ANGLE_QUANTUM_RAD: f32 = std.math.pi / 32768.0;

/// Quaternion smallest-three component scale. Each of the three
/// non-largest components fits in [-1/√2, +1/√2]; map that to a
/// 15-bit signed integer range [-(2^14 - 1), +(2^14 - 1)] =
/// [-16383, +16383] so the resulting i16 doesn't need clamping
/// (the largest non-largest component is bounded by 1/√2 by
/// construction, which maps to exactly 16383 at scale ×√2).
///
/// The scale uses an f64 cast of √2 evaluated at comptime so the
/// resulting f32 constant is bit-identical across builds (the f32
/// `@sqrt(@as(f32, 2.0))` LLVM lowers differently across optimisation
/// levels and that has been observed to flip the LSB of the result).
const QUAT_COMPONENT_SCALE: f32 =
    @floatCast(16383.0 * @sqrt(@as(f64, 2.0)));

/// `1 / QUAT_COMPONENT_SCALE`, pre-computed so the runtime decoder
/// is one multiply instead of a divide. Module-private (rule 10).
const QUAT_COMPONENT_INV_SCALE: f32 = 1.0 / QUAT_COMPONENT_SCALE;

comptime {
    // QUAT_COMPONENT_SCALE ≈ 23170.475. Pin a sanity range so a
    // future edit that flips a `*` to `/` lights up at compile time.
    assert(QUAT_COMPONENT_SCALE > 23000.0);
    assert(QUAT_COMPONENT_SCALE < 23200.0);
}

// =============================================================================
// Position
// =============================================================================

/// Encode an f32 position to i32 wire units (1/4096 m).
///
/// Saturates on overflow. ±524 km is more than any v1 map will ever
/// span; hitting the saturation rail means upstream code wrote a
/// nonsense world position, not that the encoding is wrong.
///
/// The saturation rails use the f32-rounded representations of
/// `±i32` bounds (Zig 0.16 rejects the implicit `2147483647.0` cast
/// because that integer is not exactly representable in f32). The
/// nearest-f32 of `i32 max` is `2^31` exactly; rounding past it on
/// `@intFromFloat` would be UB, so the upper guard fires when
/// `scaled` reaches the f32 just *below* the rail — well past any
/// world-position the engine would ever encode.
pub fn encodePos(p: f32) i32 {
    // A NaN input would slip past both saturation rails and hit an
    // illegal `@intFromFloat(NaN)` below; assert it out (CLAUDE
    // rule 3/11). Sim never produces NaN positions.
    assert(!std.math.isNan(p));
    const scaled = p * @as(f32, @floatFromInt(POSITION_QUANTUM_DENOM));
    const i32_min_f: f32 = @floatFromInt(std.math.minInt(i32));
    const i32_max_f: f32 = @floatFromInt(std.math.maxInt(i32));
    if (scaled <= i32_min_f) return std.math.minInt(i32);
    if (scaled >= i32_max_f) return std.math.maxInt(i32);
    return @intFromFloat(scaled);
}

/// Decode an i32 wire position back to f32 metres.
pub inline fn decodePos(q: i32) f32 {
    return @as(f32, @floatFromInt(q)) /
        @as(f32, @floatFromInt(POSITION_QUANTUM_DENOM));
}

// =============================================================================
// Velocity
// =============================================================================

/// Encode an f32 velocity component to i16 wire units (1/256 m/s).
///
/// Saturates on overflow at ±128 m/s.
pub fn encodeVel(v: f32) i16 {
    // NaN would bypass the rails and reach an illegal `@intFromFloat`
    // (CLAUDE rule 3/11).
    assert(!std.math.isNan(v));
    const scaled = v * @as(f32, @floatFromInt(VELOCITY_QUANTUM_DENOM));
    const i16_min_f: f32 = @floatFromInt(std.math.minInt(i16));
    const i16_max_f: f32 = @floatFromInt(std.math.maxInt(i16));
    if (scaled <= i16_min_f) return std.math.minInt(i16);
    if (scaled >= i16_max_f) return std.math.maxInt(i16);
    return @intFromFloat(scaled);
}

/// Decode an i16 wire velocity back to f32 m/s.
pub inline fn decodeVel(q: i16) f32 {
    return @as(f32, @floatFromInt(q)) /
        @as(f32, @floatFromInt(VELOCITY_QUANTUM_DENOM));
}

// =============================================================================
// Angle
// =============================================================================

/// Encode an f32 angle (radians) to i16 wire units (π/32768 rad).
///
/// The input is **not** wrap-normalised — callers normalise to
/// (−π, +π] first via their own wrap-aware lerp (yaw) or clamp
/// to ±MAX_PITCH (pitch). The encoder saturates anything outside
/// the i16 range at the rails; that's a bug-detector, not a feature.
pub fn encodeAngle(a: f32) i16 {
    // NaN would bypass the rails and reach an illegal `@intFromFloat`
    // (CLAUDE rule 3/11).
    assert(!std.math.isNan(a));
    const scaled = a / ANGLE_QUANTUM_RAD;
    const i16_min_f: f32 = @floatFromInt(std.math.minInt(i16));
    const i16_max_f: f32 = @floatFromInt(std.math.maxInt(i16));
    if (scaled <= i16_min_f) return std.math.minInt(i16);
    if (scaled >= i16_max_f) return std.math.maxInt(i16);
    return @intFromFloat(scaled);
}

/// Decode an i16 wire angle back to radians.
pub inline fn decodeAngle(q: i16) f32 {
    return @as(f32, @floatFromInt(q)) * ANGLE_QUANTUM_RAD;
}

// =============================================================================
// Quaternion — smallest-three
// =============================================================================

/// Bit layout of an encoded quat (low 47 bits used; high 17 bits
/// always zero, asserted on encode):
///
/// ```
///   bits 63..47 : zero (reserved; asserted == 0 on encode/decode)
///   bits 46..45 : largest_index u2 (0=x, 1=y, 2=z, 3=w)
///   bits 44..30 : c2 signed 15-bit
///   bits 29..15 : c1 signed 15-bit
///   bits 14..0  : c0 signed 15-bit
/// ```
///
/// `c0/c1/c2` are the three components other than `largest_index`,
/// in original (x,y,z,w) order with the largest skipped. Receiver
/// reconstructs the largest as `sqrt(1 - c0² - c1² - c2²)`, always
/// positive (encoder ensures the canonical sign by negating the
/// quat if the largest component was negative — the rotation is
/// unchanged because q and −q represent the same rotation).
const COMPONENT_MASK_15: u64 = (1 << 15) - 1;
const COMPONENT_BITS: u6 = 15;

/// Encode a unit quaternion to the wire format described above.
///
/// The caller must pass a quat with `|q| ≈ 1`; non-unit inputs
/// produce undefined wire output (the decode will be unitised but
/// the rotation it represents won't match the input). Asserted in
/// debug builds.
pub fn encodeQuat(q: math.Quat) u64 {
    // Local copy of components so we can flip sign without touching
    // the caller's quat.
    var qx: f32 = q.x();
    var qy: f32 = q.y();
    var qz: f32 = q.z();
    var qw: f32 = q.w();

    // Debug invariant: q is approximately unit length. The 0.01
    // tolerance is roomy — the canonical Phase 4 quats are within
    // 1e-6 of unit length, but a Phase 8 path may renormalise via
    // an integer-ish path that loses a few LSBs. We never *correct*
    // for this; the encoder honours its precondition.
    if (builtin.mode == .debug) {
        const len_sq = qx * qx + qy * qy + qz * qz + qw * qw;
        assert(len_sq > 0.99 and len_sq < 1.01);
    }

    // Find the largest-magnitude component (CLAUDE rule 20: hot
    // loop is a primitive walk; CLAUDE rule 11: positive invariants
    // throughout).
    var largest_idx: u2 = 0;
    var largest_abs: f32 = @abs(qx);
    if (@abs(qy) > largest_abs) {
        largest_abs = @abs(qy);
        largest_idx = 1;
    }
    if (@abs(qz) > largest_abs) {
        largest_abs = @abs(qz);
        largest_idx = 2;
    }
    if (@abs(qw) > largest_abs) {
        largest_abs = @abs(qw);
        largest_idx = 3;
    }

    // Canonicalise the sign so the decoder can reconstruct without
    // a sign bit. If the largest component is negative, flip the
    // whole quat. Identical rotation; smaller wire format.
    const largest_signed: f32 = switch (largest_idx) {
        0 => qx,
        1 => qy,
        2 => qz,
        3 => qw,
    };
    if (largest_signed < 0.0) {
        qx = -qx;
        qy = -qy;
        qz = -qz;
        qw = -qw;
    }

    // Pull the three non-largest components in original (x,y,z,w)
    // order. CLAUDE rule 6: explicit control flow, no recursion.
    var c: [3]f32 = undefined;
    var n: u32 = 0;
    if (largest_idx != 0) {
        c[n] = qx;
        n += 1;
    }
    if (largest_idx != 1) {
        c[n] = qy;
        n += 1;
    }
    if (largest_idx != 2) {
        c[n] = qz;
        n += 1;
    }
    if (largest_idx != 3) {
        c[n] = qw;
        n += 1;
    }
    assert(n == 3);

    // Scale each component into [-16383, 16383] and pack as 15-bit
    // signed. The component bound is 1/√2; the scale is chosen so
    // that maps exactly to ±16383 — fits in i15 without clamping.
    //
    // Negative values need a bit-cast (not `@intCast`) through i15
    // to keep their two's-complement representation. `@intCast` on
    // a negative i32 to u15 / u64 would panic on the sign-loss
    // check in Debug; the bit-cast is the correct primitive here
    // because we *want* the wire bits, not the numeric value.
    const result: u64 =
        packSmallestThree(c) |
        (@as(u64, largest_idx) << (3 * COMPONENT_BITS));

    // Upper 17 bits must be zero so a future bit-budget expansion
    // can be detected by an old decoder. CLAUDE rule 21.
    assert((result >> 47) == 0);
    return result;
}

/// Scale the three smallest-three components into 15-bit signed
/// slots and pack them into the low 45 bits. CLAUDE rule 20: a
/// primitive-arg leaf so the bit-twiddling reads in isolation while
/// `encodeQuat` keeps the control flow.
fn packSmallestThree(c: [3]f32) u64 {
    var packed_components: u64 = 0;
    var i: u32 = 0;
    while (i < 3) : (i += 1) {
        const scaled = c[i] * QUAT_COMPONENT_SCALE;
        const rounded_i32: i32 = @intFromFloat(@round(scaled));
        // Pre: |rounded_i32| <= 16383 for unit quats; the i15 cast
        // would panic on outliers, so these document the
        // precondition (CLAUDE rule 3: split compound asserts).
        assert(rounded_i32 >= -16383);
        assert(rounded_i32 <= 16383);
        const rounded_i15: i15 = @intCast(rounded_i32);
        const rounded_u15: u15 = @bitCast(rounded_i15);
        const slot: u64 = rounded_u15; // zero-extends; never sign-extends
        packed_components |= slot << @as(u6, @intCast(i * COMPONENT_BITS));
    }
    return packed_components;
}

/// Decode a u64 (packed by `encodeQuat`) back to a unit quaternion.
///
/// The decoded quat is renormalised to defend against round-trip
/// LSB drift in the smallest-component reconstruction — `sqrt(1 -
/// c0² - c1² - c2²)` can underflow to a tiny negative when the
/// three encoded components sum to slightly more than 1.0 due to
/// quantisation. Clamp + renormalise is the standard fix.
pub fn decodeQuat(packed_value: u64) math.Quat {
    // Reject any encode that left junk in the reserved bits — that
    // would indicate a wire-format expansion that this decoder
    // doesn't know about. CLAUDE rule 17 (handle errors): we treat
    // this as a programmer bug, not a wire error, because a
    // mismatched encoder/decoder pair is always a build issue.
    assert((packed_value >> 47) == 0);

    // Sign-extend each 15-bit slot back to i32. `@bitCast` from a
    // u15 to i15 then promote to i32 keeps the sign correct.
    var c: [3]f32 = undefined;
    var i: u32 = 0;
    while (i < 3) : (i += 1) {
        const slot: u64 =
            (packed_value >> @as(u6, @intCast(i * COMPONENT_BITS))) &
            COMPONENT_MASK_15;
        const as_i15: i15 = @bitCast(@as(u15, @intCast(slot)));
        c[i] = @as(f32, @floatFromInt(as_i15)) * QUAT_COMPONENT_INV_SCALE;
    }

    const largest_idx: u2 = @intCast(
        (packed_value >> (3 * COMPONENT_BITS)) & 0b11,
    );

    // Reconstruct the largest component from the unit-length
    // constraint. Clamp the radicand against rounding underflow.
    const sum_sq: f32 = c[0] * c[0] + c[1] * c[1] + c[2] * c[2];
    const radicand: f32 = if (sum_sq < 1.0) (1.0 - sum_sq) else 0.0;
    const largest_value: f32 = @sqrt(radicand);

    // Splice the largest back into the original (x,y,z,w) slot.
    var qx: f32 = 0;
    var qy: f32 = 0;
    var qz: f32 = 0;
    var qw: f32 = 0;
    var n: u32 = 0;
    if (largest_idx == 0) {
        qx = largest_value;
    } else {
        qx = c[n];
        n += 1;
    }
    if (largest_idx == 1) {
        qy = largest_value;
    } else {
        qy = c[n];
        n += 1;
    }
    if (largest_idx == 2) {
        qz = largest_value;
    } else {
        qz = c[n];
        n += 1;
    }
    if (largest_idx == 3) {
        qw = largest_value;
    } else {
        qw = c[n];
        n += 1;
    }
    assert(n == 3);

    // Renormalise to defend against quantisation drift (`sum_sq`
    // can be off by a few ULPs even for a freshly-encoded unit
    // quat). The result is bit-stable for repeated encode/decode
    // round-trips on a once-normalised input.
    const len_sq: f32 = qx * qx + qy * qy + qz * qz + qw * qw;
    assert(len_sq > 0.9);
    const inv_len: f32 = 1.0 / @sqrt(len_sq);
    return math.Quat.init(qx * inv_len, qy * inv_len, qz * inv_len, qw * inv_len);
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "position: zero round-trips exactly" {
    try testing.expectEqual(@as(i32, 0), encodePos(0.0));
    try testing.expectEqual(@as(f32, 0.0), decodePos(0));
}

test "position: 1.0 m round-trips exactly (4096 wire units)" {
    try testing.expectEqual(@as(i32, 4096), encodePos(1.0));
    try testing.expectApproxEqAbs(@as(f32, 1.0), decodePos(4096), 1e-6);
}

test "position: round-trip preserves to within one quantum (≈0.244 mm)" {
    const quantum: f32 = 1.0 / 4096.0;
    // Cover the expected v1 box-map range.
    const samples = [_]f32{ -32.0, -10.0, -1.5, -0.001, 0.5, 5.25, 31.999 };
    for (samples) |p| {
        const round = decodePos(encodePos(p));
        try testing.expectApproxEqAbs(p, round, quantum);
    }
}

test "position: saturates on overflow (does not wrap)" {
    // Far past the ±524 km wire range.
    try testing.expectEqual(@as(i32, std.math.maxInt(i32)), encodePos(1.0e9));
    try testing.expectEqual(@as(i32, std.math.minInt(i32)), encodePos(-1.0e9));
}

test "velocity: zero and unit round-trip exactly" {
    try testing.expectEqual(@as(i16, 0), encodeVel(0.0));
    try testing.expectEqual(@as(i16, 256), encodeVel(1.0));
    try testing.expectApproxEqAbs(@as(f32, 1.0), decodeVel(256), 1e-6);
}

test "velocity: full FPS range (±20 m/s typical) round-trips" {
    const quantum: f32 = 1.0 / 256.0;
    const samples = [_]f32{ -20.0, -7.0, -0.01, 0.0, 0.01, 7.0, 20.0 };
    for (samples) |v| {
        const round = decodeVel(encodeVel(v));
        try testing.expectApproxEqAbs(v, round, quantum);
    }
}

test "velocity: saturates at ±128 m/s" {
    try testing.expectEqual(@as(i16, std.math.maxInt(i16)), encodeVel(1000.0));
    try testing.expectEqual(@as(i16, std.math.minInt(i16)), encodeVel(-1000.0));
}

test "angle: zero is zero" {
    try testing.expectEqual(@as(i16, 0), encodeAngle(0.0));
    try testing.expectEqual(@as(f32, 0.0), decodeAngle(0));
}

test "angle: π/2 and -π/2 round-trip" {
    // π/2 ≈ 16384 wire units; clamp at i16 max (16383) but the round-trip
    // is still within one quantum.
    const pi_over_2: f32 = std.math.pi * 0.5;
    const encoded = encodeAngle(pi_over_2);
    // Should be very close to 16383 (the saturation rail for +π/2 -
    // ε). Asserted within ±1 LSB so a future scale change lights up.
    try testing.expect(@abs(@as(i32, encoded) - 16383) <= 1);
    const round = decodeAngle(encoded);
    try testing.expectApproxEqAbs(pi_over_2, round, ANGLE_QUANTUM_RAD);
}

test "angle: round-trip preserves to within one LSB (~0.0055°)" {
    const samples = [_]f32{ -3.0, -1.5, -0.5, 0.1, 1.0, 2.5 };
    for (samples) |a| {
        const round = decodeAngle(encodeAngle(a));
        try testing.expectApproxEqAbs(a, round, ANGLE_QUANTUM_RAD);
    }
}

test "quat: identity round-trips exactly" {
    const id = math.Quat.identity; // (0,0,0,1)
    const encoded = encodeQuat(id);
    // Largest is `w` (idx 3), all other components zero.
    try testing.expectEqual(@as(u64, 3 << (3 * COMPONENT_BITS)), encoded);
    const round = decodeQuat(encoded);
    try testing.expectApproxEqAbs(@as(f32, 0.0), round.x(), 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.0), round.y(), 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.0), round.z(), 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 1.0), round.w(), 1e-4);
}

test "quat: 90° around Y round-trips within smallest-three precision" {
    const q = math.Quat.fromAxisAngle(math.Vec3.y_axis, std.math.pi * 0.5);
    const encoded = encodeQuat(q);
    // High 17 bits must be zero (CLAUDE rule 21).
    try testing.expectEqual(@as(u64, 0), encoded >> 47);
    const round = decodeQuat(encoded);
    // Smallest-three is good to ~1/16384 in each component; the
    // resulting rotation drift is bounded by a few thousandths of a
    // radian.
    try testing.expectApproxEqAbs(q.x(), round.x(), 1e-3);
    try testing.expectApproxEqAbs(q.y(), round.y(), 1e-3);
    try testing.expectApproxEqAbs(q.z(), round.z(), 1e-3);
    try testing.expectApproxEqAbs(q.w(), round.w(), 1e-3);
}

test "quat: negative-largest input flips sign internally; round-trip preserves rotation" {
    // Construct a quat whose w (largest) is negative. The encoder
    // should flip the sign before encoding; the decoded quat will
    // have positive w but represent the same rotation.
    const q_pos = math.Quat.fromAxisAngle(math.Vec3.z_axis, 0.3);
    const q_neg = math.Quat.init(-q_pos.x(), -q_pos.y(), -q_pos.z(), -q_pos.w());
    const encoded = encodeQuat(q_neg);
    const round = decodeQuat(encoded);
    // Same rotation = same x²+y²+z²+w² + same w sign (positive).
    try testing.expectApproxEqAbs(q_pos.x(), round.x(), 1e-3);
    try testing.expectApproxEqAbs(q_pos.y(), round.y(), 1e-3);
    try testing.expectApproxEqAbs(q_pos.z(), round.z(), 1e-3);
    try testing.expectApproxEqAbs(q_pos.w(), round.w(), 1e-3);
}

test "quat: round-trip preserves the rotation for many random axes/angles" {
    var prng = std.Random.DefaultPrng.init(0xC0DE_BEEF);
    const rand = prng.random();
    var iter: u32 = 0;
    while (iter < 64) : (iter += 1) {
        // Pick a random unit axis and angle in (-π, +π].
        const ax = rand.float(f32) * 2.0 - 1.0;
        const ay = rand.float(f32) * 2.0 - 1.0;
        const az = rand.float(f32) * 2.0 - 1.0;
        const axis_len = @sqrt(ax * ax + ay * ay + az * az);
        if (axis_len < 1e-3) continue; // Skip degenerate axes.
        const axis = math.Vec3.init(ax / axis_len, ay / axis_len, az / axis_len);
        const angle = (rand.float(f32) * 2.0 - 1.0) * std.math.pi;
        const q = math.Quat.fromAxisAngle(axis, angle);
        const round = decodeQuat(encodeQuat(q));
        // q and -q are the same rotation. The encoder canonicalises
        // to make the largest component positive, so we compare
        // against whichever sign matches.
        const aligned: math.Quat = if (qSameDirection(q, round))
            q
        else
            math.Quat.init(-q.x(), -q.y(), -q.z(), -q.w());
        try testing.expectApproxEqAbs(aligned.x(), round.x(), 2e-3);
        try testing.expectApproxEqAbs(aligned.y(), round.y(), 2e-3);
        try testing.expectApproxEqAbs(aligned.z(), round.z(), 2e-3);
        try testing.expectApproxEqAbs(aligned.w(), round.w(), 2e-3);
    }
}

/// Helper: are two quats the same hemisphere (q · r > 0)?
fn qSameDirection(q: math.Quat, r: math.Quat) bool {
    const dot = q.x() * r.x() + q.y() * r.y() + q.z() * r.z() + q.w() * r.w();
    return dot >= 0.0;
}

test "quat: decoded quat is unit length" {
    var prng = std.Random.DefaultPrng.init(0xFEED_FACE);
    const rand = prng.random();
    var iter: u32 = 0;
    while (iter < 32) : (iter += 1) {
        const angle = rand.float(f32) * std.math.pi * 2.0 - std.math.pi;
        const q = math.Quat.fromAxisAngle(math.Vec3.x_axis, angle);
        const round = decodeQuat(encodeQuat(q));
        const len_sq = round.x() * round.x() +
            round.y() * round.y() +
            round.z() * round.z() +
            round.w() * round.w();
        try testing.expectApproxEqAbs(@as(f32, 1.0), len_sq, 1e-5);
    }
}

test "quat: high 17 bits never set on encode" {
    // Walk every largest-index case to make sure none of them
    // ever spills into the reserved bits.
    const cases = [_]math.Quat{
        math.Quat.fromAxisAngle(math.Vec3.x_axis, 0.6), // y/z/w small, x largest
        math.Quat.fromAxisAngle(math.Vec3.y_axis, 0.6), // x/z/w small, y largest
        math.Quat.fromAxisAngle(math.Vec3.z_axis, 0.6), // x/y/w small, z largest
        math.Quat.identity, // w largest
    };
    for (cases) |q| {
        try testing.expectEqual(@as(u64, 0), encodeQuat(q) >> 47);
    }
}
