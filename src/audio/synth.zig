//! Comptime PCM synth primitives.
//!
//! Every function here is `comptime`-friendly. The result type is a
//! fixed-size `[N]i16` array so the bytes land in `.rodata`, exactly
//! like `box_map.map`'s vertex/index blobs land in `.rodata` (Phase 5).
//! Runtime cost to "load" a sound: zero — the slice address is the
//! `.rodata` symbol's address.
//!
//! Why mono i16 and not stereo f32
//! -------------------------------
//! Storage. Each comptime sound is mono i16 at `AUDIO_SAMPLE_RATE` so
//! 2 s of audio is 192 KiB — a few dozen of these still fits in the
//! L2 cache. The mixer (`audio/mixer.zig`) converts to stereo f32 at
//! mix time, applying per-voice pan and gain. CLAUDE rule 7
//! (back-of-envelope): trading 4× storage for stereo f32 here would
//! bloat the binary for no audible win when every sound is short.
//!
//! Why `i16` and not `i8`
//! ----------------------
//! Quantisation noise on a square wave envelope at i8 (1/256 LSB) is
//! perceptually obvious as a hiss tail when the envelope decays
//! through the lowest bits. i16 (1/65536 LSB) is below the noise
//! floor of every consumer-grade DAC — the storage doubling is
//! audibly worth it.
//!
//! Determinism
//! -----------
//! Every output is purely a function of the comptime inputs (no calls
//! to `std.crypto.random` or wall-clock seeds). Two builds produce
//! byte-identical `.rodata` blobs, which means the determinism harness
//! (`sim/replay.zig`) doesn't have to know about audio.
//!
//! References
//! ----------
//! * "The Audio Programmer" — J. Smith, Ch. 4 (envelope shapes).
//! * Apple HAL Programming Guide — frame rate / format choices.

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");

// =============================================================================
// Sample-count helpers
// =============================================================================

/// Convert a comptime duration in seconds to a sample count at the
/// engine's fixed 48 kHz rate. Asserts the result fits in the
/// `MAX_SOUND_DURATION_SAMPLES` cap so a runaway constant in
/// `sounds.zig` lights up at compile time, not at audio init.
pub fn samplesFor(comptime duration_s: f32) u32 {
    comptime assert(duration_s > 0.0);
    comptime assert(duration_s <= 2.0); // matches MAX_SOUND_DURATION_SAMPLES at 48 kHz.
    const fs: f32 = @floatFromInt(limits.AUDIO_SAMPLE_RATE);
    const n_f: f32 = @round(duration_s * fs);
    const n: u32 = @intFromFloat(n_f);
    assert(n > 0);
    assert(n <= limits.MAX_SOUND_DURATION_SAMPLES);
    return n;
}

// =============================================================================
// Oscillators
// =============================================================================

/// Square wave at `freq_hz` for `duration_s`. Output amplitude is
/// `±amplitude * 32767` — callers shape this with `envelope` to
/// avoid the click of a hard square-wave start.
///
/// `amplitude` is a comptime gain in `[0, 1]`. We never produce samples
/// outside the i16 range — saturation here is a load-bearing CLAUDE
/// rule 21 concern (a clipped sample is louder than a saturated one).
pub fn square(comptime freq_hz: f32, comptime duration_s: f32, comptime amplitude: f32) [samplesFor(duration_s)]i16 {
    comptime {
        assert(freq_hz > 0.0);
        assert(freq_hz < @as(f32, @floatFromInt(limits.AUDIO_SAMPLE_RATE)) * 0.5);
        assert(amplitude >= 0.0);
        assert(amplitude <= 1.0);
    }
    const n = comptime samplesFor(duration_s);
    var out: [n]i16 = @splat(0);
    @setEvalBranchQuota(1_000_000);

    const fs: f32 = comptime @floatFromInt(limits.AUDIO_SAMPLE_RATE);
    const period_samples_f: f32 = comptime fs / freq_hz;
    const half_period_f: f32 = comptime period_samples_f * 0.5;
    const peak_i: i16 = comptime @intFromFloat(amplitude * 32767.0);
    const trough_i: i16 = comptime -peak_i;

    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const t_in_period: f32 = @rem(@as(f32, @floatFromInt(i)), period_samples_f);
        out[i] = if (t_in_period < half_period_f) peak_i else trough_i;
    }
    return out;
}

/// Sine wave at `freq_hz` for `duration_s`, amplitude in `[0, 1]`.
///
/// Uses `@sin` (intrinsic) at comptime, which Zig evaluates with its
/// own constant-folding path. Two builds produce byte-identical
/// outputs — required for determinism.
pub fn sine(comptime freq_hz: f32, comptime duration_s: f32, comptime amplitude: f32) [samplesFor(duration_s)]i16 {
    comptime {
        assert(freq_hz > 0.0);
        assert(freq_hz < @as(f32, @floatFromInt(limits.AUDIO_SAMPLE_RATE)) * 0.5);
        assert(amplitude >= 0.0);
        assert(amplitude <= 1.0);
    }
    const n = comptime samplesFor(duration_s);
    var out: [n]i16 = @splat(0);
    @setEvalBranchQuota(1_000_000);

    const fs: f32 = comptime @floatFromInt(limits.AUDIO_SAMPLE_RATE);
    const omega: f32 = comptime 2.0 * std.math.pi * freq_hz / fs;
    const peak_f: f32 = comptime amplitude * 32767.0;

    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const phase: f32 = @as(f32, @floatFromInt(i)) * omega;
        const v: f32 = @sin(phase) * peak_f;
        out[i] = @intFromFloat(v);
    }
    return out;
}

/// White noise (xoshiro256**, deterministic per `seed`) for
/// `duration_s`. Amplitude is the half-range, in `[0, 1]`.
///
/// We deliberately avoid `std.crypto.random` here — the noise must
/// be byte-identical across builds.
pub fn noise(comptime seed: u64, comptime duration_s: f32, comptime amplitude: f32) [samplesFor(duration_s)]i16 {
    comptime {
        assert(amplitude >= 0.0);
        assert(amplitude <= 1.0);
    }
    const n = comptime samplesFor(duration_s);
    var out: [n]i16 = @splat(0);
    const peak_f: f32 = comptime amplitude * 32767.0;
    @setEvalBranchQuota(1_000_000);

    var rng = std.Random.Xoshiro256.init(seed);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        // Map u64 → [-1, 1) by treating the high 32 bits as a signed
        // value. This keeps the white-noise spectrum flat (taking
        // i32 mod-2 of the raw u64 would correlate samples).
        const r: u64 = rng.next();
        const hi: i32 = @bitCast(@as(u32, @truncate(r >> 32)));
        const norm: f32 = @as(f32, @floatFromInt(hi)) / 2147483648.0; // 2^31
        const v: f32 = norm * peak_f;
        // Saturate at ±32767 (CLAUDE rule 21).
        if (v >= 32767.0) {
            out[i] = 32767;
        } else if (v <= -32768.0) {
            out[i] = -32768;
        } else {
            out[i] = @intFromFloat(v);
        }
    }
    return out;
}

// =============================================================================
// Envelopes
// =============================================================================

/// Linear attack/decay envelope shaping options. Times are in
/// milliseconds and must fit inside the source duration; otherwise
/// the envelope clamps to the available headroom.
///
/// `sustain_gain` is the level held between attack and decay (0..1).
/// `peak_gain` is reached at the end of the attack ramp (0..1).
pub const EnvelopeOpts = struct {
    attack_ms: u32 = 1,
    decay_ms: u32 = 30,
    peak_gain: f32 = 1.0,
    sustain_gain: f32 = 1.0,
};

/// Apply a linear AD-style envelope to `samples`, returning a fresh
/// `[N]i16` of the same length. `samples` is consumed by value so the
/// call site reads `comptime synth.envelope(synth.square(...), .{...})`.
///
/// Phases (frame counts derived from `opts`):
///   * attack:  ramp 0 → peak_gain          over `attack_frames`
///   * sustain: hold sustain_gain           over the middle
///   * decay:   ramp sustain_gain → 0       over `decay_frames`
///
/// If attack + decay > total samples the function clamps both phases
/// proportionally so a too-short clip still fades cleanly.
pub fn envelope(comptime samples: anytype, comptime opts: EnvelopeOpts) [samples.len]i16 {
    comptime {
        assert(opts.attack_ms < 5000);
        assert(opts.decay_ms < 5000);
        assert(opts.peak_gain >= 0.0);
        assert(opts.peak_gain <= 1.0);
        assert(opts.sustain_gain >= 0.0);
        assert(opts.sustain_gain <= 1.0);
    }
    const n: u32 = samples.len;
    var out: [n]i16 = @splat(0);
    @setEvalBranchQuota(4_000_000);

    const fs: u32 = comptime limits.AUDIO_SAMPLE_RATE;
    var attack_frames: u32 = comptime (opts.attack_ms * fs) / 1000;
    var decay_frames: u32 = comptime (opts.decay_ms * fs) / 1000;

    // Clamp the two ramps to the available headroom — a 10 ms clip
    // with 30 ms attack + 30 ms decay should still come out audible,
    // just with stretched ramps. CLAUDE rule 4 (cap everything).
    if (attack_frames + decay_frames > n) {
        const sum: u32 = attack_frames + decay_frames;
        attack_frames = (attack_frames * n) / sum;
        decay_frames = n - attack_frames;
    }
    assert(attack_frames + decay_frames <= n);
    const decay_start: u32 = n - decay_frames;
    assert(decay_start >= attack_frames);

    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const sample_f: f32 = @floatFromInt(samples[i]);
        const gain: f32 = envelopeGain(i, attack_frames, decay_start, decay_frames, opts);
        const shaped: f32 = sample_f * gain;
        if (shaped >= 32767.0) {
            out[i] = 32767;
        } else if (shaped <= -32768.0) {
            out[i] = -32768;
        } else {
            out[i] = @intFromFloat(shaped);
        }
    }
    return out;
}

/// Compute the AD envelope gain at sample `i`. Split out per CLAUDE
/// rule 5 / 20: keeping `envelope`'s body short and the gain math in
/// a leaf function with primitive args.
inline fn envelopeGain(
    i: u32,
    attack_frames: u32,
    decay_start: u32,
    decay_frames: u32,
    opts: EnvelopeOpts,
) f32 {
    // `envelope` guarantees the attack ramp ends no later than the
    // decay ramp begins; restate that ordering here so this leaf reads
    // correctly in isolation. The gains stay non-negative so the
    // envelope only ever attenuates, never inverts, the waveform.
    assert(attack_frames <= decay_start);
    assert(opts.peak_gain >= 0.0);
    if (i < attack_frames) {
        if (attack_frames == 0) return opts.peak_gain;
        const t: f32 = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(attack_frames));
        return t * opts.peak_gain;
    }
    if (i < decay_start) return opts.sustain_gain;
    if (decay_frames == 0) return 0.0;
    const j: u32 = i - decay_start;
    const t: f32 = @as(f32, @floatFromInt(j)) / @as(f32, @floatFromInt(decay_frames));
    return opts.sustain_gain * (1.0 - t);
}

// =============================================================================
// Gunshot
// =============================================================================

/// A rifle shot in four layers, because a real one is not a single tone:
/// a bright crack, a noise blast that darkens as it fades, a falling
/// thump you feel more than hear, and echoes off nearby walls. A larger
/// `heft` makes the blast and the thump longer and darker, for a bigger gun.
/// The crack stays as short, or it would sound smaller instead.
pub fn gunshot(comptime seed: u64, comptime duration_s: f32, comptime heft: f32) [samplesFor(duration_s)]i16 {
    comptime assert(duration_s >= 0.2); // Shorter would cut off the echoes.
    comptime assert(heft >= 1);
    @setEvalBranchQuota(10_000_000);
    const n = comptime samplesFor(duration_s);
    const fs: f32 = @floatFromInt(limits.AUDIO_SAMPLE_RATE);
    var rng = std.Random.Xoshiro256.init(seed);
    var wave: [n]f32 = @splat(0);
    var smooth: f32 = 0;
    var blast: f32 = 0;
    var phase: f32 = 0;

    for (&wave, 0..) |*sample, i| {
        const since: f32 = @as(f32, @floatFromInt(i)) / fs;
        const t: f32 = since / heft;
        const high: i32 = @bitCast(@as(u32, @truncate(rng.next() >> 32)));
        const white: f32 = @as(f32, @floatFromInt(high)) / 2147483648.0;
        // What a low-pass filter removes is the bright part: the crack.
        smooth += 0.45 * (white - smooth);
        const crack = (white - smooth) * @exp(-since / 0.004);
        blast += (0.07 + 0.40 * @exp(-since / 0.014)) / heft * (white - blast);
        const body = blast * (@exp(-t / 0.045) + 0.22 * @exp(-t / 0.110));
        phase += 2.0 * std.math.pi * (62.0 + 170.0 * @exp(-t / 0.025)) / fs / @sqrt(heft);
        const thump = @sin(phase) * @exp(-t / 0.045);
        // Drive the sum hard, so the attack is dense instead of spiky.
        // The blast outweighs the thump because laptop speakers barely
        // play anything below 200 Hz.
        const driven = 3.2 * (1.1 * crack + 4.5 * body + 0.45 * thump);
        sample.* = driven / (1.0 + @abs(driven));
    }
    return finishShot(n, wave);
}

/// A blast: a sharp front, a wall of noise that darkens as it rolls away,
/// and a thump that falls below hearing. Slower than a shot everywhere, so
/// nobody takes one for the other.
pub fn explosion(comptime seed: u64, comptime duration_s: f32) [samplesFor(duration_s)]i16 {
    comptime assert(duration_s >= 0.5); // Shorter would cut off the roll.
    @setEvalBranchQuota(16_000_000);
    const n = comptime samplesFor(duration_s);
    const fs: f32 = @floatFromInt(limits.AUDIO_SAMPLE_RATE);
    var rng = std.Random.Xoshiro256.init(seed);
    var wave: [n]f32 = @splat(0);
    var roll: f32 = 0;
    var phase: f32 = 0;
    for (&wave, 0..) |*sample, i| {
        const t: f32 = @as(f32, @floatFromInt(i)) / fs;
        const high: i32 = @bitCast(@as(u32, @truncate(rng.next() >> 32)));
        const white: f32 = @as(f32, @floatFromInt(high)) / 2147483648.0;
        const front = white * @exp(-t / 0.014);
        roll += (0.018 + 0.38 * @exp(-t / 0.075)) * (white - roll);
        const wall = roll * (@exp(-t / 0.150) + 0.42 * @exp(-t / 0.550));
        phase += 2.0 * std.math.pi * (30.0 + 110.0 * @exp(-t / 0.095)) / fs;
        const thump = @sin(phase) * @exp(-t / 0.340);
        // Driven hard, like the shot, for laptop speakers.
        const driven = 5.0 * (0.8 * front + 5.5 * wall + 1.0 * thump);
        sample.* = driven / (1.0 + @abs(driven));
    }
    return finishShot(n, wave);
}

/// Add wall echoes, fade the end to zero so it cannot click, and scale
/// the loudest sample to just under full range.
fn finishShot(comptime n: u32, comptime dry: [n]f32) [n]i16 {
    @setEvalBranchQuota(8_000_000);
    const echoes = [_]struct { delay: u32, gain: f32 }{
        .{ .delay = 1490, .gain = 0.20 }, // 31 ms
        .{ .delay = 3260, .gain = 0.13 }, // 68 ms
        .{ .delay = 5710, .gain = 0.08 }, // 119 ms
    };
    const fade: f32 = 0.25 * @as(f32, @floatFromInt(n));
    var wet = dry;
    var peak: f32 = 0;
    for (&wet, 0..) |*sample, i| {
        for (echoes) |echo| {
            if (i >= echo.delay) sample.* += echo.gain * dry[i - echo.delay];
        }
        sample.* *= @min(1.0, @as(f32, @floatFromInt(n - 1 - i)) / fade);
        peak = @max(peak, @abs(sample.*));
    }
    assert(peak > 0);

    var out: [n]i16 = @splat(0);
    for (&out, wet) |*sample, value| sample.* = @intFromFloat(value / peak * 31000.0);
    assert(out[n - 1] == 0);
    return out;
}

/// An angry pig: a voice that jumps up and slides down, torn by a rattle in the
/// throat. Its overtones sit where phone and laptop speakers are loudest.
pub fn squeal(comptime seed: u64, comptime duration_s: f32) [samplesFor(duration_s)]i16 {
    comptime assert(duration_s >= 0.2); // Shorter is a chirp.
    @setEvalBranchQuota(8_000_000);
    const n = comptime samplesFor(duration_s);
    const fs: f32 = @floatFromInt(limits.AUDIO_SAMPLE_RATE);
    var rng = std.Random.Xoshiro256.init(seed);
    var out: [n]i16 = @splat(0);
    var phase: f32 = 0;
    for (&out, 0..) |*sample, i| {
        const t: f32 = @as(f32, @floatFromInt(i)) / fs;
        const share = t / duration_s;
        const high: i32 = @bitCast(@as(u32, @truncate(rng.next() >> 32)));
        const white: f32 = @as(f32, @floatFromInt(high)) / 2147483648.0;
        const pitch = 620.0 + 780.0 * @sin(std.math.pi * @sqrt(share)) + 30.0 * @sin(2.0 * std.math.pi * 31.0 * t);
        phase = @rem(phase + 2.0 * std.math.pi * pitch / fs, 2.0 * std.math.pi);
        const voice = @sin(phase) + 0.6 * @sin(2.0 * phase) + 0.35 * @sin(3.0 * phase);
        const rattle = 0.7 + 0.3 * @sin(2.0 * std.math.pi * 74.0 * t);
        const loud = @min(1.0, t / 0.015) * @min(1.0, 3.0 * (1.0 - share));
        const driven = 1.8 * (voice * rattle + 0.25 * white) * loud;
        assert(std.math.isFinite(driven));
        sample.* = @intFromFloat(driven / (1.0 + @abs(driven)) * 31000.0);
    }
    return out;
}

/// A throat that should be still: slow pulses that sink and falter, heard
/// through a mouth that closes. A small speaker cannot play the pulses, so it is
/// the ringing of the mouth after each that carries.
pub fn groan(comptime seed: u64, comptime duration_s: f32) [samplesFor(duration_s)]i16 {
    comptime assert(duration_s >= 0.5); // Shorter is a cough.
    @setEvalBranchQuota(16_000_000);
    const n = comptime samplesFor(duration_s);
    const fs: f32 = @floatFromInt(limits.AUDIO_SAMPLE_RATE);
    var rng = std.Random.Xoshiro256.init(seed);
    var out: [n]i16 = @splat(0);
    var pulse: f32 = 0;
    for (&out, 0..) |*sample, i| {
        const t: f32 = @as(f32, @floatFromInt(i)) / fs;
        const share = t / duration_s;
        const high: i32 = @bitCast(@as(u32, @truncate(rng.next() >> 32)));
        const white: f32 = @as(f32, @floatFromInt(high)) / 2147483648.0;
        const pitch = 96.0 - 38.0 * share + 7.0 * @sin(2.0 * std.math.pi * 5.3 * t);
        pulse += pitch / fs;
        if (pulse >= 1) pulse -= 1;
        // Seconds since the last pulse, which rings out in two places.
        const since = pulse / pitch;
        const mouth = 640.0 - 260.0 * share;
        const ring = @exp(-190.0 * since) * @sin(2.0 * std.math.pi * mouth * since) + 0.5 * @exp(-260.0 * since) * @sin(2.0 * std.math.pi * 1250.0 * since);
        const breath = 0.16 * white * (0.4 + 0.6 * @exp(-120.0 * since));
        const loud = @min(1.0, t / 0.18) * @min(1.0, 2.2 * (1.0 - share));
        const driven = 2.4 * (ring + breath) * loud;
        assert(std.math.isFinite(driven));
        sample.* = @intFromFloat(driven / (1.0 + @abs(driven)) * 31000.0);
    }
    return out;
}

/// Stone dragged over steel: dark noise that shudders, over a low drone.
pub fn rumble(comptime seed: u64, comptime duration_s: f32) [samplesFor(duration_s)]i16 {
    @setEvalBranchQuota(4_000_000);
    const n = comptime samplesFor(duration_s);
    const fs: f32 = @floatFromInt(limits.AUDIO_SAMPLE_RATE);
    comptime assert(n > 0);
    var rng = std.Random.Xoshiro256.init(seed);
    var out: [n]i16 = @splat(0);
    var dark: f32 = 0;
    for (&out, 0..) |*sample, i| {
        const t: f32 = @as(f32, @floatFromInt(i)) / fs;
        const high: i32 = @bitCast(@as(u32, @truncate(rng.next() >> 32)));
        const white: f32 = @as(f32, @floatFromInt(high)) / 2147483648.0;
        dark += 0.06 * (white - dark);
        const shudder = 0.65 + 0.35 * @sin(2.0 * std.math.pi * 22.0 * t);
        const drone = 0.22 * @sin(2.0 * std.math.pi * 70.0 * t) + 0.14 * @sin(2.0 * std.math.pi * 143.0 * t);
        const driven = 6.0 * dark * shudder + drone;
        assert(std.math.isFinite(driven));
        sample.* = @intFromFloat(driven / (1.0 + @abs(driven)) * 31000.0);
    }
    return out;
}

// =============================================================================
// Mixing helpers
// =============================================================================

/// Sum two equal-length PCM blobs sample-wise, saturating at
/// ±32767. Use when one sound layers a tone *and* noise across the
/// same window (a CS-style suppressed shot is a common case).
pub fn mix(comptime a: anytype, comptime b: anytype) [a.len]i16 {
    comptime assert(a.len == b.len);
    var out: [a.len]i16 = @splat(0);
    @setEvalBranchQuota(1_000_000);
    var i: u32 = 0;
    while (i < a.len) : (i += 1) {
        const s: i32 = @as(i32, a[i]) + @as(i32, b[i]);
        if (s >= 32767) {
            out[i] = 32767;
        } else if (s <= -32768) {
            out[i] = -32768;
        } else {
            out[i] = @intCast(s);
        }
    }
    return out;
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "samplesFor: 1 ms at 48 kHz is 48 samples" {
    try testing.expectEqual(@as(u32, 48), samplesFor(0.001));
    try testing.expectEqual(@as(u32, 4800), samplesFor(0.1));
    try testing.expectEqual(@as(u32, 48000), samplesFor(1.0));
}

test "square: amplitude saturates correctly and period is symmetric" {
    const w = comptime square(1000.0, 0.002, 1.0); // 2 ms, 1 kHz
    // 1 kHz at 48 kHz = 48 samples per period; first 24 are +peak,
    // next 24 are −peak. Test the boundaries.
    try testing.expectEqual(@as(i16, 32767), w[0]);
    try testing.expectEqual(@as(i16, 32767), w[23]);
    try testing.expectEqual(@as(i16, -32767), w[24]);
    try testing.expectEqual(@as(i16, -32767), w[47]);
    try testing.expectEqual(@as(i16, 32767), w[48]);
}

test "square: zero amplitude produces silence" {
    const w = comptime square(440.0, 0.001, 0.0);
    for (w) |s| try testing.expectEqual(@as(i16, 0), s);
}

test "sine: starts at 0 and reaches peak near a quarter period" {
    const w = comptime sine(1000.0, 0.001, 1.0);
    try testing.expectEqual(@as(i16, 0), w[0]);
    // Quarter period at 1 kHz / 48 kHz = 12 samples. Peak should be
    // close to 32767; allow some quantisation slop.
    try testing.expect(w[12] > 32000);
}

test "noise: deterministic for the same seed" {
    const a = comptime noise(0xCAFE, 0.001, 0.5);
    const b = comptime noise(0xCAFE, 0.001, 0.5);
    try testing.expectEqualSlices(i16, a[0..], b[0..]);
}

test "noise: different seeds produce different blobs" {
    const a = comptime noise(0xAAAA, 0.001, 0.5);
    const b = comptime noise(0xBBBB, 0.001, 0.5);
    try testing.expect(!std.mem.eql(i16, a[0..], b[0..]));
}

test "envelope: starts and ends at zero (full-attack-decay covers the clip)" {
    const w = comptime envelope(square(440.0, 0.020, 1.0), .{
        .attack_ms = 5,
        .decay_ms = 10,
        .peak_gain = 1.0,
        .sustain_gain = 1.0,
    });
    // First sample is at the very start of the attack ramp — gain 0.
    try testing.expectEqual(@as(i16, 0), w[0]);
    // Last sample is at the very end of the decay ramp; gain is
    // 1/decay_frames (one step short of 0), so the residual is at
    // most |sample| / decay_frames ≈ 32767 / 480 ≈ 68. Asserting
    // that the magnitude is small (< 1% of peak) catches the
    // regression where the decay phase isn't applied at all.
    const tail = w[w.len - 1];
    const tail_abs: i32 = if (tail < 0) -@as(i32, tail) else @as(i32, tail);
    try testing.expect(tail_abs < 327); // < 1% of full scale.
}

test "envelope: peak gain reached at end of attack" {
    // 100 ms square at 1 kHz, 10 ms attack, 10 ms decay, peak 1.0.
    const w = comptime envelope(square(1000.0, 0.100, 1.0), .{
        .attack_ms = 10,
        .decay_ms = 10,
        .peak_gain = 1.0,
        .sustain_gain = 1.0,
    });
    // Attack ends at 480 samples; the next sample should be near peak.
    try testing.expect(w[480] > 32000);
}

test "envelope: clamps when attack + decay exceed total length" {
    // 1 ms clip with 10 ms attack + 10 ms decay — must clamp.
    const w = comptime envelope(square(1000.0, 0.001, 1.0), .{
        .attack_ms = 10,
        .decay_ms = 10,
        .peak_gain = 1.0,
        .sustain_gain = 1.0,
    });
    // Edges must still be at zero (a clip with no audible body is
    // preferred over a clip that starts/ends mid-transient). The
    // last sample carries a residual `1/decay_frames` of the peak
    // — acceptable as long as it's well below full scale.
    try testing.expectEqual(@as(i16, 0), w[0]);
    const tail = w[w.len - 1];
    const tail_abs: i32 = if (tail < 0) -@as(i32, tail) else @as(i32, tail);
    try testing.expect(tail_abs < 16384); // < 50% of full scale.
}

test "mix: saturation prevents overflow" {
    // Two full-amplitude squares summed must saturate at ±32767.
    const a = comptime square(1000.0, 0.001, 1.0);
    const b = comptime square(1000.0, 0.001, 1.0);
    const c = comptime mix(a, b);
    try testing.expectEqual(@as(i16, 32767), c[0]);
}
