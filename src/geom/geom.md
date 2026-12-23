# Geom Module Audit — frag

The per-module findings for the **rank 1 geometry subsystem** (`src/geom/`),
split out of [`../../docs/MODULE_AUDIT.md`](../../docs/MODULE_AUDIT.md) so the
findings live next to the code they describe.

This is part of the rank 1 slice of the whole-tree audit. The methodology,
lenses, investigation commands, and progress tracker stay in the parent
[`MODULE_AUDIT.md`](../../docs/MODULE_AUDIT.md); only the filled-in geom findings
live here. Cleanup is graded against the 24 rules in
[`../../CLAUDE.md`](../../CLAUDE.md); when a finding cites a rule, use its number
(e.g. "rule 5: 70-line function limit").

Rank 1 = the layer directly above the rank 0 core kernel in `build.zig`. Every
module below is **CLEANED** (audited, with actions done or deliberately triaged).

---

## `geom/comptime.zig` (326 lines, rank 1)

- **Does:** Comptime geometry generator (`box`) returning a `Brush`
  (vertices+indices), plus `bake()` which concatenates brushes into a `BakedMap`
  whose slices live in `.rodata` — zero runtime load cost. (Post-cleanup: the
  unused `plane`/`cylinder`/`cone`/`sphere`/`wedge` generators and the unread
  convex-plane pipeline were deleted; `box` + `bake` are all that ship.)
- **Interface:** `Vertex = mesh.Vertex` (re-export alias), `Brush`
  (vertices+indices), `BakeConfig`, `BakedMap` (vertices/indices/spawns/sun_dir).
  Pub fns: `box`, `bake`. Both return `Brush`/`BakedMap` (simple, rule 10 OK).
  `bake` is comptime-only (`@setEvalBranchQuota(1_000_000)`).
- **Used by:** `maps/box_map.zig` (L37) — production calls **only** `geom.box`
  (6×) + `bake`. `core/bvh.zig` (L943) and `geom/ao.zig` (L286) use `geom.box`
  in tests only. `main.zig` test-references it.
- **Cleanup:**
  - [x] (rule 5, L) Six of seven generators blew the 70-line cap.
        **Resolved by deletion:** `plane`/`cylinder`/`cone`/`sphere`/`wedge` had
        no production caller and were removed (see below), so only `box` (~80,
        data-literal-dominated) and `bake` (~75) remain — the splitting concern is
        moot.
  - [x] (rule 1/10, M) `plane`, `cylinder`, `cone`, `sphere`, `wedge` have **no
        production caller** — production (`box_map.zig`) and the bvh/ao tests use
        only `box`. **Done (deleted):** removed all five generators and their
        inline tests (~640 lines). The file now exports `box` + `bake` only.
        Per the user directive "if it's not called, we delete it."
  - [x] (rule 10/16, S) `BakedMap.brush_planes` and every generator's `planes`
        array were read only in tests, never at runtime — all collision goes
        through the BVH. **Done (deleted):** removed `Brush.planes`,
        `BakedMap.brush_planes`, `box`'s plane table, and `bake`'s plane
        concatenation; updated `box_map.zig`'s asserts/tests. This also reclaims
        the per-map plane table from `.rodata`.
  - [x] (rule 4, S) Tessellation caps (`segments <= 64`, `rings <= 64`, …) were
        inline magic numbers in the generators. **Resolved by deletion** — those
        generators are gone. `bake` still hand-duplicates `1 << 18`/`1 << 19`
        with the documented decoupling rationale (left as-is).
  - [x] (rule 3, S) Generators lacked emitted-count post-conditions.
        **Done:** `box` (the surviving generator) pins `verts.len == 24` /
        `indices.len == 36`; `bake` pins `vertex_write == v_total` /
        `index_write == i_total`.
  - [x] (rule 9, S) Write-cursor names `vw`/`iw`/`pw` in `bake` are not
        matrix-calc primitives — spell out (`vertex_write`/`index_write`).
        `pub const Vertex = mesh.Vertex` is a re-export shim.
        **Done:** renamed the cursors at every use site (the `pw`/`plane_write`
        cursor was later removed with the plane pipeline); added a comment
        explaining the `Vertex` alias.
  - (Note OK: rule 21) Buffer bleed is clean — exact-size arrays are fully
    written and `bake` concatenates with `vertex_write/index_write == totals`
    asserts. `u32`
    index width (rule 15). All generation is comptime/`.rodata`, no runtime
    alloc. Production dropped to ~190 lines after the dead-generator deletion —
    well under the rule-24 threshold.
- **Status:** CLEANED

## `geom/ao.zig` (439 lines, rank 1)

- **Does:** Per-vertex ambient-occlusion baker. At init, for every mesh vertex
  fires `RAYS_PER_VERTEX` cosine-weighted hemisphere rays against the BVH and
  stores `1 - occluded_fraction`. Single-threaded, fixed-seed for
  replay-deterministic AO.
- **Interface:** Consts `RAYS_PER_VERTEX:u32=32`, `MAX_RAY_DISTANCE:f32=8.0`,
  `RAY_EPSILON:f32=1e-3`, `BAKE_SEED:u64`. `AoPool` (`[MAX_VERTICES_TOTAL]f32` +
  `count:u32`, comptime `@sizeOf >= 1MiB`, `slice()→[]const f32`). Pub fns:
  `initInPlace` (L139, `noinline`), `bakeFromMesh` (L155, `noinline`,
  out-pointer). Private leaves: `bakeOneVertex` (L~175), `tangentFrame` (L~228),
  `cosineHemisphereSample` (L~270), `Frame.localToWorld`. All fns well under the
  70-line cap.
- **Used by:** `engine.zig` (L43) and `maps/box_map.zig` (L193, as `occlusion`).
  `main.zig` test-references it.
- **Cleanup:**
  - [x] (rule 3/11, M) Assertion gaps on the hot path: `bakeOneVertex` (L~175)
        has **0** asserts and never asserts its load-bearing precondition that
        `vertex.normal` is unit-length (both `tangentFrame`'s Frisvad basis and
        the hemisphere orientation assume it) nor the post-condition
        `result ∈ [0,1]`; `tangentFrame` (L~228) has **0** asserts (no near-unit
        input assert, no orthonormal-output assert); `initInPlace` (0),
        `bakeFromMesh` (1 — only `vertices.len <= MAX_VERTICES_TOTAL`).
        `cosineHemisphereSample` is the good example (2 range asserts).
        **Done:** added near-unit normal precondition + `[0,1]` result
        post-condition to `bakeOneVertex`, and near-unit input + orthonormal
        output asserts to `tangentFrame` (single-exit refactor of the pole
        branch, `1e-3` tolerance).
  - [x] (rule 13, S) `bakeOneVertex` takes `vertex: mesh.Vertex` **by value**;
        `@sizeOf(Vertex) == 32` (>16 B), so per rule 13 it should be
        `*const mesh.Vertex` to forbid an accidental per-call stack copy.
        **Done:** changed to `*const mesh.Vertex`; call site passes `&vertices[v]`.
  - [ ] (rule 4, S) **Recorded (module tunable, left as-is).** `RAYS_PER_VERTEX`
        (the ray-loop bound) and `MAX_RAY_DISTANCE`
        are module-local tunables rather than `limits.zig` caps; the real buffer
        cap (`MAX_VERTICES_TOTAL`) is correctly sourced from limits. Borderline —
        module tunable vs system cap.
  - (Note OK: rule 20) The per-vertex work is already extracted to a `self`-free
    primitive-arg leaf (`bakeOneVertex`); the driving loop in `bakeFromMesh` only
    writes `self.ao_values[v]`, so the heavy work stays in the leaf.
  - (Note OK) Out-pointer + `noinline` on `initInPlace`/`bakeFromMesh`
    (rule 13/14); heap-pinned `AoPool` with `@sizeOf >= 1MiB` comptime assert
    (rule 14); `count:u32`, no `usize` (rule 15); buffer bleed handled by
    `slice()` bounding reads to `count` (documented non-init of tail).
    Determinism documented (fixed `BAKE_SEED`, index-order march). Production 287
    lines — under the rule-24 threshold.
- **Status:** CLEANED

## `geom/bot_proxy.zig` (410 lines, rank 1)

- **Does:** Comptime-bakes the player figure from 22 tapered plates into
  `.rodata`, in model space with z=0 at the capsule centre. Tests hold every
  vertex inside the `geom/figure.zig` cylinders that hitscan uses.
- **Interface:** `bake()` returns `Mesh{vertices, indices}`. `TOTAL_VERTS`,
  `TOTAL_INDICES`; `PIECE_VERTS`, `HIP_Z` and `KNEE_Z` go into the peer shader.
- **Used by:** `gfx/peers.zig` (L48) and `engine/diagnostics.zig` (L167).
  `main.zig` test-references it. Externally only `TOTAL_VERTS` and
  `TOTAL_INDICES` are read.
- **Cleanup:**
  - [x] (rule 3/11, S) `appendCylinderSide` (L~210) has **0** assertions and
        `appendCap` (L~265) has **1** (`axis_sign`) — both below the 2/fn
        minimum. Neither asserts `radius > 0` (only the parent
        `appendCappedCylinder` does) nor that the `v_off`/`i_off` writes stay
        within `verts.len`/`indices.len` (the paired write-bounds assert). `bake`
        does do the good end-state check (`v_off == TOTAL_VERTS`,
        `i_off == TOTAL_INDICES`). **Done:** added `radius > 0` and paired
        write-bounds asserts to both `appendCylinderSide` and `appendCap`.
  - [x] (rule 10, S) Six of eight count consts are `pub` with **zero** external
        refs — `SIDE_VERTS`, `CAP_VERTS`, `CYL_VERTS`, `SIDE_INDICES`,
        `CAP_INDICES`, `CYL_INDICES` are only derivation steps toward
        `TOTAL_VERTS`/`TOTAL_INDICES` (the only two read by `gfx/peers.zig` +
        `engine/diagnostics.zig`). Demote the intermediates to non-`pub`.
        **Done:** grep-confirmed no external refs; demoted the six intermediates
        to non-`pub` (kept `TOTAL_VERTS`/`TOTAL_INDICES` public).
  - [ ] (rule 4, S) **Recorded (consumer sizes off the consts; left as-is).**
        `RING_SEGMENTS <= 64` is an inline comptime literal rather
        than a `limits.zig` constant, and `TOTAL_VERTS`/`TOTAL_INDICES` aren't
        cross-checked against any GPU-buffer cap in limits (the consumer sizes
        its buffer off them, so functionally safe, but no guard).
  - (Note OK: rule 5/20) Exemplary structure — `bake` delegates to
    `appendCappedCylinder` → `appendCylinderSide`/`appendCap`, all primitive-arg
    leaves with no `self`. This is precisely the pattern `geom/comptime.zig`'s
    monolithic generators should adopt.
  - (Note OK) Buffer bleed clean (exact arrays fully written, `bake` count
    asserts); `u32` widths throughout (rule 15); `figure.zig` is the single
    source of truth (rule 10); comptime/`.rodata`, no runtime alloc. Production
    334 lines — under the rule-24 threshold.
- **Status:** CLEANED

## `geom/plates.zig` and `geom/rifle.zig` (rank 1)

- **Does:** `plates.zig` bakes lists of tapered boxes into flat-shaded meshes,
  24 vertices per box. `bot_proxy.zig` and `rifle.zig` are its two users.
  `rifle.zig` says what a first-person gun is, refuses parts that are out of reach or cover the crosshair, and builds the mesh of a gun with its two hands, ammo display and muzzle flash. The guns are files in `src/guns/`, read by `guns/guns.zig`.
- **Interface:** `plates.Piece`, `plates.bake`, `plates.bakeInto`, `plates.rod`; `rifle.Gun`, `rifle.Fit`, `rifle.fault`, `rifle.build`, and
  the `MUZZLE_*_M` offsets that `sim/weapons.zig` starts tracers from.

## `geom/figure.zig` (149 lines, rank 1)

- **Does:** The one geometric source of truth for humanoid dimensions (capsule
  height/radius, body & head cylinder radii/heights and model-space z-offsets),
  in metres, so the render proxy and the hitscan volumes can never drift apart.
- **Interface:** Pub consts only: `PLAYER_HEIGHT`, `PLAYER_RADIUS`,
  `HEAD_RADIUS_M`, `HEAD_HEIGHT_M (= 2*HEAD_RADIUS_M)`,
  `BODY_RADIUS_M (= PLAYER_RADIUS)`, `BODY_HEIGHT_M`, `BODY_CENTER_Z_OFFSET_M`,
  `HEAD_CENTER_Z_OFFSET_M`. No functions, no types; one comptime block with five
  split single-invariant asserts. Trivially under the rule-24 threshold (130
  production lines).
- **Used by:** Direct importers: `game/player.zig` (L43, which re-exports all
  eight names as `pub const PLAYER_HEIGHT = figure.PLAYER_HEIGHT`, …) and
  `geom/bot_proxy.zig` (L45). `sim/weapons.zig` and `sim/systems/lagcomp.zig`
  consume the values transitively via the `pawn.*` re-exports (verified
  `pawn.HEAD_RADIUS_M`/`pawn.BODY_RADIUS_M`/`pawn.PLAYER_HEIGHT` in
  `weapons.zig`).
- **Cleanup:**
  - [ ] (rule 9, S) **Recorded (deliberate documented back-compat exception, no
        change).** Unit-suffix inconsistency: `PLAYER_HEIGHT`/`PLAYER_RADIUS`
        are metres but omit the `_M` suffix that every other dimension carries
        (`HEAD_RADIUS_M`, `BODY_HEIGHT_M`, `BODY_CENTER_Z_OFFSET_M`, …). The
        header documents this as a deliberate back-compat choice (player.zig
        re-exports the suffix-less names so `pawn.PLAYER_HEIGHT` call sites stay
        unchanged) — a conscious exception, but still an inconsistency in the
        same file.
  - (Note OK: rule 3/11) The comptime block does invariants exactly right — five
    split, single-condition asserts in positive form (head strictly smaller than
    body, no-gap/no-overlap stacking
    `BODY_HEIGHT_M + HEAD_HEIGHT_M == PLAYER_HEIGHT`, head above body); rule 18
    `2 *` intent shown explicitly.
  - (Note OK: rule 10) No dead exports — all eight consts are consumed (player
    re-exports the full set; bot_proxy reads the radius/height pair). The
    `geom`-not-`game` placement rationale (breaking the upward `geom → game`
    layer edge) is documented (rule 16).
- **Status:** CLEANED (no code change — the sole finding is a sanctioned exception)
