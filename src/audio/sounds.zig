//! Comptime-baked sound table.
//!
//! Indexed by `SOUND_ID_*` constants from `sim/weapons.zig`. Each
//! entry is a slice into a `[N]i16` `.rodata` blob — no allocation
//! at runtime, no I/O at startup. The table is the audio analogue
//! of `maps/box_map.zig`'s vertex/index blob (Phase 5).
//!
//! Sound ID layout
//! ---------------
//!   0 — silence (sentinel; a stray `sound_id == 0` is a no-op).
//!   1 — `SOUND_ID_FIRE`     (rifle shot — crack, blast, thump and echoes).
//!   2 — `SOUND_ID_IMPACT`   (bullet hit on world/wall — softer thunk).
//!   3 — `SOUND_ID_HIT_BODY` (enemy body-hit confirm — clean high tick).
//!   4 — `SOUND_ID_HIT_HEAD` (enemy headshot confirm — body tick, up a fifth).
//!   5 — `SOUND_ID_KILL`     (replaces the confirm on the killing shot).
//!   6 — `SOUND_ID_ALARM`    (the map is about to move).
//!   7 — `SOUND_ID_GRIND`    (repeated while it slides).
//!   8 — `SOUND_ID_HURT`     (you were hit).
//!   9 — `SOUND_ID_SWING`    (a melee lunge).
//!  10 — `SOUND_ID_PUNCH`    (a melee hit).
//!  11 — `SOUND_ID_CLINK`    (a grenade bounces).
//!  12 — `SOUND_ID_BLAST`    (a grenade goes off).
//!  18 — `SOUND_ID_SNIPER`   (one heavy shot).
//!  19 — `SOUND_ID_LIFT`     (somebody steps into a lift).
//!  20 — `SOUND_ID_SQUEAL`   (a hog is about to charge).
//!  21 — `SOUND_ID_RAIN`     (repeated while it rains).
//!  22 — `SOUND_ID_PISTOL`   (a short, dry shot).
//!  24 — `SOUND_ID_GROAN`    (a dead hog gets up).
//!
//! Enemy-hit confirm (hitsound) note
//! ---------------------------------
//! Slots 3/4 are the *local player's* enemy-hit confirm, retargeted
//! onto the impact slot host-only in `sim/tick.zig`
//! (`weapons.retargetHostHitConfirm`) and centred on the listener so
//! they read as crisp 2-D UI ticks, not positional world thunks. The
//! head blob is the body blob pitched up — the "headshot pitched up"
//! cue — so the two are obviously siblings.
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
//!   * fire:    320 ms = 15360 samples × 2 B = 30 KiB
//!   * kill:    300 ms = 14400 samples × 2 B = 28.1 KiB
//!   * impact:   60 ms = 2880 samples × 2 B = 5.6 KiB
//!   * hit_body: 45 ms = 2160 samples × 2 B = 4.2 KiB
//!   * hit_head: 35 ms = 1680 samples × 2 B = 3.3 KiB
//!   * silence:  1 ms  = 48 samples   × 2 B = 96 B
//!   * alarm:   360 ms = 17280 samples × 2 B = 33.8 KiB
//!   * grind:   500 ms = 24000 samples × 2 B = 46.9 KiB
//!   * hurt:    160 ms = 7680 samples × 2 B = 15 KiB
//!   * swing:   180 ms = 8640 samples × 2 B = 16.9 KiB
//!   * punch:   220 ms = 10560 samples × 2 B = 20.6 KiB
//!   * clink:   70 ms = 3360 samples × 2 B = 6.6 KiB
//!   * blast:  1.70 s = 81600 samples × 2 B = 159 KiB
//!   * sniper: 800 ms = 38400 samples × 2 B = 75 KiB
//! Total: ~445 KiB in `.rodata`. Bumping any sound to 1 s would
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

/// Gun fire. Rounds in a burst are 47 ms apart, so the 320 ms tails
/// overlap and the three shots roll into one report.
const fire_pcm: [synth.samplesFor(0.320)]i16 = synth.gunshot(0xF12E_5EED, 0.320, 1);

/// The sniper: one long heavy report, so a player hears what shot at them.
/// It is over before the bolt lets the next one go.
const sniper_pcm: [synth.samplesFor(0.800)]i16 = synth.gunshot(0x534E_4950, 0.800, 2.6); // seed "SNIP"

/// The pistol: the rifle's shot without its long tail.
const pistol_pcm: [synth.samplesFor(0.200)]i16 = synth.gunshot(0x5049_5354, 0.200, 1); // seed "PIST"

/// Any gun with a suppressor: a short breath of gas over a dull knock, without
/// the crack and the echoes.
const suppressed_pcm: [synth.samplesFor(0.140)]i16 = synth.envelope(
    synth.mix(
        synth.mix(synth.sine(165.0, 0.140, 0.34), synth.rumble(0x5355_5050, 0.140)), // seed "SUPP"
        synth.noise(0x4841_5348, 0.140, 0.26), // seed "HASH"
    ),
    .{ .attack_ms = 1, .decay_ms = 125, .peak_gain = 1.0, .sustain_gain = 1.0 },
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

/// Enemy body-hit confirm — a short, clean 1.4 kHz
/// "tick" with a light noise edge. Pitched well above the 600 Hz
/// `impact` thunk and mostly tonal (sine, not square) so the shooter
/// hears "I hit a body" as a crisp blip, distinct from the muddy
/// wall thunk. 45 ms with a 1 ms attack — UI feedback should be
/// snappy and out of the way, not a sustained tone.
const hit_body_pcm: [synth.samplesFor(0.045)]i16 = synth.envelope(
    synth.mix(
        synth.sine(1400.0, 0.045, 0.7),
        synth.noise(0x4849_5442, 0.045, 0.2), // seed "HITB"
    ),
    .{
        .attack_ms = 1,
        .decay_ms = 40,
        .peak_gain = 1.0,
        .sustain_gain = 1.0,
    },
);

/// Enemy headshot confirm — the body tick pitched
/// up a perfect fifth (1.4 kHz → 2.1 kHz) and trimmed to 35 ms so a
/// headshot reads as a brighter, snappier "ting" the instant it
/// lands. Same shape as the body tick so the two are obviously
/// siblings, only higher — the canonical "headshot pitched up" cue
/// every arena shooter ships.
const hit_head_pcm: [synth.samplesFor(0.035)]i16 = synth.envelope(
    synth.mix(
        synth.sine(2100.0, 0.035, 0.7),
        synth.noise(0x4845_4144, 0.035, 0.18), // seed "HEAD"
    ),
    .{
        .attack_ms = 1,
        .decay_ms = 31,
        .peak_gain = 1.0,
        .sustain_gain = 1.0,
    },
);

/// Kill confirm: two notes a fifth apart that ring out over a hiss of
/// debris. Longer than any hit tick, so a kill is clear by ear alone.
const kill_pcm: [synth.samplesFor(0.300)]i16 = synth.envelope(
    synth.mix(
        synth.mix(synth.sine(784.0, 0.300, 0.38), synth.sine(1176.0, 0.300, 0.38)),
        synth.noise(0x4B49_4C4C, 0.300, 0.16), // seed "KILL"
    ),
    .{ .attack_ms = 1, .decay_ms = 290, .peak_gain = 1.0, .sustain_gain = 1.0 },
);

/// Two-tone horn that repeats every half second before the map moves.
const alarm_pcm: [synth.samplesFor(0.360)]i16 = synth.envelope(
    synth.mix(synth.square(311.0, 0.360, 0.30), synth.square(466.0, 0.360, 0.24)),
    .{ .attack_ms = 6, .decay_ms = 160, .peak_gain = 1.0, .sustain_gain = 0.9 },
);

/// Half a second of heavy grinding. It starts again every 0.4 s, so the
/// slow edges overlap into one long rumble.
const grind_pcm: [synth.samplesFor(0.500)]i16 = synth.envelope(
    synth.rumble(0x5354_4F4E, 0.500), // seed "STON"
    .{ .attack_ms = 90, .decay_ms = 200, .peak_gain = 1.0, .sustain_gain = 1.0 },
);

pub const SOUND_ID_HURT: u8 = 8;
pub const SOUND_ID_SWING: u8 = 9;
pub const SOUND_ID_PUNCH: u8 = 10;
pub const SOUND_ID_CLINK: u8 = 11;
pub const SOUND_ID_BLAST: u8 = 12;
/// Above gunfire, so a crowded fight cannot swallow the news that you are
/// being shot.
pub const HURT_VOICE_PRIORITY: u8 = 220;

/// A low knock with a dull edge. Well below the bright ticks that mean you
/// hit somebody else.
const hurt_pcm: [synth.samplesFor(0.160)]i16 = synth.envelope(
    synth.mix(
        synth.mix(synth.sine(92.0, 0.160, 0.62), synth.sine(147.0, 0.160, 0.28)),
        synth.noise(0x4855_5254, 0.160, 0.22), // seed "HURT"
    ),
    .{ .attack_ms = 1, .decay_ms = 150, .peak_gain = 1.0, .sustain_gain = 1.0 },
);

/// Air moving past the rifle.
const swing_pcm: [synth.samplesFor(0.180)]i16 = synth.envelope(
    synth.rumble(0x5357_4E47, 0.180), // seed "SWNG"
    .{ .attack_ms = 60, .decay_ms = 110, .peak_gain = 1.0, .sustain_gain = 1.0 },
);

/// Metal on armour: a deep thump under a short crack.
const punch_pcm: [synth.samplesFor(0.220)]i16 = synth.envelope(
    synth.mix(
        synth.mix(synth.sine(70.0, 0.220, 0.60), synth.square(208.0, 0.220, 0.14)),
        synth.noise(0x5055_4E43, 0.220, 0.32), // seed "PUNC"
    ),
    .{ .attack_ms = 1, .decay_ms = 205, .peak_gain = 1.0, .sustain_gain = 1.0 },
);

/// A small hard ball on concrete.
const clink_pcm: [synth.samplesFor(0.070)]i16 = synth.envelope(
    synth.mix(synth.sine(2350.0, 0.070, 0.42), synth.sine(3710.0, 0.070, 0.26)),
    .{ .attack_ms = 0, .decay_ms = 60, .peak_gain = 1.0, .sustain_gain = 1.0 },
);

const blast_pcm = synth.explosion(0x424C_5354, 1.70); // seed "BLST"

/// A magazine latch: a short dry click over a small thud.
const reload_pcm: [synth.samplesFor(0.090)]i16 = synth.envelope(
    synth.mix(
        synth.mix(synth.sine(190.0, 0.090, 0.34), synth.square(1240.0, 0.090, 0.08)),
        synth.noise(0x4D41_474E, 0.090, 0.30), // seed "MAGN"
    ),
    .{ .attack_ms = 0, .decay_ms = 80, .peak_gain = 1.0, .sustain_gain = 1.0 },
);

pub const SOUND_ID_STEP: u8 = 14;
/// Your own steps, under everything else: they only have to be felt.
pub const SOUND_ID_OWN_STEP: u8 = 15;
pub const SOUND_ID_JUMP: u8 = 16;
pub const SOUND_ID_LAND: u8 = 17;
/// Below gunfire and impacts, so a full mixer drops steps first.
pub const STEP_VOICE_PRIORITY: u8 = 100;
pub const LAND_VOICE_PRIORITY: u8 = 140;

/// A boot on concrete: a dull knock and a little grit. The noise carries it
/// on laptop speakers, which play almost nothing this low.
const step_pcm: [synth.samplesFor(0.075)]i16 = synth.envelope(
    synth.mix(
        synth.mix(synth.sine(118.0, 0.075, 0.34), synth.rumble(0x5354_4550, 0.075)), // seed "STEP"
        synth.noise(0x4752_4954, 0.075, 0.10), // seed "GRIT"
    ),
    .{ .attack_ms = 1, .decay_ms = 70, .peak_gain = 0.8, .sustain_gain = 0.8 },
);

/// Pushing off: a short scuff.
const jump_pcm: [synth.samplesFor(0.110)]i16 = synth.envelope(
    synth.mix(synth.rumble(0x4A55_4D50, 0.110), synth.noise(0x5343_5546, 0.110, 0.12)), // "JUMP", "SCUF"
    .{ .attack_ms = 14, .decay_ms = 90, .peak_gain = 0.8, .sustain_gain = 0.8 },
);

/// A body coming down on both feet: longer and lower than a step.
const land_pcm: [synth.samplesFor(0.190)]i16 = synth.envelope(
    synth.mix(
        synth.mix(synth.sine(74.0, 0.190, 0.50), synth.rumble(0x4C41_4E44, 0.190)), // seed "LAND"
        synth.noise(0x5448_5544, 0.190, 0.10), // seed "THUD"
    ),
    .{ .attack_ms = 1, .decay_ms = 180, .peak_gain = 0.8, .sustain_gain = 0.8 },
);

pub const SOUND_ID_LIFT: u8 = 19;

/// A rush of air as long as a ride, with a hum under it that no other sound
/// has. It gives a rider away to everyone near.
const lift_pcm: [synth.samplesFor(0.900)]i16 = synth.envelope(
    synth.mix(
        synth.mix(synth.sine(164.0, 0.900, 0.20), synth.sine(247.0, 0.900, 0.14)),
        synth.mix(synth.rumble(0x4C49_4654, 0.900), synth.noise(0x5752_5348, 0.900, 0.10)), // "LIFT", "WRSH"
    ),
    .{ .attack_ms = 110, .decay_ms = 700, .peak_gain = 0.9, .sustain_gain = 0.9 },
);

pub const SOUND_ID_SQUEAL: u8 = 20;

const squeal_pcm = synth.squeal(0x5351_4C4C, 0.60); // seed "SQLL"

pub const SOUND_ID_GROAN: u8 = 24;

const groan_pcm = synth.groan(0x4752_4F4E, 1.30); // seed "GRON"

pub const SOUND_ID_RAIN: u8 = 21;
/// Below everything, because nobody misses a second of rain.
pub const RAIN_VOICE_PRIORITY: u8 = 60;

/// Drops on leaves: a hiss without a beginning. It starts again before it ends
/// (`hunt/hunt.zig`), so its slow edges overlap.
const rain_pcm: [synth.samplesFor(1.600)]i16 = synth.envelope(
    synth.noise(0x5241_494E, 1.600, 0.5), // seed "RAIN"
    .{ .attack_ms = 500, .decay_ms = 500, .peak_gain = 1.0, .sustain_gain = 1.0 },
);

/// How far each playing may stray from the recorded pitch, as a share. The
/// same recording twice in a row is what makes a burst sound like a machine.
/// Tones that carry a meaning, such as a headshot, always sound the same.
pub fn pitchSpread(sound_id: u8) f32 {
    assert(sound_id < limits.MAX_SOUND_IDS);
    return switch (sound_id) {
        FIRE, SNIPER, PISTOL, SUPPRESSED => 0.035,
        IMPACT, SOUND_ID_CLINK => 0.08,
        SOUND_ID_STEP, SOUND_ID_OWN_STEP, SOUND_ID_JUMP, SOUND_ID_LAND, SOUND_ID_SQUEAL, SOUND_ID_GROAN => 0.10,
        else => 0,
    };
}
/// Set by `sim/weapons.zig`, which this layer may not import.
const FIRE: u8 = 1;
const IMPACT: u8 = 2;
const SNIPER: u8 = 18;
const PISTOL: u8 = 22;
const SUPPRESSED: u8 = 23;

// =============================================================================
// Sound metadata
// =============================================================================

/// One row of the sound table. `pcm` is a `.rodata` slice; `gain`
/// is a per-sound mix-time scalar in `[0, 1]` to even out the
/// loudness across the palette without re-baking the PCM.
///
/// `extern struct` for ABI stability — sound metadata could later be
/// streamed over the wire if adding new sounds at runtime is ever
/// allowed (not in v1).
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
/// step / jump / death — fill in alongside the AI bots in a future
/// pass).
///
/// Per-sound `gain`: your own gun is the loudest thing you hear, and the
/// confirms (3/4/5) stay audible over it because they are tonal. A burst
/// overlaps three shots and still peaks near 0.85, short of clipping.
///
/// Private: every consumer (the mixer, the diagnostics banner) reaches
/// the table through `lookup`/`totalBytes`, so the raw rows stay an
/// implementation detail.
const sounds: [limits.MAX_SOUND_IDS]Sound = .{
    .{ .pcm_ptr = &silence_pcm, .pcm_len = silence_pcm.len, .gain = 1.0 }, // 0 silence
    .{ .pcm_ptr = &fire_pcm, .pcm_len = fire_pcm.len, .gain = 1.0 }, // 1 fire
    .{ .pcm_ptr = &impact_pcm, .pcm_len = impact_pcm.len, .gain = 0.5 }, // 2 impact (wall)
    .{ .pcm_ptr = &hit_body_pcm, .pcm_len = hit_body_pcm.len, .gain = 0.7 }, // 3 enemy body
    .{ .pcm_ptr = &hit_head_pcm, .pcm_len = hit_head_pcm.len, .gain = 0.8 }, // 4 enemy head
    .{ .pcm_ptr = &kill_pcm, .pcm_len = kill_pcm.len, .gain = 0.8 }, // 5 kill
    .{ .pcm_ptr = &alarm_pcm, .pcm_len = alarm_pcm.len, .gain = 0.45 }, // 6 map warning
    .{ .pcm_ptr = &grind_pcm, .pcm_len = grind_pcm.len, .gain = 0.7 }, // 7 map sliding
    .{ .pcm_ptr = &hurt_pcm, .pcm_len = hurt_pcm.len, .gain = 0.8 }, // 8 hurt
    .{ .pcm_ptr = &swing_pcm, .pcm_len = swing_pcm.len, .gain = 0.6 }, // 9 swing
    .{ .pcm_ptr = &punch_pcm, .pcm_len = punch_pcm.len, .gain = 1.0 }, // 10 punch
    .{ .pcm_ptr = &clink_pcm, .pcm_len = clink_pcm.len, .gain = 0.5 }, // 11 clink
    .{ .pcm_ptr = &blast_pcm, .pcm_len = blast_pcm.len, .gain = 1.0 }, // 12 blast
    .{ .pcm_ptr = &reload_pcm, .pcm_len = reload_pcm.len, .gain = 0.6 }, // 13 reload
    .{ .pcm_ptr = &step_pcm, .pcm_len = step_pcm.len, .gain = 0.55 }, // 14 somebody's step
    .{ .pcm_ptr = &step_pcm, .pcm_len = step_pcm.len, .gain = 0.20 }, // 15 own step
    .{ .pcm_ptr = &jump_pcm, .pcm_len = jump_pcm.len, .gain = 0.30 }, // 16 jump
    .{ .pcm_ptr = &land_pcm, .pcm_len = land_pcm.len, .gain = 0.60 }, // 17 landing
    .{ .pcm_ptr = &sniper_pcm, .pcm_len = sniper_pcm.len, .gain = 1.0 }, // 18 sniper
    .{ .pcm_ptr = &lift_pcm, .pcm_len = lift_pcm.len, .gain = 0.7 }, // 19 lift
    .{ .pcm_ptr = &squeal_pcm, .pcm_len = squeal_pcm.len, .gain = 0.8 }, // 20 squeal
    .{ .pcm_ptr = &rain_pcm, .pcm_len = rain_pcm.len, .gain = 0.10 }, // 21 rain
    .{ .pcm_ptr = &pistol_pcm, .pcm_len = pistol_pcm.len, .gain = 0.8 }, // 22 pistol
    .{ .pcm_ptr = &suppressed_pcm, .pcm_len = suppressed_pcm.len, .gain = 0.45 }, // 23 any gun, suppressed
    .{ .pcm_ptr = &groan_pcm, .pcm_len = groan_pcm.len, .gain = 0.9 }, // 24 groan
};

/// Look up a sound by `sound_id`. Returns the silence sentinel for
/// any out-of-range index — the mixer never crashes on a malformed
/// event, it just plays nothing.
///
/// Inlined and trivial; CLAUDE rule 20 (primitives only) is moot
/// here because there's no loop.
pub inline fn lookup(sound_id: u8) *const Sound {
    // Out-of-range ids resolve to slot 0 (silence) so the mixer never
    // indexes past the table. Use the positive form (rule 11): pick
    // the in-range id, else the silence sentinel.
    const index: u8 = if (sound_id < limits.MAX_SOUND_IDS) sound_id else 0;
    assert(index < limits.MAX_SOUND_IDS);
    const result = &sounds[index];
    // Every row — including the reserved slots — holds at least the
    // 1 ms silence blob, so a future zero-length entry trips here
    // rather than starving the mixer's voice loop.
    assert(result.pcm_len > 0);
    return result;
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

test "lookup: id 3 is the enemy body-hit confirm" {
    const s = lookup(3);
    try testing.expectEqual(@as(u32, hit_body_pcm.len), s.pcm_len);
    try testing.expect(s.pcm_len > 0);
}

test "lookup: id 4 is the enemy headshot confirm" {
    const s = lookup(4);
    try testing.expectEqual(@as(u32, hit_head_pcm.len), s.pcm_len);
    try testing.expect(s.pcm_len > 0);
}

test "hit confirms: headshot is pitched up, so it is shorter than the body tick" {
    // The headshot blob is the body tick pitched up a fifth and
    // trimmed shorter — a regression that re-baked them at the same
    // length (or swapped the pair) would defeat the "headshot reads
    // brighter/snappier" intent. Assert the length ordering rather
    // than the exact sample count so a small duration retune doesn't
    // churn the test.
    try testing.expect(hit_head_pcm.len < hit_body_pcm.len);
    // And both are distinct from the world thunk they replace.
    try testing.expect(hit_body_pcm.len != impact_pcm.len);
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
        @as(u32, silence_pcm.len * @sizeOf(i16)) + // slot 0
        @as(u32, fire_pcm.len * @sizeOf(i16)) + // slot 1
        @as(u32, impact_pcm.len * @sizeOf(i16)) + // slot 2
        @as(u32, hit_body_pcm.len * @sizeOf(i16)) + // slot 3
        @as(u32, hit_head_pcm.len * @sizeOf(i16)) + // slot 4
        @as(u32, kill_pcm.len * @sizeOf(i16)) + // slot 5
        @as(u32, alarm_pcm.len * @sizeOf(i16)) + // slot 6
        @as(u32, grind_pcm.len * @sizeOf(i16)) + // slot 7
        @as(u32, hurt_pcm.len * @sizeOf(i16)) + // slot 8
        @as(u32, swing_pcm.len * @sizeOf(i16)) + // slot 9
        @as(u32, punch_pcm.len * @sizeOf(i16)) + // slot 10
        @as(u32, clink_pcm.len * @sizeOf(i16)) + // slot 11
        @as(u32, blast_pcm.len * @sizeOf(i16)) + // slot 12
        @as(u32, reload_pcm.len * @sizeOf(i16)) + // slot 13
        @as(u32, step_pcm.len * 2 * @sizeOf(i16)) + // slots 14 and 15 share one
        @as(u32, jump_pcm.len * @sizeOf(i16)) + // slot 16
        @as(u32, land_pcm.len * @sizeOf(i16)) + // slot 17
        @as(u32, sniper_pcm.len * @sizeOf(i16)) + // slot 18
        @as(u32, lift_pcm.len * @sizeOf(i16)) + // slot 19
        @as(u32, squeal_pcm.len * @sizeOf(i16)) + // slot 20
        @as(u32, rain_pcm.len * @sizeOf(i16)) + // slot 21
        @as(u32, pistol_pcm.len * @sizeOf(i16)) + // slot 22
        @as(u32, suppressed_pcm.len * @sizeOf(i16)) + // slot 23
        @as(u32, groan_pcm.len * @sizeOf(i16)); // slot 24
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
    var hit_body_nonzero: bool = false;
    for (hit_body_pcm) |s| if (s != 0) {
        hit_body_nonzero = true;
        break;
    };
    try testing.expect(hit_body_nonzero);
    var hit_head_nonzero: bool = false;
    for (hit_head_pcm) |s| if (s != 0) {
        hit_head_nonzero = true;
        break;
    };
    try testing.expect(hit_head_nonzero);
}
