# gooey3 — Performance & Benchmark Plan

> Goal: close the measurable gap to AAA engines **within gooey3's locked
> scope** (macOS / Metal / Apple-Silicon FPS, geometry-only). This doc is
> the roadmap for the instrumentation and benchmarks that let us _see_
> where we are and find bottlenecks before they ship.

Companion docs: [`PLAN.md`](./PLAN.md) (design + budget §6),
[`PROGRESS.md`](./PROGRESS.md) (per-pass verdict numbers),
[`ARCHITECTURE_CLEANUP.md`](./ARCHITECTURE_CLEANUP.md) (item 5 created the
`src/telemetry/` home this doc's new modules land in),
[`../CLAUDE.md`](../CLAUDE.md) (the 24 rules). Benchmarks here follow the
same harness conventions as `src/bench/util.zig` (`medianAndP99`,
`printRow` PASS/FAIL) and `src/telemetry/frame_stats.zig`
(statically-allocated windowed rings).

> **Note (post-cleanup):** `frame_stats.zig` moved from `src/` to
> `src/telemetry/` per [`ARCHITECTURE_CLEANUP.md`](./ARCHITECTURE_CLEANUP.md)
> item 5, which exists precisely to host the instrumentation below — every
> new module here (`GpuStats`, click-to-photon, hitch counter) lands in
> `src/telemetry/`. The two bench mains (`src/bot_soak.zig`,
> `src/parallel_for_bench.zig`) stayed at root (the module-sandbox
> constraint documented in that item), so their paths below are unchanged.

---

## 1. The reframe — what "the gap to AAA" actually is

We are **not** behind AAA on raw speed. On the CPU side we are far ahead
of budget: the Pass 8.9 soak uses ~49 µs of a 5 ms frame budget at 8 bots
(~100× headroom). Adding Nanite / Lumen / virtual texturing / mesh
shaders is explicitly **out of scope** (PLAN §1) and that remains correct.

So closing the gap is **not a feature race**. It is three things AAA
studios measure that we currently do not:

| Gap                           | AAA does                                                              | gooey3 today                                                    |
| ----------------------------- | --------------------------------------------------------------------- | --------------------------------------------------------------- |
| **GPU + end-to-end coverage** | per-pass GPU timers, capture tooling, automated perf-regression gates | world-class **CPU** benches, **zero** GPU / latency measurement |
| **Workload realism**          | perf work happens at scale; hunt the cliff where scaling breaks       | benches run tiny scenes (one box-map + a few capsules)          |
| **Latency over throughput**   | click-to-photon is the shipping metric                                | PLAN §6 _estimates_ < 30–50 ms; never measured                  |

Everything below builds the instruments to see these three.

---

## 2. Current state — what is and isn't measured

**Measured well (keep, extend):**

- `src/parallel_for_bench.zig` (`zig build bench`) — job-system frame
  overhead, `parallel_for` scaling (7.06× / 88% at 8 workers), and the
  Phase 4 sim gate (4096-entity integrate + SAP broadphase, ~985 µs).
- `src/bot_soak.zig` (`zig build bot-soak`) — headless 1/8-bot LAN
  deathmatch: sim, net_tick, snapshot_encode, reconcile, under 0% and 5%
  packet loss, with median/p99 gates and CSV output.
- `src/telemetry/frame_stats.zig` — live per-frame windowed min/avg/max of
  CPU work and vsync cadence, flushed to stderr once/second.

**The blind spots (this plan's targets):**

- **Whole-frame GPU time — now measured (Tier 1a, done).** `drawFrame`
  attaches an `addCompletedHandler:` block that reads
  `GPUEndTime - GPUStartTime` into the `GpuStats` ring, logged as a
  `[gpu]` line once/second. PLAN §6's "GPU per frame < 2 ms" can now be
  observed live (the gated p99 bench still pends Tier 3/5).
  **Per-pass** GPU time (`MTLCounterSampleBuffer`, Tier 1b) is **now
  measured too (done)** — `gfx/gpu_counters.zig` decorates each render-
  graph pass with stage-boundary timestamps and resolves them into a
  `[pass]` breakdown beside the `[gpu]` line, so we can see _which pass_
  owns the total. (Both lines still need real-hardware verification —
  the test harness is headless.)
- **Cadence is vsync-pinned and tells us nothing about headroom.**
  `setDisplaySyncEnabled:true` means `nextDrawable` blocks; every frame
  reads ~8.33 ms regardless of load (`telemetry/frame_stats.zig` already
  documents
  this). We cannot tell 0.3 ms of GPU work from 1.9 ms.
- **Click-to-photon latency — now measured (Tier 2, done).** Input
  events are stamped with `NSEvent.timestamp` on the way into the ring
  (`platform/input.zig`); `gfx/present_timer.zig` reads the drawable's
  `presentedTime` from an `addPresentedHandler:` block;
  `telemetry/latency_stats.zig` pairs them 1:1 and reports a
  `[latency]` line + a median/p99/worst summary. `zig build latency`
  is the headless, `perf-gate`-wired deterministic gate (< 50 ms
  NSEvent worst-case). The live NSEvent numbers still need real-device
  verification (headless can't present).
- **Render workloads — now swept (Tier 3, done).** `zig build stress`
  (`src/stress_bench.zig`) drives the production render graph against an
  offscreen `MTLTexture` and sweeps draw calls (1 → `MAX_DRAW_CALLS`),
  instances/draw (1 → `MAX_INSTANCES_PER_DRAW`), triangles (2k → 96k),
  and overdraw (1 → `OVERDRAW_MAX_LAYERS` fullscreen translucent layers,
  via the production blend HUD PSO) toward the `limits.zig` caps,
  reporting per-step CPU-encode and GPU time with cliff detection. Only
  the **entity** sweep is deferred (CPU/ECS-bound, overlaps the Phase-4
  sim gate + `parallel_for_bench`'s 4096-entity gate — not a render-path
  axis).
- **Automated regression gate — now wired (Tier 5, done).**
  `zig build perf-gate` runs `latency` + `bench` + `bot-soak` + `stress`
  and exits non-zero the moment any gated row regresses past its PLAN
  §6 target:
  `bench/util.zig`'s `printRow` now returns its PASS/FAIL verdict, each
  bench folds those into a `Verdict` accumulator, and `exitOnFailure`
  threads the result to the process exit code (which `addRunArtifact`
  surfaces as a build failure). Frame-time stability is gated live by
  `telemetry/hitch_counter.zig`: it counts frames whose CPU work
  overran the present budget and prints a `[hitch]` PASS/FAIL summary
  at engine shutdown. Still by hand: the per-commit verdict snapshots
  in `PROGRESS.md`.

---

## 3. Targets (tie every gate to PLAN §6)

Each benchmark row gates against a `(target_median, target_p99)` pair fed
to `bench/util.zig`'s `printRow`. Targets are pulled from PLAN §6 so this
doc never invents a number the design didn't already commit to.

| Metric                        | Target (median / p99)                      | Source                     |
| ----------------------------- | ------------------------------------------ | -------------------------- |
| GPU per frame                 | < 2 ms / < 4 ms                            | PLAN §6                    |
| CPU render submission         | < 0.5 ms / < 1 ms                          | PLAN §6                    |
| CPU sim (full lobby)          | < 2 ms / < 5 ms                            | PLAN §6                    |
| Click-to-photon (NSEvent, v1) | < 50 ms worst-case                         | PLAN §6                    |
| Click-to-photon (raw HID)     | < 30 ms worst-case                         | PLAN §6                    |
| Triangles drawn               | 30k–80k sustained at budget                | PLAN §6                    |
| Draw calls                    | 50–150 at budget; cap `MAX_DRAW_CALLS=256` | PLAN §6 / `limits.zig`     |
| Frames over budget (hitches)  | 0 over a 30 s run                          | new (frame-stability gate) |
| Allocations after init        | 0 (asserted by sentinel)                   | CLAUDE rule 2              |

---

## 4. Tier 1 — GPU frame timing _(highest leverage; do first)_

The single most valuable instrument to build. Fills PLAN §6's biggest
unverified target and is fully isolated.

### 1a. Whole-frame GPU time ✅ _(done)_

> **Notes from implementing:** landed as `src/telemetry/gpu_stats.zig`
> (the ring + windowed reporter) plus `src/gfx/gpu_timer.zig` (the
> completion-handler glue). Two patterns merged rather than "mirror
> frame_stats" alone: the cross-thread sample handoff is the
> `audio/event_ring.zig` SPSC ring (producer = Metal completion thread,
> consumer = main thread), while all windowing/min/avg/max/report logic
> is consumer-side, mirroring `frame_stats.zig`. The live `[gpu]` line
> reports **min/avg/max** (matching `frame_stats`'s actual output);
> **p99 stays a gate metric** for the offscreen GPU bench (Tier 3/5)
> because `bench/util.zig`'s `medianAndP99` is a higher layer this
> telemetry module must not import.
>
> The completion handler needs an Objective-C block, and there is no
> block runtime (rule 12). `gpu_timer.zig` hand-builds a **global**
> block (`BLOCK_IS_GLOBAL`) per the clang Block ABI: global blocks are
> never `Block_copy`'d, so the one static literal is reused every frame
> with zero allocation (rule 2) — a capturing block would heap-copy per
> frame. The target ring therefore can't be captured; it lives in an
> atomic module global set once by `bind()`, sound because
> `MAX_WINDOWS == 1`. `bind()` resolves the off-thread selectors on the
> main thread (the `objc.sel` cache is not thread-safe); `deinit` calls
> `unbind()` first to close the cross-thread teardown window. A
> `@sizeOf`/`@offsetOf` test pins the block layout so a field reorder is
> a build failure. **Still to verify on real hardware:** the `[gpu]`
> output itself — the test harness is headless, so the block-invoke
> path can't run without a display.

In `gfx/frame.zig` `drawFrame` step 7, before/around `commit`, attach a
completion handler and read `GPUEndTime - GPUStartTime` off the
`MTLCommandBuffer`. Feed it into a new `src/telemetry/gpu_stats.zig` ring
that **mirrors `telemetry/frame_stats.zig`** (same windowed
min/avg/max/p99, statically allocated, power-of-two ring).

```zig
// The completion block runs on a Metal-owned thread, so GpuStats must be
// SPSC-safe / double-buffered — mirror the audio event ring pattern
// (src/audio/event_ring.zig). GPUStartTime/GPUEndTime are 0 until the
// command buffer completes, hence reading them inside the handler.
const gpu_start = objc.msg0(f64, command_buffer, objc.sel("GPUStartTime"));
const gpu_end   = objc.msg0(f64, command_buffer, objc.sel("GPUEndTime"));
```

- **Gate:** `printRow("gpu_frame", ..., target_median = 2ms, target_p99 = 4ms)`.
- **Bottleneck exposed:** total GPU headroom — how much scene we can add
  before missing a 120 Hz frame.
- **CLAUDE notes:** rule 2 (static ring), rule 13/14 (`initInPlace`),
  rule 8 (the handler batches one sample onto a ring; no per-pass syscalls).

### 1b. Per-pass GPU time ✅ _(done)_

Add an `MTLCounterSampleBuffer` (`.timestamp` counter set) and sample
timestamps at the boundaries of each pass in `rg.execute` (`gfx/rg.zig`).
The render graph already enumerates passes (`opaque`, `peers`, `fx`,
`hud`), so this is a natural hook.

- **Deliverable:** per-pass breakdown ("GPU 1.2 ms = opaque 0.3 + fx 0.8 +
  hud 0.1").
- **Bottleneck exposed:** _which_ pass costs — turns "the GPU is slow" into
  an address.

> **Notes from implementing:** landed as `src/gfx/gpu_counters.zig` (the
> `MTLCounterSampleBuffer` machinery + the resolve completion handler)
> plus `src/telemetry/pass_stats.zig` (the per-pass windowed `[pass]`
> reporter, the consumer-side twin of `gpu_stats.zig`). The render graph
> grew a `PassDesc.timing_id`; `gfx/frame.zig` stamps the four named
> passes (`PASS_OPAQUE`…`PASS_HUD`) and `rg.executeOne` decorates each
> timed pass's descriptor.
>
> **Stage-boundary, not draw-boundary sampling.** The plan sketched
> `sampleCountersInBuffer:atSampleIndex:` on the encoder, but Apple
> Silicon render encoders sample at **stage boundaries** (it does not
> advertise `MTLCounterSamplingPointAtDrawBoundary`). So instead of
> calling the encoder, we set `startOfVertexSampleIndex` /
> `endOfFragmentSampleIndex` on the render-pass descriptor's
> `sampleBufferAttachments[0]` and leave the two interior boundaries at
> `MTLCounterDontSample`. `init` gates the whole feature behind
> `supportsCounterSampling:atStageBoundary` + the presence of the
> `timestamp` counter set, answering §12's open question: where counter
> sampling is absent the module is a no-op and Tier 1a still works.
>
> **Ticks → ns by self-calibration.** Rather than chase an absolute
> GPU-tick→ns constant (needs a `sampleTimestamps:` correlation, itself
> approximate and Apple-GPU-generation-specific), the handler reads the
> same trusted `GPUEndTime - GPUStartTime` Tier 1a uses and splits it
> across passes _in proportion to their tick spans_. Per-pass ns sum to
> the whole-frame GPU time by construction — exactly the deliverable's
> "1.2 ms = 0.3 + 0.8 + 0.1" shape — attributing inter-pass gaps
> proportionally. Unit-agnostic, so it can't drift across GPU families.
>
> **Threading reuses the 1a global-block trick, per region.** The
> resolve runs in an `addCompletedHandler:` block on a Metal-owned
> thread, so samples cross back via the `pass_stats` SPSC ring
> (`audio/event_ring.zig` pattern) and all windowing is consumer-side
> (`frame_stats.zig` pattern). A global block can't capture the
> per-frame pass count, and multiple frames are in flight — so we keep a
> ring of `MAX_DRAWABLES + 1` sample-buffer **regions** and one global
> block **per region** with its index baked into a trailing block field
> (read back from the block pointer in `invoke`). The +1 spacing
> guarantees a region's metadata is never overwritten while an older
> frame's handler is still reading it, so the publish is a plain
> `release`/`acquire` on the region's pass count. CPU-only unit tests
> pin the block ABI offsets, the region/sample-index math, the
> span-validity filter, and the proportional-split conversion.
> **Still to verify on real hardware:** the `[pass]` output and the
> resolved-timestamp path — headless tests can't invoke the block.

---

## 5. Tier 2 — Click-to-photon latency ✅ _(done)_

Measure what players feel, not just throughput.

> **Done.** Two correlated mach-clock timestamps, paired into a
> click-to-photon number for the frame that first reflects an input:
>
> - **Photon side ✅** — `gfx/present_timer.zig` attaches an
>   `addPresentedHandler:` block (the same hand-rolled global Block ABI
>   as `gfx/gpu_timer.zig`, Tier 1a) to each frame's drawable and reads
>   `presentedTime` — the _actual scanout_ instant — off it on the
>   Metal-owned handler thread.
> - **Input side ✅** — `platform/input.zig` stamps `NSEvent.timestamp`
>   (× 1e9 → the same ns scale as `platform/clock.zig`) into every
>   event as it enters the ring; the frame loop
>   (`engine/frame_loop.zig`) tracks the _oldest_ fresh fire/look
>   (`mouse_move` / `mouse_button_down`) timestamp it drains and threads
>   it through `drawFrame` to the present.
> - **Metric ✅** — `presentedTime − input_timestamp`, correlated in
>   `src/telemetry/latency_stats.zig` (alongside `frame_stats.zig` /
>   `gpu_stats.zig`). One cross-thread SPSC ring carries photon
>   timestamps (mirroring `gpu_stats`); the input timestamps ride a
>   main-thread FIFO and are paired **1:1** with photons at drain time
>   (presents complete in submission order), so all the arithmetic stays
>   single-threaded. The live engine logs a `[latency]` line once/second
>   and a median / p99 / **worst** summary at shutdown (`zig build run`).
> - **Deterministic variant ✅** — `zig build latency`
>   (`src/latency_bench.zig`) is headless and CI-runnable: it derives the
>   pipeline depth from the engine's own constants (`SIM_HZ`,
>   `MAX_DRAWABLES`, the 120 Hz design-target refresh), feeds the
>   resulting distribution through the _production_ `latency_stats`
>   correlation, and gates the worst-case. Folded into `perf-gate`.
> - **Gate ✅** — < 50 ms (NSEvent) worst-case (`latency_stats`
>   `GATE_NS_NSEVENT`); the modelled worst sits at ~41 ms. The < 30 ms
>   raw-HID tightening moves the constant when that path lands.
> - **Bottleneck exposed:** pipeline depth — the deterministic model
>   makes the triple-buffer (`MAX_DRAWABLES`) + vsync + sim-offset terms
>   explicit, so deepening any of them past budget turns the gate red.
>
> **Trade-offs / still pending.** The live NSEvent path is a _witness_,
> not a CI gate — it needs a display and a human moving the mouse, so
> (like the Tier 5 hitch counter) it logs PASS/FAIL at shutdown rather
> than failing a build; the headless deterministic harness is the gated
> form. The deterministic worst-case is a constant-derived _model_, not
> a real present (headless can't scan out) — it gates the pipeline-depth
> constants + the correlation code, and the real numbers come from the
> live `[latency]` line on hardware (still needs real-device
> verification, like Tier 1's GPU timers).

---

## 6. Tier 3 — Render scaling / stress benches _(how we find cliffs)_ ✅ _(done)_

The current scene is one box-map + a few capsules. Bottlenecks hide at
scale. The **stress-scene generator** sweeps one axis at a time and
reports CPU-encode + GPU time per step, so the knee in the curve is
visible.

> **Done (`zig build stress`, `src/stress_bench.zig`).** Headless and
> offscreen — it builds an `MTLTexture` color+depth pair (no
> `CAMetalLayer`, no window) and runs the _production_ render graph
> (`gfx/rg.zig`) over synthetic geometry, so the numbers reflect the
> real encode path. The opaque-pipeline axes draw a camera-facing grid;
> the overdraw axis composites fullscreen translucent layers through the
> _production_ HUD PSO (`gfx/pipelines.zig` `HudPso` — blend on, no
> depth) in one instanced draw, isolating fill rate from submission. GPU
> time is read synchronously (`commit` → `waitUntilCompleted`, then the
> `GPUEndTime − GPUStartTime` delta); CPU-encode is wall-clock around
> graph build + execute; both reduce through `bench/util.zig`'s
> `medianAndP99`. Four of the
> five axes below are implemented (draw calls, instances, triangles,
> overdraw); a superlinear-jump heuristic flags the first cliff per axis
> (shared `CliffTracker`), and the in-budget step of each opaque sweep
> emits a PLAN §6 `printRow` gate (CPU render submission @128 draws, GPU
> per frame @80k tris). The overdraw sweep is intentionally ungated —
> there is no published per-layer fill budget and the whole-frame GPU
> budget is already gated by the triangle sweep — so it is exploratory,
> like the instance sweep. The remaining **entity** axis is CPU/ECS-
> bound, not a render-path axis (it overlaps the Phase-4 sim gate +
> `parallel_for_bench`'s 4096-entity gate), so it stays out of this
> offscreen _render_ harness. The trade-off (PERF §12): offscreen means
> `nextDrawable` / present cost is **not** captured — that is Tier 2's
> job.

| Sweep            | Range (tie to `limits.zig`)                      | Bottleneck exposed                         | Status                         |
| ---------------- | ------------------------------------------------ | ------------------------------------------ | ------------------------------ |
| Draw calls       | 1 → `MAX_DRAW_CALLS` (256)                       | Metal encoder / PSO-bind cost per call     | ✅                             |
| Instances / draw | 1 → `MAX_INSTANCES_PER_DRAW` (4096)              | instancing path, vertex fetch              | ✅                             |
| Triangles        | up to 80k+ (PLAN §6)                             | vertex throughput                          | ✅                             |
| Overdraw         | 1 → `OVERDRAW_MAX_LAYERS` (64) fullscreen layers | fill rate + TBDR tile behaviour            | ✅                             |
| Entities         | up to `MAX_ENTITIES` (4096)                      | ECS iteration, broadphase, snapshot encode | deferred (CPU/ECS, not render) |

- **Deliverable:** a table per axis, e.g. `draw calls: 32→0.2 ms,
64→0.4 ms, 128→0.9 ms, 256→2.8 ms ← cliff`.
- **The cliff _is_ the bottleneck.** It tells us whether to batch harder
  (CLAUDE rule 8), instance more, or merge passes — with data, not a guess.
- **CLAUDE note:** rule 7 (back-of-envelope first: predict the slope, then
  measure where reality diverges).

---

## 7. Tier 4 — CPU system-level micro-benches _(formalize what we have)_

Promote individual hot systems to gated rows at **max caps**. Several
already have oracle tests to validate correctness alongside speed.

- BVH raycast throughput (rays/ms) near `MAX_BVH_NODES`.
- SAP broadphase at 4096 entities — validate against the N² oracle in
  `sim/physics.zig` (`aabb_overlap_count`).
- Capsule-vs-mesh sweep cost per query (`sim/capsule.zig`).
- Snapshot delta encode at 32 players — currently our largest per-tick cost
  (~33 µs in the 8-bot soak); it earns its own gate
  (`net/snapshot_delta.zig`).
- **Cache / bandwidth angle:** snapshot encode and ECS iteration at full
  `MAX_ENTITIES` are where cache misses surface. Pull real counters from
  Instruments' Metal System Trace / `kperf` rather than reinventing them
  (see §10).

---

## 8. Tier 5 — Regression gates + frame-time stability _(the most "AAA" step)_ ✅ _(perf-gate + hitch counter done)_

What separates a fast engine from a _shippable_ one is that perf cannot
silently regress.

- **`zig build perf-gate` ✅ _(done)_.** Runs `latency` + `bench` +
  `bot-soak` + `stress` and **exits non-zero on any `[FAIL]`**.
  `bench/util.zig`'s
  `printRow` now returns its verdict; each bench folds the rows into a
  `Verdict` accumulator and calls `exitOnFailure`, which threads the
  result to the process exit code. `addRunArtifact` surfaces that as a
  build failure, so a single regressed row turns the whole gate red.
  Run it in CI with `-Doptimize=ReleaseFast` (the gates encode
  ReleaseFast budgets — a Debug `perf-gate` FAILs by design, which is
  also the no-edit way the exit-code path was verified). Note this
  also means the standalone `bench` / `bot-soak` / `stress` steps now
  exit non-zero on a FAIL, not just `perf-gate`.
- **Per-commit verdict snapshots:** _still_ automate what `PROGRESS.md`
  does by hand today (the one remaining Tier 5 to-do).
- **Hitch counter ✅ _(done)_.** `telemetry/hitch_counter.zig` counts,
  over the whole run, frames whose per-frame CPU work overran the
  present budget (`1 / display_refresh_hz`, e.g. 8.33 ms at 120 Hz) and
  tracks the **worst frame** + **frames-over-budget**. It gates CPU
  _work_, not wall-clock cadence: with `setDisplaySyncEnabled:YES`
  cadence is vsync-pinned (§2), so a `> budget` test on cadence flags
  half the frames on jitter — whereas work-over-budget is exactly the
  condition that forces a dropped frame, and sits ~100× under budget in
  steady state. `engine.run` prints a `[hitch] summary: … [PASS/FAIL]`
  line at shutdown (and a windowed `[hitch]` line once/second beside
  `[fps]`/`[gpu]`), turning `frame_stats.zig`'s "a single 16 ms hitch is
  the only thing we care about" into a gate, not a comment.
- **Gate:** 0 frames over budget across a 30 s run; allocations-after-init
  stays 0 (the sentinel allocator already aborts otherwise — wiring its
  `trap_count` into the gate as a belt-and-suspenders check is still
  open).

> **Live vs. headless.** The hitch gate instruments the windowed engine
> (`zig build run`) and has no headless form, so it is _not_ part of
> `perf-gate` (which must run in CI without a display). The two gates
> are complementary: `perf-gate` locks the offscreen CPU/GPU benches,
> the hitch counter witnesses the live frame loop.

---

## 9. Suggested implementation order

| #   | Item                                         | Tier | Why this order                                  |
| --- | -------------------------------------------- | ---- | ----------------------------------------------- |
| 1   | GPU frame timer + `GpuStats` ring ✅         | 1a   | small, isolated, fills the biggest blind spot   |
| 2   | Per-pass GPU counters ✅                     | 1b   | turns "GPU is 1.2 ms" into "FX is 0.8 ms of it" |
| 3   | Stress-scene sweep harness ✅                | 3    | finds the actual render cliffs                  |
| 4   | `perf-gate` exit code + hitch counter ✅     | 5    | locks the gains in against regression           |
| 5   | Click-to-photon (NSEvent + deterministic) ✅ | 2    | the latency story                               |
| 6   | CPU micro-bench rows (BVH, capsule, encode)  | 4    | rounds out per-system coverage                  |

---

## 10. Tooling — lean on macOS, don't rebuild it

The benches above are the **automated regression net**. For _root-causing_
a regression, use Apple's tools — they are not a dependency (CLAUDE rule 12
governs shipped code, not the dev workflow):

- **Instruments → Metal System Trace** — CPU/GPU timeline, encoder cost,
  stalls, bandwidth.
- **Xcode GPU frame capture / GPU counters** — occupancy, fill rate, tile
  memory, overdraw.

Rule of thumb: the benches tell us **that** something regressed and **which
axis**; Instruments tells us **why** on the GPU. Use both, not either.

---

## 11. Non-goals (so the plan stays honest)

- We are **not** adding AAA _features_ (Nanite/Lumen/VT/mesh shaders) —
  PLAN §1 rules them out and the scope is deliberate.
- We are **not** chasing average FPS. The metrics that matter are p99,
  worst-case frame, click-to-photon, and headroom-at-budget.
- Benchmarks must obey the engine's own rules: statically allocated rings
  (rule 2), hard caps (rule 4), median/p99 not EMA (rule 7), and PASS/FAIL
  verdicts wired to CI (rule 23: warnings — and now regressions — are bug
  reports).

---

## 12. Open questions

- **GPU timer thread-safety:** confirm the double-buffer vs. SPSC-ring
  choice for `GpuStats` (the completion block runs off-thread). Mirror
  `audio/event_ring.zig`.
- **Stress harness placement:** _addressed (Tier 3)._ Built **offscreen**
  (`src/stress_bench.zig` renders to an `MTLTexture`, not a drawable) so
  it runs headless in CI like `bot-soak`. The accepted cost is that
  `nextDrawable` / present time is not measured here — deferred to Tier 2
  (click-to-photon), which owns the present path. A windowed variant
  remains possible if present-cost scaling ever needs its own sweep.
- **Counter-set availability:** _addressed (Tier 1b)._ `gfx/gpu_counters.zig`
  gates per-pass timing behind `supportsCounterSampling:atStageBoundary`
  plus the presence of the `timestamp` counter set, and no-ops when
  either is absent — Tier 1a's whole-frame `GPUStartTime/GPUEndTime`
  remains the fallback. Still pending: confirm on real hardware that the
  target Apple GPU families actually report the `timestamp` set (the
  headless test harness can't probe a device).
