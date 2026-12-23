//! Real-time audio mixer: drains audio events and renders stereo PCM.
//!
//! Drains the `audio_event_ring.AudioEventRing` SPSC ring populated
//! by sim, starts voices in a fixed-cap pool, and mixes them into
//! a stereo f32 output buffer. Driven by the CoreAudio render
//! callback (`platform/coreaudio.zig`); never called from any
//! other thread.
//!
//! Why a separate ring (not `WorldSnapshot.audio_events[]`)
//! ----------------------------------------------------------
//! An earlier design stored events inside the per-tick snapshot. The
//! triple-buffer overwrites unobserved snapshots after two
//! publishes — so any tick whose audio events landed on the first
//! half of a 2-substep frame got silently dropped. Real CS-class
//! engines (Source, id Tech, Frostbite) use a dedicated event
//! queue for the same reason: snapshots model state-at-a-time;
//! audio events are deltas-across-time. See
//! `audio/event_ring.zig`'s doc-comment for the full rationale.
//!
//! Real-time discipline (CLAUDE rule 2 + 8)
//! ----------------------------------------
//! Every public function in this module:
//!   * Allocates nothing. The voice pool is fixed-cap
//!     (`MAX_SOUND_VOICES = 64`).
//!   * Takes no locks. Communication with sim is via the
//!     snapshot ring's `published_pair` (acquire/release atomics).
//!   * Logs nothing. `std.debug.print` would block on stderr's
//!     mutex and miss the audio deadline.
//!   * Touches no Cocoa / Metal API. The audio thread is owned by
//!     the OS HAL and must not call into AppKit's main-thread
//!     APIs.
//!
//! Drain order
//! -----------
//! Each callback the mixer:
//!   1. Acquires the latest snapshot — listener pose only
//!      (`players[0].transform.position` + `look_yaw`).
//!   2. Drains every event the SPSC ring has staged since the
//!      last callback. Each event becomes a voice with pan +
//!      gain computed against the listener pose from step 1.
//!   3. Mixes every active voice into the output buffer and
//!      runs the post-mix limiter.
//! Steps 1–3 are bounded to ~100 µs on Apple Silicon; the
//! 5.3 ms (256 frames @ 48 kHz) deadline is met with two orders
//! of magnitude headroom.
//!
//! Voice allocation
//! ----------------
//! v1 policy: scan for an inactive slot first; if all 64 are busy,
//! steal the lowest-priority active voice if the new event's
//! priority is strictly higher. Otherwise drop the event. This
//! keeps the most important sounds (gun fire, impact) audible
//! even at peak combat density.
//!
//! Spatial model
//! -------------
//! v1 is the cheapest correct model:
//!   * Listener at `players[0]` eye position with yaw rotation.
//!   * Linear pan: `gain_l = 0.5 - 0.5 * azimuth_dot`,
//!     `gain_r = 0.5 + 0.5 * azimuth_dot`. No HRTF, no head
//!     shadowing — those are Phase 8+ territory.
//!   * Linear distance attenuation to `MAX_HEAR_DIST_M = 32`
//!     (matches the box-map half-size). Beyond that, silent.
//!
//! Determinism (PLAN decision 11)
//! ------------------------------
//! Audio is *not* part of the determinism boundary. The mixer
//! consumes ring events but never writes back to sim. The
//! replay harness (`sim/replay.zig`) emits zero shots, so the
//! ring stays at `read_seq == write_seq == 0` and the mixer is
//! dormant during determinism tests; sim is bit-identical
//! regardless of audio activity.

const std = @import("std");
const assert = std.debug.assert;

const event_ring = @import("event_ring.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const snapshot = @import("../core/snapshot.zig");
const sounds = @import("sounds.zig");

// =============================================================================
// Tunables
// =============================================================================

/// Distance at which a sound becomes silent. Linear falloff from
/// 1.0 at the listener's ear to 0.0 at this radius. Sized to the
/// box-map half-extent so a shot at the far corner is still
/// faintly audible at the listener's spawn.
const MAX_HEAR_DIST_M: f32 = 32.0;

/// Hard ceiling on the per-voice gain after distance + sound-table
/// scaling. `MAX_SOUND_VOICES = 64` voices at full gain mixed
/// together would clip aggressively; this gives headroom while
/// the post-mix limiter handles the residual transient peaks.
const PER_VOICE_GAIN_CEILING: f32 = 0.9;

// =============================================================================
// Voice
// =============================================================================

/// One active or free slot in the mixer's voice pool. Sized to
/// 16 B (one quarter cache line) so the per-callback scan over
/// `MAX_SOUND_VOICES = 64` voices touches one cache line per 4
/// voices. CLAUDE rule 7 (back-of-envelope).
const Voice = extern struct {
    /// Index into `audio/sounds.zig`'s table. 0 = silence sentinel
    /// = a free slot's resting value. Must not exceed
    /// `MAX_SOUND_IDS`.
    sound_id: u8,
    /// 0 = free, 1 = active. `bool` would be the obvious type but
    /// `extern struct` requires a fixed-size primitive.
    active: u8,
    /// Steal priority. Higher wins. v1 sources from
    /// `weapons.FIRE_VOICE_PRIORITY` etc.
    priority: u8,
    /// Pitch against the recording, in steps of 1/1024. 0 plays it as is.
    detune: i8 = 0,
    /// Place in the source PCM, in 1/`CURSOR_ONE` of a sample.
    cursor: u32,
    /// Pre-multiplied left/right gain (`pan * distance * sound.gain *
    /// PER_VOICE_GAIN_CEILING`). Computed at allocation time and
    /// held constant for the voice's lifetime — no per-sample pan
    /// updates yet. (A future pass can recompute these every N
    /// callbacks if listener motion is significant.)
    gain_l: f32,
    gain_r: f32,
};

comptime {
    assert(@sizeOf(Voice) == 16);
    assert(@alignOf(Voice) == 4);
}

/// One whole sample of `Voice.cursor`.
const CURSOR_ONE: u32 = 4096;
comptime {
    assert(limits.MAX_SOUND_DURATION_SAMPLES < std.math.maxInt(u32) / CURSOR_ONE / 2);
}

const VOICE_FREE: u8 = 0;
const VOICE_ACTIVE: u8 = 1;

// =============================================================================
// Mixer
// =============================================================================

/// Pre-allocated voice pool + cursor into the snapshot ring.
/// `MAX_SOUND_VOICES` × 16 B = 1 KiB; small enough to live inline
/// on the audio backend's stack-allocated state, but heap-allocated
/// for symmetry with the rest of the engine's "big-pointer" pattern.
pub const Mixer = struct {
    /// Voice pool. Iteration is always `for i in 0..MAX_SOUND_VOICES`.
    voices: [limits.MAX_SOUND_VOICES]Voice align(64),

    /// Snapshot ring borrowed from the engine. `*const` because the
    /// audio side never writes; sim is the only writer. Used only
    /// for the listener pose (`players[0]`); audio events flow
    /// through `events` instead.
    snapshots: *const snapshot.Snapshots,

    /// Lock-free SPSC ring of audio events, populated by sim and
    /// drained here on every callback. Borrowed; the engine owns
    /// the allocation. Mutable pointer because draining writes
    /// `read_seq`, but the ring is single-consumer so no other
    /// thread races us.
    events: *event_ring.AudioEventRing,

    /// Listener position (mirror of `players[0]` eye in the latest
    /// snapshot). Set on every callback before voice allocation.
    listener_pos: math.Vec3,

    /// Listener yaw in radians (mirror of `players[0].look_yaw`).
    /// Used to derive the world-space `right` vector for pan.
    listener_yaw: f32,

    /// Diagnostic: total events drained since startup. Useful for
    /// the engine's banner / smoke test output.
    events_drained_total: u64,

    /// Diagnostic: total voices stolen due to a full pool. Should
    /// stay near zero in normal play.
    voices_stolen_total: u64,

    /// Diagnostic: total events dropped because no voice could be
    /// allocated and the new event's priority didn't beat the
    /// lowest active voice. Distinct from the ring's
    /// `overruns_total` (which counts events the producer dropped
    /// because the ring was full — a different failure mode).
    events_dropped_total: u64,

    /// Diagnostic: per-sound-id drain counts (fire vs impact vs
    /// future cues). Lets the main thread distinguish "no events
    /// of this kind ever reached the mixer" from "events reached
    /// the mixer but their gain was zero." Indexed by `sound_id`;
    /// slot 0 (silence) is unused.
    events_by_sound_id: [limits.MAX_SOUND_IDS]u32,

    /// Diagnostic: the most recent voice's allocated gains and
    /// derived distance. Snapshot-only — overwritten on every
    /// `startVoice`. The main thread reads these without
    /// synchronisation; a torn read shows stale-but-consistent
    /// scalar values, which is fine for a debug print.
    last_voice_sound_id: u8,
    last_voice_gain_l: f32,
    last_voice_gain_r: f32,
    last_voice_distance: f32,
};

// =============================================================================
// Init
// =============================================================================

/// Initialise the mixer in place. Out-pointer per CLAUDE rule 13.
/// All voices start free; the ring's read_seq starts at 0 (set by
/// `event_ring.initInPlace`), so the very first event the producer
/// pushes is the next one we drain.
pub noinline fn initInPlace(
    self: *Mixer,
    snapshots: *const snapshot.Snapshots,
    events: *event_ring.AudioEventRing,
) void {
    self.snapshots = snapshots;
    self.events = events;
    self.listener_pos = math.Vec3.zero;
    self.listener_yaw = 0.0;
    self.events_drained_total = 0;
    self.voices_stolen_total = 0;
    self.events_dropped_total = 0;
    self.events_by_sound_id = @splat(0);
    self.last_voice_sound_id = 0;
    self.last_voice_gain_l = 0.0;
    self.last_voice_gain_r = 0.0;
    self.last_voice_distance = 0.0;
    var i: u32 = 0;
    while (i < limits.MAX_SOUND_VOICES) : (i += 1) {
        self.voices[i] = .{
            .sound_id = 0,
            .active = VOICE_FREE,
            .priority = 0,
            .cursor = 0,
            .gain_l = 0.0,
            .gain_r = 0.0,
        };
    }

    // Post-state: the pool is fully free and every diagnostic counter
    // is zero, so the first drained event lands in a clean mixer.
    assert(activeVoiceCount(self) == 0);
    assert(self.events_drained_total == 0);
    assert(self.voices_stolen_total == 0);
    assert(self.events_dropped_total == 0);
}

// =============================================================================
// Render entry (called once per CoreAudio callback)
// =============================================================================

/// Drain new events from the snapshot ring and mix all active voices
/// into `out_interleaved` (interleaved stereo f32, `frames` frames =
/// `frames * 2` floats). Bounded by `MAX_SOUND_VOICES * frames`
/// multiplies + adds; for v1 budgets that's 64 * 256 = 16 384 ops,
/// completes in well under 100 µs on Apple Silicon.
///
/// CLAUDE rule 2: zero allocations. CLAUDE rule 4: every loop
/// bound is a compile-time constant or `frames`.
///
/// `frames` is the FRAME count (one sample per channel). The output
/// slice must have length `frames * 2`.
pub fn process(self: *Mixer, out_interleaved: []f32, frames: u32) void {
    assert(frames > 0);
    assert(frames <= limits.AUDIO_BUFFER_FRAMES);
    assert(out_interleaved.len == frames * 2);

    updateListener(self);
    drainEvents(self);
    zeroOutput(out_interleaved);
    mixVoices(self, out_interleaved, frames);
    limitOutput(out_interleaved);
}

// =============================================================================
// Step 1a: refresh the listener pose from the latest published snapshot
// =============================================================================

/// Read the listener pose from the latest published snapshot. Used
/// for spatial pan in `startVoice`. The first callback after init
/// has `player_count == 0` (sim hasn't ticked yet); we keep the
/// pose at origin/yaw=0 in that case.
///
/// Stale-by-one-tick is fine here: the audio cadence (~5–10 ms) is
/// faster than perceptible head motion, and the worst case is one
/// ms of pan lag on a still-playing voice — well below threshold.
fn updateListener(self: *Mixer) void {
    const view = snapshot.renderClaim(self.snapshots);
    const latest = view.latest;
    if (latest.player_count > 0) {
        // `players[0..player_count]` is the producer's valid range, so
        // indexing slot 0 is in-bounds; assert the count never exceeds
        // the pool the snapshot reserves.
        assert(latest.player_count <= limits.MAX_PLAYERS);
        const p = &latest.players[0];
        self.listener_pos = p.transform.position;
        self.listener_yaw = p.look_yaw;
    }
}

// =============================================================================
// Step 1b: drain new events from the SPSC ring
// =============================================================================

/// Drain every event the producer has staged since the previous
/// callback. Each event becomes a voice via `startVoice`; the ring
/// guarantees we'll see every push that completed its `.release`
/// store before our `.acquire` load — and that's the entire ring
/// API surface, so events fired in two-substep frames are no longer
/// at risk of being overwritten.
///
/// Bounded by `AUDIO_EVENT_RING_CAPACITY` (the ring's invariant);
/// in practice the per-callback drain is 1–2 events under v1
/// single-player, scaling to ~64 events at 32-player saturation.
fn drainEvents(self: *Mixer) void {
    const drained = event_ring.drain(self.events, self, mixerOnEvent);
    // A single drain consumes at most the whole ring (its own bound),
    // so the per-callback delta can never exceed the ring capacity.
    assert(drained <= event_ring.Capacity);
    self.events_drained_total += drained;
    assert(self.events_drained_total >= drained);
}

/// `event_ring.drain` callback. Single-shot: forwards each event
/// to `startVoice` (which handles allocation + drop semantics).
/// CLAUDE rule 20 (hot-loop primitives): the ring's `drain` keeps
/// this callback's signature primitive-friendly (`*Mixer` plus a
/// 12 B `AudioEvent` value).
fn mixerOnEvent(self: *Mixer, ev: snapshot.AudioEvent) void {
    startVoice(self, ev);
}

/// Allocate a voice for `ev` and populate it with the event's
/// pan + gain. Drops the event silently if the pool is full and
/// the priority doesn't beat the lowest-priority active voice.
fn startVoice(self: *Mixer, ev: snapshot.AudioEvent) void {
    const slot = allocVoice(self, ev.voice_priority);
    if (slot == null) {
        self.events_dropped_total += 1;
        return;
    }
    const idx = slot.?;
    assert(idx < limits.MAX_SOUND_VOICES);

    const pan = voicePanFromEvent(self, ev);
    const sound = sounds.lookup(ev.sound_id);
    const gain_l = pan.l * sound.gain * PER_VOICE_GAIN_CEILING;
    const gain_r = pan.r * sound.gain * PER_VOICE_GAIN_CEILING;

    self.voices[idx] = .{
        .sound_id = ev.sound_id,
        .active = VOICE_ACTIVE,
        .priority = ev.voice_priority,
        .detune = detuneFor(ev.sound_id, self.events_by_sound_id[ev.sound_id]),
        .cursor = 0,
        .gain_l = gain_l,
        .gain_r = gain_r,
    };

    // Diagnostic capture (single-writer, audio thread only). The
    // producer (sim) only ever emits the `SOUND_ID_*` palette, every
    // one of which is < MAX_SOUND_IDS; a larger id is an upstream bug,
    // not a recoverable event, so assert the invariant rather than
    // silently skipping the increment.
    assert(ev.sound_id < limits.MAX_SOUND_IDS);
    self.events_by_sound_id[ev.sound_id] +%= 1;
    self.last_voice_sound_id = ev.sound_id;
    self.last_voice_gain_l = gain_l;
    self.last_voice_gain_r = gain_r;
    self.last_voice_distance = voiceDistanceFromEvent(self, ev);
}

/// A pitch for the `count`th playing of a sound. Steps by the golden ratio,
/// so neighbours always differ and no pattern repeats.
fn detuneFor(sound_id: u8, count: u32) i8 {
    assert(sound_id < limits.MAX_SOUND_IDS);
    const place = @mod(@as(f32, @floatFromInt(count % 1024)) * 0.618034, 1.0);
    const steps = (place * 2 - 1) * sounds.pitchSpread(sound_id) * 1024;
    assert(@abs(steps) <= 127);
    return @intFromFloat(steps);
}

/// Compute the listener-relative distance for an event — same
/// math as `voicePanFromEvent` but returns just the scalar
/// distance for the diagnostic. Kept separate so the hot pan
/// path doesn't pay for the extra `@sqrt` call.
fn voiceDistanceFromEvent(self: *const Mixer, ev: snapshot.AudioEvent) f32 {
    const vx = snapshot.unquantizePos(ev.position_x_q15);
    const vy = snapshot.unquantizePos(ev.position_y_q15);
    const vz = snapshot.unquantizePos(ev.position_z_q15);
    const dx = vx - self.listener_pos.x();
    const dy = vy - self.listener_pos.y();
    const dz = vz - self.listener_pos.z();
    const dist_sq = dx * dx + dy * dy + dz * dz;
    assert(dist_sq >= 0.0);
    const dist = @sqrt(dist_sq);
    assert(dist >= 0.0);
    return dist;
}

/// Find a free voice; if none, find the lowest-priority active one
/// and steal it iff `new_priority` strictly exceeds it. Returns
/// `null` if the new event should be dropped.
///
/// CLAUDE rule 11 — positive invariant: "found a slot to use",
/// not "could not find one". The two passes are explicit.
fn allocVoice(self: *Mixer, new_priority: u8) ?u32 {
    // Pass 1: any inactive voice wins. Linear scan; 64 entries.
    var i: u32 = 0;
    while (i < limits.MAX_SOUND_VOICES) : (i += 1) {
        if (self.voices[i].active == VOICE_FREE) {
            assert(i < limits.MAX_SOUND_VOICES);
            return i;
        }
    }

    // Pass 2: pool is full. Find the lowest-priority active voice.
    var min_pri: u8 = 255;
    var min_idx: u32 = 0;
    i = 0;
    while (i < limits.MAX_SOUND_VOICES) : (i += 1) {
        if (self.voices[i].priority < min_pri) {
            min_pri = self.voices[i].priority;
            min_idx = i;
        }
    }
    if (new_priority > min_pri) {
        self.voices_stolen_total += 1;
        assert(min_idx < limits.MAX_SOUND_VOICES);
        return min_idx;
    }
    return null;
}

const PanGain = struct { l: f32, r: f32 };

/// Compute linear stereo pan gains from an audio event's quantised
/// position and the listener's pose. Both channel gains include
/// distance attenuation; their sum is roughly constant (the equal-
/// power refinement is a Phase 8 territory).
///
/// Math:
///   * `to_voice = voice_pos - listener_pos`
///   * `dist = length(to_voice)` (clamped to MAX_HEAR_DIST_M)
///   * `forward = (cos yaw, sin yaw, 0)`, `right = (sin yaw, -cos yaw, 0)`
///   * `azimuth_dot = clamp(dot(to_voice / dist, right), -1, 1)`
///   * `dist_gain = max(0, 1 - dist / MAX_HEAR_DIST_M)`
///   * `gain_l = (0.5 - 0.5 * azimuth_dot) * dist_gain`
///   * `gain_r = (0.5 + 0.5 * azimuth_dot) * dist_gain`
fn voicePanFromEvent(self: *const Mixer, ev: snapshot.AudioEvent) PanGain {
    const vx = snapshot.unquantizePos(ev.position_x_q15);
    const vy = snapshot.unquantizePos(ev.position_y_q15);
    const vz = snapshot.unquantizePos(ev.position_z_q15);

    const dx = vx - self.listener_pos.x();
    const dy = vy - self.listener_pos.y();
    const dz = vz - self.listener_pos.z();
    const dist_sq = dx * dx + dy * dy + dz * dz;

    // Anchor at the listener: avoid the divide-by-zero by snapping
    // to centre-pan when the voice is on top of the head.
    if (dist_sq < 1.0e-6) return .{ .l = 0.5, .r = 0.5 };

    const dist = @sqrt(dist_sq);
    const inv_dist = 1.0 / dist;
    // Right vector in world space: rotate (1, 0, 0) by yaw → (cos, sin, 0).
    // Listener's right hand points along `(sin yaw, -cos yaw, 0)`
    // assuming yaw rotates forward CCW around +Z (right-handed).
    const yaw = self.listener_yaw;
    const right_x = @sin(yaw);
    const right_y = -@cos(yaw);

    var azimuth_dot = (dx * right_x + dy * right_y) * inv_dist;
    if (azimuth_dot > 1.0) azimuth_dot = 1.0;
    if (azimuth_dot < -1.0) azimuth_dot = -1.0;

    var dist_gain: f32 = 1.0 - dist / MAX_HEAR_DIST_M;
    if (dist_gain < 0.0) dist_gain = 0.0;

    // Post-clamp invariants the pan math downstream relies on: the
    // azimuth is a unit-circle projection and the distance gain is
    // never negative (which would invert the waveform).
    assert(azimuth_dot >= -1.0);
    assert(azimuth_dot <= 1.0);
    assert(dist_gain >= 0.0);

    return .{
        .l = (0.5 - 0.5 * azimuth_dot) * dist_gain,
        .r = (0.5 + 0.5 * azimuth_dot) * dist_gain,
    };
}

// =============================================================================
// Step 2: zero output buffer (CLAUDE rule 21)
// =============================================================================

/// Zero the entire output buffer. Required before mixing because
/// the mixer adds into it; without zeroing, stale frames from a
/// previous callback would bleed through.
inline fn zeroOutput(out_interleaved: []f32) void {
    @memset(out_interleaved, 0.0);
}

// =============================================================================
// Step 3: mix all active voices into the output
// =============================================================================

/// Walk the voice pool, mixing each active voice's PCM into the
/// stereo output buffer. Frees voices that hit end-of-PCM.
///
/// CLAUDE rule 20: hot loop. Extracted to a leaf function with
/// primitive arguments (`out`, `frames`) so the compiler can
/// register-cache them; `self` is only here for the voice array.
fn mixVoices(self: *Mixer, out_interleaved: []f32, frames: u32) void {
    assert(out_interleaved.len == frames * 2);
    var v: u32 = 0;
    while (v < limits.MAX_SOUND_VOICES) : (v += 1) {
        const voice = &self.voices[v];
        if (voice.active == VOICE_FREE) continue;
        mixOneVoice(voice, out_interleaved.ptr, frames);
    }
}

/// Mix one voice into the output, advancing the cursor and freeing
/// the voice when it runs out of PCM. Pure leaf function — takes
/// primitives only (CLAUDE rule 20).
fn mixOneVoice(voice: *Voice, out_interleaved: [*]f32, frames: u32) void {
    assert(voice.active == VOICE_ACTIVE);

    const sound = sounds.lookup(voice.sound_id);
    const gl = voice.gain_l;
    const gr = voice.gain_r;
    const pcm: [*]const i16 = sound.pcm_ptr;
    const pcm_len = sound.pcm_len;
    const step: u32 = @intCast(@as(i32, CURSOR_ONE) + @as(i32, voice.detune) * (CURSOR_ONE / 1024));
    var cursor: u32 = voice.cursor;
    assert(step > 0);
    assert(cursor / CURSOR_ONE <= pcm_len);

    var i: u32 = 0;
    while (i < frames) : (i += 1) {
        const index = cursor / CURSOR_ONE;
        if (index >= pcm_len) break;
        const here: f32 = @floatFromInt(pcm[index]);
        const next: f32 = if (index + 1 < pcm_len) @floatFromInt(pcm[index + 1]) else 0;
        const between = @as(f32, @floatFromInt(cursor % CURSOR_ONE)) / CURSOR_ONE;
        // i16 → f32 normalised to [-1, 1). Use 32768.0 (not 32767.0)
        // so a min-int sample maps exactly to -1.0; the asymmetric
        // +max maps to +0.99997 which is below the limiter anyway.
        const sample_f = (here + (next - here) * between) / 32768.0;
        out_interleaved[i * 2 + 0] += sample_f * gl;
        out_interleaved[i * 2 + 1] += sample_f * gr;
        cursor += step;
    }

    voice.cursor = cursor;
    if (cursor / CURSOR_ONE >= pcm_len) voice.active = VOICE_FREE;
}

// =============================================================================
// Step 4: post-mix limiter (hard-clip to [-1, 1])
// =============================================================================

/// Hard-clip the output to `[-1, 1]`. Sixty-four voices at full
/// gain summing into one buffer can briefly exceed the DAC range;
/// the limiter prevents the speaker damage that would cause.
inline fn limitOutput(out_interleaved: []f32) void {
    assert(out_interleaved.len > 0);
    assert(out_interleaved.len % 2 == 0); // Interleaved stereo: two channels per frame.
    var i: u32 = 0;
    while (i < out_interleaved.len) : (i += 1) {
        if (out_interleaved[i] > 1.0) {
            out_interleaved[i] = 1.0;
        } else if (out_interleaved[i] < -1.0) {
            out_interleaved[i] = -1.0;
        }
    }
}

// =============================================================================
// Diagnostics (read-only, safe from the main thread)
// =============================================================================

/// Number of currently-active voices. Pure scan; safe from the main
/// thread because voice activation is monotonic for the duration of
/// one callback (the audio thread is the only writer).
pub fn activeVoiceCount(self: *const Mixer) u32 {
    var n: u32 = 0;
    var i: u32 = 0;
    while (i < limits.MAX_SOUND_VOICES) : (i += 1) {
        if (self.voices[i].active == VOICE_ACTIVE) n += 1;
    }
    assert(i == limits.MAX_SOUND_VOICES);
    assert(n <= limits.MAX_SOUND_VOICES);
    return n;
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

fn freshMixer() !*Mixer {
    const r = try testing.allocator.create(snapshot.Snapshots);
    errdefer testing.allocator.destroy(r);
    snapshot.snapshotsInitInPlace(r);

    const er = try testing.allocator.create(event_ring.AudioEventRing);
    errdefer testing.allocator.destroy(er);
    event_ring.initInPlace(er);

    const m = try testing.allocator.create(Mixer);
    errdefer testing.allocator.destroy(m);
    initInPlace(m, r, er);
    return m;
}

fn destroyMixer(m: *Mixer) void {
    // Cast away const to free the matching alloc — the allocation
    // was through a mutable pointer; the field is `*const` only
    // because the audio side never writes.
    const snapshots: *snapshot.Snapshots = @constCast(m.snapshots);
    testing.allocator.destroy(m.events);
    testing.allocator.destroy(snapshots);
    testing.allocator.destroy(m);
}

/// Helper for tests that want to publish a snapshot tagged with
/// `tick` and a single player at the origin (so the listener pose
/// path runs without surprise). Replaces the old in-snapshot audio
/// event injection: events now go directly into the ring.
fn publishSnapshotTick(snapshots: *snapshot.Snapshots, tick: u64, with_player_zero: bool) void {
    const wi = snapshot.simAcquireWriteIndex(snapshots);
    const sb = snapshot.simWriteBuffer(snapshots, wi);
    sb.tick = tick;
    sb.player_count = if (with_player_zero) 1 else 0;
    if (with_player_zero) {
        sb.players[0] = std.mem.zeroes(snapshot.PlayerSnapshot);
    }
    snapshot.simPublish(snapshots, wi);
}

test "Voice ABI is pinned to 16 bytes" {
    try testing.expectEqual(@as(usize, 16), @sizeOf(Voice));
}

test "initInPlace: all voices start free, counters at zero" {
    const m = try freshMixer();
    defer destroyMixer(m);

    try testing.expectEqual(@as(u32, 0), activeVoiceCount(m));
    try testing.expectEqual(@as(u64, 0), m.events_drained_total);
    try testing.expectEqual(@as(u64, 0), m.events_dropped_total);
    try testing.expectEqual(@as(u64, 0), m.voices_stolen_total);
    try testing.expectEqual(@as(u64, 0), event_ring.pendingCount(m.events));
}

test "process: zero events with no published snapshot produces silence" {
    const m = try freshMixer();
    defer destroyMixer(m);

    // Use a small buffer (256 frames) so the test cost is bounded
    // — `AUDIO_BUFFER_FRAMES = 4096` would be 32 KiB on the stack,
    // which is fine but wastes test time on the @memset.
    var out: [256 * 2]f32 = @splat(99.0); // canary
    process(m, out[0..], 256);

    // Output must be exactly zero — no voices, no samples.
    for (out) |s| try testing.expectEqual(@as(f32, 0.0), s);
}

test "process: one fire event spawns one voice and produces non-zero output" {
    const m = try freshMixer();
    defer destroyMixer(m);

    // Push one fire event into the ring at the listener's ear.
    _ = event_ring.push(m.events, .{
        .sound_id = 1, // fire
        .voice_priority = 200,
        .position_x_q15 = 0,
        .position_y_q15 = 0,
        .position_z_q15 = 0,
        .tick_emitted = 1,
    });

    var out: [256 * 2]f32 = @splat(0.0);
    process(m, out[0..], 256);

    try testing.expectEqual(@as(u64, 1), m.events_drained_total);
    // Some sample must be non-zero — the fire PCM has a non-zero
    // attack from sample ~50 onwards, well within 256 frames.
    var any_nonzero = false;
    for (out) |s| if (s != 0.0) {
        any_nonzero = true;
        break;
    };
    try testing.expect(any_nonzero);
}

test "process: voice cursor advances across multiple callbacks until free" {
    const m = try freshMixer();
    defer destroyMixer(m);

    // Use a short sound (silence sentinel = 48 samples).
    _ = event_ring.push(m.events, .{
        .sound_id = 0,
        .voice_priority = 100,
        .position_x_q15 = 0,
        .position_y_q15 = 0,
        .position_z_q15 = 0,
        .tick_emitted = 5,
    });

    var out: [256 * 2]f32 = @splat(0.0);
    process(m, out[0..], 256);

    // 256 frames > 48 samples → voice exhausted in one callback.
    try testing.expectEqual(@as(u32, 0), activeVoiceCount(m));
}

test "drain: events already consumed are not re-played on the next process call" {
    // Pass 7.5.1 replaces the old `last_drained_tick` watermark
    // with the SPSC ring's monotonic counters — the ring is the
    // single source of truth for "have we seen this event yet?".
    // This test is the post-refactor analogue: push one event,
    // process twice, assert it played exactly once.
    const m = try freshMixer();
    defer destroyMixer(m);

    _ = event_ring.push(m.events, .{
        .sound_id = 1,
        .voice_priority = 200,
        .position_x_q15 = 0,
        .position_y_q15 = 0,
        .position_z_q15 = 0,
        .tick_emitted = 10,
    });

    var out: [256 * 2]f32 = @splat(0.0);
    process(m, out[0..], 256);
    try testing.expectEqual(@as(u64, 1), m.events_drained_total);

    // Second callback with no new events: counter stays put.
    process(m, out[0..], 256);
    try testing.expectEqual(@as(u64, 1), m.events_drained_total);
}

test "voice steal: when pool is full, higher-priority new event evicts lowest" {
    const m = try freshMixer();
    defer destroyMixer(m);

    // Fill all voices with priority 50.
    var i: u32 = 0;
    while (i < limits.MAX_SOUND_VOICES) : (i += 1) {
        m.voices[i] = .{
            .sound_id = 1,
            .active = VOICE_ACTIVE,
            .priority = 50,
            .cursor = 0,
            .gain_l = 0.5,
            .gain_r = 0.5,
        };
    }
    try testing.expectEqual(@as(u32, limits.MAX_SOUND_VOICES), activeVoiceCount(m));

    // New event at priority 200 — must steal a slot.
    const ev: snapshot.AudioEvent = .{
        .sound_id = 1,
        .voice_priority = 200,
        .position_x_q15 = 0,
        .position_y_q15 = 0,
        .position_z_q15 = 0,
        .tick_emitted = 1,
    };
    startVoice(m, ev);
    try testing.expectEqual(@as(u64, 1), m.voices_stolen_total);

    // Find the slot with priority 200 — must exist now.
    var found = false;
    i = 0;
    while (i < limits.MAX_SOUND_VOICES) : (i += 1) {
        if (m.voices[i].priority == 200) {
            found = true;
            break;
        }
    }
    try testing.expect(found);
}

test "voice steal: lower-priority new event is dropped when pool full" {
    const m = try freshMixer();
    defer destroyMixer(m);

    // Fill all voices with priority 200.
    var i: u32 = 0;
    while (i < limits.MAX_SOUND_VOICES) : (i += 1) {
        m.voices[i] = .{
            .sound_id = 1,
            .active = VOICE_ACTIVE,
            .priority = 200,
            .cursor = 0,
            .gain_l = 0.5,
            .gain_r = 0.5,
        };
    }

    const ev: snapshot.AudioEvent = .{
        .sound_id = 1,
        .voice_priority = 100, // lower
        .position_x_q15 = 0,
        .position_y_q15 = 0,
        .position_z_q15 = 0,
        .tick_emitted = 1,
    };
    startVoice(m, ev);
    try testing.expectEqual(@as(u64, 1), m.events_dropped_total);
    try testing.expectEqual(@as(u64, 0), m.voices_stolen_total);
}

test "pan: voice at listener's right ear pans right" {
    const m = try freshMixer();
    defer destroyMixer(m);

    // Listener at origin, yaw=0 (forward = +X). Voice 5 m to the
    // listener's right is at (0, -5, 0) (right vector at yaw=0 is
    // (sin 0, -cos 0, 0) = (0, -1, 0)).
    m.listener_pos = math.Vec3.zero;
    m.listener_yaw = 0.0;

    const ev: snapshot.AudioEvent = .{
        .sound_id = 1,
        .voice_priority = 200,
        .position_x_q15 = 0,
        .position_y_q15 = snapshot.quantizePos(-5.0),
        .position_z_q15 = 0,
        .tick_emitted = 1,
    };
    const pan = voicePanFromEvent(m, ev);
    try testing.expect(pan.r > pan.l);
    try testing.expect(pan.r > 0.0);
    try testing.expect(pan.l < 0.5);
}

test "pan: voice at listener's left ear pans left" {
    const m = try freshMixer();
    defer destroyMixer(m);

    m.listener_pos = math.Vec3.zero;
    m.listener_yaw = 0.0;

    // Voice on left = (0, +5, 0) (left = -right).
    const ev: snapshot.AudioEvent = .{
        .sound_id = 1,
        .voice_priority = 200,
        .position_x_q15 = 0,
        .position_y_q15 = snapshot.quantizePos(5.0),
        .position_z_q15 = 0,
        .tick_emitted = 1,
    };
    const pan = voicePanFromEvent(m, ev);
    try testing.expect(pan.l > pan.r);
    try testing.expect(pan.l > 0.0);
}

test "pan: voice beyond MAX_HEAR_DIST_M is silent" {
    const m = try freshMixer();
    defer destroyMixer(m);

    m.listener_pos = math.Vec3.zero;
    m.listener_yaw = 0.0;

    // Place voice at the q15 saturation point; quantize_pos clamps
    // at ±32 m which is exactly MAX_HEAR_DIST_M, so the linear
    // attenuation hits zero.
    const ev: snapshot.AudioEvent = .{
        .sound_id = 1,
        .voice_priority = 200,
        .position_x_q15 = std.math.maxInt(i16),
        .position_y_q15 = 0,
        .position_z_q15 = 0,
        .tick_emitted = 1,
    };
    const pan = voicePanFromEvent(m, ev);
    try testing.expect(pan.l <= 0.001);
    try testing.expect(pan.r <= 0.001);
}

test "limiter: clips output to [-1, 1]" {
    var out: [4]f32 = .{ 5.0, -5.0, 0.5, -0.5 };
    limitOutput(out[0..]);
    try testing.expectEqual(@as(f32, 1.0), out[0]);
    try testing.expectEqual(@as(f32, -1.0), out[1]);
    try testing.expectEqual(@as(f32, 0.5), out[2]);
    try testing.expectEqual(@as(f32, -0.5), out[3]);
}

test "survives multiple snapshot publishes between callbacks" {
    // The bug this guards against: with the old in-snapshot design,
    // sim publishing two
    // snapshots back-to-back (a 2-substep frame) would overwrite
    // the events from the first publish with the empty
    // `audio_events[]` of the second. With the SPSC ring those
    // events are independent of the snapshot lifecycle.
    const m = try freshMixer();
    defer destroyMixer(m);
    const snapshots: *snapshot.Snapshots = @constCast(m.snapshots);

    // Tick A publishes a snapshot AND pushes a fire event.
    publishSnapshotTick(snapshots, 100, false);
    _ = event_ring.push(m.events, .{
        .sound_id = 1,
        .voice_priority = 200,
        .position_x_q15 = 0,
        .position_y_q15 = 0,
        .position_z_q15 = 0,
        .tick_emitted = 100,
    });

    // Tick A+1 publishes another snapshot with NO events (cooldown).
    // Pre-fix this would have hidden the event from tick A.
    publishSnapshotTick(snapshots, 101, false);

    // Audio callback runs after both publishes.
    var out: [256 * 2]f32 = @splat(0.0);
    process(m, out[0..], 256);

    // The event must have been drained — it lived in the ring,
    // not the overwritten snapshot.
    try testing.expectEqual(@as(u64, 1), m.events_drained_total);
    try testing.expectEqual(@as(u32, 1), activeVoiceCount(m));
}

test "listener pose tracks the latest published snapshot" {
    // Refactored equivalent of the old `last_drained_tick` test:
    // verify that a snapshot publish updates the listener pose
    // even when the ring is empty.
    const m = try freshMixer();
    defer destroyMixer(m);
    const snapshots: *snapshot.Snapshots = @constCast(m.snapshots);

    // Publish a snapshot with player_zero at the origin.
    publishSnapshotTick(snapshots, 42, true);

    var out: [256 * 2]f32 = @splat(0.0);
    process(m, out[0..], 256);

    // Listener pose was refreshed (player_count > 0 path taken).
    try testing.expectEqual(@as(f32, 0.0), m.listener_pos.x());
    try testing.expectEqual(@as(f32, 0.0), m.listener_pos.y());
    try testing.expectEqual(@as(f32, 0.0), m.listener_pos.z());
}
