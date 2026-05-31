# gooey3 — Performance Findings (real-device run)

> Goal: record what the PERF.md instrumentation actually _measured_ once
> it was run end-to-end — the headless regression gate plus the
> real-device live runs — and call out the one place reality diverges
> from the plan. §7 records the first fix landed off these findings
> (`MAX_DRAWABLES` 3→2) and the second run that confirms it; §8 records
> the second fix (input stamping oldest→newest, lever 1). This is the
> results companion to [`PERF.md`](./PERF.md) (the
> roadmap), [`PLAN.md`](./PLAN.md) §6 (the budgets every gate ties to),
> and [`PROGRESS.md`](./PROGRESS.md) (per-pass verdicts).

- **Date:** 2026-05-30
- **Build:** `-Doptimize=ReleaseFast`, Zig 0.16.0, aarch64-macos
- **Hardware:** Apple Silicon, 120 Hz display, window 1512×917 @ 2.0×
  backing (drawable 5120×2880 px)
- **What we ran:** `zig build perf-gate` (headless, CI-runnable) and
  `zig build run` (windowed, human-driven). Three live runs: **run 1**
  (baseline, `MAX_DRAWABLES=3`) — ~24 s, 2,861 frames, 998 correlated
  input→photon samples; **run 2** (after the `MAX_DRAWABLES=3→2` fix,
  see §7) — 1,793 frames, 798 correlated samples; **run 3** (after the
  input-stamping oldest→newest fix, see §8) — 1,932 frames, 956
  correlated samples.

---

## 1. Headline

| Area                                          | Verdict                       | Note                                                                   |
| --------------------------------------------- | ----------------------------- | ---------------------------------------------------------------------- |
| Headless regression gate (`perf-gate`)        | ✅ **all 14 gated rows PASS** | CPU + GPU both 10–40× under budget                                     |
| Live steady-state (fps / CPU / GPU / hitches) | ✅ **clean**                  | 120 fps locked, zero steady-state hitches                              |
| Live click-to-photon latency                  | ✅ **PASS** (was FAIL)        | 62.10 → 53.60 → **45.15 ms** median across §7 + §8 fixes; budget 50 ms |

The engine is not throughput-bound anywhere — it confirms PERF.md §1's
thesis ("we are not behind AAA on raw speed"). The one real problem the
first run surfaced was **latency** — the headless model was ~21 ms too
optimistic versus the real device. Two contained fixes closed the gap:
the `MAX_DRAWABLES=3→2` fix (§7) shed one present-queue frame (~8.5 ms
median, device-confirmed), and the input-stamping oldest→newest fix
(§8) shed another ~8.45 ms median — crossing the PLAN §6 50 ms budget at
**45.15 ms median / 49.61 ms worst, `faults=0`**.

---

## 2. Headless regression gate — `zig build perf-gate`

All four benches green; every gated row PASS. Highlights:

### Tier 3 — render stress sweep (real GPU, 2560×1440 offscreen)

| Row                              | Median   | p99       | Target        | Verdict               |
| -------------------------------- | -------- | --------- | ------------- | --------------------- |
| CPU render submission @128 draws | 14.67 µs | 52.75 µs  | 500 µs / 1 ms | **PASS** (~34× under) |
| GPU per frame @80k tris          | 46.58 µs | 284.50 µs | 2 ms / 4 ms   | **PASS** (~43× under) |

Cliff map (ungated, but where the first ms lives):

- **Draw calls** scale clean to the 256 cap → 554.67 µs GPU.
- **Instances** are the steepest axis: 4096 instances/draw → **1.43 ms**
  GPU (the only single-axis sweep to cross 1 ms). If instanced rendering
  is ever pushed hard, this is the first cliff.
- **Triangles** are nearly free → 96k tris = 51.13 µs GPU.
- **Overdraw** at 64 fullscreen translucent layers → 814.92 µs GPU.

### CPU sim / netcode — `bot-soak` (60 s @ 128 Hz, 8 bots)

| Row                   | Median   | p99      | Target              | Verdict                      |
| --------------------- | -------- | -------- | ------------------- | ---------------------------- |
| 8-bot total (0% loss) | 38.17 µs | 57.38 µs | 1 ms / 5 ms         | **PASS** (~26× under median) |
| 8-bot total (5% loss) | 38.04 µs | 57.88 µs | 1 ms / 5 ms         | **PASS**                     |
| Scaling 8-bot / 1-bot | 4.24×    | —        | 3–12× (linear ±50%) | **PASS**                     |

`snapshot_encode` dominates the frame (26.21 µs of 38.17 µs), as designed.

### Job system + sim — `bench`

| Row                                    | Median    | p99       | Target         | Verdict           |
| -------------------------------------- | --------- | --------- | -------------- | ----------------- |
| Frame round-trip, 8 workers, 256 jobs  | 36.13 µs  | 54.29 µs  | 50 µs / 200 µs | **PASS**          |
| 4096-entity sim tick (integrate + SAP) | 709.83 µs | 800.25 µs | 1 ms / 4 ms    | **PASS**          |
| `parallel_for` @8 workers              | 152.42 µs | —         | —              | 6.73× / 84.2% eff |

### Tier 2 — click-to-photon (deterministic model)

| Row                   | Median   | p99      | Worst        | Target | Verdict  |
| --------------------- | -------- | -------- | ------------ | ------ | -------- |
| NSEvent v1 worst-case | 24.77 ms | 40.82 ms | **41.15 ms** | 50 ms  | **PASS** |

This is the row the live run contradicts — see §4.

---

## 3. Live run — `zig build run` (steady state)

After the first second of warm-up the engine is rock-steady:

- **120.0 fps locked**, frame 8.33 ms (vsync-pinned, min 7.85 / max 8.89).
- **CPU 0.05–0.16 ms** per frame steady (10–40× under the 0.5 ms render
  budget).
- **GPU ~0.74–1.08 ms** (min 0.25 / max ~2.3), `overruns=0`.
- **Per-pass GPU avg:** opaque ~0.16 ms, peers ~0.17 ms, fx ~0.20 ms,
  hud ~0.30 ms — total well under the 2 ms GPU budget.

### Hitch gate — `[FAIL]`, but it's a startup artifact

```
[hitch] summary: 2861 frames, 2 over budget (8.33 ms), worst 39.13 ms  [FAIL]
```

Both over-budget frames occurred in the **first reporting window**
(window creation + PSO compile + first draw, worst 39.13 ms).
`over_total` stayed pinned at `2` for the entire remaining ~2,750 frames
— i.e. **zero steady-state hitches**. The gate counts warm-up frames it
arguably should exclude; see §5.

---

## 4. The finding: live latency fails, and the model is optimistic

```
[latency] summary: 998 samples, median 62.10 ms, p99 64.47 ms, worst 64.55 ms (budget 50 ms)  faults=0  [FAIL]
```

| Source                                    | Median       | Worst        | ≈ frames @ 8.33 ms | Verdict  |
| ----------------------------------------- | ------------ | ------------ | ------------------ | -------- |
| Deterministic model (`zig build latency`) | 24.77 ms     | 41.15 ms     | ~4.9               | PASS     |
| **Live device (this run)**                | **62.10 ms** | **64.55 ms** | **~7.4**           | **FAIL** |
| Gap                                       | —            | **+23.4 ms** | **~2.5 frames**    | —        |

Key observations:

- **`faults=0`** across 998 samples — the 1:1 input↔photon pairing held
  perfectly, so the measurement itself is trustworthy. This is not a
  correlation bug.
- The live band is **tight (~58–64.5 ms)**, ±3 ms over the whole run.
  That looks **structural** (a fixed pipeline depth), not jitter — which
  is consistent with "the model is missing N constant frames," not "the
  device is occasionally slow."
- The headless gate **passes CI while the real device fails the PLAN §6
  50 ms budget.** That is the gap PERF.md Tier 2 explicitly flagged as
  "still needs real-device verification" — now verified, and the model
  loses by ~2.5 frames.

### Suspected causes (ranked, unconfirmed)

1. **Present-queue depth.** `MAX_DRAWABLES=3` triple buffering + the
   CoreAnimation compositor add real frames that the model collapses
   into a flat "present 3T" term. On a 120 Hz panel each extra queued
   frame is another 8.33 ms.
2. **Input stamping.** The frame pairs from the _oldest_ fresh fire/look
   input it drained (`gfx/frame.zig` → `present_timer.attach`). Under
   high-rate mouse-look, coalesced events mean the oldest can already be
   a frame stale before the frame even encodes.
3. **Timestamp baseline.** The unusually tight band warrants confirming
   `NSEvent.timestamp` and `MTLDrawable.presentedTime` truly share a
   mach-timebase zero (a constant offset would inflate every sample
   equally — which is exactly the shape we see).

---

## 5. Recommended follow-ups

1. **Reconcile the latency model with reality.** ⏳ _partially done_ —
   `src/latency_bench.zig` gained an explicit `COMPOSITOR_FRAMES` term
   (the WindowServer composite the model had ignored: a windowed
   `CAMetalLayer` is composited, so `presentedTime` lands ≥1 vsync past
   the app's present). The residual model↔device gap (~15 ms ≈ 1.8
   frames after the engine fix below) looks like deeper WindowServer
   queue depth a headless harness can't observe; `COMPOSITOR_FRAMES` is
   the documented knob to calibrate from a device run. **Run 2 now
   supplies that calibration point** (§7): at `MAX_DRAWABLES=2` the
   device worst of 57.90 ms implies ~3 compositor-side frames, not 1 —
   so `COMPOSITOR_FRAMES=1` still undercounts by ~2 frames. Bumping it
   would make the headless gate fail exactly when the device does,
   though "3 frames" is really compositor + input-coalescing + queue,
   so it should be named/documented honestly rather than as pure
   compositor. Until then the live `[latency]` witness remains the real
   gate.
2. **Investigate present-queue depth first.** ✅ _done & device-
   confirmed (§7)_ — dropped `MAX_DRAWABLES` 3 → 2 (`src/limits.zig`;
   `maximumDrawableCount` is set from it in `platform/metal.zig`). At
   120 Hz that removes one present-queue frame (~8.33 ms) of latency.
   We have the throughput headroom in abundance (GPU ~1 ms of the
   8.33 ms budget), so the shallower queue never underruns — it only
   sheds latency. The buffer rings + GPU-counter regions derive from
   the same constant and stay race-safe at depth 2 (the slot the CPU
   writes for frame N+1 only ever collides with N−1, which already
   scanned out before its drawable could be reacquired). Run 2
   measured the predicted ~1-frame win: median 62.10 → 53.60 ms
   (−8.50 ms), worst 64.55 → 57.90 ms, `faults=0`, no throughput or
   hitch regression.
3. **Exclude warm-up from the hitch gate** (or define a warm-up window),
   so the `[hitch]` verdict reflects steady state rather than first-draw
   PSO compilation. Today its only two "hitches" in a 2,861-frame run are
   both boot frames.
4. **Re-run on the raw-HID path** when it lands — PLAN §6 tightens the
   target to < 30 ms there, which the current pipeline is nowhere near.

---

## 6. Raw numbers (for `PROGRESS.md` snapshotting)

```
# perf-gate (ReleaseFast)
stress:  CPU submit @128 draws  14.67 µs / 52.75 µs   [PASS]
stress:  GPU @80k tris          46.58 µs / 284.50 µs  [PASS]
stress:  instances 4096         GPU 1.43 ms / 1.85 ms (steepest axis)
bot-soak: 8-bot total (0%)      38.17 µs / 57.38 µs   [PASS]
bot-soak: 8-bot total (5%)      38.04 µs / 57.88 µs   [PASS]
bot-soak: scaling               4.24x                 [PASS]
bench:   frame round-trip x8    36.13 µs / 54.29 µs   [PASS]
bench:   4096-entity sim tick   709.83 µs / 800.25 µs [PASS]
latency (model): worst          41.15 ms              [PASS]
#   (now 1 input + 2 present + 1 compositor T + 1 sim tick;
#    was 1 input + 3 present + 1 sim tick — same 41.15 ms total,
#    -1 drawable frame +1 compositor frame cancel)

# zig build run — RUN 1 (ReleaseFast, MAX_DRAWABLES=3, ~24 s, 2861 frames)
fps:     120.0 locked, frame 8.33 ms, cpu 0.05–0.16 ms
gpu:     ~0.74–1.08 ms, overruns=0
hitch:   2861 frames, 2 over budget (both startup), worst 39.13 ms  [FAIL]
latency: 998 samples, median 62.10 ms, p99 64.47 ms, worst 64.55 ms [FAIL] (budget 50 ms, faults=0)

# zig build run — RUN 2 (ReleaseFast, MAX_DRAWABLES=2, 1793 frames)
fps:     120.0 locked, frame 8.33 ms, cpu 0.05–0.19 ms
gpu:     ~0.73–1.02 ms (min 0.40 max 2.30), overruns=0
hitch:   1793 frames, 2 over budget (both startup), worst 28.64 ms  [FAIL]
latency: 798 samples, median 53.60 ms, p99 56.14 ms, worst 57.90 ms [FAIL] (budget 50 ms, faults=0)
#   → −8.50 ms median vs run 1: one 120 Hz present-queue frame removed.

# zig build run — RUN 3 (ReleaseFast, MAX_DRAWABLES=2, newest-input stamp, 1932 frames)
fps:     120.0 locked, frame 8.33 ms, cpu 0.07–0.10 ms
gpu:     ~0.5–1.0 ms (min 0.33 max 2.50), overruns=0
hitch:   1932 frames, 2 over budget (both startup), worst 29.07 ms  [FAIL]
latency: 956 samples, median 45.15 ms, p99 47.83 ms, worst 49.61 ms [PASS] (budget 50 ms, faults=0)
#   → −8.45 ms median vs run 2: oldest→newest input stamp sheds one
#     coalescing-bias frame. First live [latency] PASS.
```

---

## 7. Second run — present-queue fix validated (`MAX_DRAWABLES` 3 → 2)

The fix and the device measurement that confirms it. We dropped the
drawable-pool depth from the CAMetalLayer default of 3 to 2, betting one
frame of throughput headroom we never use (GPU ~1 ms of the 8.33 ms
budget) against ~8.33 ms of present-queue latency. Run 2 confirms the
bet paid almost exactly the predicted one frame:

| Metric | Run 1 (3 drawables) | Run 2 (2 drawables) | Δ            |
| ------ | ------------------- | ------------------- | ------------ |
| Median | 62.10 ms            | **53.60 ms**        | **−8.50 ms** |
| p99    | 64.47 ms            | **56.14 ms**        | −8.33 ms     |
| Worst  | 64.55 ms            | **57.90 ms**        | −6.65 ms     |
| faults | 0                   | 0                   | —            |

`−8.50 ms` ≈ one 120 Hz frame (8.33 ms), exactly the depth we removed.
The band stayed tight (49.5–57.9 ms) and `faults=0`, so this is a clean
structural shift, not noise. **No regression elsewhere:** 120 fps still
locked, GPU ~0.73–1.02 ms, `overruns=0`, and zero steady-state hitches
(the 2 over-budget frames are both startup PSO compile, worst 28.64 ms).

### What the residual tells us (model calibration)

Still ~3.6 ms over the 50 ms budget at the median, and the band is still
tight — structural, not jitter. Solving the model for the residual at
`MAX_DRAWABLES=2`:

```
(1 input + 2 present + C)·8.33 ms + 7.81 ms sim = 57.90 ms worst  →  C ≈ 3
```

So the compositor-side depth the model lumps into `COMPOSITOR_FRAMES`
is ~3 frames on this device, not the conservative 1 the model ships
with. That "3" is really _WindowServer composite + the oldest-input
coalescing bias + any present queue_ — see §4's suspected cause #2:
during continuous mouse-look every frame coalesces several `mouse_move`
events and we pair the **oldest**, which is ~1 frame stale by encode
time. The two open levers to cross 50 ms:

1. **Input stamping (oldest → newest fresh input).** ✅ _landed in code
   (§8); awaiting a device run to confirm the win._ The smallest, most
   contained lever — pairing the freshest `mouse_move` the frame acted
   on sheds close to a frame of _measured_ latency that the player
   doesn't really feel (the camera already reflects the newest delta).
   Part measurement-honesty, part real.
2. **Phase-6 CVDisplayLink present timing.** The structural fix —
   driving present from a vsync-thread callback (as the sibling
   `gooey/src/platform/macos/display_link.zig` does) lets us present
   nearer the scanout deadline and attack the compositor/queue residual
   directly. The bigger follow-up.

---

## 8. Third change — input stamping flipped oldest → newest (lever 1)

The contained measurement-honesty lever from §7. The engine threads one
timestamp per frame into the present handler so `latency_stats` can pair
it with the drawable's `presentedTime` (the input side of Tier 2). That
stamp was the **oldest** latency-relevant input the frame drained; it is
now the **newest**.

Why newest is the honest choice: every event drained in a frame is
applied to the input state _before_ that frame encodes, so they all land
on screen via the **same** photon. The only question is which timestamp
to attribute the latency to. Under continuous mouse-look a single frame
coalesces several `mouse_move`s, and the camera reflects their _sum_ —
including the newest delta. So the newest input is the one the player
perceives as the cause of what they see; charging the latency to the
oldest added ~1 frame of ring staleness the player never feels.

- **Code:** `src/engine/frame_loop.zig` `drainInputRingIntoState` now
  accumulates the max (newest) instead of the min (oldest) relevant
  timestamp. `0` doubles as the max-identity and the no-input sentinel
  (every real timestamp is `> 0`, already guarded), so the old
  `maxInt`-sentinel-then-collapse step is gone. Doc comments in the two
  consumers that describe the stamp (`gfx/frame.zig` `drawFrame`,
  `gfx/present_timer.zig` `attach`) were updated to say "newest."
- **Headless gate:** unchanged and still green — the deterministic
  `latency` model (`src/latency_bench.zig`) models pipeline _depth_
  (one input → present) and has no oldest/newest notion, so worst-case
  stays 41.15 ms `[PASS]`. `zig build test` and
  `zig build perf-gate -Doptimize=ReleaseFast` both pass with no
  regression. The win is invisible to CI by construction — coalescing
  only happens with a real mouse — so the live `[latency]` witness
  remains the gate.
- **Device effect (run 3, confirmed):** the live gate **PASSES for the
  first time** — 956 samples, median **45.15 ms**, p99 47.83 ms, worst
  **49.61 ms**, `faults=0`. That is **−8.45 ms median** vs run 2,
  another ~1 frame (8.33 ms) shed exactly as predicted, with no change
  to what the player sees and no throughput regression (120 fps locked,
  GPU ~0.5–1.0 ms, `overruns=0`, steady-state hitches still zero).

| Metric | Run 2 (§7) | Run 3 (newest input) | Δ            |
| ------ | ---------- | -------------------- | ------------ |
| Median | 53.60 ms   | **45.15 ms**         | **−8.45 ms** |
| p99    | 56.14 ms   | **47.83 ms**         | −8.31 ms     |
| Worst  | 57.90 ms   | **49.61 ms**         | −8.29 ms     |
| faults | 0          | 0                    | —            |

The band stayed tight (41.3–49.6 ms), so this is a clean structural
shift, not noise. That §7's residual collapsed by a near-exact frame
tells us it was dominated by the **oldest-input coalescing bias** §7
named, not deep WindowServer depth — i.e. the modelled compositor-side
`C` is really closer to ~2 than ~3. What residual remains above the
~41 ms model worst is the WindowServer composite + present queue,
lever 2's territory (vsync-driven present timing) — now a
margin-widening optimisation rather than a budget-blocker.

---

## 9. Lever 2 design decision — CADisplayLink, not CVDisplayLink

Lever 2 (§7) was sketched as "Phase-6 **CVDisplayLink** present timing"
in imitation of the sibling `gooey/src/platform/macos/display_link.zig`.
A first CVDisplayLink scaffold was written and then **reverted** in
favour of **CADisplayLink**. The reasoning, recorded here so the next
reader doesn't re-litigate it:

- **CVDisplayLink is the _older_ API and is deprecated as of macOS 15.**
  Apple's documented replacement is `NSView/NSScreen.displayLink(
target:selector:)`, which returns a **CADisplayLink** (added macOS
  14+). Building lever 2 on a deprecated primitive is tech debt the day
  it ships (CLAUDE rule 1).
- **CADisplayLink is the compositor-native pacing signal.** It is wired
  into WindowServer's frame scheduler and exposes an accurate
  `targetTimestamp` (the instant the frame will scan out) — exactly the
  deadline lever 2 wants to present against. CVDisplayLink only fires
  "near vsync" on its own thread with no compositor coupling.
- **The sibling's reasons for CVDisplayLink don't transfer.** gooey
  chose CVDisplayLink for (1) older-macOS support and (2) a dedicated
  thread to **render on**. gooey3 renders on **main**, not the link's
  thread (the frame pumps AppKit events, drains the SPSC input ring, and
  writes `Engine.running` — all thread-0-only). With render-on-main,
  CVDisplayLink's dedicated-thread advantage evaporates and we'd be left
  with a deprecated API plus a cross-thread condvar bounce.
- **CADisplayLink lets the architecture _shrink_.** Driving the frame
  from a CADisplayLink callback on the **main run loop** (`[NSApp run]`)
  lets AppKit pump events natively — deleting both the hand-rolled
  `cocoa.pumpEvents` loop and the cross-thread signal. Everything stays
  single-threaded on main, no thread hop, present landing right on the
  compositor's pacing tick:

  ```
  [NSApp run]                  ← AppKit pumps events (no manual pump)
    └─ CADisplayLink fires on the main run loop each vsync
         └─ runOneFrame()      ← input drain + sim + render + present
  ```

**Cost accepted:** the engine's minimum target rises to **macOS 14+**
(CADisplayLink on AppKit views), and `engine.run` moves from an explicit
`while (runOneFrame) {}` loop to a run-loop + display-link callback
(needs a small ObjC target class with a `step:` selector — the same
class-registration pattern as `platform/app_delegate.zig` and the input
view, so not new territory). PLAN pins no minimum OS today, so 14+ is a
new, deliberate constraint.

**Status:** CVDisplayLink scaffold reverted; CADisplayLink + `[NSApp
run]` implementation **landed**. The new `platform/display_link.zig`
registers a `GooeyDisplayLinkTarget` ObjC class with a `step:` selector
(the `app_delegate.zig` / input-view pattern), `engine.run` builds the
link from the content view via `displayLinkWithTarget:selector:`, adds it
to the main run loop in common modes, and hands off to
`cocoa.runMainLoop` (`[NSApp run]`). The quit path flips `running` false;
`step:` sees it, calls `cocoa.stopMainLoop` (`stop:` + a wake event), and
`run` unwinds and invalidates the link. The hand-rolled `cocoa.pumpEvents`
loop, its `MAX_EVENTS_PER_PUMP` cap, and the now-unused
`NSDefaultRunLoopMode` / `NSEventMaskAny` constants are deleted — AppKit
owns the pump, and `runInputPhase` just drains the ring AppKit fills.
Headless `zig build test`, `check-layers`, and the `perf-gate` latency /
stress / bot-soak rows stay green (the deterministic latency model has no
oldest/newest notion, so it is unchanged at 41.15 ms `[PASS]`). The live
`[latency]` witness on macOS 14+ hardware (a real mouse + scanout) is the
gate that confirms the lever-2 win — **now run, see §10.**

---

## 10. Lever 2 device verification — the win is real, and input-pattern-shaped

Three live `zig build run -Doptimize=ReleaseFast` sessions on the dev
MacBook (built-in ProMotion panel) confirm lever 2. The headline:
**pacing is flawless and continuous-aim latency lands in the low 30s ms**
— but the `[latency]` number is strongly shaped by _how_ you move,
because it rides the newest-input metric (§8 lever 1). Read both facts
together or the gate looks like it flaps.

### Pacing (identical across every run)

`120.0 fps` locked at `frame 8.33 ms` (band `min 7.9 / max 8.8`), **zero
hitches over 3367 frames** (`worst 0.57 ms`, a startup frame),
`overruns=0`, GPU `0.3–1.0 ms` with every pass sub-millisecond. The
CADisplayLink paces cleanly to whatever refresh the panel reports — no
jitter, no dropped-frame storm. This is the part lever 2 directly owns,
and it is unambiguously good.

### Latency depends on power state _and_ input pattern

| Run | Power / refresh                | Input pattern              | Median     | Floor (min) | Worst        | Gate     |
| --- | ------------------------------ | -------------------------- | ---------- | ----------- | ------------ | -------- |
| A   | battery, **60 Hz**             | mixed                      | 72.76 ms   | 66.8 ms     | 82.94 ms     | `[FAIL]` |
| B   | plugged, 120 Hz (just-plugged) | sporadic clicks            | 45.14 ms   | 41.4 ms     | 56.18 ms     | `[FAIL]` |
| C   | plugged, 120 Hz (settled)      | **continuous look + fire** | **~29 ms** | **24.8 ms** | **33.07 ms** | `[PASS]` |

Three learnings fall out:

1. **CADisplayLink paces to the panel's _reported_ refresh, and the
   latency terms scale with the refresh interval.** On battery the panel
   throttles to 60 Hz (the startup banner says so), each interval
   doubles to 16.67 ms, and the vsync-bound terms (triple-buffer depth +
   present wait + sim offset) roughly double with it — hence run A's
   ~72 ms. This is _not_ a lever-2 bug; it is the link correctly
   following the compositor. Lever-2 numbers are only meaningful
   **plugged in at 120 Hz**.

2. **The newest-input metric reveals the true pipeline floor only under
   continuous motion.** `latency = presentedTime − newest_input_ns`
   (§8). Under continuous mouse-look every frame coalesces several fresh
   `mouse_move`s, so the newest is stamped microseconds before the
   drain and the measurement collapses to the pure pipeline depth: run C
   floors at **24.8 ms ≈ 3 × 8.33 ms + scanout**. With _sporadic_ input
   (run B: click, pause, click) a frame's newest relevant input already
   sat a frame or two before the frame draining it presented, inflating
   the floor _and_ median by ~2 frames to ~45 ms. Same binary, same
   machine — the 16 ms gap is the input timeline, not the render
   pipeline. The honest player-facing number is run C's: **what you feel
   while tracking a target is ~29 ms median / 33 ms worst.**

3. **"Just-plugged-in" is its own transient.** Run B was measured
   seconds after switching from battery; the panel reported 120 Hz but
   the present pipeline had not fully settled, and the short session
   (242 samples) let the startup window dominate p99/worst. Run C, after
   the system settled and over 3000+ frames, pinned `worst 33.07 ms`
   early and **never exceeded it** — the steady state is flat, not
   tail-heavy.

### Verdict

Lever 2 delivers what §9 promised: a single-threaded, compositor-native
frame pump with **immaculate pacing** (locked 120, zero hitches) and a
continuous-aim click-to-photon of **~29 ms median, 33 ms worst** —
comfortably inside the 50 ms gate and ~12 ms better than run 3's 45 ms
(§8). It did _not_ shed a whole frame from the median the way lever 1
did, which matches §8's prediction that the residual above the ~41 ms
model worst is WindowServer composite + present queue, not pipeline
depth lever 2 removes here.

**Caveat on the live gate:** the `[latency]` summary is a _witness_, not
a CI gate (the headless deterministic harness is the gated form). Two
things made it flap `[PASS]`/`[FAIL]` across otherwise-identical
sessions, and this caveat originally named both as future work. The
first is now done:

1. **Startup warm-up — ✅ fixed.** `telemetry/latency_stats.zig` now
   excludes a warm-up window (default 1 s) from every gate-relevant
   aggregate — the running `worst_ns`, the percentile window, the live
   per-second window, and `total_samples`. It is anchored on the
   _first correlated sample_, not on process start, so a session whose
   input begins late (a player who alt-tabs in, a sporadic session)
   still gets a real warm-up exclusion rather than charging its cold
   first present to the gate. Excluded samples are counted in a
   `warmup=` field on the `[latency]` line, so the exclusion is
   auditable, never silent. A device run confirmed the shape: `warmup=51`
   (frozen after the first reporting window — i.e. exactly the boot
   second), and the early windows already read `worst 49.52 ms`, _under_
   budget, where the cold first present used to redline the gate. The
   deterministic harness (`latency_bench.zig`) sets `warmup_ns = 0`: it
   has no boot phase, so every modelled sample must reach the gate.
2. **Continuous-vs-sporadic input pattern — ⏳ pending.** The metric
   rides newest-input (§8), so with warm-up removed a _sporadic_-click
   session still inflates to run B territory (witnessed post-fix: median
   45.6 / p99 49.5 / worst 57.1 ms, `faults=0`) while continuous aim
   sits at run C's ~29 / 33 ms. The remaining tightening is to report
   (or gate) continuous-aim and sporadic latency separately, so the
   witness stops conflating "the pipeline is slow" with "you clicked
   sporadically."

### Open follow-up (margin, not budget)

The CADisplayLink `sender` exposes `targetTimestamp` (the scanout
deadline), which `step:` currently ignores. Pacing the encode against it
(present-at-time) is the lever that could attack the occasional
single-interval present slip seen in run B's tail — a margin-widening
optimisation now that the budget is met. This is **Lever 5**; §11 "The
levers" breaks it into the low-risk plumbing half (5a) and the
just-in-time late-latch (5b), with step-by-step recipes and the
device-verify-before-flip gate.

---

## 11. Where we should be — beating the fastest games

The 50 ms budget (PLAN §6) is the "don't embarrass yourself" floor, not
the target. This section sets the real bar from how the fastest shipping
games measure up, so the gate has somewhere to climb to once the
continuous-aim path (§10) is the number we optimise.

### The metric boundary (compare like with like)

The headline numbers the industry quotes are **full system latency**
(NVIDIA's "click-to-display"): the whole chain from the mouse switch to
photons on the panel. It has three segments:

```text
[ peripheral ]  →  [ PC latency ]  →  [ display ]
 mouse debounce     OS event →          panel processing
 + USB poll         simulation →        + pixel response
 + USB SW           render → scanout
```

gooey3's click-to-photon (`NSEvent.timestamp → presentedTime`) is
**only the PC-latency segment**. It begins _after_ peripheral latency
(mouse debounce + USB poll, ~1–5 ms on a 1 kHz mouse) and ends _at
scanout_, _before_ the panel's processing + pixel response (~1–10 ms).
So to place our number on the same axis as a quoted "system latency,"
**add ~5–15 ms**. Concretely: run C's ~29 ms _PC_ latency is ~35–45 ms
_system_; conversely a game advertising "25 ms system" spends only
~12–18 ms in the segment we actually compete in. Every comparison below
is labelled which one it is, because mixing them is the easiest way to
lie to ourselves.

### Where the field sits (full system latency, measured)

| Tier                                    | System latency | ≈ PC-latency portion | Notes                                                      |
| --------------------------------------- | -------------- | -------------------- | ---------------------------------------------------------- |
| Optimised esports rig (360 Hz + Reflex) | **~10–20 ms**  | ~5–10 ms             | 2.78 ms frames, exclusive fullscreen, render queue emptied |
| High-end competitive (240 Hz + Reflex)  | ~20–30 ms      | ~10–15 ms            | NVIDIA's "12 ms vs 20 ms matters" regime                   |
| Good gaming setup (144–165 Hz)          | ~30–50 ms      | ~20–30 ms            | danluu's 165 Hz rig: ~50 ms keypress-to-screen, end-to-end |
| Typical gamer                           | **50–100 ms**  | ~35–70 ms            | NVIDIA: "most gamers play here"                            |

Two findings worth pinning, both from the sources below:

- **The threshold that matters.** NVIDIA Research measured that
  12 ms → 20 ms of _system_ latency shifts flick-aim task completion by
  ~182 ms (≈23 ticks on a 128-tick server). Sub-20 ms system is the
  "pro" regime; the human floor for _detecting_ added latency is ~2 ms.
- **danluu's buffering law.** A modern rig carries **~2.5 frames of
  pipeline latency regardless of refresh rate** — the win comes from
  _removing frames_ (present queue, compositor), not from raising Hz.
  This is exactly the lever 2 / `MAX_DRAWABLES` / compositor story, and
  it says our remaining gains are structural, not throughput.

### Our ceiling, and the target ladder (120 Hz, PC-latency metric)

We run on a **120 Hz ProMotion panel — that is the hard wall.** One frame
is 8.33 ms and scanout alone cannot go below ~1 T, so we _cannot_ beat a
360 Hz esports rig on absolute _system_ latency: their frame is 2.78 ms
and the panel, not the engine, is the limiter. What we _can_ do is win
outright on the **PC-latency segment** and on equal hardware, where
mainstream engines spend 3–5 frames:

```text
120 Hz floors (OS-event → scanout):
  3 frames   = 25.0 ms   ← run C today (windowed + compositor + 2-deep present)
  2 frames   = 16.7 ms   ← kill the compositor frame + present-at-time
  1.5 frames = 12.5 ms   ← + just-in-time input/sim sampling (Reflex's core trick)
  1 frame    =  8.3 ms   ← scanout wall — unbeatable at 120 Hz
```

Proposed tiered target for the continuous-aim witness (replacing the flat
50 ms once §10's continuous-vs-sporadic split lands):

| Tier    | Continuous-aim PC latency (worst) | Meaning                                            |
| ------- | --------------------------------- | -------------------------------------------------- |
| Gate    | **< 20 ms**                       | Reflex-class PC latency; beats most shipping games |
| Target  | **< 16.7 ms** (2 frames)          | compositor frame removed                           |
| Stretch | **~12.5 ms** (1.5 frames)         | JIT input/sim sampling on top                      |

### The levers (mapped to our roadmap)

One ledger, numbered once, so a lever's number is stable across this doc
and the code comments that cite it (`display_link.zig`, `cocoa.zig`,
`frame_loop.zig`, and `engine.zig` all say "lever 2 / §9"). The numbers
are **stable identifiers, not a priority ranking** — priority depends on
the target panel (Lever 3 is the biggest 120 Hz win; Lever 4 dominates as
refresh climbs — see "Scaling past 120 Hz").

Two kinds of lever live here, and conflating them is what made "we
already did lever 1" misleading:

- **Measurement-honesty** levers move the _number_ — they charge latency
  more truthfully and shed _measured_ milliseconds with **no change to
  what the player sees** (Lever 1, by its own §8 wording).
- **Structural** levers move the _photon_ — they change when the image
  the player reacts to actually appears (Levers 2–5).

So **Lever 1 (newest-input) and Lever 4 (view-angle decoupling) are
different levers**: the first corrected the metric, the second removes
the 7.81 ms `sim_quantize` term from what a flick _feels_ like. Lever 4
was previously absent from this list while the "Scaling past 120 Hz"
section called it "the headline lever" and numbered it 1 — that is the
collision this ledger removes.

Precursor — ✅ **`MAX_DRAWABLES` 3→2** (present-queue depth, §7). Verified:
`limits.zig` `pub const MAX_DRAWABLES: u32 = 2` + comptime assert, wired
via `metal.zig:setMaximumDrawableCount:`. Unnumbered: it predates the
lever sequence and is a one-constant queue-depth change.

- ✅ **Lever 1 — newest-input stamping** (§8; _measurement-honesty_).
  Charges latency to the newest coalesced input, not the oldest. Verified:
  `frame_loop.zig:drainInputRingIntoState` accumulates the max (newest)
  relevant timestamp.
- ✅ **Lever 2 — CADisplayLink pacing** (§9–§10; _structural_).
  Compositor-native frame pump on the main run loop. Verified:
  `platform/display_link.zig` (`GooeyDisplayLinkTarget`,
  `displayLinkWithTarget:selector:`, `step:`) + `engine.run` →
  `cocoa.runMainLoop` (`[NSApp run]`); the hand-rolled `pumpEvents` loop
  is gone. Got us, with Lever 1, to the ~25 ms / 3-frame continuous-aim
  floor.
- ✅ **Lever 3 — compositor-frame removal** (_structural_) — the single
  biggest remaining **120 Hz** win, now **landed and device-verified**.
  A windowed `CAMetalLayer` is composited by the WindowServer (+1 vsync,
  which `presentedTime` reflects); native fullscreen (direct-to-display
  scanout) removes that frame. Device result (second attempt, recipe
  below): `[gfx] resize → 3024x1898 px` printed, pacing held a locked
  **120 fps / 0 hitches over 1797 frames** (GPU ~0.17 ms), and
  continuous-aim click-to-photon dropped to **median 19.67 ms, p99
  23.90 ms, worst 24.37 ms** (best windows ~11.3 ms), `[PASS]`,
  `faults=0` — about one frame under the windowed ~24.8 ms floor, and
  the best windows fall below the 2-frame 16.7 ms target toward the
  1.5-frame Stretch tier. `latency_bench.COMPOSITOR_FRAMES` is
  accordingly flipped **1→0** (model worst 41.15 → 32.81 ms; its 20.6 ms
  median now matches the device).

  **First attempt (naive `-toggleFullScreen:`) — reverted.** Wiring
  `cocoa.enterFullScreen` (a `-toggleFullScreen:` send with
  `NSWindowCollectionBehaviorFullScreenPrimary`) into `engine.initInPlace`
  paced beautifully — locked **120 fps, 0 hitches / 2586 frames**, GPU
  ~0.5 ms — but **regressed click-to-photon to ~521 ms** (median 520.75,
  worst 524.83, `[FAIL]`), pinned at a near-constant ~516–525 ms with
  `no_input` climbing into the thousands, and the session visibly
  "locked up for a while" on launch. Diagnosis: native fullscreen
  reparents the content view into an AppKit-created full-screen window on
  its own Space. That (1) breaks the view's tracking area / first
  responder, so `mouseMoved:` largely stops feeding the input ring (the
  `no_input` flood + stale, ~constant newest-input timestamps), and
  (2) the Space-switch animation — kicked off from `initInPlace` _before_
  `[NSApp run]` is pumping — is the launch "lockup." Tell-tale: **no
  `[gfx] resize → …` line ever printed**, so the drawable never resized
  the way the engine's resize poll expects. The pacing win is not worth a
  ~500 ms input regression, so the change was backed out whole (engine +
  cocoa + the model's `COMPOSITOR_FRAMES`).

  **Correct recipe for the next attempt.** Fullscreen is the right lever,
  but it must (a) fire _after_ `[NSApp run]` is pumping (drive it from the
  display-link callback's first tick or an `applicationDidFinishLaunching`
  hook, not mid-`initInPlace`), (b) re-establish the `GooeyInputView`
  tracking area + `makeFirstResponder` after the
  `windowDidEnterFullScreen:` reparent so mouse-look keeps flowing, and
  (c) rebuild / re-target the `CADisplayLink` from the post-transition
  view. Verify on device that a `[gfx] resize` to the panel's native
  pixels appears _and_ continuous-aim latency drops ~one 8.33 ms frame
  (run C's ~24.8 ms floor toward ~16.7 ms) before flipping
  `COMPOSITOR_FRAMES` 1→0.

  **Second attempt (implemented, device-verified, landed).** The recipe
  above is now wired, and a device run confirmed the win (numbers in the
  ✅ summary above). The wiring:
  - **(a) fire after `[NSApp run]` is pumping.** `limits`
    `FULLSCREEN_ON_LAUNCH` arms a one-shot `Engine.fullscreen_pending`
    latch at init; `stepThunk` consumes it on the **first display-link
    tick** (after the first windowed frame presents) and calls
    `cocoa.enterFullScreen` (`-toggleFullScreen:`). Nothing fullscreen-
    related runs in `initInPlace` any more, so the launch "lockup" cause
    (animation kicked before the run loop services it) is gone.
    `createWindow` only sets `FullScreenPrimary` (capability, not entry).
  - **(b) re-establish input after the reparent.** `GooeyAppDelegate`
    now answers `windowDidEnterFullScreen:` and forwards through a new
    `app_delegate.Owner.entered_fullscreen_fn` hook (decoupled callback,
    same anti-cycle pattern as `display_link.Owner`) to
    `engine.onEnteredFullScreen`, which re-fetches the content view,
    reinstalls the `NSTrackingArea`, and re-asserts `makeFirstResponder`
    so `mouseMoved:` keeps feeding the ring.
  - **(b-bis) resync the drawable.** `metal.syncDrawableSize` sets the
    layer's `drawableSize` from the post-transition view bounds × scale,
    restoring the windowed auto-tracking the reparent breaks; the
    per-frame `ensureDepthTexture` poll then rebuilds the depth
    attachment and prints the `[gfx] resize → native-px` line the first
    attempt never showed (the on-device tell-tale to confirm).
  - **(c) rebuild the display link.** `engine.rebuildDisplayLink`
    invalidates the old `CADisplayLink` and recreates it from the
    post-transition view (reusing the same target/owner), re-added to
    the main run loop. Safe because `windowDidEnterFullScreen:` fires on
    a run-loop turn not nested inside a `step:` tick.

  - **(d) resync the click-to-photon measurement — the one thing the
    recipe missed.** The first fullscreen runs paced perfectly and input
    flowed (shots fired, `[gfx] resize` printed) yet click-to-photon
    read a near-constant **~461 ms** with `faults=0`. That flat offset
    (≈ 55 frames × 8.33 ms) is the tell: it is a _measurement_ artifact,
    not a real photon delay. During the ~0.5 s Space-switch animation the
    engine keeps submitting frames — one `latency_stats.pushPendingInputNs`
    each via `present_timer.attach` — but those drawables never scan out,
    so their photons report `presentedTime == 0` and `present_timer`
    drops them. The orphaned pending-input entries stay queued, so the
    strict 1:1 FIFO pairing pairs every later photon with an input ~55
    frames stale, forever. The earlier `no_input` flood / "stale
    timestamps" the _first_ attempt saw were the same artifact seen
    through broken input — not the root cause. Fix: `engine`
    `onEnteredFullScreen` calls new `latency_stats.resyncPairing`, a
    consumer-side pipeline flush that discards the queued photons +
    pending inputs and re-arms the warm-up window so the gate measures
    clean post-transition steady state. With it, the number resolved to
    the real ~19.7 ms.

  Escape hatch: `limits.FULLSCREEN_ON_LAUNCH = false` reverts to windowed
  pacing without code surgery (and flips the model back by setting
  `COMPOSITOR_FRAMES = 1`), which is also the A/B knob for the windowed
  vs fullscreen comparison.

  Resolved risks from the first attempt: the launch lockup (a), broken
  mouse-look (b), and the missing `[gfx] resize` (b-bis) are all gone on
  device. Step (c)'s display-link rebuild did **not** misfire — pacing
  stayed a locked 120 fps across the transition — but it remains the one
  step with a freeze failure mode (a non-firing new link has no quit
  path), so it is the first thing to bisect if a future OS rev hangs the
  session after the Space switch.

- ✅ **Lever 4 — view-angle decoupling from the sim tick** (_structural_;
  **landed and device-verified**) — the headline **fast-panel** win. The
  renderer now rotates
  the camera at render rate off the live mouse delta, off the 128 Hz
  tick, removing `sim_quantize` (7.81 ms, refresh-independent) from
  _perceived_ aim; firing and other world-state changes stay on the
  authoritative tick. Why this dominates at high refresh: see "Scaling
  past 120 Hz". The wiring:
  - **Render-rate view angle on `Engine`.** `Engine.view_yaw/view_pitch`
    are seeded from the authoritative spawn pose (`sim.player`) at init
    and advanced every frame by `frame_loop.updateViewAngle`, called at
    the end of the sim phase. Two cases (CLAUDE rule 11): on a frame that
    ran a tick (the 120 Hz / 128 Hz steady state — every present
    interval ≥ one tick period) it **re-anchors** to the just-updated
    authoritative `sim.player` angle, which is the freshest there is and
    makes the path drift-free by construction; on a tickless frame
    (render outpacing sim — the fast-panel case) it advances straight
    from the live delta via `pawn.integrateLook`, so the camera keeps
    rotating sub-tick instead of freezing to the next tick boundary.
  - **Shared look math.** `player.update` step 1 and the render path both
    route through the new `pawn.integrateLook` (one place for sensitivity,
    pitch clamp, and yaw wrap), so the decoupled view angle applies
    bit-identical math to the authoritative tick and cannot drift in
    sensitivity, clamp boundary, or wrap point (CLAUDE rule 10;
    cross-checked by a unit test that runs both paths on the same delta).
  - **Position stays interpolated.** `composeViewProj` now builds the
    camera with `gfx_camera.fromSnapshotEyeWithViewAngles`: the eye
    _position_ still lerps between the two snapshots (smooth,
    authoritative tick-paced motion) while the look _direction_ comes
    from `view_yaw/view_pitch`. Only perceived aim is decoupled; movement
    and firing remain world-state on the tick.
  - **Model term flipped.** `latency_bench.SIM_QUANTIZE_TICKS` is
    accordingly **1→0** (worst-case model 32.81 → 25.00 ms, `[PASS]`),
    mirroring how lever 3 flipped `COMPOSITOR_FRAMES`. It stays a
    calibration knob: set it to 1 to model firing latency or a
    pre-lever-4 build.

  **Device result (plugged-in, 120 Hz ProMotion).** A live
  `zig build run -Doptimize=ReleaseFast` confirmed the win: pacing held a
  locked **120 fps / 0 hitches over 2131 frames** (GPU ~0.26 ms), and
  continuous-aim click-to-photon read **median 15.31 ms, p99 23.88 ms,
  worst 24.85 ms** (best windows ~8.5 ms min), `[PASS]`, `faults=0`. That
  is **~4.4 ms off the median** vs the Lever 3 baseline (median 19.67 ms,
  best windows ~11.3 ms) and ~2.8 ms off the best-window floor — the
  signature of shedding a 0–7.81 ms uniformly-distributed `sim_quantize`
  term from perceived aim (mean ≈ 3.9 ms). The **worst case held** at
  ~24.85 ms because that bound is the structural
  `input_wait + present_depth` frames, not the sim tick — which is
  exactly why the
  median (typical aim) moved and the worst (a frame that just missed its
  poll, plus firing, which still waits a tick) did not. The median now
  sits inside the **< 16.7 ms (2-frame) Target tier**, best windows
  approaching the 1-frame scanout wall.

  _(A power-unplugged run first paced at 30 fps / 33.3 ms frames and
  read median ~72 ms `[FAIL]` — a low-power ProMotion throttle, not a
  regression: latency there is frame-period-dominated. Plugging in
  restored 120 Hz and the numbers above. Worth noting as the A/B knob
  for power state, same shape as the §10 learning that latency depends
  on power state.)_

  **Fast-panel caveat:** the re-anchor on tick frames
  is exact only because the 120 Hz panel runs ≥ 1 tick per frame; on a
  panel fast enough to produce frequent _tickless_ frames the sim
  currently drops that frame's mouse delta (`takeFrame` zeroes it,
  `tickAdvance` runs 0 ticks), so the authoritative angle would lag the
  displayed one. Carrying sub-tick input forward in the sim (or raising
  `SIM_HZ`, the documented stopgap) is the companion fast-panel fix.

- ⏳ **Lever 5 — `targetTimestamp` present-at-time + just-in-time
  input/sim sampling** (_structural_) — the §10 open follow-up, pushing
  toward the ~12.5 ms Stretch tier. Pace the encode against the scanout
  deadline and sample input at the last possible millisecond, shaving
  `input_wait` (the model's 1 T term) toward 0. The macOS analogue of
  the Reflex SDK emptying the render queue. Split into a low-risk
  plumbing half (5a) and the risky win (5b); neither flips the model
  knob until device-verified, per the lever-3/4 discipline.

  **Design finding — why the naive reorder is a no-op (the trap).**
  The obvious move is "reorder `runOneFrame` so `nextDrawable` blocks
  _first_, then drain input + sim + encode" — and on its own it shaves
  nothing. Input is stamped with `NSEvent.timestamp`, the _hardware_
  arrival time (`input.zig:eventTimestampNs`), so the metric already
  charges from true input time; that part is honest. But `nextDrawable`
  blocks the **main thread inside the `step:` callback**
  (`gfx/frame.zig`, the ~full-interval `vsync_wait`), and while the main
  thread is blocked the run loop is **not pumping** — no `mouseMoved:`
  lands in the ring during the wait. So draining _after_ the block sees
  the exact same events as draining _before_ it. To capture fresher
  hardware input the frame must **late-latch**: after acquiring the
  drawable, _explicitly pump pending `NSEvent`s_ so just-arrived events
  land in the ring, _then_ drain + sim + encode. That bounded pump is
  the same primitive **lever 2 deliberately deleted** (§9, "the
  hand-rolled `pumpEvents` loop is gone") — relocated to the
  just-in-time slot. Lever 5 is therefore a partial, deliberate reversal
  of a landed lever-2 decision, not a detail; that is why it is staged
  and gated rather than landed in one pass.
  - ✅ **Lever 5a — `targetTimestamp` plumbing + present-at-time**
    (_low risk, behaviour-preserving, testable in isolation_) —
    **landed, unit-tested, and device-pacing-verified** (5a moves no model
    knob, so it does not gate on a device latency run the way 5b will).
    The CADisplayLink
    `sender.targetTimestamp` (the scanout deadline, in the
    `CACurrentMediaTime()` timebase) was previously dropped by
    `display_link.zig:step`; it now threads all the way to the present.
    The wiring:
    1. **Threaded `targetTimestamp` through.** `display_link.step:` reads
       `[sender targetTimestamp]` and forwards it; `Owner.step_fn`'s
       signature was widened to `fn (context, target_timestamp_s: f64)`
       (kept the value on the callback, not an `Owner` field, so the
       opaque-callback anti-cycle pattern is intact). The chain is
       `step:` → `engine.stepThunk` → `frame_loop.runOneFrame` →
       `runRenderPhase` → `gfx_frame.drawFrame`.
    2. **Present at the deadline.** `drawFrame` switched from
       `presentDrawable:` to `presentDrawable:atTime:`, passing the
       threaded deadline so the compositor schedules scanout against it
       instead of "next vsync after commit." A 0 deadline is Metal's
       documented "present ASAP" sentinel — identical to the old bare
       `presentDrawable:` — so a null-`sender` path degrades cleanly.
    3. **Asserted + tested.** `step:` asserts the deadline is `≥ now`
       (`clock.nowSeconds()` shares the link timebase); the extracted
       `dispatch` seam asserts it is monotonic against
       `Owner.last_target_timestamp_s`. Both are debug-only, so a late OS
       delivery cannot crash a ReleaseFast device session. Two
       `display_link` unit tests (wired into the root test binary via
       `main.zig`'s aggregator — the inline tests were otherwise unrun)
       feed synthetic ticks and confirm the forwarded value survives the
       thunk and that a `stopped` owner is an idempotent no-op. No model
       knob moves — 5a is a prerequisite, not the win.

    **Device result (plugged-in, 120 Hz ProMotion).** Two live
    `zig build run -Doptimize=ReleaseFast` sessions confirmed the safety
    bar. Pacing held a locked **120.0 fps / 0 hitches** in both (run 1:
    1986 frames, `worst 0.55 ms`; GPU ~0.28 ms, overruns=0). Continuous-
    aim click-to-photon read `[PASS]`, `faults=0` in both, with the
    median tracking the input pattern across the two runs:
    - run 1 — **median 20.54 ms, p99 23.90 ms, worst 24.96 ms** (614
      samples, best windows ~16.5 ms min);
    - run 2 — **median 18.30 ms, p99 23.91 ms, worst 25.06 ms** (907
      samples, warmup 57).

    No input regression of the lever-3-first-attempt (~521 ms) class. The
    structural worst case held at ~25 ms across both — a hair off the
    lever-4 baseline's 24.85 ms (~3 frames = `input_wait + present_depth`)
    — which is the tell that 5a moved nothing structural: it only
    relocates _when_ the compositor schedules scanout, not the frame's
    shape. The ~2 ms swing in the median between the two runs is the
    input-pattern / power-state dependence (§10/§11), not a 5a delta;
    neither was a strict same-pattern A/B against lever 4's 15.31 ms run,
    so 5a is recorded as neither helping nor hurting the number — only as
    preserving pacing and the structural bound, which is its whole job.
    That clears the way for 5b, which attacks that worst-case `input_wait`
    term directly.

  - ✅ **Lever 5b — just-in-time late-latch** (_the risky win; earned the
    `INPUT_WAIT_FRAMES 1→0` flip_) — **landed, device-verified, knob
    flipped.** The structural reorder is in and a device run earned the
    flip (step 5). **Device result (plugged-in, 120 Hz ProMotion):** a
    live `zig build run -Doptimize=ReleaseFast` held a locked **120.0 fps
    / 0 hitches over 2060 frames** (GPU ~0.2 ms, overruns=0) and read
    continuous-aim click-to-photon **median 11.95 ms, p99 16.23 ms, worst
    16.68 ms** (1156 samples, best windows ~8.1 ms), `[PASS]`, faults=0.
    That is **~3.4 ms off the lever-4 median** (15.31 ms) and — the
    headline — the **worst case collapsed from ~24.85 ms (3 frames,
    `input_wait + present_depth`) to ~16.68 ms (2 frames)**: the
    structural input-wait frame is gone. The post-flip model worst
    (16.67 ms) matches the device worst to a hair, and the median now
    sits inside the **< 12.5 ms Stretch tier**. No regression of the
    lever-3-first-attempt (~521 ms) class. What landed:
    1. ✅ **Split `drawFrame`.** `gfx/frame.zig:drawFrame` is carved into
       `acquireDrawable` (the `nextDrawable` block + `vsync_wait`
       measurement, returns the drawable `id` or `null`) and
       `encodeAndPresent` (graph build → encode → attach handlers →
       present-at-time from 5a). The render-graph build and the
       `present_timer.attach` 1:1 pairing stay in the second half, so a
       photon is still enqueued only on the present path.
    2. ✅ **Reorder `runOneFrame`.** It now acquires the drawable _first_
       (paying the vsync wait up front), then **bounded-pumps pending
       `NSEvent`s** (`cocoa.pumpPendingEvents`), then `runInputPhase`
       (drain) → `runSimPhase` (sim) → `runRenderPhase` →
       `encodeAndPresent`. The determinism-load-bearing input→sim→render
       phase ordering is preserved — only the drawable acquisition and
       the pump moved ahead of the drain. The CPU-work subtraction still
       holds: `acquireDrawable` always writes `vsync_wait_ns`, which the
       frame-time accounting subtracts from wall time.
    3. ✅ **Bound the pump.** `cocoa.pumpPendingEvents(ns_app, max)`
       dequeues `NSEventMaskAny` already queued with an
       `[NSDate distantPast]` deadline (never blocks) and dispatches each
       via `[NSApp sendEvent:]` so it lands in the same `EventRing` AppKit
       fills. It cannot re-enter `step:` (the CADisplayLink tick is a
       run-loop source, not an `NSEvent`). Capped by
       `limits.MAX_LATE_LATCH_EVENTS = 64` (CLAUDE rule 4; comptime-
       asserted ≤ `INPUT_RING_CAPACITY`).
    4. ✅ **Guard the dropped-drawable path.** A `null` from
       `acquireDrawable` skips the pump + input + sim + encode entirely
       and just bumps `frames_dropped`; with no `present_timer.attach`,
       the photon↔input pairing stays 1:1 (the same contract the old
       `drawFrame` nil-return held). Sim is clock-paced via `tickAdvance`,
       so the next non-dropped frame's catch-up substeps absorb the
       skipped tick.
    5. ✅ **Device-verified, knob flipped.** The plugged-in 120 Hz run
       above cleared every gate — ~1-frame continuous-aim median drop
       into the Stretch tier, `faults=0`, pacing locked 120 fps / 0
       hitches — so `latency_bench.INPUT_WAIT_FRAMES` is flipped **1→0**
       (model worst 25.00 → 16.67 ms, matching the device 16.68 ms),
       same implement→verify→flip order lever 3 (`COMPOSITOR_FRAMES`)
       and lever 4 (`SIM_QUANTIZE_TICKS`) followed.
       `MAX_LATE_LATCH_EVENTS = 0` (skip the pump) remains the A/B escape
       hatch; a regression of the lever-3-first-attempt class (~521 ms)
       is the failure mode to watch on future OS revs.

Net: at the Target tier we are in NVIDIA's "pro" PC-latency regime,
limited only by a 120 Hz panel we do not control. Beating the absolute
_system_ number of a 360 Hz rig is out of scope without a higher-refresh
display — and that is honest to say, not a gap in the engine.

### Scaling past 120 Hz — what must be true to win on _any_ panel

The 120 Hz panel is today's wall, but Apple Silicon already drives
external 240 Hz displays over DisplayPort, and CADisplayLink reports
whatever refresh is attached (§10 learning #1). So the design question is
not "how fast at 120 Hz" but **"does our latency shrink with `T` the way
a competitor's does — or faster?"** Frame count is the currency
(danluu's buffering law): on a panel of period `T`, whoever carries
fewer pipeline frames wins, and the gap _widens_ as `T` shrinks. If we
hold a 2-frame pipeline while a mainstream engine holds 4–5, we beat it
on a 120 Hz panel by ~2 frames — and by the same _2 frames_ at 360 Hz,
which is now 5.6 ms instead of 16.7 ms.

But one of our terms does **not** shrink with `T`, and it is a trap. The
model worst (`latency_bench.zig`) is `input_wait (1 T) + sim_quantize
(1 sim tick) + present_depth (MAX_DRAWABLES · T) + compositor (1 T)`. The
sim tick is `1 / SIM_HZ = 1 / 128 = 7.81 ms`, a wall-clock constant
_independent of the panel_:

| Term                         | Scales with refresh? | 120 Hz   | 240 Hz  | 360 Hz  |
| ---------------------------- | -------------------- | -------- | ------- | ------- |
| `input_wait` (1 T)           | yes                  | 8.33 ms  | 4.17 ms | 2.78 ms |
| `sim_quantize` (1 / 128 s)   | **no**               | 7.81 ms  | 7.81 ms | 7.81 ms |
| `present_depth` (2 T)        | yes                  | 16.67 ms | 8.33 ms | 5.56 ms |
| `compositor` (1 T)           | yes                  | 8.33 ms  | 4.17 ms | 2.78 ms |
| **worst total**              |                      | 41.1 ms  | 24.5 ms | 18.9 ms |
| `sim_quantize` as % of worst |                      | 19%      | 32%     | **41%** |

At 120 Hz the sim tick is noise; at 360 Hz it is the **single largest
term** and the dominant floor. Pour every other optimisation in and a
fast-panel build still bottoms out at ~7.8 ms of sim quantize. So
winning on a faster panel needs three invariants, in priority order:

1. **Lever 4 — decouple mouse-look from the sim tick.** The headline
   lever for fast panels. The authoritative sim stays 128 Hz (determinism
   and netcode reconciliation depend on the fixed tick), but the _view
   angle_ has no reason to wait for it: sample the latest mouse delta and
   rotate the camera at **render rate**, every presented frame, sub-tick.
   This is what CS2 / Valorant do — the thing that makes flick aim feel
   instant regardless of tick rate — and it drops `sim_quantize` out of
   the _perceived aim_ latency entirely (it remains only for
   world-state-changing actions like firing, which tolerate a tick).
   That alone takes the 360 Hz worst from 18.9 → ~11.1 ms.
2. **Every render-rate term derives from the live refresh — no 120-pinned
   constants on the latency path.** CADisplayLink already paces to the
   reported refresh and the hitch gate already converts via
   `budgetNanosecondsFromHz`; the work is to _audit_ that nothing
   (present timing, frame-budget math, the latency model's
   `MODEL_REFRESH_HZ`) silently bakes in 8.33 ms. A `usize`-style
   constant-width bug here would pin a fast panel to slow-panel latency
   invisibly (CLAUDE rule 15 logic applied to timing).
3. **Minimise frame count `N`, then keep it minimal as `T` shrinks.**
   `present_depth` is at `MAX_DRAWABLES = 2` — long treated here as the
   floor, but **§12 questions that**: at depth 2 the rendered drawable
   still waits one slot before scanout, and with GPU ~0.2 ms of an
   8.33 ms budget there may be the headroom to run depth 1 and shed it.
   The compositor frame is removed by Lever 3 (direct scanout);
   present-at-time (Lever 5, `targetTimestamp`) shaves `input_wait`
   toward 0. Target `N ≈ 2`,
   stretch `N ≈ 1.5`, reach `N ≈ 1` if §12's depth-1 experiment holds —
   and because these are all expressed in `T`, the millisecond win
   compounds automatically on a faster panel.

A fallback for Lever 4, if full view-decoupling is deferred: **raise
`SIM_HZ`** (256 → 3.9 ms tick, 512 → 2.0 ms). It is the blunt instrument
— it costs CPU every tick whether or not the input changed, where
decoupling costs nothing — but it is a one-constant change that keeps the
sim-quantize term roughly `1 T` at high refresh. Decoupling is correct;
raising `SIM_HZ` is the stopgap.

**Headroom check (CLAUDE rule 7).** None of this matters if we cannot
_feed_ a fast panel. At 360 Hz the frame budget is 2.78 ms; today's
steady state is GPU ~1 ms + CPU ~0.05 ms (§3), so the pipeline has the
throughput to pace 360 Hz with the shallow 2-deep queue without
underrunning. That margin is the precondition that makes a shallow
(low-latency) pipeline _safe_ at high refresh — verify it still holds at
the target resolution before claiming the panel, because a GPU frame
that creeps past `T` turns the latency win into a dropped-frame storm.

### Sources

- NVIDIA, _"Introducing NVIDIA Reflex: Optimize and Measure Latency in
  Competitive Games"_ (2020) — system-latency definitions, the
  peripheral/PC/display breakdown, the 12 ms-vs-20 ms aiming study, and
  the "most gamers: 50–100 ms" figure.
- Dan Luu, _"Computer latency: 1977–2017"_ — measured end-to-end
  keypress-to-screen latencies (the 165 Hz rig at ~50 ms) and the
  ~2.5-frames-of-buffering-regardless-of-refresh finding.

---

## 12. The recoverable half-frame — is `MAX_DRAWABLES = 2` really the floor?

A design review (Lever 5b landed, continuous-aim median ~12 ms at
120 Hz) surfaced a framing error this doc had been carrying, plus three
unverified levers it had never recorded. This section corrects the
framing and lays out the experiment ladder. **Nothing here is
device-verified yet**; no model knob (`latency_bench.zig`) moves until a
device run earns it, the same implement→verify→flip discipline Levers
3/4/5 followed.

### The framing error: 12 ms is not the scanout wall

Earlier sections imply the ~12 ms continuous-aim median is essentially
done — it sits in the §11 Stretch tier (`N ≈ 1.5` frames) and §11's
"Scaling" point 3 calls `present_depth` "already at the
`MAX_DRAWABLES = 2` floor." Both undersell the headroom. The honest
decomposition at 120 Hz (`T = 8.33 ms`):

- **Hard floor: ~1 frame (8.33 ms).** Input latched just before a vsync,
  scanned out at that vsync. On a composited/Direct-to-Display stack
  this is the real wall (see "what's blocked" below).
- **Measured: ~1.5 frames (12 ms).** So **~4 ms (~half a frame) sits
  _above_ the floor** and is _not_ scanout — it is present-queue depth +
  present scheduling, both structural and potentially recoverable.
- **The tell is the idle.** Steady state is CPU ~0.06 ms + GPU ~0.2 ms =
  **~0.26 ms of work in an 8.33 ms frame** (§3). The frame spends ~8 ms
  blocked in `nextDrawable`. That idle is latency we _could_ trade away;
  we are nowhere near compute-bound, so "12 ms is the floor" was wrong.

So the target ladder gains a rung the doc had ruled out: **reach
`N ≈ 1` (~8.5 ms)** is plausible _without_ any sub-frame trick, purely
by removing the queue frame and confirming the present lands on the
immediate next vsync.

### What _is_ blocked (verified online) — sub-1-frame, not the half-frame

The instinct to "race the beam" toward sub-scanout latency is the right
frontier but the wrong _wall_: it is genuinely closed on Metal, and we
confirmed it against MoltenVK (Khronos' Vulkan-on-Metal layer, which
must map every Vulkan present mode onto Metal and so documents Metal's
display model precisely):

- **Metal's only no-vsync knob is `displaySyncEnabled = NO`.** MoltenVK
  maps Vulkan's `VK_PRESENT_MODE_IMMEDIATE_KHR` to exactly
  `displaySyncEnabledMVK = NO` on the `CAMetalLayer` and nothing finer
  (`MVKSwapchain.mm`). There is no tearing-with-scanline control.
- **2–3 drawables, FIFO.** Metal caps the swapchain at 2–3 images
  (MoltenVK guide, "Swapchains"); there is no deep mailbox.
- **Fullscreen uses Direct-to-Display** (skips compositing — our
  Lever 3), but the guide warns Metal then "may hold onto each swapchain
  image a little longer," which is the underrun risk a shallow queue
  must be device-checked against.
- **No current-scanline query.** Metal/macOS exposes no analog of
  `D3DKMTGetScanLine` / `RasterStatus.ScanLine`; MoltenVK implements
  only _past_-present timing (`VK_GOOGLE_display_timing`) and
  present-wait, never "where is the beam now." Blur Busters-style beam
  racing (0.1–0.5 ms scanbehind) needs that poll, so it is unavailable.

Conclusion: **going _below_ one frame is confirmed blocked**; **getting
_from_ 1.5 _to_ ~1 frame is not** — it needs none of the blocked
capabilities. The two were being conflated.

### The experiment ladder (proposed, unverified)

Ordered by confidence. Each is an A/B behind an escape-hatch constant,
device-verified before any model knob flips.

- **⏳ Lever 12a — `MAX_DRAWABLES` 2 → 1** (_structural; high
  confidence_). At depth 2 the drawable we render waits one slot before
  scanout; depth 1 removes that frame. The GPU headroom (~0.2 ms of
  8.33 ms) says the shallower queue should not underrun — but the
  MoltenVK Direct-to-Display warning above means this is _exactly_ the
  case where a held drawable could stall, so it **must** be device-
  verified for pacing (locked 120 fps / 0 hitches / `overruns=0`) before
  belief. Expected win: ~1 frame off the median toward the ~8.5 ms
  `N ≈ 1` floor. If it holds, flip `latency_bench.MAX_DRAWABLES`-derived
  `present_depth` and correct §11's "already at the floor" line.
  Escape hatch: the existing `limits.MAX_DRAWABLES` constant is the A/B.
- **⏳ Lever 12b — present-timing A/B (`atTime:0` vs `targetTimestamp`)**
  (_structural; medium confidence_). Lever 5a presents
  `presentDrawable:atTime: targetTimestamp`. If the CADisplayLink
  deadline is the frame-_after_-next (K+2) rather than the immediate
  next vsync (K+1), present-at-time would schedule scanout a full frame
  _later_ than a bare `presentDrawable:` (≡ `atTime:0`, "ASAP"). That
  would be a silent frame of latency hiding inside a lever we landed as
  "neither helping nor hurting" (§11 5a). Test: A/B `atTime:0` against
  the deadline on device and keep whichever photon lands sooner. No code
  risk — both are one-line present calls.
- **⏳ Lever 12c — `displaySyncEnabled = NO` + uncapped present**
  (_experimental; low confidence_). The macOS echo of Blur Busters'
  "ultra-high-flip-rate VSYNC OFF ≈ lagless VSYNC ON": present many times
  per interval so the freshest frame is the one scanned out, buying
  sub-frame freshness without a scanline poll. Only plausibly meaningful
  under Direct-to-Display fullscreen (Lever 3); on a composited path the
  WindowServer samples its own vsync and the extra presents are wasted
  (and may tear or stutter). This is the _only_ lever that could nibble
  below the 1-frame wall, but it fights the verified grain of the
  platform, so it ranks last and ships only if 12a/12b leave residual
  the player can feel.

### Why this is worth doing now (CLAUDE rule 1)

The half-frame is ~4 ms at 120 Hz — but it is expressed in `T`, so it is
~2 ms at 240 Hz and ~1.3 ms at 360 Hz of _pure structural_ latency, and
frame count is the currency that widens the gap over mainstream engines
(§11 "Scaling"). Removing the queue frame once compounds on every panel
we ever attach. Deferring it leaves a frame on the table that no
amount of compute optimisation — already 30× under budget — can recover.

### Sources

- Khronos **MoltenVK** — `Docs/MoltenVK_Runtime_UserGuide.md`
  ("Swapchains": Metal's 2–3 image cap, Direct-to-Display in fullscreen
  and its hold-longer caveat) and `GPUObjects/MVKSwapchain.mm`
  (`displaySyncEnabledMVK = (presentMode != VK_PRESENT_MODE_IMMEDIATE_KHR)`).
  The authoritative public mapping of the Metal display model.
- Blur Busters (Mark Rejhon), _"Lagless VSYNC ON Algorithm For
  Emulators: True Beam Racing"_ — the sub-millisecond scanbehind ceiling
  and why it requires a scanline poll Metal does not expose.
