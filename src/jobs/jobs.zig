//! Public surface of the frag job system — Phase 3 (PLAN.md §7).
//!
//! What's exported here, and only here, is the **locked** API that
//! the rest of the engine is allowed to depend on. Internals
//! (Counter's Treiber stack, the deque's index encoding, the
//! fiber asm trampoline, P-core detection) live in their own
//! files and are not re-exported.
//!
//! This module is also the gate for "is the job system started?"
//! — `init`/`deinit` are the engine-side entry points; sim and
//! render code touches `kick` / `waitForCounter` only.
//!
//! Locked surface
//! --------------
//!   * `Counter`              — synchronisation primitive
//!   * `Job`                  — `{ func, payload, counter }`
//!   * `kick(jobs: []const Job) void`
//!   * `waitForCounter(c: *Counter, target: u32) void`
//!   * `JobSystem`            — engine-owned instance (Pools + WorkerSet)
//!
//! What's *deliberately* not exported
//! ----------------------------------
//!   * `Worker`, `WorkerSet`, `Pools` — internal storage. The
//!     engine creates a `JobSystem` and the rest of the code reaches
//!     `kick` / `waitForCounter` through this module's free
//!     functions.
//!   * `Fiber`, `Context`, `Switch`, `contextSwitch` — fiber
//!     primitives. PLAN §7 Phase 3 explicitly says
//!     "kick / waitForCounter is the API. Anything fancier hides
//!     allocation or control flow (rule 6)."
//!   * Deque internals — Chase–Lev is the worker's private
//!     concurrency primitive.
//!
//! Engine integration
//! ------------------
//! The engine wires the job system like this:
//!
//! ```zig
//! const jobs = @import("jobs/jobs.zig");
//!
//! // At engine init (after gpa is set up):
//! var js: *jobs.JobSystem = try gpa.create(jobs.JobSystem);
//! try js.initInPlace(gpa, .{ .workers = 8 });
//! js.attachCallingThread();
//! js.spawnHelpers();
//!
//! // Per-frame, anywhere on a worker thread:
//! var counter: jobs.Counter = undefined;
//! counter.initInPlace(my_jobs.len);
//! jobs.kick(my_jobs);
//! jobs.waitForCounter(&counter, 0);
//!
//! // At engine teardown:
//! js.shutdown();
//! gpa.destroy(js);
//! ```
//!
//! `JobSystem` owns the heap-allocated `Pools` (30 MiB of fiber
//! stacks) inline-by-pointer and a heap-allocated `WorkerSet`
//! (~256 KiB of deques + bookkeeping). It does **not** touch the
//! gpa on the frame/tick path — every per-frame call walks
//! pre-allocated state, satisfying CLAUDE rule 2. The gpa is used
//! only by `initInPlace` (the one-shot setup) and `deinit`
//! (teardown, which `destroy`s the two allocations).

const std = @import("std");
const assert = std.debug.assert;

const counters = @import("counter.zig");
const fibers = @import("fiber.zig");
const worker_set = @import("workers.zig");

// =============================================================================
// Locked re-exports
// =============================================================================

/// Atomic counter + waiter list. See `counter.zig` for the algorithm.
pub const Counter = counters.Counter;

/// One job: a function pointer + opaque payload + optional counter.
/// See `workers.zig` for layout.
pub const Job = worker_set.Job;

/// Kick N jobs onto the calling worker's deque. Lock-free.
pub const kick = worker_set.kick;

/// Park until counter reaches `target` (must be 0 in v1). The
/// calling thread keeps draining work while waiting.
pub const waitForCounter = worker_set.waitForCounter;

// =============================================================================
// JobSystem — engine-side handle
// =============================================================================

/// Configuration for the job system. `workers` is the *requested*
/// upper bound; the system caps at `MAX_WORKERS` and at the detected
/// P-core count, taking the minimum. Pass `MAX_WORKERS` to mean
/// "use as many as the machine has."
pub const Config = struct {
    workers: u32 = @import("../limits.zig").MAX_WORKERS,
};

/// Engine-owned instance. Holds the fiber pool, the worker set, and
/// the gpa it allocated them with (for clean teardown). One per
/// engine in v1 — the design doesn't require a singleton, but no
/// caller has a use for two.
///
/// The struct itself is small — it's a couple of pointers — but
/// `Pools` (30 MiB) and `WorkerSet` (~256 KiB) are heap-allocated by
/// `initInPlace`, satisfying CLAUDE rule 14 ("heap-allocate structs
/// > 50 KiB"). Call `initInPlace` from the engine's one-shot setup
/// pass while the gpa is still allowed.
pub const JobSystem = struct {
    pools: *fibers.Pools,
    workers: *worker_set.WorkerSet,
    /// Stored so `deinit` can free its own state. Engine-owned;
    /// JobSystem doesn't reach for it after init.
    gpa: std.mem.Allocator,
    /// Whether the calling thread has been attached as worker[0].
    /// `true` after `attachCallingThread()`, `false` after
    /// `shutdown()`. Used by `deinit` to decide whether teardown
    /// must run shutdown first.
    attached: bool,

    /// Allocate `Pools` and `WorkerSet`, initialise both. After
    /// this returns, no helpers are running yet — the caller must
    /// follow up with `attachCallingThread()` and (optionally,
    /// for >1-worker setups) `spawnHelpers()`.
    pub fn initInPlace(
        self: *JobSystem,
        gpa: std.mem.Allocator,
        cfg: Config,
    ) !void {
        assert(cfg.workers > 0);

        const pools = try gpa.create(fibers.Pools);
        errdefer gpa.destroy(pools);
        pools.initInPlace();

        const ws = try gpa.create(worker_set.WorkerSet);
        errdefer gpa.destroy(ws);
        ws.initInPlace(pools, cfg.workers);

        self.pools = pools;
        self.workers = ws;
        self.gpa = gpa;
        self.attached = false;

        // Paired post-condition (rule 11): the handle is wired but no
        // thread is attached yet — the caller must follow up with
        // `attachCallingThread`.
        assert(self.attached == false);
        assert(self.pools == pools);
    }

    /// Attach the calling thread as worker[0]. Must be called once
    /// per JobSystem, before any kick/waitForCounter.
    pub fn attachCallingThread(self: *JobSystem) void {
        assert(!self.attached);
        self.workers.attachCallingThread();
        self.attached = true;
    }

    /// Spawn helper pthreads for workers 1..N-1. Spins until every
    /// helper is in its steal loop, so the next kick has all
    /// workers ready.
    pub fn spawnHelpers(self: *JobSystem) void {
        assert(self.attached);
        self.workers.spawnHelpers();
    }

    /// Stop helpers and join them. After this returns, the calling
    /// thread is detached and the JobSystem holds no live OS
    /// resources beyond its allocations.
    pub fn shutdown(self: *JobSystem) void {
        assert(self.attached);
        self.workers.shutdown();
        self.attached = false;
    }

    /// Free `Pools` and `WorkerSet`. Must be the last thing called
    /// on this JobSystem; if the caller forgot to `shutdown()`,
    /// we do it for them so a panicking test still tears down
    /// cleanly.
    pub fn deinit(self: *JobSystem) void {
        if (self.attached) self.shutdown();
        self.gpa.destroy(self.workers);
        self.gpa.destroy(self.pools);
    }
};

// =============================================================================
// Tests
// =============================================================================
//
// Most tests live in the leaf modules (counter / deque / fiber /
// workers); this module's tests focus on the JobSystem lifecycle
// because that's the only behaviour added here.

const testing = std.testing;

test "JobSystem: init/attach/shutdown/deinit cycle leaks nothing" {
    const js = try testing.allocator.create(JobSystem);
    defer testing.allocator.destroy(js);

    try js.initInPlace(testing.allocator, .{ .workers = 1 });
    js.attachCallingThread();
    // No spawnHelpers — single-worker mode is a valid configuration.
    js.shutdown();
    js.deinit();
}

test "JobSystem: deinit forwards to shutdown if caller forgot" {
    // Models "test panicked mid-flight" cleanup. The JobSystem must
    // not leak its pthreads even if the caller never explicitly
    // calls `shutdown`.
    const js = try testing.allocator.create(JobSystem);
    defer testing.allocator.destroy(js);

    try js.initInPlace(testing.allocator, .{ .workers = 2 });
    js.attachCallingThread();
    js.spawnHelpers();

    // No explicit shutdown; deinit must run it for us.
    js.deinit();
}

test "JobSystem: full kick + wait round-trip via the locked API" {
    // Exercise the surface the rest of the engine sees. Behavioural
    // overlap with workers.zig's parallel-sum test is intentional —
    // this is the public shape, and we want to know it doesn't
    // regress under refactors.
    const js = try testing.allocator.create(JobSystem);
    defer testing.allocator.destroy(js);

    try js.initInPlace(testing.allocator, .{ .workers = 4 });
    defer js.deinit();
    js.attachCallingThread();
    js.spawnHelpers();

    const Slot = struct { acc: *std.atomic.Value(u64), v: u64 };
    const Cb = struct {
        fn run(ctx: *anyopaque) void {
            const s: *Slot = @ptrCast(@alignCast(ctx));
            _ = s.acc.fetchAdd(s.v, .monotonic);
        }
    };

    const n: u32 = 32;
    var acc: std.atomic.Value(u64) = .init(0);
    var slots: [n]Slot = undefined;
    var the_jobs: [n]Job = undefined;
    var c: Counter = undefined;
    c.initInPlace(n);

    var i: u32 = 0;
    while (i < n) : (i += 1) {
        slots[i] = .{ .acc = &acc, .v = i + 1 };
        the_jobs[i] = .{ .func = Cb.run, .payload = &slots[i], .counter = &c };
    }
    kick(&the_jobs);
    waitForCounter(&c, 0);

    // Sum 1..32 = 32*33/2 = 528.
    try testing.expectEqual(@as(u64, n * (n + 1) / 2), acc.load(.monotonic));
}
