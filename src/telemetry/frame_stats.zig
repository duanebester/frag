//! Rolling per-frame timing — average / min / max over a fixed window,
//! flushed at a fixed cadence to stderr.
//!
//! Two parallel rings: **frame cadence** (wall-clock time between
//! `recordFrame` calls, including any vsync stall) and **CPU work**
//! (the workload time the caller measured for this frame, excluding
//! the vsync wait).  With `setDisplaySyncEnabled:YES`, cadence is
//! pinned to 1 / refresh_hz by `nextDrawable` blocking, so by itself
//! it never tells us anything about engine load — the useful number
//! is the *work* ring, which is what the HUD bars now display. We
//! still keep cadence around because (a) a frame *miss* shows up
//! there as a doubled cadence sample, and (b) the stderr line
//! reports both so a future regression in vsync stall is visible.
//!
//! Why a fixed window and not an exponential moving average?
//! ---------------------------------------------------------
//! EMA hides spikes. For a 120 Hz game, a single 16 ms hitch on an
//! otherwise 8.3 ms frame is the *only* thing we care about. Reporting
//! `min / avg / max` from a sliding window of raw samples shows that
//! hitch directly, instead of smoothing it into a slightly-elevated
//! average. CLAUDE rule 7: optimise for the slowest case, not the mean.
//!
//! Static allocation
//! -----------------
//! The sample ring is a fixed-cap `[CAPACITY]u64` allocated inline. No
//! heap traffic during a frame (CLAUDE rule 2). One second @ 240 Hz =
//! 240 samples; we size to 256 to absorb the next-power-of-two slack.
//!
//! Threading
//! ---------
//! Single-threaded, main-thread only. The engine owns one `FrameStats`
//! directly and `recordFrame` runs once per frame on the main thread.
//! A `FrameStats` carries no atomics, so it is never shared between
//! threads — concurrent `recordFrame` calls would race the shared ring
//! index and the window aggregates. The cross-thread instrument is
//! `gpu_stats.zig`, which needs an SPSC ring for its off-thread
//! producer.

const std = @import("std");
const assert = std.debug.assert;
const log = @import("../core/log.zig");

const clock = @import("../platform/clock.zig");

/// 256 samples covers >1 s at 240 Hz; the windowed report cadence is
/// 1 s by default so the ring is rewritten once per report interval
/// at most. Power-of-two simplifies the modulo into an `& mask`.
pub const CAPACITY: u32 = 256;

comptime {
    assert(CAPACITY > 0);
    assert((CAPACITY & (CAPACITY - 1)) == 0); // power-of-two
}

const CAPACITY_MASK: u32 = CAPACITY - 1;

/// Default flush cadence — log a `min / avg / max` line every second.
/// Module-private: the cadence is not a caller-tuned surface, and only
/// `CAPACITY` crosses the module boundary (read by `gfx/hud.zig` to
/// index the ring) — CLAUDE rule 10.
const DEFAULT_REPORT_INTERVAL_NS: u64 = 1_000_000_000;

pub const FrameStats = struct {
    // Ring of recent frame durations in nanoseconds. `samples_ns` is
    // wall-clock cadence between `recordFrame` calls; `work_samples_ns`
    // is the caller-supplied CPU workload duration for the same frame.
    // Both rings share `samples_len` and `write_index` because they
    // are written together — splitting the indices would let them
    // drift out of phase (CLAUDE rule 10: don't duplicate state).
    samples_ns: [CAPACITY]u64,
    work_samples_ns: [CAPACITY]u64,
    samples_len: u32,
    write_index: u32,

    // Cumulative counters since process start (handy for end-of-run
    // summaries; also lets us report total frames in the periodic log).
    total_frames: u64,

    // Wall-clock anchors.
    last_tick_ns: u64,
    last_report_ns: u64,
    report_interval_ns: u64,

    // Frames-and-time window since the last flush. Reset by `report`.
    // Cadence (wall-clock) aggregates...
    window_frames: u32,
    window_min_ns: u64,
    window_max_ns: u64,
    window_sum_ns: u64,
    // ... and the parallel CPU-work aggregates.
    window_work_min_ns: u64,
    window_work_max_ns: u64,
    window_work_sum_ns: u64,
};

/// Initialise in place per CLAUDE rule 13. Must be called after
/// `clock.init()` because we read `clock.nowNanoseconds()` to anchor
/// the first window.
pub fn initInPlace(self: *FrameStats) void {
    self.samples_ns = @splat(0);
    self.work_samples_ns = @splat(0);
    self.samples_len = 0;
    self.write_index = 0;

    self.total_frames = 0;

    // Post-init read-back (CLAUDE rule 3): the ring index, fill count,
    // and lifetime total start zeroed — matches `gpu_stats`/`latency_stats`
    // and pins the shared-index invariant from frame zero.
    assert(self.samples_len == 0);
    assert(self.write_index == 0);
    assert(self.total_frames == 0);

    const now_ns = clock.nowNanoseconds();
    self.last_tick_ns = now_ns;
    self.last_report_ns = now_ns;
    self.report_interval_ns = DEFAULT_REPORT_INTERVAL_NS;

    resetWindow(self);
}

inline fn resetWindow(self: *FrameStats) void {
    self.window_frames = 0;
    self.window_min_ns = std.math.maxInt(u64);
    self.window_max_ns = 0;
    self.window_sum_ns = 0;
    self.window_work_min_ns = std.math.maxInt(u64);
    self.window_work_max_ns = 0;
    self.window_work_sum_ns = 0;
}

/// Record one completed frame. Call exactly once at the same point in
/// each frame (we use end-of-frame in `engine.runOneFrame`).
///
/// `work_ns` is the **CPU work duration** for this frame as measured
/// by the caller — the wall-clock time spent doing engine work,
/// excluding any block on `nextDrawable`/vsync. The wall-clock
/// cadence between calls (including the vsync stall) is measured
/// here from `clock.nowNanoseconds()`.
///
/// Why split the two? With `setDisplaySyncEnabled:YES` the cadence is
/// pinned to the refresh interval — every frame at 120 Hz reads
/// 8.33 ms, regardless of how much work we did. The HUD bars must
/// reflect *headroom* (work / budget), not the vsync clock, otherwise
/// they're red on every frame the moment vsync engages.
///
/// If the report interval has elapsed, this also flushes a one-line
/// summary to stderr and starts a new window. The flush is bounded
/// (CLAUDE rule 4): one `log.note` call, no allocation.
pub fn recordFrame(self: *FrameStats, work_ns: u64) void {
    const now_ns = clock.nowNanoseconds();
    assert(now_ns >= self.last_tick_ns);
    const dt_ns: u64 = now_ns - self.last_tick_ns;
    self.last_tick_ns = now_ns;
    self.total_frames += 1;

    // Shared-index invariant (CLAUDE rule 3): the single write cursor
    // stays in range and the fill count never passes the ring depth, so
    // both rings index the same valid slot below.
    assert(self.write_index < CAPACITY);
    assert(self.samples_len <= CAPACITY);

    // Insert into both rings at the same slot — they share the
    // write index so a HUD reader sees consistent (cadence, work)
    // pairs at every offset.
    self.samples_ns[self.write_index] = dt_ns;
    self.work_samples_ns[self.write_index] = work_ns;
    self.write_index = (self.write_index + 1) & CAPACITY_MASK;
    if (self.samples_len < CAPACITY) self.samples_len += 1;

    // Update window aggregates for both timelines.
    self.window_frames += 1;
    self.window_sum_ns += dt_ns;
    if (dt_ns < self.window_min_ns) self.window_min_ns = dt_ns;
    if (dt_ns > self.window_max_ns) self.window_max_ns = dt_ns;
    self.window_work_sum_ns += work_ns;
    if (work_ns < self.window_work_min_ns) self.window_work_min_ns = work_ns;
    if (work_ns > self.window_work_max_ns) self.window_work_max_ns = work_ns;

    // Flush once per interval. Using `now_ns - last_report_ns` (rather
    // than counting frames) means the cadence is wall-clock-correct
    // even if the frame rate spikes or drops.
    const elapsed_ns: u64 = now_ns - self.last_report_ns;
    if (elapsed_ns >= self.report_interval_ns) {
        flushReport(self, elapsed_ns);
        self.last_report_ns = now_ns;
        resetWindow(self);
    }
}

fn flushReport(self: *const FrameStats, elapsed_ns: u64) void {
    assert(self.window_frames > 0);

    // Two ways to express FPS, both useful:
    //   - Window FPS = frames in this window / wall time of this window.
    //     Robust to long frames at window edges.
    //   - Avg ms-per-frame = window_sum_ns / window_frames. Same data,
    //     different unit, tells you total CPU/GPU work.
    const elapsed_s: f64 = @as(f64, @floatFromInt(elapsed_ns)) / 1e9;
    const fps_window: f64 = @as(f64, @floatFromInt(self.window_frames)) / elapsed_s;

    const frames_f: f64 = @floatFromInt(self.window_frames);
    const sum_ms: f64 = @as(f64, @floatFromInt(self.window_sum_ns)) / 1e6;
    const avg_ms: f64 = sum_ms / frames_f;
    const min_ms: f64 = @as(f64, @floatFromInt(self.window_min_ns)) / 1e6;
    const max_ms: f64 = @as(f64, @floatFromInt(self.window_max_ns)) / 1e6;

    // Same shape for the parallel CPU-work window. `work` is what
    // matters for headroom; `frame` shows the vsync-locked cadence.
    const work_sum_ms: f64 = @as(f64, @floatFromInt(self.window_work_sum_ns)) / 1e6;
    const work_avg_ms: f64 = work_sum_ms / frames_f;
    const work_min_ms: f64 = @as(f64, @floatFromInt(self.window_work_min_ns)) / 1e6;
    const work_max_ms: f64 = @as(f64, @floatFromInt(self.window_work_max_ns)) / 1e6;

    log.note(
        "[fps] {d:>5.1} fps  frame {d:>5.2} ms (min {d:>5.2}  max {d:>5.2})  cpu {d:>5.2} ms (min {d:>5.2}  max {d:>5.2})  frames_total={d}\n",
        .{
            fps_window,
            avg_ms,
            min_ms,
            max_ms,
            work_avg_ms,
            work_min_ms,
            work_max_ms,
            self.total_frames,
        },
    );
}

// =============================================================================
// Tests
// =============================================================================

test "initInPlace zeroes the window" {
    clock.init();
    var s: FrameStats = undefined;
    initInPlace(&s);
    try std.testing.expectEqual(@as(u32, 0), s.window_frames);
    try std.testing.expectEqual(@as(u64, 0), s.window_sum_ns);
    try std.testing.expectEqual(@as(u64, 0), s.window_max_ns);
    try std.testing.expectEqual(std.math.maxInt(u64), s.window_min_ns);
    try std.testing.expectEqual(@as(u64, 0), s.total_frames);
}

test "recordFrame advances counters and the ring" {
    clock.init();
    var s: FrameStats = undefined;
    initInPlace(&s);

    // Disable the periodic flush during the test by setting the
    // interval to never-elapse; we don't want stderr noise here.
    s.report_interval_ns = std.math.maxInt(u64);

    var i: u32 = 0;
    while (i < 5) : (i += 1) recordFrame(&s, 1_000_000); // 1 ms fake CPU work

    try std.testing.expectEqual(@as(u64, 5), s.total_frames);
    try std.testing.expectEqual(@as(u32, 5), s.window_frames);
    try std.testing.expect(s.window_max_ns >= s.window_min_ns);
    // Both rings advanced together; `work` window also valid.
    try std.testing.expect(s.window_work_max_ns >= s.window_work_min_ns);
    try std.testing.expectEqual(@as(u64, 5_000_000), s.window_work_sum_ns);
}
