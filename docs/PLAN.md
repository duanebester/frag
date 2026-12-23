# frag — Stripped-down CS, Geometry-Only, macOS/Metal

A 3D first-person shooter engine in pure Zig, hand-rolled top to bottom, targeting
Apple Silicon only. The spec is "stripped-down Counter-Strike": flat-shaded
geometric primitives, comptime-baked maps, deterministic networking, ridiculous
performance.

This document is the source of truth for the design. It captures the locked
decisions, the engineering rules, the source layout, the phased roadmap, and the
research that informed it.

---

## 1. Locked decisions

| #   | Decision                                                     | Rationale                                                                                                                                                                                                                                                                                 |
| --- | ------------------------------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1   | **macOS-only, Apple Silicon-only**                           | One platform = ruthless focus. TBDR is the perfect fit for our workload.                                                                                                                                                                                                                  |
| 2   | **Metal directly, hand-rolled `objc_msgSend` glue**          | Zero dependencies. The pattern is proven by `gooey/src/platform/macos/`.                                                                                                                                                                                                                  |
| 3   | **Zero third-party libraries, zero `build.zig.zon` deps**    | Every byte under our control. CLAUDE.md rule 12.                                                                                                                                                                                                                                          |
| 4   | **Geometry only — no textures, no materials, no GLTF/OBJ**   | Solid color per surface. Fits in tile memory. Sub-millisecond GPU frames.                                                                                                                                                                                                                 |
| 5   | **Comptime-triangulated maps; BVH + AO baked at init**       | Brush enumeration + triangulation runs at comptime (vertex/index blobs in `.rodata`). The BVH and per-vertex AO are built once at init from those blobs into fixed pools. Comptime ray-counts blow Zig's eval-quota; init-time bake stays under 50 ms. Zero runtime _parsing_ either way. |
| 6   | **Comptime-generated audio**                                 | Square waves + noise envelopes embedded as `const [N]i16`. Pure Quake-1 spirit.                                                                                                                                                                                                           |
| 7   | **Render-only first-person weapon motion**                   | Recoil, sway and bob never move the aim. Reload comes later.                                                                                                                                                                                                                                                 |
| 8   | **Deathmatch sandbox first, bots before networking**         | Networking has nothing to test against without gameplay.                                                                                                                                                                                                                                  |
| 9   | **MSL shaders authored inline as Zig `const` strings**       | Compiled at init via `newLibraryWithSource:`. No runtime shader compiler.                                                                                                                                                                                                                 |
| 10  | **Static allocation only after init**                        | Asserted by sentinel allocator. CLAUDE.md rules 2, 4.                                                                                                                                                                                                                                     |
| 11  | **Sim is bit-deterministic given the same input stream**     | Required for client prediction + lag compensation in Phase 8. Constrains f32 ops, RNG, iteration order.                                                                                                                                                                                   |
| 12  | **Display P3 color space, linear shading, gamma at present** | Apple displays are wide-gamut. Picking the wrong colorspace silently changes every color in the game.                                                                                                                                                                                     |
| 13  | **Cocoa run-loop on thread 0; sim/render workers off-main**  | `NSApp.run` is main-thread-only. The job system pins workers to other P-cores. Phase 1 locks this in.                                                                                                                                                                                     |

### What we explicitly do **not** build

- Texture system, PNG/BC7/ASTC import/encode, virtual texturing
- Material/PBR systems, normal/AO/roughness textures
- GLTF/OBJ/FBX importers — geometry is generated in code
- Skeletal animation, IK, blend trees
- Visibility buffer, Nanite-style cluster rendering, mesh shaders, meshlets
- Two-phase HZB GPU culling — CPU frustum cull is faster at our scale
- Lumen / DDGI / probe volumes / virtual shadow maps
- Bindless argument buffers — classic descriptor binding is fine for ~50 PSOs
- MetalFX upscaling — native res at 240+ Hz is trivial at our triangle counts
- Hot-reload, scripting, editor — single binary, recompile to iterate
- Cross-platform anything — macOS only

### What we explicitly **do** build

- Hand-rolled job system (work-stealing deques, fibers, atomic-counter sync)
- Archetype ECS (SoA chunks)
- Triple-buffered sim/render snapshot
- Fixed 128 Hz simulation tick, render-side interpolation
- Tiny render graph (Frostbite-shape, ~10 passes)
- Direct Metal + Cocoa + IOHID + CoreAudio bindings via `objc_msgSend`
- Hand-rolled physics: AABB sweep, capsule-vs-mesh, static BVH
- Quake-style snapshot+delta networking with client prediction and lag compensation
- Comptime geometry generators (box, wedge, cylinder, cone, sphere, plane, prism)
- Per-vertex AO bake at comptime
- System font for the HUD, drawn into one gray texture at startup

---

## 2. Engineering rules

See [`../CLAUDE.md`](../CLAUDE.md) for the full set of 24 engineering rules
that govern every line of `frag` code. They are non-negotiable and were
invented by the AAA engine teams whose architectures we are copying
(Naughty Dog, id Software, Bungie, Frostbite, TigerBeetle).

**Companion docs**:

- [`./ZIG_0_16_NOTES.md`](./ZIG_0_16_NOTES.md) — what we adopt from Zig
  0.16 (`std.process.Init` "juicy main", new `@Type`-replacement
  builtins) and what we deliberately reject (`std.Io` for sim/render,
  `Io.Threaded`/`Io.Dispatch`, `Io.Mutex` in hot paths). Read this
  before writing any code that smells like concurrency, time, or I/O.
- [`../../gooey/docs/zig-0.16-changes.md`](../../gooey/docs/zig-0.16-changes.md)
  — exhaustive 0.15 → 0.16 changelog from the sibling project. The
  `frag` cheat-sheet links into it for the long-form rationale.
- [`../../gooey/src/platform/macos/`](../../gooey/src/platform/macos/) —
  source of truth for AppKit + Metal + `objc_msgSend` patterns we
  reuse in spirit. We never import from here, but every Phase 1 file
  has a sibling there with proven runtime behaviour. See §7 of
  `ZIG_0_16_NOTES.md` for the file-by-file mapping.

Quick index of the rules, in case you need to cite one in a code review or
commit message:

| #   | Rule                                  |
| --- | ------------------------------------- | --- | --- | ----------------- |
| 1   | Zero Technical Debt Policy            |
| 2   | Static Memory Allocation              | d   | 3   | Assertion Density |
| 4   | Put a Limit on Everything             |
| 5   | 70-Line Function Limit                |
| 6   | Explicit Control Flow                 |
| 7   | Back-of-Envelope Performance Sketches |
| 8   | Batching as Religion                  |
| 9   | Naming Discipline                     |
| 10  | Shrink Scope Aggressively             |
| 11  | Handle the Negative Space             |
| 12  | Zero Dependencies                     |
| 13  | In-Place Initialization               |
| 14  | Stack Budget on macOS                 |
| 15  | Explicitly-Sized Types                |
| 16  | Always Say Why                        |
| 17  | All Errors Must Be Handled            |
| 18  | Off-By-One Discipline                 |
| 19  | Explicit Options at Call Sites        |
| 20  | Hot Loop Extraction                   |
| 21  | Buffer Bleeds                         |
| 22  | Resource Allocation Grouping          |
| 23  | Compiler Warnings                     |
| 24  | Test File Organization                |

---

## 3. Architecture diagram

```
┌──────────────────────────────────────────────────────────────────┐
│ Bake-time (zig build)                                            │
│  - maps/*.zig: comptime brushes → triangulated mesh blobs        │
│    (vertices + indices) embedded as const data in the binary     │
│  - audio/sounds.zig: comptime PCM gen → const [N]i16 in .rodata  │
│  - shaders: hand-written MSL strings; compiled at init via       │
│    newLibraryWithSource: (or precompiled .metallib in v2)        │
└──────────────────────────────────────────────────────────────────┘
                            │
                            ▼ One self-contained .app bundle
┌──────────────────────────────────────────────────────────────────┐
│ Init (one-shot, ~tens of ms): build BVH + per-vertex AO over     │
│ the comptime triangle blob into fixed pools. From here on:       │
│ zero malloc.                                                     │
│                                                                  │
│  thread 0 (main): Cocoa NSApp.run, NSEvent pump only             │
│  thread 1..N (P-cores, USER_INTERACTIVE QoS): worker fibers      │
│  audio thread (CoreAudio HAL, real-time): mixer callback only    │
│                                                                  │
│  ┌──────────────────┐ own clock, fixed 128 Hz tick               │
│  │   Sim job graph  │◄── input sampled JIT before sim            │
│  │  (worker fibers) │──► writes Snapshot[i]   ┐                  │
│  └──────────────────┘──► pushes audio events  │ triple-buffer    │
│           │              into SPSC ring       │                  │
│           ▼                                   │                  │
│  ┌──────────────────┐ reads latest committed  │                  │
│  │   Render graph   │ pair (Snapshot[i-1],    │                  │
│  │  (worker fibers) │       Snapshot[i]) and  ┘                  │
│  │                  │ interpolates by alpha; emits MTLCmdBuffer  │
│  └──────────────────┘                                            │
│           │                                                      │
│           ▼                                                      │
│  ┌──────────────────┐ GPU consumes the previously submitted      │
│  │   Apple GPU      │ command buffer; presents at vsync          │
│  └──────────────────┘                                            │
└──────────────────────────────────────────────────────────────────┘
```

**Sim and render rates intentionally differ.** Sim runs at 128 Hz (7.8125 ms);
render runs at the display rate (120 Hz on ProMotion = 8.333 ms). Render is
slightly slower than sim, so on most frames render consumes one new snapshot
and most of the time the sim has already produced the next. Render _always_
interpolates between the two most recent committed snapshots — never
extrapolates — and is permitted to skip an older snapshot if sim has produced
two or more since the last render. Sim is driven by its own clock on a
dedicated worker, **not** kicked from the render loop.

---

## 4. Source tree

> This tree is a snapshot and drifts as the engine grows. `tree src/` is the
> source of truth; re-generate this section when it diverges. Per-file blurbs
> are lifted from each file's header comment.

```
frag/
├── docs/
│   ├── PLAN.md                      this document
│   ├── PROGRESS.md                  pass-by-pass build log
│   ├── MODULE_AUDIT.md              per-module cleanup audit tracker
│   └── ZIG_0_16_NOTES.md            language-version migration notes
├── build.zig                        run / test / bench / bot-soak steps
├── build.zig.zon                    no .dependencies block
└── src/
    ├── main.zig                     entry point
    ├── engine.zig                   top-level Engine, owns all state
    ├── limits.zig                   all hard caps in one file (CLAUDE rule 4)
    ├── bot_soak.zig                 `bot-soak` main — 8-bot LAN deathmatch soak
    ├── parallel_for_bench.zig       `bench` main — Phase 3/4 budget gates
    ├── latency_bench.zig            `latency` main — deterministic click-to-photon harness
    ├── stress_bench.zig             `stress` main — render stress-scene sweep
    │
    ├── engine/                      (Engine internals — Cleanup item 4)
    │   ├── diagnostics.zig          startup banners + diagnostics
    │   └── frame_loop.zig           per-frame driver (runOneFrame)
    │
    ├── platform/                    (Apple-only system glue)
    │   ├── objc.zig                 objc_msgSend glue, sel/cls helpers
    │   ├── cocoa.zig                NSApp, NSWindow, AppKit glue
    │   ├── app_delegate.zig         Cmd+Q / close-button clean-exit
    │   ├── metal_api.zig            Metal type definitions
    │   ├── metal.zig                MTLDevice, layer, clear pass
    │   ├── input.zig                NSView mouse + keyboard routing
    │   ├── mouse.zig                mouse capture + cursor hide
    │   ├── coreaudio.zig            CoreAudio AudioUnit (HAL) bindings
    │   ├── socket.zig               UDP / IPv4 BSD socket primitives
    │   ├── display_link.zig         CADisplayLink frame pacing (PERF lever 2)
    │   └── clock.zig                mach_absolute_time monotonic clock
    │
    ├── core/                        (leaf kernel — no upward deps)
    │   ├── pool.zig                 Pool(T,N), bounded queue/stack
    │   ├── arena.zig                gpa, level/frame arenas, sentinel
    │   ├── math.zig                 Vec3/4, Mat4, Quat, Ray, AABB
    │   ├── mesh.zig                 static-mesh vertex layout
    │   ├── frustum.zig              Plane, Frustum, frustum-AABB test
    │   ├── bvh.zig                  static SAH BVH for level geometry
    │   ├── rng.zig                  xoshiro256** (deterministic)
    │   └── log.zig                  per-thread lock-free log ring
    │
    ├── jobs/
    │   ├── mod.zig                  public job-system surface
    │   ├── workers.zig              pinned worker pool
    │   ├── deque.zig                Chase–Lev work-stealing deque
    │   ├── fiber.zig                arm64 stackful fibers (asm)
    │   └── counter.zig              atomic counter + waiter list
    │
    ├── ecs/
    │   └── archetype.zig            SoA chunk storage, queries
    │
    ├── sim/                         (fixed 128 Hz simulation — 15 files + systems/ + tests)
    │   ├── tick.zig                 fixed-timestep tick orchestrator
    │   ├── tick_test.zig            tick.zig's test suite (split per CLAUDE rule 24)
    │   ├── systems/                 per-tick systems called by tick.zig
    │   │   ├── movement.zig         moving-collidable integration
    │   │   ├── peer_input.zig       per-peer input apply + fire
    │   │   ├── lagcomp.zig          lag-comp capsule packing
    │   │   ├── damage.zig           capsule-hit damage application
    │   │   ├── respawn.zig          top-of-tick respawn loop
    │   │   └── snapshot_write.zig   snapshot writeback (players/decals/tracers)
    │   ├── snapshot.zig             triple-buffered render snapshot
    │   ├── components.zig           v1 ECS components
    │   ├── physics.zig              physics hot loops
    │   ├── broadphase.zig           sweep-and-prune broadphase
    │   ├── capsule.zig              capsule-vs-mesh sweep
    │   ├── weapons.zig              hitscan weapon
    │   ├── health.zig               per-player HP + respawn timing
    │   ├── decal_ring.zig           decal ring buffer (512)
    │   ├── tracer_ring.zig          tracer ring buffer
    │   ├── hit_spark_ring.zig       opponent body-hit spark FX ring
    │   ├── peer_players.zig         per-peer Player sim state
    │   ├── player_history.zig       per-tick capsule history (lag-comp)
    │   ├── input_history.zig        client-side input history ring
    │   └── replay.zig               replay determinism harness
    │
    ├── geom/
    │   ├── comptime.zig             comptime geometry generators + map bake
    │   ├── ao.zig                   per-vertex AO baker (raycasts vs BVH)
    │   ├── plates.zig               tapered-box baker for the two models below
    │   ├── bot_proxy.zig            plate-figure body, inside the hit cylinders
    │   └── rifle.zig                first-person rifle, hands and muzzle flash
    │
    ├── audio/
    │   ├── synth.zig                comptime PCM synth primitives
    │   ├── sounds.zig               comptime-baked sound table
    │   ├── mixer.zig                positional real-time mixer
    │   └── event_ring.zig           lock-free SPSC sim → audio ring
    │
    ├── gfx/                         (Metal render path — 13 files)
    │   ├── rg.zig                   tiny render graph (~10 passes)
    │   ├── pipelines.zig            pipeline state objects
    │   ├── shaders.zig              MSL strings + Zig uniform ABI
    │   ├── buffers.zig              static-mesh GPU buffers
    │   ├── camera.zig               camera state + view/proj math
    │   ├── frame.zig                per-frame render encoding
    │   ├── fx.zig                   FX pass producer + buffers
    │   ├── hud.zig                  HUD pass producer
    │   ├── peers.zig                peer-capsule pass + GPU buffer ring
    │   ├── viewmodel.zig            first-person rifle: recoil, sway, bob
    │   ├── gpu_timer.zig            whole-frame GPU timer (addCompletedHandler)
    │   ├── gpu_counters.zig         per-pass GPU counter sample buffer
    │   └── present_timer.zig        click-to-photon present timer (addPresentedHandler)
    │
    ├── net/                         (Phase 8 networking — 16 files)
    │   ├── net.zig                  per-engine network orchestrator
    │   ├── server.zig               server-side orchestration (split from net.zig)
    │   ├── client.zig               client-side orchestration (split from net.zig)
    │   ├── cli.zig                  net CLI parsing
    │   ├── transport.zig            UDP transport: socket + connection table
    │   ├── connection.zig           per-peer connection record
    │   ├── packet.zig               wire header + reliable-ack book-keeping
    │   ├── handshake.zig            handshake protocol + heartbeat
    │   ├── quantise.zig             wire-format quantisation primitives
    │   ├── snapshot_delta.zig       snapshot delta encoder/decoder
    │   ├── snapshot_history.zig     engine-level snapshot history ring
    │   ├── baseline_ring.zig        per-connection seq → tick ring
    │   ├── input_packet.zig         input packet wire format
    │   ├── input_ring.zig           per-peer server-side input ring
    │   ├── reconcile.zig            client-side prediction reconciliation
    │   └── net_test.zig             the net suite (split per CLAUDE rule 24)
    │
    ├── ai/
    │   └── bot.zig                  patrol + see-player + shoot
    │
    ├── game/
    │   ├── player.zig               player capsule controller
    │   └── input_state.zig          held-state input snapshot
    │
    ├── telemetry/                   (perf instruments — perf tiers)
    │   ├── frame_stats.zig          rolling per-frame timing (avg/min/max)
    │   ├── gpu_stats.zig            whole-frame GPU timing window
    │   ├── pass_stats.zig           per-pass GPU timing window
    │   ├── hitch_counter.zig        perf tier 5 frame-time hitch gate
    │   └── latency_stats.zig        perf tier 2 click-to-photon instrument
    │
    ├── bench/
    │   ├── util.zig                 shared bench/soak timing utilities
    │   ├── bot_driver.zig           BotDriver re-export shim
    │   └── soak_peer.zig            per-peer state bundle + soak helpers
    │
    └── maps/
        └── box_map.zig              comptime-baked box-arena map
```

---

## 5. Hard caps (`limits.zig`)

All sized at boot. Fail fast on overflow.

```zig
// jobs
// Deliberate cap, not a hardware limit. M1/M2 Pro = 6–8 P-cores; M3 Max = 12;
// M4 Max = 16. We cap at 8 because beyond that we run out of independent
// work per frame and lose to scheduling overhead. Bump only after profiling.
pub const MAX_WORKERS: u32          = 8;
// One fiber per concurrently-suspended job. Most jobs run to completion on
// a worker without suspending; fibers only exist for `wait_for_zero`-style
// dependencies. 256 ≫ MAX_WORKERS is plenty.
pub const MAX_FIBERS: u32           = 256;
pub const MAX_JOBS_PER_FRAME: u32   = 4096;

// ECS
pub const MAX_ENTITIES: u32         = 4096;
pub const MAX_ARCHETYPES: u32       = 64;
pub const ENTITIES_PER_CHUNK: u32   = 1024;

// gameplay
pub const MAX_PLAYERS: u32          = 32;       // CS-class
pub const MAX_PROJECTILES: u32      = 1024;
pub const MAX_DECALS: u32           = 512;
pub const MAX_TRACERS: u32          = 128;
pub const MAX_MUZZLE_FLASHES: u32   = 64;

// rendering
pub const MAX_PASSES_PER_FRAME: u32 = 32;
pub const MAX_RG_RESOURCES: u32     = 64;
pub const MAX_DRAW_CALLS: u32       = 256;
pub const MAX_INSTANCES_PER_DRAW: u32 = 4096;
pub const MAX_VERTICES_TOTAL: u32   = 1 << 18;  // 256k vertices resident
pub const MAX_INDICES_TOTAL: u32    = 1 << 19;  // 512k indices
// 2 × (triangle count) is a safe upper bound for a binary BVH; with 512k
// indices that's at most ~170k tris, so ~340k nodes. Round up to 1 << 19.
pub const MAX_BVH_NODES: u32        = 1 << 19;

// simulation
pub const SIM_HZ: u32               = 128;
pub const MAX_SUBSTEPS_PER_FRAME: u32 = 4;

// network (deferred to phase 8)
pub const NETWORK_MTU: u32          = 1500;
pub const MAX_NET_PLAYERS: u32      = 32;
pub const SNAPSHOT_HISTORY_TICKS: u32 = 128;    // 1 second @ 128 Hz

// audio
pub const AUDIO_SAMPLE_RATE: u32    = 48000;
pub const AUDIO_BUFFER_FRAMES: u32  = 256;      // 5.3 ms @ 48 kHz
pub const MAX_SOUND_VOICES: u32     = 64;
// Per-snapshot SPSC ring drained by the CoreAudio callback. One tick
// can’t reasonably emit more than a few dozen events even in worst case.
pub const MAX_AUDIO_EVENTS_PER_TICK: u32 = 256;
```

---

## 6. Performance budget

Targets for v1 on M1/M2/M3 Pro/Max:

| Metric                                       | Target        |
| -------------------------------------------- | ------------- |
| Frame at ProMotion 120 Hz                    | 8.33 ms total |
| GPU per frame                                | < 2 ms        |
| CPU sim (16 players + projectiles + AI bots) | < 2 ms        |
| CPU render submission                        | < 0.5 ms      |
| Click-to-photon (with raw HID)               | < 30 ms       |
| Click-to-photon (NSEvent fallback, v1)       | < 50 ms       |
| Triangles drawn                              | 30k–80k       |
| Draw calls                                   | 50–150        |
| Allocations after init                       | 0 (asserted)  |
| `.app` size                                  | < 5 MB        |
| Cold start to first frame                    | < 200 ms      |

---

## 7. Phased roadmap

Each phase ends with a runnable demo. No phase skips its "done when" gate.

### Phase 1 — Platform foundation

- `platform/objc.zig`: `objc_msgSend` typed wrappers, sel/cls caching.
- `platform/cocoa.zig`: `NSApplication`, `NSWindow`, `NSEvent` loop. `NSApp.run`
  must run on thread 0; this constrains `engine.zig` so that `main` becomes the
  Cocoa pump and all sim/render work runs on workers spawned during init.
- `platform/metal_api.zig` + `platform/metal.zig`: `MTLDevice`, `MTLCommandQueue`,
  `CAMetalLayer` configured with `colorspace = displayP3` and
  `pixelFormat = bgra10_xr_srgb` (or `bgra8Unorm_srgb` if 10-bit unavailable);
  basic render encoder that clears the drawable.
- `platform/input.zig`: NSEvent keys + relative mouse for v1. Raw HID is a
  Phase 7+ optimization; see §10.
- `platform/clock.zig`: `mach_absolute_time` wrapper.
- `engine.zig` + `main.zig`: open a 120 Hz window, clear hot pink, log mouse
  deltas to stderr, exit cleanly on Cmd+Q.
- **Done when**: pink window opens at ProMotion 120 Hz; mouse + key events flow;
  zero allocations after init verified by sentinel allocator; the Cocoa pump
  runs on thread 0 and never blocks waiting on workers.

### Phase 2 — Core data structures + math

- `core/pool.zig`: `Pool(T, N)`, `BoundedQueue`, `BoundedStack`, `RingBuffer`.
- `core/arena.zig`: `gpa`, `level_arena`, `frame_arena[2]` triple, sentinel
  allocator that aborts on use-after-init.
- `core/math.zig`: `Vec3`, `Vec4`, `Mat4`, `Quat`, `Ray`, `Plane`, `AABB`,
  using `@Vector(4, f32)`. Heavy assertion density.
- `core/frustum.zig`: `Frustum` extracted from view-projection; AABB-vs-frustum.
- `core/rng.zig`: xoshiro256\*\*.
- `core/log.zig`: per-thread lock-free ring, drained by an I/O thread.
- **Done when**: math has a passing test suite covering the core ops; benches
  for `Mat4.mul`, `frustum.containsAabb` show expected SIMD perf.

### Phase 3 — Job system + fibers

This is the phase where "smooth" is won or lost. Every AAA engine that holds
120 Hz under load (TLOU2, Halo Infinite, id Tech 7, Frostbite) converges on
the same shape: stackful fibers + per-worker Chase–Lev deques + atomic
counter sync. We adopt that shape, and we tune it for Apple Silicon — which
the Naughty Dog GDC 2015 talk (PLAN reference 1) does not cover, because
Sony's hardware was very different.

#### Files

- `jobs/workers.zig`: spawn `min(detected_p_cores, MAX_WORKERS)` workers.
  Detect P-cores via `sysctlbyname("hw.perflevel0.physicalcpu", ...)` —
  E-cores run at ~1/3 the IPC of P-cores on M-series, so a worker that
  lands on one becomes a tail-latency source under work-stealing.
  Pin via `pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE)`,
  not `USER_INITIATED` — `USER_INITIATED` lets the scheduler migrate
  workers to E-cores under thermal pressure (i.e. exactly when a busy
  combat scene needs the throughput most).
- `jobs/deque.zig`: Chase–Lev work-stealing deque per worker. Owner
  push/pop from the bottom (LIFO, cache-hot). Thieves steal from the top
  (FIFO, oldest work). Memory ordering follows Lê et al. 2013
  ([fzn.fr/readings/ppopp13.pdf][lele]) — release on push, acquire on
  pop, acquire on steal. **No `seq_cst` on the hot path:** a `seq_cst`
  store on arm64 emits a `DMB ISH` barrier (50–100 cycles, drains the
  store buffer); the algorithm only requires acq/rel.
- `jobs/fiber.zig`: stackful fibers. `Context` and `Switch` are
  re-exported from `std.Io.fiber` (Zig 0.16.0 ships the canonical
  arm64 context-switch as ~60 lines of stdlib-tested inline asm; we
  do not re-derive). `contextSwitch` is defined locally as a
  file-level `asm()` symbol declared `extern "c" fn` because three
  Zig 0.16.0 codegen issues compound to break every simpler binding
  under at least one `Release*` mode — see the doc-comment in
  `jobs/fiber.zig` for the full bisection. Trampoline is 3
  instructions of inline asm (mirroring `std.Io.Dispatch.
mainLoopEntry`) plus a normal `callconv(.c) noreturn` body that
  runs the job, decrements its counter, and switches back. Two
  pools:
  - 224 fibers × 64 KiB = 14 MiB — sim systems, render-graph passes,
    anything that respects rule 6 (no recursion).
  - 32 fibers × 512 KiB = 16 MiB — reserved for stack-heavy edges
    (BVH build, asset bake, debug tooling).
    Total 30 MiB, allocated once at init, never grown. `MAX_FIBERS
= 256` (§5) covers both pools; the split is internal to
    `jobs/fiber.zig`. Stacks are 16 KiB-aligned (page-sized on
    aarch64-macOS) so a follow-up slice can `mprotect` a guard page
    at the bottom without disturbing the layout.
- `jobs/counter.zig`: atomic counter with `wait_for_counter(c, target)`.
  Decrement is `fetchSub(1, .release)`; the wait check is
  `load(.acquire)`. **`wait_for_counter` yields the fiber, never blocks
  the worker** — the worker thread is a `while (true) { run_or_steal(); }`
  loop that never sleeps inside a frame. Only between frames does it park
  (futex on the display-link semaphore). Waiter list is a lock-free
  Treiber stack: one CAS to push a waiter, one CAS pop by the last
  decrementer. 30 lines of code, beats every alternative under contention.

#### Apple-Silicon-specific tunings (do not skip)

1. **128-byte cache lines.** M-series cache lines are 128 B, not 64 B.
   Every counter, every deque top/bottom, every per-worker stat field gets
   `align(128)` and is padded to a full line. False sharing on Apple Silicon
   is _worse_ than on x86 because the line is bigger and the coherence
   protocol is more aggressive. This alone is ~2× on contended counters.
2. **Acquire/release everywhere, never `seq_cst`.** See `jobs/deque.zig`
   note above. Same principle applies to counter ops.
3. **No job priorities, no fiber affinity hints, no "main thread" jobs.**
   Every worker is symmetric. The display-link callback enqueues a single
   "begin frame" job; that's the only privileged kick. Priority schemes
   and affinity tables are tempting, add 200 lines, and never pay back at
   our scope. Add only if Phase 6 profiling proves L2 miss rate justifies.
4. **No job-graph DSL.** A graph is `kick(systems_a); wait(&a_done, 0);
kick(systems_b);`. Explicit kick+wait is what AAA engines actually ship.
5. **No async/await wrappers.** `kick` / `waitForCounter` is the API.
   Anything fancier hides allocation or control flow (rule 6).

#### API surface (locked)

```zig
pub const Counter = extern struct {
    value: std.atomic.Value(u32) align(128),
    waiters_head: std.atomic.Value(?*Fiber) align(128),
    // total 256 bytes, two cache lines, no false sharing
};

pub const Job = extern struct {
    func: *const fn (payload: *anyopaque) void,
    payload: *anyopaque,
    counter: ?*Counter, // decremented when func returns
};

/// Push N jobs onto the calling worker's deque. Lock-free.
pub fn kick(jobs: []const Job) void;

/// Yield this fiber until counter.value == target. The fiber's stack
/// is parked; the worker keeps draining other work.
pub fn waitForCounter(counter: *Counter, target: u32) void;
```

Jobs that have no obvious worker owner (e.g. an audio event from sim) go
through a `BoundedQueue` from Phase 2 — already shipped, already correct.
We do **not** add a lock-free MPMC queue alongside the deques.

#### Determinism — free for the eventual predictive server

A deterministic job graph naturally supports rollback netcode. The job
system itself only has to guarantee "same inputs → same observable
behaviour," which holds as long as:

1. Sim jobs read `tick_index`, never wall clock.
2. Sim jobs never read `mach_absolute_time` — `core/clock.zig` is
   render-only.
3. RNG goes through `core/rng.zig` with per-system explicit seeds.
4. Work-stealing reorders execution but not _output_ — the
   data-parallel property of an ECS query.

All four are already locked in by Phase 2 + the ECS plan in Phase 4. Phase
3 has to _not break_ them; it does not need to design _for_ multiplayer.

#### Performance budget (gates Phase 3 "done")

| Operation                         | Median                 | Worst case |
| --------------------------------- | ---------------------- | ---------- |
| `kick` 1 job                      | < 50 ns                | < 200 ns   |
| `kick` 64 jobs                    | < 1 µs                 | < 4 µs     |
| Fiber context switch              | < 15 ns                | < 30 ns    |
| `waitForCounter` (already zero)   | < 30 ns                | < 100 ns   |
| Frame's total job-system overhead | < 50 µs out of 8.33 ms | < 200 µs   |

50 µs is 0.6% of the frame. Below that, real-workload cache misses
dominate the scheduler — which is the correct place for the bottleneck
to live.

- **Done when**: a `parallel_for` benchmark over 1M-element arrays scales
  linearly with worker count; the budget table above is met on an M-series
  P-core; no allocations after init (sentinel allocator stays armed across
  the full benchmark run).

[lele]: https://fzn.fr/readings/ppopp13.pdf

### Phase 4 — ECS + simulation

- `ecs/archetype.zig`: SoA chunks, packed component bitmasks,
  `Entity = packed(generation, index)`. Query iteration via primitive-pointer
  function args (rule 20). Iteration order is deterministic (chunk index, then
  entity index within chunk) — no hash-map traversal in sim, so identical
  inputs produce bitwise-identical outputs (decision 11).
- `sim/snapshot.zig`: triple-buffered `WorldSnapshot` of render-relevant state
  (player transforms, projectile transforms, decal placements, FX events).
  A small per-snapshot SPSC `audio_events` ring carries gunshot/step/hit
  records; the audio thread drains it on its real-time callback.
- `sim/tick.zig`: fixed 128 Hz loop driven by sim's own clock on a dedicated
  worker; input sampled JIT before sim; render interpolates between the two
  most recent committed snapshots by `alpha` and never extrapolates. If sim
  has produced two or more snapshots since the last render (sim faster than
  render), the older one is skipped.
- **Done when**: 4096 entities integrate motion + AABB-vs-AABB collision
  query in < 1 ms across all P-cores; a recorded input stream replayed twice
  produces byte-identical snapshot blobs.

### Phase 5 — Geometry generators + comptime maps

- `geom/comptime.zig`: `box(min, max)`, `wedge`, `cylinder(N segments)`,
  `cone`, `sphere(N rings, M segs)`, `plane`, `prism(planes)`. Each emits
  positions + normals. Triangulation outputs an indexed mesh; indices are
  reordered for post-T&L cache locality (Tom Forsyth, ref 10) at comptime
  since the cost is paid once per build.
- `geom/comptime.bake(...)`: runs at comptime; returns
  `struct { vertices: []const Vertex, indices: []const u32, brush_planes: []const Plane, spawns: []const Vec3, sun_dir: Vec3 }`.
  **No** BVH or AO data emitted at comptime — those would blow Zig's
  `@setEvalBranchQuota` ceiling. They are computed once during init.
- `core/bvh.zig`: top-down SAH BVH built at **init** from the comptime
  triangle blob into a fixed-capacity `[MAX_BVH_NODES]Node` pool. Build time
  budget: < 20 ms for the v1 box map.
- `geom/ao.zig`: per-vertex AO baked at **init** via short raycasts (16
  cosine-weighted rays per vertex) against the just-built BVH; results
  written into the per-vertex AO slot in a fixed `[MAX_VERTICES_TOTAL]f32`
  pool. Budget: < 30 ms for the v1 box map.
- `maps/box_map.zig`: a single 64×64×8 m box arena with 2 spawn points.
  v1 ships exactly one map; the comptime triangle blob must fit comfortably
  under `MAX_VERTICES_TOTAL` / `MAX_INDICES_TOTAL`.
- **Done when**: `zig build` produces a binary containing the baked vertex
  and index blobs in `.rodata`; init builds BVH + AO in < 50 ms total;
  runtime cost to "load" the geometry itself is zero.

### Phase 6 — Render pipeline + tiny render graph

- `gfx/shaders.zig`: MSL strings for opaque, transparent, shadow, HUD. All
  shading is in linear space; the gamma curve for Display P3 is applied at
  present (decision 12), either implicitly via `bgra10_xr_srgb` or in the
  final present pass.
- `gfx/pipelines.zig`: 4 PSOs total (opaque, decal, FX, HUD). Every PSO
  descriptor spells out blend mode, depth/stencil state, sample count, and
  raster sample count explicitly (rule 19) — no defaults.
- `gfx/rg.zig`: setup/compile/execute. Maybe 8–12 passes:
  shadow → opaque → decals → FX → first-person weapon → HUD → present.
- `gfx/frame.zig`: `drawFrame(snapshot_prev, snapshot_curr, alpha)`.
- One big instance SSBO (transforms + flat color); one
  `drawIndexedInstanced` per PSO/material bucket.
- Per-vertex AO modulates Lambert against the sun direction; one shadow
  cascade.
- **Done when**: the box map renders at ProMotion 120 Hz, 60+ static "props"
  (boxes/cylinders) drawn, GPU time < 1 ms, no banding/clipping on a P3
  display.

### Phase 7 — FPS gameplay

- `sim/physics.zig`: capsule controller (gravity, ground sweep, step-up,
  air control), capsule-vs-mesh sweep against the BVH.
- `sim/hitscan.zig`: ray vs BVH + ray vs player capsules, per-tick.
- `sim/weapons.zig`: fire rate, recoil pattern (CS-style), hitscan vs
  projectile, ammo. Hand-coded weapon "data" structs.
- `game/player.zig`: spawn, respawn, health.
- `game/decals.zig`: ring buffer of 512 quads.
- `game/fx.zig`: tracers, muzzle flashes (instanced quads).
- `audio/synth.zig`, `audio/sounds.zig`, `audio/mixer.zig`: shoot, step,
  jump, hit, death — all comptime-generated PCM, positional 3D mix. The
  CoreAudio render callback is a real-time thread: it **must not** allocate,
  block, or take locks. Sim communicates via the per-snapshot SPSC
  `audio_events` ring (Phase 4); the mixer drains it under a fixed
  per-callback work budget and writes into the active voice pool of
  `MAX_SOUND_VOICES`.
- `ai/bot.zig`: patrol + see-player (BVH ray) + shoot.
- **Done when**: a player + 4 bots run around the box map, shoot each
  other, decals appear, hit sounds play, no allocations during gameplay,
  audio callback never logs an underrun.

### Phase 8 — Networking + lag compensation

- Raw UDP via `socket()` + `sendto()` + `recvfrom()`.
- Quake-style: authoritative server tick at 64 Hz, client renders at
  display rate with interpolation between two server snapshots.
- Position quantized to 1/4096 m; quaternions as 15-bit smallest-three.
- Snapshot delta encoded against the last acked baseline.
- Client prediction for the local player; reconciliation on snapshot.
- Lag compensation: rewind player capsule positions to the client's
  reported timestamp on the server before doing the hit-test.
- 1-second rewind buffer (`SNAPSHOT_HISTORY_TICKS = 128`).
- **Done when**: 8-bot LAN deathmatch on the box map, all hits server-
  validated, no hitches under packet loss simulation (5% drop).

---

## 8. Key technical patterns

### Comptime map bake (Phase 5)

```zig
// maps/box_map.zig
const geom = @import("../geom/comptime.zig");

pub const map = comptime geom.bake(.{
    .brushes = &.{
        // 64m × 64m × 8m arena
        geom.box(.{ -32, -32,  0   }, .{  32,  32, 0.5 }), // floor
        geom.box(.{ -32, -32,  8   }, .{  32,  32, 8.5 }), // ceiling
        geom.box(.{ -32, -32,  0   }, .{ -31.5, 32, 8 }),  // -X wall
        geom.box(.{  31.5, -32, 0  }, .{  32,  32, 8 }),   // +X wall
        geom.box(.{ -32, -32,  0   }, .{  32, -31.5, 8 }), // -Y wall
        geom.box(.{ -32,  31.5, 0  }, .{  32,  32, 8 }),   // +Y wall
    },
    .spawns = &.{ .{ -10, 0, 1 }, .{ 10, 0, 1 } },
    .sun_dir = .{ 0.3, 0.4, -0.866 },
});
// `map` is { vertex_blob, index_blob, brush_planes, spawns, sun_dir },
// all backed by .rodata. Runtime cost to "load" the geometry: zero.
// The BVH and per-vertex AO are built once at init from `map.indices` and
// `map.vertices` into fixed pools (see Phase 5).
```

### Triple-buffered snapshot (Phase 4)

```zig
// sim/snapshot.zig
const N: u32 = 3;

pub const Snapshots = struct {
    buffers: [N]WorldSnapshot align(64),
    sim_writes_into: std.atomic.Value(u32),
    render_reads_from: std.atomic.Value(u32),

    // Sim claims the buffer that's neither rendered nor in flight to GPU.
    // Render claims the latest sim-completed buffer that isn't being written.
    // GPU is implicitly using the previous render's buffer until present.
};
```

### Hot-loop primitive args (rule 20)

```zig
// sim/physics.zig
fn integrate_motion(
    pos: [*]Vec3,
    vel: [*]const Vec3,
    count: u32,
    dt: f32,
) void {
    std.debug.assert(count > 0);
    std.debug.assert(count <= limits.MAX_ENTITIES);
    for (0..count) |i| pos[i] = pos[i].add(vel[i].scale(dt));
}
```

### Comptime audio (Phase 7)

```zig
// audio/sounds.zig
const synth = @import("synth.zig");

pub const shoot = comptime synth.envelope(
    synth.square(440.0, 0.05) ++ synth.noise(0.08),
    .{ .attack_ms = 1, .decay_ms = 60 },
);
// `shoot` is `[N]i16` in .rodata. Runtime cost: zero.
```

### Thread topology and audio events ring (Phases 1, 4, 7)

Three categories of thread, set up at init and never changed:

- **Thread 0 (main)**: Cocoa `NSApp.run`, NSEvent pump, window lifecycle.
  Never blocks on workers. Posts input samples into a lock-free SPSC ring
  drained by the sim worker just before each tick.
- **Workers (P-cores, `QOS_CLASS_USER_INTERACTIVE`)**: run the job system.
  One worker is conceptually the "sim driver" and runs the 128 Hz tick
  loop on its own clock; the others execute parallel sim and render jobs.
  No worker ever calls Cocoa or CoreAudio APIs directly.
- **CoreAudio render callback (real-time)**: owned by the OS, runs on its
  own real-time thread. Allocates nothing, takes no locks, never logs.
  Drains the per-snapshot `audio_events` SPSC ring, does positional 3D
  mix into the output buffer, returns within the deadline
  (`AUDIO_BUFFER_FRAMES / AUDIO_SAMPLE_RATE` = 5.3 ms).

Sim publishes audio events through the snapshot it just committed:

```zig
// sim/snapshot.zig
pub const AudioEvent = packed struct {
    sound_id: u8,            // index into a const table of comptime PCMs
    voice_priority: u8,
    position_x_q15: i16,     // quantized world position
    position_y_q15: i16,
    position_z_q15: i16,
    tick_emitted: u32,
};

pub const WorldSnapshot = struct {
    // ... transforms, etc ...
    audio_events: [limits.MAX_AUDIO_EVENTS_PER_TICK]AudioEvent,
    audio_event_count: u32,
};
```

The audio callback takes a `*const WorldSnapshot` (the most recent one with
`tick_emitted > last_drained_tick`) and walks `audio_events[0..count]` once,
starting voices in the fixed `MAX_SOUND_VOICES` pool.

### Determinism in sim (decision 11)

Sim must be bit-deterministic so that client prediction and server
reconciliation in Phase 8 agree on every byte:

- Use only the in-tree xoshiro256\*\* RNG; never `std.crypto.random` or
  `std.time`-seeded sources inside sim.
- No transcendentals from libm in hot paths — use the in-tree
  approximations in `core/math.zig` so results don't drift across libm
  versions or core types.
- Iterate ECS chunks in fixed order (chunk index ascending, then entity
  index within chunk). Never iterate a `HashMap` in sim.
- Compile with `-fno-fast-math` semantics (Zig default). Never enable
  fast-math flags for sim translation units.
- Write a replay test in Phase 4: record one minute of inputs at 128 Hz,
  replay twice, `memcmp` every committed snapshot. Any drift is a bug.

---

## 9. References (priority order)

These are the talks/papers to read when designing each subsystem. None are
dependencies — they are the _source of insights_.

1. **Christian Gyrling**, _Parallelizing the Naughty Dog Engine Using Fibers_,
   GDC 2015 — the job system bible.
2. **Yuriy O'Donnell**, _FrameGraph: Extensible Rendering Architecture in
   Frostbite_, GDC 2017 — render graph design.
3. **Mike Acton**, _Data-Oriented Design and C++_, CppCon 2014 — the
   philosophy.
4. **Natalya Tatarchuk**, _Destiny's Multi-threaded Renderer Architecture_,
   GDC 2015 — N-buffer sim/render decoupling.
5. **Akimitsu Hogge**, _Controller-to-Display Latency in Call of Duty_,
   Activision 2020 — input pacing.
6. **Glenn Fiedler**, _Networked Physics_ series, gafferongames.com — netcode
   bible.
7. **Apple**, _Optimizing Performance for Apple Silicon GPUs_ — TBDR specifics.
8. **id Software**, the Quake 1/2/3 source code on GitHub — the canonical
   reference for fast-paced multiplayer FPS architecture.
9. **Valve**, _Latency Compensating Methods in Client/Server In-game Protocol
   Design and Optimization_ — the lag-compensation paper.
10. **Tom Forsyth**, _Linear-Speed Vertex Cache Optimisation_ — cache-friendly
    index ordering for our comptime bake.

---

## 10. Open items / future work (NOT in v1)

- First-person reload animation
- Player models beyond capsules + cones
- Round structure, buy menu, economy, bomb plant/defuse
- Voice comms
- More than one map. The comptime-bake-everything model breaks down when
  every map's vertex/index blob lives in `.rodata` simultaneously. The
  switchover point is when total resident geometry would exceed
  `MAX_VERTICES_TOTAL`, or when `zig build` linking gets noticeably slower.
  At that point we switch to a baked binary `.map` file format loaded
  once at init into the same fixed pools (still zero parse overhead, just
  not in `.rodata`).
- HID raw input (`IOHIDManager`) for sub-millisecond mouse polling. Required
  to hit the < 30 ms click-to-photon target; v1 ships with NSEvent and the
  < 50 ms fallback budget.
- Pre-compiled `.metallib` shipped in the bundle (vs runtime MSL compile)
- HDR / wide-color output
- Spectator camera, demo recording, replay
- Networked-death feedback for the local player on a **client**. The death
  freeze (input lock) and the HUD death overlay + draining respawn bar both
  key off the host's slot in sim's inline `HealthState`
  (`sim.health.hp[HOST_INDEX]`). That slot is authoritative in offline and
  server modes, so both the freeze and the overlay drive correctly there.
  On a pure client, the local player's own slot never transitions to dead in
  its local table — the server owns damage — so neither the freeze nor the
  overlay fires until a networked-death signal is wired. The seam: read the
  authoritative liveness from the decoded server snapshot
  (`players[my_slot].health == 0`) instead of (or in addition to) the local
  health table, and feed that into both `tick.hostCommandForLiveness` (so the
  client's predicted capsule also freezes, keeping prediction/reconcile in
  lockstep) and `engine.runOneFrame`'s `host_dead` / `hostRespawnRemaining`
  computation for the HUD. Deferred because v1's primary play mode is
  offline-vs-bots (host slot), where it already works.
- Cross-platform (deliberately deferred forever for v1)
