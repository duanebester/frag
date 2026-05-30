# gooey3 — Performance & Benchmark Plan

> Goal: close the measurable gap to AAA engines **within gooey3's locked
> scope** (macOS / Metal / Apple-Silicon FPS, geometry-only). This doc is
> the roadmap for the instrumentation and benchmarks that let us _see_
> where we are and find bottlenecks before they ship.

Companion docs: [`PLAN.md`](./PLAN.md) (design + budget §6),
[`PROGRESS.md`](./PROGRESS.md) (per-pass verdict numbers),
[`../CLAUDE.md`](../CLAUDE.md) (the 24 rules). Benchmarks here follow the
same harness conventions as `src/bench/util.zig` (`medianAndP99`,
`printRow` PASS/FAIL) and `src/frame_stats.zig` (statically-allocated
windowed rings).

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
- `src/frame_stats.zig` — live per-frame windowed min/avg/max of CPU work
  and vsync cadence, flushed to stderr once/second.

**The blind spots (this plan's targets):**

- **GPU frame time is entirely unmeasured.** `gfx/frame.zig`'s `drawFrame`
  commits the command buffer fire-and-forget — no `addCompletedHandler:`,
  no `GPUStartTime`/`GPUEndTime`, no `MTLCounterSampleBuffer`. PLAN §6's
  "GPU per frame < 2 ms" is unverified.
- **Cadence is vsync-pinned and tells us nothing about headroom.**
  `setDisplaySyncEnabled:true` means `nextDrawable` blocks; every frame
  reads ~8.33 ms regardless of load (`frame_stats.zig` already documents
  this). We cannot tell 0.3 ms of GPU work from 1.9 ms.
- **Click-to-photon latency is unmeasured.** No input→present timestamp
  path.
- **Render workloads are tiny.** Draw-call / instance / triangle / overdraw
  scaling is never exercised toward the `limits.zig` caps.
- **No automated regression gate.** Verdict numbers are pasted into
  `PROGRESS.md` by hand; nothing fails a build on regression.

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

### 1a. Whole-frame GPU time

In `gfx/frame.zig` `drawFrame` step 7, before/around `commit`, attach a
completion handler and read `GPUEndTime - GPUStartTime` off the
`MTLCommandBuffer`. Feed it into a new `GpuStats` ring that **mirrors
`frame_stats.zig`** (same windowed min/avg/max/p99, statically allocated,
power-of-two ring).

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

### 1b. Per-pass GPU time

Add an `MTLCounterSampleBuffer` (`.timestamp` counter set) and call
`sampleCountersInBuffer:atSampleIndex:` at the boundaries of each pass in
`rg.execute` (`gfx/rg.zig`). The render graph already enumerates passes
(`opaque`, `peers`, `fx`, `hud`), so this is a natural hook.

- **Deliverable:** per-pass breakdown ("GPU 1.2 ms = opaque 0.3 + fx 0.8 +
  hud 0.1").
- **Bottleneck exposed:** _which_ pass costs — turns "the GPU is slow" into
  an address.

---

## 5. Tier 2 — Click-to-photon latency

Measure what players feel, not just throughput.

- **Photon side:** register `MTLDrawable.addPresentedHandler:` (or read
  `presentedTime`) for the _actual scanout_ timestamp, not commit time.
- **Input side:** stamp `NSEvent.timestamp` (mach time) when a fire / look
  event enters the input ring (`platform/input.zig` →
  `game/input_state.zig`).
- **Metric:** `presentedTime − input_timestamp` for the frame that first
  reflects the input. Report median, p99, and **worst-case** over 30 s.
- **Deterministic variant:** a synthetic harness that injects an input at a
  known tick and counts `ticks_to_present`, so latency is regression-gated
  without a human clicking.
- **Gate:** < 50 ms (NSEvent) worst-case; < 30 ms once raw HID lands.
- **Bottleneck exposed:** pipeline depth — how many frames of latency the
  triple-buffer + vsync + sim-offset actually add.

---

## 6. Tier 3 — Render scaling / stress benches _(how we find cliffs)_

The current scene is one box-map + a few capsules. Bottlenecks hide at
scale. Build a **stress-scene generator** that sweeps one axis at a time
and reports CPU-encode + GPU time per step, so the knee in the curve is
visible.

| Sweep            | Range (tie to `limits.zig`)         | Bottleneck exposed                         |
| ---------------- | ----------------------------------- | ------------------------------------------ |
| Draw calls       | 1 → `MAX_DRAW_CALLS` (256)          | Metal encoder / PSO-bind cost per call     |
| Instances / draw | 1 → `MAX_INSTANCES_PER_DRAW` (4096) | instancing path, vertex fetch              |
| Triangles        | up to 80k+ (PLAN §6)                | vertex throughput                          |
| Overdraw         | N fullscreen translucent layers     | fill rate + TBDR tile behaviour            |
| Entities         | up to `MAX_ENTITIES` (4096)         | ECS iteration, broadphase, snapshot encode |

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

## 8. Tier 5 — Regression gates + frame-time stability _(the most "AAA" step)_

What separates a fast engine from a _shippable_ one is that perf cannot
silently regress.

- **`zig build perf-gate`:** run `bench` + `bot-soak` + the new GPU bench
  and **exit non-zero on any `[FAIL]`**. `printRow` already computes the
  verdict; thread it to the process exit code. Run in CI on every commit.
- **Per-commit verdict snapshots:** automate what `PROGRESS.md` does by
  hand today.
- **Hitch counter:** over a long run, count frames exceeding budget
  (`> 8.33 ms`) and report **max frame** + **frames-over-budget**. AAA
  cares about the 1% / 0.1% low far more than the average — and
  `frame_stats.zig` already argues a single 16 ms hitch is "the only thing
  we care about." Make that a gate, not a comment.
- **Gate:** 0 frames over budget across a 30 s run; allocations-after-init
  stays 0 (the sentinel allocator already aborts otherwise — wire its
  `trap_count` into the gate as a belt-and-suspenders check).

---

## 9. Suggested implementation order

| #   | Item                                        | Tier | Why this order                                  |
| --- | ------------------------------------------- | ---- | ----------------------------------------------- |
| 1   | GPU frame timer + `GpuStats` ring           | 1a   | small, isolated, fills the biggest blind spot   |
| 2   | Per-pass GPU counters                       | 1b   | turns "GPU is 1.2 ms" into "FX is 0.8 ms of it" |
| 3   | Stress-scene sweep harness                  | 3    | finds the actual render cliffs                  |
| 4   | `perf-gate` exit code + hitch counter       | 5    | locks the gains in against regression           |
| 5   | Click-to-photon (NSEvent + deterministic)   | 2    | the latency story                               |
| 6   | CPU micro-bench rows (BVH, capsule, encode) | 4    | rounds out per-system coverage                  |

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
- **Stress harness placement:** windowed (real Metal frames) vs. an
  offscreen `MTLTexture` target so it can run headless in CI like
  `bot-soak`. Offscreen is more CI-friendly but won't capture `nextDrawable`
  / present cost — possibly build both.
- **Counter-set availability:** verify `.timestamp` counter sampling is
  supported on the target Apple GPU families; fall back to whole-frame
  `GPUStartTime/GPUEndTime` (Tier 1a) where per-pass counters are absent.
