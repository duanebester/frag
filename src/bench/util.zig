//! Shared timing utilities for `zig build bench` and
//! `zig build bot-soak`.
//!
//! Lifted verbatim out of `src/parallel_for_bench.zig` during Pass
//! 8.9 so the Pass 8.9 bot-soak harness can share the same
//! median / p99 reducer and the same `printRow` formatter without
//! duplication. Pre-lift the symbols were file-private inside the
//! parallel-for bench; the lift produces no number change in
//! `zig build bench`'s output — verified against the pre-lift
//! verdict table (Pass 4 / Pass 8.9 verification step 1).
//!
//! What lives here vs. what stays in each bench binary
//! ---------------------------------------------------
//!   * `Sample`              — unit-pinned `u64` nanosecond type.
//!   * `medianAndP99`        — order statistic reducer.
//!   * `fmtNs`               — ns / µs / ms unit picker.
//!   * `printRow`            — single-row verdict formatter
//!                             (median + p99 + targets + PASS/FAIL).
//!
//! Workload-shaped helpers (TileSlot, FrameScratch, the
//! `benchKickN` routines) stay inside `parallel_for_bench.zig` —
//! they're specific to the Phase 3 job-system gates and would
//! not earn their keep here. CLAUDE rule 10 (shrink scope):
//! each bench keeps the loop bodies it owns; only the timing
//! reducers are shared.
//!
//! Why this is a module under `src/bench/` and not under
//! `src/core/`
//! -----------------------------------------------------
//! These helpers are bench-only — the production engine never
//! formats a verdict table or computes a p99 over a samples
//! array. Keeping them under `src/bench/` makes the dependency
//! direction obvious in `build.zig`'s graph (engine → core,
//! bench → engine + core), and a future `grep`-er chasing
//! "where do bench utilities live" lands here without having
//! to inspect the engine's tree.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;

// =============================================================================
// Verdict reporting
// =============================================================================

/// Print a verdict row / summary line — but only outside the test binary.
///
/// Verdict tables are a *runtime* artifact of the bench executables
/// (`zig build bench`, `bot-soak`, `latency`). The unit tests below assert
/// on the returned `bool`, never on the printed text, and several of them
/// deliberately drive the `[FAIL]` branch. Letting those prints reach
/// stderr during `zig build test` is pure noise — worse, the alarming
/// `[FAIL]` rows, combined with how the test runner frames child output
/// over `--listen=-`, make a fully green suite *look* broken (it emits
/// spurious `failed command:` lines). Gating every verdict print behind
/// `!is_test` keeps a real bench run byte-for-byte unchanged while the
/// test suite stays quiet. This is control-plane reporting (CLAUDE rule
/// 8) — safe to compile out of the test binary.
fn reportPrint(comptime fmt: []const u8, args: anytype) void {
    if (builtin.is_test) return;
    std.debug.print(fmt, args);
}

// =============================================================================
// Public surface
// =============================================================================

/// One timing sample. Stored in nanoseconds (`u64`) to keep
/// arithmetic integer-only — `platform/clock.zig`'s
/// `nowNanoseconds()` already returns `u64`, so callers never
/// need to convert through `f64` to keep precision.
pub const Sample = u64;

/// Order-statistic reducer over a samples array. Sorts in place
/// (the caller must own the buffer; we do not allocate). Returns
/// the median (`len/2`-th element) and the p99 (`ceil(0.99 * len)
/// - 1`-th, clamped to the last index).
///
/// Why p99 and not p95 / p99.9: p99 is the conventional tail
/// metric in game-engine perf work — large enough to ignore a
/// single Spotlight indexing spike, tight enough that a real
/// regression in the slowest 1% of frames lights it up. p99.9
/// would need an order of magnitude more samples to converge.
///
/// CLAUDE rule 5: 8 lines.
pub fn medianAndP99(samples: []Sample) struct { median: u64, p99: u64 } {
    assert(samples.len > 0);
    std.mem.sort(Sample, samples, {}, std.sort.asc(Sample));
    const median_idx = samples.len / 2;
    // p99: ceil(0.99 * len) - 1, clamped to last index. For len=256
    // that's index 253, which is the 254th-smallest of 256.
    const p99_idx_raw = (samples.len * 99 + 99) / 100;
    const p99_idx = @min(p99_idx_raw -| 1, samples.len - 1);
    // Both indices are in range for any non-empty slice: `len / 2 < len`,
    // and `p99_idx` is clamped to `len - 1` above.
    assert(median_idx < samples.len);
    assert(p99_idx < samples.len);
    return .{ .median = samples[median_idx], .p99 = samples[p99_idx] };
}

/// Format a nanosecond count into a value + unit pair (`ns`, `µs`,
/// or `ms`) sized so the leading digits are visible. Returns a
/// `{value, unit}` struct rather than a pre-formatted string so
/// callers can decide their own field widths in the parent
/// `print` call. CLAUDE rule 9 (names): the unit string is the
/// SI abbreviation, lower case, no spaces.
pub fn fmtNs(ns: u64) struct { value: f64, unit: []const u8 } {
    if (ns < 1_000) return .{ .value = @floatFromInt(ns), .unit = "ns" };
    if (ns < 1_000_000) return .{ .value = @as(f64, @floatFromInt(ns)) / 1_000.0, .unit = "µs" };
    return .{ .value = @as(f64, @floatFromInt(ns)) / 1_000_000.0, .unit = "ms" };
}

/// Print one verdict row: name, median, p99, two targets, and a
/// `[PASS]` / `[FAIL]` verdict (both targets must be met for
/// `PASS`). Returns `true` on PASS so the caller can fold the
/// verdict into a `Verdict` accumulator and thread it to the
/// process exit code (perf tier 5 `perf-gate`). The return is
/// the whole point of a gated row, not gratuitous dimensionality
/// (CLAUDE rule 10) — a row whose verdict no one reads can't gate.
///
/// The 32-column name field is wide enough for every row in
/// today's tables; if a future row needs more, bump it here in
/// one place rather than at every call site. CLAUDE rule 9
/// (descriptive names with units last).
///
/// CLAUDE rule 5: 15 lines.
pub fn printRow(
    name: []const u8,
    median_ns: u64,
    p99_ns: u64,
    target_median_ns: u64,
    target_p99_ns: u64,
) bool {
    const m = fmtNs(median_ns);
    const p = fmtNs(p99_ns);
    const tm = fmtNs(target_median_ns);
    const tp = fmtNs(target_p99_ns);
    const ok_median = median_ns <= target_median_ns;
    const ok_p99 = p99_ns <= target_p99_ns;
    const passed = ok_median and ok_p99;
    const verdict = if (passed) "PASS" else "FAIL";
    reportPrint(
        "  {s:<32} median {d:>6.2} {s:<3}  p99 {d:>6.2} {s:<3}  (target {d:.0}{s} / {d:.0}{s})  [{s}]\n",
        .{ name, m.value, m.unit, p.value, p.unit, tm.value, tm.unit, tp.value, tp.unit, verdict },
    );
    return passed;
}

/// Running tally of gated-row verdicts for one bench binary. Each
/// `printRow` result is folded in via `record`; at the end of
/// `main` the bench calls `exitOnFailure`, which prints a one-line
/// summary and exits the process non-zero if any gated row failed.
/// That non-zero exit is what makes `zig build perf-gate` fail the
/// build (perf tier 5) — `addRunArtifact` treats a non-zero exit
/// as a step failure.
///
/// Why an explicit accumulator and not a hidden module-global: the
/// engine's whole design favours visible, passed-by-pointer state
/// over spooky action at a distance (CLAUDE rule 10). The verdict
/// threads through the bench's helpers like any other state.
pub const Verdict = struct {
    rows_gated: u32 = 0,
    rows_failed: u32 = 0,

    /// Fold one gated row's result in. `passed` is `printRow`'s
    /// return value.
    pub fn record(self: *Verdict, passed: bool) void {
        assert(self.rows_failed <= self.rows_gated);
        self.rows_gated += 1;
        if (passed) {
            // Row met both targets — nothing to tally.
        } else {
            self.rows_failed += 1;
        }
        assert(self.rows_failed <= self.rows_gated);
    }

    /// True when at least one gated row failed its target.
    pub fn anyFailed(self: *const Verdict) bool {
        assert(self.rows_failed <= self.rows_gated);
        return self.rows_failed > 0;
    }

    /// Print a one-line summary and exit non-zero if any gated row
    /// failed. Called once at the end of a bench `main`. On the PASS
    /// path it returns normally so `main`'s `defer`s (e.g. the
    /// allocator leak check) still run; on FAIL it `exit(1)`s
    /// immediately — a failing gate is already a "go fix it" signal,
    /// so skipping the leak check on that path is acceptable.
    pub fn exitOnFailure(self: *const Verdict) void {
        assert(self.rows_failed <= self.rows_gated);
        if (self.rows_failed > 0) {
            reportPrint(
                "\n[perf-gate] {d}/{d} gated row(s) FAILED — see the [FAIL] rows above.\n",
                .{ self.rows_failed, self.rows_gated },
            );
            std.process.exit(1);
        }
        reportPrint(
            "\n[perf-gate] all {d} gated row(s) PASSED.\n",
            .{self.rows_gated},
        );
    }
};

/// Print one informational row: name, median, p99, no targets,
/// no verdict. Used by Pass 8.9's per-subsystem rows
/// (`sim`, `net_tick`, `snapshot_encode`, `lagcomp_rewind`,
/// `other`) which are reported, not gated — see PROGRESS.md
/// Pass 8.9 "Gates to pin in the verdict table".
///
/// The column widths match `printRow`'s so an informational row
/// lines up visually with a gated row above or below it in the
/// same table.
///
/// CLAUDE rule 5: 10 lines.
pub fn printInfoRow(name: []const u8, median_ns: u64, p99_ns: u64) void {
    const m = fmtNs(median_ns);
    const p = fmtNs(p99_ns);
    reportPrint(
        "  {s:<32} median {d:>6.2} {s:<3}  p99 {d:>6.2} {s:<3}  (info-only)\n",
        .{ name, m.value, m.unit, p.value, p.unit },
    );
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "medianAndP99: single sample is both median and p99" {
    var s = [_]Sample{42};
    const r = medianAndP99(&s);
    try testing.expectEqual(@as(u64, 42), r.median);
    try testing.expectEqual(@as(u64, 42), r.p99);
}

test "medianAndP99: 256 samples — median at index 128, p99 at index 253" {
    var s: [256]Sample = undefined;
    for (&s, 0..) |*v, i| v.* = @intCast(i);
    const r = medianAndP99(&s);
    try testing.expectEqual(@as(u64, 128), r.median);
    try testing.expectEqual(@as(u64, 253), r.p99);
}

test "medianAndP99: unsorted input is sorted in place before reduction" {
    // Same multiset as above but shuffled. The result must match
    // bit-for-bit because the function sorts internally.
    var s: [256]Sample = undefined;
    for (&s, 0..) |*v, i| v.* = @intCast(255 - i); // reverse order
    const r = medianAndP99(&s);
    try testing.expectEqual(@as(u64, 128), r.median);
    try testing.expectEqual(@as(u64, 253), r.p99);
}

test "fmtNs: unit picker boundaries" {
    try testing.expectEqualStrings("ns", fmtNs(999).unit);
    try testing.expectEqualStrings("µs", fmtNs(1_000).unit);
    try testing.expectEqualStrings("µs", fmtNs(999_999).unit);
    try testing.expectEqualStrings("ms", fmtNs(1_000_000).unit);
    try testing.expectEqualStrings("ms", fmtNs(60_000_000).unit);
}

test "fmtNs: value scaling is exact at unit boundaries" {
    try testing.expectEqual(@as(f64, 1.0), fmtNs(1_000).value);
    try testing.expectEqual(@as(f64, 1.0), fmtNs(1_000_000).value);
}

test "printRow returns the verdict: PASS when both targets met, FAIL otherwise" {
    // median + p99 both within target -> PASS (true).
    try testing.expect(printRow("under both", 100, 200, 100, 200));
    // median over target -> FAIL (false).
    try testing.expect(!printRow("median over", 101, 200, 100, 200));
    // p99 over target -> FAIL (false).
    try testing.expect(!printRow("p99 over", 100, 201, 100, 200));
}

test "Verdict: records pass/fail and only fails the gate on a regression" {
    var v: Verdict = .{};
    try testing.expect(!v.anyFailed());

    v.record(true);
    v.record(true);
    try testing.expectEqual(@as(u32, 2), v.rows_gated);
    try testing.expectEqual(@as(u32, 0), v.rows_failed);
    try testing.expect(!v.anyFailed());

    v.record(false);
    try testing.expectEqual(@as(u32, 3), v.rows_gated);
    try testing.expectEqual(@as(u32, 1), v.rows_failed);
    try testing.expect(v.anyFailed());
}
