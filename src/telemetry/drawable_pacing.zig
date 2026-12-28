//! Late-return detector: decides, once, whether the `CAMetalLayer` needs
//! its spare drawable.
//!
//! Why this exists
//! ---------------
//! Every screen starts at `limits.DRAWABLES_START` (2) drawables, which
//! keeps `nextDrawable` blocking close to scanout and holds click-to-photon
//! at about one frame on the built-in 120 Hz panel. Some displays (a 60 Hz
//! two-tile 6K in native fullscreen, Dec 2026) return the on-screen buffer
//! past the next vsync. With two drawables the CPU then has nothing to
//! render into, the frame slips a whole vsync, and pacing alternates 16.6
//! and 33 ms while the CPU and GPU sit idle. A third drawable absorbs it.
//! Keying that on refresh rate would guess; this module watches what the
//! display actually does.
//!
//! The rule
//! --------
//! After a 1 s warmup, judge windows of `limits.PACING_WINDOW_FRAMES`
//! frames. A frame is *long* when its cadence (time since the previous
//! frame) is at least 1.5 refresh intervals while the engine's own work
//! (CPU work plus the wait on the previous GPU frame) stayed under half an
//! interval. Long frames with idle hardware can only mean the display held
//! a buffer. A window with more than `limits.PACING_LONG_FRAMES_MAX` of
//! them raises once; a window under it resets. The raise is one-way: a
//! spare drawable never hurts pacing under display sync, so there is nothing to flap back to.
//!
//! It only runs with display sync. Without it a spare drawable did not
//! shorten the pauses, and up to a third of the frames were never shown.
//!
//! The module is pure (the caller passes the clock), main-thread only, and
//! holds a few scalars: no ring, no heap (CLAUDE rule 2).

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");

/// Startup frames are not steady state (window and Space setup, first PSO
/// use), and the fullscreen transition alone stretches several frames.
/// Same 1 s window as `hitch_counter` and `latency_stats`.
const WARMUP_NS: u64 = 1_000_000_000;

comptime {
    assert(WARMUP_NS == 1_000 * 1_000_000);
    assert(limits.PACING_LONG_FRAMES_MAX < limits.PACING_WINDOW_FRAMES);
}

pub const DrawablePacing = struct {
    /// One refresh interval, set once from the screen's refresh rate.
    refresh_ns: u64,

    /// Clock of the first recorded frame (0 until then) and of the
    /// previous one, for the cadence.
    first_frame_ns: u64,
    last_frame_ns: u64,

    /// The current judging window.
    window_frames: u32,
    window_long: u32,

    /// Set by the one raise; every later frame returns early.
    raised: bool,
};

pub fn initInPlace(self: *DrawablePacing, refresh_ns: u64) void {
    assert(refresh_ns > 0);
    assert(refresh_ns < 1_000_000_000); // < 1 s; a sane refresh interval.

    self.refresh_ns = refresh_ns;
    self.first_frame_ns = 0;
    self.last_frame_ns = 0;
    self.window_frames = 0;
    self.window_long = 0;
    self.raised = false;
}

/// Record one frame. `now_ns` is the frame's end clock, `work_ns` the
/// engine's own time this frame (CPU work plus the in-flight GPU wait,
/// display waits excluded). Returns true exactly once: on the frame whose
/// window shows the display returning buffers late. The caller then raises
/// the layer to `limits.MAX_DRAWABLES`.
pub fn recordFrame(self: *DrawablePacing, now_ns: u64, work_ns: u64) bool {
    assert(self.refresh_ns > 0);
    if (self.raised) return false;

    if (self.first_frame_ns == 0) self.first_frame_ns = now_ns;
    assert(now_ns >= self.first_frame_ns);
    assert(now_ns >= self.last_frame_ns);
    const previous_ns = self.last_frame_ns;
    self.last_frame_ns = now_ns;
    if (now_ns - self.first_frame_ns < WARMUP_NS) return false;
    // The first post-warmup frame still has a warmup predecessor, which is
    // fine: the cadence is only a difference of two clocks.
    assert(previous_ns != 0);

    self.window_frames += 1;
    if (isLongFrame(now_ns - previous_ns, work_ns, self.refresh_ns)) self.window_long += 1;
    if (self.window_frames < limits.PACING_WINDOW_FRAMES) return false;

    assert(self.window_frames == limits.PACING_WINDOW_FRAMES);
    const late = self.window_long > limits.PACING_LONG_FRAMES_MAX;
    self.window_frames = 0;
    self.window_long = 0;
    self.raised = late;
    return late;
}

/// A frame that took at least 1.5 refresh intervals while the engine
/// worked under half of one. Integer math in doubled units so 1.5 needs no
/// float (CLAUDE rule 18: rounding stated, not implied).
fn isLongFrame(cadence_ns: u64, work_ns: u64, refresh_ns: u64) bool {
    assert(refresh_ns > 0);
    const slipped = cadence_ns * 2 >= refresh_ns * 3;
    const idle = work_ns * 2 < refresh_ns;
    return slipped and idle;
}

// =============================================================================
// Tests
// =============================================================================
//
// Each test drives the detector with a synthetic clock: 1 s of warmup at
// the refresh interval, then a pattern of frame cadences. Expected outcomes
// come from the rule in the header, not from the code: a window raises only
// when more than `PACING_LONG_FRAMES_MAX` of its frames are long *and* idle.

const REFRESH_60_NS: u64 = 16_666_667;
const BASE_NS: u64 = 5_000_000_000; // Non-zero; 0 is the "no frame yet" sentinel.

const Feed = struct {
    now_ns: u64,
    raises: u32,
};

/// Run `frames` frames of one cadence and work, counting raises.
fn feed(pacing: *DrawablePacing, state: *Feed, frames: u32, cadence_ns: u64, work_ns: u64) void {
    assert(frames > 0);
    assert(cadence_ns > 0);
    for (0..frames) |_| {
        state.now_ns += cadence_ns;
        if (recordFrame(pacing, state.now_ns, work_ns)) state.raises += 1;
    }
}

fn warmedUp(pacing: *DrawablePacing, refresh_ns: u64) Feed {
    initInPlace(pacing, refresh_ns);
    var state = Feed{ .now_ns = BASE_NS, .raises = 0 };
    // 1 s plus one frame at the refresh cadence covers the warmup exactly.
    const warmup_frames: u32 = @intCast(WARMUP_NS / refresh_ns + 1);
    feed(pacing, &state, warmup_frames, refresh_ns, 100_000);
    assert(state.raises == 0);
    assert(pacing.window_frames <= 1);
    return state;
}

test "the 6K pattern (alternating 1 and 2 vsyncs, idle) raises once" {
    var pacing: DrawablePacing = undefined;
    var state = warmedUp(&pacing, REFRESH_60_NS);
    // 50% long frames, as the 6K logged at 38-55 fps.
    for (0..4 * limits.PACING_WINDOW_FRAMES) |_| {
        feed(&pacing, &state, 1, REFRESH_60_NS, 100_000);
        feed(&pacing, &state, 1, 2 * REFRESH_60_NS, 100_000);
    }
    try std.testing.expectEqual(@as(u32, 1), state.raises);
    try std.testing.expect(pacing.raised);
}

test "steady pacing never raises" {
    var pacing: DrawablePacing = undefined;
    var state = warmedUp(&pacing, 8_333_333);
    feed(&pacing, &state, 10 * limits.PACING_WINDOW_FRAMES, 8_333_333, 100_000);
    try std.testing.expectEqual(@as(u32, 0), state.raises);
}

test "slow frames from our own work never raise" {
    // The engine, not the display, is late: more drawables would not help,
    // so the detector must stay out of it (the hitch gate reports these).
    var pacing: DrawablePacing = undefined;
    var state = warmedUp(&pacing, REFRESH_60_NS);
    feed(&pacing, &state, 4 * limits.PACING_WINDOW_FRAMES, 2 * REFRESH_60_NS, REFRESH_60_NS);
    try std.testing.expectEqual(@as(u32, 0), state.raises);
}

test "the threshold sits between PACING_LONG_FRAMES_MAX and one more" {
    // Exactly at the cap stays; one over raises. Long frames go first in
    // the window so the window boundary lands on a normal frame.
    var at_cap: DrawablePacing = undefined;
    var state = warmedUp(&at_cap, REFRESH_60_NS);
    const frames_left = limits.PACING_WINDOW_FRAMES - at_cap.window_frames;
    feed(&at_cap, &state, limits.PACING_LONG_FRAMES_MAX, 2 * REFRESH_60_NS, 0);
    feed(&at_cap, &state, frames_left - limits.PACING_LONG_FRAMES_MAX, REFRESH_60_NS, 0);
    try std.testing.expectEqual(@as(u32, 0), state.raises);
    try std.testing.expectEqual(@as(u32, 0), at_cap.window_frames);

    var over: DrawablePacing = undefined;
    state = warmedUp(&over, REFRESH_60_NS);
    const over_left = limits.PACING_WINDOW_FRAMES - over.window_frames;
    feed(&over, &state, limits.PACING_LONG_FRAMES_MAX + 1, 2 * REFRESH_60_NS, 0);
    feed(&over, &state, over_left - limits.PACING_LONG_FRAMES_MAX - 1, REFRESH_60_NS, 0);
    try std.testing.expectEqual(@as(u32, 1), state.raises);
}

test "isLongFrame: 1.5 intervals is the slip boundary, half an interval the idle one" {
    const t: u64 = 1_000;
    try std.testing.expect(isLongFrame(1_500, 0, t));
    try std.testing.expect(!isLongFrame(1_499, 0, t));
    try std.testing.expect(isLongFrame(2_000, 499, t));
    try std.testing.expect(!isLongFrame(2_000, 500, t));
}

test "warmup frames never count, however late" {
    var pacing: DrawablePacing = undefined;
    initInPlace(&pacing, REFRESH_60_NS);
    var state = Feed{ .now_ns = BASE_NS, .raises = 0 };
    // 29 frames at 33 ms = 0.97 s, all inside the warmup.
    feed(&pacing, &state, 29, 2 * REFRESH_60_NS, 0);
    try std.testing.expectEqual(@as(u32, 0), pacing.window_frames);
    try std.testing.expectEqual(@as(u32, 0), pacing.window_long);
}
