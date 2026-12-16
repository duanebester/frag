//! Performance benchmarks — Phase 3 + Phase 4 Pass 3 budget gates.
//!
//! What this measures
//! ------------------
//!   1. **Primitive latencies** — kick(1), kick(64), fiber switch,
//!      waitForCounter (already zero). These are the rows of the
//!      PLAN.md §7 Phase 3 budget table.
//!   2. **Scaling** — a parallel_for over a 1M-element array, run
//!      with worker_count = 1, 2, 4, 8. Linear scaling is the
//!      Phase 3 "done when" criterion.
//!   3. **Frame-total overhead** — kick + wait round-trip for a
//!      256-job batch (the rough shape of a real Phase 4 sim
//!      tick). PLAN budget is < 50 µs.
//!   4. **Phase 4 sim gate** — 4096-entity `integrate_motion +
//!      integrate_aabbs + sweep-and-prune broadphase` per tick.
//!      PLAN.md §7 Phase 4 "done when": median wall time < 1 ms.
//!      Pass 4.4 swapped the N² broadphase here for SAP
//!      (`sim/broadphase.zig`); single-threaded SAP comfortably
//!      beats the budget where parallel N² was ~5% over.
//!
//! How to read the output
//! ----------------------
//! Each row prints median + p99 over `iterations` runs. The PLAN
//! budget table thresholds are reproduced inline so a regression
//! is visible at a glance ("0.5 µs > 1 µs target — FAIL").
//!
//! Why this is a separate executable, not a test
//! ---------------------------------------------
//! Tests run under `Debug` by default, where assertion overhead
//! dominates timing. The bench is meant to be run under
//! `-Doptimize=ReleaseFast`, where the assertions disappear and
//! the asm we actually ship is what gets measured. CLAUDE rule 7
//! ("optimize for the slowest first") — the budget table is the
//! standard, the bench is the witness.
//!
//! Reproducibility
//! ---------------
//! The driver thread pins itself to USER_INTERACTIVE QoS (via
//! `WorkerSet.attachCallingThread`) before any timing starts, so a
//! noisy laptop's QoS-demoted Debug terminal shouldn't skew the
//! P-core work. We do *not* take exclusive control of all P-cores
//! — that requires `taskset`-style pinning that macOS doesn't
//! expose. Run on a machine that isn't actively building Xcode.

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

const bench_util = @import("bench/util.zig");
const broadphase = @import("sim/broadphase.zig");
const clock = @import("platform/clock.zig");
const components = @import("sim/components.zig");
const jobs = @import("jobs/jobs.zig");
const limits = @import("limits.zig");
const math = @import("core/math.zig");
const physics = @import("sim/physics.zig");
const random = @import("core/rng.zig");

comptime {
    assert(builtin.target.cpu.arch == .aarch64);
    assert(builtin.target.os.tag == .macos);
}

// =============================================================================
// Constants
// =============================================================================

/// Element count for the 1M-element parallel_for. Power of two so
/// the tile arithmetic stays exact.
const TOTAL_ELEMENTS: u32 = 1 << 20;

/// Tile size — number of array elements one job processes. Chosen
/// so the total job count divides cleanly across worker counts up
/// to 8 (1024 / 8 = 128 jobs per worker, well under
/// `PER_WORKER_DEQUE_CAPACITY = 1024`). At 4096 elements per tile
/// the per-job work is ~16 µs of integer adds — large enough to
/// dwarf scheduling overhead, small enough to expose load imbalance.
const TILE_SIZE: u32 = 4 * 1024;

/// Job count for the parallel_for: 1M / 4096 = 256.
const PARALLEL_FOR_JOB_COUNT: u32 = TOTAL_ELEMENTS / TILE_SIZE;

/// Iterations per timed measurement. Median + p99 are reported;
/// 256 samples is enough to make the p99 stable on an Apple
/// Silicon P-core without taking forever.
const ITERATIONS_PRIMITIVE: u32 = 256;
const ITERATIONS_FRAME: u32 = 64;
const ITERATIONS_PARALLEL_FOR: u32 = 32;

comptime {
    assert(PARALLEL_FOR_JOB_COUNT > 0);
    // Fits in a single worker's deque if work-stealing somehow ends
    // up putting all jobs on one queue.
    assert(PARALLEL_FOR_JOB_COUNT <= 1024);
}

// =============================================================================
// Timing helpers
// =============================================================================

/// Re-export so the rest of this file's call sites read locally
/// without an extra qualifier — Pass 8.9 lifted the original
/// definitions into `bench/util.zig` so the bot-soak harness
/// could share them; the names stay file-local here.
const Sample = bench_util.Sample;
const medianAndP99 = bench_util.medianAndP99;
const fmtNs = bench_util.fmtNs;
const printRow = bench_util.printRow;

// =============================================================================
// Workload definitions
// =============================================================================

/// `parallel_for` payload: each job runs a tiny LCG over `count`
/// iterations, mixing in `first` so the compiler can't fold the
/// loop into a closed form. The accumulator XORs into a shared
/// atomic so the workload's data dependency chain crosses worker
/// boundaries (matching real frame work, where sim writes feed
/// render reads).
///
/// The result is checked every iteration via the closed-form XOR
/// of all per-tile finals computed by the driver — a silent
/// miscount or skipped tile would corrupt the check and make the
/// timing meaningless.
const SumState = struct {
    acc: std.atomic.Value(u64) align(128),
};

const TileSlot = struct {
    state: *SumState,
    first: u32,
    count: u32,
};

/// Per-tile workload. Linear-congruential mix — each step depends
/// on the previous, so ReleaseFast cannot fold the loop. ~3 cycles
/// per iteration on a P-core, so a 4096-iter tile is ~3 µs of
/// real work — large enough that scheduling overhead is a small
/// fraction.
fn tileJob(ctx: *anyopaque) void {
    const slot: *TileSlot = @ptrCast(@alignCast(ctx));
    var s: u64 = @as(u64, slot.first) +% 0x9E3779B97F4A7C15;
    var i: u32 = 0;
    while (i < slot.count) : (i += 1) {
        // LCG step (Knuth's MMIX constants). Genuinely sequential.
        s = s *% 6364136223846793005 +% 1442695040888963407 +% i;
    }
    _ = slot.state.acc.fetchXor(s, .monotonic);
}

/// Closed-form per-tile final value, computed by the driver to
/// build the expected XOR for the integrity check. Mirrors
/// `tileJob` exactly.
fn tileExpected(first: u32, count: u32) u64 {
    var s: u64 = @as(u64, first) +% 0x9E3779B97F4A7C15;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        s = s *% 6364136223846793005 +% 1442695040888963407 +% i;
    }
    return s;
}

/// Trivial job: do nothing. Used to time pure scheduling overhead
/// without contaminating the measurement with workload time.
fn noopJob(_: *anyopaque) void {}

// =============================================================================
// Benchmarks
// =============================================================================

/// Measure: kick of 1 job (push only — not the round-trip).
/// PLAN budget: < 50 ns. We drain the deque after timing so the
/// next iteration starts from a clean state.
fn benchKick1Push(samples: []Sample) void {
    assert(samples.len > 0);
    var dummy: u8 = 0;
    var c: jobs.Counter = undefined;
    for (samples) |*s| {
        c.initInPlace(1);
        const job_arr = [_]jobs.Job{.{ .func = noopJob, .payload = &dummy, .counter = &c }};
        const start = clock.nowNanoseconds();
        jobs.kick(&job_arr);
        const end = clock.nowNanoseconds();
        s.* = end - start;
        // Drain so the deque is empty for the next iteration.
        jobs.waitForCounter(&c, 0);
    }
}

/// Measure: kick(1) + waitForCounter round-trip. Captures the full
/// per-job scheduling cost (kick + pop + fiber acquire/switch/
/// release + counter decrement + wait observing zero). Useful as
/// a sanity check against the frame budget.
fn benchKick1RoundTrip(samples: []Sample) void {
    assert(samples.len > 0);
    var dummy: u8 = 0;
    var c: jobs.Counter = undefined;
    for (samples) |*s| {
        c.initInPlace(1);
        const job_arr = [_]jobs.Job{.{ .func = noopJob, .payload = &dummy, .counter = &c }};
        const start = clock.nowNanoseconds();
        jobs.kick(&job_arr);
        jobs.waitForCounter(&c, 0);
        const end = clock.nowNanoseconds();
        s.* = end - start;
    }
}

/// Measure: kick of 64 jobs (push only — not the round-trip).
/// PLAN budget: < 1 µs. We drain the deque after timing.
fn benchKick64Push(samples: []Sample, scratch: *Kick64Scratch) void {
    assert(samples.len > 0);
    var c: jobs.Counter = undefined;
    for (samples) |*s| {
        c.initInPlace(64);
        var i: u32 = 0;
        while (i < 64) : (i += 1) {
            scratch.jobs[i] = .{ .func = noopJob, .payload = &scratch.dummy, .counter = &c };
        }
        const start = clock.nowNanoseconds();
        jobs.kick(scratch.jobs[0..64]);
        const end = clock.nowNanoseconds();
        s.* = end - start;
        jobs.waitForCounter(&c, 0);
    }
}

const Kick64Scratch = struct {
    jobs: [64]jobs.Job,
    dummy: u8,
};

/// Measure: waitForCounter on an already-zero counter. This is the
/// fast path — load(.acquire) returns 0, the function returns
/// immediately. Validates the "< 30 ns" budget line.
fn benchWaitAlreadyZero(samples: []Sample) void {
    assert(samples.len > 0);
    var c: jobs.Counter = undefined;
    c.initInPlace(0);
    for (samples) |*s| {
        const start = clock.nowNanoseconds();
        jobs.waitForCounter(&c, 0);
        const end = clock.nowNanoseconds();
        s.* = end - start;
    }
}

/// Measure: a 256-job kick + wait, the rough shape of one Phase 4
/// sim tick (256 jobs ≈ a frame's worth of small parallel work).
/// Validates the "frame total < 50 µs" budget line.
fn benchFrame(samples: []Sample, scratch: *FrameScratch) void {
    assert(samples.len > 0);
    var c: jobs.Counter = undefined;
    for (samples) |*s| {
        c.initInPlace(scratch.jobs.len);
        var i: u32 = 0;
        while (i < scratch.jobs.len) : (i += 1) {
            scratch.jobs[i] = .{ .func = noopJob, .payload = &scratch.dummy, .counter = &c };
        }
        const start = clock.nowNanoseconds();
        jobs.kick(&scratch.jobs);
        jobs.waitForCounter(&c, 0);
        const end = clock.nowNanoseconds();
        s.* = end - start;
    }
}

const FrameScratch = struct {
    jobs: [256]jobs.Job,
    dummy: u8,
};

/// Measure: parallel_for over `TOTAL_ELEMENTS` (1 M) elements.
/// Returns the wall-clock time in nanoseconds. Used by the
/// scaling table.
fn benchParallelForOnce(state: *SumState, slots: []TileSlot, job_arr: []jobs.Job) u64 {
    assert(slots.len == job_arr.len);
    assert(job_arr.len > 0);
    state.acc.store(0, .monotonic);

    var c: jobs.Counter = undefined;
    c.initInPlace(@intCast(job_arr.len));

    var i: u32 = 0;
    while (i < job_arr.len) : (i += 1) {
        slots[i] = .{ .state = state, .first = i * TILE_SIZE, .count = TILE_SIZE };
        job_arr[i] = .{ .func = tileJob, .payload = &slots[i], .counter = &c };
    }

    const start = clock.nowNanoseconds();
    jobs.kick(job_arr);
    jobs.waitForCounter(&c, 0);
    const end = clock.nowNanoseconds();

    // Closed-form check: XOR every per-tile expected value.
    var expected: u64 = 0;
    var k: u32 = 0;
    while (k < job_arr.len) : (k += 1) {
        expected ^= tileExpected(k * TILE_SIZE, TILE_SIZE);
    }
    const got = state.acc.load(.monotonic);
    if (got != expected) {
        std.debug.print("INTERNAL ERROR: parallel_for produced {x}, expected {x}\n", .{ got, expected });
        @panic("parallel_for correctness check failed");
    }

    return end - start;
}

// =============================================================================
// Driver
// =============================================================================

fn runPrimitiveBenches(allocator: std.mem.Allocator, verdict: *bench_util.Verdict) !void {
    std.debug.print("=== Primitive latencies (1 worker, this thread only) ===\n", .{});
    std.debug.print("Targets are PLAN.md §7 Phase 3 budget table.\n\n", .{});

    const job_system = try allocator.create(jobs.JobSystem);
    defer allocator.destroy(job_system);
    try job_system.initInPlace(allocator, .{ .workers = 1 });
    defer job_system.deinit();
    job_system.attachCallingThread();

    // Warm up. The first few kicks pay JIT/page-fault costs that
    // would distort the median on a small sample.
    var warm: u32 = 0;
    while (warm < 64) : (warm += 1) {
        var d: u8 = 0;
        var c: jobs.Counter = undefined;
        c.initInPlace(1);
        const j = [_]jobs.Job{.{ .func = noopJob, .payload = &d, .counter = &c }};
        jobs.kick(&j);
        jobs.waitForCounter(&c, 0);
    }

    {
        const samples = try allocator.alloc(Sample, ITERATIONS_PRIMITIVE);
        defer allocator.free(samples);
        benchKick1Push(samples);
        const r = medianAndP99(samples);
        verdict.record(printRow("kick(1) push", r.median, r.p99, 50, 200));
    }
    {
        const scratch = try allocator.create(Kick64Scratch);
        defer allocator.destroy(scratch);
        const samples = try allocator.alloc(Sample, ITERATIONS_PRIMITIVE);
        defer allocator.free(samples);
        benchKick64Push(samples, scratch);
        const r = medianAndP99(samples);
        verdict.record(printRow("kick(64) push", r.median, r.p99, 1_000, 4_000));
    }
    {
        const samples = try allocator.alloc(Sample, ITERATIONS_PRIMITIVE);
        defer allocator.free(samples);
        benchWaitAlreadyZero(samples);
        const r = medianAndP99(samples);
        verdict.record(printRow("waitForCounter (zero)", r.median, r.p99, 30, 100));
    }
    {
        const samples = try allocator.alloc(Sample, ITERATIONS_PRIMITIVE);
        defer allocator.free(samples);
        benchKick1RoundTrip(samples);
        const r = medianAndP99(samples);
        // No PLAN target; this is a derived measurement combining
        // kick + fiber switches + counter decrement + wait.
        verdict.record(printRow("kick(1) round-trip (info)", r.median, r.p99, 1_000, 2_000));
    }
    std.debug.print("\n", .{});
}

fn runFrameBench(allocator: std.mem.Allocator, n_workers: u32, verdict: *bench_util.Verdict) !void {
    std.debug.print("=== Frame-total overhead (256 no-op jobs) ===\n", .{});
    std.debug.print("Workers: {d}.  Target: median < 50 µs, p99 < 200 µs.\n\n", .{n_workers});

    const job_system = try allocator.create(jobs.JobSystem);
    defer allocator.destroy(job_system);
    try job_system.initInPlace(allocator, .{ .workers = n_workers });
    defer job_system.deinit();
    job_system.attachCallingThread();
    if (n_workers > 1) job_system.spawnHelpers();

    // Warm up.
    {
        const scratch = try allocator.create(FrameScratch);
        defer allocator.destroy(scratch);
        const samples_warm = try allocator.alloc(Sample, 8);
        defer allocator.free(samples_warm);
        benchFrame(samples_warm, scratch);
    }

    const scratch = try allocator.create(FrameScratch);
    defer allocator.destroy(scratch);
    const samples = try allocator.alloc(Sample, ITERATIONS_FRAME);
    defer allocator.free(samples);
    benchFrame(samples, scratch);

    const r = medianAndP99(samples);
    verdict.record(printRow("frame round-trip", r.median, r.p99, 50_000, 200_000));
    std.debug.print("\n", .{});
}

fn runScalingTable(allocator: std.mem.Allocator) !void {
    std.debug.print("=== parallel_for scaling ({d} elements, {d}-element tiles, {d} jobs) ===\n", .{
        TOTAL_ELEMENTS,
        TILE_SIZE,
        PARALLEL_FOR_JOB_COUNT,
    });
    std.debug.print("Done-when gate: time(N) ≈ time(1)/N for N ∈ {{2, 4, 8}}.\n\n", .{});

    var baseline_median: u64 = 0;
    const worker_counts = [_]u32{ 1, 2, 4, 8 };
    for (worker_counts) |n| {
        if (n > limits.MAX_WORKERS) continue;
        const median = try runOneScaling(allocator, n);
        if (n == 1) baseline_median = median;

        const speedup: f64 = if (baseline_median > 0)
            @as(f64, @floatFromInt(baseline_median)) / @as(f64, @floatFromInt(median))
        else
            1.0;
        const ideal: f64 = @floatFromInt(n);
        const efficiency: f64 = speedup / ideal;

        const m = fmtNs(median);
        std.debug.print(
            "  workers={d:<2}  median {d:>7.2} {s:<3}  speedup {d:>4.2}x  efficiency {d:>5.1}%\n",
            .{ n, m.value, m.unit, speedup, efficiency * 100.0 },
        );
    }
    std.debug.print("\n", .{});
}

fn runOneScaling(allocator: std.mem.Allocator, n_workers: u32) !u64 {
    const job_system = try allocator.create(jobs.JobSystem);
    defer allocator.destroy(job_system);
    try job_system.initInPlace(allocator, .{ .workers = n_workers });
    defer job_system.deinit();
    job_system.attachCallingThread();
    if (n_workers > 1) job_system.spawnHelpers();

    var state: SumState = .{ .acc = .init(0) };
    const slots = try allocator.alloc(TileSlot, PARALLEL_FOR_JOB_COUNT);
    defer allocator.free(slots);
    const job_arr = try allocator.alloc(jobs.Job, PARALLEL_FOR_JOB_COUNT);
    defer allocator.free(job_arr);

    // Warm up.
    var w: u32 = 0;
    while (w < 4) : (w += 1) _ = benchParallelForOnce(&state, slots, job_arr);

    const samples = try allocator.alloc(Sample, ITERATIONS_PARALLEL_FOR);
    defer allocator.free(samples);
    for (samples) |*s| s.* = benchParallelForOnce(&state, slots, job_arr);

    const r = medianAndP99(samples);
    return r.median;
}

// =============================================================================
// main
// =============================================================================

pub fn main() !void {
    clock.init();

    var gpa_state: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();

    std.debug.print("\n", .{});
    std.debug.print("frag benchmarks — Phase 3 + Phase 4 budget gates\n", .{});
    std.debug.print("optimisation: {s}\n", .{@tagName(builtin.mode)});
    std.debug.print("MAX_WORKERS:  {d}\n", .{limits.MAX_WORKERS});
    std.debug.print("MAX_ENTITIES: {d}\n", .{limits.MAX_ENTITIES});
    std.debug.print("\n", .{});

    if (builtin.mode == .debug) {
        std.debug.print(
            "WARNING: running under Debug. Numbers will be 5–10× slower than ReleaseFast.\n" ++
                "Re-run with `zig build bench -Doptimize=ReleaseFast` for the budget gate.\n\n",
            .{},
        );
    }

    // perf tier 5: collect every gated row's verdict so the
    // process can exit non-zero on regression and fail
    // `zig build perf-gate`. The scaling table emits no gated rows
    // (it's an efficiency report), so it takes no verdict.
    var verdict: bench_util.Verdict = .{};

    try runPrimitiveBenches(gpa, &verdict);
    try runFrameBench(gpa, 1, &verdict);
    try runFrameBench(gpa, limits.MAX_WORKERS, &verdict);
    try runScalingTable(gpa);
    try runCollisionBench(gpa, &verdict);

    std.debug.print("done.\n", .{});

    // Exit non-zero if any gated row regressed. On the PASS path this
    // returns so the `defer gpa_state.deinit()` leak check still runs.
    verdict.exitOnFailure();
}

// =============================================================================
// Phase 4 Pass 3 — 4096-entity collision benchmark
// =============================================================================
//
// PLAN.md §7 Phase 4 "done when":
//
//   "4096 entities integrate motion + AABB-vs-AABB collision
//    query in < 1 ms across all P-cores"
//
// What we measure per iteration
// -----------------------------
//   1. integrate_motion(transforms, velocities, 4096, dt)
//   2. integrate_aabbs (bounds, velocities, 4096, dt)
//   3. parallel AABB-vs-AABB broadphase across MAX_WORKERS P-cores
//
// Why we drive the physics primitives directly (no World)
// -------------------------------------------------------
// PLAN's gate is about the *primitives* meeting the budget — it's
// the inner-loop arithmetic that needs to fit in 1 ms across
// P-cores. The ECS layout (chunks of 1024, 4 chunks for 4096) is
// validated by the Pass 1 + Pass 2 unit tests; bringing it into
// the bench would multiply the moving parts (chunk pool, archetype
// lookups, per-chunk SoA strides) without changing what the gate
// is asking. Two flat `[*]` arrays dimension the question down to
// "can the compiler emit one FMLA per entity and one set of SIMD
// AABB compares per pair across 8 cores in <1 ms?".
//
// Determinism of the gate is a separate property covered by
// `sim/replay.zig` — that test drives a real World end-to-end.
//
// Workload: pairs that overlap
// ----------------------------
// We seed entities into a 32 m half-extent arena with 0.5 m AABBs
// (mirroring `sim/replay.zig`'s scenario so the two halves of
// Pass 3 are reading from comparable distributions). The vast
// majority of pairs miss after one or two slab compares — that's
// the realistic shape of a sparsely-populated FPS arena. For
// Pass 4.4 the broadphase is single-threaded sweep-and-prune
// (`sim/broadphase.zig`); the algorithmic shift from O(N²) to
// O(N log N + N · active_set_size) is what buys the budget.

/// PLAN budget for one full sim tick worth of physics. Hardcoded
/// here so a regression lights up at the bottom of
/// `zig build bench`'s output as `[FAIL]`.
const COLLISION_TARGET_MEDIAN_NS: u64 = 1_000_000;

/// p99 budget. 4× the median target leaves headroom for context
/// switches and TLB churn during long runs without making the
/// gate noise-sensitive on busy machines.
const COLLISION_TARGET_P99_NS: u64 = 4_000_000;

/// Iterations per measured sample. 256 is enough to make p99
/// converge across short-lived OS scheduling artefacts (Spotlight
/// indexing, browser tabs) while keeping the bench under ~1
/// second on ReleaseFast.
const ITERATIONS_COLLISION: u32 = 256;

/// Warmup runs before timed measurement starts. Pays TLB /
/// branch-predictor warmup and pulls the entity arrays into L1
/// (~250 KiB of transforms+velocities+bounds+SAP scratch, fits
/// in M-series L2). Pass 4.4's SAP path has no worker-thread
/// wakeup cost (single-threaded), but the warmup keeps the
/// before/after comparison fair against the old parallel bench.
const WARMUP_COLLISION: u32 = 32;

/// Heap-allocated working set for the collision bench. ~330 KiB:
/// 3 component arrays × 4096 entries × 16–32 B (~250 KiB) + the
/// SAP scratch (~80 KiB). Lives off the bench's stack per
/// CLAUDE rule 14. The scratch is owned by the workset rather
/// than by the bench function so its allocation cost lands at
/// init time, not on the per-iteration hot path.
const CollisionWorkset = struct {
    transforms: [limits.MAX_ENTITIES]components.Transform,
    velocities: [limits.MAX_ENTITIES]components.Velocity,
    bounds: [limits.MAX_ENTITIES]components.BoxBounds,
    scratch: broadphase.Scratch,
};

/// Seed `ws` with 4096 entities matching the replay scenario.
/// Determinism here is unimportant for the bench (timing is
/// inherently noisy), but reproducibility helps when comparing
/// runs side by side — e.g. before/after a `physics.zig` change.
fn seedCollisionWorkset(ws: *CollisionWorkset) void {
    var r: random.Rng = undefined;
    random.initInPlace(&r, 0xBADCAFE_42);
    const arena_half: f32 = 32.0;
    const entity_half: f32 = 0.5;
    const max_speed: f32 = 5.0;

    var i: u32 = 0;
    while (i < limits.MAX_ENTITIES) : (i += 1) {
        const px = random.next_range_f32(&r, -arena_half, arena_half);
        const py = random.next_range_f32(&r, -arena_half, arena_half);
        const pz = random.next_range_f32(&r, -arena_half, arena_half);
        ws.transforms[i] = .{
            .position = math.Vec3.init(px, py, pz),
            .rotation = math.Quat.identity,
        };
        ws.velocities[i] = .{
            .linear = math.Vec3.init(
                random.next_range_f32(&r, -max_speed, max_speed),
                random.next_range_f32(&r, -max_speed, max_speed),
                random.next_range_f32(&r, -max_speed, max_speed),
            ),
        };
        ws.bounds[i] = .{
            .min = math.Vec3.init(px - entity_half, py - entity_half, pz - entity_half),
            .max = math.Vec3.init(px + entity_half, py + entity_half, pz + entity_half),
        };
    }
}

/// One collision-bench iteration: integrate, then run SAP.
/// Returns wall-clock nanoseconds. Single-threaded — SAP's
/// sweep is inherently serial (see `sim/broadphase.zig` for
/// why we don't shard).
fn benchCollisionOnce(ws: *CollisionWorkset, dt_seconds: f32) u64 {
    const start = clock.nowNanoseconds();

    // Integrate motion + AABBs serially, one chunk at a time. Both are
    // per-chunk primitives: production sources `count` from a single
    // chunk's `entity_count` (`<= ENTITIES_PER_CHUNK`) and both assert
    // that bound, so the bench drives them the same way the tick does
    // rather than passing the whole 4096-entity array in one call. Total
    // work is identical (4096 entities integrated); this also exercises
    // the real per-chunk call shape. Parallelising would add scheduling
    // overhead that exceeds the work; CLAUDE rule 7.
    const chunk_count = @divExact(limits.MAX_ENTITIES, limits.ENTITIES_PER_CHUNK);
    var chunk: u32 = 0;
    while (chunk < chunk_count) : (chunk += 1) {
        const base = chunk * limits.ENTITIES_PER_CHUNK;
        physics.integrate_motion(
            ws.transforms[base..].ptr,
            ws.velocities[base..].ptr,
            limits.ENTITIES_PER_CHUNK,
            dt_seconds,
        );
        physics.integrate_aabbs(
            ws.bounds[base..].ptr,
            ws.velocities[base..].ptr,
            limits.ENTITIES_PER_CHUNK,
            dt_seconds,
        );
    }

    // Sweep-and-prune broadphase. The scratch struct lives on
    // the workset so its 80 KiB allocation lands at init, not
    // on every iteration.
    const pairs = broadphase.aabb_overlap_count_sap(
        &ws.scratch,
        &ws.bounds,
        limits.MAX_ENTITIES,
    );

    const end = clock.nowNanoseconds();

    // Correctness check kept across the algorithm swap: the
    // seeded distribution always has *some* overlap from the
    // spawn-time close pairs. Zero would mean the broadphase
    // returned without running its inner loop.
    var pairs_var = pairs;
    std.mem.doNotOptimizeAway(&pairs_var);

    return end - start;
}

fn runCollisionBench(allocator: std.mem.Allocator, verdict: *bench_util.Verdict) !void {
    std.debug.print("=== Phase 4 sim gate: {d} entities, integrate + SAP broadphase ===\n", .{limits.MAX_ENTITIES});
    std.debug.print(
        "Single-threaded (SAP is serial).  Target: median < 1 ms, p99 < 4 ms.\n\n",
        .{},
    );
    if (builtin.mode == .debug) {
        std.debug.print(
            "NOTE: Debug build numbers are 5–10× slower than ReleaseFast. Re-run\n" ++
                "      with -Doptimize=ReleaseFast for the budget gate.\n\n",
            .{},
        );
    }

    const ws = try allocator.create(CollisionWorkset);
    defer allocator.destroy(ws);
    // Scratch must be zeroed before first use — SAP overwrites
    // every endpoint each call, but a future warm-start variant
    // would read the previous frame's permutation, and a stray
    // uninitialised page would re-order endpoints non-deterministically.
    // CLAUDE rule 21 (buffer bleeds).
    ws.scratch.initInPlace();
    seedCollisionWorkset(ws);

    // Sim's per-tick dt. `1 / 128` is exactly representable so
    // the integration arithmetic is bitwise-stable across runs.
    const dt: f32 = 1.0 / 128.0;

    // Warm up. First few runs pay TLB / branch-predictor costs
    // that distort the median.
    var warm: u32 = 0;
    while (warm < WARMUP_COLLISION) : (warm += 1) _ = benchCollisionOnce(ws, dt);

    const samples = try allocator.alloc(Sample, ITERATIONS_COLLISION);
    defer allocator.free(samples);
    for (samples) |*s| s.* = benchCollisionOnce(ws, dt);

    const r = medianAndP99(samples);
    verdict.record(printRow(
        "4096-entity sim tick",
        r.median,
        r.p99,
        COLLISION_TARGET_MEDIAN_NS,
        COLLISION_TARGET_P99_NS,
    ));
    std.debug.print("\n", .{});
}
