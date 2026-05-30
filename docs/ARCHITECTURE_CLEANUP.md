# gooey3 — Architecture Cleanup Plan

> Goal: keep a 53k-line engine **navigable and honest** as it grows. This
> is a structural-debt backlog — no behaviour changes, no new features.
> Every item is a refactor or a documentation fix that makes the next
> 50k lines easier to write and review.

Companion docs: [`PLAN.md`](./PLAN.md) (design + the §4 source tree this
doc corrects), [`PROGRESS.md`](./PROGRESS.md), [`PERF.md`](./PERF.md)
(the telemetry work that item 5 unblocks), [`../CLAUDE.md`](../CLAUDE.md)
(the 24 rules — several items below are rule 5 / rule 9 / rule 10 applied
at the _file_ level instead of the function level).

All line counts and evidence below were measured at the time of writing
(`wc -l`, `grep`); re-measure before acting, since the tree moves.

---

## 0. What the structure already gets right (keep these)

The bones are good — this plan is polish, not rescue.

- **Clean domain split** (`core` / `jobs` / `ecs` / `sim` / `gfx` / `net`
  / `audio` / `ai` / `geom` / `platform`) maps 1:1 to PLAN subsystems. A
  newcomer can guess where code lives.
- **`core/` is a true kernel** — `math`, `pool`, `arena`, `bvh`, `rng`,
  `frustum`, `log`. Leaf-level, no upward dependencies.
- **`limits.zig` as the single cap file** (CLAUDE rule 4) — rare and
  correct.
- **Single-file dirs** (`ecs/`, `maps/`) are deliberate growth seams, not
  mistakes. Leave them.

---

## 1. The PLAN §4 source tree is stale _(do first — XS effort, high value)_

> ✅ **Done.** PLAN §4 was regenerated from the live tree and now carries a
> freshness pointer ("`tree src/` is the source of truth"). The table below
> is kept as the historical evidence of what was stale.

The documented map no longer matched reality, so it actively misled any
reader who trusted it.

| PLAN §4 says                      | Reality                                                     |
| --------------------------------- | ----------------------------------------------------------- |
| `platform/audio.zig`              | renamed `platform/coreaudio.zig`                            |
| `sim/hitscan.zig`                 | does not exist — folded into `weapons.zig` / `tick.zig`     |
| `geom/primitives.zig`             | does not exist — it is `geom/bot_proxy.zig`                 |
| `game/{projectile,decals,fx}.zig` | moved to `sim/{decal_ring,tracer_ring}.zig` + `gfx/fx.zig`  |
| (no `net/`)                       | 13-file networking tree — the largest module                |
| (no `bench/`)                     | `bench/` + two root bench mains                             |
| `sim/` = 5 files                  | `sim/` = 13 files                                           |
| `gfx/` = 4 files                  | `gfx/` = 9 files (adds `buffers`, `camera`, `hud`, `peers`) |

**Action:** regenerate §4 from the actual tree, or replace it with a
per-directory responsibility table plus a "see `tree src/`" pointer.
~15 minutes; restores the map's trustworthiness.

---

## 2. Decide the inline-test convention _(XS effort, high value)_

> ✅ **Done.** Convention pinned as **CLAUDE rule 24 (Test File Organization)**:
> inline tests below ~1000 production lines, split into a sibling `*_test.zig`
> above it. No code moved yet — the rule governs new growth and is the
> precondition for items 3 and 6 (which will split tests as they decompose
> the god-files).

The scary file sizes are mostly tests living next to code. Honest split:

| File              | Total | Production | Tests (first `test` line)      |
| ----------------- | ----- | ---------- | ------------------------------ |
| `sim/tick.zig`    | 4114  | **~1750**  | ~2360 (57 tests, first @ 1753) |
| `net/net.zig`     | 2848  | **~1220**  | ~1620 (35 tests, first @ 1223) |
| `sim/weapons.zig` | 1602  | **~840**   | ~760 (first @ 841)             |
| `engine.zig`      | 2221  | **2221**   | none                           |

So `tick.zig` is ~1750 lines of logic, not 4114 — but a reader still
scrolls past ~2400 lines of tests to navigate it. Zig supports both
inline tests and split test files
(`test { _ = @import("tick_test.zig"); }`); both are idiomatic.

**Action — pin one convention and document it in CLAUDE.md or here:**

- Keep **inline tests** for leaf modules (`core/`, small files) — tests
  next to code is the Zig default and works well there.
- **Split** the test suite into a sibling `*_test.zig` once a file crosses
  **~1000 production lines**, so orchestrators stay readable.

This is the cheapest way to stop the drift before more 4000-line files
appear. CLAUDE rule 10 (shrink scope) at the file level.

---

## 3. `sim/tick.zig` is a god-file — split into `sim/systems/` _(M effort, high value)_

Its docstring says "fixed-timestep tick driver," but the ~1750 production
lines span **seven responsibilities** (function evidence from the current
file):

- movement integration — `integrateMovingCollidables`, `integrateChunk`
- snapshot writing — `writeSnapshot`, `writeDecals`, `writeTracers`,
  `writePlayerZero`, `writePlayers`, `writePeerSnapshotSlot`
- peer-input application — `applyPeerInputs`, `applyOnePeerInput`
- lag-comp capsule building — `buildLagcompCapsules`, `appendPlayerHitboxes`,
  `pack*Capsules`
- damage — `applyDamageFromCapsuleHit`
- respawn — `applyRespawns`, `respawnHost`, `respawnPeerSlot`
- audio-event push — `pushAudioEvents`

**Target shape** — `tick.zig` becomes a thin orchestrator (control flow
only) that calls leaf systems. This is CLAUDE rule 5 ("control flow in
parents, computation in helpers") and rule 20 (hot-loop extraction)
applied at file granularity, and the 213-line `tickOnce` decomposition
falls out of it naturally:

```
sim/
  tick.zig             ← control flow only: substep loop, system ordering
  systems/
    movement.zig       ← integrateMovingCollidables, integrateChunk
    snapshot_write.zig ← writeSnapshot / Decals / Tracers / Players / PeerSlot
    peer_input.zig     ← applyPeerInputs, applyOnePeerInput
    lagcomp.zig        ← buildLagcompCapsules, pack*Capsules, appendHitboxes
    damage.zig         ← applyDamageFromCapsuleHit
    respawn.zig        ← applyRespawns, respawnHost, respawnPeerSlot
```

**Determinism guard:** the system _ordering_ inside a tick is load-bearing
for bit-determinism (PLAN decision 11). The split must preserve call order
exactly; the orchestrator is the single place that encodes it. Add a
comment at the call site stating the order is determinism-critical
(CLAUDE rule 16: always say why).

---

## 4. `engine.zig` is a god-object — extract procedures, keep the owner _(S effort, med-high value)_

2221 lines, **zero tests, all production.** The `Engine` struct rightly
owns every handle (NSApp, renderer, world, jobs, snapshots, net, audio),
but it also carries the frame loop _and_ the diagnostics/banner printers:

- `runOneFrame` — ~400 lines (also the worst CLAUDE rule 5 offender)
- `logStartupBanner` — 185 lines
- `logNetDiagnostic` — 153 lines

**Action:** move the _procedures_ out, keep the struct as the owner.

```
engine.zig              ← the Engine struct + initInPlace/deinit (ownership)
engine/
  frame_loop.zig        ← runOneFrame split into input/sim/render phases
  diagnostics.zig       ← logStartupBanner, logNetDiagnostic, logAudioDiagnostic
```

`runOneFrame` should split into `runInputPhase` / `runSimPhase` /
`runRenderPhase` helpers — this simultaneously closes the rule 5 (70-line)
violation flagged in the deep-dive.

---

## 5. Root-level clutter + a home for telemetry _(S effort, med value; unblocks PERF.md)_

`src/` root holds the three load-bearing files (`main.zig`, `engine.zig`,
`limits.zig`) **plus drift**: `bot_soak.zig`, `parallel_for_bench.zig`,
`frame_stats.zig`.

**Action:**

- Move the two bench _mains_ next to `bench/util.zig` (or into a `tools/`
  dir), so `src/` root is just the three load-bearing files. Update the
  `build.zig` `bench` / `bot-soak` step paths.
- Create `telemetry/` (or `stats/`) and move `frame_stats.zig` there. This
  is the natural landing zone for the `GpuStats`, click-to-photon, and
  hitch-counter modules from [`PERF.md`](./PERF.md) — grouping them
  signals "this is the instrumentation layer" and keeps the perf work from
  re-cluttering the root.

---

## 6. `net/` is a god-module — split `net.zig`, optionally sub-folder _(M effort, med value)_

Four of the twelve >1000-line files live flat in `net/`, mixing three
layers: `net.zig` (2848), `snapshot_delta.zig` (1721), `transport.zig`
(1457), `handshake.zig` (1370).

**Primary action (the real win):** split `net.zig`'s ~1220 production
lines — it currently holds both server and client orchestration in one
file.

**Secondary (optional) action:** sub-folder to make the layering legible:

```
net/
  transport/   socket, connection, packet, transport, handshake
  replication/ snapshot_delta, snapshot_history, baseline_ring, quantise
  prediction/  reconcile, input_ring, input_packet
  net.zig      ← orchestration (post-split)
```

**Caveat (CLAUDE rule 1, don't add complexity for its own sake):** flat
13-file `net/` is also fine in Zig. Do **not** re-folder just for
aesthetics — the load-bearing change is splitting the `net.zig` god-file;
the foldering is secondary polish to do only if the layering keeps
confusing readers.

---

## 7. Kill the `_mod` import suffix _(S effort, low-med value)_

`engine.zig` and others alias imports as `decal_ring_mod`,
`tracer_ring_mod`, `net_mod`, `audio_event_ring_mod`, … to dodge
shadowing same-named struct _fields_. **81 occurrences** across the tree —
systemic, and it rubs against CLAUDE rule 9 (don't overload names).

Root cause: a file `foo.zig` exports type `Foo`, and the engine has a
field `foo: Foo`, so `const foo = @import("foo.zig")` collides.

**Action — pick one convention and apply it everywhere:**

- import modules as the **domain noun** (`@import("sim/decal_ring.zig")`
  → `decals`), **or**
- have modules export a primary type whose name differs from the file.

Low urgency, but 81 papercuts; pin the rule so new code stops adding to it.

---

## 8. Enforce the layer DAG in CI _(S effort, med value — rot insurance)_

There is an implicit dependency layering —
`core ← {jobs, ecs, geom} ← sim ← {gfx, net, ai} ← engine` — but nothing
enforces it. Zig will happily let `core/` import `sim/` and nobody notices
until the kernel is tangled.

**Action:** add a ~30-line test (or `build.zig` step) that scans each
directory's `@import` targets and fails if a lower layer reaches up. This
is the structural analogue of the sentinel allocator (`core/arena.zig`):
the allocator catches alloc-after-init rot at runtime; this catches
architectural rot at build time. Cheap insurance for a codebase this
disciplined everywhere else.

---

## 9. Priority / sequencing

| #   | Item                                          | Effort | Value    | Notes                                                |
| --- | --------------------------------------------- | ------ | -------- | ---------------------------------------------------- |
| 1   | Refresh stale PLAN §4 tree                    | XS     | High     | trust / navigation                                   |
| 2   | Pin the inline-vs-split test convention       | XS     | High     | sets the rule before more drift                      |
| 3   | Split `tick.zig` → `sim/systems/`             | M      | High     | the core god-file; preserve tick order (determinism) |
| 4   | Extract `engine.zig` diagnostics + frame loop | S      | Med-High | also closes the rule-5 `runOneFrame` violation       |
| 5   | `telemetry/` home + move bench mains          | S      | Med      | unblocks PERF.md cleanly                             |
| 6   | Split `net.zig`; optional `net/` subfolders   | M      | Med      | split first, folder only if needed                   |
| 7   | Kill `_mod` suffix convention                 | S      | Low-Med  | 81 sites; pin the rule                               |
| 8   | Layer-DAG import test                         | S      | Med      | rot insurance                                        |

**Recommended order:** 1 → 2 first (they cost minutes and set the rules of
the road), then 3 and 4 (the highest-value refactors), then 5–8 as
capacity allows.

---

## 10. Guardrails for every item

- **No behaviour change.** Each refactor must leave `zig build test`,
  `zig build bench`, and `zig build bot-soak` verdict numbers bit-identical
  (the `bench/util.zig` lift in Pass 8.9 is the precedent: move code, prove
  no number moved).
- **Determinism is sacred** (PLAN decision 11). Item 3 especially must
  preserve tick-internal ordering exactly.
- **One concern per PR**, with a descriptive commit message (CLAUDE rule 9)
  — these are mechanical moves; keep them reviewable and individually
  revertible.
- **Re-measure before acting.** Line counts here are a snapshot; the tree
  moves.
