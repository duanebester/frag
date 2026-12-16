# Module Audit — frag

A working document for walking the `src/` tree module by module, recording
what each one **does**, its **current interface**, and **how it is used**, then
turning those findings into concrete **simplification / cleanup** actions.

This is the per-module successor to the (now-deleted) `docs/ARCHITECTURE_CLEANUP.md`
backlog. Where that doc tracked numbered structural-debt _items_, this one is
organised by _module_ so we can sweep the whole tree systematically and leave a
paper trail behind each pass.

> **Status:** scaffold. The methodology, lenses, and tracker are filled in; the
> per-module findings are stubbed and get filled in as we run each audit.

---

## 1. Goal

1. Build a shared, accurate mental model of every module in `src/` — purpose,
   public surface, and call sites.
2. Surface concrete cleanup opportunities: dead code, oversized files, leaky
   interfaces, naming drift, doc drift, and rule violations.
3. Convert findings into small, safe, reviewable changes — one module (or one
   tight group) at a time, each validated by `zig build test`.

Cleanup is graded against the 24 rules in [`../CLAUDE.md`](../CLAUDE.md). When a
finding cites a rule, use its number (e.g. "rule 5: 70-line function limit").

---

## 2. How to use this doc (the per-module loop)

Work **one module at a time**, top of the tracker down (or pick by priority).
For each module:

1. **Read** the file(s) and the header doc-comment.
2. **Fill in the four fields** in that module's section below:
   - _Does_ — one or two sentences, plain language.
   - _Interface_ — the public surface: exported types, `pub fn`s, constants.
     Note the _shape_ (rule 10: simpler return types; rule 5: function size).
   - _Used by_ — who imports it and through which symbols. Use the commands in
     §4 to find call sites; don't guess.
   - _Cleanup_ — a bulleted list of concrete, actionable findings, each tagged
     with the relevant CLAUDE rule and a rough size (S/M/L).
3. **Set the status** in the tracker (§5): `TODO → AUDITED → CLEANED`.
4. If a finding is worth doing now and is small + safe, do it in the same pass
   and validate. Otherwise leave it as a checked-off action item for later.

**Do not** batch large refactors across many modules in one change — that
defeats reviewability and risks the determinism invariants (PLAN decision 11).
One module's cleanup = one focused commit with a descriptive message (rule 9).

---

## 3. Per-module audit template

Copy this block when starting a module that doesn't have one yet:

```md
#### `path/to/file.zig` (<LOC> lines, rank <n>)

- **Does:** …
- **Interface:** …
- **Used by:** …
- **Cleanup:**
  - [ ] (rule N, S/M/L) …
- **Status:** TODO
```

---

## 4. Investigation commands

Useful one-liners while auditing (run from the repo root):

```sh
# Production vs. total line counts (rule 24 split threshold is ~1000 production)
find src -name '*.zig' -exec wc -l {} + | sort -rn

# Who imports a given module?  (call-site discovery for "Used by")
grep -rn '@import(".*ecs/archetype.zig")' src

# What does a module export?  (interface surface)
grep -nE '^\s*pub (fn|const|var)' src/ecs/archetype.zig

# Public functions longer than the eye can scan (rule 5 candidates)
grep -nE '^pub fn ' src/sim/weapons.zig

# Find the layer-DAG ranks and the import checker
sed -n '300,460p' build.zig

# Validate after any change (also runs the layer-DAG checker)
zig build test
zig build -Doptimize=ReleaseFast   # rule 23: catch optimized-only warnings
```

---

## 5. Cleanup lenses

Apply these lenses to every module. They are the recurring smells in a
static-allocation, zero-dependency, determinism-first engine:

> **Deletion policy (dead code).** CLAUDE rule 1 says solve it correctly the
> first time — "the second pass may never come." Applied to dead code, the bar
> is: _if it is not called by lib/production code or a genuine public-facing
> API, delete it._ Concretely:
>
> - **Test-only symbols** (reached only by their own inline tests) are deleted,
>   and the tests that existed solely to exercise them go with them. If a test
>   used the symbol as a state probe, inline the underlying field reads at the
>   call site instead (e.g. `Pools.inFlight` →
>   `normal.in_flight + large.in_flight`).
> - **"Ahead-of-need" libraries** (e.g. unused comptime geometry generators)
>   are deleted even though they cost zero runtime bytes until instantiated —
>   they are maintenance surface and speculative scaffolding (rule 1).
> - **Generated-but-unread data** (e.g. convex `brush_planes` no consumer reads
>   at runtime) is deleted; it also reclaims `.rodata`.
> - **Reachable defensive fallbacks** (e.g. `detectPCoreFallback`, called on a
>   sysctl failure path) are _not_ dead — keep + annotate.
>
> Verify with grep before cutting: a symbol is a keeper only when a non-test
> `.zig` file references it, or it is part of a locked public surface.

| Lens                      | Rule(s) | What to look for                                                                                                                                                                                                                                                                                                                                                                           |
| ------------------------- | ------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| **Oversized file**        | 24      | >~1000 _production_ lines → split into a sibling `*_test.zig` or extract helpers.                                                                                                                                                                                                                                                                                                          |
| **Oversized function**    | 5, 20   | >70 lines, or a hot loop that should be a primitive-arg leaf function.                                                                                                                                                                                                                                                                                                                     |
| **Leaky interface**       | 9, 10   | Exports that no one imports; internals that should be `pub`-private; complex return types (`!?T` where `void`/`bool` would do).                                                                                                                                                                                                                                                            |
| **Naming drift**          | 9       | Abbreviations, `_mod`-style names, adjective/participle names, mismatched-length pairs, unit suffixes missing.                                                                                                                                                                                                                                                                             |
| **Dead / shim code**      | 1, 10   | Re-export shims, unused params, vestigial phase scaffolding. **Deletion policy:** anything with no _production_ call path is removed, not annotated — including symbols reached only by their own tests (the test goes too) and "ahead-of-need" comptime libraries. Keep a symbol only if lib/production code or a genuine public-facing API calls it. See the deletion policy note above. |
| **Allocation after init** | 2, 4    | Any `append`/`create`/`alloc` reachable from a frame/tick path.                                                                                                                                                                                                                                                                                                                            |
| **Assertion gaps**        | 3, 11   | <2 assertions/fn; missing paired write/read asserts; un-asserted negative space.                                                                                                                                                                                                                                                                                                           |
| **Missing caps**          | 4       | Loops/queues/buffers without a hard cap from `limits.zig`.                                                                                                                                                                                                                                                                                                                                 |
| **Doc drift**             | 16      | Header comments naming dead phases/docs; `PLAN.md §4` tree out of sync.                                                                                                                                                                                                                                                                                                                    |
| **Buffer bleed**          | 21      | GPU/net/audio buffers whose padding isn't explicitly zeroed.                                                                                                                                                                                                                                                                                                                               |
| **Type width**            | 15      | `usize` where an explicit `u32`/`u64` is needed for wire/determinism.                                                                                                                                                                                                                                                                                                                      |

---

## 6. Cross-cutting findings (whole-tree, do these first)

These were spotted while building the tracker and aren't tied to a single
module:

- [x] **(rule 16, S) Doc drift — missing referenced docs.** Done — the perf
      and architecture-cleanup work shipped, so `docs/PERF.md`,
      `docs/PERF_FINDINGS.md`, and `docs/ARCHITECTURE_CLEANUP.md` were
      planning/working docs with nothing left to design. Rather than restore or
      repoint dead links, the **citations were stripped** tree-wide: the
      `Tier`/`lever` vocabulary is kept as plain lowercase shorthand
      (`PERF.md Tier 1a` → `perf tier 1a`, `PERF.md lever 3` → `perf lever 3`),
      dead `§N` section pointers and `ARCHITECTURE_CLEANUP item N` tags are
      dropped, and the code comments already carry the real _why_. Touched
      `build.zig` (L262/L301/L596 + step strings) and `PLAN.md §4` plus ~90
      comment sites across `engine.zig`, `engine/frame_loop.zig`, `gfx/*`,
      `platform/*`, `sim/*`, `telemetry/*`, and `bench/*`. A tree-wide grep for
      `PERF\.md|PERF_FINDINGS|ARCHITECTURE_CLEANUP` now returns zero hits.
- [ ] **(rule 24, L) Oversized production files.** Files over ~1000 _production_
      lines that need a split check (test files already split are noted; LOC is
      total unless a verified production count is given):
      `sim/weapons.zig` (2064 total / **~1130 production** — confirmed split
      candidate, see `src/sim/sim.md`), `net/snapshot_delta.zig` (1721 total /
      **~780 production** — **not** a split candidate, see `src/net/net.md`),
      `ai/bot.zig` (1543 total / **~995 production** — confirmed split
      candidate along the `BotDriver`/`Bot` seam, see `src/ai/ai.md`),
      `gfx/hud.zig` (1471 total / **984 production** —
      borderline, just under the threshold, see `src/gfx/gfx.md`), `engine.zig`
      (1464 — **all production, no tests**; confirmed split candidate, see
      `src/engine/engine.md`), `net/transport.zig` (1457 total / **~735
      production** — **not** a split candidate, see `src/net/net.md`),
      `core/math.zig` (1420), `net/handshake.zig` (1370 total / **~748
      production** — **not** a split candidate, see `src/net/net.md`),
      `stress_bench.zig` (1220 total / **~1150 production** — **omitted from
      this list originally**; confirmed split candidate, see
      `src/bench/bench.md`), `sim/player_history.zig` (1126 total /
      **~667 production** — **not** a split candidate, see `src/sim/sim.md`),
      `engine/frame_loop.zig` (1053 — **~1051 production, no tests**; confirmed
      split candidate, see `src/engine/engine.md`), `ecs/archetype.zig` (1009).
      Confirm the production-line count per rule 24 before splitting.
- [x] **(rule 9, S) `jobs/mod.zig` naming.** Done — renamed to `jobs/jobs.zig`
      and imported as `const jobs = @import("jobs/jobs.zig")`. Touched the three
      call sites (`engine.zig`, `parallel_for_bench.zig`, `main.zig` test
      aggregator) plus the module's own header example; `zig build test` +
      `ReleaseFast` green.
- [x] **(rule 1/10, S) `bench/bot_driver.zig` is a 32-line re-export shim** for
      `ai/bot.zig`'s `BotDriver`. Done — the shim was deleted and the two soak
      harness importers (`bench/soak_peer.zig`, `bot_soak.zig`) were repointed
      directly at `ai/bot.zig` (binding kept as `bot_driver`); the
      `_ = @import("bench/bot_driver.zig")` line was dropped from `main.zig`'s
      test aggregator. `zig build test` + `ReleaseFast` green; `bot-soak`
      compiles.
- [ ] **(rule 16, S) Refresh `PLAN.md §4` source tree** once this audit lands —
      it self-describes as a drifting snapshot.
- [x] **(rule 10/20, M) Triplicated ObjC ivar glue.** Done — hoisted into
      `platform/objc.zig` as `pub fn addMethod`, `setIvar`, `getIvar` (wrapping
      now-private `object_{set,get}InstanceVariable` + `class_addMethod`
      externs). `platform/input.zig`, `display_link.zig`, and `app_delegate.zig`
      dropped their copy-pasted externs/`addMethod` and call the shared helpers.
      `zig build test` + `ReleaseFast` green.
- [x] **(rule 16, S) `docs/PERF.md` drift is widespread in `platform/`.** Done
      — folded into the tree-wide citation strip above. The four files called
      out here (`platform/input.zig`, `display_link.zig`, `app_delegate.zig`,
      `mouse.zig`) had already been cleaned in an earlier pass; the remaining
      `platform/` citations (`cocoa.zig`, `metal.zig`, `metal_api.zig`) were
      stripped in this sweep. No `PERF.md` references remain under `platform/`.

---

## 7. Progress tracker

Ranks mirror the layer-DAG in `build.zig` (rank 0 = leaf kernel, rank 5 =
orchestration). LOC is total lines (production + tests). Status:
`TODO` → `AUDITED` (fields filled) → `CLEANED` (actions done/triaged).

### Rank 0 — `core/` + root caps

| Module               |  LOC | Status  |
| -------------------- | ---: | ------- |
| `limits.zig`         |  401 | CLEANED |
| `core/math.zig`      | 1420 | CLEANED |
| `core/bvh.zig`       |  955 | CLEANED |
| `core/snapshot.zig`  |  800 | CLEANED |
| `core/capsule.zig`   |  750 | CLEANED |
| `core/pool.zig`      |  495 | CLEANED |
| `core/arena.zig`     |  273 | CLEANED |
| `core/log.zig`       |  267 | CLEANED |
| `core/rng.zig`       |  230 | CLEANED |
| `core/frustum.zig`   |  175 | CLEANED |
| `core/transform.zig` |  101 | CLEANED |
| `core/mesh.zig`      |   64 | CLEANED |

### Rank 1 — `jobs/`, `ecs/`, `geom/`, `audio/`

| Module                 |  LOC | Status  |
| ---------------------- | ---: | ------- |
| `ecs/archetype.zig`    | 1025 | CLEANED |
| `geom/comptime.zig`    |  326 | CLEANED |
| `jobs/fiber.zig`       |  939 | CLEANED |
| `audio/mixer.zig`      |  947 | CLEANED |
| `jobs/workers.zig`     |  889 | CLEANED |
| `audio/event_ring.zig` |  478 | CLEANED |
| `jobs/counter.zig`     |  494 | CLEANED |
| `jobs/deque.zig`       |  431 | CLEANED |
| `geom/ao.zig`          |  439 | CLEANED |
| `audio/synth.zig`      |  393 | CLEANED |
| `geom/bot_proxy.zig`   |  410 | CLEANED |
| `audio/sounds.zig`     |  339 | CLEANED |
| `jobs/jobs.zig`        |  266 | CLEANED |
| `geom/figure.zig`      |  149 | CLEANED |

### Rank 2 — `maps/`, `game/`, `platform/`

| Module                      | LOC | Status  |
| --------------------------- | --: | ------- |
| `platform/socket.zig`       | 635 | CLEANED |
| `platform/coreaudio.zig`    | 565 | CLEANED |
| `platform/cocoa.zig`        | 554 | CLEANED |
| `game/input_state.zig`      | 551 | CLEANED |
| `platform/metal.zig`        | 542 | CLEANED |
| `game/player.zig`           | 692 | CLEANED |
| `platform/input.zig`        | 491 | CLEANED |
| `platform/display_link.zig` | 362 | CLEANED |
| `platform/metal_api.zig`    | 323 | CLEANED |
| `platform/mouse.zig`        | 299 | CLEANED |
| `platform/objc.zig`         | 289 | CLEANED |
| `platform/app_delegate.zig` | 233 | CLEANED |
| `maps/box_map.zig`          | 206 | CLEANED |
| `platform/clock.zig`        | 108 | CLEANED |

### Rank 3 — `sim/`, `gfx/`, `telemetry/`

| Module                           |  LOC | Status  |
| -------------------------------- | ---: | ------- |
| `sim/tick_test.zig`              | 2653 | CLEANED |
| `sim/weapons.zig`                | 2064 | CLEANED |
| `gfx/hud.zig`                    | 1471 | CLEANED |
| `sim/player_history.zig`         | 1126 | CLEANED |
| `sim/tick.zig`                   |  949 | CLEANED |
| `telemetry/latency_stats.zig`    |  914 | CLEANED |
| `gfx/pipelines.zig`              |  801 | CLEANED |
| `gfx/fx.zig`                     |  782 | CLEANED |
| `gfx/shaders.zig`                |  738 | CLEANED |
| `gfx/gpu_counters.zig`           |  715 | CLEANED |
| `gfx/frame.zig`                  |  709 | CLEANED |
| `sim/health.zig`                 |  680 | CLEANED |
| `sim/broadphase.zig`             |  614 | CLEANED |
| `sim/peer_players.zig`           |  602 | CLEANED |
| `sim/input_history.zig`          |  513 | CLEANED |
| `gfx/peers.zig`                  |  515 | CLEANED |
| `sim/replay.zig`                 |  508 | CLEANED |
| `gfx/rg.zig`                     |  491 | CLEANED |
| `telemetry/pass_stats.zig`       |  449 | CLEANED |
| `gfx/camera.zig`                 |  443 | CLEANED |
| `sim/physics.zig`                |  413 | CLEANED |
| `telemetry/gpu_stats.zig`        |  345 | CLEANED |
| `sim/systems/lagcomp.zig`        |  311 | CLEANED |
| `sim/decal_ring.zig`             |  289 | CLEANED |
| `sim/systems/snapshot_write.zig` |  284 | CLEANED |
| `telemetry/hitch_counter.zig`    |  282 | CLEANED |
| `sim/hit_spark_ring.zig`         |  265 | CLEANED |
| `sim/tracer_ring.zig`            |  264 | CLEANED |
| `telemetry/frame_stats.zig`      |  243 | CLEANED |
| `gfx/present_timer.zig`          |  241 | CLEANED |
| `gfx/gpu_timer.zig`              |  214 | CLEANED |
| `sim/systems/peer_input.zig`     |  212 | CLEANED |
| `sim/components.zig`             |  190 | CLEANED |
| `gfx/buffers.zig`                |  170 | CLEANED |
| `sim/systems/respawn.zig`        |  111 | CLEANED |
| `sim/systems/damage.zig`         |   68 | CLEANED |
| `sim/systems/movement.zig`       |   67 | CLEANED |

### Rank 4 — `net/`, `ai/`

| Module                     |  LOC | Status    |
| -------------------------- | ---: | --------- |
| `net/net_test.zig`         | 1745 | CLEANED   |
| `net/snapshot_delta.zig`   | 1721 | CLEANED   |
| `ai/bot.zig`               | 1543 | CLEANED\* |
| `net/transport.zig`        | 1457 | CLEANED   |
| `net/handshake.zig`        | 1370 | CLEANED   |
| `net/packet.zig`           |  774 | CLEANED   |
| `net/cli.zig`              |  630 | CLEANED   |
| `net/net.zig`              |  610 | CLEANED   |
| `net/reconcile.zig`        |  605 | CLEANED   |
| `net/quantise.zig`         |  582 | CLEANED   |
| `net/snapshot_history.zig` |  563 | CLEANED   |
| `net/input_ring.zig`       |  517 | CLEANED   |
| `net/baseline_ring.zig`    |  514 | CLEANED   |
| `net/input_packet.zig`     |  494 | CLEANED   |
| `net/connection.zig`       |  394 | CLEANED   |
| `net/client.zig`           |  366 | CLEANED   |
| `net/server.zig`           |  288 | CLEANED   |

\* `ai/bot.zig`: all in-file findings executed (doc drift, `chaseAndShoot`
`fireGate` extraction, `wrapToPi` O(1) bound, leaf assertions, 11 leaky
`pub const` demotions) plus the `bench/bot_driver.zig` shim deletion. The
rule-24 `BotDriver`/`Bot` file split and the dependent rule-9 `bot*` →
bare-verb rename remain deferred: production is ~995 lines (under the
~1000 threshold, so the split is recommended-not-required), and it is a
cross-file refactor (engine/diagnostics/soak consumers + new `*_test.zig`
siblings) best landed as its own focused commit per §2.

### Rank 5 — `engine/`, `bench/`, root orchestration

| Module                   |  LOC | Status    |
| ------------------------ | ---: | --------- |
| `engine.zig`             | 1464 | CLEANED\* |
| `stress_bench.zig`       | 1220 | CLEANED\* |
| `engine/frame_loop.zig`  | 1053 | CLEANED\* |
| `bench/soak_peer.zig`    |  747 | CLEANED\* |
| `bot_soak.zig`           |  701 | CLEANED\* |
| `parallel_for_bench.zig` |  690 | CLEANED\* |
| `engine/diagnostics.zig` |  501 | CLEANED\* |
| `latency_bench.zig`      |  400 | CLEANED   |
| `main.zig`               |  387 | CLEANED\* |
| `bench/util.zig`         |  289 | CLEANED\* |
| `bench/bot_driver.zig`   |   32 | DELETED   |

\* `CLEANED*` = in-file small+safe findings shipped and validated
(`zig build test` + `-Doptimize=ReleaseFast` green; `zig build bench` /
`latency` re-run for the bench harnesses), with a deferred rule-24 file split,
rule-5 function split, or cross-file rename left as its own focused commit per
§2. Detail in [`../src/engine/engine.md`](../src/engine/engine.md) and
[`../src/bench/bench.md`](../src/bench/bench.md). `bench/bot_driver.zig` was
deleted under the §6 shim-removal finding (the file no longer exists).

---

## 8. Per-module findings

Each stub is pre-filled with the one-line purpose (from the file's `//!`
header) and its LOC + rank. Fill in _Interface_, _Used by_, and _Cleanup_ as
each module is audited; then flip its tracker status.

### Rank 0 — core kernel

> **Moved.** The filled-in rank 0 findings now live next to the code they
> describe, in [`../src/core/core.md`](../src/core/core.md). All rank 0 modules
> are `CLEANED` (see the tracker in §7); the per-module _Does / Interface /
> Used by / Cleanup_ detail is maintained there. Rank 1+ findings continue
> below.

### Rank 1 — jobs / ecs / geom / audio

> **Moved.** The filled-in rank 1 findings now live next to the code they
> describe, one doc per subsystem directory:
>
> - [`../src/ecs/ecs.md`](../src/ecs/ecs.md) — `archetype.zig`
> - [`../src/jobs/jobs.md`](../src/jobs/jobs.md) — `fiber.zig`, `workers.zig`,
>   `counter.zig`, `deque.zig`, `jobs.zig`
> - [`../src/geom/geom.md`](../src/geom/geom.md) — `comptime.zig`, `ao.zig`,
>   `bot_proxy.zig`, `figure.zig`
> - [`../src/audio/audio.md`](../src/audio/audio.md) — `mixer.zig`,
>   `event_ring.zig`, `synth.zig`, `sounds.zig`
>
> All rank 1 modules are `CLEANED` (see the tracker in §7); the per-module
> _Does / Interface / Used by / Cleanup_ detail is maintained in those docs.
> Rank 2+ findings continue below.

### Rank 2 — maps / game / platform

> **Moved.** The filled-in rank 2 findings now live next to the code they
> describe, one doc per subsystem directory:
>
> - [`../src/maps/maps.md`](../src/maps/maps.md) — `box_map.zig`
> - [`../src/game/game.md`](../src/game/game.md) — `input_state.zig`,
>   `player.zig`
> - [`../src/platform/platform.md`](../src/platform/platform.md) — `socket.zig`,
>   `coreaudio.zig`, `cocoa.zig`, `metal.zig`, `input.zig`, `display_link.zig`,
>   `metal_api.zig`, `mouse.zig`, `objc.zig`, `app_delegate.zig`, `clock.zig`
>
> All rank 2 modules are `CLEANED` (see the tracker in §7); the per-module
> _Does / Interface / Used by / Cleanup_ detail is maintained in those docs.
> Rank 3+ findings continue below.

### Rank 3 — sim / gfx / telemetry

> **Moved.** The filled-in rank 3 findings now live next to the code they
> describe, one doc per subsystem directory:
>
> - [`../src/sim/sim.md`](../src/sim/sim.md) — `tick_test.zig`, `weapons.zig`,
>   `player_history.zig`, `tick.zig`, `health.zig`, `broadphase.zig`,
>   `peer_players.zig`, `input_history.zig`, `replay.zig`, `physics.zig`,
>   `decal_ring.zig`, `hit_spark_ring.zig`, `tracer_ring.zig`,
>   `components.zig`, and `systems/{lagcomp,snapshot_write,peer_input,respawn,damage,movement}.zig`
> - [`../src/gfx/gfx.md`](../src/gfx/gfx.md) — `hud.zig`, `pipelines.zig`,
>   `fx.zig`, `shaders.zig`, `gpu_counters.zig`, `frame.zig`, `peers.zig`,
>   `rg.zig`, `camera.zig`, `present_timer.zig`, `gpu_timer.zig`, `buffers.zig`
> - [`../src/telemetry/telemetry.md`](../src/telemetry/telemetry.md) —
>   `latency_stats.zig`, `pass_stats.zig`, `gpu_stats.zig`, `hitch_counter.zig`,
>   `frame_stats.zig`
>
> All rank 3 modules are `CLEANED` (see the tracker in §7); the per-module
> _Does / Interface / Used by / Cleanup_ detail is maintained in those docs.
> Rank 4+ findings continue below.

### Rank 4 — net / ai

> **Moved.** The filled-in rank 4 findings now live next to the code they
> describe, one doc per subsystem directory:
>
> - [`../src/net/net.md`](../src/net/net.md) — `net_test.zig`,
>   `snapshot_delta.zig`, `transport.zig`, `handshake.zig`, `packet.zig`,
>   `cli.zig`, `net.zig`, `reconcile.zig`, `quantise.zig`,
>   `snapshot_history.zig`, `input_ring.zig`, `baseline_ring.zig`,
>   `input_packet.zig`, `connection.zig`, `client.zig`, `server.zig`
> - [`../src/ai/ai.md`](../src/ai/ai.md) — `bot.zig`
>
> All rank 4 modules are now `CLEANED` (see the tracker in §7); the per-module
> _Does / Interface / Used by / Cleanup_ detail is maintained there. The 16
> `net/` modules had every flagged finding executed and validated
> (`zig build test` + `-Doptimize=ReleaseFast` green). A handful of rule-3
> assertion-floor notes on pure total leaves (`connectionEndpointEquals`,
> `lossRollDrop`) were intentionally **not** padded with filler asserts —
> those leaves have no real precondition and an added `_pad == 0`-style check
> was found to contradict an existing test, so they are left as documented
> exceptions rather than box-ticked. `ai/bot.zig` is `CLEANED*` — its in-file
> findings and the shim deletion shipped, but the rule-24 file split and the
> dependent rule-9 rename are deferred (see the §7 footnote). Rank 5 findings
> continue below.
>
> **Audit correction (rule 24).** The §6 oversized-files list flagged
> `snapshot_delta.zig` (1721), `transport.zig` (1457), and `handshake.zig`
> (1370) on _total_ LOC; the audit confirmed all three are **under** the
> ~1000-line _production_ threshold (~780 / ~735 / ~748) and are **not** split
> candidates. `ai/bot.zig` (~995 production) is the rank's one genuine split
> candidate — recommended along the `BotDriver`/`Bot` seam (see `src/ai/ai.md`).

### Rank 5 — engine / bench / root

> **Moved.** The filled-in rank 5 findings now live next to the code they
> describe, split by subsystem:
>
> - [`../src/engine/engine.md`](../src/engine/engine.md) — `engine.zig`,
>   `engine/frame_loop.zig`, `engine/diagnostics.zig`, and `main.zig` (the
>   engine proper + its entry point).
> - [`../src/bench/bench.md`](../src/bench/bench.md) — the four bench mains
>   (`stress_bench.zig`, `parallel_for_bench.zig`, `latency_bench.zig`,
>   `bot_soak.zig`) and the `src/bench/` helpers (`soak_peer.zig`, `util.zig`).
>
> All rank 5 modules are now `CLEANED` / `CLEANED*` (see the tracker in §7); the
> per-module _Does / Interface / Used by / Cleanup_ detail is maintained in
> those two docs. Every flagged small+safe finding was executed and validated
> (`zig build test` + `-Doptimize=ReleaseFast` green; `zig build bench` and
> `zig build latency` re-run for the off-test-graph harnesses).
>
> **Audit correction (rule 24).** The §6 oversized-files list was built from
> _total_ LOC and **omitted `stress_bench.zig`** — at ~1150 _production_ lines
> (tests start ~L1154) it is a genuine split candidate (extract the device-free
> grid/cliff helpers to a sibling leaf). `engine.zig` (1464, no tests) and
> `engine/frame_loop.zig` (~1051, no tests) are confirmed split candidates on
> _production_ count; both splits are deferred per §2.
>
> **Correctness fix (rule 17).** Running the audit's own `zig build bench`
> investigation command surfaced a Debug abort in `parallel_for_bench.zig`'s
> collision bench: it called the per-chunk `physics.integrate_motion` /
> `integrate_aabbs` with `limits.MAX_ENTITIES` (4096), but both assert
> `count <= ENTITIES_PER_CHUNK` (1024) — a precondition added during the rank-3
> sim/physics audit that the bench was never updated for. Fixed by driving the
> integrate calls one `ENTITIES_PER_CHUNK` slice at a time (4 chunks), matching
> the tick; total work unchanged, the whole-frame SAP call left as-is. `bench`
> now runs to completion in Debug and all 7 perf-gate rows PASS under
> ReleaseFast.
>
> **Shim retired.** `bench/bot_driver.zig` was deleted under the §6
> cross-cutting finding and no longer exists; its §7 row is marked `DELETED`.
> The follow-up rule-9 renames are now landed: both harnesses
> (`bot_soak.zig`, `bench/soak_peer.zig`) bind `ai/bot.zig` as `ai_bot`
> (matching `engine.zig`), and `parallel_for_bench.zig`'s `js` local is now
> `job_system`. Validated `zig build test` green + both exe-only harnesses
> compile-checked; detail in `bench.md`.
