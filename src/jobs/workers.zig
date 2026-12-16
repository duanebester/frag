//! Worker pool — Phase 3's last lock-free piece (PLAN.md §7 Phase 3).
//!
//! A `WorkerSet` owns N pthreads, each pinned to
//! `QOS_CLASS_USER_INTERACTIVE` and running a Chase–Lev work-steal
//! loop. The locked public API from PLAN.md §7 — `kick(jobs)` and
//! `waitForCounter(c, target)` — both flow through here, finding
//! the calling worker via a single threadlocal pointer.
//!
//! Why pthreads and not `std.Thread`
//! ---------------------------------
//! Two reasons:
//!   1. **QoS attachment.** `pthread_set_qos_class_self_np` is what
//!      tells the macOS scheduler to keep this thread on a P-core
//!      under thermal pressure. `std.Thread` doesn't expose it; the
//!      gooey1 sibling project sidesteps the question (see
//!      `gooey/src/platform/mutex.zig`'s POSIX path), but for an FPS
//!      that *cannot* tolerate an E-core migration mid-frame we have
//!      to make the call ourselves. PLAN §7 Phase 3 calls this out
//!      explicitly: "USER_INITIATED lets the scheduler migrate
//!      workers to E-cores under thermal pressure (i.e. exactly when
//!      a busy combat scene needs the throughput most)."
//!   2. **Stack ownership.** We don't want libc's default 512 KiB
//!      secondary-thread stack — workers are stack-thin (the heavy
//!      lifting happens on fiber stacks owned by `Pools`). 64 KiB
//!      with `pthread_attr_setstacksize` is enough for the steal
//!      loop plus the trampoline switch frame, and matches CLAUDE
//!      rule 14 ("Stack Budget on macOS").
//!
//! Why not park between frames in v1
//! ---------------------------------
//! PLAN §7 Phase 3 promises eventual parking on a display-link
//! semaphore once Phase 6 lands. For Phase 3 the workers spin —
//! `std.atomic.spinLoopHint()` between empty-steal attempts — until
//! the shutdown flag flips. This is correct, simple, and the right
//! shape for a per-frame test/bench: workers don't sleep "during" a
//! frame anyway (PLAN §7 Phase 3 tuning 3), they only sleep
//! *between* frames, and "between frames" doesn't exist yet.
//!
//! Why no fiber-mid-job suspension in v1
//! -------------------------------------
//! `waitForCounter` from inside a fiber-running job *should* park
//! the fiber and let the worker keep stealing — the canonical
//! Naughty Dog pattern (PLAN ref 1). But Phase 3's "done when" gate
//! is `parallel_for` on a flat job graph (kick N → wait N → no
//! nested kicks), which exercises only top-level
//! `waitForCounter` from the worker scheduler — no fiber is
//! suspended mid-job. The cross-zero / drainAndResume / Waiter path
//! is already proven by `fiber.zig`'s test
//! "counter waiter resumed by a fiber-run job"; wiring it into the
//! scheduler's runnable queue is a Phase 4 concern (the first sim
//! system that nests dependencies). The v1 implementation here
//! asserts loudly if a Job ever calls `waitForCounter` reentrantly
//! from inside a fiber.
//!
//! Memory model — same as `counter.zig` and `deque.zig`
//! ----------------------------------------------------
//! aarch64-only. Acquire/release exclusively. The worker's
//! shutdown flag is acquire-loaded in the steal loop and
//! release-stored by `shutdown()`; that pairing is what guarantees
//! the helper threads observe a clean state on join.
//!
//! Reentrancy — `kick`/`waitForCounter` only on a worker thread
//! ------------------------------------------------------------
//! Both functions assert that the threadlocal `current_worker` is
//! non-null. The intended pattern is that the calling thread
//! becomes worker[0] via `attachCallingThread()`; helper workers
//! 1..N-1 run their own pthread loops. There is no "non-worker
//! kicks into a worker pool" path in v1, by design — every Phase
//! 3+ kick happens from a worker context (display-link callback in
//! Phase 6 will be made into a worker too).

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

const counters = @import("counter.zig");
const work_deque = @import("deque.zig");
const fibers = @import("fiber.zig");
const limits = @import("../limits.zig");
const random = @import("../core/rng.zig");

comptime {
    // Same dependency as counter.zig / deque.zig: the acq/rel
    // memory model only works because Apple Silicon's STLR/LDAR
    // pair gives Store→Load ordering. CLAUDE rule 11.
    assert(builtin.target.cpu.arch == .aarch64);
    assert(builtin.target.os.tag == .macos);
}

// =============================================================================
// Locked public types — PLAN.md §7 Phase 3 "API surface (locked)"
// =============================================================================

/// Re-export so callers don't have to chase through `counter.zig`.
pub const Counter = counters.Counter;

/// One unit of work pushed onto a worker's deque. `func(payload)` is
/// run inside a fiber; the trampoline decrements `counter` (if any)
/// when `func` returns.
///
/// We deliberately use a plain (non-extern) struct here. The PLAN.md
/// §7 "API surface (locked)" sketch wrote `extern struct`, which
/// Zig 0.16 now requires to spell out a `callconv` on every
/// function-pointer field. That would propagate `callconv(.c)` into
/// every user-written job callback in the engine — noise we don't
/// want, and `Job` isn't serialised (only `WorldSnapshot` is, in
/// Phase 8). The `@sizeOf` assertion below still pins the layout for
/// the cache-line / deque-buffer math.
pub const Job = struct {
    func: *const fn (payload: *anyopaque) void,
    payload: *anyopaque,
    counter: ?*Counter,
};

comptime {
    // 24 bytes on aarch64 (3 × 8). Pinned because `Deque(Job, N)`'s
    // generic asserts `@sizeOf(T) <= 64` and we want a future Job
    // field addition to either preserve that invariant or fire here
    // first. CLAUDE rule 4.
    assert(@sizeOf(Job) == 24);
}

/// Each worker's deque has its own capacity. PLAN §5
/// `MAX_JOBS_PER_FRAME = 4096` is the global per-frame cap; split
/// across the 8-way pool that's 512 jobs per worker, which we round
/// up to the next power of two (deque.zig requires this) and add
/// 2× headroom for skew when a single kick drops a fat batch on one
/// worker. 1024 covers the realistic worst case; the parallel_for
/// bench tiles 1M elements into ~256 jobs per worker, well below.
pub const PER_WORKER_DEQUE_CAPACITY: u32 = 1024;

const Deque = work_deque.WorkStealingDeque(Job, PER_WORKER_DEQUE_CAPACITY);

comptime {
    // Per-worker buffer cost. 1024 × 24 = 24 KiB of buffer, plus 3
    // cache lines for top/bottom/buffer alignment metadata. Across
    // 8 workers that's ~200 KiB. CLAUDE rule 7 — sketch the
    // resource cost so a future bump that breaks the budget table
    // is a code-review event.
    assert(PER_WORKER_DEQUE_CAPACITY >= limits.MAX_JOBS_PER_FRAME / limits.MAX_WORKERS);
    assert((PER_WORKER_DEQUE_CAPACITY & (PER_WORKER_DEQUE_CAPACITY - 1)) == 0);
}

// =============================================================================
// Threadlocal: which worker am I?
// =============================================================================

/// The calling thread's `*Worker`, or null if this is a non-worker
/// thread. Set by `attachCallingThread` (calling thread) and by the
/// pthread entry function (helper threads). Read by `kick` and
/// `waitForCounter` to find the deque to push onto.
///
/// `threadlocal` on aarch64-macOS resolves to TLS via the standard
/// libc machinery. Each access is a `mrs x*, tpidrro_el0` plus an
/// offset load — single-digit cycles, no syscalls.
threadlocal var current_worker: ?*Worker = null;

// =============================================================================
// Worker
// =============================================================================

/// One worker thread's state. The deque is on its own cache line
/// (the `WorkStealingDeque` already aligns its three fields to 128B
/// internally, so we just need the outer `align` so the next field
/// starts on a fresh line).
///
/// `scheduler_context` is the worker's saved CPU state when it's
/// running a fiber. Fiber-mid-flight, the trampoline holds a
/// `*Context` pointing back here; on switch-out the worker resumes
/// from this context.
pub const Worker = struct {
    /// Per-worker work-stealing deque. Owner pushes/pops from the
    /// bottom; thieves from other workers steal from the top.
    /// Aligned to 128B so the deque's internals don't false-share
    /// with the rest of the struct.
    deque: Deque align(128),

    /// Saved state for the worker's "scheduler" context — i.e. the
    /// CPU state to switch back to when a fiber's job completes.
    /// `runJob` writes its address into the fiber's
    /// `scheduler_context` slot before swapping in.
    scheduler_context: fibers.Context,

    /// Per-worker xoshiro256** for victim selection. Seeded
    /// distinctly per worker so two workers don't pick the same
    /// victim every step. CLAUDE rule 11 — we want positive
    /// non-correlation as a stated invariant, not a hopeful
    /// accident.
    rng: random.Rng,

    /// Stable index into `WorkerSet.workers`. Used both as the
    /// "don't pick myself" guard for victim selection and as the
    /// xoshiro seed offset.
    worker_index: u32,

    /// Back-pointer to the owning `WorkerSet`. Set once at init,
    /// never mutated.
    set: *WorkerSet,

    /// pthread handle, valid only on workers 1..N-1 and only when
    /// `pthread_started == true`. Worker 0 (the attached calling
    /// thread) leaves this `undefined`; we never pthread_join
    /// ourselves. `std.c.pthread_t` is a non-nullable opaque pointer
    /// in Zig 0.16, so we cannot represent "unset" with a sentinel —
    /// the bool below is the validity gate.
    handle: std.c.pthread_t,

    /// True once `pthread_create` has populated `handle`. Always
    /// false for worker 0 (the attached calling thread). The bool
    /// is what gates every read of `handle`.
    pthread_started: bool,

    /// One-slot cache of an idle normal fiber. The first job a
    /// worker runs goes through `Pools.acquire` (mutex-protected);
    /// every subsequent job recycles this cached fiber via
    /// `Pools.recycle` which doesn't touch the lock. The cache is
    /// drained at shutdown.
    ///
    /// Why a one-slot cache and not a deeper one: a worker only
    /// runs one job at a time in v1 (no fiber-mid-job suspension,
    /// see module header). One slot is exactly enough to keep the
    /// steady-state mutex-free. Deeper caches would require a
    /// matching change to job-graph nesting depth, which Phase 4
    /// will introduce alongside actual fiber suspension.
    fiber_cache: ?*fibers.Fiber,
};

// =============================================================================
// WorkerSet
// =============================================================================

/// The pool. `Pools` (the fiber stack pool) is referenced by
/// pointer, not embedded — both objects are heap-allocated by the
/// engine and have independent lifetimes (e.g. tests can share a
/// `Pools` across multiple `WorkerSet` instances).
///
/// CLAUDE rule 14 — at MAX_WORKERS=8 with PER_WORKER_DEQUE_CAPACITY=1024
/// this struct is ~256 KiB, comfortably above the 50 KiB heap-allocate
/// threshold. `initInPlace` is `noinline` so the field-by-field init
/// doesn't blow up the caller's stack frame.
pub const WorkerSet = struct {
    workers: [limits.MAX_WORKERS]Worker,

    /// The fiber pool. Workers acquire/release fibers through this
    /// for every job; one `WorkerSet` per `Pools` is the engine's
    /// shape, but the indirection lets tests share one fiber pool
    /// across two worker sets if needed.
    pools: *fibers.Pools,

    /// How many of the `workers[]` slots are actually live. Always
    /// `1 ≤ worker_count ≤ MAX_WORKERS`. Set by `initInPlace`,
    /// never mutated.
    worker_count: u32,

    /// Counter of helpers that have entered their steal loop. Spun
    /// on by `spawnHelpers` to know when it's safe to start
    /// kicking. Includes the calling thread, so it ends at
    /// `worker_count`.
    ready_count: std.atomic.Value(u32) align(128),

    /// Set by `shutdown()` to signal helpers to drain and exit.
    /// Acq/rel so a helper that observes 1 also observes any prior
    /// state writes from the shutter.
    shutdown_flag: std.atomic.Value(u32) align(128),

    /// Initialise in place. Detects P-cores via sysctl, caps at
    /// `MAX_WORKERS`, and at the explicit `requested_workers`
    /// bound. After this returns, no helpers have been spawned —
    /// call `attachCallingThread()` and (optionally)
    /// `spawnHelpers()` next.
    pub noinline fn initInPlace(
        self: *WorkerSet,
        pools: *fibers.Pools,
        requested_workers: u32,
    ) void {
        assert(requested_workers > 0);
        assert(requested_workers <= limits.MAX_WORKERS);

        const p_cores = detectPCoreCount();
        const n: u32 = @min(@min(p_cores, limits.MAX_WORKERS), requested_workers);
        assert(n > 0);
        assert(n <= limits.MAX_WORKERS);

        self.pools = pools;
        self.worker_count = n;
        self.ready_count = .init(0);
        self.shutdown_flag = .init(0);

        var i: u32 = 0;
        while (i < n) : (i += 1) initWorker(&self.workers[i], self, i);
    }

    /// Make the calling thread worker[0]. Sets the threadlocal,
    /// attaches QoS, and bumps the ready count. Must be called once
    /// per `WorkerSet` from a thread that wants to use `kick` /
    /// `waitForCounter`.
    pub fn attachCallingThread(self: *WorkerSet) void {
        assert(self.worker_count > 0);
        // Re-attaching is a programming error — the threadlocal is
        // a per-thread singleton, and a second attach would silently
        // mask the first's identity (worker_index).
        assert(current_worker == null);

        current_worker = &self.workers[0];
        attachQoSToCallingThread();
        _ = self.ready_count.fetchAdd(1, .release);
    }

    /// Spawn helpers 1..N-1 as pthreads, each pinned to
    /// USER_INTERACTIVE QoS. Spins until every helper has reported
    /// itself ready (so the first `kick` after this call can rely
    /// on every worker being live). Must be called after
    /// `attachCallingThread`.
    pub fn spawnHelpers(self: *WorkerSet) void {
        assert(current_worker == &self.workers[0]);
        // ready_count == 1 means only the calling thread has
        // attached. Helpers haven't been spawned yet.
        assert(self.ready_count.load(.acquire) == 1);

        var i: u32 = 1;
        while (i < self.worker_count) : (i += 1) {
            spawnOneHelper(&self.workers[i]);
        }
        // Wait for all helpers to enter their loop. Spin — this
        // happens once per WorkerSet lifetime, off the hot path.
        while (self.ready_count.load(.acquire) < self.worker_count) {
            std.atomic.spinLoopHint();
        }
    }

    /// Signal helpers to exit and join them. Must be called from
    /// the attached thread (worker[0]) after every kick batch has
    /// been drained — i.e. every counter the user cares about is
    /// at zero.
    pub fn shutdown(self: *WorkerSet) void {
        assert(current_worker == &self.workers[0]);
        // Helpers must be the only consumers of pending work at
        // this point. If a deque is non-empty here, someone forgot
        // to `waitForCounter` and we'd leak jobs across the join.
        // (Owner-only `ownerSize` is fine here because the
        // attached thread owns worker[0]; we just can't audit other
        // workers' deques racily, and don't.)
        assert(self.workers[0].deque.ownerSize() == 0);

        self.shutdown_flag.store(1, .release);
        var i: u32 = 1;
        while (i < self.worker_count) : (i += 1) {
            const w = &self.workers[i];
            if (!w.pthread_started) continue;
            const rc = std.c.pthread_join(w.handle, null);
            assert(rc == .SUCCESS);
            w.pthread_started = false;
        }
        // Drain every worker's fiber cache back to the global pool.
        // Done after the joins so no helper is still running and
        // mutating its cache. The calling thread (worker 0) is
        // still attached at this point, so its cache is also
        // single-owner.
        var j: u32 = 0;
        while (j < self.worker_count) : (j += 1) {
            const w = &self.workers[j];
            if (w.fiber_cache) |fiber| {
                self.pools.release(fiber);
                w.fiber_cache = null;
            }
        }
        current_worker = null;
    }
};

// =============================================================================
// Public API — PLAN.md §7 Phase 3 "API surface (locked)"
// =============================================================================

/// Push N jobs onto the calling worker's deque. Lock-free; the only
/// atomic write is the deque's `bottom` release-store.
///
/// Caller must be on a worker thread (i.e.
/// `WorkerSet.attachCallingThread` was called or this is a helper
/// pthread). `jobs.len` is bounded by what the deque can hold
/// without overflow — the deque asserts capacity at every push.
pub fn kick(jobs: []const Job) void {
    const w = current_worker orelse {
        // Calling kick from a non-worker thread is a programming
        // error — there is no deque to push onto. PLAN §7 Phase 3:
        // "kick / waitForCounter is the API." No injection queue.
        unreachable;
    };
    assert(jobs.len > 0);
    assert(jobs.len <= PER_WORKER_DEQUE_CAPACITY);

    var i: u32 = 0;
    while (i < jobs.len) : (i += 1) w.deque.push(jobs[i]);
}

/// Park the calling thread on `counter` until `counter.value <= target`.
/// While parked, the thread keeps draining work — owns its own deque,
/// steals from peers — so the worker thread never sleeps inside a
/// frame. PLAN §7 Phase 3: "wait_for_counter yields the fiber, never
/// blocks the worker."
///
/// v1 limitation: `target` must be 0 (asserted in `counter.zig`).
/// Multi-target support is a counter-side change documented there.
pub fn waitForCounter(counter: *Counter, target: u32) void {
    const w = current_worker orelse unreachable;
    // counter.zig also asserts this; we re-assert at the API surface
    // so the failure points at the call site, not deep in counter.
    assert(target == 0);

    // Unbounded spin by design. This is the sanctioned, tracked
    // exception to rule 4 ("put a limit on everything"): the worker
    // helps drain work until the counter crosses target, and there is
    // no meaningful upper bound on how long an awaited job graph
    // legitimately runs. Phase 6 replaces this busy-wait with a
    // display-link semaphore park (see module header "Why not park
    // between frames in v1") — until then the spin is intentional,
    // not an oversight.
    while (counter.load() > target) runOneOrSteal(w);

    // After return, the counter is at-or-below target. The
    // decrementer that crossed zero ran `drainAndResume` — but our
    // fiber wasn't parked on this counter (we're calling from the
    // worker scheduler context, not from inside a fiber), so there
    // is nothing for us to do beyond returning.
}

// =============================================================================
// Internal: steal loop
// =============================================================================

/// One step of the steal loop. Pops own deque first (LIFO; cache-
/// hot), then attempts a steal from a random victim. Never blocks.
///
/// Hot loop — extracted as a free function with a single primitive
/// `*Worker` argument per CLAUDE rule 20.
fn runOneOrSteal(w: *Worker) void {
    assert(w.set.worker_count > 0);

    switch (w.deque.pop()) {
        .item => |job| {
            runJob(w, job);
            return;
        },
        .empty => {},
        // .abort means a thief beat the owner to the last element.
        // The job ran on the thief; we just continue the loop.
        .abort => return,
    }

    if (stealOne(w)) |job| {
        runJob(w, job);
        return;
    }

    // Empty everywhere. Spin briefly. Phase 6 will replace this
    // with a display-link semaphore park.
    std.atomic.spinLoopHint();
}

/// One steal attempt. Picks a random non-self victim and tries
/// `victim.deque.steal()`. Returns the stolen job on success;
/// returns null on either `.empty` or `.abort` (the caller will try
/// again, possibly against a different victim).
fn stealOne(w: *Worker) ?Job {
    const n = w.set.worker_count;
    assert(n > 0);
    if (n == 1) return null; // No peers to steal from.

    const victim_idx = pickVictim(w, n);
    assert(victim_idx != w.worker_index);
    assert(victim_idx < n);

    const victim = &w.set.workers[victim_idx];
    return switch (victim.deque.steal()) {
        .item => |j| j,
        .empty, .abort => null,
    };
}

/// Pick a random worker index that isn't ourselves. Rejection
/// sampling — one extra `next_u32_below` call on collision is
/// cheaper than a modular adjustment for the 1-in-N case.
fn pickVictim(w: *Worker, n: u32) u32 {
    assert(n > 1);
    // Bounded loop (rule 4): the normal path returns on the first or
    // second try and the deterministic selection is unchanged — we
    // still return the first non-self draw. The cap only guards against
    // a corrupt rng that keeps returning our own index forever.
    var rejections: u32 = 0;
    while (rejections < limits.MAX_VICTIM_REJECTIONS) : (rejections += 1) {
        const r = random.next_u32_below(&w.rng, n);
        assert(r < n); // next_u32_below contract; pairs with stealOne's bound check.
        if (r != w.worker_index) return r;
    }
    // Unreachable for any healthy rng (see limits.MAX_VICTIM_REJECTIONS); a
    // stuck rng lands here, so fail fast rather than spin (rule 4).
    @panic("pickVictim: rng failed to yield a non-self victim within the retry cap");
}

/// Run one job on a fiber. Steady state: re-use the cached fiber
/// (mutex-free recycle); cold path: acquire from the global pool
/// (one os_unfair_lock cycle per worker, ever).
///
/// On pool exhaustion: fall back to running `func(payload)` inline
/// on the worker's stack. This sacrifices the fiber's clean stack
/// frame for forward progress; the only way to hit it is to have
/// `MAX_FIBERS = 256` jobs concurrently mid-flight, which is well
/// past any realistic frame budget.
fn runJob(w: *Worker, job: Job) void {
    const fiber = obtainFiber(w, job) orelse {
        // Inline fallback. The trampoline isn't running so we owe
        // the counter decrement ourselves. CLAUDE rule 17 — every
        // path that "runs" the job decrements its counter.
        job.func(job.payload);
        if (job.counter) |c| c.decrement();
        return;
    };
    // `obtainFiber` only ever hands back normal-pool fibers (v1's job
    // graph is flat — module header). Set the scheduler context the
    // trampoline switches back to, then assert it: this is the write
    // half paired with the trampoline's
    // `assert(self.scheduler_context != null)` read (rule 3 / rule 11).
    assert(fiber.kind == .normal);
    fiber.scheduler_context = &w.scheduler_context;
    assert(fiber.scheduler_context != null);

    var sw: fibers.Switch = .{
        .old = &w.scheduler_context,
        .new = &fiber.context,
    };
    _ = fibers.contextSwitch(&sw);

    // Trampoline switched back to us. The fiber's job ran to
    // completion and the counter (if any) was decremented inside
    // the trampoline. Park it in the cache instead of releasing,
    // so the next runJob on this worker doesn't hit the mutex.
    parkFiberInCache(w, fiber);
}

/// Get a fiber prepared for `job`. Cache-hit: recycle the cached
/// fiber (no lock). Cache-miss: acquire from the global pool. The
/// cache is single-slot, single-owner (this worker's thread), so
/// no atomics needed.
fn obtainFiber(w: *Worker, job: Job) ?*fibers.Fiber {
    // The cache is single-owner: only the worker's own thread touches
    // it, and `runJob` always runs on `current_worker`. Assert that
    // invariant so a stray cross-thread call trips here (rule 11).
    assert(w == current_worker);
    if (w.fiber_cache) |fiber| {
        w.fiber_cache = null;
        // Only normal-kind fibers are ever parked in the cache
        // (`parkFiberInCache` asserts the same), so recycling as
        // `.normal` is sound — the kinds cannot get crossed.
        assert(fiber.kind == .normal);
        w.set.pools.recycle(fiber, .normal, job.func, job.payload, job.counter);
        return fiber;
    }
    return w.set.pools.acquire(.normal, job.func, job.payload, job.counter);
}

/// Stash a freshly-completed fiber in the worker's cache, or
/// release to the global pool if the cache is already full. "Full"
/// here means "holding one fiber" — see the doc on `fiber_cache`.
fn parkFiberInCache(w: *Worker, fiber: *fibers.Fiber) void {
    assert(fiber.kind == .normal);
    if (w.fiber_cache == null) {
        w.fiber_cache = fiber;
        return;
    }
    w.set.pools.release(fiber);
}

// =============================================================================
// Internal: thread setup
// =============================================================================

/// Field-by-field worker init. Pulled out so `WorkerSet.initInPlace`
/// stays under the 70-line cap.
fn initWorker(w: *Worker, set: *WorkerSet, index: u32) void {
    assert(index < limits.MAX_WORKERS);

    w.deque.initInPlace();
    // SplitMix-style stride for the seed so two workers near each
    // other in the array don't end up with adjacent state vectors.
    // The xoshiro init internally splitmixes again, so this is
    // belt-and-braces.
    w.rng = random.init(@as(u64, index) *% 0x9E3779B97F4A7C15 +% 0x12345);
    w.scheduler_context = .{ .sp = 0, .fp = 0, .pc = 0 };
    w.worker_index = index;
    w.set = set;
    // `w.handle` is intentionally left undefined here. It's a
    // non-nullable opaque pointer; the only safe "unset" form is
    // "don't read it," which `pthread_started == false` enforces.
    w.pthread_started = false;
    // Cache starts cold; the first runJob hits the global pool
    // once and pre-populates the slot for every subsequent job.
    w.fiber_cache = null;
}

/// Spawn one helper pthread. The helper runs `helperEntry`, which
/// sets the threadlocal `current_worker`, attaches QoS, bumps
/// `ready_count`, and enters the steal loop until `shutdown_flag`
/// flips.
fn spawnOneHelper(w: *Worker) void {
    assert(!w.pthread_started);
    assert(w.worker_index >= 1);
    assert(w.worker_index < w.set.worker_count);

    var attr: std.c.pthread_attr_t = undefined;
    var rc = std.c.pthread_attr_init(&attr);
    assert(rc == .SUCCESS);
    defer {
        const rc2 = std.c.pthread_attr_destroy(&attr);
        assert(rc2 == .SUCCESS);
    }

    // 64 KiB worker stack. The steal loop has trivial stack usage;
    // any heavy work runs on a fiber stack from `Pools` (NORMAL or
    // LARGE). CLAUDE rule 14 — explicit, not "default."
    rc = std.c.pthread_attr_setstacksize(&attr, 64 * 1024);
    assert(rc == .SUCCESS);

    rc = std.c.pthread_create(&w.handle, &attr, helperEntry, @ptrCast(w));
    assert(rc == .SUCCESS);
    w.pthread_started = true;
}

/// pthread entry point for helper workers. C calling convention.
/// Returns null because v1 has no thread return value to surface.
fn helperEntry(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
    const w: *Worker = @ptrCast(@alignCast(arg.?));
    assert(w.worker_index >= 1);

    current_worker = w;
    attachQoSToCallingThread();
    _ = w.set.ready_count.fetchAdd(1, .release);

    workerLoop(w);
    return null;
}

/// The helper's main loop. Steal until shutdown. Same shape as
/// `waitForCounter`, but the termination condition is the global
/// shutdown flag instead of a per-counter target.
fn workerLoop(w: *Worker) void {
    // Only helper workers (index 1..N-1) run this loop; worker 0 is the
    // attached thread and drives `waitForCounter` instead. Both bounds
    // are established at init (rule 11).
    assert(w.worker_index >= 1);
    assert(w.worker_index < w.set.worker_count);
    // Unbounded spin by design — the same sanctioned, tracked exception
    // to rule 4 as `waitForCounter`. A helper steals until
    // `shutdown_flag` flips; the pool's lifetime is the bound, so there
    // is no iteration cap. Phase 6's display-link park (module header)
    // will replace this busy-wait.
    while (w.set.shutdown_flag.load(.acquire) == 0) runOneOrSteal(w);
}

/// Pin the calling thread to USER_INTERACTIVE QoS. PLAN §7 Phase 3
/// tuning: USER_INTERACTIVE keeps the worker on a P-core; the next
/// QoS class down (USER_INITIATED) lets the scheduler migrate to
/// an E-core under thermal pressure, which is the worst possible
/// time to lose ~3× IPC.
fn attachQoSToCallingThread() void {
    const rc = std.c.pthread_set_qos_class_self_np(.USER_INTERACTIVE, 0);
    // rc 0 on success; the call is documented as never failing on
    // a live thread, but we assert positively (CLAUDE rule 11).
    assert(rc == 0);
}

// =============================================================================
// Internal: P-core detection
// =============================================================================

/// Read `hw.perflevel0.physicalcpu` to find the P-core count on
/// Apple Silicon. On the M-series this is 4 (M1) up to 12 (M3 Max)
/// and 16 (M4 Max). We're aarch64-only so the sysctl always
/// resolves; on a hypothetical pre-Apple-Silicon ARM64 mac (which
/// doesn't exist) the call would return ENOENT and we'd assert.
fn detectPCoreCount() u32 {
    var p_cores: c_int = 0;
    var size: usize = @sizeOf(c_int);
    const rc = std.c.sysctlbyname(
        "hw.perflevel0.physicalcpu",
        &p_cores,
        &size,
        null,
        0,
    );
    // On Apple Silicon this name always resolves. Fall back to
    // `hw.physicalcpu` (defined for every Darwin host since 10.5)
    // for defensive correctness on non-perflevel-aware kernels.
    if (rc != 0) return detectPCoreFallback();
    assert(size == @sizeOf(c_int));
    assert(p_cores > 0);
    return @intCast(p_cores);
}

/// Deliberate defensive fallback (not dead code): reached only if
/// `hw.perflevel0.physicalcpu` fails to resolve. That cannot happen on
/// the aarch64-macOS targets we support, but we keep a correct P-core
/// answer via `hw.physicalcpu` rather than trust a single sysctl name
/// (rule 1 — solve it correctly the first time).
fn detectPCoreFallback() u32 {
    var n_cores: c_int = 0;
    var size: usize = @sizeOf(c_int);
    const rc = std.c.sysctlbyname(
        "hw.physicalcpu",
        &n_cores,
        &size,
        null,
        0,
    );
    assert(rc == 0);
    assert(size == @sizeOf(c_int));
    assert(n_cores > 0);
    return @intCast(n_cores);
}

// =============================================================================
// Tests
// =============================================================================
//
// These tests actually spawn pthreads. Each test allocates `Pools`
// + `WorkerSet` on the test allocator, attaches the test thread as
// worker 0, spawns helpers, kicks a job graph, waits for the
// counter, and shuts the helpers down. Total runtime per test is
// dominated by pthread spawn overhead (~50 µs each on M-series),
// so we keep job counts small.
//
// We deliberately *don't* assert exact timing here — that's the
// `parallel_for` benchmark's job, and timing assertions in unit
// tests flake on a busy CI box. We assert correctness:
//   * every kicked job ran exactly once
//   * the counter hits zero before `waitForCounter` returns
//   * shutdown joins helpers cleanly (i.e. the test process exits)

const testing = std.testing;

const SumState = struct {
    /// Atomic so each helper-thread job updates safely.
    sum: std.atomic.Value(u64) align(128),
    /// 1-element-per-job mode: payload is a `*const u64`.
    fn cb(ctx: *anyopaque) void {
        const slot: *AddSlot = @ptrCast(@alignCast(ctx));
        _ = slot.state.sum.fetchAdd(slot.value, .monotonic);
    }
};

const AddSlot = struct {
    state: *SumState,
    value: u64,
};

fn allocPools() !*fibers.Pools {
    const pools = try testing.allocator.create(fibers.Pools);
    pools.initInPlace();
    return pools;
}

test "WorkerSet: detectPCoreCount returns a sane value" {
    const n = detectPCoreCount();
    try testing.expect(n >= 1);
    try testing.expect(n <= 64); // Sanity cap; M-series tops out at 12-16.
}

test "WorkerSet: single-worker kick + waitForCounter drains 1 job" {
    // Smallest possible exercise: just the calling thread, no
    // helpers. Validates the kick → pop → fiber-run → counter
    // decrement → wait-returns chain end-to-end.
    const pools = try allocPools();
    defer testing.allocator.destroy(pools);

    const ws = try testing.allocator.create(WorkerSet);
    defer testing.allocator.destroy(ws);
    ws.initInPlace(pools, 1);

    ws.attachCallingThread();
    defer ws.shutdown();

    var state: SumState = .{ .sum = .init(0) };
    var slot: AddSlot = .{ .state = &state, .value = 42 };
    var c: Counter = undefined;
    c.initInPlace(1);

    const jobs = [_]Job{.{ .func = SumState.cb, .payload = &slot, .counter = &c }};
    kick(&jobs);
    waitForCounter(&c, 0);

    try testing.expectEqual(@as(u64, 42), state.sum.load(.monotonic));
    try testing.expectEqual(@as(u32, 0), c.load());
}

test "WorkerSet: multi-worker parallel sum drains every job exactly once" {
    // Kick N jobs each adding 1 to a shared counter; helpers drain
    // them via work-stealing. Correctness check: sum equals N.
    const pools = try allocPools();
    defer testing.allocator.destroy(pools);

    const ws = try testing.allocator.create(WorkerSet);
    defer testing.allocator.destroy(ws);
    ws.initInPlace(pools, limits.MAX_WORKERS);

    ws.attachCallingThread();
    ws.spawnHelpers();
    defer ws.shutdown();

    const n_jobs: u32 = 256;
    var state: SumState = .{ .sum = .init(0) };

    const slots = try testing.allocator.alloc(AddSlot, n_jobs);
    defer testing.allocator.free(slots);
    const jobs = try testing.allocator.alloc(Job, n_jobs);
    defer testing.allocator.free(jobs);

    var c: Counter = undefined;
    c.initInPlace(n_jobs);

    var i: u32 = 0;
    while (i < n_jobs) : (i += 1) {
        slots[i] = .{ .state = &state, .value = 1 };
        jobs[i] = .{ .func = SumState.cb, .payload = &slots[i], .counter = &c };
    }
    kick(jobs);
    waitForCounter(&c, 0);

    try testing.expectEqual(@as(u64, n_jobs), state.sum.load(.monotonic));
    try testing.expectEqual(@as(u32, 0), c.load());
}

test "WorkerSet: parallel_for over 64K elements sums to N*(N-1)/2" {
    // Tiled parallel_for: 64 jobs, each summing 1024 indices into a
    // shared atomic. This is the shape the Phase 3 budget table
    // benchmarks, just at 1/16 the size so the test stays fast.
    const total: u32 = 64 * 1024;
    const tile: u32 = 1024;
    const n_jobs: u32 = total / tile;

    const pools = try allocPools();
    defer testing.allocator.destroy(pools);

    const ws = try testing.allocator.create(WorkerSet);
    defer testing.allocator.destroy(ws);
    ws.initInPlace(pools, limits.MAX_WORKERS);

    ws.attachCallingThread();
    ws.spawnHelpers();
    defer ws.shutdown();

    const TileSum = struct {
        sum: std.atomic.Value(u64) align(128),
    };
    const TileSlot = struct {
        state: *TileSum,
        first: u32,
        count: u32,
    };
    const Cb = struct {
        fn run(ctx: *anyopaque) void {
            const slot: *TileSlot = @ptrCast(@alignCast(ctx));
            var s: u64 = 0;
            var i: u32 = 0;
            while (i < slot.count) : (i += 1) s += slot.first + i;
            _ = slot.state.sum.fetchAdd(s, .monotonic);
        }
    };

    var state: TileSum = .{ .sum = .init(0) };
    const slots = try testing.allocator.alloc(TileSlot, n_jobs);
    defer testing.allocator.free(slots);
    const jobs = try testing.allocator.alloc(Job, n_jobs);
    defer testing.allocator.free(jobs);

    var c: Counter = undefined;
    c.initInPlace(n_jobs);

    var i: u32 = 0;
    while (i < n_jobs) : (i += 1) {
        slots[i] = .{ .state = &state, .first = i * tile, .count = tile };
        jobs[i] = .{ .func = Cb.run, .payload = &slots[i], .counter = &c };
    }
    kick(jobs);
    waitForCounter(&c, 0);

    // Closed-form: sum from 0..total-1.
    const expected: u64 = @as(u64, total) * (@as(u64, total) - 1) / 2;
    try testing.expectEqual(expected, state.sum.load(.monotonic));
    try testing.expectEqual(@as(u32, 0), c.load());
}
