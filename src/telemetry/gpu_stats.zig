//! Whole-frame GPU timing — windowed min / avg / max over a fixed
//! window, flushed once per second to stderr. The GPU counterpart to
//! `frame_stats.zig` and the first instrument from perf tier 1a.
//!
//! What this measures
//! ------------------
//! `MTLCommandBuffer` exposes `GPUStartTime` / `GPUEndTime` (seconds,
//! `f64`) once it has *completed* on the device. Their difference is
//! the wall-clock time the command buffer spent executing on the GPU
//! — the single number PLAN §6 commits to ("GPU per frame < 2 ms")
//! but that the engine never measured before. `drawFrame` attaches a
//! completion handler (`gfx/gpu_timer.zig`) that reads the pair and
//! pushes one sample into this ring.
//!
//! Why this is split across two threads (and why a ring)
//! -----------------------------------------------------
//! The completion handler runs on a **Metal-owned thread**, not the
//! main thread — `GPUStartTime` is 0 until the buffer completes, so
//! the read has to happen inside the handler, off-thread. Folding a
//! sample directly into windowed aggregates from there would race the
//! main thread's flush. So this module splits cleanly in two:
//!
//!   * a lock-free SPSC ring carries raw `u64` ns samples across the
//!     thread boundary (producer = completion handler, consumer =
//!     main thread) — the exact pattern proven in
//!     `audio/event_ring.zig`;
//!   * all the windowing / min / avg / max / reporting logic lives
//!     consumer-side, single-threaded, mirroring `frame_stats.zig`.
//!
//! This keeps the off-thread code trivial (one atomic push) and the
//! aggregation code race-free, instead of trying to make the whole
//! windowed reducer thread-safe.
//!
//! Why min / avg / max and not p99 here
//! ------------------------------------
//! We mirror `frame_stats.zig`'s live report exactly: a windowed
//! min / avg / max line on stderr. p99 is a *gate* metric
//! computed by the bench harness via `bench/util.zig`'s
//! `medianAndP99` over a captured sample array — that lives in the
//! offscreen GPU bench, not in this live ring (and `bench/util.zig`
//! is a higher layer this telemetry module must not import).
//!
//! Static allocation (CLAUDE rule 2)
//! ---------------------------------
//! The sample ring is a fixed-cap `[CAPACITY]u64` inline in the
//! struct; the consumer window aggregates are scalars. No heap
//! traffic after init, and the producer path is a single bounded
//! atomic push — no syscalls, no locks (CLAUDE rule 8: the handler
//! batches one sample onto the ring).

const std = @import("std");
const assert = std.debug.assert;
const log = @import("../core/log.zig");

const clock = @import("../platform/clock.zig");

/// 256 samples covers >1 s at 240 Hz; the report cadence is 1 s by
/// default so the ring is drained well within one wrap. Power-of-two
/// turns the modulo into an `& mask` (mirrors `frame_stats.zig`).
/// Module-private: no consumer outside this file needs the ring depth
/// (CLAUDE rule 10).
const CAPACITY: u32 = 256;

comptime {
    assert(CAPACITY > 0);
    assert((CAPACITY & (CAPACITY - 1)) == 0); // power-of-two
}

const CAPACITY_MASK: u32 = CAPACITY - 1;

/// Default flush cadence — log a `[gpu]` line every second, in step
/// with `frame_stats.zig`'s `[fps]` line so a dev scanning stderr
/// sees both side-by-side. Module-private: the cadence is not a
/// caller-tuned surface (CLAUDE rule 10).
const DEFAULT_REPORT_INTERVAL_NS: u64 = 1_000_000_000;

pub const GpuStats = struct {
    // -------------------------------------------------------------------------
    // Cross-thread SPSC ring (producer = Metal completion thread).
    // -------------------------------------------------------------------------

    /// Raw GPU-frame durations in nanoseconds, indexed by `seq & MASK`.
    /// Written by the producer (completion handler), read by the
    /// consumer (main thread `drainAndReport`). Cache-aligned so the
    /// producer's per-slot write doesn't drag the counters into its L1.
    samples_ns: [CAPACITY]u64 align(64),

    /// Producer counter. Bumped with `.release` after staging a sample
    /// so the consumer's `.acquire` load sees the slot write first.
    /// Monotonic u64; never wraps. On its own cache line to avoid
    /// false sharing with the consumer's counter.
    write_seq: std.atomic.Value(u64) align(64),

    /// Consumer counter. Advanced with `.release` after a drain so the
    /// producer (next push) sees the slot freed. Its own cache line.
    read_seq: std.atomic.Value(u64) align(64),

    /// Diagnostic: samples the producer dropped because the consumer
    /// fell more than `CAPACITY` behind. Single-writer (producer).
    /// Should stay 0 — the main thread drains every frame, so the
    /// ring never holds more than a handful of samples.
    overruns_total: std.atomic.Value(u64),

    // -------------------------------------------------------------------------
    // Consumer-side state (main thread only — never touched off-thread).
    // -------------------------------------------------------------------------

    /// Total GPU frames folded since process start. Handy for an
    /// end-of-run summary and to confirm samples are actually flowing.
    total_frames: u64,

    /// Wall-clock anchor for the report cadence.
    last_report_ns: u64,
    report_interval_ns: u64,

    /// Window aggregates since the last flush, reset by `flushReport`.
    /// `window_frames` is GPU samples drained this window (may be 0 if
    /// no command buffer completed yet — the flush is skipped then).
    window_frames: u32,
    window_min_ns: u64,
    window_max_ns: u64,
    window_sum_ns: u64,
};

/// Initialise in place per CLAUDE rule 13. Must be called after
/// `clock.init()` because we anchor the first window on the clock.
///
/// `noinline` per CLAUDE rule 14 — the sample array is 2 KiB and a
/// `self.* = .{ ... }` literal would balloon the caller's stack
/// frame. Field-by-field init keeps every write addressed through
/// the out-pointer.
pub noinline fn initInPlace(self: *GpuStats) void {
    // SPSC counters first; assert the resulting state so a future
    // regression in `std.atomic.Value.init` lights up here.
    self.write_seq = .init(0);
    self.read_seq = .init(0);
    self.overruns_total = .init(0);
    assert(self.write_seq.load(.monotonic) == 0);
    assert(self.read_seq.load(.monotonic) == 0);

    // Zero the ring (CLAUDE rule 21: no buffer bleeds — a torn read,
    // impossible under SPSC, returns 0 ns rather than garbage).
    self.samples_ns = @splat(0);

    self.total_frames = 0;

    const now_ns = clock.nowNanoseconds();
    self.last_report_ns = now_ns;
    self.report_interval_ns = DEFAULT_REPORT_INTERVAL_NS;

    resetWindow(self);
}

inline fn resetWindow(self: *GpuStats) void {
    self.window_frames = 0;
    self.window_min_ns = std.math.maxInt(u64);
    self.window_max_ns = 0;
    self.window_sum_ns = 0;
}

// =============================================================================
// Producer side (Metal completion thread)
// =============================================================================

/// Push one GPU-frame duration sample. Single producer only — the
/// Metal completion handler is the sole caller; calling from two
/// threads is undefined behaviour.
///
/// Returns `true` if stored, `false` if the ring was full and the
/// sample was dropped (with `overruns_total` bumped). Callers ignore
/// the return; the counter is the canonical "consumer fell behind"
/// signal. Mirrors `audio/event_ring.zig`'s `push`. CLAUDE rule 5.
pub fn pushSampleNs(self: *GpuStats, ns: u64) bool {
    const w = self.write_seq.load(.monotonic);
    const r = self.read_seq.load(.acquire);
    assert(w >= r); // Monotonic counters; consumer never overtakes producer.

    if (w - r >= CAPACITY) {
        _ = self.overruns_total.fetchAdd(1, .monotonic);
        return false;
    }

    self.samples_ns[@intCast(w & CAPACITY_MASK)] = ns;
    // Post-store read-back (CLAUDE rule 3): the slot holds exactly what
    // we wrote, paired with the consumer's read in `foldSample`, before
    // the `.release` publishes it.
    assert(self.samples_ns[@intCast(w & CAPACITY_MASK)] == ns);
    // `.release` publishes the slot write before the counter bump.
    self.write_seq.store(w + 1, .release);
    return true;
}

// =============================================================================
// Consumer side (main thread)
// =============================================================================

/// Drain every sample the producer has published, fold each into the
/// window aggregates, and flush a `[gpu]` line once the report
/// interval has elapsed. Single consumer only — call once per frame
/// from the main thread (`engine.runOneFrame`).
///
/// The drain loop is bounded by `CAPACITY` (CLAUDE rule 4): under
/// SPSC invariants `write_seq - read_seq <= CAPACITY`, asserted
/// positively so a producer-side bug trips here. CLAUDE rule 11: the
/// loop terminates on the positive invariant `r == w` ("caught up").
pub fn drainAndReport(self: *GpuStats) void {
    const w = self.write_seq.load(.acquire);
    var r = self.read_seq.load(.monotonic);
    assert(w >= r);

    var drained: u32 = 0;
    while (r < w) : (r += 1) {
        assert(drained < CAPACITY);
        foldSample(self, self.samples_ns[@intCast(r & CAPACITY_MASK)]);
        drained += 1;
    }
    // `.release` so the producer's next push sees the slots freed.
    self.read_seq.store(r, .release);

    // Time-based flush so the cadence is wall-clock-correct even if
    // the frame rate spikes or no GPU sample arrived this frame.
    const now_ns = clock.nowNanoseconds();
    assert(now_ns >= self.last_report_ns);
    const elapsed_ns: u64 = now_ns - self.last_report_ns;
    if (elapsed_ns >= self.report_interval_ns) {
        // Only flush if we actually have GPU samples this window;
        // otherwise we'd divide by zero. A window with 0 GPU frames
        // (e.g. all frames dropped at `nextDrawable`) silently rolls
        // forward — `frames_dropped` in the engine already accounts.
        if (self.window_frames > 0) {
            flushReport(self, elapsed_ns);
            resetWindow(self);
        }
        self.last_report_ns = now_ns;
    }
}

/// Fold one drained sample into the window aggregates + total. Pure
/// scalar update; extracted so `drainAndReport` keeps the control
/// flow and this keeps the arithmetic (CLAUDE rule 5 / rule 20).
inline fn foldSample(self: *GpuStats, ns: u64) void {
    self.total_frames += 1;
    self.window_frames += 1;
    // The window count is a subset of the lifetime total (it resets each
    // flush while `total_frames` is cumulative), so it never runs ahead.
    assert(self.window_frames <= self.total_frames);
    self.window_sum_ns += ns;
    if (ns < self.window_min_ns) self.window_min_ns = ns;
    if (ns > self.window_max_ns) self.window_max_ns = ns;
    // With at least one sample folded, min and max are both real and
    // ordered (CLAUDE rule 3, pairs the read in `flushReport`).
    assert(self.window_min_ns <= self.window_max_ns);
}

fn flushReport(self: *const GpuStats, elapsed_ns: u64) void {
    assert(self.window_frames > 0);
    // A non-empty window always has ordered min/max bounds (paired with
    // the write-side assert in `foldSample`, CLAUDE rule 3).
    assert(self.window_min_ns <= self.window_max_ns);

    const frames_f: f64 = @floatFromInt(self.window_frames);
    const sum_ms: f64 = @as(f64, @floatFromInt(self.window_sum_ns)) / 1e6;
    const avg_ms: f64 = sum_ms / frames_f;
    const min_ms: f64 = @as(f64, @floatFromInt(self.window_min_ns)) / 1e6;
    const max_ms: f64 = @as(f64, @floatFromInt(self.window_max_ns)) / 1e6;

    // GPU frames per second seen this window — distinct from the
    // [fps] cadence: this counts only frames whose command buffer
    // completed and reported a timestamp.
    const elapsed_s: f64 = @as(f64, @floatFromInt(elapsed_ns)) / 1e9;
    const gpu_fps: f64 = frames_f / elapsed_s;

    const overruns = self.overruns_total.load(.monotonic);

    log.note(
        "[gpu] {d:>5.2} ms (min {d:>5.2}  max {d:>5.2})  {d:>5.1} frames/s  overruns={d}  frames_total={d}\n",
        .{ avg_ms, min_ms, max_ms, gpu_fps, overruns, self.total_frames },
    );
}

// =============================================================================
// Tests
// =============================================================================

test "initInPlace zeroes the ring and the window" {
    clock.init();
    var s: GpuStats = undefined;
    initInPlace(&s);
    try std.testing.expectEqual(@as(u64, 0), s.write_seq.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 0), s.read_seq.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 0), s.window_frames);
    try std.testing.expectEqual(@as(u64, 0), s.window_sum_ns);
    try std.testing.expectEqual(std.math.maxInt(u64), s.window_min_ns);
    try std.testing.expectEqual(@as(u64, 0), s.total_frames);
}

test "pushSampleNs then drain folds into the window" {
    clock.init();
    var s: GpuStats = undefined;
    initInPlace(&s);
    // Never flush during the test (avoids stderr noise + the reset).
    s.report_interval_ns = std.math.maxInt(u64);

    try std.testing.expect(pushSampleNs(&s, 1_000_000)); // 1.0 ms
    try std.testing.expect(pushSampleNs(&s, 3_000_000)); // 3.0 ms
    try std.testing.expect(pushSampleNs(&s, 2_000_000)); // 2.0 ms
    drainAndReport(&s);

    try std.testing.expectEqual(@as(u64, 3), s.total_frames);
    try std.testing.expectEqual(@as(u32, 3), s.window_frames);
    try std.testing.expectEqual(@as(u64, 6_000_000), s.window_sum_ns);
    try std.testing.expectEqual(@as(u64, 1_000_000), s.window_min_ns);
    try std.testing.expectEqual(@as(u64, 3_000_000), s.window_max_ns);
}

test "drain with no samples leaves the window empty" {
    clock.init();
    var s: GpuStats = undefined;
    initInPlace(&s);
    s.report_interval_ns = std.math.maxInt(u64);

    drainAndReport(&s);
    try std.testing.expectEqual(@as(u32, 0), s.window_frames);
    try std.testing.expectEqual(@as(u64, 0), s.total_frames);
}

test "producer drops and counts overruns when the consumer never drains" {
    clock.init();
    var s: GpuStats = undefined;
    initInPlace(&s);
    s.report_interval_ns = std.math.maxInt(u64);

    // Fill the ring exactly, then one more push must drop.
    var i: u32 = 0;
    while (i < CAPACITY) : (i += 1) {
        try std.testing.expect(pushSampleNs(&s, 1_000_000));
    }
    try std.testing.expect(!pushSampleNs(&s, 1_000_000));
    try std.testing.expectEqual(@as(u64, 1), s.overruns_total.load(.monotonic));
}

test "wrap: fill, drain, fill again across the modulo boundary" {
    clock.init();
    var s: GpuStats = undefined;
    initInPlace(&s);
    s.report_interval_ns = std.math.maxInt(u64);

    // Push a full ring, drain it, then push past the wrap point.
    var i: u32 = 0;
    while (i < CAPACITY) : (i += 1) _ = pushSampleNs(&s, 2_000_000);
    drainAndReport(&s);
    try std.testing.expectEqual(@as(u64, CAPACITY), s.total_frames);

    // Another half-ring after the wrap; all must be accepted.
    i = 0;
    while (i < CAPACITY / 2) : (i += 1) {
        try std.testing.expect(pushSampleNs(&s, 4_000_000));
    }
    drainAndReport(&s);
    try std.testing.expectEqual(@as(u64, CAPACITY + CAPACITY / 2), s.total_frames);
    try std.testing.expectEqual(@as(u64, 0), s.overruns_total.load(.monotonic));
}
