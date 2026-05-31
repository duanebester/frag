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

> ✅ **Done.** `tick.zig`'s ~1750 production lines were split into six
> `sim/systems/*.zig` leaves; the driver is now a ~815-line orchestrator
> (header, `SimState`, init/attach, `hostCommandForLiveness`, `tickOnce`,
> `tickAdvance`, and the shared `pushAudioEvents` drain). Function bodies
> moved byte-for-byte — `zig build test` stays **803/803**, `bot-soak`
> verdicts (handshake tick, `damage_events`, `respawns`, connected counts,
> 3.70× scaling) are unchanged, and ReleaseFast is warning-clean.
>
> **Notes from implementing:** the systems take `*SimState` (defined in
> `tick.zig`) and import the driver back for the type — a file-level import
> cycle Zig resolves lazily (systems only name `tick.SimState` inside fn
> bodies, never at container scope). `pushAudioEvents` stayed in the driver
> rather than a leaf: both fire paths (`tickOnce` host fire and
> `peer_input` peer fire) drain through it and it carries no `SimState`, so
> a `systems/` home would only add a cross-edge. `movement.zig` is a true
> leaf (primitive args, no `tick` import). The determinism-critical call
> ordering is documented at the import block and preserved exactly. Tests
> were left inline (the driver is now under the rule-24 ~1000-line
> threshold); splitting them into `tick_test.zig` is an optional follow-up.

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

> ✅ **Done.** `engine.zig` shrank from 2221 → ~1046 lines and is now just
> the owner: the `Engine` struct, `initInPlace`, `deinit`, the two bot-init
> helpers, and `run`. The procedures moved into two `engine/` sub-modules —
> `frame_loop.zig` (the per-frame driver + render helpers) and
> `diagnostics.zig` (the banner + once-per-second printers). `runOneFrame`
> is now a thin orchestrator that calls `runInputPhase` / `runSimPhase` /
> `runRenderPhase`, closing the rule-5 violation. Every moved function body
> was lifted byte-for-byte (verified by `diff` against the pre-split file);
> `zig build test` holds at **803/803**, the layer-DAG check passes
> unchanged, ReleaseFast is warning-clean, and `bot-soak` verdicts are
> identical (handshake @ tick 257, `connected=7/7`, `damage_events=1`,
> `respawns=1`).
>
> **Notes from implementing:** the two sub-modules import `Engine` back from
> `../engine.zig`, the same lazy file-level cycle `sim/systems/*` use against
> `tick.SimState` (item 3). The phase split preserves behaviour by reading
> the monotonic clock **once** — `runSimPhase` captures `now_ns` just before
> `tickAdvance` and returns it, and `runOneFrame` threads that same value
> into `runRenderPhase` so the camera interp alpha still matches the tick the
> snapshot was published at; re-reading the clock per phase would have
> desynced it. `BOT_SEED_V1` became `pub` (the startup banner prints it, the
> bot init in `engine.zig` consumes it — single source of truth, no
> duplicate). Four imports (`audio_sounds`, `gfx_shaders`, `socket_mod`,
> `transport_mod`) went dead once their only users moved and were pruned.
> `build.zig`'s layer checker had already pre-classified `engine/` at rank 4,
> so the new files landed correctly with no checker change.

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

> ✅ **Partially done — telemetry home created; bench mains intentionally
> left at root.** `frame_stats.zig` moved to `telemetry/frame_stats.zig`
> (the PERF.md landing zone), with its importers (`engine.zig`,
> `engine/frame_loop.zig`, `gfx/hud.zig`, `main.zig`) and the
> `check-layers` rank table updated; `telemetry/` is a fresh rank-3
> directory. `zig build test` and `check-layers` pass clean.
>
> **Finding while implementing:** the two bench mains (`bot_soak.zig`,
> `parallel_for_bench.zig`) **cannot** move into `src/bench/` (or a
> `tools/` dir) without a much larger refactor. A Zig module's `@import`
> sandbox is the directory of its _root source file_, and these files are
> executable module roots that reach up into `sim/`, `core/`, `net/`,
> `jobs/`, `maps/`, `platform/`. Rooting them in `src/bench/` shrinks the
> sandbox to `src/bench/`, so every `../sim/…` import (and the existing
> `../`-imports in `bench/soak_peer.zig` + `bench/bot_driver.zig`, which
> only compile because the module is rooted at `src/`) fails with
> "import of file outside module path". The `bench/` helpers were
> deliberately designed around a `src/`-rooted module. Relocating the
> mains would require exposing the engine tree as a named module and
> rewriting those imports — out of scope for an S-effort mechanical move,
> so the two mains stay at root. The rationale is pinned in
> `build.zig`'s `rankForRootFile`.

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

## 6. `net/` is a god-module — split `net.zig`, optionally sub-folder _(M effort, med value)_ — ✅ **Done** (primary action)

Four of the twelve >1000-line files live flat in `net/`, mixing three
layers: `net.zig` (2848), `snapshot_delta.zig` (1721), `transport.zig`
(1457), `handshake.zig` (1370).

**Primary action (the real win):** split `net.zig`'s ~1220 production
lines — it currently holds both server and client orchestration in one
file.

**Status:** the `net.zig` split is **done**. `net.zig` dropped 2848 →
610 lines (~470 production) and is now a pure owner/dispatcher:
`NetState`, `Counters`, `InitError`, `initInPlace`/`deinit`, `netTick`,
and the shared peer-count diagnostics. The two roles moved to siblings:

```
net/
  net.zig        ← owns NetState + netTick dispatch; re-exports the
                   public entry points so external callers are unchanged
  server.zig     serverHandler, serverRecordInput, serverPublishToPeers,
                   serverLookupInput, netLookupInputForSim   (288 lines)
  client.zig     clientHandler, clientDecodeSnapshot, clientSendInput,
                   netReconcileLocal, findMySlotByClientId    (366 lines)
  net_test.zig   the full suite, moved verbatim (CLAUDE rule 24)  (1745)
```

`server.zig`/`client.zig` import `net.zig` for the `NetState` type;
`net.zig` imports them for dispatch — a mutual import that compiles
cleanly in Zig (lazy decl resolution, no real cycle). No behaviour
change: 804/804 tests pass, the layer-DAG check holds, and `bot-soak`
stays green. The **optional** sub-foldering below was **not** done, per
the caveat — flat `net/` is fine.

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

## 7. Kill the `_mod` import suffix _(S effort, low-med value)_ — ✅ **Done**

> ✅ **Done.** Swept every `_mod` alias to a bare/domain-noun binding and
> pinned the rule in `CLAUDE.md` (rule 9 addendum). The doc's "81
> occurrences" counted import lines; the real rename surface was **~900
> identifier usages across 34 files** (`player_mod` alone was 195,
> `bvh_mod` 125, `peer_players_mod` 106). 804/804 tests pass, the
> layer-DAG check holds, and `ReleaseFast` builds clean.
>
> **Finding that shaped the fix:** the established convention is already
> the **bare module noun** — where there's no collision these modules are
> imported plainly (`net`, `input_state`, `weapons`, …). `_mod` was only
> ever a shadow-dodge for a same-named struct field or parameter
> (`bvh: *bvh.Bvh`). So "killing `_mod`" meant resolving each collision
> site with a non-colliding noun rather than picking a global scheme.
>
> **Convention applied** (CLAUDE rule 9 addendum documents it):
>
> - **Singular-concept modules → synonym:** `player→pawn`, `bvh→accel`,
>   `rng→random`, `net→network`, `health→vitals`, `ao→occlusion`,
>   `input_state→commands`, `tick→simtick`, `mixer→audio_mixer`,
>   `workers→worker_set`, `deque→work_deque`, `client→net_client`.
> - **Collection modules → singular module / plural instance:**
>   `decal_ring→decal` (builds `decals`), `tracer_ring→tracer`,
>   `audio_event_ring→audio_event`, `peer_players→peers`,
>   `player_history→pose_history`, `input_history→input_log`,
>   `counter→counters`, `fiber→fibers`, `weapons→guns`. The split is
>   load-bearing: a module that exports free functions needs its
>   namespace _and_ the instance in the same scope
>   (`decal.push(decals, …)`), so they cannot share a name.
> - **No-collision modules → bare noun:** `reconcile`, `transport`,
>   `socket`, `hud`, `box_map`, `arena`.
>
> Two gotchas worth recording: `health→hp` was rejected because
> `snapshot_write.zig` has a param `hp` and Zig errors when a file-scope
> decl is shadowed by a parameter (hence `vitals`); and three redundant
> double-imports (two in `tick.zig`, the `player_mod_local` test alias)
> were deleted rather than renamed.

`engine.zig` and others aliased imports as `decal_ring_mod`,
`tracer_ring_mod`, `net_mod`, `audio_event_ring_mod`, … to dodge
shadowing same-named struct _fields_. **81 occurrences** across the tree —
systemic, and it rubbed against CLAUDE rule 9 (don't overload names).

Root cause: a file `foo.zig` exports type `Foo`, and the engine has a
field `foo: Foo`, so `const foo = @import("foo.zig")` collides.

**Action — pick one convention and apply it everywhere:**

- import modules as the **domain noun** (`@import("sim/decal_ring.zig")`
  → `decals`), **or**
- have modules export a primary type whose name differs from the file.

Low urgency, but 81 papercuts; pin the rule so new code stops adding to it.

---

## 8. Enforce the layer DAG in CI _(S effort, med value — rot insurance)_

> ✅ **Done.** Implemented as a `build.zig` `check-layers` step (a custom
> `makeFn` that walks `src/`, ranks each directory, and rejects any
> upward `@import`). It is folded into `zig build test`, so CI enforces it
> for free. The walk uses `b.graph.io` + the build-root handle, so it is
> cwd-independent. Verified by probe: a deliberate `core → gfx` import
> fails with a precise message; the current tree passes clean.
>
> **Finding while implementing:** the DAG below is _aspirational_, not
> what the tree currently is. The live graph has production cycles —
> `sim ↔ game`, `sim ↔ audio`, and `platform → audio → sim → game →
platform` — plus `geom → game` (`bot_proxy.zig` reuses `player.zig`
> constants). Mutually-recursive directories can't be totally ordered, so
> the checker groups the mid-tier (`geom`/`maps`/`game`/`sim`/`audio`/
> `platform`) into one rank and enforces the boundaries that _do_ hold:
> the `core` kernel imports nothing upward, and nothing below
> `gfx`/`net`/`ai`/`engine` reaches up into them. Splitting that mid-tier
> into finer ranks needs the cycles broken first (items 3, 4, 7). One
> test-only edge (`core/bvh.zig` → `geom/comptime.zig`, fixture meshes) is
> allow-listed in `build.zig` with a rationale.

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

| #   | Item                                          | Effort | Value    | Notes                                                          |
| --- | --------------------------------------------- | ------ | -------- | -------------------------------------------------------------- |
| 1   | Refresh stale PLAN §4 tree                    | XS     | High     | trust / navigation                                             |
| 2   | Pin the inline-vs-split test convention       | XS     | High     | sets the rule before more drift                                |
| 3   | Split `tick.zig` → `sim/systems/`             | M      | High     | the core god-file; preserve tick order (determinism)           |
| 4   | Extract `engine.zig` diagnostics + frame loop | S      | Med-High | also closes the rule-5 `runOneFrame` violation                 |
| 5   | `telemetry/` home + move bench mains          | S      | Med      | unblocks PERF.md cleanly                                       |
| 6   | Split `net.zig`; optional `net/` subfolders   | M      | Med      | ✅ done — split into `server.zig`/`client.zig`; folder skipped |
| 7   | Kill `_mod` suffix convention                 | S      | Low-Med  | ✅ done — ~900 sites renamed; rule pinned in CLAUDE.md         |
| 8   | Layer-DAG import test                         | S      | Med      | rot insurance                                                  |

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
