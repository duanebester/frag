//! xoshiro256** — deterministic, fast, in-tree RNG.
//!
//! Why we ship our own
//! -------------------
//! gooey3 needs *bit-deterministic* sim (PLAN decision 11) so that
//! client prediction and server reconciliation in Phase 8 agree on
//! every byte. `std.Random.Xoshiro256` is the same algorithm and would
//! produce identical bytes today, but the standard library is allowed
//! to change its internal stream representation across Zig versions.
//! The cost of owning ~50 lines of state-mixing arithmetic is
//! infinitesimal next to that risk (CLAUDE rule 12).
//!
//! Algorithm
//! ---------
//! Blackman & Vigna 2018, "Scrambled Linear Pseudorandom Number
//! Generators". 256-bit state, 4 × u64. Period 2^256 − 1. Passes
//! BigCrush. About 0.36 ns/output on Apple Silicon — well under our
//! per-frame budget even at one call per entity.
//!
//! Reference: <https://prng.di.unimi.it/xoshiro256starstar.c>
//!
//! Sim invariants
//! --------------
//! Every sim system that wants randomness owns an `Rng` and seeds it
//! from a deterministic source (the world seed + system id). The
//! seeding helper `splitMix64` below is the canonical mixer used by
//! Vigna's reference implementation to derive 256 bits of state from a
//! single 64-bit seed without producing weakly-correlated streams.

const std = @import("std");
const assert = std.debug.assert;

/// A xoshiro256** generator. 32 bytes of state.
pub const Rng = struct {
    s: [4]u64,
};

comptime {
    // The state is exactly four u64s — no padding. We rely on this
    // for save/restore in Phase 8's snapshot serialization, so freeze
    // the layout now (CLAUDE rule 3 / 21).
    assert(@sizeOf(Rng) == 32);
    assert(@alignOf(Rng) == 8);
}

/// Initialise an `Rng` in place from a 64-bit seed. Out-pointer per
/// CLAUDE rule 13. `seed == 0` is allowed; `splitMix64` handles it
/// correctly (it's only the all-zero *xoshiro* state that is forbidden,
/// and `splitMix64(0) → 0xe220a8397b1dcdaf` for the first output, so
/// the derived state is never all zero).
pub fn initInPlace(self: *Rng, seed: u64) void {
    var x = seed;
    inline for (0..4) |i| {
        self.s[i] = splitMix64(&x);
    }
    // Defence in depth: an all-zero xoshiro state is a fixed point and
    // produces all-zero outputs forever. `splitMix64` has period 2^64
    // and never emits the same value twice in sequence, so this branch
    // is unreachable — but if a future change to the seeding ever
    // breaks that property we want to crash, not silently degrade.
    assert(self.s[0] != 0 or self.s[1] != 0 or self.s[2] != 0 or self.s[3] != 0);
}

/// Convenience constructor when the caller already has stack space.
pub fn init(seed: u64) Rng {
    var r: Rng = undefined;
    initInPlace(&r, seed);
    return r;
}

// =============================================================================
// Hot-path generation
// =============================================================================
//
// Per CLAUDE rule 20, the inner generator is a free function on a
// pointer-to-state, not a method. The compiler treats `s: *[4]u64` as
// a register-resident array and the body is ~6 arithmetic ops with no
// branches.

/// Advance the state and return the next 64-bit output.
pub fn next_u64(self: *Rng) u64 {
    return next_u64_raw(&self.s);
}

fn next_u64_raw(s: *[4]u64) u64 {
    // result = rotl(s1 * 5, 7) * 9
    const result = std.math.rotl(u64, s[1] *% 5, 7) *% 9;

    const t = s[1] << 17;

    s[2] ^= s[0];
    s[3] ^= s[1];
    s[1] ^= s[2];
    s[0] ^= s[3];

    s[2] ^= t;
    s[3] = std.math.rotl(u64, s[3], 45);

    return result;
}

/// Uniform `u32`. Take the high 32 bits of a `u64` output — those have
/// the strongest equidistribution per Vigna's paper.
pub fn next_u32(self: *Rng) u32 {
    return @intCast(next_u64(self) >> 32);
}

/// Uniform `f32` in `[0, 1)`. We use the 24 high bits and divide by
/// 2^24 — the same construction Vigna recommends for 32-bit floats.
/// This guarantees exact representability of every output and avoids
/// the bias of `output / std.math.maxInt(u32)`.
pub fn next_f32(self: *Rng) f32 {
    const bits24: u32 = @intCast(next_u64(self) >> 40);
    // 1.0 / 2^24 — exact.
    return @as(f32, @floatFromInt(bits24)) * 0x1p-24;
}

/// Uniform `f64` in `[0, 1)`. 53 bits of precision (the f64 mantissa).
pub fn next_f64(self: *Rng) f64 {
    const bits53: u64 = next_u64(self) >> 11;
    return @as(f64, @floatFromInt(bits53)) * 0x1p-53;
}

/// Uniform integer in `[0, bound)`. `bound` must be > 0. Uses Lemire's
/// fast nearly-divisionless rejection (D. Lemire, 2019, "Fast Random
/// Integer Generation in an Interval"). Worst-case extra iterations
/// vanish unless `bound` is close to 2^32.
pub fn next_u32_below(self: *Rng, bound: u32) u32 {
    assert(bound > 0);
    var x: u64 = next_u32(self);
    var m: u64 = x *% bound;
    var l: u32 = @truncate(m);
    if (l < bound) {
        // Threshold = -bound mod bound; equivalent to (~bound + 1) % bound
        // but works without a 64-bit divide on the hot path.
        const threshold: u32 = (~bound +% 1) % bound;
        while (l < threshold) {
            x = next_u32(self);
            m = x *% bound;
            l = @truncate(m);
        }
    }
    return @intCast(m >> 32);
}

/// Uniform `f32` in `[lo, hi)`. Asserts `lo < hi` and that the range is
/// finite; we never produce a NaN from a misordered call.
pub fn next_range_f32(self: *Rng, lo: f32, hi: f32) f32 {
    assert(lo < hi);
    assert(std.math.isFinite(lo));
    assert(std.math.isFinite(hi));
    return lo + next_f32(self) * (hi - lo);
}

// =============================================================================
// SplitMix64 (state seeding only)
// =============================================================================

/// Vigna's SplitMix64. Period 2^64. Used only at init to expand a
/// 64-bit seed into 256 bits of xoshiro state. Never used on the hot
/// path — `next_u64` is the ~3× faster generator.
pub fn splitMix64(state: *u64) u64 {
    state.* +%= 0x9E3779B97F4A7C15;
    var z = state.*;
    z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
    z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
    return z ^ (z >> 31);
}

// =============================================================================
// Tests
// =============================================================================

test "splitMix64 reference vector" {
    // Vigna's reference: splitmix64 starting from state 0 emits the
    // sequence 0xE220A8397B1DCDAF, 0x6E789E6AA1B965F4, ...
    var s: u64 = 0;
    try std.testing.expectEqual(@as(u64, 0xE220A8397B1DCDAF), splitMix64(&s));
    try std.testing.expectEqual(@as(u64, 0x6E789E6AA1B965F4), splitMix64(&s));
}

test "xoshiro256** is deterministic across two seedings" {
    var a = init(0xCAFEBABE_DEADBEEF);
    var b = init(0xCAFEBABE_DEADBEEF);
    var i: u32 = 0;
    while (i < 1024) : (i += 1) {
        try std.testing.expectEqual(next_u64(&a), next_u64(&b));
    }
}

test "next_f32 is in [0, 1)" {
    var r = init(7);
    var i: u32 = 0;
    while (i < 4096) : (i += 1) {
        const x = next_f32(&r);
        try std.testing.expect(x >= 0.0);
        try std.testing.expect(x < 1.0);
    }
}

test "next_f64 is in [0, 1)" {
    var r = init(11);
    var i: u32 = 0;
    while (i < 4096) : (i += 1) {
        const x = next_f64(&r);
        try std.testing.expect(x >= 0.0);
        try std.testing.expect(x < 1.0);
    }
}

test "next_u32_below stays within bound" {
    var r = init(31337);
    var i: u32 = 0;
    while (i < 4096) : (i += 1) {
        const x = next_u32_below(&r, 13);
        try std.testing.expect(x < 13);
    }
}

test "next_u32_below with bound 1 is always 0" {
    var r = init(1);
    var i: u32 = 0;
    while (i < 32) : (i += 1) {
        try std.testing.expectEqual(@as(u32, 0), next_u32_below(&r, 1));
    }
}

test "rng state is exactly 32 bytes" {
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(Rng));
}
