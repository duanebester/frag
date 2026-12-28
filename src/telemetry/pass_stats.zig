//! Per-pass GPU timing — windowed min / avg / max for each render-graph
//! pass, flushed once per second to stderr as a `[pass]` line. The
//! per-pass counterpart to `gpu_stats.zig` and the second instrument
//! from perf tier 1b.
//!
//! What this measures
//! ------------------
//! `gpu_stats.zig` answers "how long did the whole frame take on the
//! GPU?". This module answers the follow-up perf tier 1b poses:
//! *which pass* owns that time — turning "the GPU is 1.2 ms" into
//! "opaque 0.3 + peers 0.1 + fx 0.7 + hud 0.1". The samples come from
//! `gfx/gpu_counters.zig`, which sets stage-boundary timestamps on an
//! `MTLCounterSampleBuffer` and, once a command buffer completes,
//! resolves a per-pass duration in nanoseconds and pushes one
//! `(pass_id, ns)` sample per pass into this ring.
//!
//! Why split across two threads (and why a ring)
//! ---------------------------------------------
//! Identical reasoning to `gpu_stats.zig`: the counter resolve happens
//! in a `MTLCommandBuffer` completion handler on a **Metal-owned
//! thread**, so the cross-thread handoff is a lock-free SPSC ring
//! (`audio/event_ring.zig`'s pattern) carrying raw samples, and all
//! windowing / min / avg / max / reporting lives consumer-side on the
//! main thread (`frame_stats.zig`'s pattern). The only twist over
//! `gpu_stats.zig` is that each sample carries a `pass_id` alongside
//! the `ns`, so the consumer can fold it into the right per-pass
//! window.
//!
//! Pass identity
//! -------------
//! Pass ids are a small dense `u32` space (`PASS_OPAQUE` … `PASS_VIEWMODEL`)
//! owned here because this module owns the report. `gfx/frame.zig`
//! stamps each render-graph pass with one of these ids
//! (`rg.PassDesc.timing_id`); `gfx/gpu_counters.zig` echoes the id back
//! with every resolved sample. `PASS_NAMES` maps id → label for the
//! stderr line; unused high slots are null and never reported.
//!
//! Static allocation (CLAUDE rule 2)
//! ---------------------------------
//! The sample ring is a fixed-cap pair of inline arrays; the per-pass
//! window aggregates are `[MAX_TIMED_PASSES]` scalars. No heap traffic
//! after init; the producer path is a single bounded atomic push.

const std = @import("std");
const assert = std.debug.assert;
const log = @import("../core/log.zig");

const limits = @import("../limits.zig");
const clock = @import("../platform/clock.zig");

// =============================================================================
// Pass identity (this module owns the dense id space)
// =============================================================================

/// Stable timing ids for the v1 render graph. They double as indices
/// into the per-pass window arrays, so they must be `< MAX_TIMED_PASSES`
/// and dense from zero. `gfx/frame.zig` uses these when adding passes;
/// `gfx/gpu_counters.zig` echoes them back with each resolved sample.
pub const PASS_OPAQUE: u32 = 0;
pub const PASS_PEERS: u32 = 1;
pub const PASS_FX: u32 = 2;
pub const PASS_HUD: u32 = 3;
pub const PASS_VIEWMODEL: u32 = 4;

/// id → label for the `[pass]` line. Length is the timing-slot cap so
/// the array and the window arrays share one bound; entries past the
/// v1 passes are null and skipped by the reporter (CLAUDE rule 11: the
/// unused high slots are handled, not ignored). Module-private: only
/// `flushReport` reads it (CLAUDE rule 10).
const PASS_NAMES: [limits.MAX_TIMED_PASSES]?[:0]const u8 = blk: {
    var names: [limits.MAX_TIMED_PASSES]?[:0]const u8 = @splat(null);
    // The game draws every pass in the opaque pass's encoder, so its
    // time covers the whole scene and the ids below stay silent.
    names[PASS_OPAQUE] = "scene";
    names[PASS_PEERS] = "peers";
    names[PASS_FX] = "fx";
    names[PASS_HUD] = "hud";
    names[PASS_VIEWMODEL] = "viewmodel";
    break :blk names;
};

comptime {
    // The named ids must fit the dense window arrays. Asserted
    // positively per CLAUDE rule 11 so a future pass added past the
    // cap lights up at compile time rather than smashing the window
    // array at runtime.
    assert(PASS_OPAQUE < limits.MAX_TIMED_PASSES);
    assert(PASS_PEERS < limits.MAX_TIMED_PASSES);
    assert(PASS_FX < limits.MAX_TIMED_PASSES);
    assert(PASS_HUD < limits.MAX_TIMED_PASSES);
    assert(PASS_VIEWMODEL < limits.MAX_TIMED_PASSES);
}

// =============================================================================
// Ring sizing
// =============================================================================

/// 256 samples is the same window `gpu_stats.zig` uses. At v1's four
/// timed passes per frame the consumer drains ~4 samples each frame, so
/// the ring never holds more than a frame or two of slack; power-of-two
/// turns the wrap into an `& mask`. Module-private: no consumer outside
/// this file needs the ring depth (CLAUDE rule 10).
const CAPACITY: u32 = 256;

comptime {
    assert(CAPACITY > 0);
    assert((CAPACITY & (CAPACITY - 1)) == 0); // power-of-two
}

const CAPACITY_MASK: u32 = CAPACITY - 1;

/// Flush cadence — one `[pass]` line per second, in step with the
/// `[fps]` and `[gpu]` lines so all three sit side-by-side on stderr.
/// Module-private: the cadence is not a caller-tuned surface (CLAUDE
/// rule 10).
const DEFAULT_REPORT_INTERVAL_NS: u64 = 1_000_000_000;

// =============================================================================
// State
// =============================================================================

/// One per-pass windowed accumulator. Consumer-side only — never
/// touched off-thread.
const PassWindow = struct {
    /// Samples folded since the last flush. Zero when the pass did not
    /// run this window (e.g. `fx`/`peers` skipped); the reporter prints
    /// a placeholder rather than dividing by zero.
    frames: u32,
    min_ns: u64,
    max_ns: u64,
    sum_ns: u64,
    /// Samples folded since process start — confirms a pass is being
    /// timed at all even if it never ran during a given window.
    total: u64,
};

pub const PassStats = struct {
    // -------------------------------------------------------------------------
    // Cross-thread SPSC ring (producer = Metal completion thread).
    // -------------------------------------------------------------------------
    //
    // Two parallel arrays share one (write_seq, read_seq) pair: a
    // sample is the tuple `(sample_pass_id[i], sample_ns[i])`. Splitting
    // the indices would let id and ns drift out of phase (CLAUDE rule
    // 10: don't duplicate state).

    /// Pass id for sample `seq & MASK`. Always `< MAX_TIMED_PASSES`
    /// (asserted by the producer).
    sample_pass_id: [CAPACITY]u32 align(64),
    /// Duration in nanoseconds for the same slot.
    sample_ns: [CAPACITY]u64,

    /// Producer counter. Bumped `.release` after staging a sample so the
    /// consumer's `.acquire` load sees both array writes first. Own
    /// cache line to avoid false sharing with the consumer counter.
    write_seq: std.atomic.Value(u64) align(64),
    /// Consumer counter, advanced `.release` after a drain. Own line.
    read_seq: std.atomic.Value(u64) align(64),

    /// Samples the producer dropped because the consumer fell more than
    /// `CAPACITY` behind. Single-writer (producer). Should stay 0.
    overruns_total: std.atomic.Value(u64),

    // -------------------------------------------------------------------------
    // Consumer-side state (main thread only).
    // -------------------------------------------------------------------------

    /// Per-pass window + lifetime accumulators, indexed by pass id.
    windows: [limits.MAX_TIMED_PASSES]PassWindow,

    /// Wall-clock anchor + cadence for the periodic flush.
    last_report_ns: u64,
    report_interval_ns: u64,
};

/// Initialise in place per CLAUDE rule 13. Must run after `clock.init()`
/// because the first report window is anchored on the clock.
///
/// `noinline` per CLAUDE rule 14 — the two sample arrays are ~3 KiB and
/// a `self.* = .{ ... }` literal would balloon the caller's stack frame.
pub noinline fn initInPlace(self: *PassStats) void {
    self.write_seq = .init(0);
    self.read_seq = .init(0);
    self.overruns_total = .init(0);
    assert(self.write_seq.load(.monotonic) == 0);
    assert(self.read_seq.load(.monotonic) == 0);

    // Zero both rings (CLAUDE rule 21: no buffer bleeds — a torn read,
    // impossible under SPSC, returns 0/0 rather than garbage).
    self.sample_pass_id = @splat(0);
    self.sample_ns = @splat(0);

    var p: u32 = 0;
    while (p < limits.MAX_TIMED_PASSES) : (p += 1) {
        resetWindowOne(&self.windows[p]);
        self.windows[p].total = 0;
    }

    const now_ns = clock.nowNanoseconds();
    self.last_report_ns = now_ns;
    self.report_interval_ns = DEFAULT_REPORT_INTERVAL_NS;
}

inline fn resetWindowOne(w: *PassWindow) void {
    w.frames = 0;
    w.min_ns = std.math.maxInt(u64);
    w.max_ns = 0;
    w.sum_ns = 0;
}

// =============================================================================
// Producer side (Metal completion thread)
// =============================================================================

/// Push one resolved per-pass duration. Single producer only — the
/// counter completion handler in `gfx/gpu_counters.zig` is the sole
/// caller. Returns `true` if stored, `false` if the ring was full and
/// the sample was dropped (with `overruns_total` bumped). Mirrors
/// `gpu_stats.pushSampleNs` / `audio/event_ring.zig`'s `push`.
pub fn pushSampleNs(self: *PassStats, pass_id: u32, ns: u64) bool {
    assert(pass_id < limits.MAX_TIMED_PASSES);

    const w = self.write_seq.load(.monotonic);
    const r = self.read_seq.load(.acquire);
    assert(w >= r); // Monotonic counters; consumer never overtakes producer.

    if (w - r >= CAPACITY) {
        _ = self.overruns_total.fetchAdd(1, .monotonic);
        return false;
    }

    const slot: u32 = @intCast(w & CAPACITY_MASK);
    self.sample_pass_id[slot] = pass_id;
    self.sample_ns[slot] = ns;
    // `.release` publishes both array writes before the counter bump.
    self.write_seq.store(w + 1, .release);
    return true;
}

// =============================================================================
// Consumer side (main thread)
// =============================================================================

/// Drain every published sample, fold each into its pass window, and
/// flush a `[pass]` line once the report interval has elapsed. Single
/// consumer only — call once per frame from the main thread
/// (`engine.runOneFrame`).
///
/// The drain loop is bounded by `CAPACITY` (CLAUDE rule 4): under SPSC
/// invariants `write_seq - read_seq <= CAPACITY`, asserted positively
/// so a producer-side bug trips here. CLAUDE rule 11: the loop
/// terminates on the positive invariant `r == w` ("caught up").
pub fn drainAndReport(self: *PassStats) void {
    const w = self.write_seq.load(.acquire);
    var r = self.read_seq.load(.monotonic);
    assert(w >= r);

    var drained: u32 = 0;
    while (r < w) : (r += 1) {
        assert(drained < CAPACITY);
        const slot: u32 = @intCast(r & CAPACITY_MASK);
        foldSample(self, self.sample_pass_id[slot], self.sample_ns[slot]);
        drained += 1;
    }
    self.read_seq.store(r, .release);

    const now_ns = clock.nowNanoseconds();
    assert(now_ns >= self.last_report_ns);
    const elapsed_ns: u64 = now_ns - self.last_report_ns;
    if (elapsed_ns >= self.report_interval_ns) {
        // Only flush if at least one pass collected a sample this window
        // (otherwise the line is all placeholders and tells us nothing).
        if (anyPassRan(self)) {
            flushReport(self);
            resetAllWindows(self);
        }
        self.last_report_ns = now_ns;
    }
}

/// Fold one drained sample into its pass window + lifetime total. Pure
/// scalar update extracted from the drain loop (CLAUDE rule 5 / 20).
inline fn foldSample(self: *PassStats, pass_id: u32, ns: u64) void {
    assert(pass_id < limits.MAX_TIMED_PASSES);
    const win = &self.windows[pass_id];
    win.total += 1;
    win.frames += 1;
    // The per-window count is a subset of the lifetime total (it resets
    // each report window while `total` is cumulative), so it can never
    // run ahead (CLAUDE rule 3/11).
    assert(win.frames <= win.total);
    win.sum_ns += ns;
    if (ns < win.min_ns) win.min_ns = ns;
    if (ns > win.max_ns) win.max_ns = ns;
}

inline fn anyPassRan(self: *const PassStats) bool {
    var p: u32 = 0;
    while (p < limits.MAX_TIMED_PASSES) : (p += 1) {
        // Scan-time invariant: each window's count stays within its
        // lifetime total (CLAUDE rule 3/11).
        assert(self.windows[p].frames <= self.windows[p].total);
        if (self.windows[p].frames > 0) return true;
    }
    return false;
}

inline fn resetAllWindows(self: *PassStats) void {
    var p: u32 = 0;
    while (p < limits.MAX_TIMED_PASSES) : (p += 1) {
        resetWindowOne(&self.windows[p]);
        // Post-reset read-back (CLAUDE rule 3): the window count is
        // cleared, paired with the next window's first fold.
        assert(self.windows[p].frames == 0);
    }
}

fn flushReport(self: *const PassStats) void {
    if (!log.enabled) return;
    // Build the whole line into one fixed buffer, then emit it with a
    // single `log.note` (CLAUDE rule 4: bounded, one syscall, no
    // allocation). We accumulate via `std.fmt.bufPrint` over a running
    // slice rather than the writer interface so the formatting path
    // stays on the stable `fmt` API. The buffer is sized for the
    // worst case: `MAX_TIMED_PASSES` columns of `" name 12.34"` plus
    // the prefix/suffix, comfortably under 256 B at the v1 cap.
    // Precondition: the caller only flushes a window that collected at
    // least one sample, so the line carries real numbers (CLAUDE
    // rule 3 — pairs the `anyPassRan` gate in `drainAndReport`).
    assert(anyPassRan(self));

    var buf: [256]u8 = undefined;
    var len: usize = 0;

    len += appendStr(&buf, len, "[pass]");

    var p: u32 = 0;
    while (p < limits.MAX_TIMED_PASSES) : (p += 1) {
        const name = PASS_NAMES[p] orelse continue;
        const win = self.windows[p];
        if (win.frames > 0) {
            const avg_ms: f64 =
                (@as(f64, @floatFromInt(win.sum_ns)) / @as(f64, @floatFromInt(win.frames))) / 1e6;
            len += appendFmt(&buf, len, " {s} {d:>5.2}", .{ name, avg_ms });
        } else {
            // Pass is registered but did not run this window (e.g. `fx`
            // when the player isn't shooting). Same `" {s} <5-wide>"`
            // shape as the numeric branch so the columns stay aligned
            // frame-to-frame; the placeholder is a right-justified dash.
            len += appendFmt(&buf, len, " {s} {s:>5}", .{ name, "-" });
        }
    }
    len += appendStr(&buf, len, " ms (avg)\n");

    // Every append returns 0 rather than overrun, so the running length
    // never escapes the buffer bound (CLAUDE rule 3, pairs the writes).
    assert(len <= buf.len);
    log.note("{s}", .{buf[0..len]});
}

/// Append `s` to `buf` at `off`, returning the number of bytes written
/// (0 if it would overflow). Best-effort: a diagnostic line that can't
/// fit is truncated, never a crash (CLAUDE rule 17 — a width overflow
/// on a stderr line is non-fatal, recover and continue).
fn appendStr(buf: []u8, off: usize, s: []const u8) usize {
    assert(off <= buf.len);
    if (off + s.len > buf.len) return 0;
    @memcpy(buf[off..][0..s.len], s);
    return s.len;
}

/// `std.fmt.bufPrint` wrapper with the same best-effort contract as
/// `appendStr`: returns bytes written, or 0 on overflow.
fn appendFmt(buf: []u8, off: usize, comptime fmt: []const u8, args: anytype) usize {
    assert(off <= buf.len);
    const written = std.fmt.bufPrint(buf[off..], fmt, args) catch return 0;
    return written.len;
}

// =============================================================================
// Tests
// =============================================================================

test "initInPlace zeroes every pass window" {
    clock.init();
    var s: PassStats = undefined;
    initInPlace(&s);
    try std.testing.expectEqual(@as(u64, 0), s.write_seq.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 0), s.read_seq.load(.monotonic));
    var p: u32 = 0;
    while (p < limits.MAX_TIMED_PASSES) : (p += 1) {
        try std.testing.expectEqual(@as(u32, 0), s.windows[p].frames);
        try std.testing.expectEqual(@as(u64, 0), s.windows[p].sum_ns);
        try std.testing.expectEqual(@as(u64, 0), s.windows[p].total);
        try std.testing.expectEqual(std.math.maxInt(u64), s.windows[p].min_ns);
    }
}

test "names table maps the four v1 passes and leaves the rest null" {
    try std.testing.expectEqualStrings("scene", PASS_NAMES[PASS_OPAQUE].?);
    try std.testing.expectEqualStrings("peers", PASS_NAMES[PASS_PEERS].?);
    try std.testing.expectEqualStrings("fx", PASS_NAMES[PASS_FX].?);
    try std.testing.expectEqualStrings("hud", PASS_NAMES[PASS_HUD].?);
    // Slot past the v1 passes is unregistered.
    try std.testing.expect(PASS_NAMES[limits.MAX_TIMED_PASSES - 1] == null);
}

test "pushSampleNs then drain folds into the right per-pass window" {
    clock.init();
    var s: PassStats = undefined;
    initInPlace(&s);
    s.report_interval_ns = std.math.maxInt(u64); // never flush in the test

    // Two opaque samples, one fx sample.
    try std.testing.expect(pushSampleNs(&s, PASS_OPAQUE, 1_000_000)); // 1.0 ms
    try std.testing.expect(pushSampleNs(&s, PASS_OPAQUE, 3_000_000)); // 3.0 ms
    try std.testing.expect(pushSampleNs(&s, PASS_FX, 800_000)); // 0.8 ms
    drainAndReport(&s);

    try std.testing.expectEqual(@as(u32, 2), s.windows[PASS_OPAQUE].frames);
    try std.testing.expectEqual(@as(u64, 4_000_000), s.windows[PASS_OPAQUE].sum_ns);
    try std.testing.expectEqual(@as(u64, 1_000_000), s.windows[PASS_OPAQUE].min_ns);
    try std.testing.expectEqual(@as(u64, 3_000_000), s.windows[PASS_OPAQUE].max_ns);

    try std.testing.expectEqual(@as(u32, 1), s.windows[PASS_FX].frames);
    try std.testing.expectEqual(@as(u64, 800_000), s.windows[PASS_FX].sum_ns);

    // Passes that never received a sample stay empty.
    try std.testing.expectEqual(@as(u32, 0), s.windows[PASS_HUD].frames);
}

test "drain with no samples leaves every window empty" {
    clock.init();
    var s: PassStats = undefined;
    initInPlace(&s);
    s.report_interval_ns = std.math.maxInt(u64);

    drainAndReport(&s);
    var p: u32 = 0;
    while (p < limits.MAX_TIMED_PASSES) : (p += 1) {
        try std.testing.expectEqual(@as(u32, 0), s.windows[p].frames);
        try std.testing.expectEqual(@as(u64, 0), s.windows[p].total);
    }
}

test "producer drops and counts overruns when the consumer never drains" {
    clock.init();
    var s: PassStats = undefined;
    initInPlace(&s);
    s.report_interval_ns = std.math.maxInt(u64);

    var i: u32 = 0;
    while (i < CAPACITY) : (i += 1) {
        try std.testing.expect(pushSampleNs(&s, PASS_OPAQUE, 1_000_000));
    }
    try std.testing.expect(!pushSampleNs(&s, PASS_OPAQUE, 1_000_000));
    try std.testing.expectEqual(@as(u64, 1), s.overruns_total.load(.monotonic));
}

test "wrap: fill, drain, fill again across the modulo boundary" {
    clock.init();
    var s: PassStats = undefined;
    initInPlace(&s);
    s.report_interval_ns = std.math.maxInt(u64);

    var i: u32 = 0;
    while (i < CAPACITY) : (i += 1) _ = pushSampleNs(&s, PASS_PEERS, 2_000_000);
    drainAndReport(&s);
    try std.testing.expectEqual(@as(u64, CAPACITY), s.windows[PASS_PEERS].total);

    i = 0;
    while (i < CAPACITY / 2) : (i += 1) {
        try std.testing.expect(pushSampleNs(&s, PASS_PEERS, 4_000_000));
    }
    drainAndReport(&s);
    try std.testing.expectEqual(@as(u64, CAPACITY + CAPACITY / 2), s.windows[PASS_PEERS].total);
    try std.testing.expectEqual(@as(u64, 0), s.overruns_total.load(.monotonic));
}
