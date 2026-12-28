//! Frame-time stability counter — the perf tier 5 hitch gate.
//!
//! A "hitch" is a frame whose per-frame CPU work overran the present
//! budget (`1 / display_refresh_hz`). AAA studios care about the 1% /
//! 0.1% low far more than the average: a single frame that blows the
//! budget is a visible stutter, even when the mean frame time looks
//! perfect. `frame_stats.zig` argues exactly this ("a single 16 ms
//! hitch on an otherwise 8.3 ms frame is the only thing we care
//! about") but only *reports* it — this module turns it into a
//! gate: count frames over budget, track the worst one, and emit a
//! PASS/FAIL verdict at shutdown.
//!
//! Why we gate CPU *work*, not wall-clock cadence
//! ----------------------------------------------
//! With `setDisplaySyncEnabled:YES`, `nextDrawable` blocks until the
//! next vsync edge, so the wall-clock cadence is pinned to the refresh
//! period — every frame reads ~8.33 ms at 120 Hz regardless of load
//! (see `frame_stats.zig`). Counting cadence `> budget` would flag
//! roughly half the frames on boundary jitter alone, and cadence
//! already "tells us nothing about headroom". The signal
//! that actually predicts a dropped frame is the engine's per-frame
//! *work*: when work exceeds the budget, the present deadline is
//! missed and the player sees a stutter. So we feed `cpu_work_ns`
//! (the same headroom number the HUD bars show) and a hitch is
//! `work_ns > budget_ns`. In steady state we sit at tens of µs of an
//! 8.33 ms budget (~100× headroom), so a correct engine reports zero
//! hitches — and the gate lights up the moment a spike would have
//! cost a frame.
//!
//! Static allocation (CLAUDE rule 2)
//! ---------------------------------
//! Unlike `frame_stats.zig` this keeps no sample ring: the windowed
//! min/avg/max already lives there, and the gate only needs running
//! scalar counters (total, over-budget, max). No heap, no ring, no
//! per-frame allocation — three integer updates per frame.
//!
//! Threading
//! ---------
//! Single-threaded, main-thread only. `recordFrame` is called once
//! per frame from `engine.runOneFrame` right beside
//! `frame_stats.recordFrame`. Never share a `HitchCounter` between
//! threads (the cross-thread instrument is `gpu_stats.zig`, which
//! needs an SPSC ring because its producer is a Metal-owned thread).

const std = @import("std");
const assert = std.debug.assert;
const log = @import("../core/log.zig");

const clock = @import("../platform/clock.zig");

/// Reference present budget — one frame at 120 Hz, in nanoseconds
/// (1 / 120 s = 8.333… ms). Module-private: only this file's tests
/// read it (CLAUDE rule 10). The engine always converts the live
/// `display_refresh_hz` via `budgetNanosecondsFromHz`, so there is no
/// runtime fallback path through this constant.
const DEFAULT_BUDGET_NS: u64 = 8_333_333;

/// Default flush cadence — log a `[hitch]` line every second, in step
/// with `frame_stats.zig`'s `[fps]` line and `gpu_stats.zig`'s `[gpu]`
/// line so a dev scanning stderr sees all three together.
/// Module-private: the cadence is not a caller-tuned surface (CLAUDE
/// rule 10).
const DEFAULT_REPORT_INTERVAL_NS: u64 = 1_000_000_000;

/// Frames recorded within this window of the first frame are startup
/// noise (first-use pipeline compiles, window and Space setup, the
/// AppKit launch burst), not steady-state hitches, so the gate counts
/// them in `warmup_frames` instead. Same 1 s window and rationale as
/// `latency_stats.DEFAULT_WARMUP_NS`.
const DEFAULT_WARMUP_NS: u64 = 1_000_000_000;

comptime {
    assert(DEFAULT_WARMUP_NS == 1_000 * 1_000_000);
    assert(DEFAULT_WARMUP_NS >= DEFAULT_REPORT_INTERVAL_NS);
}

comptime {
    // A 120 Hz budget must be a hair under 8.34 ms and a hair over
    // 8.33 ms — a blatantly-true assertion documenting the unit
    // (CLAUDE rule 3) so a future edit to the literal is caught.
    assert(DEFAULT_BUDGET_NS > 8_300_000);
    assert(DEFAULT_BUDGET_NS < 8_400_000);
}

pub const HitchCounter = struct {
    // Gate configuration. A frame is a hitch when its CPU work exceeds
    // this budget; set once at init from the live display refresh.
    budget_ns: u64,

    // Cumulative counters since process start. These three are the
    // gate's whole state — `frames_over_budget == 0` is the PASS
    // condition, `max_work_ns` is the worst frame seen.
    frames_total: u64,
    frames_over_budget: u64,
    max_work_ns: u64,

    // Startup exclusion. `warmup_anchor_ns` is the first frame's clock
    // (0 until then); frames within `warmup_ns` of it only bump
    // `warmup_frames` and never reach the gate counters above.
    warmup_ns: u64,
    warmup_anchor_ns: u64,
    warmup_frames: u64,

    // Wall-clock anchors for the once-per-second `[hitch]` line.
    last_report_ns: u64,
    report_interval_ns: u64,

    // Window aggregates since the last flush, reset by `flushReport`.
    window_frames: u32,
    window_over: u32,
    window_max_ns: u64,
};

/// Convert a display refresh rate (Hz) into a per-frame present budget
/// in nanoseconds. The engine reads `renderer.display_refresh_hz`
/// (120 on ProMotion, 60 on a vanilla panel) and hands the result to
/// `initInPlace`, so a 60 Hz monitor gates against 16.67 ms and a
/// 120 Hz one against 8.33 ms without a code change — mirrors the HUD's
/// own budget conversion (`gfx/hud.zig`), kept here so this telemetry
/// module needs no dependency on the gfx layer.
pub fn budgetNanosecondsFromHz(refresh_hz: f64) u64 {
    assert(refresh_hz > 0.0);
    assert(refresh_hz < 1000.0); // No panel refreshes faster than 1 kHz.
    const ns: f64 = 1.0e9 / refresh_hz;
    assert(ns > 0.0);
    return @intFromFloat(ns);
}

/// Initialise in place per CLAUDE rule 13. Must be called after
/// `clock.init()` because we anchor the first report window on the
/// clock. `budget_ns` is the present budget a frame must stay under;
/// a frame whose CPU work exceeds it is counted as a hitch.
pub fn initInPlace(self: *HitchCounter, budget_ns: u64) void {
    assert(budget_ns > 0);
    assert(budget_ns < 1_000_000_000); // < 1 s; a sane per-frame budget.

    self.budget_ns = budget_ns;

    self.frames_total = 0;
    self.frames_over_budget = 0;
    self.max_work_ns = 0;

    self.warmup_ns = DEFAULT_WARMUP_NS;
    self.warmup_anchor_ns = 0;
    self.warmup_frames = 0;

    const now_ns = clock.nowNanoseconds();
    self.last_report_ns = now_ns;
    self.report_interval_ns = DEFAULT_REPORT_INTERVAL_NS;

    resetWindow(self);
}

inline fn resetWindow(self: *HitchCounter) void {
    self.window_frames = 0;
    self.window_over = 0;
    self.window_max_ns = 0;
}

/// Record one completed frame's CPU work duration. Call exactly once
/// per frame from the main thread, beside `frame_stats.recordFrame`.
///
/// `work_ns` is the per-frame CPU work (vsync wait already subtracted
/// by the caller) — see the module doc for why we gate on work, not
/// wall-clock cadence. A frame counts as a hitch when `work_ns`
/// exceeds the present budget.
///
/// Flushes a one-line `[hitch]` summary to stderr once per report
/// interval. The flush is bounded (CLAUDE rule 4): one
/// `log.note`, no allocation.
pub fn recordFrame(self: *HitchCounter, work_ns: u64) void {
    assert(self.budget_ns > 0);

    // Startup frames are excluded from the gate (see `DEFAULT_WARMUP_NS`).
    // The report clock is restarted when warmup ends so the first
    // `[hitch]` window holds only steady-state frames.
    const now_ns = clock.nowNanoseconds();
    if (self.warmup_anchor_ns == 0) self.warmup_anchor_ns = now_ns;
    assert(now_ns >= self.warmup_anchor_ns);
    if (now_ns - self.warmup_anchor_ns < self.warmup_ns) {
        self.warmup_frames += 1;
        self.last_report_ns = now_ns;
        return;
    }

    self.frames_total += 1;
    self.window_frames += 1;

    // The hitch test, stated positively (CLAUDE rule 11): a frame is
    // healthy when it fits the budget; otherwise it is a hitch.
    if (work_ns <= self.budget_ns) {
        // Healthy frame — within the present budget.
    } else {
        self.frames_over_budget += 1;
        self.window_over += 1;
    }

    if (work_ns > self.max_work_ns) self.max_work_ns = work_ns;
    if (work_ns > self.window_max_ns) self.window_max_ns = work_ns;

    // Time-based flush so the cadence is wall-clock-correct even if the
    // frame rate spikes or drops.
    assert(now_ns >= self.last_report_ns);
    const elapsed_ns: u64 = now_ns - self.last_report_ns;
    if (elapsed_ns >= self.report_interval_ns) {
        flushReport(self);
        self.last_report_ns = now_ns;
        resetWindow(self);
    }
}

fn flushReport(self: *const HitchCounter) void {
    assert(self.window_frames > 0);

    const budget_ms: f64 = @as(f64, @floatFromInt(self.budget_ns)) / 1e6;
    const window_max_ms: f64 = @as(f64, @floatFromInt(self.window_max_ns)) / 1e6;

    log.note(
        "[hitch] over_budget={d}/{d} this window (budget {d:>5.2} ms)  worst {d:>5.2} ms  over_total={d}/{d}\n",
        .{
            self.window_over,
            self.window_frames,
            budget_ms,
            window_max_ms,
            self.frames_over_budget,
            self.frames_total,
        },
    );
}

/// End-of-run gate. Prints a one-line PASS/FAIL summary and returns
/// `true` when zero frames exceeded the budget across the whole run
/// (perf tier 5: "0 frames over budget across a 30 s run").
///
/// Returns `bool` (not `void`) so a caller can thread the verdict to a
/// process exit code — the same shape `bench/util.zig`'s `printRow`
/// uses for the headless gates. A run that recorded no frames at all
/// (e.g. init failed before the first frame) trivially passes.
pub fn flushSummary(self: *const HitchCounter) bool {
    // Gate invariant: the over-budget count is a subset of the frames
    // recorded, so it can never exceed the total (CLAUDE rule 3/11).
    assert(self.frames_over_budget <= self.frames_total);
    // `max_work_ns` consistency, as an implication (CLAUDE rule 3): if
    // any frame overran, the worst frame must itself exceed the budget.
    if (self.frames_over_budget > 0) assert(self.max_work_ns > self.budget_ns);

    const passed = self.frames_over_budget == 0;
    const verdict = if (passed) "PASS" else "FAIL";

    const budget_ms: f64 = @as(f64, @floatFromInt(self.budget_ns)) / 1e6;
    const worst_ms: f64 = @as(f64, @floatFromInt(self.max_work_ns)) / 1e6;

    log.note(
        "[hitch] summary: {d} frames, {d} over budget ({d:>5.2} ms), worst {d:>5.2} ms  warmup={d}  [{s}]\n",
        .{ self.frames_total, self.frames_over_budget, budget_ms, worst_ms, self.warmup_frames, verdict },
    );
    return passed;
}

// =============================================================================
// Tests
// =============================================================================

test "budgetNanosecondsFromHz converts the common panel rates" {
    // 120 Hz ProMotion and 60 Hz vanilla — the two the engine sees.
    try std.testing.expectEqual(@as(u64, 8_333_333), budgetNanosecondsFromHz(120.0));
    try std.testing.expectEqual(@as(u64, 16_666_666), budgetNanosecondsFromHz(60.0));
}

test "initInPlace zeroes the counters and stores the budget" {
    clock.init();
    var h: HitchCounter = undefined;
    initInPlace(&h, DEFAULT_BUDGET_NS);
    try std.testing.expectEqual(DEFAULT_BUDGET_NS, h.budget_ns);
    try std.testing.expectEqual(@as(u64, 0), h.frames_total);
    try std.testing.expectEqual(@as(u64, 0), h.frames_over_budget);
    try std.testing.expectEqual(@as(u64, 0), h.max_work_ns);
    try std.testing.expectEqual(@as(u32, 0), h.window_frames);
}

test "recordFrame counts only frames over budget and tracks the worst" {
    clock.init();
    var h: HitchCounter = undefined;
    initInPlace(&h, DEFAULT_BUDGET_NS);
    // Never flush during the test (avoids stderr noise + the reset).
    h.report_interval_ns = std.math.maxInt(u64);
    h.warmup_ns = 0;

    // Three healthy frames (well under the 8.33 ms budget) ...
    recordFrame(&h, 50_000); // 50 µs
    recordFrame(&h, 2_000_000); // 2 ms
    recordFrame(&h, 8_333_333); // exactly at budget — NOT a hitch
    // ... then two hitches.
    recordFrame(&h, 9_000_000); // 9 ms — over
    recordFrame(&h, 16_000_000); // 16 ms — over, and the worst

    try std.testing.expectEqual(@as(u64, 5), h.frames_total);
    try std.testing.expectEqual(@as(u64, 2), h.frames_over_budget);
    try std.testing.expectEqual(@as(u64, 16_000_000), h.max_work_ns);
}

test "flushSummary verdict: clean run passes, any hitch fails" {
    clock.init();

    // A run with no over-budget frames passes.
    var clean: HitchCounter = undefined;
    initInPlace(&clean, DEFAULT_BUDGET_NS);
    clean.report_interval_ns = std.math.maxInt(u64);
    clean.warmup_ns = 0;
    recordFrame(&clean, 100_000);
    recordFrame(&clean, 200_000);
    try std.testing.expect(flushSummary(&clean));

    // One over-budget frame fails the gate.
    var dirty: HitchCounter = undefined;
    initInPlace(&dirty, DEFAULT_BUDGET_NS);
    dirty.report_interval_ns = std.math.maxInt(u64);
    dirty.warmup_ns = 0;
    recordFrame(&dirty, 100_000);
    recordFrame(&dirty, 20_000_000); // 20 ms hitch
    try std.testing.expect(!flushSummary(&dirty));
}

test "a zero-frame run trivially passes the gate" {
    clock.init();
    var h: HitchCounter = undefined;
    initInPlace(&h, DEFAULT_BUDGET_NS);
    // No frames recorded — init failed before the loop, say.
    try std.testing.expect(flushSummary(&h));
    try std.testing.expectEqual(@as(u64, 0), h.frames_total);
}

test "startup hitches are excluded from the gate, later ones are not" {
    // Goal: the launch burst (pipeline compiles, window setup) must not
    // fail the run, while a hitch after warmup still must. Method: a
    // huge warmup window swallows a 31 ms frame (the real launch spike
    // seen on device); shrinking the window to zero makes the next 31 ms
    // frame count.
    clock.init();
    var h: HitchCounter = undefined;
    initInPlace(&h, DEFAULT_BUDGET_NS);
    h.report_interval_ns = std.math.maxInt(u64);
    h.warmup_ns = std.math.maxInt(u64) / 2;

    recordFrame(&h, 31_170_000);
    try std.testing.expectEqual(@as(u64, 1), h.warmup_frames);
    try std.testing.expectEqual(@as(u64, 0), h.frames_total);
    try std.testing.expect(flushSummary(&h));

    h.warmup_ns = 0;
    recordFrame(&h, 31_170_000);
    try std.testing.expectEqual(@as(u64, 1), h.frames_total);
    try std.testing.expectEqual(@as(u64, 1), h.frames_over_budget);
    try std.testing.expect(!flushSummary(&h));
}
