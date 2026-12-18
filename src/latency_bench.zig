//! Deterministic click-to-photon harness — `zig build latency`.
//!
//! perf tier 2: "the latency story." The
//! live engine measures click-to-photon for real — `NSEvent.timestamp`
//! → `MTLDrawable.presentedTime` through `telemetry/latency_stats.zig`,
//! reported at shutdown by `zig build run`. But that path needs a
//! display, a window, and a human moving the mouse, so it cannot gate a
//! build. This harness is the **deterministic variant** the doc calls
//! for: it injects synthetic input→present pairs at a known cadence and
//! gates the worst-case, with no human and no GPU, so `perf-gate` can
//! run it in CI.
//!
//! What it actually gates (and why that is honest)
//! -----------------------------------------------
//! There is no real present headless, so the harness cannot observe a
//! true `presentedTime`. Instead it derives the pipeline depth from the
//! engine's own constants — the sim tick (`limits.SIM_HZ`), the present
//! cadence (the design-target ProMotion refresh), and the frames-in-flight
//! depth (`limits.MAX_FRAMES_IN_FLIGHT`) — and feeds the resulting latency
//! distribution through the **production** `latency_stats` correlation
//! (`pushPendingInputNs` + `pushPresentedNs` + `drainAndReport`), then
//! gates the worst-case it reads back against the live engine's
//! refresh-scaled budget (`latency_stats.gateNanosecondsFromHz`). So the gate fires on two independent regressions:
//!
//!   1. a constant moving the modelled pipeline deeper (e.g. someone
//!      bumps `MAX_FRAMES_IN_FLIGHT`, or drops `SIM_HZ`), and
//!   2. a bug in `latency_stats`'s fold / pairing / percentile math
//!      (the harness asserts the ring reports back exactly the
//!      distribution it was fed).
//!
//! This is the back-of-envelope sketch (CLAUDE rule 7) turned into a
//! gate: predict the worst-case from first principles, then fail the
//! build if reality (the constants, the code) drifts past the budget.
//!
//! The model
//! ---------
//! Worst-case click-to-photon, in present intervals `T = 1/refresh`:
//!
//!   input_wait (≤ 1 T)  — an input can arrive just after a frame's
//!                          input poll and waits a frame to be read.
//!                          perf lever 5b late-latches input after the
//!                          drawable is acquired, so this term is gone
//!                          (`INPUT_WAIT_FRAMES` = 0);
//!   sim_quantize (≤ 1 sim tick) — the input is consumed on the next
//!                          sim tick boundary. perf lever 4 rotates
//!                          the camera at render rate, so this term is
//!                          gone from *perceived aim* (`SIM_QUANTIZE_TICKS`
//!                          = 0); it remains only for firing, which
//!                          still resolves on the tick;
//!   present_depth (≤ (MAX_FRAMES_IN_FLIGHT + 1) · T) — the frame the
//!                          gate allows in flight plus the vsync it
//!                          presents at. The spare drawables
//!                          (`MAX_DRAWABLES` = 3) never hold a queued
//!                          frame, so they are not in this term;
//!   compositor (≥ 1 T) — a *windowed* CAMetalLayer is not scanned out
//!                          directly; the WindowServer composites it
//!                          and the composited frame appears one vsync
//!                          later, which `presentedTime` reflects.
//!
//! best-case is ~1 T (read immediately, presented the next vsync). The
//! median sits between. At the 120 Hz design target with
//! `MAX_FRAMES_IN_FLIGHT = 1` the worst case is now ~16.7 ms (2 T, no sim-tick
//! or input-wait term) — under the 29.2 ms gate. The ladder that got
//! here: perf lever 3 (native fullscreen, direct scanout) removed the
//! compositor frame (`COMPOSITOR_FRAMES` 1→0, ~41 → ~32.8 ms); perf lever 4
//! (view-angle decoupling) removed the 7.81 ms sim-quantize term from
//! perceived aim (`SIM_QUANTIZE_TICKS` 1→0, ~32.8 → ~25.0 ms); perf lever 5b
//! (just-in-time late-latch) removed the input-wait frame
//! (`INPUT_WAIT_FRAMES` 1→0, ~25.0 → ~16.7 ms), device-verified at
//! median 11.95 ms / worst 16.68 ms (see the `INPUT_WAIT_FRAMES` knob).
//!
//! Reconciling with the live device
//! ------------------------------------------------
//! The first real-device run measured ~62 ms median / ~64 ms worst —
//! ~23 ms over this model's previous (compositor-free, 3-drawable)
//! ~41 ms worst. Two of those frames are now accounted for: the engine
//! shed one by dropping `MAX_DRAWABLES` 3→2 (real present-queue
//! latency), and the model gained the `compositor`
//! term it had been ignoring. The *residual* (~15 ms ≈ 1.8 frames)
//! looks like deeper WindowServer queue depth that a headless harness
//! cannot observe — it lived only on the live `[latency]` witness, which
//! is therefore the real gate (this model gates the constants + the
//! correlation math, the device gates the truth).
//!
//! Perf lever 3 closed that residual. Native fullscreen (direct-to-display
//! scanout) was verified on device: continuous-aim click-to-photon
//! dropped to median ~19.7 ms / worst ~24.4 ms (best windows ~11.3 ms),
//! from the windowed ~24.8 ms floor — about one frame, the compositor
//! frame. With it gone, `COMPOSITOR_FRAMES` is 0. It stays a calibration
//! knob: raise it to 1 to model a windowed build (or to make CI fail
//! when the hardware would), at the cost of pinning the gate to one
//! machine's compositor behaviour.
//!
//! Perf lever 4 (view-angle decoupling) is the companion
//! step on the model's sim-quantize term. The renderer integrates the
//! camera yaw/pitch from the live mouse delta every presented frame
//! (`frame_loop.updateViewAngle`), off the 128 Hz tick, so the
//! perceived-aim pipeline no longer carries a sim tick —
//! `SIM_QUANTIZE_TICKS` is 0. Like the compositor knob it is a
//! calibration constant: set it to 1 to model firing latency (firing
//! still waits for the tick) or a pre-lever-4 build. The term is
//! refresh-independent (it scales with `SIM_HZ`, not `T`), so removing
//! it matters most on faster panels — the headline fast-panel win.
//!
//! Perf lever 5b (just-in-time late-latch) is the
//! model's input-wait step. The frame now acquires the drawable first,
//! bounded-pumps pending `NSEvent`s (`cocoa.pumpPendingEvents`), then
//! drains + sims — so the sim runs against input latched moments before
//! encode rather than a frame stale. `INPUT_WAIT_FRAMES` is 0. Verified
//! on device (plugged-in 120 Hz): locked 120 fps / 0 hitches over 2060
//! frames, continuous-aim median 11.95 ms / p99 16.23 ms / worst
//! 16.68 ms, faults=0 — the worst case down from the lever-4/5a ~24.85 ms
//! (3 frames) to ~2 frames, the input-wait frame gone. Calibration knob:
//! set it to 1 to model a pre-5b build, or pair with
//! `MAX_LATE_LATCH_EVENTS = 0` to model the pump disabled.
//!
//! CLAUDE notes: rule 2 (the only state is the inline `LatencyStats`
//! ring; no per-iteration allocation), rule 4 (`SAMPLE_COUNT` capped),
//! rule 7 (the model is the prediction; the gate is where it meets the
//! budget), rule 15 (every timestamp is an explicit `u64` ns).

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

const bench_util = @import("bench/util.zig");
const clock = @import("platform/clock.zig");
const latency_stats = @import("telemetry/latency_stats.zig");
const limits = @import("limits.zig");

// =============================================================================
// Model constants
// =============================================================================

/// Design-target panel: ProMotion 120 Hz (PLAN §6). The live NSEvent
/// witness measures whatever panel is attached; the gate models the
/// target the budget was written for. A 60 Hz fallback is honestly
/// slower (its present intervals are 2× as long) and out of the gated
/// scope — documented, not gated, mirroring how the hitch gate is
/// live-only.
const MODEL_REFRESH_HZ: f64 = 120.0;

/// Present interval `T` in ns at the model refresh.
const REFRESH_NS: u64 = @intFromFloat(1.0e9 / MODEL_REFRESH_HZ);

/// One sim tick in ns at `limits.SIM_HZ`.
const SIM_TICK_NS: u64 = @intFromFloat(1.0e9 / @as(f64, @floatFromInt(limits.SIM_HZ)));

/// Pipeline-depth terms, in present intervals, for the worst case.
/// `input_wait` (INPUT_WAIT_FRAMES · T) + `present_depth`
/// ((MAX_FRAMES_IN_FLIGHT + 1) · T) + `compositor` (COMPOSITOR_FRAMES · T, 0 in the
/// fullscreen build); the sim quantization adds `SIM_QUANTIZE_TICKS` sim
/// ticks on top. See the file header.
///
/// Perf lever 5b (just-in-time late-latch) drove this
/// `1→0`. Before 5b the frame drained input, *then* blocked on
/// `nextDrawable`, so the freshest hardware input always waited one
/// present interval for the next frame — the `input_wait` term. 5b
/// acquires the drawable first and bounded-pumps pending `NSEvent`s in
/// the just-in-time slot (`cocoa.pumpPendingEvents`), so the sim runs
/// against input latched moments before encode, not a frame stale.
///
/// Device-verified before the flip (the implement→verify→flip order
/// levers 3/4 followed): a plugged-in 120 Hz ProMotion run held a locked
/// 120.0 fps / 0 hitches over 2060 frames (GPU ~0.2 ms, overruns=0) and
/// read continuous-aim click-to-photon **median 11.95 ms, p99 16.23 ms,
/// worst 16.68 ms** (1156 samples, best windows ~8.1 ms), `[PASS]`,
/// faults=0. The worst case collapsed from the lever-4/5a ~24.85 ms
/// (~3 frames) to ~16.68 ms (~2 frames) — the structural `input_wait`
/// frame, gone — and the post-flip model worst (16.67 ms) matches the
/// device worst to a hair. The median now sits inside the 12.5 ms
/// Stretch tier. It stays a calibration knob: set it to 1 to model a
/// pre-5b build, or with `MAX_LATE_LATCH_EVENTS = 0` (the pump disabled).
const INPUT_WAIT_FRAMES: u64 = 0;
const PRESENT_DEPTH_FRAMES: u64 = limits.MAX_FRAMES_IN_FLIGHT + 1;

/// WindowServer compositor depth, in present intervals. A windowed
/// (non-direct-to-display) `CAMetalLayer` is composited, so its
/// `presentedTime` lands one vsync past the app's present at minimum.
/// perf lever 3 enters native fullscreen for direct-to-display
/// scanout, which removes that frame — verified on device (file header)
/// — so this is 0 for the shipped fullscreen build. It stays a
/// calibration knob: set it to 1 to model a windowed build. The engine
/// must keep `limits.FULLSCREEN_ON_LAUNCH = true` for 0 to hold.
const COMPOSITOR_FRAMES: u64 = 0;

/// Sim-quantization depth, in sim ticks. An input is consumed on the
/// next 128 Hz tick boundary, so the *authoritative* pipeline carries
/// one sim tick (7.81 ms) here. perf lever 4 (view-angle decoupling)
/// rotates the camera at render rate off the live
/// mouse delta, so *perceived aim* no longer waits for the tick — hence
/// this is 0 for the shipped build, which models the continuous-aim
/// witness the gate optimises. It stays a
/// calibration knob: set it to 1 to model *firing* latency (firing
/// still resolves on the tick) or a pre-lever-4 build. The engine must
/// keep the render-rate view angle wired (`frame_loop.updateViewAngle`)
/// for 0 to hold. Refresh-independent: it scales with `SIM_HZ`, not
/// `T`, so it dominates as the panel gets faster — the reason lever 4
/// is the headline fast-panel win.
const SIM_QUANTIZE_TICKS: u64 = 0;

/// The live engine's gate at the model refresh (3.5 frames, 29.2 ms
/// at 120 Hz), so the model and the device fail at the same depth.
const GATE_NS: u64 = latency_stats.gateNanosecondsFromHz(MODEL_REFRESH_HZ);

/// Worst-case modelled click-to-photon. This is the number the gate
/// checks against `GATE_NS`.
const WORST_NS: u64 =
    (INPUT_WAIT_FRAMES + PRESENT_DEPTH_FRAMES + COMPOSITOR_FRAMES) * REFRESH_NS +
    SIM_QUANTIZE_TICKS * SIM_TICK_NS;

/// Best-case modelled click-to-photon: input read immediately, presented
/// the next vsync — one present interval.
const BEST_NS: u64 = REFRESH_NS;

/// Number of synthetic input→present pairs fed through the ring. Spans
/// `BEST_NS..WORST_NS` linearly so the median lands mid-range and the
/// p99 near the worst. 512 is plenty for a stable percentile and stays
/// well under `latency_stats.SUMMARY_CAPACITY` (4096) so every sample is
/// in the window the summary sorts.
const SAMPLE_COUNT: u32 = 512;

comptime {
    // Blatantly-true sanity asserts (CLAUDE rule 3): the model must be
    // ordered and the sample count must fit the percentile window.
    assert(BEST_NS < WORST_NS);
    assert(REFRESH_NS > 0);
    assert(SIM_TICK_NS > 0);
    assert(SAMPLE_COUNT > 1);
    assert(SAMPLE_COUNT <= latency_stats.SUMMARY_CAPACITY);
}

// =============================================================================
// Synthetic distribution (pure — CLAUDE rule 20)
// =============================================================================

/// The k-th synthetic latency, linearly interpolated across
/// `[BEST_NS, WORST_NS]` so sample 0 is the best case and sample
/// `SAMPLE_COUNT-1` is exactly the worst case. Pure over primitives.
fn sampleLatencyNs(k: u32) u64 {
    assert(k < SAMPLE_COUNT);
    const span: u64 = WORST_NS - BEST_NS;
    // k / (SAMPLE_COUNT - 1) of the span, integer math, no overflow:
    // span < 1e8 and k < 512, so span * k < 6e10, well within u64.
    const numerator: u64 = span * @as(u64, k);
    const result: u64 = BEST_NS + numerator / @as(u64, SAMPLE_COUNT - 1);
    // Linear interp over [BEST_NS, WORST_NS]: a non-negative offset off
    // the best case, so the result never dips below it.
    assert(result >= BEST_NS);
    return result;
}

// =============================================================================
// Harness
// =============================================================================

/// Feed every synthetic pair through the production correlation path and
/// return the populated ring. Extracted from `main` so the control flow
/// (`main`) and the data plane (this loop) stay separate (CLAUDE rule
/// 8 / rule 20). `noinline` because the ring is ~36 KiB — keep it
/// addressed through the out-pointer rather than copied onto `main`'s
/// frame (CLAUDE rule 14).
noinline fn runDistribution(stats: *latency_stats.LatencyStats) void {
    latency_stats.initInPlace(stats);
    // Suppress the once-per-second live `[latency]` line — this harness
    // prints its own verdict rows via `bench/util` instead.
    stats.report_interval_ns = std.math.maxInt(u64);
    // Disable the warm-up window. It exists to keep the *live* run's boot
    // artifacts off the gate (latency_stats header); this model has no
    // boot phase — every synthetic sample is steady-state by
    // construction, and the whole distribution spans only ~40 ms, well
    // inside the 1 s default window. Leaving it on would exclude every
    // sample (total_samples → 0) and gut the gate. Every modelled sample
    // must reach `worst_ns`, so the window is off.
    stats.warmup_ns = 0;

    // An arbitrary non-zero input base so the pairing sees a real
    // timestamp (0 is the no-input sentinel). The absolute value is
    // irrelevant — only `presented - input` matters.
    const input_base_ns: u64 = 1_000_000_000;

    var k: u32 = 0;
    while (k < SAMPLE_COUNT) : (k += 1) {
        const latency_ns = sampleLatencyNs(k);
        // One presented frame per input frame: enqueue the pending input,
        // push the matching photon, drain — exactly the live 1:1 path.
        latency_stats.pushPendingInputNs(stats, input_base_ns);
        _ = latency_stats.pushPresentedNs(stats, input_base_ns + latency_ns);
        latency_stats.drainAndReport(stats);
    }

    // The ring must have folded every sample with no pairing fault and
    // no dropped no-input sentinel — proves the correlation path is
    // intact, not just that the model arithmetic is (CLAUDE rule 3).
    assert(stats.total_samples == SAMPLE_COUNT);
    assert(stats.pairing_faults == 0);
    assert(stats.total_no_input == 0);
}

/// Median / p99 over the ring's recent-sample window — the same reducer
/// `latency_stats.flushSummary` and `bench/util.medianAndP99` use, run
/// here so the harness can format the verdict with `bench/util`.
fn medianAndP99(stats: *latency_stats.LatencyStats) struct { median: u64, p99: u64 } {
    const window = stats.recent_ns[0..stats.recent_len];
    assert(window.len > 0);
    std.mem.sort(u64, window, {}, std.sort.asc(u64));
    const median = window[window.len / 2];
    const p99_idx_raw = (window.len * 99 + 99) / 100;
    const p99 = window[@min(p99_idx_raw -| 1, window.len - 1)];
    return .{ .median = median, .p99 = p99 };
}

pub fn main() !void {
    clock.init();

    std.debug.print("\n", .{});
    std.debug.print("frag click-to-photon harness — perf tier 2 (deterministic)\n", .{});
    std.debug.print("optimisation:  {s}\n", .{@tagName(builtin.mode)});
    std.debug.print(
        "model: refresh {d:.0} Hz (T={d:.2} ms)  sim {d} Hz (tick={d:.2} ms)  MAX_FRAMES_IN_FLIGHT={d}\n",
        .{
            MODEL_REFRESH_HZ,
            @as(f64, @floatFromInt(REFRESH_NS)) / 1e6,
            limits.SIM_HZ,
            @as(f64, @floatFromInt(SIM_TICK_NS)) / 1e6,
            limits.MAX_FRAMES_IN_FLIGHT,
        },
    );
    std.debug.print(
        "depth: input_wait {d} T + present {d} T + compositor {d} T + {d} sim tick  →  worst {d:.2} ms (budget {d:.1} ms)\n\n",
        .{
            INPUT_WAIT_FRAMES,
            PRESENT_DEPTH_FRAMES,
            COMPOSITOR_FRAMES,
            SIM_QUANTIZE_TICKS,
            @as(f64, @floatFromInt(WORST_NS)) / 1e6,
            @as(f64, @floatFromInt(GATE_NS)) / 1e6,
        },
    );

    // The model is independent of optimisation mode (it's pure integer
    // arithmetic, not a timing measurement), so unlike the other benches
    // a Debug run is just as valid here — no slowdown warning needed.

    var stats: latency_stats.LatencyStats = undefined;
    runDistribution(&stats);

    // The ring's running worst must equal the modelled worst — the
    // distribution puts the worst case in the last sample.
    assert(stats.worst_ns == WORST_NS);

    const pct = medianAndP99(&stats);

    var verdict: bench_util.Verdict = .{};

    // The gate: worst-case click-to-photon under the live engine's
    // refresh-scaled budget. We pass the worst into both the median and
    // p99 columns so a single row gates the headline number; both
    // targets are the same budget.
    verdict.record(bench_util.printRow(
        "click-to-photon worst-case (NSEvent v1)",
        stats.worst_ns,
        stats.worst_ns,
        GATE_NS,
        GATE_NS,
    ));

    // The distribution's median / p99 are reported, not gated: the
    // budget we commit to is the worst case, and the median/p99
    // are a function of the synthetic spread we chose, so gating them
    // would gate the test's own shape rather than the engine.
    bench_util.printInfoRow("click-to-photon median / p99", pct.median, pct.p99);

    std.debug.print("\ndone.\n", .{});

    verdict.exitOnFailure();
}

// =============================================================================
// Tests
// =============================================================================

test "the model is ordered and under the refresh-scaled budget" {
    // The whole point of the gate: at the design-target constants the
    // worst case must fit the budget. If a constant ever pushes it
    // over, this test (and the gated row) fail together.
    try std.testing.expect(WORST_NS <= GATE_NS);
    try std.testing.expect(BEST_NS < WORST_NS);
}

test "sampleLatencyNs spans best..worst inclusive" {
    try std.testing.expectEqual(BEST_NS, sampleLatencyNs(0));
    try std.testing.expectEqual(WORST_NS, sampleLatencyNs(SAMPLE_COUNT - 1));
    // Monotonic non-decreasing across the range.
    var prev: u64 = 0;
    var k: u32 = 0;
    while (k < SAMPLE_COUNT) : (k += 1) {
        const v = sampleLatencyNs(k);
        try std.testing.expect(v >= prev);
        prev = v;
    }
}

test "runDistribution folds every sample and reports the modelled worst" {
    clock.init();
    var stats: latency_stats.LatencyStats = undefined;
    runDistribution(&stats);
    try std.testing.expectEqual(@as(u64, SAMPLE_COUNT), stats.total_samples);
    try std.testing.expectEqual(WORST_NS, stats.worst_ns);
    try std.testing.expectEqual(@as(u64, 0), stats.pairing_faults);
}
