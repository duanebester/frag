# Module Audit — frag

A working document for walking the `src/` tree module by module, recording
what each one **does**, its **current interface**, and **how it is used**, then
turning those findings into concrete **simplification / cleanup** actions.

This is the per-module successor to the (now-missing) `docs/ARCHITECTURE_CLEANUP.md`
backlog that `build.zig` and `PLAN.md §4` still reference. Where that doc tracked
numbered structural-debt *items*, this one is organised by *module* so we can
sweep the whole tree systematically and leave a paper trail behind each pass.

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
   - *Does* — one or two sentences, plain language.
   - *Interface* — the public surface: exported types, `pub fn`s, constants.
     Note the *shape* (rule 10: simpler return types; rule 5: function size).
   - *Used by* — who imports it and through which symbols. Use the commands in
     §4 to find call sites; don't guess.
   - *Cleanup* — a bulleted list of concrete, actionable findings, each tagged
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
#### `path/to/file.zig`  (<LOC> lines, rank <n>)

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

| Lens | Rule(s) | What to look for |
| ---- | ------- | ---------------- |
| **Oversized file** | 24 | >~1000 *production* lines → split into a sibling `*_test.zig` or extract helpers. |
| **Oversized function** | 5, 20 | >70 lines, or a hot loop that should be a primitive-arg leaf function. |
| **Leaky interface** | 9, 10 | Exports that no one imports; internals that should be `pub`-private; complex return types (`!?T` where `void`/`bool` would do). |
| **Naming drift** | 9 | Abbreviations, `_mod`-style names, adjective/participle names, mismatched-length pairs, unit suffixes missing. |
| **Dead / shim code** | 1, 10 | Re-export shims, unused params, vestigial phase scaffolding. |
| **Allocation after init** | 2, 4 | Any `append`/`create`/`alloc` reachable from a frame/tick path. |
| **Assertion gaps** | 3, 11 | <2 assertions/fn; missing paired write/read asserts; un-asserted negative space. |
| **Missing caps** | 4 | Loops/queues/buffers without a hard cap from `limits.zig`. |
| **Doc drift** | 16 | Header comments naming dead phases/docs; `PLAN.md §4` tree out of sync. |
| **Buffer bleed** | 21 | GPU/net/audio buffers whose padding isn't explicitly zeroed. |
| **Type width** | 15 | `usize` where an explicit `u32`/`u64` is needed for wire/determinism. |

---

## 6. Cross-cutting findings (whole-tree, do these first)

These were spotted while building the tracker and aren't tied to a single
module:

- [ ] **(rule 16, S) Doc drift — missing referenced docs.** `build.zig` (L262,
  L301, L596) and `PLAN.md §4` reference `docs/ARCHITECTURE_CLEANUP.md` and
  `docs/PERF.md`, but neither exists in `docs/`. Either restore them, repoint
  the references at this doc, or delete the references.
- [ ] **(rule 24, L) Oversized production files.** Files over ~1000 *production*
  lines that need a split check (test files already split are noted):
  `sim/weapons.zig` (2064), `net/snapshot_delta.zig` (1721), `ai/bot.zig`
  (1543), `gfx/hud.zig` (1471), `engine.zig` (1464), `net/transport.zig`
  (1457), `core/math.zig` (1420), `net/handshake.zig` (1370), `sim/player_history.zig`
  (1126), `engine/frame_loop.zig` (1053), `ecs/archetype.zig` (1009). Confirm
  the production-line count per rule 24 before splitting.
- [ ] **(rule 9, S) `jobs/mod.zig` naming.** The bare-noun convention (rule 9)
  prefers `jobs/jobs.zig` over a generic `mod.zig`. Verify against how it's
  imported before renaming.
- [ ] **(rule 1/10, S) `bench/bot_driver.zig` is a 32-line re-export shim** for
  `ai/bot.zig`'s `BotDriver`. Check whether the soak harness can import the
  canonical symbol directly and the shim can be deleted.
- [ ] **(rule 16, S) Refresh `PLAN.md §4` source tree** once this audit lands —
  it self-describes as a drifting snapshot.

---

## 7. Progress tracker

Ranks mirror the layer-DAG in `build.zig` (rank 0 = leaf kernel, rank 5 =
orchestration). LOC is total lines (production + tests). Status:
`TODO` → `AUDITED` (fields filled) → `CLEANED` (actions done/triaged).

### Rank 0 — `core/` + root caps

| Module | LOC | Status |
| ------ | --: | ------ |
| `limits.zig` | 401 | TODO |
| `core/math.zig` | 1420 | TODO |
| `core/bvh.zig` | 955 | TODO |
| `core/snapshot.zig` | 800 | TODO |
| `core/capsule.zig` | 750 | TODO |
| `core/pool.zig` | 495 | TODO |
| `core/arena.zig` | 273 | TODO |
| `core/log.zig` | 267 | TODO |
| `core/rng.zig` | 230 | TODO |
| `core/frustum.zig` | 175 | TODO |
| `core/transform.zig` | 101 | TODO |
| `core/mesh.zig` | 64 | TODO |

### Rank 1 — `jobs/`, `ecs/`, `geom/`, `audio/`

| Module | LOC | Status |
| ------ | --: | ------ |
| `ecs/archetype.zig` | 1009 | TODO |
| `geom/comptime.zig` | 988 | TODO |
| `jobs/fiber.zig` | 912 | TODO |
| `audio/mixer.zig` | 903 | TODO |
| `jobs/workers.zig` | 842 | TODO |
| `audio/event_ring.zig` | 468 | TODO |
| `jobs/counter.zig` | 453 | TODO |
| `jobs/deque.zig` | 417 | TODO |
| `geom/ao.zig` | 414 | TODO |
| `audio/synth.zig` | 410 | TODO |
| `geom/bot_proxy.zig` | 391 | TODO |
| `audio/sounds.zig` | 326 | TODO |
| `jobs/mod.zig` | 258 | TODO |
| `geom/figure.zig` | 149 | TODO |

### Rank 2 — `maps/`, `game/`, `platform/`

| Module | LOC | Status |
| ------ | --: | ------ |
| `platform/socket.zig` | 635 | TODO |
| `platform/coreaudio.zig` | 565 | TODO |
| `platform/cocoa.zig` | 554 | TODO |
| `game/input_state.zig` | 551 | TODO |
| `platform/metal.zig` | 542 | TODO |
| `game/player.zig` | 692 | TODO |
| `platform/input.zig` | 491 | TODO |
| `platform/display_link.zig` | 362 | TODO |
| `platform/metal_api.zig` | 323 | TODO |
| `platform/mouse.zig` | 299 | TODO |
| `platform/objc.zig` | 289 | TODO |
| `platform/app_delegate.zig` | 233 | TODO |
| `maps/box_map.zig` | 210 | TODO |
| `platform/clock.zig` | 108 | TODO |

### Rank 3 — `sim/`, `gfx/`, `telemetry/`

| Module | LOC | Status |
| ------ | --: | ------ |
| `sim/tick_test.zig` | 2653 | TODO |
| `sim/weapons.zig` | 2064 | TODO |
| `gfx/hud.zig` | 1471 | TODO |
| `sim/player_history.zig` | 1126 | TODO |
| `sim/tick.zig` | 949 | TODO |
| `telemetry/latency_stats.zig` | 914 | TODO |
| `gfx/pipelines.zig` | 801 | TODO |
| `gfx/fx.zig` | 782 | TODO |
| `gfx/shaders.zig` | 738 | TODO |
| `gfx/gpu_counters.zig` | 715 | TODO |
| `gfx/frame.zig` | 709 | TODO |
| `sim/health.zig` | 680 | TODO |
| `sim/broadphase.zig` | 614 | TODO |
| `sim/peer_players.zig` | 602 | TODO |
| `sim/input_history.zig` | 513 | TODO |
| `gfx/peers.zig` | 515 | TODO |
| `sim/replay.zig` | 508 | TODO |
| `gfx/rg.zig` | 491 | TODO |
| `telemetry/pass_stats.zig` | 449 | TODO |
| `gfx/camera.zig` | 443 | TODO |
| `sim/physics.zig` | 413 | TODO |
| `telemetry/gpu_stats.zig` | 345 | TODO |
| `sim/systems/lagcomp.zig` | 311 | TODO |
| `sim/decal_ring.zig` | 289 | TODO |
| `sim/systems/snapshot_write.zig` | 284 | TODO |
| `telemetry/hitch_counter.zig` | 282 | TODO |
| `sim/hit_spark_ring.zig` | 265 | TODO |
| `sim/tracer_ring.zig` | 264 | TODO |
| `telemetry/frame_stats.zig` | 243 | TODO |
| `gfx/present_timer.zig` | 241 | TODO |
| `gfx/gpu_timer.zig` | 214 | TODO |
| `sim/systems/peer_input.zig` | 212 | TODO |
| `sim/components.zig` | 190 | TODO |
| `gfx/buffers.zig` | 170 | TODO |
| `sim/systems/respawn.zig` | 111 | TODO |
| `sim/systems/damage.zig` | 68 | TODO |
| `sim/systems/movement.zig` | 67 | TODO |

### Rank 4 — `net/`, `ai/`

| Module | LOC | Status |
| ------ | --: | ------ |
| `net/net_test.zig` | 1745 | TODO |
| `net/snapshot_delta.zig` | 1721 | TODO |
| `ai/bot.zig` | 1543 | TODO |
| `net/transport.zig` | 1457 | TODO |
| `net/handshake.zig` | 1370 | TODO |
| `net/packet.zig` | 774 | TODO |
| `net/cli.zig` | 630 | TODO |
| `net/net.zig` | 610 | TODO |
| `net/reconcile.zig` | 605 | TODO |
| `net/quantise.zig` | 582 | TODO |
| `net/snapshot_history.zig` | 563 | TODO |
| `net/input_ring.zig` | 517 | TODO |
| `net/baseline_ring.zig` | 514 | TODO |
| `net/input_packet.zig` | 494 | TODO |
| `net/connection.zig` | 394 | TODO |
| `net/client.zig` | 366 | TODO |
| `net/server.zig` | 288 | TODO |

### Rank 5 — `engine/`, `bench/`, root orchestration

| Module | LOC | Status |
| ------ | --: | ------ |
| `engine.zig` | 1464 | TODO |
| `stress_bench.zig` | 1220 | TODO |
| `engine/frame_loop.zig` | 1053 | TODO |
| `bench/soak_peer.zig` | 747 | TODO |
| `bot_soak.zig` | 701 | TODO |
| `parallel_for_bench.zig` | 690 | TODO |
| `engine/diagnostics.zig` | 501 | TODO |
| `latency_bench.zig` | 400 | TODO |
| `main.zig` | 387 | TODO |
| `bench/util.zig` | 289 | TODO |
| `bench/bot_driver.zig` | 32 | TODO |

---

## 8. Per-module findings

Each stub is pre-filled with the one-line purpose (from the file's `//!`
header) and its LOC + rank. Fill in *Interface*, *Used by*, and *Cleanup* as
each module is audited; then flip its tracker status.

### Rank 0 — core kernel

#### `limits.zig`  (401 lines, rank 0)
- **Does:** All hard caps in one file (CLAUDE rule 4); imported almost everywhere.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `core/math.zig`  (1420 lines, rank 0)
- **Does:** Vec3/4, Mat4, Quat, Ray, AABB; right-handed world conventions.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO (rule 24: confirm production LOC vs split)_
- **Status:** TODO

#### `core/bvh.zig`  (955 lines, rank 0)
- **Does:** Static SAH BVH for level geometry, built once at init into a fixed pool.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `core/snapshot.zig`  (800 lines, rank 0)
- **Does:** Triple-buffered `WorldSnapshot` ring for the sim → render handshake (shared wire record).
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `core/capsule.zig`  (750 lines, rank 0)
- **Does:** Pure capsule-vs-mesh sweep over `core/bvh.zig` + `core/math.zig`.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `core/pool.zig`  (495 lines, rank 0)
- **Does:** `Pool(T,N)`, `BoundedQueue`, `BoundedStack`, `RingBuffer` fixed-capacity containers.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `core/arena.zig`  (273 lines, rank 0)
- **Does:** `gpa`, level/frame arenas, and the sentinel allocator (aborts on post-init alloc).
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `core/log.zig`  (267 lines, rank 0)
- **Does:** Per-thread lock-free log ring, optionally drained by an I/O thread.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `core/rng.zig`  (230 lines, rank 0)
- **Does:** xoshiro256** deterministic RNG (in-tree for bit-determinism).
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `core/frustum.zig`  (175 lines, rank 0)
- **Does:** Gribb–Hartmann frustum-plane extraction + AABB intersection tests.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `core/transform.zig`  (101 lines, rank 0)
- **Does:** Canonical `Transform`/`Velocity` PODs over `core/math.zig`.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `core/mesh.zig`  (64 lines, rank 0)
- **Does:** `Vertex` layout shared by comptime producer and init-time consumers.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

### Rank 1 — jobs / ecs / geom / audio

#### `ecs/archetype.zig`  (1009 lines, rank 1)
- **Does:** Archetype ECS with SoA chunked storage + queries.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO (rule 24: confirm production LOC vs split)_
- **Status:** TODO

#### `geom/comptime.zig`  (988 lines, rank 1)
- **Does:** Comptime geometry generators + map bake (vertex/index blobs in `.rodata`).
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `jobs/fiber.zig`  (912 lines, rank 1)
- **Does:** arm64 stackful fibers (asm trampoline) for the job system.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `audio/mixer.zig`  (903 lines, rank 1)
- **Does:** Real-time mixer; drains the SPSC event ring, mixes voices into a stereo buffer.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `jobs/workers.zig`  (842 lines, rank 1)
- **Does:** Pinned worker pool running the Chase–Lev work-steal loop; `kick`/`waitForCounter`.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `audio/event_ring.zig`  (468 lines, rank 1)
- **Does:** Lock-free SPSC event ring for the sim → audio handoff.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `jobs/counter.zig`  (453 lines, rank 1)
- **Does:** Atomic counter + lock-free waiter list (job-system sync primitive).
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `jobs/deque.zig`  (417 lines, rank 1)
- **Does:** Chase–Lev single-owner / multi-thief work-stealing deque.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `geom/ao.zig`  (414 lines, rank 1)
- **Does:** Per-vertex ambient-occlusion baker (hemisphere rays vs BVH at init).
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `audio/synth.zig`  (410 lines, rank 1)
- **Does:** Comptime PCM synth primitives producing `[N]i16` `.rodata` blobs.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `geom/bot_proxy.zig`  (391 lines, rank 1)
- **Does:** Two-cylinder humanoid render proxy mesh for peers/bots.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `audio/sounds.zig`  (326 lines, rank 1)
- **Does:** Comptime-baked sound table indexed by `SOUND_ID_*`.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `jobs/mod.zig`  (258 lines, rank 1)
- **Does:** The locked public job-system API surface.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO (rule 9: consider `jobs/jobs.zig` over `mod.zig`)_
- **Status:** TODO

#### `geom/figure.zig`  (149 lines, rank 1)
- **Does:** Canonical humanoid body/head dimensions — one geometric source of truth.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

### Rank 2 — maps / game / platform

#### `platform/socket.zig`  (635 lines, rank 2)
- **Does:** UDP / IPv4 BSD socket primitives.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `platform/coreaudio.zig`  (565 lines, rank 2)
- **Does:** CoreAudio AudioUnit (HAL output) bindings.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `platform/cocoa.zig`  (554 lines, rank 2)
- **Does:** NSApp / NSWindow / AppKit glue.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `game/input_state.zig`  (551 lines, rank 2)
- **Does:** Bridges the AppKit event stream to held-key state + accumulated mouse delta.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `platform/metal.zig`  (542 lines, rank 2)
- **Does:** MTLDevice + layer + clear-pass setup.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `game/player.zig`  (692 lines, rank 2)
- **Does:** Kinematic first-person capsule controller.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `platform/input.zig`  (491 lines, rank 2)
- **Does:** NSView subclass catching mouse + keyboard events and routing them.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `platform/display_link.zig`  (362 lines, rank 2)
- **Does:** CADisplayLink-driven frame pacing.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `platform/metal_api.zig`  (323 lines, rank 2)
- **Does:** Metal API type definitions.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `platform/mouse.zig`  (299 lines, rank 2)
- **Does:** Mouse capture + cursor hide.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `platform/objc.zig`  (289 lines, rank 2)
- **Does:** Hand-rolled Objective-C runtime glue (objc_msgSend, sel/cls helpers).
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `platform/app_delegate.zig`  (233 lines, rank 2)
- **Does:** Cmd+Q / close-button → clean-exit plumbing.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `maps/box_map.zig`  (210 lines, rank 2)
- **Does:** v1 64×64×8 m box-arena map, comptime-baked into `.rodata`.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `platform/clock.zig`  (108 lines, rank 2)
- **Does:** Monotonic clock from `mach_absolute_time`.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

### Rank 3 — sim / gfx / telemetry

#### `sim/tick_test.zig`  (2653 lines, rank 3)
- **Does:** Tests for the fixed-timestep sim tick driver (already split per rule 24).
- **Interface:** _TODO_
- **Used by:** _TODO (imported by `sim/tick.zig`)_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `sim/weapons.zig`  (2064 lines, rank 3)
- **Does:** Hitscan weapon logic.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO (rule 24: largest production file — split candidate)_
- **Status:** TODO

#### `gfx/hud.zig`  (1471 lines, rank 3)
- **Does:** HUD pass producer; renders the frame-time histogram via a 5×7 bitmap font.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO (rule 24: split candidate)_
- **Status:** TODO

#### `sim/player_history.zig`  (1126 lines, rank 3)
- **Does:** Per-tick player capsule history (lag-comp rewind buffer).
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO (rule 24: split candidate)_
- **Status:** TODO

#### `sim/tick.zig`  (949 lines, rank 3)
- **Does:** Fixed-timestep sim tick driver.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `telemetry/latency_stats.zig`  (914 lines, rank 3)
- **Does:** Click-to-photon latency instrument (PERF Tier 2).
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `gfx/pipelines.zig`  (801 lines, rank 3)
- **Does:** `OpaquePso` and the runtime PSO objects for the static-lit draw call.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `gfx/fx.zig`  (782 lines, rank 3)
- **Does:** FX pass producer + per-in-flight-frame buffer management.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `gfx/shaders.zig`  (738 lines, rank 3)
- **Does:** MSL shader source strings + matching Zig uniform ABI.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `gfx/gpu_counters.zig`  (715 lines, rank 3)
- **Does:** Per-pass GPU timing via `MTLCounterSampleBuffer` stage-boundary timestamps.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `gfx/frame.zig`  (709 lines, rank 3)
- **Does:** Per-frame render encoding (`acquireDrawable` + `encodeAndPresent`).
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `sim/health.zig`  (680 lines, rank 3)
- **Does:** Per-player HP table + respawn timing.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `sim/broadphase.zig`  (614 lines, rank 3)
- **Does:** Sweep-and-prune broadphase.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `sim/peer_players.zig`  (602 lines, rank 3)
- **Does:** Per-peer `Player` simulation state.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `gfx/peers.zig`  (515 lines, rank 3)
- **Does:** Peer-capsule render pass producer + GPU buffer ring.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `sim/input_history.zig`  (513 lines, rank 3)
- **Does:** Client-side input history ring (for prediction/reconciliation).
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `sim/replay.zig`  (508 lines, rank 3)
- **Does:** Replay determinism harness (Phase 4 gate).
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `gfx/rg.zig`  (491 lines, rank 3)
- **Does:** Tiny fixed-cap render graph (`Graph` of `PassDesc`s).
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `telemetry/pass_stats.zig`  (449 lines, rank 3)
- **Does:** Per-pass GPU timing windowed min/avg/max.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `gfx/camera.zig`  (443 lines, rank 3)
- **Does:** Camera state + view/projection math.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `sim/physics.zig`  (413 lines, rank 3)
- **Does:** Physics hot loops (integration).
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `telemetry/gpu_stats.zig`  (345 lines, rank 3)
- **Does:** Whole-frame GPU timing windowed min/avg/max.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `sim/systems/lagcomp.zig`  (311 lines, rank 3)
- **Does:** Sim system — lag-compensation capsule packing.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `sim/decal_ring.zig`  (289 lines, rank 3)
- **Does:** Decal ring buffer.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `sim/systems/snapshot_write.zig`  (284 lines, rank 3)
- **Does:** Sim system — snapshot writeback.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `telemetry/hitch_counter.zig`  (282 lines, rank 3)
- **Does:** Frame-time stability counter (PERF Tier 5 hitch gate).
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `sim/hit_spark_ring.zig`  (265 lines, rank 3)
- **Does:** Hit-spark ring buffer (opponent body-hit FX).
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `sim/tracer_ring.zig`  (264 lines, rank 3)
- **Does:** Tracer ring buffer.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `telemetry/frame_stats.zig`  (243 lines, rank 3)
- **Does:** Rolling per-frame timing (avg/min/max over a fixed window).
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `gfx/present_timer.zig`  (241 lines, rank 3)
- **Does:** Click-to-photon present timer (`addPresentedHandler:` → latency ring).
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `gfx/gpu_timer.zig`  (214 lines, rank 3)
- **Does:** Whole-frame GPU timer (`addCompletedHandler:` → gpu_stats ring).
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `sim/systems/peer_input.zig`  (212 lines, rank 3)
- **Does:** Sim system — peer-input apply.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `sim/components.zig`  (190 lines, rank 3)
- **Does:** v1 ECS components (re-exports `core/transform.zig` PODs).
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `gfx/buffers.zig`  (170 lines, rank 3)
- **Does:** `StaticMesh` GPU buffers (vertex / AO / index) in unified memory.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `sim/systems/respawn.zig`  (111 lines, rank 3)
- **Does:** Sim system — respawn loop.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `sim/systems/damage.zig`  (68 lines, rank 3)
- **Does:** Sim system — capsule-hit damage application.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `sim/systems/movement.zig`  (67 lines, rank 3)
- **Does:** Sim system — moving-collidable integration.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

### Rank 4 — net / ai

#### `net/net_test.zig`  (1745 lines, rank 4)
- **Does:** Tests for the `net` module (already split per rule 24).
- **Interface:** _TODO_
- **Used by:** _TODO (imported by `net/net.zig`)_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `net/snapshot_delta.zig`  (1721 lines, rank 4)
- **Does:** Snapshot delta encoder/decoder (wire format).
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO (rule 24: split candidate)_
- **Status:** TODO

#### `ai/bot.zig`  (1543 lines, rank 4)
- **Does:** `BotDriver` (deterministic input gen) + gameplay AI bots.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO (rule 24: split candidate; see shim `bench/bot_driver.zig`)_
- **Status:** TODO

#### `net/transport.zig`  (1457 lines, rank 4)
- **Does:** UDP transport: one socket + a fixed-cap connection table.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO (rule 24: split candidate)_
- **Status:** TODO

#### `net/handshake.zig`  (1370 lines, rank 4)
- **Does:** Handshake protocol + heartbeat scheduler.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO (rule 24: split candidate)_
- **Status:** TODO

#### `net/packet.zig`  (774 lines, rank 4)
- **Does:** Wire packet header + reliable-ack book-keeping.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `net/cli.zig`  (630 lines, rank 4)
- **Does:** CLI parsing for net modes (`--offline` / `--server` / `--client`).
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `net/net.zig`  (610 lines, rank 4)
- **Does:** Per-engine network orchestrator.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `net/reconcile.zig`  (605 lines, rank 4)
- **Does:** Client-side prediction reconciliation.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `net/quantise.zig`  (582 lines, rank 4)
- **Does:** Wire-format quantisation primitives.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `net/snapshot_history.zig`  (563 lines, rank 4)
- **Does:** Engine-level snapshot history ring keyed by tick.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `net/input_ring.zig`  (517 lines, rank 4)
- **Does:** Per-peer server-side input ring.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `net/baseline_ring.zig`  (514 lines, rank 4)
- **Does:** Per-connection sequence → tick mapping ring (delta baselines).
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `net/input_packet.zig`  (494 lines, rank 4)
- **Does:** Input packet wire format.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `net/connection.zig`  (394 lines, rank 4)
- **Does:** Per-peer connection record.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `net/client.zig`  (366 lines, rank 4)
- **Does:** Client-side network orchestration (split from `net.zig`).
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `net/server.zig`  (288 lines, rank 4)
- **Does:** Server-side network orchestration (split from `net.zig`).
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

### Rank 5 — engine / bench / root

#### `engine.zig`  (1464 lines, rank 5)
- **Does:** Top-level `Engine`; owns platform handles, jobs, ECS, snapshot ring, tick driver.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO (rule 24: split candidate; check what stayed after engine/ extraction)_
- **Status:** TODO

#### `stress_bench.zig`  (1220 lines, rank 5)
- **Does:** `zig build stress` — render stress-scene scaling sweep.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `engine/frame_loop.zig`  (1053 lines, rank 5)
- **Does:** Per-frame driver (`runOneFrame` + render-side phase helpers).
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO (rule 24: split candidate)_
- **Status:** TODO

#### `bench/soak_peer.zig`  (747 lines, rank 5)
- **Does:** `SoakPeer` miniaturised-engine bundle for the bot-soak harness.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `bot_soak.zig`  (701 lines, rank 5)
- **Does:** `zig build bot-soak` — ECS-driven 8-bot LAN deathmatch soak.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `parallel_for_bench.zig`  (690 lines, rank 5)
- **Does:** `zig build bench` — Phase 3/4 job-system budget gates.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `engine/diagnostics.zig`  (501 lines, rank 5)
- **Does:** Startup banners + once-per-second telemetry printers (extracted from `engine.zig`).
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `latency_bench.zig`  (400 lines, rank 5)
- **Does:** `zig build latency` — deterministic click-to-photon harness.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `main.zig`  (387 lines, rank 5)
- **Does:** Entry point; wires `std.process.Init` + the sentinel allocator into the engine.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `bench/util.zig`  (289 lines, rank 5)
- **Does:** Shared timing utilities (median/p99 reducer, `printRow`) for benches.
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO_
- **Status:** TODO

#### `bench/bot_driver.zig`  (32 lines, rank 5)
- **Does:** Re-export shim for `ai/bot.zig`'s `BotDriver` (old name preserved for the soak harness).
- **Interface:** _TODO_
- **Used by:** _TODO_
- **Cleanup:** _TODO (rule 1/10: candidate for deletion — import canonical symbol directly)_
- **Status:** TODO
