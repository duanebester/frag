# Core Module Audit — frag

The per-module findings for the **rank 0 core kernel** (`src/core/` plus the
root `limits.zig` caps file), split out of [`../../docs/MODULE_AUDIT.md`](../../docs/MODULE_AUDIT.md)
so the findings live next to the code they describe.

This is the rank 0 slice of the whole-tree audit. The methodology, lenses,
investigation commands, and progress tracker stay in the parent
[`MODULE_AUDIT.md`](../../docs/MODULE_AUDIT.md); only the filled-in core
findings live here. Cleanup is graded against the 24 rules in
[`../../CLAUDE.md`](../../CLAUDE.md); when a finding cites a rule, use its
number (e.g. "rule 5: 70-line function limit").

Rank 0 = the leaf kernel of the layer-DAG in `build.zig`. Every module below is
**CLEANED** (audited, with actions done or deliberately triaged).

---

## `limits.zig` (401 lines, rank 0)

- **Does:** All hard caps in one file (CLAUDE rule 4); imported almost everywhere.
- **Interface:** ~50 `pub const` caps, no types or functions. Grouped by
  subsystem (jobs, ECS, gameplay, render, sim, net, audio, platform), all
  explicitly-sized (`u32`/`u16`/`u8`/`bool`, rule 15). A few are derived
  (`MAX_HIT_CAPSULES = MAX_NET_PLAYERS * 2`,
  `MAX_PACKET_PAYLOAD_BYTES = MAX_PACKET_BYTES - 24`). Comment-dense: each cap
  carries a back-of-envelope budget for _why_ (rule 16).
- **Used by:** The most-imported module in the tree — ~64 files across every
  layer (rank 0 root file). `main.zig` also `_ = @import`s it as the test
  aggregator, so it appears in every "Used by" grep.
- **Cleanup:**
  - [x] (rule 1/10, S) Three caps had **zero** references. **Re-checked this
        pass:** `IP_UDP_HEADER_BYTES` is now wired into the `MAX_PACKET_BYTES + IP_UDP_HEADER_BYTES <= NETWORK_MTU`
        comptime assert — no longer dead.
        `MAX_MUZZLE_FLASHES` and `MAX_RG_RESOURCES` are still unreferenced;
        **fixed** by adding a one-line "not yet wired … forward-decl, not dead
        code" doc note to each so a future reader doesn't treat them as dead.
  - [x] (rule 16, S) **Fixed**: `MAX_PACKET_PAYLOAD_BYTES`'s `24` now carries a
        comment naming it the in-payload `net/packet.zig` `HEADER_BYTES` and
        explicitly distinguishing it from `IP_UDP_HEADER_BYTES` (28). Kept as a
        mirrored literal (can't import `net/packet.zig` without inverting the
        layer DAG); the comptime assert in `net/packet.zig` keeps them in sync.
  - [ ] (rule 16, S) Header's "Phase 1 only uses a small subset" and the
        per-section `(Phase N)` tags are roadmap framing; refresh once phases land.
- **Status:** CLEANED

## `core/math.zig` (1420 lines, rank 0)

- **Does:** Vec3/4, Mat4, Quat, Ray, AABB; right-handed world, column-major
  matrices matching MSL. All backed by `@Vector(4, f32)` for single-register
  SIMD; deliberately libm-light for determinism (PLAN decision 11).
- **Interface:** Seven `extern struct`s, each layout-pinned by comptime
  size/align asserts: `Vec3` (16B), `Vec4` (16B), `Mat4` (64B), `Quat` (16B),
  `Ray`, `Plane` (32B), `AABB` (32B). A wide flat surface of small
  value-semantics methods (arithmetic, accessors, the `Mat4` builders
  `perspectiveRH_ZO`/`lookAtRH`/`invertAffine`, and the `Quat` ops
  `fromAxisAngle`/`mul`/`rotate`/`toMat4`) plus two
  large primitive-arg free functions at the tail: `rayIntersectCapsule` (L692)
  and `rayIntersectVerticalCylinder` (L856).
- **Used by:** ~36 files across every layer — after `limits.zig` the most-used
  core module. Within `core/` it backs `capsule`, `transform`, `snapshot`,
  `mesh`, `bvh`, `frustum`. The two ray probes are reached in production via
  `sim/weapons.zig`'s `traceShotWithCapsules`.
- **Cleanup:**
  - [x] (rule 16, S) `Mat4.transpose`'s doc claimed "used by `invertAffine`
        below", but `invertAffine` inlines its own 3×3 transpose and never calls
        it. **Fixed** this pass (comment corrected; `transpose` kept — it is
        legitimate public API even though it currently has no in-tree caller).
  - [x] (rule 16, S) Typo in `invertAffine` ("a callers … tripsthe assert").
        **Fixed** this pass.
  - [x] (rule 10, S) `Mat4.transpose` has **zero** in-tree callers. **Resolved**:
        appended a doc note marking it as retained public `Mat4` API (a
        normal-matrix / general-inverse path is the expected consumer), not dead
        code awaiting removal — same treatment as `traceRaySkippingTris` in bvh.
  - [ ] (rule 24, M) Production region is L1–~952 but heavily comment-weighted
        (actual logic is a few hundred lines); tests are ~468 lines (L953–1420).
        **Under** the ~1000-production-line split threshold — no split needed,
        keep inline tests.
  - [ ] (rule 5, M) `rayIntersectCapsule` (L692) is ~122 lines incl. comments
        (~78 code) — over the 70-line hard cap. The header pre-justifies it
        ("splitting would force six intermediate dot products through helper
        signatures"); flag so the exception stays a conscious one.
  - [ ] (rule 5, S) `rayIntersectVerticalCylinder` (L856) is borderline
        (~70 code lines); the cap-plane block could lift to a tiny helper.
  - [x] (rule 3, L) **Decided + fixed**: trivial value ops (Vec3/Vec4 arithmetic,
        accessors) are now _formally exempt_ (documented in the header's
        assertion-density note as rule-20 hot primitives). The composite ops that
        feed the GPU got finiteness asserts: `Mat4.mul` (post-condition per
        column), `Quat.mul` (both operands), `Quat.toMat4` (input). Added a
        `Vec3.isFinite` helper + a private `lanesFinite` for the 4-wide checks;
        `Vec3.isFinite` is also reused by `core/capsule.zig`'s new asserts.
        Unit-length is left as the caller's contract for `toMat4` (asserting it
        would break non-normalised callers).
  - [ ] (rule 9, S) `perspectiveRH_ZO` / `lookAtRH` abbreviate `RH`/`ZO`
        (and mix case). Conventional graphics names — judgment call, lowest
        priority. **Left as-is** (conventional, not worth the churn).
- **Status:** CLEANED

## `core/bvh.zig` (955 lines, rank 0)

- **Does:** Static-allocation binned-SAH BVH over a triangle mesh; iterative
  (explicit-stack) build and ray traversal. Built once at init; nodes and
  per-tri data live in fixed pools sized from `limits.zig`.
- **Interface:** `Node` (extern, 48B, `isLeaf()`), `Bvh` (multi-MiB fixed
  pools + borrowed source slices), `RayHit` (`{hit, t, tri_id}`). Pub fns:
  `initInPlace` (L193, `noinline`), `buildFromMesh` (L211, `noinline`),
  `traceRay` (L596), `traceRaySkippingTris` (L660). SAH/build tuning consts at
  top.
- **Used by:** ~15 files — `geom/ao.zig` (AO bake), `sim/weapons.zig` +
  `sim/tick.zig` + `sim/replay.zig` (hitscan), `ai/bot.zig`, `game/player.zig`,
  `maps/box_map.zig`, `engine.zig`, the soak/bench peers. Within `core/` it's
  consumed by `capsule`.
- **Cleanup:**
  - [x] (rule 5, L) **Fixed**: `findBestSahSplit` split into three phase
        helpers — `binTriangles`, `sweepBins`, `evalBestBin` — plus a `BinSweep`
        bundle (passed by out-pointer, rule 13). The orchestrator is now ~22
        lines; each phase is well under the cap.
  - [x] (rule 5, S) **Fixed**: `buildNode`'s range-AABB merge moved to
        `computeRangeAabb` (returns a `RangeBounds`); `buildNode` is now
        control-flow only.
  - [x] (rule 20, M) **Fixed**: `buildFromMesh` Step-1 loop extracted to the
        primitive-arg free function `computeTriData` (pointer args, no `self`).
        `buildFromMesh` is now well under 70 lines.
  - [x] (rule 3, M) **Fixed**: added pre/post asserts across the hot leaves and
        build helpers — `rayTri` (`tri_id < tri_count`, index in slice),
        `computeInvDir` (finite in/out), `surfaceArea` (non-negative extents +
        area), `computeTriAabb` (min<=max), `emitLeaf`, `centroidsCoincide`,
        `partitionTris`, `containsTri`, `initInPlace`, and the new
        `computeTriData`/`binTriangles`/`evalBestBin` helpers.
  - [x] (rule 4, S) **Fixed**: added `MAX_SKIP_TRIS = 64` and assert
        `skip.len <= MAX_SKIP_TRIS` at `traceRaySkippingTris`'s entry, mirrored
        inside `containsTri` (the loop it protects).
  - [x] (rule 18, S) **Fixed**: `indices.len / 3` → `@divExact` (provable via
        the `% 3 == 0` assert). `MAX_INDICES_TOTAL / 3` → `@divFloor` — it does
        NOT divide evenly (174762.67), so the audit's "`@divExact`" was wrong;
        `@divFloor` makes the round-down intent explicit.
  - [x] (rule 16, S) **Fixed**: `src_vertices` comment now names
        `traceRaySkippingTris`; the `//!` header + section header now say 48 B /
        1.33-per-line and the comptime block is the single source of truth;
        `partitionTris` doc rewritten to describe its self-correction (it does
        NOT assert — the caller `buildNode` does).
  - [x] (rule 10, verify) **Confirmed dead-in-production**: `traceRaySkippingTris`
        has no production caller (`geom/ao.zig` v1 uses the normal-offset bias).
        Annotated as the sanctioned AO self-shadow path (Phase 7), not dead code.
  - Note (OK): recursion is clean — build and traversal both use explicit
    `[MAX_*_DEPTH]` stacks with guard asserts (rule 6). Production is ~796
    lines, tests ~159 — **under** the rule-24 split threshold.
- **Status:** CLEANED

## `core/snapshot.zig` (800 lines, rank 0)

- **Does:** Triple-buffered `WorldSnapshot` ring carrying one sim-tick of
  render-visible state across the lock-free sim→render handshake; doubles as the
  shared, layout-pinned wire record (quantized player/projectile/decal/tracer/
  hitspark snapshots) read by `gfx`, `net`, and `audio`.
- **Interface:** Extern wire structs (`AudioEvent` 12B, `PlayerSnapshot` 64B,
  `ProjectileSnapshot` 48B, `Decal`/`Tracer`/`HitSparkSnapshot` 48B,
  `WorldSnapshot` <128KiB), all comptime size/align-pinned. `Snapshots` owns
  `buffers[3]` + an atomic packed `published_pair`. Pub fns: `quantizePos`/
  `unquantizePos`; the producer handshake `simAcquireWriteIndex` /
  `simWriteBuffer` / `simPublish`; the consumer side `renderClaim` /
  `computeAlpha`; `snapshotsInitInPlace` (L492). Longest fn ~16 lines.
- **Used by:** ~29 files — the sim→render→net→audio contract. Producers in
  `sim/*`; consumers in `gfx` (camera, fx, peers), `net/*`, and `audio`
  (event_ring, mixer).
- **Cleanup:**
  - [x] (rule 21, M) **Investigated + documented.** Verified `net/snapshot_delta.zig`
        is strictly count-bounded for `PlayerSnapshot` data: `encodeDelta`'s
        passes iterate `slot < latest.player_count` and only read present slots,
        so `players[count..]` tails are never encoded. The one full-array copy
        (`player_ids`, 32 B) is safe because the producer keeps its tail at
        `PLAYER_ID_NONE`. So the worry is **not realized** — no determinism
        bleed today. **Fixed** by documenting the tail-slot contract on
        `WorldSnapshot` (tails hold stale bytes, are deliberately not re-zeroed,
        consumers MUST be count-bounded; `player_ids` is the sanctioned
        exception) so a future projectile/decal delta encoder gets the rule
        right.
  - [x] (rule 9/16, S) **Fixed the docs** (rename deferred): confirmed the
        scale is `1024 = 2^10` (Q5.10), so `_q15` is a misnomer for `_q10`.
        Field rename touches `audio/mixer.zig`, `audio/event_ring.zig`,
        `sim/weapons.zig` — cross-layer, left for a dedicated change. Corrected
        the `AudioEvent` doc, added a `POS_SCALE` named constant as the single
        source of truth, and left a field-name caveat note.
  - [x] (rule 3/11, S) **Fixed**: `quantizePos` asserts finite input (guards
        `@intFromFloat(NaN)` UB), `unquantizePos` asserts finite output,
        `simWriteBuffer` now asserts the index is the non-pair (free) slot,
        `renderClaim` asserts `prev/latest < N_SNAPSHOTS` before indexing, and
        the `< N_SNAPSHOTS` bounds invariant is centralized in `decodePair`.
  - Note (OK): extern padding is well-disciplined — every wire struct has
    explicit `_pad` defaulting to 0 plus a comptime layout pin (rule 21 for the
    structs themselves is satisfied; the bleed above is the per-tick array
    tail). No `usize` in wire/handshake code (rule 15); no curr/next aliasing
    (rule 10). Production ~632 lines (≈68% comments), tests ~168 — **under**
    the rule-24 split threshold.
- **Status:** CLEANED

## `core/capsule.zig` (750 lines, rank 0)

- **Does:** Pure, deterministic capsule-vs-mesh collision response — closest-point
  primitives plus an iterative discrete + push-out "move and slide" over a static
  `core/bvh.zig` mesh. Not swept, no step-up, no friction (per the header).
- **Interface:** Consts `MAX_PUSH_ITERATIONS`, `SKIN_M`, `INNER_ITERATIONS`,
  `GROUND_NORMAL_Z`. Types `MoveResult` (`{position, on_ground, iterations_used}`),
  `ClosestPair` (`{seg, tri}`). Pub fns `closestPointOnSegment` (L143),
  `closestPointOnTriangle` (L164), `capsuleSegTriClosest` (L250), `moveAndSlide`
  (L286) — all simple return types (rule 10 OK). Private: `findDeepestContact`,
  `testLeaf`, `triangleNormalToward`.
- **Used by:** Only `moveAndSlide` is reached externally — `game/player.zig`
  (controller) and via `sim/tick.zig`; also `engine/diagnostics.zig`. The other
  three `pub` primitives + `ClosestPair` are used only inside this file + its
  inline tests.
- **Cleanup:**
  - [x] (rule 3, M) **Fixed**: added precondition/postcondition asserts to every
        flagged entry point — `closestPointOnTriangle` (finite query+triangle),
        `capsuleSegTriClosest` (all 5 points finite), `findDeepestContact`
        (`height>0`, `radius>0`, `pos` finite), `testLeaf` (`radius>0` +
        `last <= tri_count` before mesh reads), `triangleNormalToward` (finite
        in, finite unit-length out). Uses the new `math.Vec3.isFinite` helper.
  - [x] (rule 13, M) **Fixed**: `testLeaf` now takes `node: *const accel.Node`,
        and `findDeepestContact` walks via `&bvh.nodes[…]` (no per-pop copy of
        the ≥48 B `Node`).
  - [x] (rule 4, M) **Fixed**: added a total-pop counter to `findDeepestContact`'s
        BVH walk with `assert(pops <= bvh.node_count)` — a cyclic/malformed BVH
        now fails fast instead of spinning within a shallow stack.
  - [x] (rule 3/16, M) **Fixed the comments** (chose honesty over a behavioral
        change): the loop runs a _fixed_ `INNER_ITERATIONS` passes with no
        early-out — a deterministic bound, not a convergence test. Rewrote the
        `INNER_ITERATIONS` const doc and both "until convergence" comments to
        match, noting over-iteration past the fixed point is idempotent.
  - [ ] (rule 5, S) `closestPointOnTriangle` (~71 lines) is at/just over the cap;
        header pre-justifies keeping Ericson's 7-region analysis intact. **Left
        as a conscious exception** (now noted in the doc; the 2 new precondition
        asserts are counted in it).
  - [x] (rule 10, S) **Fixed**: dropped `pub` from `closestPointOnSegment`,
        `closestPointOnTriangle`, `capsuleSegTriClosest`, and `ClosestPair`
        (confirmed no external consumer; only `moveAndSlide` is exported).
  - Note (OK): `moveAndSlide` (~40 lines), `findDeepestContact` (~49),
    `testLeaf` (~52) are all under 70. No allocation; BVH walk uses a fixed
    `[MAX_TRAVERSE_DEPTH]u32` stack (rules 2/6). Production ~500 lines, tests
    ~240 — **under** the rule-24 threshold.
- **Status:** CLEANED

## `core/pool.zig` (495 lines, rank 0)

- **Does:** Four `comptime`-sized fixed-capacity containers, none of which
  allocate: `Pool(T,N)` (generation-tagged stable handles), `BoundedQueue(T,N)`
  (SPSC FIFO, power-of-two mask), `BoundedStack(T,N)` (LIFO), `RingBuffer(T,N)`
  (SPSC overwriting ring).
- **Interface:** Each is a `fn(comptime T, comptime N) type` returning a struct
  with `CAPACITY`, `initInPlace`, and push/pop/get/free as appropriate. `Pool`
  exposes a packed-`u32` `Handle` (`{index, generation}`) with `none`/`isNone`.
  Comptime asserts catch non-power-of-two `N`, `N > maxInt(u16)`, and
  `@sizeOf(T) < 4` at type-construction.
- **Used by:** Only `RingBuffer` has a production consumer — `core/log.zig`'s
  `Ring`. (`core/arena.zig` appears in an import grep only via a comment string
  in its sentinel `trap()` message, not a real `@import`.)
- **Cleanup:**
  - [ ] (rule 1/10, M) **Three of the four containers have zero production
        callers:** `Pool`, `BoundedQueue`, `BoundedStack` are exercised only by
        their own inline tests; every ring elsewhere in `sim/net/audio` is
        hand-rolled rather than built on these. Decide deliberately: either
        (a) keep them as the sanctioned static-alloc toolkit (rule 2) and add a
        header note that they are intentionally-ahead-of-use, or (b) adopt them
        at the hand-rolled ring sites, or (c) remove the unused three. Removing
        is a judgment call for the maintainer — **recorded, not actioned.**
  - [x] (rule 3, S) **Fixed**: `writeNextFree`/`readNextFree` now carry a
        `comptime assert(@sizeOf(T) >= @sizeOf(u32))` documenting the surprising
        precondition that makes the byte reinterpretation sound (a blatantly-true
        comptime assert per rule 3, restated where the cast actually depends on
        it).
  - Note (OK): assertion density on `Pool.alloc`/`free`/`get` is strong
    (free-head, live-count, generation, bounds). Layout/cap discipline is
    exemplary. Production ~330 lines, tests ~110 — **under** rule-24.
- **Status:** CLEANED

## `core/arena.zig` (273 lines, rank 0)

- **Does:** The post-init allocation tripwire. `Sentinel` wraps a backing
  allocator and `@panic`s on any alloc/resize/remap/free once `arm()` is called
  (proves PLAN's "zero allocations after init" gate). `FrameArenaPair` is a
  two-buffer toggling frame arena (Phase 6+ scratch).
- **Interface:** `Sentinel` (`initInPlace`, `arm`, `allocator`, plus diagnostic
  counters `bytes_allocated`/`bytes_freed`/`trap_count` and a `panic_on_trap`
  test escape hatch). `FrameArenaPair` (`initInPlace`, `allocator`, `flip`) +
  `FRAME_ARENA_CAPACITY`.
- **Used by:** `main.zig` wires the `Sentinel` around the process GPA (it's the
  test aggregator import too). `FrameArenaPair` has **no** production consumer
  yet — documented Phase-6 scaffolding.
- **Cleanup:**
  - [x] (rule 16, S) **Fixed**: header reworded to describe what the file
        _exports_ (`Sentinel`, `FrameArenaPair`), noting that the `gpa` /
        `level_arena` roles are owned by `main.zig` / `engine.zig`, not here.
  - [ ] (rule 1/10, S) `FrameArenaPair` is unused in production (header says so).
        Acceptable as forward scaffolding; **left as-is** with the existing
        Phase-6 note (confirm intent when Phase 6 lands).
  - Note (OK): `Sentinel` vtable handles all four ops (rule 17 — free is also
    trapped); `trap()` cross-refs `core/pool.zig` for the fix. Comment-dense,
    well under rule-24.
- **Status:** CLEANED

## `core/log.zig` (267 lines, rank 0)

- **Does:** Per-thread drop-on-overflow log ring of pre-formatted `Entry`
  records, drained to stderr by a single thread. Replaces `std.debug.print` on
  hot paths (no alloc, no syscall, no lock in the producer).
- **Interface:** `Level`, `Entry` (extern, 256B, layout-pinned), `Ring`
  (`= pool.RingBuffer(Entry, RING_CAPACITY)`), `register`/`registeredCount`,
  `push`, `drain`. Caps `MAX_MESSAGE_BYTES`/`RING_CAPACITY`/`MAX_RINGS`.
- **Used by:** No production consumer yet (only the `main.zig` test aggregator).
  The "replace `std.debug.print` on hot paths" goal is not yet realized — the
  module is the one production user of `core/pool.zig`'s `RingBuffer`.
- **Cleanup:**
  - [ ] (rule 1/16, S) Confirm the hot paths (sim worker, render encoder,
        CoreAudio callback) are meant to adopt this; until then it's unused
        infrastructure. **Left as-is** — adoption is a future-phase decision, not
        a `core/` cleanup.
  - [x] (rule 3, S) **Fixed**: added a blatantly-true
        `assert(registry[idx].ring == ring)` after the `fetchAdd(0, .release)`
        republish, spelling out that the slot is now published for the drainer
        (the ordering intent is no longer implicit).
  - Note (OK): `push` zeroes the message tail (rule 21, with a dedicated test);
    `drainRing` caps its loop at `RING_CAPACITY` with a trailing assert. Clean.
- **Status:** CLEANED

## `core/rng.zig` (230 lines, rank 0)

- **Does:** xoshiro256\*\* deterministic RNG (in-tree for bit-determinism, not
  `std.Random`, so the stream is frozen across Zig versions — PLAN decision 11).
- **Interface:** `Rng` (`[4]u64`, 32B layout-pinned). `initInPlace`/`init`
  (seed via `splitMix64`), hot-path generators `next_u64`/`next_u32`/`next_f32`/
  `next_f64`, `next_u32_below` (Lemire rejection), `next_range_f32`, and
  `splitMix64` (seeding only). Hot generators are primitive-arg free functions
  on `*[4]u64` (rule 20).
- **Used by:** `ai/bot.zig`, `geom/ao.zig`, `jobs/workers.zig`,
  `net/transport.zig`, `sim/broadphase.zig`, `sim/replay.zig`,
  `parallel_for_bench.zig`.
- **Cleanup:**
  - Note (OK): exemplary — reference vectors tested, layout pinned, hot path
    extracted, `next_u32_below`/`next_range_f32` assert their preconditions.
    The trivial hot generators carry no asserts by design (rule 20). No action.
- **Status:** CLEANED

## `core/frustum.zig` (175 lines, rank 0)

- **Does:** Gribb–Hartmann frustum-plane extraction from a column-major
  view-projection + conservative AABB-vs-frustum test (`[0,1]` Z-clip, p-vertex
  trick, non-unit normals to save 6 sqrts).
- **Interface:** `PlaneIndex` enum, `Frustum` (`[6]Vec4` planes),
  `fromViewProjection`, `containsAabb`. Both functions under 70 lines.
- **Used by:** Only the `main.zig` test aggregator today — not yet wired into a
  render cull path. (Forward infrastructure; confirm a `gfx` consumer is
  planned.)
- **Cleanup:**
  - [x] (rule 3, S) Both functions previously had **zero** assertions and the
        `assert` import was unused. **Fixed** this pass: `fromViewProjection`
        now asserts the produced near/far plane coefficients are finite, and
        `containsAabb` asserts `box.min <= box.max` per axis (rule 11). Verified
        with `zig build test` and `-Doptimize=ReleaseFast`.
  - [ ] (rule 1, S) No production consumer yet — confirm the cull path that will
        use it (it's correct and cheap, just not yet called).
- **Status:** CLEANED

## `core/transform.zig` (101 lines, rank 0)

- **Does:** Canonical spatial-state PODs `Transform` (`{position, rotation}`,
  32B) and `Velocity` (`{linear}`, 16B), both `extern` with comptime-pinned
  layout. The down-in-`core` home that lets the wire snapshot stay free of any
  `sim` import (build.zig item-8 third cut).
- **Interface:** `Transform`, `Velocity` — no methods.
- **Used by:** `sim/components.zig` re-exports them as ECS components;
  `core/snapshot.zig` embeds them in the wire record. (Plus the `main.zig` test
  aggregator.)
- **Cleanup:**
  - Note (OK): layout pinned, padding lane behavior tested, header explains the
    layering rationale thoroughly. No action.
- **Status:** CLEANED

## `core/mesh.zig` (64 lines, rank 0)

- **Does:** Static-mesh `Vertex` layout (32B = `position` + `normal`, align 16),
  shared by the comptime producer and init-time consumers so the dependency
  graph stays one-directional. AO is deliberately _not_ in the vertex.
- **Interface:** `Vertex` (extern, comptime size/align/offset-pinned) — nothing
  else.
- **Used by:** `geom/{comptime,ao,bot_proxy}`, `gfx/buffers.zig`, `core/bvh.zig`,
  `stress_bench.zig`.
- **Cleanup:**
  - Note (OK): smallest core module; layout pinned with offset asserts and a
    dedicated test. No action.
- **Status:** CLEANED
