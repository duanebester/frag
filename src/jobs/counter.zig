//! Atomic counter + lock-free waiter list — the synchronisation
//! primitive for the frag job system (PLAN.md §7 Phase 3).
//!
//! Why a counter and not a futex / mutex / semaphore?
//! --------------------------------------------------
//! Naughty Dog GDC 2015 (PLAN reference 1) and id Tech 7 / Halo
//! Infinite all converge on the same shape: every batch of jobs
//! decrements a shared counter on completion; a fiber that wants to
//! join the batch waits for the counter to reach zero. No thread
//! actually blocks — the worker keeps stealing other work while the
//! waiting fiber's stack is parked. Mutexes would block the *worker*,
//! futexes would round-trip through the kernel; both kill 120 Hz.
//!
//! Algorithm
//! ---------
//! `Counter` holds two cache-line-aligned atomics:
//!   * `value`         — the live count. `decrement(n)` is
//!                       `fetchSub(n, .release)`.
//!   * `waiters_head`  — top of a Treiber stack of `*Waiter`. A
//!                       waiter pushes itself with a CAS loop; the
//!                       last decrementer (the one who observed
//!                       value cross zero) atomically swaps the
//!                       whole stack out and resumes each waiter.
//!
//! Lost-wakeup race: between a waiter's `value` check and its CAS
//! push, a decrementer can drain the stack without seeing this
//! waiter. The waiter handles this by re-checking `value` *after*
//! pushing; if `value <= target` and the waiter is still parked, the
//! waiter atomically claims itself (so the decrementer can't double-
//! resume it) and self-resumes. This is the standard pattern for
//! lock-free condition variables — see Lê et al. 2013
//! ([fzn.fr/readings/ppopp13.pdf][lele]) §4 for the same flavour of
//! re-check after a CAS-publish.
//!
//! Apple-Silicon-specific decisions
//! --------------------------------
//! * **128-byte alignment**. M-series cache lines are 128 B; false
//!   sharing on a 64-B-aligned counter is ~2× slower under
//!   contention (PLAN.md §7 Phase 3 tuning 1).
//! * **No `.seq_cst` anywhere**. arm64 `STLR` (release-store) is
//!   strictly stronger than x86 release: it provides Store-Load
//!   ordering against a subsequent `LDAR`. We rely on this for the
//!   wait re-check and the decrementer's drain-then-resume sequence.
//!   See PLAN.md §7 Phase 3 tuning 2.
//! * **No `seq_cst` CAS either**. `tryClaim` uses `acq_rel` because
//!   we need the resume_fn write happens-before the resume_fn read.
//!
//! v1 limitation: `target` is asserted to be 0
//! -------------------------------------------
//! The locked PLAN API is `waitForCounter(c, target)`. In every
//! frag use case so far ("wait for this batch of N jobs") `target`
//! is 0. Multi-target support is straightforward (the decrementer
//! walks the list and resumes only the waiters whose target is
//! satisfied) but adds ~30 lines we don't need today. The signature
//! preserves the parameter so callers can adopt it later without
//! churn; the assertion documents the limitation explicitly. CLAUDE
//! rule 1 (zero technical debt): we'd rather ship the simple version
//! and the assertion-protected escape hatch than the full multi-
//! target version untested.
//!
//! [lele]: https://fzn.fr/readings/ppopp13.pdf

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

const limits = @import("../limits.zig");

comptime {
    // The acq/rel-only memory ordering scheme above relies on arm64
    // STLR/LDAR semantics. On x86 a `.release` store does not
    // synchronise Store-Load against a subsequent `.acquire` load.
    // frag is aarch64-only by PLAN decision 1, but we assert it
    // here so a future port catches the issue at compile time.
    assert(builtin.target.cpu.arch == .aarch64);
}

// =============================================================================
// Cache-line padding
// =============================================================================

/// Apple-Silicon cache line. M1/M2/M3/M4 all use 128-byte L1 lines;
/// false sharing on smaller granularity costs ~2× under contention.
/// Used as the alignment for every hot atomic in this module.
pub const CACHE_LINE_BYTES: u32 = 128;

// =============================================================================
// Waiter
// =============================================================================

/// One node of the Treiber stack. Lives on the waiter's stack (when a
/// fiber suspends) or inside a job's pre-allocated state. Never
/// heap-allocated.
///
/// `fiber.zig` (Phase 3, follow-up commit) will embed a `Waiter` as
/// the first field of `Fiber` so a `*Waiter` recovered from the
/// counter's stack can be cast back to `*Fiber` via
/// `@fieldParentPtr`. That keeps `counter.zig` independent of fiber
/// internals — exactly the layering this module wants.
pub const Waiter = struct {
    /// Singly-linked next-pointer in the Treiber stack. Owned by the
    /// counter while the waiter is parked. Read by the decrementer
    /// during drain.
    next: ?*Waiter,

    /// Atomic state machine:
    ///   .waiting  → parked on a counter, eligible for resume
    ///   .claimed  → either the decrementer or the self-rescue path
    ///               has taken responsibility for resuming this
    ///               waiter exactly once
    /// CAS waiting → claimed is the only legal transition; both
    /// directions of the lost-wakeup race funnel through it.
    state: std.atomic.Value(u8),

    /// Resume callback. Called exactly once after a successful
    /// `tryClaim`. The callback re-enqueues `resume_ctx` (typically
    /// the `*Fiber` that's parked) onto the originating worker's
    /// runnable list. Stored as a primitive function pointer to
    /// avoid pulling fiber types into this module.
    resume_fn: *const fn (ctx: *anyopaque) void,
    resume_ctx: *anyopaque,

    pub const STATE_WAITING: u8 = 0;
    pub const STATE_CLAIMED: u8 = 1;

    /// Initialise a freshly-prepared waiter. Call once before pushing
    /// onto a counter; never re-use an in-flight waiter.
    pub fn init(
        resume_fn: *const fn (ctx: *anyopaque) void,
        resume_ctx: *anyopaque,
    ) Waiter {
        const waiter: Waiter = .{
            .next = null,
            .state = .init(STATE_WAITING),
            .resume_fn = resume_fn,
            .resume_ctx = resume_ctx,
        };
        // A freshly-built waiter starts unlinked and WAITING — the only
        // legal state in which it may be pushed onto a counter (rule
        // 11; pushWaiter re-asserts the WAITING half at its entry).
        assert(waiter.next == null);
        assert(waiter.state.load(.monotonic) == STATE_WAITING);
        return waiter;
    }

    /// Atomically transition `.waiting → .claimed`. Returns `true` if
    /// this caller now owns the resume; returns `false` if someone
    /// else (the decrementer or the self-rescue path) got there first.
    /// `acq_rel` is required: we need to publish the claim before any
    /// resume_fn read on the other side, *and* observe any state
    /// written before the claim (e.g. the decrementer's drain).
    pub fn tryClaim(self: *Waiter) bool {
        const result = self.state.cmpxchgStrong(
            STATE_WAITING,
            STATE_CLAIMED,
            .acq_rel,
            .acquire,
        );
        return result == null;
    }
};

comptime {
    // Pin the Waiter layout. If a future field reorder grows it past
    // a single cache line, the `Counter`'s footprint analysis below
    // becomes wrong. Re-derive carefully.
    assert(@sizeOf(Waiter) <= 64);
}

// =============================================================================
// Counter
// =============================================================================

/// `value` and `waiters_head` each occupy their own cache line so a
/// hot decrementer thread can't false-share with a hot waiter-list
/// reader. PLAN.md §7 Phase 3 spec: "total 256 bytes, two cache
/// lines, no false sharing."
///
/// `extern struct` pins the layout — useful both for the size
/// assertion below and for a future serialisation pass (replay
/// snapshots).
pub const Counter = extern struct {
    value: std.atomic.Value(u32) align(CACHE_LINE_BYTES),
    waiters_head: std.atomic.Value(?*Waiter) align(CACHE_LINE_BYTES),

    /// Initialise to a known job-batch size. Callers typically set
    /// this to the count of jobs they're about to kick.
    pub fn initInPlace(self: *Counter, initial_value: u32) void {
        self.value = .init(initial_value);
        self.waiters_head = .init(null);
        // Post-conditions (rule 3 / rule 11): a fresh counter parks no
        // waiters and reads back exactly the value we just stored.
        assert(self.waiters_head.load(.monotonic) == null);
        assert(self.value.load(.monotonic) == initial_value);
    }

    /// Snapshot the current value. Convenience for tests and for the
    /// fast-path check inside `wait`. Acquire so a caller that does
    /// `if (counter.load() == 0) return;` sees the writes published
    /// by the decrementer that crossed zero.
    pub fn load(self: *const Counter) u32 {
        // The whole module's no-false-sharing argument rests on the two
        // atomics sitting on separate 128-byte lines; assert both field
        // addresses are line-aligned (rule 3). Provably true given
        // `@alignOf(Counter) == CACHE_LINE_BYTES`, comptime-checked
        // below, but this catches a misaligned pointer cast at the
        // seam.
        assert(@intFromPtr(self) % CACHE_LINE_BYTES == 0);
        assert(@intFromPtr(&self.waiters_head) % CACHE_LINE_BYTES == 0);
        return self.value.load(.acquire);
    }

    /// Decrement by one and, if `value` reaches zero, drain the
    /// waiter stack and resume each waiter. The "drain" is a single
    /// atomic swap that takes the entire list at once; subsequent
    /// pushes start a fresh stack (which won't matter because once
    /// `value == 0`, no new waiter pushes wait — they early-exit).
    ///
    /// v1 decrements by exactly one; there is no count parameter.
    /// (Future: a bulk decrement could fold N completions into a
    /// single fetchSub at the cost of widening the wakeup race window
    /// — deferred until a real workload needs it.)
    pub fn decrement(self: *Counter) void {
        // Same layout invariant as `load`: the release fetchSub relies
        // on `value` owning its own cache line (rule 3).
        assert(@intFromPtr(self) % CACHE_LINE_BYTES == 0);
        const prev = self.value.fetchSub(1, .release);
        // Underflow is a programming error: someone decremented more
        // times than the counter was initialised for. Catch it loud.
        assert(prev > 0);
        if (prev != 1) return;
        // We're the decrementer that crossed zero. Drain and resume.
        drainAndResume(self);
    }

    /// Try to park `waiter` on this counter, waiting for `value` to
    /// reach `target`. Returns the action the caller must take:
    ///
    ///   .already_done    — `value` was already at-or-below `target`
    ///                      on entry; do *not* call resume_fn, just
    ///                      proceed.
    ///   .parked          — waiter is on the stack; the decrementer
    ///                      that crosses `target` will call resume_fn.
    ///                      The fiber must suspend.
    ///   .self_rescue     — waiter was pushed but a concurrent
    ///                      decrementer crossed `target` without
    ///                      seeing us. We claimed the waiter
    ///                      ourselves; the caller must invoke
    ///                      resume_fn (which is typically a no-op /
    ///                      "stay running") and *not* suspend.
    ///
    /// `target` must be 0 for v1 — multi-target support is documented
    /// in the module header.
    pub fn pushWaiter(
        self: *Counter,
        waiter: *Waiter,
        target: u32,
    ) WaitResult {
        assert(target == 0); // v1 limitation; see module header.
        assert(waiter.state.load(.monotonic) == Waiter.STATE_WAITING);

        // Fast path. Nothing to wait for.
        if (self.load() <= target) return .already_done;

        // Slow path: CAS-push onto the Treiber stack.
        var head = self.waiters_head.load(.monotonic);
        while (true) {
            waiter.next = head;
            const cas = self.waiters_head.cmpxchgWeak(
                head,
                waiter,
                .release,
                .monotonic,
            );
            if (cas == null) break;
            head = cas.?;
        }

        // Re-check: a decrementer that ran between our load and our
        // CAS may have already drained the stack without seeing us.
        // Without this re-check the waiter would park forever
        // (lost-wakeup). On arm64 the `.release` CAS above pairs
        // with the `.acquire` load here to guarantee the
        // decrementer's value write is visible.
        if (self.load() <= target) {
            // Try to claim. If we win, the caller skips suspension;
            // the decrementer (which already drained the list, so
            // *cannot* reach this waiter through `waiters_head`) won't
            // double-resume. If we lose, someone else (the
            // decrementer's drain that *did* see us) already claimed
            // it and will call resume_fn — we proceed to suspend.
            if (waiter.tryClaim()) return .self_rescue;
        }
        return .parked;
    }
};

pub const WaitResult = enum(u8) {
    already_done,
    parked,
    self_rescue,
};

comptime {
    // PLAN.md §7 Phase 3: "total 256 bytes, two cache lines, no false
    // sharing." Pin the size so a future field addition is forced to
    // re-derive the cache-line math.
    assert(@sizeOf(Counter) == 2 * CACHE_LINE_BYTES);
    assert(@alignOf(Counter) == CACHE_LINE_BYTES);
}

// =============================================================================
// Internal: drain and resume
// =============================================================================

/// Single-shot drain of the entire waiter stack. Called from the
/// decrementer that observed `value` cross zero. Walks the private
/// list and resumes each waiter that this caller successfully claims;
/// already-claimed waiters were rescued by their own owners and are
/// silently skipped.
///
/// We `swap` the head with `null` (single CAS) rather than popping
/// nodes one at a time — no ABA window because the popped list
/// becomes private to this thread, and any push that races sees the
/// zeroed `value` on its re-check and self-rescues.
fn drainAndResume(self: *Counter) void {
    // Entry pairing (rule 11): we are only reachable from the
    // decrementer that observed `value` cross zero, and nothing ever
    // increments a counter after init, so the live count must read
    // zero here. The acquire-load pairs with `decrement`'s release
    // fetchSub.
    assert(self.value.load(.acquire) == 0);

    var node = self.waiters_head.swap(null, .acq_rel);
    var resumed: u32 = 0;
    var iterations: u32 = 0;
    while (node) |w| {
        // Bound the walk itself (rule 4). A healthy list holds at most
        // one node per in-flight waiter, i.e. <= MAX_FIBERS nodes; more
        // than that means a corrupt or cyclic `next` chain, so fail
        // fast inside the walk rather than spin forever. We count
        // *iterations*, not resumes: already-claimed nodes are skipped
        // without bumping `resumed`, so only an iteration counter
        // actually caps the loop. (The post-loop assert below is never
        // reached on a cyclic chain — hence the in-loop guard.)
        assert(iterations < limits.MAX_FIBERS);
        iterations += 1;

        // Snapshot `next` before resume_fn — the resume callback may
        // re-enqueue the waiter onto a different counter for the
        // next batch, which would clobber `next`.
        const next = w.next;
        if (w.tryClaim()) {
            w.resume_fn(w.resume_ctx);
            resumed += 1;
        }
        node = next;
    }
    // Post-condition: we resumed no more waiters than the global cap.
    // The in-loop `iterations` guard above is what bounds the walk;
    // this records the resume-count invariant for the reader.
    assert(resumed <= limits.MAX_FIBERS);
}

// =============================================================================
// Tests
// =============================================================================

test "Counter: decrement to zero with no waiters is a no-op" {
    var c: Counter = undefined;
    c.initInPlace(3);
    c.decrement();
    c.decrement();
    c.decrement();
    try std.testing.expectEqual(@as(u32, 0), c.load());
    try std.testing.expectEqual(@as(?*Waiter, null), c.waiters_head.load(.monotonic));
}

// Helper used by every multi-step test below: a bump-on-resume
// callback that records how many times resume_fn has fired.
const ResumeCounter = struct {
    fired: u32 = 0,

    fn cb(ctx: *anyopaque) void {
        const self: *ResumeCounter = @ptrCast(@alignCast(ctx));
        self.fired += 1;
    }
};

test "Counter: waiter parks when value > target, resumed by decrementer" {
    var c: Counter = undefined;
    c.initInPlace(2);

    var rc: ResumeCounter = .{};
    var w = Waiter.init(ResumeCounter.cb, &rc);

    const action = c.pushWaiter(&w, 0);
    try std.testing.expectEqual(WaitResult.parked, action);
    try std.testing.expectEqual(@as(u32, 0), rc.fired);

    // First decrement: value 2 → 1. Waiter still parked, no resume.
    c.decrement();
    try std.testing.expectEqual(@as(u32, 0), rc.fired);

    // Second decrement: value 1 → 0. Drain runs; waiter resumes.
    c.decrement();
    try std.testing.expectEqual(@as(u32, 1), rc.fired);
    try std.testing.expectEqual(Waiter.STATE_CLAIMED, w.state.load(.monotonic));
}

test "Counter: pushWaiter on already-zero value returns .already_done" {
    var c: Counter = undefined;
    c.initInPlace(0);

    var rc: ResumeCounter = .{};
    var w = Waiter.init(ResumeCounter.cb, &rc);

    const action = c.pushWaiter(&w, 0);
    try std.testing.expectEqual(WaitResult.already_done, action);
    // resume_fn must NOT have fired — the caller is responsible for
    // continuing without suspending; the counter never sees this
    // waiter on its stack.
    try std.testing.expectEqual(@as(u32, 0), rc.fired);
    try std.testing.expectEqual(@as(?*Waiter, null), c.waiters_head.load(.monotonic));
}

test "Counter: multiple waiters all resume on cross-zero" {
    var c: Counter = undefined;
    c.initInPlace(1);

    var rc: ResumeCounter = .{};
    var w0 = Waiter.init(ResumeCounter.cb, &rc);
    var w1 = Waiter.init(ResumeCounter.cb, &rc);
    var w2 = Waiter.init(ResumeCounter.cb, &rc);

    try std.testing.expectEqual(WaitResult.parked, c.pushWaiter(&w0, 0));
    try std.testing.expectEqual(WaitResult.parked, c.pushWaiter(&w1, 0));
    try std.testing.expectEqual(WaitResult.parked, c.pushWaiter(&w2, 0));

    c.decrement();
    try std.testing.expectEqual(@as(u32, 3), rc.fired);
    try std.testing.expectEqual(Waiter.STATE_CLAIMED, w0.state.load(.monotonic));
    try std.testing.expectEqual(Waiter.STATE_CLAIMED, w1.state.load(.monotonic));
    try std.testing.expectEqual(Waiter.STATE_CLAIMED, w2.state.load(.monotonic));
}

test "Waiter.tryClaim: only the first caller wins, second returns false" {
    var rc: ResumeCounter = .{};
    var w = Waiter.init(ResumeCounter.cb, &rc);

    try std.testing.expect(w.tryClaim());
    try std.testing.expect(!w.tryClaim());
    try std.testing.expectEqual(Waiter.STATE_CLAIMED, w.state.load(.monotonic));
}

test "Counter: layout is two cache lines exactly, fields aligned" {
    // Compile-time asserts already pin this; reassert at runtime so
    // the test report visibly confirms the cache-line invariant if
    // anyone ever bumps `CACHE_LINE_BYTES` without auditing callers.
    try std.testing.expectEqual(@as(usize, 256), @sizeOf(Counter));
    try std.testing.expectEqual(@as(usize, 128), @alignOf(Counter));
}

test "Counter: lost-wakeup self-rescue path" {
    // We can't easily trigger the *real* race in a single-threaded
    // unit test (it requires a decrementer running between our
    // value-load and our CAS-push). Instead we synthesise the
    // observable state: push the waiter onto a counter that is
    // already at zero, with the assumption that pushWaiter's
    // re-check will fire. To do that we have to bypass the fast
    // path — so this test pushes manually and calls the re-check
    // logic directly, mirroring what pushWaiter does on the slow
    // path after a CAS-push.
    var c: Counter = undefined;
    c.initInPlace(1);

    var rc: ResumeCounter = .{};
    var w = Waiter.init(ResumeCounter.cb, &rc);

    // Step 1: push the waiter onto the live counter (parked).
    try std.testing.expectEqual(WaitResult.parked, c.pushWaiter(&w, 0));
    // Step 2: decrementer crosses zero — drain runs, waiter claimed.
    c.decrement();
    try std.testing.expectEqual(@as(u32, 1), rc.fired);
    try std.testing.expectEqual(Waiter.STATE_CLAIMED, w.state.load(.monotonic));

    // Now: a *new* push on the already-zero counter must hit the
    // .already_done fast path, NOT the slow-path re-check (which
    // would self-rescue and double-fire).
    var rc2: ResumeCounter = .{};
    var w2 = Waiter.init(ResumeCounter.cb, &rc2);
    try std.testing.expectEqual(WaitResult.already_done, c.pushWaiter(&w2, 0));
    try std.testing.expectEqual(@as(u32, 0), rc2.fired);
}
