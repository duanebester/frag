//! Click-to-photon latency — the perf tier 2 instrument.
//!
//! What this measures
//! ------------------
//! The number a player actually feels: the wall-clock time from an
//! input event (a fire press or a look motion) entering the engine to
//! the *photon* — the frame that first reflects that input lighting up
//! the panel. AAA studios ship against this metric; frag only ever
//! *estimated* it (PLAN §6: "< 30–50 ms"). This closes the blind spot
//! by correlating two real timestamps that share the mach clock:
//!
//!   * **input side** — `NSEvent.timestamp` (seconds since boot, mach
//!     timebase) stamped into each event as it enters the input ring
//!     (`platform/input.zig`). The engine threads the *oldest* fresh
//!     fire/look timestamp drained in a frame down to the present.
//!   * **photon side** — `MTLDrawable.presentedTime` (CFTimeInterval,
//!     same mach timebase) read inside an `addPresentedHandler:` block
//!     (`gfx/present_timer.zig`) after the drawable actually scans out.
//!
//! Both are seconds in the mach timebase; multiplying by 1e9 recovers
//! the same nanosecond scale `platform/clock.zig` produces (the
//! timebase ratio is already folded into the seconds value, so no
//! ratio correction is needed — see that module's header). The metric
//! is `presented_ns − input_ns` for the frame that first carried the
//! input.
//!
//! Why one cross-thread ring and a main-thread FIFO (not two rings)
//! ---------------------------------------------------------------
//! The present handler runs on a **Metal-owned thread** (the drawable's
//! `presentedTime` is only valid once it has scanned out), so the photon
//! timestamp has to cross a thread boundary — exactly the
//! producer/consumer split `gpu_stats.zig` solves with a lock-free SPSC
//! ring. We reuse that pattern verbatim for `presented_ns`.
//!
//! The *correlation*, though, stays entirely on the main thread. Rather
//! than ship the input timestamp *out* to the handler (a second
//! cross-thread ring) and compute the delta off-thread, the main thread
//! keeps a plain FIFO of pending input timestamps — one per presented
//! frame — and pairs each drained photon sample with the oldest pending
//! input at drain time. Presents for a single `CAMetalLayer` complete in
//! submission order, so FIFO pairing is exact. This keeps all the
//! arithmetic, windowing, and reporting single-threaded (trivially
//! race-free and unit-testable) and leaves only one atomic push on the
//! off-thread path. CLAUDE rule 8: the handler batches one sample onto
//! the ring; everything else is consumer-side.
//!
//! The 1:1 invariant
//! -----------------
//! Correctness hinges on **exactly one** pending-input enqueue per
//! presented frame. `gfx/present_timer.attach` enforces it: it enqueues
//! the pending input *and* registers the present handler together, only
//! on the present path (a dropped `nextDrawable` does neither). A frame
//! that carried no fresh fire/look input enqueues a `0` sentinel so the
//! counts stay aligned; the drain consumes it and skips folding a
//! sample (`total_no_input`). A pairing fault (photon sample with no
//! pending input) can only mean that invariant broke — it is counted
//! (`pairing_faults`) and should stay 0.
//!
//! Median / p99 / worst (not min/avg/max alone)
//! --------------------------------------------
//! perf tier 2 reports median, p99, and **worst-case** over 30 s.
//! The once-a-second `[latency]` line mirrors the other telemetry
//! (windowed min/avg/max, like `[gpu]`/`[fps]`), but the shutdown
//! summary additionally sorts a window of recent samples for median/p99
//! and reports the running worst (tracked separately so it survives the
//! window wrapping). `bench/util.zig`'s `medianAndP99` is the same
//! reducer, but it lives a layer above telemetry (CLAUDE layer DAG), so
//! the percentile math is reimplemented here rather than imported.
//!
//! Warm-up exclusion (why the live gate stops flapping)
//! ----------------------------------------------------
//! The first second of a live run is not steady state: window creation,
//! the cold drawable, and first-draw PSO compilation each stretch a
//! frame far past budget (the only over-budget
//! frames in a 2,861-frame run were both boot frames). Those frames
//! produce correlated latency samples too, and a single 40 ms boot
//! present is enough to redline the worst-case gate even though every
//! steady-state frame passed. Whether the run happened to catch one is
//! luck, so the live `[latency]` witness flapped PASS/FAIL across
//! otherwise-identical sessions.
//!
//! So a `warmup_ns` window (default 1 s) excludes early samples from
//! *everything* gate-relevant: the running worst, the percentile
//! window, the per-second live window, and `total_samples`. They are
//! counted in `warmup_samples` instead — auditable in the summary, never
//! silently dropped. The window is anchored on the **first correlated
//! sample**, not on process start: a sporadic session whose input only
//! begins after the player alt-tabs in still measures a warm pipeline
//! against the steady-state budget, rather than charging that session's
//! cold first present to the gate. (Photon timestamps are monotonic for
//! a single `CAMetalLayer` — presents scan out in submission order — so
//! "within `warmup_ns` of the first sample" is a clean forward window.)
//!
//! Static allocation (CLAUDE rule 2)
//! ---------------------------------
//! Every buffer is a fixed-cap array inline in the struct: the
//! cross-thread `presented_ns` ring, the `pending_input_ns` FIFO, and
//! the `recent_ns` percentile window. No heap traffic after init; the
//! off-thread path is a single bounded atomic push.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;

const clock = @import("../platform/clock.zig");

/// Print a `[latency]` report / summary line — but only outside the test
/// binary.
///
/// The per-interval report and the shutdown summary are a *runtime*
/// artifact of a live engine run. The unit tests below assert on the
/// returned verdict (`flushSummary` -> `bool`) and on the folded counters,
/// never on the printed text, and several deliberately drive the over-
/// budget `[FAIL]` branch. Letting those prints reach stderr during
/// `zig build test` is pure noise — worse, the alarming `[FAIL]` lines,
/// combined with how the test runner frames child output over
/// `--listen=-`, make a fully green suite *look* broken (spurious
/// `failed command:` lines). Gating behind `!is_test` keeps a real run's
/// stderr byte-for-byte unchanged while the test suite stays quiet. This
/// is control-plane reporting (CLAUDE rule 8) — safe to compile out of the
/// test binary.
fn reportPrint(comptime fmt: []const u8, args: anytype) void {
    if (builtin.is_test) return;
    std.debug.print(fmt, args);
}

/// Cross-thread photon ring + main-thread pending FIFO capacity. 256
/// samples is far more than the handful in flight at once (presents lag
/// the CPU by a frame or two and the main thread drains every frame),
/// a power-of-two turns the wrap into an `& mask` (mirrors
/// `gpu_stats.zig`). Module-private: no consumer outside this file needs
/// the ring depth (CLAUDE rule 10).
const CAPACITY: u32 = 256;

comptime {
    assert(CAPACITY > 0);
    assert((CAPACITY & (CAPACITY - 1)) == 0); // power-of-two
}

const CAPACITY_MASK: u32 = CAPACITY - 1;

/// Recent-sample window the shutdown summary sorts for median / p99.
/// 4096 covers ~34 s at 120 Hz of mostly-every-frame look input, so a
/// 30 s run's percentiles are computed over the whole run in practice
/// (the running worst is tracked separately and never lost to a wrap).
pub const SUMMARY_CAPACITY: u32 = 4096;

comptime {
    assert(SUMMARY_CAPACITY > 0);
    assert((SUMMARY_CAPACITY & (SUMMARY_CAPACITY - 1)) == 0); // power-of-two
}

const SUMMARY_MASK: u32 = SUMMARY_CAPACITY - 1;

/// Default flush cadence — log a `[latency]` line every second, in step
/// with `frame_stats.zig`'s `[fps]` line and `gpu_stats.zig`'s `[gpu]`
/// line so a dev scanning stderr sees them together. Module-private:
/// the cadence is not a caller-tuned surface (CLAUDE rule 10).
const DEFAULT_REPORT_INTERVAL_NS: u64 = 1_000_000_000;

/// Click-to-photon gate, in refresh intervals. The pipeline is two
/// frames (the one in flight plus the vsync it presents at), input
/// lands anywhere inside a third, and half a frame covers present
/// jitter. Counting frames instead of a fixed 50 ms keeps the gate
/// honest at both ends: at 120 Hz it is 29.2 ms, tight enough to fail
/// a build that adds a queued frame (a 3-drawable run measured worst
/// 32 ms and passed the old 50 ms gate), and at 60 Hz it is 58.3 ms,
/// because two frames there already cost 33 ms and no engine can
/// beat the panel.
const GATE_FRAMES: f64 = 3.5;

comptime {
    // Stricter than the old flat 50 ms at 120 Hz, looser only below
    // 70 Hz, where 50 ms is under the panel's own floor.
    assert(GATE_FRAMES * 1.0e9 / 120.0 < 50.0e6);
    assert(GATE_FRAMES * 1.0e9 / 60.0 > 50.0e6);
}

/// Convert a display refresh rate (Hz) into the click-to-photon gate in
/// nanoseconds. Mirrors `hitch_counter.budgetNanosecondsFromHz`; the
/// engine passes `renderer.display_refresh_hz`, the bench its model rate.
pub fn gateNanosecondsFromHz(refresh_hz: f64) u64 {
    assert(refresh_hz > 0.0);
    assert(refresh_hz < 1000.0); // No panel refreshes faster than 1 kHz.
    const gate_ns: f64 = GATE_FRAMES * 1.0e9 / refresh_hz;
    assert(gate_ns > 0.0);
    return @intFromFloat(gate_ns);
}

/// Default warm-up window. Correlated samples observed within this span
/// of the *first* correlated sample are excluded from the gate (see the
/// file header's "Warm-up exclusion"). One second covers the live run's
/// boot artifacts — window creation, the cold drawable, first-draw PSO
/// compilation. Set to 0 to disable the window
/// (tests do this so they can feed synthetic timestamps without a real
/// clock anchor). Module-private: only this file's init and tests read
/// it (CLAUDE rule 10).
const DEFAULT_WARMUP_NS: u64 = 1_000_000_000;

comptime {
    // Blatantly-true unit assertion (CLAUDE rule 3): 1 s in ns.
    assert(DEFAULT_WARMUP_NS == 1_000 * 1_000_000);
}

pub const LatencyStats = struct {
    // -------------------------------------------------------------------------
    // Cross-thread SPSC ring (producer = Metal present-handler thread).
    // -------------------------------------------------------------------------

    /// Photon timestamps in nanoseconds (mach scale), indexed by
    /// `seq & MASK`. Written by the producer (present handler), read by
    /// the consumer (main thread `drainAndReport`). Cache-aligned so the
    /// producer's slot write doesn't drag the counters into its L1.
    presented_ns: [CAPACITY]u64 align(64),

    /// Producer counter, bumped `.release` after staging a sample so the
    /// consumer's `.acquire` load sees the slot write first. Own cache
    /// line to avoid false sharing with the consumer's counter.
    write_seq: std.atomic.Value(u64) align(64),

    /// Consumer counter, advanced `.release` after a drain so the
    /// producer's next push sees the slot freed. Own cache line.
    read_seq: std.atomic.Value(u64) align(64),

    /// Photon samples the producer dropped because the consumer fell
    /// more than `CAPACITY` behind. Single-writer (producer). Should
    /// stay 0 — the main thread drains every frame.
    overruns_total: std.atomic.Value(u64),

    // -------------------------------------------------------------------------
    // Main-thread-only pending-input FIFO (one entry per presented frame).
    // -------------------------------------------------------------------------

    /// Oldest fresh fire/look input timestamp (ns, mach scale) for each
    /// presented frame, in present order. `0` is the sentinel for a
    /// frame that carried no fresh input. Paired FIFO with `presented_ns`
    /// at drain time. Plain (non-atomic) — only the main thread touches
    /// it (enqueue in `pushPendingInputNs`, dequeue in `drainAndReport`).
    pending_input_ns: [CAPACITY]u64,

    /// Monotonic enqueue / dequeue counters (u64, never wrap in any sane
    /// run); `pending_write - pending_read` is the live count.
    pending_write: u64,
    pending_read: u64,

    /// Pending entries dropped because the FIFO was full (consumer fell
    /// `CAPACITY` frames behind — impossible while the main thread drains
    /// each frame). Diagnostic; should stay 0.
    pending_overruns: u64,

    // -------------------------------------------------------------------------
    // Consumer-side state (main thread only — never touched off-thread).
    // -------------------------------------------------------------------------

    /// Recent latency samples for the median / p99 summary, indexed
    /// `recent_write & SUMMARY_MASK`. `recent_len` saturates at
    /// `SUMMARY_CAPACITY`; order within the buffer is irrelevant (the
    /// summary sorts it in place).
    recent_ns: [SUMMARY_CAPACITY]u64,
    recent_write: u64,
    recent_len: u32,

    /// Whole-run aggregates (never lost to a window wrap).
    total_samples: u64,
    /// Presented frames that carried no fresh input (sentinel paired).
    total_no_input: u64,
    /// Photon samples with no pending input to pair — a broken 1:1
    /// invariant. Should stay 0.
    pairing_faults: u64,
    /// Worst-case latency seen across the whole run — the headline gate.
    /// Warm-up samples never reach it (see `warmup_ns`), so it reflects
    /// steady state.
    worst_ns: u64,

    // -------------------------------------------------------------------------
    // Warm-up window (main thread only). Excludes boot-artifact samples
    // from every gate-relevant aggregate; see the file header.
    // -------------------------------------------------------------------------

    /// Length of the warm-up window. A correlated sample is excluded
    /// while its photon sits within `warmup_ns` of the first correlated
    /// sample's photon. `0` disables the window (tests).
    warmup_ns: u64,
    /// Photon timestamp (ns, mach scale) of the first correlated sample
    /// — the window anchor. `0` until the first sample lands; a real
    /// correlated sample always has a non-zero photon (it must exceed a
    /// non-zero input timestamp), so `0` is an unambiguous "unset".
    warmup_anchor_ns: u64,
    /// Correlated samples excluded as warm-up. Surfaced in the summary
    /// so the exclusion is auditable rather than silent.
    warmup_samples: u64,

    // -------------------------------------------------------------------------
    // Report cadence + live window (once-per-second `[latency]` line).
    // -------------------------------------------------------------------------

    last_report_ns: u64,
    report_interval_ns: u64,

    window_samples: u32,
    window_min_ns: u64,
    window_max_ns: u64,
    window_sum_ns: u64,
};

/// Initialise in place per CLAUDE rule 13. Must be called after
/// `clock.init()` because we anchor the first window on the clock.
///
/// `noinline` per CLAUDE rule 14 — the inline arrays total ~36 KiB and a
/// `self.* = .{ ... }` literal would balloon the caller's stack frame.
/// Field-by-field init keeps every write addressed through the
/// out-pointer.
pub noinline fn initInPlace(self: *LatencyStats) void {
    // Cross-thread ring counters first; assert the resulting state so a
    // future regression in `std.atomic.Value.init` lights up here.
    self.write_seq = .init(0);
    self.read_seq = .init(0);
    self.overruns_total = .init(0);
    assert(self.write_seq.load(.monotonic) == 0);
    assert(self.read_seq.load(.monotonic) == 0);

    // Zero the photon ring (CLAUDE rule 21: no buffer bleeds — a torn
    // read, impossible under SPSC, returns 0 ns rather than garbage).
    self.presented_ns = @splat(0);

    self.pending_input_ns = @splat(0);
    self.pending_write = 0;
    self.pending_read = 0;
    self.pending_overruns = 0;

    self.recent_ns = @splat(0);
    self.recent_write = 0;
    self.recent_len = 0;

    self.total_samples = 0;
    self.total_no_input = 0;
    self.pairing_faults = 0;
    self.worst_ns = 0;

    self.warmup_ns = DEFAULT_WARMUP_NS;
    self.warmup_anchor_ns = 0;
    self.warmup_samples = 0;

    const now_ns = clock.nowNanoseconds();
    self.last_report_ns = now_ns;
    self.report_interval_ns = DEFAULT_REPORT_INTERVAL_NS;

    resetWindow(self);
}

inline fn resetWindow(self: *LatencyStats) void {
    self.window_samples = 0;
    self.window_min_ns = std.math.maxInt(u64);
    self.window_max_ns = 0;
    self.window_sum_ns = 0;
}

// =============================================================================
// Producer side (Metal present-handler thread)
// =============================================================================

/// Push one photon timestamp (ns, mach scale). Single producer only —
/// the `gfx/present_timer.zig` present handler is the sole caller;
/// calling from two threads is undefined behaviour.
///
/// Returns `true` if stored, `false` if the ring was full and the sample
/// was dropped (with `overruns_total` bumped). Callers ignore the
/// return; the counter is the canonical "consumer fell behind" signal.
/// Mirrors `gpu_stats.pushSampleNs`.
pub fn pushPresentedNs(self: *LatencyStats, ns: u64) bool {
    const w = self.write_seq.load(.monotonic);
    const r = self.read_seq.load(.acquire);
    assert(w >= r); // Monotonic counters; consumer never overtakes producer.

    if (w - r >= CAPACITY) {
        _ = self.overruns_total.fetchAdd(1, .monotonic);
        return false;
    }

    self.presented_ns[@intCast(w & CAPACITY_MASK)] = ns;
    // Post-store read-back (CLAUDE rule 3): the slot holds exactly what
    // we wrote, paired with the consumer's read in `foldPair`, before
    // the `.release` publishes it.
    assert(self.presented_ns[@intCast(w & CAPACITY_MASK)] == ns);
    // `.release` publishes the slot write before the counter bump.
    self.write_seq.store(w + 1, .release);
    return true;
}

// =============================================================================
// Producer side (main thread — the pending-input FIFO)
// =============================================================================

/// Enqueue the oldest fresh fire/look input timestamp (ns, mach scale)
/// for the frame about to be presented. Pass `0` when the frame carried
/// no fresh input — the sentinel keeps the FIFO aligned 1:1 with the
/// photon ring (see the file header's "1:1 invariant"). Main thread
/// only; call exactly once per presented frame, from
/// `gfx/present_timer.attach`.
pub fn pushPendingInputNs(self: *LatencyStats, input_ns: u64) void {
    const count = self.pending_write - self.pending_read;
    assert(count <= CAPACITY);

    if (count < CAPACITY) {
        self.pending_input_ns[@intCast(self.pending_write & CAPACITY_MASK)] = input_ns;
        self.pending_write += 1;
    } else {
        // FIFO full: the consumer fell `CAPACITY` frames behind, which
        // cannot happen while the main thread drains every frame. Drop
        // and count rather than corrupt the pairing.
        self.pending_overruns += 1;
    }
}

inline fn popPendingInputNs(self: *LatencyStats) ?u64 {
    // The FIFO is bounded by CAPACITY — `pushPendingInputNs` drops
    // rather than overflow — so the in-flight count never exceeds it,
    // and the read cursor never overtakes the write cursor.
    assert(self.pending_write >= self.pending_read);
    assert(self.pending_write - self.pending_read <= CAPACITY);
    if (self.pending_read < self.pending_write) {
        const v = self.pending_input_ns[@intCast(self.pending_read & CAPACITY_MASK)];
        self.pending_read += 1;
        return v;
    }
    return null;
}

/// Drop every queued-but-unpaired photon and pending-input entry, then
/// re-arm the warm-up window. Call from the main thread after a present
/// discontinuity that drops drawables in bulk — specifically the native-
/// fullscreen Space-switch animation (perf lever 3). During that
/// ~0.5 s the engine keeps submitting frames (one
/// `pushPendingInputNs` each, via `present_timer.attach`), but the
/// drawables never scan out, so their photons report `presentedTime ==
/// 0` and `onPresented` drops them. The pending-input entries for those
/// frames are left behind, permanently skewing the 1:1 FIFO so every
/// later photon pairs with an input from ~`skew` frames ago — the
/// constant ~460 ms (≈ 55 frames × T) the first fullscreen runs showed,
/// with `pairing_faults == 0` because pending always leads. Realigning
/// the two streams here removes the skew; the photons themselves were
/// never late (pacing stayed a locked 120 fps).
///
/// SPSC-safe: `read_seq` is the consumer's to advance, so moving it up
/// to the current `write_seq` discards photons without racing the
/// producer; the pending FIFO is main-thread-only. The few in-flight
/// drawables (≤ `MAX_DRAWABLES`) submitted before the reset will pair
/// against post-reset pending entries for one frame each — the re-armed
/// warm-up window swallows them, so the gate only ever sees clean
/// post-transition steady state.
pub fn resyncPairing(self: *LatencyStats) void {
    // 1. Discard published-but-undrained photons without folding. New
    // photons pushed after this load drain normally next frame.
    const w = self.write_seq.load(.acquire);
    self.read_seq.store(w, .release);

    // 2. Discard every queued pending input (main-thread-only state).
    self.pending_read = self.pending_write;
    assert(self.pending_read == self.pending_write);

    // 3. Re-arm the warm-up window so the settling frames right after
    // the discontinuity never reach the gate, and roll the live report
    // window forward so it can't flush a half-skewed sample.
    self.warmup_anchor_ns = 0;
    self.last_report_ns = clock.nowNanoseconds();
    resetWindow(self);
}

// =============================================================================
// Consumer side (main thread)
// =============================================================================

/// Drain every photon sample the producer has published, pair each with
/// the oldest pending input timestamp, fold the resulting latency into
/// the window + summary, and flush a `[latency]` line once the report
/// interval has elapsed. Single consumer only — call once per frame from
/// the main thread (`engine.runOneFrame`).
///
/// The drain loop is bounded by `CAPACITY` (CLAUDE rule 4): under SPSC
/// invariants `write_seq - read_seq <= CAPACITY`. CLAUDE rule 11: the
/// loop terminates on the positive invariant `r == w` ("caught up").
pub fn drainAndReport(self: *LatencyStats) void {
    const w = self.write_seq.load(.acquire);
    var r = self.read_seq.load(.monotonic);
    assert(w >= r);

    var drained: u32 = 0;
    while (r < w) : (r += 1) {
        assert(drained < CAPACITY);
        const presented_ns = self.presented_ns[@intCast(r & CAPACITY_MASK)];
        foldPair(self, popPendingInputNs(self), presented_ns);
        drained += 1;
    }
    // `.release` so the producer's next push sees the slots freed.
    self.read_seq.store(r, .release);

    // Time-based flush so the cadence is wall-clock-correct even if the
    // frame rate spikes or no photon sample arrived this frame.
    const now_ns = clock.nowNanoseconds();
    assert(now_ns >= self.last_report_ns);
    const elapsed_ns: u64 = now_ns - self.last_report_ns;
    if (elapsed_ns >= self.report_interval_ns) {
        // Only flush if we folded real samples this window; otherwise
        // we'd divide by zero. A window with no correlated samples
        // (e.g. an idle player, no input) silently rolls forward.
        if (self.window_samples > 0) {
            flushReport(self);
            resetWindow(self);
        }
        self.last_report_ns = now_ns;
    }
}

/// Pair one photon sample with its pending input and fold the latency.
/// Pure scalar update split out so `drainAndReport` keeps the control
/// flow (CLAUDE rule 5 / rule 20). Handles every negative-space case
/// (CLAUDE rule 11): missing pending (fault), sentinel (no input), and
/// a non-positive interval (clock anomaly) each take an explicit branch.
inline fn foldPair(self: *LatencyStats, pending_input_ns: ?u64, presented_ns: u64) void {
    // A drained photon always carries a real present timestamp; the
    // present handler drops `presentedTime == 0` before it reaches the
    // ring (see `resyncPairing`), so a 0 here would mean a torn read.
    assert(presented_ns > 0);
    const input_ns = pending_input_ns orelse {
        // Photon sample with no pending input — the 1:1 invariant broke.
        self.pairing_faults += 1;
        return;
    };

    if (input_ns == 0) {
        // Sentinel: this presented frame carried no fresh input.
        self.total_no_input += 1;
        return;
    }

    if (presented_ns > input_ns) {
        // A real, positive-interval sample. The warm-up window swallows
        // the boot artifacts (see the file header) so they never reach
        // the gate; everything past the window is steady state.
        if (inWarmup(self, presented_ns)) {
            self.warmup_samples += 1;
        } else {
            foldSample(self, presented_ns - input_ns);
        }
    } else {
        // Photon stamped at or before the input — clock skew between the
        // event and present timestamps, or a same-instant read. Drop it
        // rather than fold a zero / saturating-underflow sample.
    }
}

/// Decide whether a correlated sample falls in the warm-up window, and
/// lazily anchor that window on the first sample. The first sample sets
/// the anchor and is itself warm-up; later samples are warm-up while
/// their photon sits within `warmup_ns` of the anchor. Stated positively
/// (CLAUDE rule 11): in warm-up while the photon is inside
/// `[anchor, anchor + warmup_ns)`. `warmup_ns == 0` disables the window
/// (tests) — checked first so synthetic timestamps need no clock anchor.
inline fn inWarmup(self: *LatencyStats, photon_ns: u64) bool {
    if (self.warmup_ns == 0) return false; // window disabled
    assert(self.warmup_ns > 0);

    if (self.warmup_anchor_ns == 0) {
        // First correlated sample: anchor here and exclude it. A real
        // sample's photon exceeds a non-zero input, so it is never 0 —
        // the anchor we just stored stays distinguishable from "unset".
        assert(photon_ns > 0);
        self.warmup_anchor_ns = photon_ns;
        return true;
    }

    // Photons scan out in submission order for a single CAMetalLayer, so
    // the anchor is the earliest and this never underflows.
    assert(photon_ns >= self.warmup_anchor_ns);
    const since_anchor_ns: u64 = photon_ns - self.warmup_anchor_ns;
    return since_anchor_ns < self.warmup_ns;
}

/// Fold one real latency sample into the window, the percentile window,
/// the running worst, and the total. Pure scalar / array store.
inline fn foldSample(self: *LatencyStats, latency_ns: u64) void {
    // Only real, positive-interval samples fold here; `foldPair` drops
    // the at-or-before-input case before calling in (CLAUDE rule 3/11).
    assert(latency_ns > 0);
    self.total_samples += 1;

    self.window_samples += 1;
    self.window_sum_ns += latency_ns;
    if (latency_ns < self.window_min_ns) self.window_min_ns = latency_ns;
    if (latency_ns > self.window_max_ns) self.window_max_ns = latency_ns;

    if (latency_ns > self.worst_ns) self.worst_ns = latency_ns;

    self.recent_ns[@intCast(self.recent_write & SUMMARY_MASK)] = latency_ns;
    // Post-store read-back (CLAUDE rule 3): pair the write into the
    // percentile window with the read `flushSummary` does over it.
    assert(self.recent_ns[@intCast(self.recent_write & SUMMARY_MASK)] == latency_ns);
    self.recent_write += 1;
    if (self.recent_len < SUMMARY_CAPACITY) self.recent_len += 1;
}

fn flushReport(self: *const LatencyStats) void {
    assert(self.window_samples > 0);

    const samples_f: f64 = @floatFromInt(self.window_samples);
    const avg_ms: f64 = (@as(f64, @floatFromInt(self.window_sum_ns)) / samples_f) / 1e6;
    const min_ms: f64 = @as(f64, @floatFromInt(self.window_min_ns)) / 1e6;
    const max_ms: f64 = @as(f64, @floatFromInt(self.window_max_ns)) / 1e6;
    const worst_ms: f64 = @as(f64, @floatFromInt(self.worst_ns)) / 1e6;

    reportPrint(
        "[latency] {d:>6.2} ms (min {d:>6.2}  max {d:>6.2})  {d} samples  worst {d:>6.2} ms  no_input={d}  warmup={d}\n",
        .{ avg_ms, min_ms, max_ms, self.window_samples, worst_ms, self.total_no_input, self.warmup_samples },
    );
}

// =============================================================================
// Shutdown summary + gate
// =============================================================================

/// End-of-run gate. Sorts the recent-sample window for median / p99,
/// reports the running worst, and returns `true` when the worst-case
/// stayed within `gate_ns` (from `gateNanosecondsFromHz`). Returns `bool` so a caller can thread the verdict to a
/// process exit code — the same shape `hitch_counter.flushSummary` and
/// `bench/util.printRow` use. A run that correlated no samples trivially
/// passes (nothing was over budget).
///
/// Sorts `recent_ns` in place: the buffer is not read again after the
/// summary, and ordering is irrelevant to a percentile, so sorting in
/// place avoids a 32 KiB stack copy (CLAUDE rule 14).
pub fn flushSummary(self: *LatencyStats, gate_ns: u64) bool {
    assert(gate_ns > 0);
    // The four photon outcomes (folded / sentinel / fault / warm-up)
    // each count a disjoint slice of the drained stream, so no single
    // class can exceed their sum. Stated positively (CLAUDE rule 11) as
    // a consistency gate before the summary trusts the counters.
    const categorized_total: u64 = self.total_samples + self.total_no_input +
        self.pairing_faults + self.warmup_samples;
    assert(self.pairing_faults <= categorized_total);
    assert(self.warmup_samples <= categorized_total);

    if (self.total_samples == 0) {
        // No steady-state samples. Either the run had no fresh input / no
        // present, or every correlated sample fell inside the warm-up
        // window (a short or sporadic session). Report the warm-up count
        // so a zero here is explained rather than mysterious.
        reportPrint(
            "[latency] summary: 0 post-warmup samples ({d} warm-up excluded)  [PASS]\n",
            .{self.warmup_samples},
        );
        return true;
    }

    const window = self.recent_ns[0..self.recent_len];
    assert(window.len > 0);
    std.mem.sort(u64, window, {}, std.sort.asc(u64));

    const median_ns = window[window.len / 2];
    // p99: ceil(0.99 * len) - 1, clamped to the last index — identical
    // to `bench/util.medianAndP99` (reimplemented per the layer DAG).
    const p99_idx_raw = (window.len * 99 + 99) / 100;
    const p99_ns = window[@min(p99_idx_raw -| 1, window.len - 1)];

    const passed = self.worst_ns <= gate_ns;
    const verdict = if (passed) "PASS" else "FAIL";

    const median_ms: f64 = @as(f64, @floatFromInt(median_ns)) / 1e6;
    const p99_ms: f64 = @as(f64, @floatFromInt(p99_ns)) / 1e6;
    const worst_ms: f64 = @as(f64, @floatFromInt(self.worst_ns)) / 1e6;
    const budget_ms: f64 = @as(f64, @floatFromInt(gate_ns)) / 1e6;

    reportPrint(
        "[latency] summary: {d} samples, median {d:>6.2} ms, p99 {d:>6.2} ms, worst {d:>6.2} ms (budget {d:.1} ms)  faults={d}  warmup={d}  [{s}]\n",
        .{ self.total_samples, median_ms, p99_ms, worst_ms, budget_ms, self.pairing_faults, self.warmup_samples, verdict },
    );
    return passed;
}

// =============================================================================
// Tests
// =============================================================================

test "initInPlace zeroes the rings, the FIFO, and the window" {
    clock.init();
    var s: LatencyStats = undefined;
    initInPlace(&s);
    try std.testing.expectEqual(@as(u64, 0), s.write_seq.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 0), s.read_seq.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 0), s.pending_write);
    try std.testing.expectEqual(@as(u64, 0), s.pending_read);
    try std.testing.expectEqual(@as(u32, 0), s.window_samples);
    try std.testing.expectEqual(std.math.maxInt(u64), s.window_min_ns);
    try std.testing.expectEqual(@as(u64, 0), s.total_samples);
    try std.testing.expectEqual(@as(u64, 0), s.worst_ns);
    try std.testing.expectEqual(@as(u32, 0), s.recent_len);
    try std.testing.expectEqual(DEFAULT_WARMUP_NS, s.warmup_ns);
    try std.testing.expectEqual(@as(u64, 0), s.warmup_anchor_ns);
    try std.testing.expectEqual(@as(u64, 0), s.warmup_samples);
}

test "a paired input + photon folds one latency sample" {
    clock.init();
    var s: LatencyStats = undefined;
    initInPlace(&s);
    s.report_interval_ns = std.math.maxInt(u64); // never flush mid-test
    s.warmup_ns = 0; // disable the warm-up window: fold synthetic samples directly

    // Frame carries an input at t=1_000_000 ns; presents at t=6_000_000.
    pushPendingInputNs(&s, 1_000_000);
    try std.testing.expect(pushPresentedNs(&s, 6_000_000));
    drainAndReport(&s);

    try std.testing.expectEqual(@as(u64, 1), s.total_samples);
    try std.testing.expectEqual(@as(u32, 1), s.window_samples);
    try std.testing.expectEqual(@as(u64, 5_000_000), s.window_sum_ns); // 5 ms
    try std.testing.expectEqual(@as(u64, 5_000_000), s.worst_ns);
    try std.testing.expectEqual(@as(u64, 0), s.total_no_input);
    try std.testing.expectEqual(@as(u64, 0), s.pairing_faults);
}

test "the sentinel (no fresh input) consumes a photon without folding" {
    clock.init();
    var s: LatencyStats = undefined;
    initInPlace(&s);
    s.report_interval_ns = std.math.maxInt(u64);

    // A no-input frame still presents: enqueue the 0 sentinel + a photon.
    pushPendingInputNs(&s, 0);
    try std.testing.expect(pushPresentedNs(&s, 9_000_000));
    drainAndReport(&s);

    try std.testing.expectEqual(@as(u64, 0), s.total_samples);
    try std.testing.expectEqual(@as(u64, 1), s.total_no_input);
    try std.testing.expectEqual(@as(u64, 0), s.pairing_faults);
}

test "FIFO pairing stays aligned across mixed input / no-input frames" {
    clock.init();
    var s: LatencyStats = undefined;
    initInPlace(&s);
    s.report_interval_ns = std.math.maxInt(u64);

    s.warmup_ns = 0; // disable the warm-up window for synthetic timestamps

    // Three frames presented in order: input@2ms→present@10ms (8 ms),
    // no-input, input@20ms→present@25ms (5 ms). Enqueue + photon-push
    // each in present order, then drain once.
    pushPendingInputNs(&s, 2_000_000);
    pushPendingInputNs(&s, 0);
    pushPendingInputNs(&s, 20_000_000);
    _ = pushPresentedNs(&s, 10_000_000);
    _ = pushPresentedNs(&s, 13_000_000); // photon for the no-input frame
    _ = pushPresentedNs(&s, 25_000_000);
    drainAndReport(&s);

    try std.testing.expectEqual(@as(u64, 2), s.total_samples);
    try std.testing.expectEqual(@as(u64, 1), s.total_no_input);
    try std.testing.expectEqual(@as(u64, 8_000_000), s.worst_ns); // the 8 ms frame
    try std.testing.expectEqual(@as(u64, 0), s.pairing_faults);
}

test "resyncPairing clears the skew a dropped-present burst would bake in" {
    // Goal: reproduce the perf lever 3 fullscreen artifact in
    // miniature and prove `resyncPairing` removes it. Methodology: the
    // Space-switch animation enqueues pending inputs for frames whose
    // photons never arrive (presentedTime == 0, dropped by
    // `present_timer`), so the FIFO accumulates orphans. Without a
    // resync the next real photon pairs with a stale input ~the skew
    // ago; after a resync the streams realign 1:1.
    clock.init();
    var s: LatencyStats = undefined;
    initInPlace(&s);
    s.report_interval_ns = std.math.maxInt(u64);
    s.warmup_ns = 0; // synthetic timestamps need no clock anchor

    // Three "transition" frames enqueue pending input but drop their
    // photons (never pushed). The FIFO now leads the photon ring by 3.
    pushPendingInputNs(&s, 1_000_000);
    pushPendingInputNs(&s, 2_000_000);
    pushPendingInputNs(&s, 3_000_000);

    // Flush the discontinuity, as `engine.onEnteredFullScreen` does.
    resyncPairing(&s);
    try std.testing.expectEqual(s.pending_write, s.pending_read); // FIFO empty

    // A clean post-transition frame: input@100ms → present@110ms. With
    // the skew gone it must fold as a 10 ms sample, not a stale ~100 ms
    // one, and raise no pairing fault.
    pushPendingInputNs(&s, 100_000_000);
    _ = pushPresentedNs(&s, 110_000_000);
    drainAndReport(&s);

    try std.testing.expectEqual(@as(u64, 1), s.total_samples);
    try std.testing.expectEqual(@as(u64, 10_000_000), s.worst_ns);
    try std.testing.expectEqual(@as(u64, 0), s.pairing_faults);
}

test "the warm-up window excludes early samples from the gate, by photon time" {
    // Goal: prove the warm-up window (file header "Warm-up exclusion")
    // keeps boot-artifact samples out of every gate-relevant aggregate
    // and is anchored on the *first* correlated sample's photon, not on
    // process start. Methodology: a 5 ms window, three samples whose
    // photons are 0 / +3 / +10 ms past the first — the first two are
    // warm-up, only the third folds. The first sample is deliberately
    // the slowest (a 10 ms "boot" latency) so a regression that let it
    // through would inflate `worst_ns` past the real steady-state 4 ms.
    clock.init();
    var s: LatencyStats = undefined;
    initInPlace(&s);
    s.report_interval_ns = std.math.maxInt(u64);
    s.warmup_ns = 5_000_000; // 5 ms window for the test (default is 1 s)

    // Sample A: the boot sample. input@100ms → photon@110ms (10 ms).
    // Anchors the window at 110 ms and is itself excluded.
    pushPendingInputNs(&s, 100_000_000);
    _ = pushPresentedNs(&s, 110_000_000);
    // Sample B: photon@113ms is +3 ms past the anchor — still warm-up.
    pushPendingInputNs(&s, 111_000_000);
    _ = pushPresentedNs(&s, 113_000_000);
    // Sample C: photon@120ms is +10 ms past the anchor — past the window,
    // so this 4 ms sample is the only one that folds.
    pushPendingInputNs(&s, 116_000_000);
    _ = pushPresentedNs(&s, 120_000_000);
    drainAndReport(&s);

    try std.testing.expectEqual(@as(u64, 1), s.total_samples);
    try std.testing.expectEqual(@as(u64, 2), s.warmup_samples);
    try std.testing.expectEqual(@as(u64, 110_000_000), s.warmup_anchor_ns);
    try std.testing.expectEqual(@as(u64, 4_000_000), s.worst_ns); // not the 10 ms boot sample
    try std.testing.expectEqual(@as(u64, 0), s.pairing_faults);
}

test "an all-warm-up run reports zero post-warmup samples and passes" {
    // A sporadic / very short session whose only correlated samples land
    // inside the warm-up window must not fold anything (so the gate has
    // nothing to flap on) yet still account for the excluded samples.
    clock.init();
    var s: LatencyStats = undefined;
    initInPlace(&s);
    s.report_interval_ns = std.math.maxInt(u64);
    s.warmup_ns = 5_000_000;

    // Two samples, both within 5 ms of the first — all warm-up.
    pushPendingInputNs(&s, 100_000_000);
    _ = pushPresentedNs(&s, 110_000_000); // anchor
    pushPendingInputNs(&s, 111_000_000);
    _ = pushPresentedNs(&s, 112_000_000); // +2 ms
    drainAndReport(&s);

    try std.testing.expectEqual(@as(u64, 0), s.total_samples);
    try std.testing.expectEqual(@as(u64, 2), s.warmup_samples);
    try std.testing.expectEqual(@as(u64, 0), s.worst_ns);
    // total_samples == 0 → the gate trivially passes (nothing over budget).
    try std.testing.expect(flushSummary(&s, gateNanosecondsFromHz(120.0)));
}

test "a non-positive interval (photon at/before input) is dropped" {
    clock.init();
    var s: LatencyStats = undefined;
    initInPlace(&s);
    s.report_interval_ns = std.math.maxInt(u64);

    pushPendingInputNs(&s, 5_000_000);
    _ = pushPresentedNs(&s, 5_000_000); // equal — not a positive interval
    pushPendingInputNs(&s, 5_000_000);
    _ = pushPresentedNs(&s, 4_000_000); // earlier — clock skew
    drainAndReport(&s);

    try std.testing.expectEqual(@as(u64, 0), s.total_samples);
    try std.testing.expectEqual(@as(u64, 0), s.pairing_faults);
}

test "a photon with no pending input counts a pairing fault" {
    clock.init();
    var s: LatencyStats = undefined;
    initInPlace(&s);
    s.report_interval_ns = std.math.maxInt(u64);

    // Photon pushed with an empty pending FIFO — the 1:1 invariant broke.
    _ = pushPresentedNs(&s, 7_000_000);
    drainAndReport(&s);

    try std.testing.expectEqual(@as(u64, 0), s.total_samples);
    try std.testing.expectEqual(@as(u64, 1), s.pairing_faults);
}

test "flushSummary: the gate passes under budget and scales with refresh" {
    clock.init();

    var clean: LatencyStats = undefined;
    initInPlace(&clean);
    clean.report_interval_ns = std.math.maxInt(u64);
    clean.warmup_ns = 0; // gate the synthetic samples, not a warm-up window
    // Two correlated samples, both under the 120 Hz gate (29.2 ms). Use a
    // non-zero input base (0 is the no-input sentinel) so the intervals
    // are real.
    pushPendingInputNs(&clean, 1_000_000);
    _ = pushPresentedNs(&clean, 9_000_000); // 8 ms
    pushPendingInputNs(&clean, 1_000_000);
    _ = pushPresentedNs(&clean, 21_000_000); // 20 ms
    drainAndReport(&clean);
    try std.testing.expect(flushSummary(&clean, gateNanosecondsFromHz(120.0)));

    var dirty: LatencyStats = undefined;
    initInPlace(&dirty);
    dirty.report_interval_ns = std.math.maxInt(u64);
    dirty.warmup_ns = 0; // the over-budget sample must reach the gate, not warm-up
    pushPendingInputNs(&dirty, 1_000_000);
    _ = pushPresentedNs(&dirty, 41_000_000); // 40 ms
    drainAndReport(&dirty);
    // The gate scales with refresh: 40 ms is three 60 Hz frames, within
    // the 58.3 ms gate there, but five 120 Hz frames, over its 29.2 ms.
    // A flat millisecond gate cannot get both answers right.
    try std.testing.expect(flushSummary(&dirty, gateNanosecondsFromHz(60.0)));
    try std.testing.expect(!flushSummary(&dirty, gateNanosecondsFromHz(120.0)));
}

test "flushSummary: a zero-sample run trivially passes" {
    clock.init();
    var s: LatencyStats = undefined;
    initInPlace(&s);
    try std.testing.expect(flushSummary(&s, gateNanosecondsFromHz(120.0)));
    try std.testing.expectEqual(@as(u64, 0), s.total_samples);
}

test "median / p99 over a known distribution" {
    clock.init();
    var s: LatencyStats = undefined;
    initInPlace(&s);
    s.report_interval_ns = std.math.maxInt(u64);
    s.warmup_ns = 0; // fold all 100 synthetic samples; no warm-up exclusion

    // Feed 100 samples of 1..100 ms (input at 0, present at k ms). Pair
    // and drain each so the recent window holds 100 sorted-able samples.
    var k: u64 = 1;
    while (k <= 100) : (k += 1) {
        pushPendingInputNs(&s, 0);
        // input_ns sentinel 0 means "no input" — use a tiny non-zero
        // input instead so the interval is real.
        s.pending_input_ns[@intCast((s.pending_write - 1) & CAPACITY_MASK)] = 1;
        _ = pushPresentedNs(&s, k * 1_000_000 + 1);
        drainAndReport(&s);
    }
    try std.testing.expectEqual(@as(u64, 100), s.total_samples);
    try std.testing.expectEqual(@as(u64, 100_000_000), s.worst_ns); // 100 ms

    // median index = 50 → the 51st smallest = 51 ms; p99 = ceil(0.99*100)
    // - 1 = 98 → 99 ms. Verify via the same sort the summary does.
    const window = s.recent_ns[0..s.recent_len];
    std.mem.sort(u64, window, {}, std.sort.asc(u64));
    try std.testing.expectEqual(@as(u64, 51_000_000), window[window.len / 2]);
    const p99_idx_raw = (window.len * 99 + 99) / 100;
    try std.testing.expectEqual(@as(u64, 99_000_000), window[@min(p99_idx_raw -| 1, window.len - 1)]);
}

test "producer drops and counts overruns when the consumer never drains" {
    clock.init();
    var s: LatencyStats = undefined;
    initInPlace(&s);
    s.report_interval_ns = std.math.maxInt(u64);

    var i: u32 = 0;
    while (i < CAPACITY) : (i += 1) {
        try std.testing.expect(pushPresentedNs(&s, 1_000_000));
    }
    try std.testing.expect(!pushPresentedNs(&s, 1_000_000));
    try std.testing.expectEqual(@as(u64, 1), s.overruns_total.load(.monotonic));
}
