//! Comptime-baked sound table — Phase 7 Pass 7.5.
//!
//! Indexed by `SOUND_ID_*` constants from `sim/weapons.zig`. Each
//! entry is a slice into a `[N]i16` `.rodata` blob — no allocation
//! at runtime, no I/O at startup. The table is the audio analogue
//! of `maps/box_map.zig`'s vertex/index blob (Phase 5).
//!
//! Sound ID layout
//! ---------------
//!   0 — silence (sentinel; a stray `sound_id == 0` is a no-op).
//!   1 — `SOUND_ID_FIRE`   (gun shot — short tonal click + noise tail).
//!   2 — `SOUND_ID_IMPACT` (bullet hit — softer tonal thunk).
//!   3..7 — reserved for the future step / jump / hit / death cues.
//!
//! Why the 0-slot is silence
//! -------------------------
//! The SPSC event ring (`audio/event_ring.zig`) zero-initialises
//! every slot at `initInPlace` time and only writes valid events
//! through `push`. If a latent bug ever causes the mixer to read
//! a slot the producer hadn't written (impossible under SPSC
//! invariants but cheap to defend against), `sound_id == 0`
//! resolves to silence rather than an out-of-range PCM lookup.
//! Slot 0 being silence makes the worst-case torn read audibly
//! silent rather than catastrophically loud.
//!
//! Mixer usage
//! -----------
//! The mixer (`audio/mixer.zig`) takes a `sound_id`, looks up the
//! `Sound`, walks `pcm[cursor..cursor+frames]` per render callback,
//! and applies pan + gain to produce stereo f32 output. When
//! `cursor >= pcm.len` the voice is freed.
//!
//! Sizing budget
//! -------------
//! v1 palette:
//!   * fire:    80 ms = 3840 samples × 2 B = 7.5 KiB
//!   * impact:  60 ms = 2880 samples × 2 B = 5.6 KiB
//!   * silence: 1 ms  = 48 samples   × 2 B = 96 B
//! Total: ~13 KiB in `.rodata`. Bumping any sound to 1 s would
//! cost 96 KiB; the `MAX_SOUND_DURATION_SAMPLES` cap is the gate.

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");
const synth = @import("synth.zig");

// =============================================================================
// PCM blobs (`.rodata`)
// =============================================================================

/// Silence. 1 ms is enough to satisfy the mixer's "voice has frames"
/// invariant; the voice retires on the next callback. Used as the
/// sentinel for `sound_id == 0`.
const silence_pcm: [synth.samplesFor(0.001)]i16 = @splat(0);

/// Gun fire — 80 ms of (1.2 kHz square + noise) shaped with a fast
/// attack / medium decay. Tweaked to read as a short, punchy "pop"
/// rather than a sine bleep. The noise layer adds the broadband
/// texture that makes a square-wave click feel organic; without it
/// the sound is uncannily clean.
const fire_pcm: [synth.samplesFor(0.080)]i16 = synth.envelope(
    synth.mix(
        synth.square(1200.0, 0.080, 0.5),
        synth.noise(0xF12E_5EED, 0.080, 0.5),
    ),
    .{
        .attack_ms = 1,
        .decay_ms = 60,
        .peak_gain = 1.0,
        .sustain_gain = 1.0,
    },
);

/// Bullet impact — softer 60 ms thunk at 600 Hz with a noise tail.
/// The lower fundamental + slightly slower attack reads as "thump
/// against something hard" rather than the high "pop" of fire.
const impact_pcm: [synth.samplesFor(0.060)]i16 = synth.envelope(
    synth.mix(
        synth.square(600.0, 0.060, 0.4),
        synth.noise(0x1A_4C_42, 0.060, 0.6),
    ),
    .{
        .attack_ms = 3,
        .decay_ms = 50,
        .peak_gain = 1.0,
        .sustain_gain = 1.0,
    },
);

// =============================================================================
// Sound metadata
// =============================================================================

/// One row of the sound table. `pcm` is a `.rodata` slice; `gain`
/// is a per-sound mix-time scalar in `[0, 1]` to even out the
/// loudness across the palette without re-baking the PCM.
///
/// `extern struct` for ABI stability — Phase 8 may stream sound
/// metadata over the wire when adding new sounds at runtime is
/// finally allowed (not in v1).
pub const Sound = extern struct {
    /// `[*]const i16` + `len`. `&pcm_blob` is the canonical way to
    /// produce one of these from a comptime array. `len == 0` is
    /// reserved; the silence sentinel uses a 1-sample `[1]i16`.
    pcm_ptr: [*]const i16,
    pcm_len: u32,
    /// Mix-time gain, `[0, 1]`. v1 uses 1.0 across the palette; a
    /// future audio mastering pass might lower a too-loud cue here
    /// rather than re-baking the PCM with a different `amplitude`.
    gain: f32,
};

comptime {
    // 16 B for the canonical layout: 8 (pcm_ptr) + 4 (pcm_len) +
    // 4 (gain). Alignment is 8 (driven by the pointer); the
    // u32+f32 tail packs naturally without inflation. A future
    // field bump would require touching the wire-format
    // compatibility, which is the right place to argue about it.
    assert(@sizeOf(Sound) == 16);
    assert(@alignOf(Sound) == 8);
}

// =============================================================================
// Table
// =============================================================================

/// The full sound table. Indexed by `sound_id` from `sim/weapons.zig`.
/// Slot 0 is silence so a stray `sound_id == 0` is audibly silent.
/// Slots beyond the v1 palette are also silence (placeholders for
/// step / jump / hit / death — fill in alongside the AI bots in a
/// future pass).
pub const sounds: [limits.MAX_SOUND_IDS]Sound = .{
    .{ .pcm_ptr = &silence_pcm, .pcm_len = silence_pcm.len, .gain = 1.0 },
    .{ .pcm_ptr = &fire_pcm, .pcm_len = fire_pcm.len, .gain = 0.6 },
    .{ .pcm_ptr = &impact_pcm, .pcm_len = impact_pcm.len, .gain = 0.5 },
    .{ .pcm_ptr = &silence_pcm, .pcm_len = silence_pcm.len, .gain = 1.0 },
    .{ .pcm_ptr = &silence_pcm, .pcm_len = silence_pcm.len, .gain = 1.0 },
    .{ .pcm_ptr = &silence_pcm, .pcm_len = silence_pcm.len, .gain = 1.0 },
    .{ .pcm_ptr = &silence_pcm, .pcm_len = silence_pcm.len, .gain = 1.0 },
    .{ .pcm_ptr = &silence_pcm, .pcm_len = silence_pcm.len, .gain = 1.0 },
};

/// Look up a sound by `sound_id`. Returns the silence sentinel for
/// any out-of-range index — the mixer never crashes on a malformed
/// event, it just plays nothing.
///
/// Inlined and trivial; CLAUDE rule 20 (primitives only) is moot
/// here because there's no loop.
pub inline fn lookup(sound_id: u8) *const Sound {
    if (sound_id >= limits.MAX_SOUND_IDS) return &sounds[0];
    return &sounds[sound_id];
}

/// Total `.rodata` bytes consumed by the sound palette. Reported in
/// the engine's startup banner so a regression in sound length shows
/// up without needing a binary-size diff.
pub fn totalBytes() u32 {
    var total: u32 = 0;
    var i: u32 = 0;
    while (i < limits.MAX_SOUND_IDS) : (i += 1) {
        total += sounds[i].pcm_len * @sizeOf(i16);
    }
    return total;
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "Sound: ABI size and alignment are pinned" {
    try testing.expectEqual(@as(usize, 16), @sizeOf(Sound));
    try testing.expectEqual(@as(usize, 8), @alignOf(Sound));
}

test "lookup: id 0 is silence sentinel" {
    const s = lookup(0);
    try testing.expectEqual(@as(u32, silence_pcm.len), s.pcm_len);
}

test "lookup: id 1 is fire" {
    const s = lookup(1);
    try testing.expectEqual(@as(u32, fire_pcm.len), s.pcm_len);
    try testing.expect(s.pcm_len > 0);
}

test "lookup: id 2 is impact" {
    const s = lookup(2);
    try testing.expectEqual(@as(u32, impact_pcm.len), s.pcm_len);
    try testing.expect(s.pcm_len > 0);
}

test "lookup: out-of-range id falls back to silence" {
    const s = lookup(255);
    try testing.expectEqual(@as(u32, silence_pcm.len), s.pcm_len);
}

test "lookup: id past MAX_SOUND_IDS falls back to silence" {
    const s = lookup(@intCast(limits.MAX_SOUND_IDS));
    try testing.expectEqual(@as(u32, silence_pcm.len), s.pcm_len);
}

test "totalBytes: sums all PCM lengths" {
    const expected: u32 =
        @as(u32, silence_pcm.len * @sizeOf(i16)) +
        @as(u32, fire_pcm.len * @sizeOf(i16)) +
        @as(u32, impact_pcm.len * @sizeOf(i16)) +
        @as(u32, silence_pcm.len * @sizeOf(i16)) * 5; // five trailing silence slots
    try testing.expectEqual(expected, totalBytes());
}

test "fire and impact PCM blobs contain non-zero samples" {
    // A trivially-bad envelope or saturation bug could zero a blob.
    // Walk both and assert at least one sample is non-zero — defence
    // against the regression where the comptime path silently emits
    // an array full of zeros.
    var fire_nonzero: bool = false;
    for (fire_pcm) |s| if (s != 0) {
        fire_nonzero = true;
        break;
    };
    try testing.expect(fire_nonzero);
    var impact_nonzero: bool = false;
    for (impact_pcm) |s| if (s != 0) {
        impact_nonzero = true;
        break;
    };
    try testing.expect(impact_nonzero);
}
