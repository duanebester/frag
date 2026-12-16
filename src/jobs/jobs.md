# Jobs Module Audit — frag

The per-module findings for the **rank 1 jobs subsystem** (`src/jobs/`), split
out of [`../../docs/MODULE_AUDIT.md`](../../docs/MODULE_AUDIT.md) so the findings
live next to the code they describe.

This is part of the rank 1 slice of the whole-tree audit. The methodology,
lenses, investigation commands, and progress tracker stay in the parent
[`MODULE_AUDIT.md`](../../docs/MODULE_AUDIT.md); only the filled-in jobs findings
live here. Cleanup is graded against the 24 rules in
[`../../CLAUDE.md`](../../CLAUDE.md); when a finding cites a rule, use its number
(e.g. "rule 5: 70-line function limit").

Rank 1 = the layer directly above the rank 0 core kernel in `build.zig`. Every
module below is **CLEANED** (audited, with actions done or deliberately triaged).

---

## `jobs/fiber.zig` (939 lines, rank 1)

- **Does:** arm64 stackful fibers — owns the `Fiber` record (embedded `Waiter` +
  saved `Context` + job/pool bookkeeping), two fixed stack pools (224×64 KiB
  normal + 32×512 KiB large = 30 MiB, allocated once), and the three-instruction
  naked trampoline that delivers `job_fn(payload)` onto a fresh stack and
  decrements the job counter on return. The context-switch asm is
  re-exported/re-owned from `std.Io.fiber`, not hand-rolled.
- **Interface:** Re-exports `Context`, `Switch`;
  `pub extern "c" fn contextSwitch(*const Switch) *const Switch` (defined via a
  file-level `asm()` block — long rationale comment at L107-165). Consts
  `NORMAL_STACK_BYTES`/`LARGE_STACK_BYTES`/`NORMAL_FIBER_COUNT`(224)/`LARGE_FIBER_COUNT`(32),
  `JobFn`, `StackKind enum(u8){normal,large}`. `Fiber` struct (comptime-pinned
  `@offsetOf(waiter)==0` at L332; private `prepare` ~24 lines). `Pools` struct:
  `initInPlace` (noinline, ~3), `acquire`→`?*Fiber` (~17), `release`→void (~5),
  `recycle`→void (~16), `inFlight`→`u32` (~3). Private generic `StackPool`:
  `initInPlace`(~21)/`acquire`(~9)/`stackTopFor`(~7)/`release`(~21). Every fn
  well under the rule-5 cap; return types simple (rule 10 OK — `?*Fiber` is
  justified by real pool exhaustion).
- **Used by:** `jobs/workers.zig` (`fibers` — `Pools`, `Fiber`, `Context`,
  `Switch`, `contextSwitch`, `StackKind`, `JobFn`) and `jobs/jobs.zig` (`fibers` —
  `Pools` type held by `JobSystem`). Not imported anywhere outside `jobs/`;
  reached in production only via `mod.JobSystem` → `WorkerSet` (which holds
  `*Pools`). `main.zig` aggregates its tests with `_ = @import("jobs/fiber.zig")`.
- **Cleanup:**
  - [x] (rule 16, S) Header "Determinism" section (L65-71) documents a
        `Pools.deterministic_acquire = true` test mode that **does not exist** —
        `grep` finds the phrase only in that comment, no field, no code path.
        Phantom API in the doc; remove the paragraph or implement the flag.
        **Done:** removed the phantom paragraph and rewrote the section to
        describe the actual LIFO reuse order.
  - [x] (rule 16, S) Stale forward-references: "(next slice)" /
        "workers.zig (next slice)" and "guard-page setup later (Phase 3
        follow-up)" cited twice (L437-439 stack-align comment, and the
        `stackTopFor`/`stacks` doc). `workers.zig` now exists, and guard pages
        were never implemented — either drop the "later" framing or mark the
        guard-page work as a tracked, deliberately-deferred item.
        **Done:** re-tensed the "(next slice)" references to present and reframed
        the guard-page notes as a deliberately-deferred tracked item.
  - [x] (rule 3, S) `Pools.inFlight` (L615), `Pools.initInPlace` (L538),
        `Pools.acquire`/`release` (L548/L569) carry **0 assertions** each (they
        delegate to the inner pool, which does assert). Under the 2-per-fn floor;
        at minimum `inFlight` could assert `<= limits.MAX_FIBERS` and `acquire`'s
        returned slot `< fiber_count` at the `Pools` boundary too (paired-read
        per rule 11). **Done:** added boundary asserts to `initInPlace`,
        `acquire`, and `release` (`inFlight` was subsequently deleted — see
        below).
  - [x] (rule 10, S) `Pools.inFlight` has **no production caller** — only the
        inline pool tests used it (not lib code, not public API). **Done
        (deleted):** removed the method and inlined
        `pools.normal.in_flight + pools.large.in_flight` at the four test call
        sites, per the user directive "called by tests but not lib/public API →
        delete."
  - (Note OK): No allocation after init — `acquire`/`release`/`recycle` touch
    only the intrusive free list under `os_unfair_lock`; `recycle` is mutex-free
    by design and is the steady-state path (`workers.obtainFiber`). Comptime
    layout discipline is exemplary: 30-MiB budget (L207), `MAX_FIBERS` sum
    (L209), 16-KiB page alignment (L211-212), `@sizeOf(pool) >= count*bytes`
    (L620-621), and the load-bearing `@offsetOf(waiter)==0`. `slot_index: u16` is
    safe (max 224 < `maxInt(u16)`). Production ~644 lines — **under** the rule-24
    ~1000 split threshold; no split.
- **Status:** CLEANED

## `jobs/workers.zig` (889 lines, rank 1)

- **Does:** The pinned pthread worker pool and the locked `kick`/`waitForCounter`
  surface. Each `Worker` owns a Chase–Lev deque, a per-worker `Rng` for victim
  selection, and a one-slot fiber cache; helper threads are
  `QOS_CLASS_USER_INTERACTIVE`-pinned with explicit 64 KiB stacks. Implements the
  steal loop (`runOneOrSteal`), per-job fiber dispatch (`runJob`), P-core
  detection via sysctl, and the `initInPlace`/`attach`/`spawnHelpers`/`shutdown`
  lifecycle.
- **Interface:** `pub const Counter` (re-export); `Job` (non-extern
  `{func,payload,counter:?*Counter}`, comptime `@sizeOf==24` at L120);
  `PER_WORKER_DEQUE_CAPACITY: u32 = 1024` (comptime-checked ≥
  `MAX_JOBS_PER_FRAME/MAX_WORKERS` and power-of-two, L146-153); `Worker` struct
  (deque `align(128)`, `handle: pthread_t` gated by `pthread_started: bool`,
  `fiber_cache: ?*Fiber`); `WorkerSet` struct: `initInPlace` (noinline ~20),
  `attachCallingThread` (~11), `spawnHelpers` (~16), `shutdown` (~34). Free fns
  `kick([]const Job) void` (~13) and `waitForCounter(*Counter, u32) void` (~14) —
  both `void` (rule 10 ✓). Private leaves
  `runOneOrSteal`/`stealOne`/`pickVictim`/`runJob`/`obtainFiber`/`parkFiberInCache`/`initWorker`/`spawnOneHelper`/`helperEntry`/`workerLoop`/`attachQoSToCallingThread`/`detectPCoreCount`/`detectPCoreFallback`
  — all under the 70-line cap, all primitive-`*Worker` args (rule 20 ✓).
- **Used by:** `jobs/jobs.zig` (`worker_set` — `Job`, `kick`, `waitForCounter`,
  `WorkerSet`, `Counter`). In production `engine.zig` wires the **lifecycle** via
  `JobSystem` (`attachCallingThread`/`spawnHelpers` at L681-682, `shutdown` at
  L1174) but does **not** call `kick`/`waitForCounter` yet — helpers sit in the
  steal loop. `kick`/`waitForCounter` are exercised by `parallel_for_bench.zig`
  and the inline tests. `main.zig` aggregates tests.
- **Cleanup:**
  - [x] (rule 4, M) `pickVictim` (L475-481) is a `while (true)` rejection-sampling
        loop with **no hard iteration cap**. It asserts `n>1` on entry and
        `victim_idx != worker_index` on exit, but a corrupt `rng` or an
        out-of-range `worker_index` would spin forever. Bound the retries (e.g. a
        small fixed cap, then fail-fast) per rule 4 "put a limit on everything."
        **Done:** bounded with `limits.MAX_VICTIM_REJECTIONS = 64` (defined in
        `limits.zig` per rule 4) and `@panic` past the cap; normal-path
        selection unchanged.
  - [x] (rule 4, S) `waitForCounter` (L410) and `workerLoop` (L613-615) spin on
        `counter.load()`/`shutdown_flag` with no watchdog cap. This is the
        documented Phase-6-deferred display-link park, so the unbounded spin is
        intentional — note it as a sanctioned exception rather than leaving it
        silent. **Done:** added comments flagging both spins as the sanctioned,
        tracked Phase-6 exception (no cap added, by design).
  - [x] (rule 3, S) Several control-plane/hot functions sit under the 2-assertion
        floor: `runJob` (L492, the per-job dispatcher) has **0** explicit asserts,
        `obtainFiber` (L520) **0**, `workerLoop` **0**, `waitForCounter` only the
        `target==0` assert. `runJob` should assert `fiber.kind == .normal` and
        that `scheduler_context` was set before the switch (paired write/read
        with the trampoline's `assert(scheduler_context != null)`).
        **Done:** added asserts to `runJob`, `obtainFiber`, and `workerLoop`.
  - [x] (rule 1, S) `detectPCoreFallback` (L657) is reachable only on a
        "non-perflevel-aware kernel" that the header itself says "doesn't exist"
        on aarch64-macOS. Confirm as deliberate defensive code (keep + annotate)
        vs. dead — recorded, not actioned. **Done:** annotated as deliberate
        defensive fallback (kept).
  - (Note OK): No allocation on the `kick`/steal/`runJob` path — the one-slot
    fiber cache + `recycle` keeps the steady state off the pool mutex;
    `Pools.acquire` is the documented cold path. `Job` is intentionally
    non-extern (callconv-noise rationale at L100-108, rule 19 spirit),
    size-pinned. `usize` appears only in the sysctl FFI `size` (justified).
    `kick` asserts `jobs.len <= PER_WORKER_DEQUE_CAPACITY`; non-worker
    `kick`/`waitForCounter` handled positively via `orelse unreachable`
    (rule 11). Production ~713 lines — the closest of the five but still
    **under** the rule-24 threshold; no split.
- **Status:** CLEANED

## `jobs/counter.zig` (494 lines, rank 1)

- **Does:** The job-system synchronisation primitive — an `extern` `Counter`
  (cache-line-split `value` + `waiters_head`) plus a `Waiter` Treiber-stack node.
  `decrement` does `fetchSub` and, on crossing zero, drains and resumes the whole
  waiter list in one swap; `pushWaiter` parks a waiter with the lost-wakeup
  self-rescue re-check. Acquire/release only, no `seq_cst` (arm64 STLR/LDAR).
- **Interface:** `pub const CACHE_LINE_BYTES: u32 = 128`. `Waiter` struct
  (`next`, `state: Value(u8)`, `resume_fn`/`resume_ctx`;
  `STATE_WAITING`/`STATE_CLAIMED`; `init`→`Waiter`, `tryClaim`→`bool`; comptime
  `@sizeOf<=64`). `Counter extern struct align(128)`: `initInPlace`, `load`→`u32`,
  `decrement`→void (~9), `pushWaiter`→`WaitResult` (~42).
  `WaitResult enum(u8){already_done,parked,self_rescue}`. Private
  `drainAndResume` (~20).
  comptime pins `@sizeOf(Counter)==256` and `@alignOf==128` (L266-267). All fns
  under the cap; return types clean (rule 10 OK).
- **Used by:** `jobs/fiber.zig` (`counters` — embeds `Waiter` as `Fiber.waiter`
  field 0; `Counter` for `job_counter`), `jobs/workers.zig` (`counters` —
  `Counter` re-export, `decrement` driven by the trampoline), and
  `jobs/deque.zig` (`counter` — imports **only** `CACHE_LINE_BYTES`).
  Re-exported as the engine-facing `jobs.Counter` via `jobs.zig`. Reached by
  tests and `parallel_for_bench.zig`. `main.zig` aggregates tests.
- **Cleanup:**
  - [x] (rule 4, M) `drainAndResume` (L303-322) walks `while (node) |w|` with
        **no in-loop cap** — the only guard is `assert(resumed <= 256)` _after_
        the loop, which a corrupt `next` chain never reaches (it spins first).
        Bound the loop itself with an iteration counter that fails fast inside
        the walk. **Done:** added an in-loop `iterations` counter asserted
        `< limits.MAX_FIBERS` before each step (skipped-claim nodes don't bump
        `resumed`, so iterations is the correct bound).
  - [x] (rule 4/15, S) That same guard uses the magic literal `256` instead of
        `limits.MAX_FIBERS`; `counter.zig` doesn't import `limits.zig`. Import it
        and assert against `limits.MAX_FIBERS` so the cap can't drift from the
        real fiber count. **Done:** imported `limits.zig` and replaced both the
        in-loop and post-loop `256` literals with `limits.MAX_FIBERS`.
  - [x] (rule 16, S) `decrement`'s doc (L193-201) repeatedly discusses an `n`
        parameter ("`n` is fixed at 1", "Decrement by one", "bulk decrement"),
        but the v1 signature takes **no `n` argument**. Either trim the doc to the
        actual fixed-1 behaviour or move the bulk-decrement discussion to a
        clearly-marked "future" note. **Done:** trimmed to the fixed-by-1
        behaviour, kept a short clearly-marked future-bulk note.
  - [x] (rule 3, S) Sub-floor assertion density on the thin members: `load`
        (L189), `initInPlace` (L180), `Waiter.init` (L126) each have 0;
        `decrement` has 1. `pushWaiter` (2) and `tryClaim` are fine. Consider a
        paired post-condition on `initInPlace` (`waiters_head == null`) and on
        `drainAndResume` entry. **Done:** added post-conditions to `Waiter.init`
        and `initInPlace`, a layout invariant to `load`/`decrement`, and a paired
        entry assert to `drainAndResume`.
  - (Note OK): `extern` layout is fully pinned (256 B / two 128-B lines / no
    false sharing), `Waiter` size capped at 64 B; the lost-wakeup self-rescue is
    the textbook Lê-et-al re-check and is the module's strongest-documented
    invariant (rule 16 ✓). No allocation, no `usize` on any atomic/wire path
    (rule 15 ✓), aarch64 comptime guard at L67. Production ~327 lines —
    **under** the rule-24 threshold; no split.
- **Status:** CLEANED

## `jobs/deque.zig` (431 lines, rank 1)

- **Does:** Chase–Lev single-owner/multi-thief work-stealing deque, fixed
  comptime power-of-two capacity, `i64` monotonic indices, acquire/release-only
  memory model (Lê et al. 2013 ARM variant). Owner pushes/pops the bottom (LIFO);
  thieves steal the top (FIFO).
- **Interface:** `pub fn DequeResult(comptime T) type` →
  `union(enum){empty, item:T, abort}`.
  `pub fn WorkStealingDeque(comptime T, comptime N: u32) type` → struct with
  `CAPACITY`/`Result`/`MASK`; fields
  `buffer:[N]T`/`bottom`/`top` each `align(128)`; `initInPlace`(~6), `push`→void
  owner (~14), `pop`→`Result` owner (~36), `steal`→`Result` thief (~16),
  `ownerSize`→`u32` (~8). Comptime asserts `N>0`, power-of-two, `@sizeOf(T)<=64`
  (L110-116). All under the cap; the `Result` union (rather than `?T`) is a
  documented rule-10 exception so callers can distinguish `empty` vs `abort`
  (L94-104).
- **Used by:** `jobs/workers.zig` **only** (`work_deque` — instantiated as
  `WorkStealingDeque(Job, 1024)` = the per-`Worker` `Deque`). Deliberately
  **not** re-exported through `mod.zig` ("Chase–Lev is the worker's private
  concurrency primitive"). Inline tests; `main.zig` aggregates.
- **Cleanup:**
  - [x] (rule 3/11, M) `pop` (L171-207) and `steal` (L211-227) — the two
        trickiest concurrent functions — have **zero explicit assertions**. The
        key invariant "b >= t here, so the index is in the populated range" is
        stated as a _comment_ (L195) rather than asserted; rule 11 says assert
        the negative space. Add `assert(idx < N)` before the buffer read in both,
        an `assert(t <= b)` / post-CAS state assert in `pop`. (`push` and
        `ownerSize` already carry their 2.) **Done:** added `assert(t <= b)` +
        `assert(idx < N)` in `pop` and `assert(t < b)` + `assert(idx < N)` in
        `steal`; index math and atomic orderings untouched.
  - [ ] (rule 15, S) **Recorded (covered by the new `assert(idx < N)`).**
        The index computation
        `@intCast(@as(u64, @bitCast(b)) & @as(u64, @bitCast(MASK)))` (L160, L189,
        L218) lands on `usize` for slice indexing — permitted by rule 15's slice
        carve-out and correct, but the `i64→u64→usize` bitcast dance is dense and
        unasserted. A one-line `assert(idx < N)` (above) doubles as readability
        insurance that the mask math is sound.
  - [x] (rule 16, S) "What this module does NOT do" + "Phase 3 workers will pick
        a random victim per steal attempt" (L57-66) is written in the future
        tense, but `workers.pickVictim` already does exactly this. Re-tense to
        present so the doc reflects shipped reality. **Done:** re-tensed the
        victim-selection bullet and the test-section header to present.
  - (Note OK): No allocation — inline `[N]T` buffer, no growable array (the
    conscious fixed-cap variant). Capacity is a real hard cap: `push` asserts
    `b - t < N` (rule 4 ✓), `ownerSize` asserts `size <= N`. `i64` index width is
    the right explicit type and its wrap horizon (~5e15 s) is sketched
    (rule 15 ✓). Cache-line separation of `buffer`/`bottom`/`top` is correct for
    the owner/thief split. Production ~256 lines — **under** the rule-24
    threshold; no split.
- **Status:** CLEANED

## `jobs/jobs.zig` (266 lines, rank 1)

> Renamed from `jobs/mod.zig` during this cleanup (rule 9 / cross-cutting §6).

- **Does:** The public, locked job-system surface — re-exports
  `Counter`/`Job`/`kick`/`waitForCounter` and defines `Config` + `JobSystem`, the
  engine-owned handle that heap-allocates and owns `Pools` (30 MiB) and
  `WorkerSet` (~256 KiB) and drives the init→attach→spawn→shutdown→deinit
  lifecycle. Internals (`Fiber`/`Context`/`Switch`/`contextSwitch`/deque/`Worker`/`Pools`)
  are deliberately **not** re-exported.
- **Interface:** Re-exports `pub const Counter`/`Job`/`kick`/`waitForCounter`.
  `Config = struct{ workers: u32 = @import("../limits.zig").MAX_WORKERS }` (inline
  import in the default).
  `JobSystem = struct{pools:*Pools, workers:*WorkerSet, gpa, attached:bool}` with
  `initInPlace`→`!void` (~22),
  `attachCallingThread`/`spawnHelpers`/`shutdown` (~4 each), `deinit`→void (~5).
  Return types ideal — `!void` only where `gpa.create` can genuinely fail
  (rule 10 ✓).
- **Used by:** `engine.zig` (`jobs` — `JobSystem` create +
  `initInPlace`/`attachCallingThread`/`spawnHelpers`/`shutdown`/`deinit`,
  L677-684 & L1172-1176) and `parallel_for_bench.zig` (`jobs` —
  `Counter`/`Job`/`kick`/`waitForCounter`/`JobSystem`). `main.zig` aggregates its
  tests. These three are the only `@import("jobs/jobs.zig")` sites.
- **Cleanup:**
  - [x] (rule 9, M) Filename `mod.zig` is the banned Rust-ism — rule 9 wants the
        bare domain noun, so this should be `jobs/jobs.zig`, imported as
        `const jobs = @import("jobs/jobs.zig")`. The rename touches exactly three
        call sites (`engine.zig`, `parallel_for_bench.zig`, `main.zig`'s test
        aggregator). Low-risk, high-consistency; recorded as a deliberate
        cross-file rename. (Cross-cutting §6 already flags this.) **Done:**
        renamed the file and updated all three import sites + the header example;
        `zig build test` + `ReleaseFast` green.
  - [x] (rule 16, S) Header claims `JobSystem` "does **not** touch the gpa after
        `initInPlace` returns" (L74-75), but `deinit` calls
        `self.gpa.destroy(self.workers)`/`destroy(self.pools)` (L168-169). The
        intent is "no gpa use on the _frame/tick_ path," which is true — reword to
        say teardown still uses it, so the invariant isn't read as false.
        **Done:** reworded the header to state teardown still uses the gpa.
  - [x] (rule 16, S) "Engine integration" doc (L36-62) opens "Phase 1 didn't use
        this module" — vestigial phase scaffolding now that `engine.zig` wires
        it; trim to the current shape. **Done:** trimmed to the current wiring.
  - [x] (rule 3, S) Lifecycle methods are thin and sit at 1 assert each
        (`attachCallingThread` asserts `!attached`, `shutdown`/`spawnHelpers`
        assert `attached`, `initInPlace` asserts `cfg.workers>0`). Acceptable for
        forwarders, but `initInPlace` could add a paired post-condition
        (`self.attached == false`, pointers non-null) per rule 11. **Done:**
        added the paired post-condition asserts to `initInPlace`.
  - (Note OK): No allocation off the one-shot setup — every later call walks
    pre-allocated state (rule 2 ✓). The interface is a genuinely narrow locked
    surface; internals correctly withheld (rule 10 ✓). `deinit`→`shutdown`
    forwarding is sound and does not double-free against `engine.zig`'s explicit
    `shutdown(); deinit(); destroy()` sequence (`attached` is cleared by
    `shutdown`, so `deinit` skips the re-run). Production ~193 lines — **under**
    the rule-24 threshold; no split.
- **Status:** CLEANED
