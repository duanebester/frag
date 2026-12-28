# Milestone — Maps: a brush pipeline for "any map"

> **Status:** 🟡 in progress. §7 steps 1–4 shipped, including the startup
> bake and named zones. The seeded generator and wire identity remain open.
> See the [competitive roadmap](ROADMAP.md) for implementation order.
> This doc captures the design
> direction for moving past the single hard-coded box arena toward **infinite
> map variations** — seeded procedural arenas, maps authored as data, and
> (eventually) maps proposed by an external LLM — without breaking the
> engine's static-memory, zero-deps ethos.
>
> **One-line thesis:** a map is _brushes compiled into a load-in-place blob_.
> frag already has the compiler — `geom/comptime.bake()`. The work is to (a)
> decouple the live map from its hard-coded call sites and from the test
> suite, (b) grow the brush vocabulary past `box`, and (c) move the bake from
> comptime-only to **init-time into fixed pools**, so the producer can be a
> seed, a file, or a network payload instead of Zig source.
>
> **Revised 2026-08-06.** The original version of this doc drew a hard line at
> "comptime bake only, never runtime." That line moved — see §10 for the
> record of what changed and why. Rule 2 forbids allocation _after_ init, not
> work _at_ init, and that distinction is the whole unlock.

This doc is the design source of truth for the maps milestone. It obeys the 24
rules in [`../CLAUDE.md`](../CLAUDE.md); rule citations use the rule number
(e.g. "rule 12: zero dependencies"). Phase/done-when conventions follow
[`PLAN.md`](./PLAN.md) §7 and the build log in [`PROGRESS.md`](./PROGRESS.md).
It is the expansion of the follow-up flagged in
[`MILESTONE_DEATHMATCH.md`](./MILESTONE_DEATHMATCH.md) §9.3 ("Second map + map
interface").

---

## 1. Why now

The kill → death → respawn → score loop runs, but it runs in **one big square
room** (`maps/box_map.zig`): a 64×64×8 m enclosed box, six axis-aligned
brushes, two opposing spawns. It is not fun — everyone can see everyone, there
is no cover, no verticality, no chokepoints — and it is **welded to the test
suite**, so the geometry can't change without breaking assertions.

"Build any map" is the unlock for actual level design. The engine is already a
pure GPU-primitive world (no textures, no asset pipeline), so dynamic, varied
levels are well within reach — the blockers are coupling and a thin brush
vocabulary, not missing tech.

The stronger goal — _infinite_ variations rather than a second handcrafted map
— raises the stakes on exactly the same two blockers. A generator cannot feed
a pipeline whose output address is baked into 15 import sites, and it cannot be
tested against a suite that asserts the shipping map's dimensions. **The
decoupling work in §7 steps 1–3 is a prerequisite for either goal**, which is
why it survived the direction change untouched.

---

## 2. Where we are today (the facts)

### 2.1 One map, baked to `.rodata`

`src/maps/box_map.zig` is a single `pub const map = geom.bake(...)` — 6
axis-aligned brushes (floor, ceiling, 4 walls), 2 spawns, a sun direction.
144 verts / 216 indices / 72 tris, all in `.rodata`. Runtime cost to "load":
zero. **This endpoint is the thing to preserve** — it is what every real engine
approximates (see §5) — but note it is a property of _where the output lives_,
not of _when the bake runs_. §3 pulls those two apart.

### 2.2 Two geometry pipelines, not one

There are two _separate_ comptime geometry paths, and they don't yet share a
generator:

| Pipeline            | File                                 | Generators                                                                                            | Feeds                                        | Collision?                             |
| ------------------- | ------------------------------------ | ----------------------------------------------------------------------------------------------------- | -------------------------------------------- | -------------------------------------- |
| **Map mesh**        | `geom/comptime.zig` (`box` + `bake`) | `box` only                                                                                            | `box_map.map` → BVH + AO + GPU vertex buffer | yes (BVH off the merged triangle blob) |
| **Instanced proxy** | `geom/bot_proxy.zig`                 | full **capped-cylinder** baker (side strip + 2 disc caps, trig table, CCW winding, unit-normal tests) | instanced peer/bot draws via `gfx/peers.zig` | no (render only)                       |

The important realization: `bot_proxy.Mesh` is `{ vertices, indices }` — the
**same shape** as `comptime.Brush`. The cylinder _math is already done and
battle-tested_; it just lives on the proxy side and is built in model space
(z=0 at centre, meant to be instanced + rotated), not world space.

`appendCappedCylinder(verts, indices, &v_off, &i_off, cos_lon, sin_lon,
radius, z_bottom, z_top)` is already parameterized on radius and z-range and
already writes into caller arrays at running offsets (rule 20). The only thing
hard-coded is the xy centre (x=0, y=0), because the proxy gets placed by a
per-instance transform in the shader.

### 2.3 The coupling: 15 import sites

`grep -rn 'maps/box_map.zig' --include='*.zig' src/` finds **15 actual
`@import` sites** — 9 production, 6 test/bench — plus 9 more files that name
the map in comments or doc headers (24 `.zig` files mention it in total), plus
one `build.zig` allow-list entry:

| Kind           | Sites                                                                                                                                                                                                                                                                                                                                            |
| -------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| **Production** | `engine.zig` (BVH build, AO bake, GPU upload, sim spawn, camera, bot host), `engine/frame_loop.zig` (`sun_dir`), `engine/diagnostics.zig` (startup banner counts), `sim/tick.zig`, `sim/weapons.zig`, `sim/peer_players.zig`, `net/reconcile.zig` (spawn points), `ai/bot.zig` (patrol + spawn bounds), `main.zig` (`_ = @import` test-ref only) |
| **Test/bench** | `core/capsule.zig`, `game/player.zig`, `sim/tick_test.zig`, `net/net_test.zig`, `bench/soak_peer.zig`, `bot_soak.zig`                                                                                                                                                                                                                            |
| **Build**      | `build.zig` dependency-exception allow-list: `{ "core/capsule.zig", "maps/box_map.zig" }`                                                                                                                                                                                                                                                        |

Scope the refactor against 15, not against the production 9 — the test edges
are where the friction actually bites (§2.5). A further set of files
(`gfx/buffers.zig`, `gfx/shaders.zig`, `gfx/camera.zig`, `audio/sounds.zig`,
`sim/systems/respawn.zig`, …) name `box_map` only in doc comments; those are
cheap to fix but easy to miss, so sweep for the bare name too, not just the
import path.

### 2.4 `ARENA_HALF` is the leakiest abstraction

`ARENA_HALF: f32 = 32.0` is a single scalar that assumes a **square arena
centered at the origin**. 42 references across 4 files; the interesting split:

- `ai/bot.zig` (13 refs) is the only **production** consumer — it bakes the
  scalar into patrol bounds, spawn sampling, and the assertions guarding both.
- `game/player.zig` (7 refs) uses it in **tests** as "where the wall is."
- `sim/replay.zig` carries its own local `ARENA_HALF_M: f32 = 32.0`, unrelated
  to the map (it bounds a fuzz-position range) but reads as "the arena size" to
  a skimmer. `sim/broadphase.zig` has a similar bare `32.0`. Neither is a
  `box_map` dependency; both are naming hazards (rule 9).

Any non-square, off-centre, or generated map breaks the square assumption
_silently_. This is why §6.1's AABB bounds is step 1 of everything.

### 2.5 The test coupling (the sharpest pain)

`core/capsule.zig`, `game/player.zig`, `sim/tick.zig`'s `TestRig`,
`ai/bot.zig`, and both bench harnesses build a fixture BVH from
`box_map.map.vertices/indices`. The production map _is_ the test fixture — so
changing the geometry risks breaking grounding / wall / corner assertions
across the suite. With a _generated_ map this stops being a risk and becomes a
contradiction: the shipping map no longer has fixed dimensions to assert
against at all.

---

## 3. The core constraint (state it out loud)

**Rule 2 forbids allocation after init. It says nothing against work at init.**

The engine already proves this every launch: the BVH build and the per-vertex
AO bake both run at init, off the vertex blob, into pre-allocated pools —
`geom/comptime.zig`'s own header explains why they were pushed out of comptime
(they'd "shred `@setEvalBranchQuota`"). `bake()` is only brush → triangle math.
Running it at init into fixed-capacity pools keeps every invariant:

- **Rule 2 (static memory):** bake writes into pools allocated before
  `main.zig` arms the sentinel allocator (`core/arena.zig`); zero allocation
  after init. ✓
- **Rule 4 (cap everything):** brush, vertex, index, and spawn counts all
  hard-capped — `MAX_VERTICES_TOTAL = 1<<18`, `MAX_INDICES_TOTAL = 1<<19`,
  `MAX_BVH_NODES = 1<<19` exist today; brush and spawn caps get added. An
  over-budget map is _rejected at init_, never mid-frame. ✓
- **Rule 12 (zero deps):** no new dependencies — the producers are a seed,
  first-party data, or bytes on a socket we already own. ✓

### The hard line

**The level bakes once, at init, and is immutable for the lifetime of the
match.** No re-bake between rounds, no mutation of baked geometry, no
allocation after the sentinel arms. Everything downstream — BVH, AO, GPU
buffer, collision — may assume the vertex blob is frozen, which is exactly the
assumption it makes today.

The comptime path **survives as a special case, not the primary path**:
`bake()` should run at _both_ comptime and runtime (same function; Zig allows
it once validation uses assertions and error returns rather than
`@compileError`). The frozen test fixture (§6.2) is the natural comptime
customer — tests keep their zero-setup `.rodata` map and their zero-setup
assertions.

### "Dynamic games" — two planes

This matches the batching philosophy (rule 8), and is **unchanged** by the move
to init-time bake:

- **Static collidable geometry** — baked, BVH'd, AO'd at init. This is the
  _level_. Frozen for the match, for determinism + wire safety.
- **Dynamic instanced primitives** — peers (capsules), decals, tracers, sparks
  already ride instance SSBOs. This is where "dynamic" lives: moving cover,
  jump pads, destructible props would be **entities/instances**, not edits to
  the baked level mesh.

Making the baked level itself mutate mid-match crosses the snapshot/wire
boundary and breaks static memory — off the table.

---

## 4. The budget (rule 7 back-of-envelope)

Moving the bake to init retires the comptime budget and replaces it with a
wall-clock one.

**The budget that matters: cold start to first frame < 200 ms**
([`PLAN.md`](./PLAN.md) §6, performance budget). The cost shape:

- v1 map: 72 tris. A "challenging" map: ~2k–20k tris. Ceiling is
  `MAX_VERTICES_TOTAL = 262144`.
- BVH build + AO bake already run at init on this same data and already fit the
  200 ms budget. Brush → triangle math is strictly cheaper than either — no ray
  casts, just per-face vertex emission and a few hundred `sin`/`cos` calls per
  cylinder.
- The remaining cost drivers, in order: **AO** (ray-vs-mesh per vertex),
  **BVH**, then **bake**. If cold start ever regresses, measure before
  optimizing the wrong stage.

**Retired constraints.** `@setEvalBranchQuota` (currently 1M in `bake()`),
comptime trig cost, and comptime string→float parsing stop being the binding
constraint once the primary path is init-time. They still apply to the comptime
fixture, which is small by construction.

**Escape hatch, unchanged in shape:** a **pre-triangulated binary** format
(vertices/indices straight in the payload, validate + copy, no brush
expansion). Same "ship the `.bsp`, not the `.map`" move from §5 — now aimed at
init-time parse cost rather than comptime quota.

---

## 5. What other engines do (and why frag is already doing it)

The universal pattern: **author in a rich format → compile/cook offline into a
fast-loading baked blob → load-in-place at runtime** (cast bytes, don't parse).
Engines differ on the authoring model and on _where_ the bake runs.

### 5.1 Brush / CSG lineage — Quake, Source, CS (most relevant)

- **Quake / idTech:** brushes (convex solids = plane intersections) authored in
  Radiant; an offline chain — `qbsp` (CSG + BSP), `vis` (PVS), `light`
  (lightmaps) — emits a `.bsp` the runtime mmaps.
- **Source (HL2, CS:S, CS:GO):** Hammer, `.vmf` text source, compiled by
  `vbsp`/`vvis`/`vrad` into `.bsp`. Same three-stage offline bake.
- **CS2 / Source 2:** authoring shifted toward meshes/tiles, still offline-
  compiled into a packaged binary.

Parallels for frag:

- A **brush** (convex, plane-defined) _is_ your `box`/`cylinder` primitive.
- The **offline compiler** (qbsp/vis/light) is your `bake()` + BVH/AO. The
  interesting difference: frag's is fast enough to run at _init_, so the
  "offline" stage can be skipped entirely and its input synthesized from a
  seed. That is precisely what buys infinite maps.
- Quake derives **collision from brushes** (convex hulls). frag collides
  against the render triangle soup via BVH — simpler, fine at this scale —
  but brushes would also hand you clean convex hulls if ever wanted.

### 5.2 Mesh-from-DCC — Unreal, Unity, modern idTech

Levels assembled from static meshes (Maya/Blender/in-editor), offline
**cooked** (Unreal) / **imported** (Unity) into platform binary asset packages.
Interchange formats (FBX, glTF, OBJ) are authoring-only — shipping runtimes
don't parse glTF on load.

### 5.3 Procedural / seeded lineage — the model for infinite maps

Diablo, roguelikes, No Man's Sky: the shipped artifact is a **generator plus a
seed**, and the "level file" is a u64. Two lessons frag inherits directly:

- The seed _is_ the level identity. Sharing a level between two machines means
  sharing 8 bytes (§6.6) — provided both run the same generator binary.
- Generators need a **validation pass**, not just a construction pass. "Is
  this level connected / reachable / fair?" is a post-generation question in
  every one of those games, and it maps onto §6.5's init-time gate.

### 5.4 The universal trick: load-in-place

Shipping formats are designed so loading is **not parsing** — mmap, a few
pointer fixups, cast bytes into structs (Doom WAD lumps, Quake BSP, modern
packed assets). frag's `.rodata` blob is the extreme endpoint: no mmap, no
fixup, no parse. Baking into a pre-allocated pool at init is one step back from
that endpoint and still cheaper than any real engine's load path — the pool
address is fixed, so downstream code keeps treating `map.vertices` as a handle.

### 5.5 What frag _doesn't_ have

The **authoring tool** (Radiant/Hammer). Infinite-variation generation is
partly a way to _not need one_: the generator is the level designer. A tool (or
an LLM emitting brush lists) remains the answer for handcrafted competitive
maps, where fairness is a human judgement.

---

## 6. Design direction

`bake()` stays the single chokepoint. Every map source is just a different
**producer** feeding the same baker → validator → BVH → AO. Nothing downstream
changes.

| #   | Producer                       | When     | Trust     | Status                        |
| --- | ------------------------------ | -------- | --------- | ----------------------------- |
| 1   | Hand-written Zig brush lists   | comptime | trusted   | exists (`box_map.zig`)        |
| 2   | Frozen test fixture            | comptime | trusted   | §6.2, step 2                  |
| 3   | **Seeded generator**           | init     | trusted\* | §6.4, step 5 — the headline   |
| 4   | First-party data file          | init     | untrusted | step 7 (absorbs `@embedFile`) |
| 5   | External / LLM-emitted brushes | init     | untrusted | step 7                        |

\* Trusted in provenance, not in output: a generator bug can still emit a
degenerate brush, so it goes through the same validator (§6.5). Rule 3's
pair-assertion instinct — validate on write _and_ on read.

### 6.1 A `Map` interface + a runtime-selected `active`

- Extend the bake result (`BakedMap`) with an **AABB bounds**
  (`bounds_min` / `bounds_max`), computed at bake time from the brushes. This
  _replaces_ the `ARENA_HALF` scalar everywhere and is what lets non-square,
  off-centre, and generated maps exist at all. `ai/bot.zig`'s patrol and spawn
  sampling read the AABB instead of a half-extent.
- Add `maps/maps.zig` exporting the `Map` type plus the live-map handle. The 15
  import sites read `maps.active.*`.
- **`active` is a `*const Map` set once at startup** (from CLI seed, embedded
  data, or the handshake), not a comptime alias. Set it before the sentinel
  arms; assert non-null on first frame; never reassign during a match (§3's
  hard line, enforced as an assertion rather than a comment).

Doing this first is what makes every later step a small diff instead of a
15-file sweep.

### 6.2 A frozen test fixture

Add `maps/test_arena.zig` — a deliberately _frozen_, **comptime-baked** map
whose dimensions the test assertions target. Point `TestRig`, the
capsule/player/bot tests, and the bench harnesses at it.

This is the piece that keeps the comptime path alive and load-bearing (§3):
tests get a `.rodata` map with zero setup cost and stable geometry, production
geometry becomes free to change (or be generated), and the `build.zig`
allow-list exception points at an honest test fixture instead of the shipping
map. Benches gain a second property for free — a frozen fixture makes
bench numbers comparable across commits, which a seeded map would destroy.

### 6.3 Grow the brush vocabulary by _reuse_, not rewrite

The cylinder math already exists in `bot_proxy.zig` (§2.2). Lift the shared
ring/cap helpers (`appendCylinderSide`, `appendCap`) into a shared home
(`geom/comptime.zig` or a new `geom/primitives.zig`) so **both** the bot proxy
and a new world-space `cylinder(center, radius, height, segments)` brush call
one implementation (rule 10 — single source of truth). Then, in priority order
of gameplay-value-per-line:

1. `cylinder` brush (pillars — sightline blockers + cover, collidable for free
   once fed through `bake()` → BVH).
2. `wedge` / ramp (verticality + crouch cover; physics already supports
   step-up + air control).
3. `box` with non-axis-aligned placement (angled walls).
4. `plane` (cheap platforms without 6-face boxes).
5. `cone` / `sphere` last (least gameplay value, most verts).

**Subtlety:** the proxy cylinder is _model space_ (instanced + rotated by the
shader); a map brush needs _world-space placement baked in_, like
`box(min, max)`. Don't call `bot_proxy.bake()` from a map — share the helpers,
not the entry point.

The generator (§6.4) can only compose what this vocabulary offers, so brush
variety is the ceiling on map variety. `box` + `cylinder` + `wedge` is enough
for a genuinely interesting arena; that's the target set before step 5.

### 6.4 The seeded generator (the headline producer)

**seed → `[]Brush`**, at init, into a fixed-capacity brush array, feeding the
same `bake()` chokepoint. `--seed N` on the CLI (`net/cli.zig` already parses
`--bots`, `--loss`, `--bind`, …; this is one more flag in the same shape).
Omitted seed → a fixed default, so the default launch stays reproducible.

- **RNG:** `core/rng.zig` exists (`Rng.init(seed)`, `next_range_f32`,
  `next_u32_below`, `splitMix64`). No new code, and the same generator the sim
  fuzzers already trust.
- **Shape of v1:** perimeter walls from the AABB, scattered cover boxes, a few
  pillars, one or two ramps to a walkway, N spawns placed by the validator's
  fairness pass. Start with the simplest thing that is interesting; iterate on
  fun with playtests, not with design docs.
- **Determinism:** same seed → same f32 ops → same triangles → same BVH → same
  collision. This is safe _because_ frag is Apple-Silicon-only — one
  floating-point implementation, no cross-vendor drift to reason about. Rule 15
  (explicit widths) still applies to anything that reaches the wire.
- **Rule 20:** the brush-emission loops take primitive args (`brushes: [*]Brush,
count: *u32, rng: *Rng, bounds: *const Aabb`), not `self`.

### 6.5 Validation: an init-time gate, not a build error

For a comptime map, malformed data should be a `@compileError` — a build
failure beats a runtime crash. For producers 3–5 that inverts: a seed, a file,
or an LLM-emitted brush list is **untrusted input**, and the validator becomes
a runtime gate at init (rule 17 — handle every error):

- **Per brush:** finite coords, `min < max` on all three axes, non-degenerate
  extents, inside world bounds.
- **Per map:** brush / vertex / index / spawn counts within caps (§3);
  bounds AABB non-degenerate; `sun_dir` unit length.
- **Post-bake, against the geometry:** each spawn inside the world, feet above
  a floor, not intersecting a brush, minimum pairwise separation. This is the
  fairness/reachability pass §5.3 warns is mandatory for generators.
- **On failure:** reject with a clear, specific error at init — fall back to
  the built-in arena or exit before touching Metal, exactly like the CLI
  flag-parse path. Never a crash, never a bad frame. Same treatment as a
  malformed network packet: reject, log, count, survive.

The validator is **control plane** (rule 8): it runs once, so it can be as
assertion-dense and as thorough as we like without costing a frame.

### 6.6 Map identity on the wire

A compiled-in map is implicitly shared; a generated one is not. Client
prediction and lag compensation require both ends to collide against
**bit-identical geometry**, so the handshake must establish map identity before
the first snapshot.

`net/handshake.zig` today: `HandshakeResponse { client_id: u32,
server_start_tick: u32 }`, `HANDSHAKE_RESPONSE_BYTES = 8`, encoded field-by-
field little-endian with explicit byte offsets. The extension:

- **Seed (u64)** — sufficient for generated maps given §6.4's determinism
  argument. The client runs the same generator.
- **Blob hash (u64)** — the belt-and-braces witness. The client bakes from the
  seed, hashes its vertex/index blob, and refuses the match on mismatch. This
  is a **version-skew detector** (different binaries, different generator), not
  a transfer mechanism. Rule 3's pair assertion, applied across the network:
  the server asserts on write, the client asserts on read.
- Wire cost: 8 → 24 bytes, still one small packet; bump
  `HANDSHAKE_RESPONSE_BYTES` and the paired size assertions with it.
- **Full brush-blob transfer** (for file/LLM maps the client doesn't have) is a
  later, separate step — it must fit the existing chunked-payload patterns and
  `MAX_PACKET_PAYLOAD_BYTES` (1500-byte MTU budget, rule 7).

### 6.7 Brushes-as-data (absorbs the old `@embedFile` plan)

Once brush lists are runtime data, a file-fed map is a thin front-end: bytes →
`[]Brush` → the same `bake()` + validator. Two orthogonal choices:

- **Binary, explicit-width** (`f32`/`u32` little-endian) vs text. Binary is
  nearly free to parse and rule-15 deterministic (same bytes → same geometry →
  same BVH → same collision on client and server). Prefer it unless hand-
  editing in a text editor is a hard requirement.
- **Brush list** vs **pre-triangulated soup** — not exclusive. Brush list =
  tiny payload, reuses generators, full validation. Pre-triangulated = bigger
  payload, trivial parse, the §4 escape hatch. Support both behind one
  `bake()`.

`@embedFile` remains a legitimate _variant_ of this — a first-party map file
compiled into the binary, parsed at comptime, landing in `.rodata` exactly like
a hand-written map, with Zig tracking the file as a build input so editing it
triggers a rebuild. It is no longer its own milestone: it's producer 4 with the
parse hoisted to comptime.

---

## 7. Sequencing

Each step is independently shippable and ordered safest-first. Steps 1–3
predate the direction change and are unchanged by it (§1).

1. ✅ **Bounds-as-AABB + `maps.active` indirection.** Refactor the 15 import
   sites, kill `ARENA_HALF`. Pure decoupling, no behavior change. Prerequisite
   for everything below.
   Shipped 2026-08-06: `geom.BakedMap` grew `bounds_min`/`bounds_max`;
   `maps/maps.zig` is the new indirection point (`maps.active`); all 15
   sites migrated; `ai/bot.zig`'s spawn/patrol sampling now reads
   independent per-axis bounds instead of a symmetric scalar;
   `box_map.ARENA_HALF` demoted to a private, file-internal constant.
2. ✅ **Frozen test fixture** (`maps/test_arena.zig`); repoint the suite and both
   bench harnesses; fix the `build.zig` allow-list. Production geometry is now
   unfrozen — and the comptime bake path keeps a permanent, load-bearing home.
   Shipped 2026-08-06: `maps/test_arena.zig` added (byte-identical geometry
   to the box arena); 9 test/bench sites + the `build.zig` layering
   allow-list repointed at it.
3. ✅ **Share the ring/cap helpers + add a world-space `cylinder` brush**, then
   `wedge`. Tests target the fixture. Brush vocabulary is the ceiling on map
   variety (§6.3).
   Shipped 2026-08-06: `geom/primitives.zig` added (shared trig-table +
   ring/cap helpers); `geom/bot_proxy.zig` refactored onto it with no API
   or output change; `geom.cylinder()` and `geom.wedge()` added with test
   coverage, including a `bake()` test mixing `cylinder` with `box` and
   checking merged `bounds_min`/`bounds_max`.
4. ⬜ **Make `bake()` runtime-callable** — pool-backed output, dual
   comptime/runtime operation, validation per §6.5. The fixture stays comptime;
   the live map moves to init. Verify cold start still fits 200 ms (§4).
5. ⬜ **Seeded procedural generator + `--seed`** (§6.4). The infinite-variations
   unlock. Simplest interesting generator first; iterate on fun later.
6. ✅ **Map name + blob hash in the handshake** (§6.6). Networked play over
   every still map, with version-skew rejection.
   Shipped 2026-12-27, with one change to §6.6: the client has to know the map
   before it can bake it, so it asks first (`map_request`, `net/map_card.zig`).
   The answer is a name, which for a generated map is its seed, and the hash.
   The handshake response then carries only the hash: 8 → 16 bytes.
7. ⬜ _(Later)_ **Brush lists as external data** — file-fed, `@embedFile`-baked,
   or LLM-emitted — riding the same validator, plus blob transfer for clients
   that don't have the source.

A useful checkpoint, reached 2026-08-06: after step 3 the engine still only
plays the box map (step 4 is what actually unfreezes production geometry
from comptime), but the coupling that blocked every later step is gone and
the brush vocabulary grew. `zig build` (Debug + ReleaseFast), `zig build
test`, `zig build check-layers`, and `zig fmt --check` are all green on this
checkpoint — see PROGRESS.md for the exact numbers.

The next checkpoint is after step 4: the engine will still only play the
box map, but every remaining step becomes additive. Steps 1–4 are refactors
with no new gameplay; resist bundling step 5 into them.

---

## 8. Open questions

- **Seed-only vs blob transfer on the wire** for v1 — seed-only (§6.6) is the
  proposal; blob transfer only arrives with producer 5.
- **Are LLM-emitted maps a v1 producer**, or does the seeded generator carry
  until the LLM-enemies milestone lands its transport?
- **Generator intelligence split:** how much level-design judgement
  (chokepoints, sightline budgets, spawn fairness, connectivity) lives in the
  generator's construction pass vs in §6.5's post-bake validation heuristics?
  Construction is cheaper; validation is more honest.
- **Re-bake between rounds?** §3 freezes the map for the match. A new map per
  round would mean re-running the whole init chain (bake → BVH → AO) with the
  sentinel armed — either the sentinel needs a documented disarm/rearm window,
  or map rotation means process restart. Unresolved; don't design for it yet.
- **How far into verticality?** Step-up + air control already exist; jump pads
  and moving platforms are the "dynamic instanced prop" plane (§3), a bigger
  conversation than static geometry.
- **Authoring tool?** Generators plus hand-written Zig indefinitely, or an
  eventual editor/exporter (§5.5)?
- **Docs reconciliation:** `PLAN.md` / `PROGRESS.md` advertise
  `plane`/`wedge`/`cylinder`/`cone`/`sphere`/`prism` generators that don't
  exist in `geom/comptime.zig` (only `box` does; the cylinder lives in
  `bot_proxy.zig`). Reconcile the docs to reality as the generators land.

---

## 9. Rule check

- **Rule 2 (static memory):** bake/BVH/AO all run at init into pre-allocated
  pools, before the sentinel arms; the map is immutable for the match; zero
  allocation after init. The comptime fixture keeps its `.rodata` blob. ✓
- **Rule 4 (cap everything):** `MAX_VERTICES_TOTAL` / `MAX_INDICES_TOTAL` /
  `MAX_BVH_NODES` already exist and are already asserted by `bake()`; brush and
  spawn counts get their own caps. Over-budget maps are rejected at init. ✓
- **Rule 7 (back-of-envelope):** the binding budget is cold start < 200 ms,
  with AO > BVH > bake as the cost order (§4). Wire cost for map identity is 16
  extra bytes in one handshake packet. ✓
- **Rule 8 (control vs data plane):** validation is control plane — run once at
  init, assertion-dense, free. Per-frame code never re-validates. ✓
- **Rule 10 (single source of truth):** share the cylinder helpers instead of
  forking them; one `Map` interface instead of 15 hard-coded refs; one
  `bake()` for all five producers. ✓
- **Rule 12 (zero deps):** producers are a seed, first-party data, or bytes on
  a socket we already own. `@embedFile` is a builtin. No third-party
  packages. ✓
- **Rule 15 (explicit widths):** seed is `u64`, hash is `u64`, any map payload
  uses explicit-width little-endian fields for client/server determinism. ✓
- **Rule 17 (handle every error):** malformed map data is rejected at init with
  a specific error — fall back or exit before touching Metal. Never a crash,
  never a bad frame; same discipline as malformed packets. ✓
- **Rule 20 (hot loop extraction):** brush emission and generator loops take
  primitive args, not `self`. ✓

---

## 10. Change log — why the hard line moved (2026-08-06)

Kept as a record, per rule 16: knowing _why_ a constraint moved is worth as
much as the constraint. The body above has been rewritten to the post-change
position; this section only summarizes the delta.

**What the doc used to say.** §3 drew the line at _"comptime `@embedFile` +
parse is allowed; runtime load + parse is not,"_ reasoning that rules 2 and 12
forbid runtime-loaded maps outright. §4 therefore budgeted the whole pipeline
in `@setEvalBranchQuota` and comptime compile time, and §6.4 argued that a
malformed map should be a `@compileError`.

**Why it moved.** The project goal became **infinite runtime map
variations** — seeded arenas, data-authored maps, eventually LLM-proposed maps
— without a rebuild. A binary that compiles in its one map cannot do that. On
re-reading, rule 2 forbids allocation _after_ init, not work _at_ init, and the
engine already banks on that distinction for BVH and AO. So the line moved from
_"comptime vs runtime"_ to **_"once at init vs mutable mid-match."_** The
second line is the one that actually protects determinism and the wire.

**What that changed, section by section:**

| Section | Before                                   | Now                                                                |
| ------- | ---------------------------------------- | ------------------------------------------------------------------ |
| §3      | Comptime bake only                       | Init-time bake into pools; comptime survives for the test fixture  |
| §4      | Comptime eval-quota budget               | Cold start < 200 ms; quota applies only to the fixture             |
| §5      | Brush + DCC lineages                     | Added §5.3 procedural/seeded lineage                               |
| §6      | Two producers (Zig source, `@embedFile`) | Five producers, with the seeded generator as the headline (§6.4)   |
| §6.1    | `active` as a comptime alias             | `active` as a `*const Map` set once at startup                     |
| §6.5    | Malformed map ⇒ `@compileError`          | Malformed map ⇒ init-time rejection (rule 17); untrusted input     |
| §6.6    | Networking unmentioned                   | New: map seed + blob hash in the handshake                         |
| §7      | 5 steps, ending at optional `@embedFile` | 7 steps; steps 1–3 unchanged; `@embedFile` absorbed into step 7    |
| §8      | "Is runtime map _selection_ in scope?"   | Answered: yes, and stronger — runtime map _generation_ is in scope |

**Fact corrections made in the same pass:**

- §2.3's "~11 direct references" counted production only, and the addendum's
  "23 files" over-counted by including comment mentions. The honest number is
  **15 `@import` sites** (9 production, 6 test/bench), with 24 `.zig` files
  mentioning the name at all.
- §2.4 now names `ai/bot.zig` as the sole production `ARENA_HALF` consumer and
  separates `sim/replay.zig`'s unrelated local `ARENA_HALF_M`.
- The `effects/` system was removed on 2026-08-06. Any references to overlay
  effects elsewhere in the docs describe a system that no longer exists; there
  were none in this doc.
