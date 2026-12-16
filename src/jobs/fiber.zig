//! Stackful fibers for the frag job system (PLAN.md §7 Phase 3,
//! file `jobs/fiber.zig`).
//!
//! What this module owns
//! ---------------------
//! 1. The `Fiber` struct: a `Waiter` (first field, per the design in
//!    `counter.zig`) plus a saved `Context` plus the bookkeeping a
//!    suspended fiber needs to be re-enqueued onto a worker.
//! 2. Two stack pools sized exactly per PLAN.md §7 Phase 3:
//!      * 224 × 64 KiB  =  14 MiB  — sim systems, render-graph passes,
//!        anything that respects CLAUDE rule 6 (no recursion).
//!      * 32 × 512 KiB  =  16 MiB  — reserved for stack-heavy edges
//!        (BVH build, asset bake, debug tooling).
//!    Total 30 MiB, allocated once at init via `Pool.initInPlace`,
//!    never grown. `MAX_FIBERS = 256` (limits.zig) covers both pools;
//!    the split is internal here.
//! 3. The trampoline that delivers a `JobFn(payload)` call onto a
//!    fresh stack and decrements the job's counter on return.
//!
//! What this module deliberately does NOT own
//! ------------------------------------------
//! The arm64 context-switch assembly. `std.Io.fiber.contextSwitch`
//! already implements it (~30 lines of inline asm tested by Zig CI on
//! every release). We import `std.Io.fiber.{Context, Switch,
//! contextSwitch}` and stop there. PLAN.md §7 Phase 3 prescribed "30
//! lines of inline asm" because at the time the standard library did
//! not expose it; 0.16.0 does, so we delete that work. CLAUDE rule
//! 12 reminds us "zero dependencies" excepts the standard library —
//! `std.Io.fiber` is `std`. Cf. `docs/ZIG_0_16_NOTES.md` §1.4.
//!
//! Trampoline shape
//! ----------------
//! The asm primitive in `std.Io.fiber.contextSwitch` only saves and
//! restores `sp`/`fp`/`pc`. To deliver a parameter onto a freshly-
//! initialised stack we use the standard trick (see `std.Io.Dispatch.
//! mainLoopEntry` for the canonical example): pre-load `fp` with the
//! `*Fiber` and have a tiny `callconv(.naked)` shim move it into `x0`
//! before tail-calling a normal `callconv(.c)` Zig function. Total
//! inline asm we own:
//!
//!     mov x0, fp        // x0 = first arg = *Fiber
//!     mov fp, #0        // mark frame-pointer end-of-chain
//!     b   trampolineCall
//!
//! Three instructions. The rest is plain Zig.
//!
//! Lifecycle of a fiber
//! --------------------
//!     1. `Pools.acquire(.normal)` returns a free `*Fiber` whose
//!        stack has been freshly laid out with a `Context` pointing
//!        at `entry`. `fp` is pre-loaded with the `*Fiber` so the
//!        trampoline can find it on first switch-in.
//!     2. The worker calls `swapInto(scheduler_ctx, &fiber.context)`.
//!        `entry` runs, calls `fiber.job_fn(fiber.job_payload)`, then
//!        decrements `fiber.job_counter` (if any) and switches *back*
//!        to the worker's saved `scheduler_ctx`.
//!     3. The worker, observing the fiber returned, calls
//!        `Pools.release(fiber)` and moves on.
//!
//! A fiber can also yield mid-execution (e.g. inside
//! `waitForCounter`); that path is `swap(&fiber.context,
//! scheduler_ctx)` from the fiber side. The implementation lives in
//! `workers.zig` — this module exposes the primitives.
//!
//! Determinism
//! -----------
//! Stack pools are allocated once and reused; `acquire` hands out the
//! most-recently-released fiber first (the free list is a LIFO stack),
//! which keeps the same stack hot in cache. A fresh pool hands out
//! slot 0 first because `initInPlace` links the free list back-to-front.
//!
//! [PLAN]: ../../docs/PLAN.md
//! [ZIG]:  ../../docs/ZIG_0_16_NOTES.md

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

const counters = @import("counter.zig");
const limits = @import("../limits.zig");

comptime {
    // The trampoline asm and the Context layout are aarch64-specific.
    // frag is aarch64-only by PLAN decision 1; assert it loud so a
    // future port catches the issue at compile time.
    assert(builtin.target.cpu.arch == .aarch64);
}

// =============================================================================
// Re-exports from std.Io.fiber
// =============================================================================

/// CPU state of an inactive fiber (sp / fp / pc on aarch64). We use
/// the `extern struct` from `std.Io.fiber` directly — same memory
/// layout, same asm, just no cost of re-deriving.
pub const Context = std.Io.fiber.Context;

/// Two-side context-switch message: where to *save* the current state
/// and where to *load* the new state from. The pointer round-trips
/// out of `contextSwitch` so the resumer can read fields from the
/// suspender (e.g. "what did you ask me to do before yielding?").
pub const Switch = std.Io.fiber.Switch;

/// Save current registers into `s.old.*` and restore registers from
/// `s.new.*`. Returns the `*const Switch` of the resumer (delivered
/// via `x0`).
///
/// Why this isn't just `pub const contextSwitch = std.Io.fiber.contextSwitch`
/// --------------------------------------------------------------------------
/// Three compounding Zig-codegen problems made every simpler form
/// crash under at least one `Release*` mode while passing in `Debug`:
///
///   1. `std.Io.fiber.contextSwitch` is `pub inline fn`. When
///      inlined into a caller with many live locals, the optimiser
///      sometimes parks a long-lived value in `x30` (LR) **across**
///      the asm — even though `x30` is in the clobber list. The
///      value is garbage after the round-trip. (Symptom under
///      `ReleaseFast`: a counter pointer held in `x30` reads
///      `0xF92A_F228`, test fails `expected 0, found 4181730920`.)
///   2. Wrapping the upstream `inline fn` in a `noinline fn`
///      defeats (1) but the compiler then fails to emit the
///      bridging `mov x1, x0` between the C-ABI argument register
///      and the asm's `"{x1}"` constraint. (Symptom: SEGV at
///      `0xaaaaaaaaaaaaaaaa` on `ldp x0, x2, [x1]` because `x1`
///      contains caller junk.)
///   3. Even with our own `noinline` Zig wrapper that uses `"{x0}"`,
///      `ReleaseSmall` strips the `x30` save from the wrapper's
///      prologue (the asm clobbers `x30`, so the optimiser thinks
///      the value is dead) but still emits a `ret` in the epilogue,
///      branching to garbage. (Symptom: SIGTRAP at the epilogue's
///      `ret`.)
///
/// All three vanish if we use `callconv(.naked)`: no compiler
/// prologue, no compiler epilogue, no register-allocator games. We
/// own the LR save/restore explicitly. The asm body is otherwise
/// the canonical Zig stdlib `Io.fiber` algorithm, transposed to
/// argument register `x0` (AAPCS64).
///
/// Stack frame we own (160 bytes, 16-byte aligned per AAPCS64):
///
///     [sp+0x00..0x10]   x29 (fp), x30 (lr)
///     [sp+0x10..0x20]   x19, x20
///     [sp+0x20..0x30]   x21, x22
///     [sp+0x30..0x40]   x23, x24
///     [sp+0x40..0x50]   x25, x26
///     [sp+0x50..0x60]   x27, x28
///     [sp+0x60..0x70]   d8,  d9
///     [sp+0x70..0x80]   d10, d11
///     [sp+0x80..0x90]   d12, d13
///     [sp+0x90..0xa0]   d14, d15
///
/// We define `contextSwitch` via a file-level global `asm()` block
/// and declare it `extern "c" fn`. This is the only way to fully
/// own both the AAPCS64 calling convention and the asm body — a
/// `callconv(.naked)` Zig fn cannot be invoked from regular Zig
/// code, and a non-naked Zig fn always carries a compiler-managed
/// prologue/epilogue that the optimiser can (and under
/// `ReleaseSmall`, does) trim in ways incompatible with this asm.
///
/// `extern "c" fn` declares the C-ABI symbol `contextSwitch`; the
/// Mach-O assembler emits it as `_contextSwitch` (leading underscore
/// per the platform mangling). The global `asm()` block below
/// defines that exact symbol, so the linker resolves cleanly without
/// any `link_name` override or `@extern` indirection.
pub extern "c" fn contextSwitch(s: *const Switch) *const Switch;

comptime {
    asm (
        \\.global _contextSwitch
        \\.p2align 2
        \\_contextSwitch:
        \\ sub sp, sp, #0xa0
        \\ stp x29, x30, [sp, #0x00]
        \\ stp x19, x20, [sp, #0x10]
        \\ stp x21, x22, [sp, #0x20]
        \\ stp x23, x24, [sp, #0x30]
        \\ stp x25, x26, [sp, #0x40]
        \\ stp x27, x28, [sp, #0x50]
        \\ stp d8,  d9,  [sp, #0x60]
        \\ stp d10, d11, [sp, #0x70]
        \\ stp d12, d13, [sp, #0x80]
        \\ stp d14, d15, [sp, #0x90]
        \\ ldp x1, x2, [x0]
        \\ ldr x3, [x2, #16]
        \\ mov x4, sp
        \\ stp x4, x29, [x1]
        \\ adr x5, 0f
        \\ ldp x4, x29, [x2]
        \\ str x5, [x1, #16]
        \\ mov sp, x4
        \\ br x3
        \\0:
        \\ ldp x29, x30, [sp, #0x00]
        \\ ldp x19, x20, [sp, #0x10]
        \\ ldp x21, x22, [sp, #0x20]
        \\ ldp x23, x24, [sp, #0x30]
        \\ ldp x25, x26, [sp, #0x40]
        \\ ldp x27, x28, [sp, #0x50]
        \\ ldp d8,  d9,  [sp, #0x60]
        \\ ldp d10, d11, [sp, #0x70]
        \\ ldp d12, d13, [sp, #0x80]
        \\ ldp d14, d15, [sp, #0x90]
        \\ add sp, sp, #0xa0
        \\ ret
    );
}

// =============================================================================
// Sizing
// =============================================================================

/// Page-aligned stack sizes chosen to match PLAN.md §7 Phase 3 exactly.
/// macOS aarch64 pages are 16 KiB; both sizes are multiples.
pub const NORMAL_STACK_BYTES: u32 = 64 * 1024;
pub const LARGE_STACK_BYTES: u32 = 512 * 1024;

pub const NORMAL_FIBER_COUNT: u32 = 224;
pub const LARGE_FIBER_COUNT: u32 = 32;

comptime {
    // PLAN.md §7 Phase 3 envelope: 224×64 KiB + 32×512 KiB = 30 MiB
    // total. Re-derive here so a future bump that breaks the budget
    // table's memory line trips this assertion.
    assert(NORMAL_FIBER_COUNT * NORMAL_STACK_BYTES + LARGE_FIBER_COUNT * LARGE_STACK_BYTES == 30 * 1024 * 1024);
    // Both pools fit inside MAX_FIBERS (limits.zig). The pools are
    // disjoint, so the cap is the sum.
    assert(NORMAL_FIBER_COUNT + LARGE_FIBER_COUNT == limits.MAX_FIBERS);
    // 16 KiB pages on aarch64 macOS: stacks must be page-aligned for
    // clean mmap'd allocation if we ever switch off the GPA. The same
    // alignment leaves the door open for guard pages, but guard-page
    // (`mprotect`) protection is a deliberately-deferred, tracked item
    // (PLAN.md §7) — not shipped, and kept page-aligned so adding it
    // later needs no layout change here.
    assert(NORMAL_STACK_BYTES % (16 * 1024) == 0);
    assert(LARGE_STACK_BYTES % (16 * 1024) == 0);
}

// =============================================================================
// Job entry point
// =============================================================================

/// A job is "run this function with this payload." The function pointer
/// shape mirrors PLAN.md §7 Phase 3 "API surface (locked)": `fn (payload:
/// *anyopaque) void`. Counter decrement is the trampoline's job, not
/// the user function's — that way a job doesn't have to remember to
/// decrement on every return path.
pub const JobFn = *const fn (payload: *anyopaque) void;

/// Which pool a fiber comes from. `large` is reserved for stack-heavy
/// edges (BVH build, asset bake) per PLAN.md §7 Phase 3.
pub const StackKind = enum(u8) {
    normal,
    large,
};

// =============================================================================
// Fiber
// =============================================================================

/// One suspended-or-runnable execution context. Lives in a fixed-cap
/// pool inside `Pools`; never heap-allocated.
///
/// Layout note: `waiter` is the first field so a `*Waiter` recovered
/// from a `Counter`'s Treiber stack can round-trip back to `*Fiber`
/// via `@fieldParentPtr("waiter", w)`. This is the contract documented
/// in `counter.zig`'s module header — it's why `Waiter` lives in its
/// own file and exposes `resume_fn` / `resume_ctx` as primitives
/// rather than referencing `Fiber` directly.
pub const Fiber = struct {
    /// Embedded waiter node. The first field by design — see layout
    /// note above. Initialised lazily inside the `wait` path; not
    /// touched by the pool's free-list machinery.
    waiter: counters.Waiter,

    /// CPU state when this fiber is suspended. `swapInto` reads from
    /// here; `swapOut` writes to here. Undefined while the fiber is
    /// actively running on a worker.
    context: Context,

    /// Pool kind, used to route `release()` back to the right pool.
    /// Set once at acquire-time and never changed.
    kind: StackKind,

    /// Slot index inside its pool. Lets `release()` push back into
    /// the free list without scanning. Stable across the fiber's
    /// lifetime in the pool.
    slot_index: u16,

    /// Job state — captured by `acquire()`, consumed by the
    /// trampoline. Cleared back to `null`/`undefined` on release so a
    /// reused fiber starts clean.
    job_fn: ?JobFn,
    job_payload: ?*anyopaque,
    job_counter: ?*counters.Counter,

    /// The scheduler's (worker's) saved context. The trampoline
    /// switches back to this on job completion. Set by the worker
    /// just before `swapInto`. Owned by the worker, not by us.
    scheduler_context: ?*Context,

    /// Free-list pointer used while parked in the pool. Undefined
    /// once acquired; CLAUDE rule 11 — explicitly distinct lifetimes.
    next_free: ?*Fiber,

    /// Re-prepare a (possibly recycled) fiber to run a new job.
    /// Called by `Pools.acquire`. Lays a fresh `Context` onto the
    /// stack pointing at the trampoline.
    fn prepare(
        self: *Fiber,
        stack_top: [*]u8,
        job_fn: JobFn,
        job_payload: *anyopaque,
        job_counter: ?*counters.Counter,
    ) void {
        self.job_fn = job_fn;
        self.job_payload = job_payload;
        self.job_counter = job_counter;
        self.scheduler_context = null;

        // Lay down the entry context. On first switch-in, x1 carries
        // the `*const Switch` (and `entry` ignores it — we only
        // care that x1 was the param register), `fp` carries the
        // `*Fiber` (so `entry`'s naked shim can move it into x0),
        // and `sp` is at the top of the stack we just allocated.
        // 16-byte aligned per AAPCS64.
        assert(@intFromPtr(stack_top) % 16 == 0);
        self.context = .{
            .sp = @intFromPtr(stack_top),
            .fp = @intFromPtr(self),
            .pc = @intFromPtr(&entry),
        };
    }
};

comptime {
    // The Waiter must be at offset 0 for the `@fieldParentPtr`
    // round-trip in counter.zig to be correct. Pinning the offset
    // here gives us a load-bearing assertion; if a future field
    // reorder breaks it, this fires immediately.
    assert(@offsetOf(Fiber, "waiter") == 0);
}

// =============================================================================
// Trampoline
// =============================================================================

/// Naked entry point laid into a freshly-initialised stack's `pc`.
/// On entry: `sp` is the top of the new stack, `fp` is the `*Fiber`
/// we pre-loaded in `prepare`, and `x1` carries the `*const Switch`
/// from `contextSwitch` (which we discard — the trampoline has all the
/// state it needs via `fp`).
///
/// We do exactly the dance from `std.Io.Dispatch.mainLoopEntry`: move
/// `fp` to `x0` (first AAPCS64 argument), zero `fp` to mark the
/// stack-frame chain's end (debugger / unwinder hint), then branch
/// into the C-callconv body. `b` (not `bl`) because the trampoline
/// never returns to its caller — it ends in a context switch back to
/// the worker.
fn entry() callconv(.naked) void {
    asm volatile (
        \\ mov x0, fp
        \\ mov fp, #0
        \\ b %[trampoline]
        :
        : [trampoline] "X" (&trampolineCall),
    );
}

/// C-callconv trampoline body. Runs the job, decrements its counter
/// (if any), then switches back to the scheduler. Never returns —
/// `unreachable` after the switch is documentation, not control flow.
fn trampolineCall(self: *Fiber) callconv(.c) noreturn {
    // Defensive checks: prepare() must have populated everything.
    assert(self.job_fn != null);
    assert(self.job_payload != null);
    assert(self.scheduler_context != null);

    // Run the job. CLAUDE rule 6 — the job is a normal Zig function
    // that runs to completion on this fiber's stack. Mid-execution
    // suspension (waitForCounter inside the job) goes through
    // `swapOut`, a worker-side primitive in `workers.zig`.
    const job_fn = self.job_fn.?;
    const payload = self.job_payload.?;
    job_fn(payload);

    // Decrement the counter the kicker associated with this job. This
    // is the canonical "job done → counter -= 1" half of the kick /
    // wait pattern. If the decrement crosses zero, `decrement()`
    // drains the counter's waiter list inline — that's the path that
    // unparks any fiber blocked in `waitForCounter`.
    if (self.job_counter) |c| c.decrement();

    // Switch back to the worker. After this point the worker observes
    // its `swapInto` returning; it then puts us back in the pool.
    // The asm here is just std.Io.fiber.contextSwitch — no extra
    // bookkeeping on our end.
    var sw: Switch = .{
        .old = &self.context,
        .new = self.scheduler_context.?,
    };
    _ = contextSwitch(&sw);

    // We do not expect to be resumed after job completion. If the
    // worker re-schedules a stale fiber pointer we want a loud crash,
    // not silent corruption.
    unreachable;
}

// =============================================================================
// Pools
// =============================================================================

/// Storage for one pool kind. Inline arrays keep stacks contiguous —
/// good for cache locality, also lets us assert the bytes-allocated
/// math at comptime.
///
/// Thread-safety
/// -------------
/// `acquire` and `release` are reachable concurrently from every
/// worker once `workers.zig` enters its steal loop. We protect the
/// free-list mutation with `os_unfair_lock` — the macOS userspace
/// fast path (a single CAS in the uncontended case, a kernel
/// fallback under contention). The critical section is tiny (load
/// head, walk one pointer, update head, bump counter), so this is
/// the right tool: low overhead, zero allocation, kernel only on
/// actual contention.
///
/// Why not a lock-free Treiber-stack free list? It needs tagged
/// pointers (or hazard pointers) to defeat ABA, both of which add
/// 30+ lines of subtle atomics for an event that fires at
/// job-acquisition grain (~once per millisecond per worker), not
/// in any inner loop. CLAUDE rule 1 — we'd rather ship the simple
/// version with a measurable upper bound on its cost than a
/// lock-free version we have to re-validate every Zig upgrade.
fn StackPool(comptime stack_bytes: u32, comptime fiber_count: u32) type {
    return struct {
        const Self = @This();

        /// Backing stacks. 16-KiB aligned (page-sized) so each stack
        /// starts on a page boundary. Guard-page (`mprotect`) setup is
        /// a deliberately-deferred, tracked item (PLAN.md §7); the page
        /// alignment is kept now so wiring it in later needs no layout
        /// change here.
        stacks: [fiber_count][stack_bytes]u8 align(16 * 1024),

        /// Fiber records. Index parallel to `stacks`.
        fibers: [fiber_count]Fiber,

        /// Free-list head. `null` ⇒ exhausted. Mutated only under
        /// `lock`.
        free_head: ?*Fiber,

        /// Number of fibers currently in flight, for assertions.
        /// Mutated only under `lock`.
        in_flight: u32,

        /// Userspace mutex protecting `free_head` and `in_flight`.
        /// Zero-initialised is the documented "unlocked" state.
        lock: std.c.os_unfair_lock,

        fn initInPlace(self: *Self, kind: StackKind) void {
            self.in_flight = 0;
            self.lock = .{};
            // Build the free list LIFO so the *last* fiber we link
            // is the head. This makes `acquire()` naturally hand out
            // index 0 first in a fresh pool — handy for tests, and
            // not observable for real workloads.
            self.free_head = null;
            var i: u32 = fiber_count;
            while (i > 0) {
                i -= 1;
                const fiber = &self.fibers[i];
                fiber.kind = kind;
                fiber.slot_index = @intCast(i);
                fiber.job_fn = null;
                fiber.job_payload = null;
                fiber.job_counter = null;
                fiber.scheduler_context = null;
                fiber.next_free = self.free_head;
                self.free_head = fiber;
            }
        }

        fn acquire(self: *Self) ?*Fiber {
            std.c.os_unfair_lock_lock(&self.lock);
            defer std.c.os_unfair_lock_unlock(&self.lock);

            const fiber = self.free_head orelse return null;
            self.free_head = fiber.next_free;
            fiber.next_free = null;
            self.in_flight += 1;
            assert(self.in_flight <= fiber_count);
            return fiber;
        }

        fn stackTopFor(self: *Self, fiber: *Fiber) [*]u8 {
            assert(fiber.slot_index < fiber_count);
            // AAPCS64 wants a 16-byte aligned `sp`. Our stacks are
            // 16 KiB-aligned and `stack_bytes` is a multiple of 16,
            // so the one-past-end address is also 16-byte aligned.
            const stack: *[stack_bytes]u8 = &self.stacks[fiber.slot_index];
            return @as([*]u8, @ptrCast(stack)) + stack_bytes;
        }

        fn release(self: *Self, fiber: *Fiber) void {
            assert(fiber.slot_index < fiber_count);

            // Wipe job state so a stale read traps loudly. CLAUDE
            // rule 11 — invariants stated positively. This happens
            // *outside* the lock because the fiber is single-owner
            // at this point: only the worker that ran it holds a
            // pointer, and no other thread can reach it until we
            // re-link it into the free list under the lock below.
            fiber.job_fn = null;
            fiber.job_payload = null;
            fiber.job_counter = null;
            fiber.scheduler_context = null;

            std.c.os_unfair_lock_lock(&self.lock);
            defer std.c.os_unfair_lock_unlock(&self.lock);

            assert(self.in_flight > 0);
            fiber.next_free = self.free_head;
            self.free_head = fiber;
            self.in_flight -= 1;
        }
    };
}

const NormalPool = StackPool(NORMAL_STACK_BYTES, NORMAL_FIBER_COUNT);
const LargePool = StackPool(LARGE_STACK_BYTES, LARGE_FIBER_COUNT);

/// The two stack pools, allocated once at engine init. Total footprint
/// is exactly 30 MiB of stack memory plus ~16 KiB of metadata. CLAUDE
/// rule 14 — way over 50 KiB, so this struct must be heap-allocated
/// via `gpa.create(Pools)` + `Pools.initInPlace(...)`. The engine
/// already follows this pattern for the top-level `Engine` struct.
pub const Pools = struct {
    normal: NormalPool,
    large: LargePool,

    pub noinline fn initInPlace(self: *Pools) void {
        self.normal.initInPlace(.normal);
        self.large.initInPlace(.large);
        // Post-conditions of a fresh build (rule 3): nothing is in
        // flight yet, and because each pool has a non-zero fiber count
        // every free list head is populated. Stated positively per
        // rule 11.
        assert(self.normal.in_flight == 0);
        assert(self.large.in_flight == 0);
        assert(self.normal.free_head != null);
        assert(self.large.free_head != null);
    }

    /// Acquire a free fiber from the requested pool, prepared to run
    /// `job_fn(job_payload)` and decrement `job_counter` on return.
    /// Returns `null` if the pool is exhausted; the caller should
    /// either run the job inline on the worker or fail loud (CLAUDE
    /// rule 4 — caps are deliberate).
    pub fn acquire(
        self: *Pools,
        kind: StackKind,
        job_fn: JobFn,
        job_payload: *anyopaque,
        job_counter: ?*counters.Counter,
    ) ?*Fiber {
        const fiber: *Fiber = switch (kind) {
            .normal => self.normal.acquire() orelse return null,
            .large => self.large.acquire() orelse return null,
        };
        // Paired-read (rule 11): the inner pool just handed back one of
        // its own slots, so the kind must match what we asked for and
        // the slot must index that pool. `stackTopFor` re-checks the
        // same bound when it derives the stack base just below.
        assert(fiber.kind == kind);
        switch (kind) {
            .normal => assert(fiber.slot_index < NORMAL_FIBER_COUNT),
            .large => assert(fiber.slot_index < LARGE_FIBER_COUNT),
        }
        const stack_top = switch (kind) {
            .normal => self.normal.stackTopFor(fiber),
            .large => self.large.stackTopFor(fiber),
        };
        fiber.prepare(stack_top, job_fn, job_payload, job_counter);
        return fiber;
    }

    /// Return `fiber` to its pool. Worker calls this once the fiber
    /// has run to completion (i.e. the trampoline switched back).
    pub fn release(self: *Pools, fiber: *Fiber) void {
        // Boundary check at the Pools seam (rule 3): a fiber only
        // reaches release after `acquire`/`recycle` set its job_fn, so
        // it must still be populated here — this pairs with the
        // trampoline's `assert(self.job_fn != null)` entry check. The
        // per-kind slot assert mirrors the inner pool's own bound.
        assert(fiber.job_fn != null);
        switch (fiber.kind) {
            .normal => {
                assert(fiber.slot_index < NORMAL_FIBER_COUNT);
                self.normal.release(fiber);
            },
            .large => {
                assert(fiber.slot_index < LARGE_FIBER_COUNT);
                self.large.release(fiber);
            },
        }
    }

    /// Re-prepare an *already-acquired* fiber for a new job, without
    /// going through the free list. Used by the per-worker fiber
    /// cache (workers.zig) to avoid hitting the global os_unfair_lock
    /// on the steady-state hot path — every worker keeps one free
    /// fiber on hand and recycles it across consecutive jobs.
    ///
    /// The fiber must currently be "in flight" from the pool's
    /// perspective (i.e. previously returned by `acquire` or
    /// `recycle`, never released). The kind must match the original
    /// `acquire`-time kind — stack_top is computed from the slot
    /// index in the matching pool. Asserted both in debug and in
    /// the steady state via `slot_index < fiber_count`.
    ///
    /// Why expose this only as `recycle` and not as a generic
    /// "prepare any fiber for any job": tying the call to the
    /// owning pool prevents the worker from accidentally feeding a
    /// fiber from `large` into `normal`-sized stack arithmetic, or
    /// vice versa. CLAUDE rule 11.
    pub fn recycle(
        self: *Pools,
        fiber: *Fiber,
        kind: StackKind,
        job_fn: JobFn,
        job_payload: *anyopaque,
        job_counter: ?*counters.Counter,
    ) void {
        // Caller's contract: the fiber came from the pool of this
        // kind. Mismatched recycle would mis-compute the stack top.
        assert(fiber.kind == kind);
        const stack_top = switch (kind) {
            .normal => self.normal.stackTopFor(fiber),
            .large => self.large.stackTopFor(fiber),
        };
        fiber.prepare(stack_top, job_fn, job_payload, job_counter);
    }
};

comptime {
    // Sanity-check the headline number. Per CLAUDE rule 7, we want
    // resource sizes to be auditable at the type level — if a future
    // field addition silently grows the metadata footprint, this
    // assertion makes it visible.
    assert(@sizeOf(NormalPool) >= NORMAL_FIBER_COUNT * NORMAL_STACK_BYTES);
    assert(@sizeOf(LargePool) >= LARGE_FIBER_COUNT * LARGE_STACK_BYTES);
}

// =============================================================================
// Tests
// =============================================================================
//
// We cover three things here:
//
//   1. Pool bookkeeping — acquire / release / exhaustion.
//   2. Fiber preparation — `prepare()` lays down the right Context.
//   3. End-to-end trampoline — actually switch onto a fiber's stack,
//      run a job, decrement a counter, switch back.
//
// (3) is the "did we wire `std.Io.fiber.contextSwitch` into our
// trampoline correctly" test. It runs on the test thread by treating
// it as "worker thread 0" — these fiber-level tests exercise the
// primitives directly without standing up the `workers.zig` pthread
// pool.

test "Pools: initInPlace yields all fibers free, none in flight" {
    const pools = try std.testing.allocator.create(Pools);
    defer std.testing.allocator.destroy(pools);
    pools.initInPlace();

    try std.testing.expectEqual(@as(u32, 0), pools.normal.in_flight + pools.large.in_flight);
    try std.testing.expectEqual(@as(u32, NORMAL_FIBER_COUNT), pools.normal.in_flight + countFreeNormal(pools));
    try std.testing.expectEqual(@as(u32, LARGE_FIBER_COUNT), pools.large.in_flight + countFreeLarge(pools));
}

fn countFreeNormal(pools: *const Pools) u32 {
    var n: u32 = 0;
    var node = pools.normal.free_head;
    while (node) |f| : (node = f.next_free) n += 1;
    return n;
}

fn countFreeLarge(pools: *const Pools) u32 {
    var n: u32 = 0;
    var node = pools.large.free_head;
    while (node) |f| : (node = f.next_free) n += 1;
    return n;
}

fn noopJob(_: *anyopaque) void {}

test "Pools: acquire bumps in_flight and release returns the fiber" {
    const pools = try std.testing.allocator.create(Pools);
    defer std.testing.allocator.destroy(pools);
    pools.initInPlace();

    var dummy: u8 = 0;
    const fiber = pools.acquire(.normal, &noopJob, &dummy, null) orelse {
        return error.UnexpectedAcquireFailure;
    };
    try std.testing.expectEqual(@as(u32, 1), pools.normal.in_flight + pools.large.in_flight);
    try std.testing.expect(fiber.job_fn != null);
    try std.testing.expect(fiber.next_free == null);

    pools.release(fiber);
    try std.testing.expectEqual(@as(u32, 0), pools.normal.in_flight + pools.large.in_flight);
    // Released fiber: its job state is wiped.
    try std.testing.expectEqual(@as(?JobFn, null), fiber.job_fn);
}

test "Pools: large kind comes from a different pool than normal" {
    const pools = try std.testing.allocator.create(Pools);
    defer std.testing.allocator.destroy(pools);
    pools.initInPlace();

    var dummy: u8 = 0;
    const f_normal = pools.acquire(.normal, &noopJob, &dummy, null).?;
    const f_large = pools.acquire(.large, &noopJob, &dummy, null).?;

    try std.testing.expectEqual(StackKind.normal, f_normal.kind);
    try std.testing.expectEqual(StackKind.large, f_large.kind);
    try std.testing.expectEqual(@as(u32, 1), pools.normal.in_flight);
    try std.testing.expectEqual(@as(u32, 1), pools.large.in_flight);

    pools.release(f_normal);
    pools.release(f_large);
}

test "Pools: exhaustion returns null without panicking" {
    // Drain the large pool entirely (smaller of the two — 32 fibers).
    const pools = try std.testing.allocator.create(Pools);
    defer std.testing.allocator.destroy(pools);
    pools.initInPlace();

    var dummy: u8 = 0;
    var held: [LARGE_FIBER_COUNT]*Fiber = undefined;
    var i: u32 = 0;
    while (i < LARGE_FIBER_COUNT) : (i += 1) {
        held[i] = pools.acquire(.large, &noopJob, &dummy, null).?;
    }
    // Next acquire must fail.
    try std.testing.expectEqual(@as(?*Fiber, null), pools.acquire(.large, &noopJob, &dummy, null));
    // ... but the *normal* pool is unaffected.
    const f = pools.acquire(.normal, &noopJob, &dummy, null).?;
    pools.release(f);

    for (held) |fiber| pools.release(fiber);
    try std.testing.expectEqual(@as(u32, 0), pools.normal.in_flight + pools.large.in_flight);
}

test "Fiber: prepare() lays down a 16-byte-aligned sp pointing at stack top" {
    const pools = try std.testing.allocator.create(Pools);
    defer std.testing.allocator.destroy(pools);
    pools.initInPlace();

    var dummy: u8 = 0;
    const fiber = pools.acquire(.normal, &noopJob, &dummy, null).?;
    defer pools.release(fiber);

    // sp must equal the one-past-end address of slot[slot_index].
    const expected_sp = @intFromPtr(&pools.normal.stacks[fiber.slot_index]) + NORMAL_STACK_BYTES;
    try std.testing.expectEqual(expected_sp, fiber.context.sp);
    // 16-byte aligned per AAPCS64.
    try std.testing.expectEqual(@as(u64, 0), fiber.context.sp % 16);
    // fp = self pointer (so the trampoline can recover *Fiber).
    try std.testing.expectEqual(@intFromPtr(fiber), fiber.context.fp);
    // pc = entry trampoline.
    try std.testing.expectEqual(@intFromPtr(&entry), fiber.context.pc);
}

test "Fiber: minimal round-trip — empty job, no counter" {
    // Smallest possible exercise of the trampoline: acquire, switch
    // in, the job is a no-op, switch back, release. Catches the
    // class of codegen bugs where the asm clobber list is honoured
    // in `Debug` but not `Release*`. (See `contextSwitch` doc.)
    const pools = try std.testing.allocator.create(Pools);
    defer std.testing.allocator.destroy(pools);
    pools.initInPlace();

    const Empty = struct {
        fn cb(_: *anyopaque) void {}
    };
    var dummy: u8 = 0;
    const fiber = pools.acquire(.normal, &Empty.cb, &dummy, null).?;
    defer pools.release(fiber);

    var worker_ctx: Context = undefined;
    fiber.scheduler_context = &worker_ctx;

    var sw: Switch = .{ .old = &worker_ctx, .new = &fiber.context };
    _ = contextSwitch(&sw);
}

test "Fiber: end-to-end — switch in, run job, switch back" {
    // The test thread plays the role of a worker. We allocate the
    // pools, hand a fiber a `markRan` job that bumps a counter,
    // populate the fiber's `scheduler_context` with a *Context we
    // own on this stack, swap onto the fiber, and verify on return
    // that the job ran and the Counter was decremented.
    const pools = try std.testing.allocator.create(Pools);
    defer std.testing.allocator.destroy(pools);
    pools.initInPlace();

    const State = struct {
        ran: bool = false,
        fn cb(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.ran = true;
        }
    };
    var state: State = .{};

    var c: counters.Counter = undefined;
    c.initInPlace(1);

    const fiber = pools.acquire(.normal, &State.cb, &state, &c).?;
    defer pools.release(fiber);

    // Worker side: prepare a place to be switched back to.
    var worker_ctx: Context = undefined;
    fiber.scheduler_context = &worker_ctx;

    var sw: Switch = .{ .old = &worker_ctx, .new = &fiber.context };
    _ = contextSwitch(&sw);

    // After return: the job ran exactly once and the counter is at 0.
    try std.testing.expect(state.ran);
    try std.testing.expectEqual(@as(u32, 0), c.load());
}

test "Fiber: end-to-end — large stack, a job that consumes some of it" {
    // Same shape as above but on the large pool, with a job that
    // touches a couple KiB of locals to make sure the fresh stack
    // is actually usable (i.e. our sp calculation pointed at writable
    // memory, not at the slot *below* in the array).
    const pools = try std.testing.allocator.create(Pools);
    defer std.testing.allocator.destroy(pools);
    pools.initInPlace();

    const State = struct {
        sum: u64 = 0,
        fn cb(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            // ~2 KiB of stack-resident locals; well below 64 KiB but
            // proves we're on a real stack.
            var buf: [256]u64 = undefined;
            var i: u64 = 0;
            while (i < buf.len) : (i += 1) buf[i] = i;
            var s: u64 = 0;
            for (buf) |v| s += v;
            self.sum = s;
        }
    };
    var state: State = .{};

    var c: counters.Counter = undefined;
    c.initInPlace(1);

    const fiber = pools.acquire(.large, &State.cb, &state, &c).?;
    defer pools.release(fiber);

    var worker_ctx: Context = undefined;
    fiber.scheduler_context = &worker_ctx;

    var sw: Switch = .{ .old = &worker_ctx, .new = &fiber.context };
    _ = contextSwitch(&sw);

    // 0+1+...+255 = 32640.
    try std.testing.expectEqual(@as(u64, 32640), state.sum);
    try std.testing.expectEqual(@as(u32, 0), c.load());
}

test "Fiber: counter waiter resumed by a fiber-run job (cross-module wiring)" {
    // Confirms the design that motivates `Waiter` being the first
    // field of `Fiber`: a fiber's job decrements a counter, the
    // counter's drain calls a *resume_fn registered against a Waiter
    // that lives inside another Fiber*. Here we don't do the resume
    // half (no scheduler yet), but we wire the Waiter through the
    // counter so the cross-zero path is exercised exactly the way
    // workers.zig will call it.
    const pools = try std.testing.allocator.create(Pools);
    defer std.testing.allocator.destroy(pools);
    pools.initInPlace();

    var c: counters.Counter = undefined;
    c.initInPlace(1);

    // Park a Waiter borrowed from a freshly-acquired Fiber. We don't
    // run this fiber — we just borrow its embedded waiter to prove
    // the layout/lifetime invariant.
    var dummy: u8 = 0;
    const parked_fiber = pools.acquire(.normal, &noopJob, &dummy, null).?;
    defer pools.release(parked_fiber);

    const ResumeRecorder = struct {
        fired_with: ?*anyopaque = null,
        fn cb(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.fired_with = ctx;
        }
    };
    var rec: ResumeRecorder = .{};
    parked_fiber.waiter = counters.Waiter.init(ResumeRecorder.cb, &rec);
    try std.testing.expectEqual(counters.WaitResult.parked, c.pushWaiter(&parked_fiber.waiter, 0));

    // Now run a job that decrements the counter via the trampoline.
    const Decrementer = struct {
        fn cb(_: *anyopaque) void {}
    };
    const job_counter_target: u32 = 1; // job decrement is part of decrement-to-zero.
    _ = job_counter_target;
    const runner = pools.acquire(.normal, &Decrementer.cb, &dummy, &c).?;
    defer pools.release(runner);

    var worker_ctx: Context = undefined;
    runner.scheduler_context = &worker_ctx;

    var sw: Switch = .{ .old = &worker_ctx, .new = &runner.context };
    _ = contextSwitch(&sw);

    // The trampoline's decrement crossed zero → drain ran → Waiter
    // resume_fn fired exactly once with `&rec` as the ctx.
    try std.testing.expect(rec.fired_with != null);
    try std.testing.expectEqual(@as(*anyopaque, @ptrCast(&rec)), rec.fired_with.?);
    try std.testing.expectEqual(@as(u32, 0), c.load());

    // The Waiter is in claimed state — drain claimed it, not the
    // self-rescue path.
    try std.testing.expectEqual(
        counters.Waiter.STATE_CLAIMED,
        parked_fiber.waiter.state.load(.monotonic),
    );
}
