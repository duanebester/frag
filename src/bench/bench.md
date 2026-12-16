# Bench Module Audit — frag

The per-module findings for the **rank 5 bench / soak harnesses** — the four
executable bench mains at `src/` root (`stress_bench.zig`,
`parallel_for_bench.zig`, `latency_bench.zig`, `bot_soak.zig`) plus the shared
harness code in `src/bench/` — split out of
[`../../docs/MODULE_AUDIT.md`](../../docs/MODULE_AUDIT.md) so the findings live
next to the code they describe.

This is part of the rank 5 slice of the whole-tree audit. The methodology,
lenses, investigation commands, and progress tracker stay in the parent
[`MODULE_AUDIT.md`](../../docs/MODULE_AUDIT.md); only the filled-in bench
findings live here. Cleanup is graded against the 24 rules in
[`../../CLAUDE.md`](../../CLAUDE.md). The engine proper + entry point live in
[`../engine/engine.md`](../engine/engine.md).

The bench mains are executable module roots (a Zig module's `@import` sandbox is
the directory of its root source file, so they stay at `src/` root — see
`build.zig`'s `rankForRootFile`). For these harnesses, **allocation at init /
per-pass setup is acceptable**; allocation inside a measured/per-tick loop and
uncapped loops are still findings (rules 2/4).

> **`CLEANED*`** marks a module whose in-file small+safe findings shipped and
> were validated, but which still carries a deferred rule-24 file split, rule-5
> function split, or cross-file rename. Per `MODULE_AUDIT.md` §2 those land as
> their own focused commits.

---

## `bench/bot_driver.zig` — DELETED

The 32-line re-export shim for `ai/bot.zig`'s `BotDriver` was deleted under the
§6 cross-cutting finding; both soak harnesses (`bot_soak.zig`,
`bench/soak_peer.zig`) now import `ai/bot.zig` directly. GREP-VERIFIED: no `.zig`
imports `bench/bot_driver.zig`, the file is gone, and `main.zig`'s test
aggregator no longer references it. The tracker row in `MODULE_AUDIT.md` §7 is
retired. The residual rule-9 rename is now done — both harnesses bind the
canonical module as `ai_bot` (matching `engine.zig`), see below.

---

## `parallel_for_bench.zig` (690 lines, rank 5)

- **Does:** `zig build bench` — the job-system + sim budget gates. Times kick(1)/kick(64)/wait primitives, a `parallel_for` scaling sweep over 1 M elements at worker counts {1,2,4,8}, a 256-job frame-shaped round-trip, and a 4096-entity `integrate_motion + integrate_aabbs + SAP broadphase` sim tick, folding each gated row into a `bench_util.Verdict` that exits non-zero on regression.
- **Interface:** `pub fn main() !void` only (no rule-5 violations; longest is `runPrimitiveBenches` ~56). Private workload types/leaves; no `pub const`. Hot leaves (`tileJob`/`tileExpected`) already extracted over primitives (rule 20).
- **Used by:** GREP-VERIFIED — build-only: `bench_exe` root + `run_bench` (`build.zig`), `bench`/`perf-gate` steps. **Not** in `zig build test` (no `addTest`, no inline tests); its correctness check is a runtime `@panic` in `benchParallelForOnce`. Validated this pass by running `zig build bench` (Debug) + `-Doptimize=ReleaseFast`.
- **Cleanup:**
  - [x] (rule 17 / rule 3, **M — correctness**) **Debug abort fixed.** `benchCollisionOnce` called the **per-chunk** primitives `physics.integrate_motion` / `integrate_aabbs` with `limits.MAX_ENTITIES` (4096), but both assert `count <= limits.ENTITIES_PER_CHUNK` (1024) — a precondition added during the rank-3 sim/physics audit that the bench was never updated for — so `zig build bench` aborted in Debug (`reached unreachable code`). — Done: the bench now drives both integrate calls one `ENTITIES_PER_CHUNK` slice at a time (`@divExact(MAX_ENTITIES, ENTITIES_PER_CHUNK) = 4` chunks), exactly as the tick does; total integrated work is identical (4096 entities) and the whole-frame SAP call is unchanged (`aabb_overlap_count_sap` asserts `count <= MAX_ENTITIES`, so `MAX_ENTITIES` is correct there). Validated: Debug now runs to completion; `-Doptimize=ReleaseFast` gate has **all 7 rows PASS** (sim tick 991 µs median, under the 1 ms target). In ReleaseFast the asserts compile out, so the old whole-array call read valid contiguous memory and silently "passed" — the fix makes the per-chunk _contract_ hold under both modes.
  - [x] (rule 3, M) Assertion floor on the measured leaves — `benchKick1Push`/`benchKick1RoundTrip`/`benchKick64Push`/`benchWaitAlreadyZero`/`benchFrame` carried 0 asserts, and `benchParallelForOnce` 0. — Done: added `assert(samples.len > 0)` to each `bench*(samples)` leaf (the timing loop produces no sample for an empty slice) and `assert(slots.len == job_arr.len)` + `assert(job_arr.len > 0)` to `benchParallelForOnce`. Validated at runtime via `zig build bench` (the run reaches the parallel_for + collision sections, well past every added assert).
  - [x] (rule 9, S) `js: *jobs.JobSystem` abbreviation at three call sites (`runPrimitiveBenches`/`runFrameBench`/`runOneScaling`) — `job_system` reads correctly. — Done: renamed the local at all three sites; GREP-VERIFIED no `js` token remains. Compile-checked (`zig build-exe … -fno-emit-bin`, rc 0).
  - [ ] (rule 16, S) Header narrates `Phase 3 + Phase 4 Pass 3` / `Pass 4.4` gate history. — deferred: prose rewrite, judgement on how much history to keep.
  - [ ] (rule 3, M) Remaining 0-assert drivers (`run*`, `seedCollisionWorkset`, `benchCollisionOnce`, `tileJob`). — deferred: larger batch; validate each under `zig build bench`.
  - Clean elsewhere: no allocation inside any measured loop (every `alloc`/`create` is in the `run*` setup before the timed loop, acceptable harness init, rule 2); every loop capped (warmups, worker counts gated by `MAX_WORKERS`, sample loops by `ITERATIONS_*`, seed by `MAX_ENTITIES`, rule 4); the SAP scratch is `initInPlace`-zeroed before use (rule 21); explicit `u32`/`u64` widths (rule 15); ~690 production lines, no rule-24 split.
- **Status:** CLEANED\*

## `latency_bench.zig` (400 lines, rank 5)

- **Does:** `zig build latency` — the perf-tier-2 deterministic click-to-photon harness. Derives worst-case pipeline depth from engine constants (`SIM_HZ`, `MAX_DRAWABLES`, modelled refresh + the `INPUT_WAIT_FRAMES`/`COMPOSITOR_FRAMES`/`SIM_QUANTIZE_TICKS` calibration knobs), feeds a synthetic `BEST_NS..WORST_NS` distribution of 512 input→present pairs through the **production** `telemetry/latency_stats.zig` correlation, and gates the read-back worst case against the 50 ms NSEvent budget.
- **Interface:** `pub fn main() !void` (~64 lines). Private `runDistribution` (noinline), `sampleLatencyNs` (pure leaf), `medianAndP99` (returns a clean `{median, p99}` value pair, rule 10). It is the only external consumer of `latency_stats.GATE_NS_NSEVENT` + `SUMMARY_CAPACITY`.
- **Used by:** GREP-VERIFIED — build-only: `latency_exe` root + `run_latency` (`build.zig`); its 3 tests are folded into `zig build test` via `b.addTest(.{ .root_module = latency_exe.root_module })`. Not imported by any `.zig`.
- **Cleanup:**
  - [x] (rule 16, S) Doc drift — sentence-initial `Lever 3`/`Lever 4`/`Lever 5b` and bare mid-sentence `lever 4`/`lever 5b` inconsistent with the body's `perf lever N` form. — Done: normalized to `perf lever {4,5b}` mid-sentence and `Perf lever {3,4,5b}` sentence-initial.
  - [x] (rule 3, S) `sampleLatencyNs` carried only the `k < SAMPLE_COUNT` precondition. — Done: bound the result and added the post-condition `assert(result >= BEST_NS)` (linear interp off the best case is a non-negative offset). Test-validated by the folded `spans best..worst` test.
  - [ ] (rule 1, S) `medianAndP99` near-duplicates the `bench_util` reducer — justified (it reads the ring's internal `recent_ns[0..recent_len]` window, not a `Sample` slice; the header says so). Keep.
  - Exemplary otherwise: only state is the inline ~36 KiB `LatencyStats` ring through an out-pointer + `noinline runDistribution` (rule 14); no per-iteration allocation, sweep capped at `SAMPLE_COUNT` (comptime-asserted `<= SUMMARY_CAPACITY`, rule 4); `runDistribution` post-asserts the full correlation invariant (`total_samples == SAMPLE_COUNT`, `pairing_faults == 0`, `total_no_input == 0`, rule 3/11); explicit `u64` ns throughout (rule 15); ~365 production lines, no rule-24 split.
- **Status:** CLEANED

## `stress_bench.zig` (1220 lines, rank 5)

- **Does:** `zig build stress` — the perf-tier-3 render stress-scene sweep. Drives the **production** render graph (`gfx/rg.zig`) + opaque PSO (`gfx/pipelines.zig`) + HUD blend PSO against an offscreen `MTLTexture` color+depth pair, sweeping one render axis at a time (draw calls, instances/draw, triangles, overdraw layers) toward its `limits.zig` cap, printing CPU-encode + synchronous GPU time per step and flagging the first superlinear "cliff". Headless (no window/event pump) so it runs in CI with a GPU.
- **Interface:** `pub fn main() !void` only (120 lines — the one rule-5 violation; every other fn is ≤ ~64). `!void` is the correct entry shape (rule 10). All types private; no `pub const`. Hot draw loop extracted over primitives (`encodeDrawLoop`, rule 20).
- **Used by:** GREP-VERIFIED — build-only: `stress_exe` root + `run_stress` (`build.zig`), with its pure-helper tests folded into `zig build test` via `addTest` on the exe root module. Not imported by any `.zig`.
- **Cleanup:**
  - [x] (rule 16, S) Doc drift — header `Tier 2's` (L17) and `Tier 1a` (L34) survived the §6 citation strip. — Done: normalized to `perf tier 2's` / `perf tier 1a`.
  - [ ] (rule 24, L) **Oversized file — missed by the §6 list.** Tests start ~L1154, so **~1150 production lines**, over the ~1000 threshold (the §6 oversized-files list counted total LOC and omitted it). Seam: the device-free pure helpers — synthetic geometry (`gridVertexCount`/`gridIndexCount`/`buildGrid`) + cliff detection (`isCliff`/`CliffTracker`) and their five tests — extract cleanly into a sibling leaf (e.g. `stress_grid.zig`), shedding ~150 production lines while staying under `zig build test`. — deferred: touches the `build.zig` test-fold wiring.
  - [ ] (rule 5, M) `main` is 120 lines (GPU init → 2 PSOs → grid upload → 4 sweep calls). Extract `setupScene`/`runAllSweeps`. — deferred: structural refactor of the orchestrator.
  - [ ] (rule 3, S) Sub-2-assert fns — the worthwhile adds are `runSweep` (assert the PSO/graph preconditions before the loop) and `uploadOneGrid` (`vc > 0`/`ic > 0`); the pure print/format helpers have no meaningful precondition (defensible per rule 3 "where sensible"). — deferred.
  - Clean elsewhere: assertion-rich on the data plane (`encodeStress` 6, `encodeDrawLoop` 4, `gpuInitInPlace` 8+); every sample buffer is a fixed `[ITERATIONS]Sample` stack array with no per-step allocation (the only allocs are `uploadOneGrid`'s CPU grid arrays, freed after the `MTLBuffer` upload, `defer`-grouped per rule 22); every step list is comptime-asserted to end at its `limits.zig` cap (rule 4); the `setVertexBytes:` upload is comptime + point-of-use asserted under Apple's 4 KiB ceiling (rule 4/21); explicit `u32`/`u64`/`c_ulong` widths (rule 15).
- **Status:** CLEANED\*

## `bot_soak.zig` (701 lines, rank 5)

- **Does:** `zig build bot-soak` — builds 1 host + 7 client `SoakPeer`s on loopback and drives them through the real handshake/netTick/tickOnce/clientSendInput/reconcile pipeline for 60 s (7680 ticks @ 128 Hz) at 0 % and 5 % loss, emitting a gated verdict table + per-tick CSV, plus a 1-bot baseline to gate the 8-bot/1-bot scaling ratio.
- **Interface:** `pub fn main(init: std.process.Init) !void` only. Everything else private: tunables, `TickRecord` (extern, `@sizeOf == 28` comptime-pinned), `TickRecords`, and the soak/summarise/CSV helpers. Clean single-export surface (rule 10).
- **Used by:** GREP-VERIFIED — build-only: `bot-soak` step (`build.zig`); not imported, and **not** in `zig build test` (exe-only, no tests). Consumes `soak_peer.*`, `bench_util.*`, `network`/`tick`/`transport`/`accel`/`box_map`/`clock`, and `ai/bot.zig` (aliased `bot_driver`).
- **Cleanup:**
  - [x] (rule 16, S) Casing drift — a lone capitalized `Tier 5` (L523) against the file's own `perf tier 5`. — Done: normalized to `perf tier 5`.
  - [ ] (rule 3, M) Assertion gaps under the floor — `main`, `drainSoakTicks` (the hot per-tick loop), `runClientsOneTick`, `writeCsv`, `printScalingGate` all carry 0 asserts; `summariseAndPrint` 1. — deferred: bot-soak is off the test graph and a 60 s+ soak, so unvalidated runtime asserts would be debt (rule 1 — solve correctly, don't ship asserts I can't exercise this pass); fold into the focused follow-up commit that also does the rule-5 split below.
  - [ ] (rule 5, M) `runSoakPass` is ~75 code lines (its own doc-comment claims 56). Extract the client-construction loop into a `buildClients` helper. — deferred: `errdefer` ownership, needs care.
  - [x] (rule 9, M) Import alias `const bot_driver = @import("ai/bot.zig")` named the canonical module after the **deleted** shim; `engine.zig` binds the same module `ai_bot`. — Done: renamed the binding + its two `.next` call sites to `ai_bot`, landed atomically with the `soak_peer.zig` rename. Compile-checked (`zig build-exe … -fno-emit-bin`, rc 0).
  - [ ] (rule 16, M) Header phase scaffolding (`Pass 8.9` / `PLAN §7 Phase 8` / `PROGRESS.md` throughout + the runtime banner). — deferred: pervasive prose rewrite.
  - Clean elsewhere: no allocation in the per-tick loop (`drainSoakTicks`/`runClientsOneTick` only read/measure; `gpa.create`/`alloc` are confined to `runSoakPass`/`summariseAndPrint` setup, acceptable for a harness, rule 2); every loop capped by `SOAK_TICKS`/`records.count`/`MAX_NET_PLAYERS` (rule 4); `TickRecord` is `extern` with explicit `u32`/`u16` widths, `@sizeOf == 28` pinned, no padding holes (rule 15/21); `clampU32`/`clampU16` are primitive-arg inline leaves (rule 20).
- **Status:** CLEANED\*

## `bench/soak_peer.zig` (747 lines, rank 5)

- **Does:** `SoakPeer` — a miniaturised engine (per-peer `archetype.World`, `Snapshots`, sim/net rings, `SimState`, `NetState`, `BotDriver`) holding the same heap allocations the real `Engine` owns minus Metal/AppKit/CoreAudio/render. Provides init/deinit, per-tick helpers (latest-snapshot, audio drain, server reconcile), and the multi-peer handshake driver for the bot-soak harness.
- **Interface:** `pub const HANDSHAKE_STEP_CAP: u32`; `pub const SoakPeer`; `pub const MultiPeerDriveResult` (`{ ok: bool, final_tick: u32 }`); fns `soakPeerInitInPlace` (noinline, `!void`), `soakPeerDeinit` (`void`), `soakPeerLatestPublished` (`?*const WorldSnapshot`), `soakPeerDrainAudio` (`u32`), `reconcilePeerPlayersHarness` (`void`), `driveHandshakeMultiPeer` (`MultiPeerDriveResult`). Returns simple (rule 10); all fns under 70 code lines.
- **Used by:** GREP-VERIFIED — `bot_soak.zig` consumes the runtime surface; `main.zig` force-imports it for `zig build test` (it carries 5 inline tests). No dead public symbol — every export is hit from `bot_soak.zig`. Imports `ai/bot.zig` (aliased `bot_driver`).
- **Cleanup:**
  - [x] (rule 16, S) Stale reference to the **deleted** `bench/bot_driver.zig` in a comment (L251). — Done: repointed to `ai/bot.zig`.
  - [x] (rule 3, S) `soakPeerDrainAudio` carried 0 asserts. — Done: added the loop-bound post-condition `assert(drained <= audio_event.Capacity)` (a break leaves `< Capacity`, a full drain `== Capacity`).
  - [x] (rule 9, M) Import alias `const bot_driver = @import("../ai/bot.zig")` named the canonical module after the deleted shim (touched `driver`/`botDriverInitInPlace`/`next`). — Done: renamed the binding + the `BotDriver` field type + the `botDriverInitInPlace`/`next` call sites to `ai_bot`, coordinated atomically with `bot_soak.zig`. Test-validated (`zig build test` green — `soak_peer.zig`'s 5 inline tests exercise the renamed sites).
  - [ ] (rule 16, M) Header phase scaffolding (`Pass 8.9`/`Pass 4.4`/`PROGRESS.md`). — deferred: present-tense rewrite.
  - [ ] (rule 3, S) The 3-line `switch` wrappers (`soakPeerInitNet`/`soakPeerAllocHistories`/`soakPeerAttachSimSurfaces`) sit under the floor; they handle their negative space via `.offline => unreachable` (rule 11) but carry no `assert`. — deferred: a second assert risks contrived filler; triage rather than box-tick.
  - Clean elsewhere: all allocation is in `soakPeerInitInPlace`/`soakPeerInitNet`/`soakPeerAllocHistories` (init only); per-tick helpers never allocate (rule 2); both runtime loops capped (`audio_event.Capacity`, `HANDSHAKE_STEP_CAP`, rule 4); `socket.Endpoint` literals set `._pad = 0` (rule 21); `initInPlace` is `noinline` + field-by-field out-pointer (rule 13/14); ~491 production lines (tests start ~L492), no rule-24 split.
- **Status:** CLEANED\*

## `bench/util.zig` (289 lines, rank 5)

- **Does:** Shared bench timing utilities lifted out of `parallel_for_bench.zig`: the unit-pinned `Sample` (`u64` ns), the in-place `medianAndP99` order-statistic reducer, the `fmtNs` ns/µs/ms unit picker, the `printRow`/`printInfoRow` verdict formatters, and the `Verdict` pass/fail accumulator that threads to the `perf-gate` exit code.
- **Interface:** `pub const Sample`; `pub fn medianAndP99` (returns `{median, p99}`); `pub fn fmtNs` (returns `{value, unit}`); `pub fn printRow` (`bool`); `pub const Verdict` with `record`/`anyFailed`/`exitOnFailure`; `pub fn printInfoRow` (`void`). Private `reportPrint` (gates prints behind `!builtin.is_test`). All fns well under 70 lines.
- **Used by:** GREP-VERIFIED — all four bench mains import it; `main.zig` force-imports it for tests; `build.zig` documents the `Verdict`/`exitOnFailure` exit-code path. External consumer counts: `Sample` 7, `medianAndP99` 8, `fmtNs` 3, `printRow` 5, `Verdict` 11, `printInfoRow` 5, `exitOnFailure` 4, `record` 25 — **`anyFailed` 0**.
- **Cleanup:**
  - [x] (rule 3, S) `medianAndP99` carried only the `samples.len > 0` precondition while indexing `samples[median_idx]`/`samples[p99_idx]`. — Done: added the paired index-bound asserts (`median_idx < len`, `p99_idx < len` — both provable for any non-empty slice). Test-validated (util's own inline tests call it).
  - [ ] (rule 1/10, S) `Verdict.anyFailed` has **zero** production/external consumers (referenced only by its own inline test); `exitOnFailure` owns the real gate. Per the §5 deletion policy a test-only symbol is a deletion candidate (inline `v.rows_failed > 0` at the test). — deferred: judgment call vs. a locked bench-API surface.
  - [ ] (rule 16, S) Header `Pass 8.9`/`Pass 4` refs, and `printInfoRow`'s doc lists a `lagcomp_rewind` info row that `bot_soak.zig` never emits. — deferred: trim with the cross-file doc pass.
  - Clean elsewhere: `reportPrint`'s `!builtin.is_test` gate is a deliberate control-plane (rule 8) choice; `Verdict.record`/`anyFailed`/`exitOnFailure` assert the `rows_failed <= rows_gated` invariant positively (rule 11); `Sample`/ns math is `u64`-only with explicit widths (rule 15); ~226 production lines, no rule-24 split.
- **Status:** CLEANED\*
