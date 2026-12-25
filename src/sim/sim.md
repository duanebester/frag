# Sim Module Audit — frag

The per-module findings for the **rank 3 sim subsystem** (`src/sim/`, including
`src/sim/systems/`), split out of
[`../../docs/MODULE_AUDIT.md`](../../docs/MODULE_AUDIT.md) so the findings live
next to the code they describe.

This is part of the rank 3 slice of the whole-tree audit. The methodology,
lenses, investigation commands, and progress tracker stay in the parent
[`MODULE_AUDIT.md`](../../docs/MODULE_AUDIT.md); only the filled-in sim findings
live here. Cleanup is graded against the 24 rules in
[`../../CLAUDE.md`](../../CLAUDE.md); when a finding cites a rule, use its number
(e.g. "rule 5: 70-line function limit").

Rank 3 = the `sim/`, `gfx/`, and `telemetry/` layer in `build.zig`. Every
module below is **CLEANED** (audited, with actions done or deliberately triaged).

---

## `sim/tick_test.zig` (2653 lines, rank 3)

- **Does:** Inline-test suite for the fixed-timestep driver, split out of `tick.zig` under rule 24. Builds a real `World` + `Snapshots` ring via a private `TestRig`, drives `tickOnce`/`tickAdvance` directly (no clock), and exercises host liveness/death-freeze, peer-input apply, snapshot triple-buffer rotation, and motion integration.
- **Interface:** No `pub` surface — the file is `test "…"` blocks plus a private `TestRig` struct (L65) with an `init` builder. It is consumed as a test aggregate, not as an importable API. ~20+ named tests covering `tickOnce`, `tickAdvance`, `hostCommandForLiveness`, and peer-apply scenarios.
- **Used by:** Wired into the test binary by `sim/tick.zig:947` via `test { _ = @import("tick_test.zig"); }` (rule 24's re-attach pattern). No other importer — it is not production-reachable by design.
- **Cleanup:**
  - [x] (rule 5, S) The private `TestRig.init` is 76 lines (L76) — over the 70-line ceiling. Test infra so low priority, but the `World` + `Snapshots` + attach wiring could move to a helper. — Done: extracted the four-ring allocation into an `allocRings` helper (+ a `Rings` struct); `TestRig.init` is now well under 70 lines.
  - This file _is_ the rule-24 split (its header documents that the driver crossed ~1000 production lines); it is not a deletion candidate — it is the test deliverable for `tick.zig`. Otherwise clean.
- **Status:** CLEANED

## `sim/weapons.zig` (2064 lines, rank 3)

- **Does:** Fires three-round hitscan bursts against the arena and live or rewound players, with a tracer, audio event, and applicable impact feedback per round. A trigger release leaves the current burst running; death cancels it. The magazine holds 36 rounds; `update` also runs the 1.5 s reload, which a swing or a throw cancels. Tick-based cadence keeps replays deterministic.
- **Interface:** `Weapon` (20 B), `reloadAge`, `adoptRounds`, `CapsuleTarget` (32 B), `UpdateInputs`/`UpdateRings`/`UpdateOutputs`, `willFire`, `update`, `traceShot`, `traceShotWithCapsules`, and FX/audio helpers.
- **Used by:** Imported as `weapons` by `sim/tick.zig`, `sim/systems/{peer_input,damage,lagcomp}.zig`, `engine/diagnostics.zig`; as `guns` by `sim/peer_players.zig` and `geom/figure.zig`/`geom/bot_proxy.zig`; named in `main.zig`'s test aggregator. `core/snapshot.zig` and `audio/sounds.zig` reference its consts. Hot symbols: `CapsuleTarget`, `UpdateOutputs`, `traceShotWithCapsules`, `Weapon`.
- **Cleanup:**
  - [ ] (rule 24, L) **Genuine oversized-file split candidate** — ~1130 _production_ lines (the test block starts at L1131), over the ~1000 threshold. Extract the capsule-intersection math (`intersectTarget`, `capsuleHitNormal`, `cylinderHitNormal`, `TargetHit`) or the `traceShot*` family into a sibling `weapons_trace.zig`; the public `Weapon`/`update` surface stays put. — deferred: whole-FILE split (rule 24) is deliberately out of scope for this pass.
  - [x] (rule 5, M) Private `tryFireShot` is 135 lines (L871) — nearly 2× the limit. `update` (43 lines) is a thin delegate to it; push the decal/tracer/spark/audio emission stages into leaf helpers and keep the fire control-flow in `tryFireShot`. — Done: extracted `emitShotTracer` / `emitShotImpactFx` / `emitShotAudio` pure leaves; `tryFireShot` is now the fire control-flow only and `update` is unchanged.
  - [ ] (rule 9, S) Name overload — the module is bound `weapons` in most call sites but `guns` in `peer_players.zig`/`figure.zig`/`bot_proxy.zig`. Rule 9 ("don't overload names"): pick one domain noun. — deferred: the `weapons`↔`guns` alias rename touches `geom/` (outside the `src/sim/` scope).
  - Strengths: `Weapon`/`CapsuleTarget` size+align pinned (wire-stable), `HIT_ID_NONE` sentinel, deterministic tick-based cooldown, dense asserts (36) — the body is clean; only the file length and `tryFireShot` need surgery.
- **Status:** CLEANED

## `sim/player_history.zig` (1126 lines, rank 3)

- **Does:** Per-tick player-capsule history ring for lag compensation — records every published snapshot's player poses into a tick-keyed ring of `SNAPSHOT_HISTORY_TICKS = 128` slots (≈1 s @ 128 Hz), and resolves a firer's reported `view_tick` to the slot the server must rewind to before peer hitscan.
- **Interface:** `PlayerHistorySlot` (`extern struct`, 2096 B, size/align pinned L200-202), `PlayerHistory` (~268 KB heap struct, size-bounded L286-290), `RecordOutcome` enum, `RewindOutcome` `union(enum)`, `PLAYER_HISTORY_MASK`. pub fns `playerHistoryRecord` (→`RecordOutcome`), `playerHistoryLookup`, `playerHistoryRewind` (→`RewindOutcome`). 18 asserts / 6 fns.
- **Used by:** Imported as `pose_history` by `sim/tick.zig` (`simAttachPlayerHistory`) and `sim/systems/lagcomp.zig`; `engine.zig` and `bench/soak_peer.zig` own the buffer. Hot symbols: `PlayerHistory`, `playerHistoryRewind`, `RewindOutcome`.
- **Cleanup:**
  - [ ] (rule 24, S) **Not** an oversized-file split candidate, despite the parent tracker tagging it one and the 1126-line total: only ~667 _production_ lines (tests start at L668). The file is test-heavy (~459 test lines); rule 24 counts production lines, so no split is required — optionally split for symmetry with `tick`/`tick_test`, but it is not mandated.
  - [ ] (rule 2, note) The `create(PlayerHistory)`/`create(WorldSnapshot)` calls (L611/L626) are test- and init-time only, taking an explicit allocator — `record`/`lookup`/`rewind` never allocate, so the lag-comp path is allocation-free. Compliant.
  - The `RewindOutcome`/`RecordOutcome` richer-than-`bool` returns are a deliberate rule-11 choice (every variant carries positive meaning instead of `null` + caller bookkeeping) — keep. `MASK = cap - 1` power-of-two ring (off-by-one disciplined, rule 18), heap-sized per rule 14.
- **Status:** CLEANED

## `sim/tick.zig` (949 lines, rank 3)

- **Does:** The fixed-timestep sim driver at `SIM_HZ = 128`. `tickOnce` orchestrates one tick (respawn → host-liveness gate → local player → peer inputs → weapon → ECS integration → snapshot writeback); `tickAdvance` accumulates wall-clock into a capped number of substeps (`MAX_SUBSTEPS_PER_FRAME`).
- **Interface:** `SimState` struct, `PeerInputLookupFn`, consts `TICK_PERIOD_NS`/`TICK_PERIOD_S`. pub fns `simInitInPlace` (61 lines), `simAttach{PeerPlayers,InputHistory,PlayerHistory,HitSparkRing}` (nullable `?*` attach → `void`), `hostCommandForLiveness`, `tickOnce` (→`void`), `tickAdvance` (→`u32` substep count), `pushAudioEvents`. 14 asserts / 9+ fns.
- **Used by:** The subsystem spine — `engine.zig`, `engine/frame_loop.zig`, `net/{reconcile,server,baseline_ring,net_test}.zig`, `ai/bot.zig`, `bot_soak.zig`, `bench/soak_peer.zig`, `audio/sounds.zig`, `geom/bot_proxy.zig`, plus every `sim/systems/*` module. Hot symbols: `SimState`, `tickOnce`, `tickAdvance`.
- **Cleanup:**
  - [x] (rule 5, M) `tickOnce` spans 260 lines (L592-851) but is only **66 executable lines** (179 comment, 15 blank) — under the 70-line code ceiling, yet the comment-dense block defeats the scannability rule 5 protects. Extract the host death-freeze + `host_may_fire` preamble (`host_alive`/`host_cmd`/`host_capsules` setup) into a helper to shrink the span. — Done: extracted the `host_may_fire` gate + capsule pack into `packHostFireCapsules`, moving the dense comment block out and shrinking the `tickOnce` span.
  - [ ] (rule 2/4, **critical path — passes**) `tickOnce` and `tickAdvance` are allocation-free: the only per-tick scratch is the stack `host_capsules: [MAX_HIT_CAPSULES]CapsuleTarget = undefined`, and every delegate (`respawn`/`peer_input`/`movement`/`snapshot_write`/`lagcomp`) is allocation-free too. No `append`/`create`/`alloc` is reachable from a tick.
  - Tests already split to `tick_test.zig` (rule 24 — header documents it). `dt` bounds asserted (`> 0`, `<= period * MAX_SUBSTEPS`), substep cap from `limits.zig`, nullable attaches enforce a both-or-neither `(ctx, lookup)` invariant. Solid.
- **Status:** CLEANED

## `sim/health.zig` (680 lines, rank 3)

- **Does:** Tracks shields and body health in one pool per player. A headshot is lethal after shields break; damage delays regeneration. Also records death ticks and respawn timing. The snapshot still carries one `health: u16` per player.
- **Interface:** consts `SHIELD_HP`/`BODY_HP`/`MAX_HP`/`DAMAGE_PER_HIT`/`REGEN_DELAY_TICKS`/`REGEN_INTERVAL_TICKS`/`RESPAWN_DELAY_TICKS`/`BOT_RESPAWN_DELAY_TICKS`/`HEALTH_TABLE_SIZE`/`HOST_INDEX`, `DamageOutcome` enum, `HealthState` struct (size-bounded 486..512, L252-253). pub fns `healthInitInPlace`, `applyDamage` (→`DamageOutcome`), `headshotDamage`, `regenerate`, `isRespawnReady` (→`bool`), `isRespawnReadyWithDelay`, `isAlive` (`pub inline` →`bool`), `completeRespawn`, `healthResetSlot`; private `healthIndexForId`. 33 asserts / 6 fns — densest in the dir.
- **Used by:** Imported as `vitals` by `sim/tick.zig`, `sim/systems/{damage,respawn,peer_input}.zig`, `engine.zig`, `engine/{frame_loop,diagnostics}.zig`, `bench/soak_peer.zig`. Hot symbols: `isAlive`, `applyDamage`, `HOST_INDEX`, `HealthState`.
- **Cleanup:**
  - [x] (rule 16, S) Header cites "Phase 8 Pass 8.7.10" — verify the phase label is still live against `PLAN.md §7`; refresh if the phase has closed. — Done: verified against `PLAN.md §7` — Phase 8 (Networking + lag compensation) is the live phase; the label is current, no change needed.
  - [ ] (rule 10, S) `isRespawnReady` is a thin forwarder to `isRespawnReadyWithDelay` — fine, but watch the pair doesn't grow a third variant; the two-fn shape is at its useful limit.
  - Strengths: `vitals` is the exact rule-9 example alias (`health.zig` → `vitals`); dense asserts; `HEALTH_TABLE_SIZE`/`HOST_INDEX` derived from `limits.zig`; `u16` HP is the right wire-opaque width (rule 15); `DamageOutcome` states the negative space positively (rule 11).
- **Status:** CLEANED

## `sim/broadphase.zig` (614 lines, rank 3)

- **Does:** Sweep-and-prune broadphase on the X axis — the path that meets the Phase-4 budget gate ("4096 entities in < 1 ms"). The N² version in `physics.zig` is intentionally kept as the oracle the SAP tests diff against.
- **Interface:** `Endpoint` (`extern struct`, 8 B, size/align pinned L128-132), `Scratch` (~80 KB heap working set, size-bounded L195-199, `pub noinline initInPlace` with byte-`@memset`). pub fn `aabb_overlap_count_sap` (→`u32`); private `packEndpoints`/`sweepActivePairs`/encode/decode leaves. 18 asserts / 4 fns.
- **Used by:** No production sim caller — `aabb_overlap_count_sap` is consumed only by `parallel_for_bench.zig` (L626) and the `main.zig` test aggregator; the sim tick uses neither SAP nor N² yet. The header itself states the bench owns the `Scratch`.
- **Cleanup:**
  - [ ] (rule 1/10, note) Bench/oracle-only today (no sim consumer). Per the deletion policy it is **not** dead — it is the named Phase-4 budget-gate path and has a real bench consumer — but if the sim never adopts SAP it remains speculative scaffolding; re-confirm at the next sim-integration pass.
  - Strengths: `Scratch` heap-sized per rule 14 with field-by-field `@memset` init (rule 13), `count <= MAX_ENTITIES` and `endpoints.len >= 2 * count` are split paired asserts (rule 3/11), primitive-arg hot loops with no `self` (rule 20), `Endpoint` wire shape pinned so the `index_and_kind` high-bit encoding can't silently shift.
- **Status:** CLEANED

## `sim/peer_players.zig` (602 lines, rank 3)

- **Does:** Holds one `Player` capsule per net connection slot plus a cached "last seen input," so a single dropped UDP packet doesn't freeze a peer mid-stride. Sim's tick loop walks the active slots after the local player update; the input lookup is delegated to a callback the engine wires to the net layer in server mode.
- **Interface:** `PeerSlotState` enum, `PeerPlayers` struct (size-bounded 3872..8K, L193-196). pub fns `peerPlayersInitInPlace`, `peerActivate`, `peerDeactivate`, `peerCount` (→`u32`), `peerSpawnForSlot` (→anonymous `struct { xy: Vec3, yaw: f32 }`). 19 asserts / 5 fns.
- **Used by:** Imported as `peers` by `sim/tick.zig`, `sim/systems/{peer_input,lagcomp,snapshot_write,respawn}.zig`, `ai/bot.zig`, `engine.zig`, `engine/{frame_loop,diagnostics}.zig`, `bench/soak_peer.zig`. Hot symbols: `PeerPlayers`, `peerActivate`, `PeerSlotState`.
- **Cleanup:**
  - [ ] (rule 9/10, S) `peerSpawnForSlot` returns an inline anonymous `struct { xy, yaw }` — a named `Spawn` struct would read better at call sites and compose in docs (rule 9: nouns compose). Low cost. — deferred: `grep -rn peerSpawnForSlot src` shows production callers outside `src/sim/` (`bench/soak_peer.zig`, `engine/frame_loop.zig`); per task policy, skip rather than edit other dirs.
  - Strengths: `peers` plural-instance alias against the `peer_players` module is the rule-9 singular-module / plural-instance split; `active`/`inactive` lifecycle mirrors the transport state machine; size pinned; `MAX_NET_PLAYERS` caps every walk.
- **Status:** CLEANED

## `sim/input_history.zig` (513 lines, rank 3)

- **Does:** Client-side, tick-keyed ring of `(FrameCommand, predicted Player)` pairs — one per advanced sim tick — that `net/reconcile.zig` consumes to detect prediction divergence and replay forward after an authoritative snapshot. Sized `INPUT_RING_TICKS_PER_PEER = 64` slots.
- **Interface:** `HistorySlot` (`extern struct`, 112 B, size/align pinned L126-128), `InputHistory` struct (size-bounded 7168..8K, L180-184), `RecordOutcome` enum, `INPUT_HISTORY_MASK`. pub fns `inputHistoryInitInPlace`, `inputHistoryRecord` (→`RecordOutcome`), `inputHistoryLookup`. 13 asserts / 6 fns.
- **Used by:** Imported as **`input_log`** by `sim/tick.zig` (`simAttachInputHistory`) and `bench/soak_peer.zig`, but as **`input_history`** by `net/reconcile.zig`, `net/net_test.zig`, and `net/client.zig`.
- **Cleanup:**
  - [ ] (rule 9, S) **Binding overload / naming drift** — the same module is aliased `input_log` in sim and `input_history` in net. Rule 9 ("don't overload names"): standardise on one. `input_log` is the cleaner choice since `input_history` shadows the `SimState.input_history` field at sim call sites (the exact collision rule 9 warns about). — deferred: the `input_log`↔`input_history` rename touches `net/` (outside the `src/sim/` scope).
  - [ ] (rule 2, note) `create`/`destroy` are confined to a test helper with an explicit allocator; `record`/`lookup` are allocation-free. Compliant.
  - Strengths: `MASK = cap - 1` power-of-two ring (off-by-one disciplined, rule 18), `HistorySlot`/`InputHistory` sizes pinned, `RecordOutcome` enum states the sentinel-tick case positively (rule 11).
- **Status:** CLEANED

## `sim/replay.zig` (508 lines, rank 3)

- **Does:** The determinism witness (PLAN decision 11) — `runReplay` builds `MAX_ENTITIES` into the moving-collidable archetype from a fixed seed, drives `tickOnce` through `REPLAY_TICKS = 7680` (1 min @ 128 Hz) twice, hashes per-tick world + published-snapshot state, and asserts byte-identical results across the two runs.
- **Interface:** consts `REPLAY_TICKS`/`REPLAY_ENTITIES`/`REPLAY_SEED`, `ReplayCapture` struct. pub fn `runReplay`. 5 asserts / 7 fns (several are hash/capture helpers).
- **Used by:** No production or bench caller — `runReplay` is reached only by `replay.zig`'s own in-file test (L368); every other reference is a doc comment (`parallel_for_bench.zig`, `audio/{synth,event_ring,mixer}.zig`) plus the `main.zig` test aggregator. It is the Phase-4 gate, run at `zig build test`.
- **Cleanup:**
  - [ ] (rule 1/10, note) Production-caller-free; under the deletion policy this is the rare "the test _is_ the deliverable" case — a determinism gate whose value is the assertion itself — so keep it. But its sole driver is its own in-file test (no bench/CI harness invokes `runReplay` beyond `zig build test`); annotate so a future reader doesn't mistake it for a live library.
  - [x] (rule 3, S) Lowest assert density in the directory (5 / 7 fns). The hash/capture helpers could assert tick monotonicity and a non-zero entity count (rule 11) to fail visibly if the harness is mis-seeded. — Done: `runReplay`'s loop now asserts per-tick `published_tick == t` lockstep; `fingerprintTick` asserts the seeded entity count is present; `hashChunkCallback` / `hashComponentSection` assert the chunk + component-id caps.
  - [x] (rule 16, S) Header reads "Phase 4 Pass 3 gate" — confirm the phase label is still current. — Done: verified against `PLAN.md §7` — Phase 4 (ECS + simulation; the determinism replay is the Phase-4 deliverable of decision 11) is the live phase; the label is current, no change needed.
  - Strengths: caps from `limits.zig` (`MAX_ENTITIES`), fixed seed + tick budget, deterministic by construction.
- **Status:** CLEANED

## `sim/physics.zig` (413 lines, rank 3)

- **Does:** Four primitive-pointer hot loops with no `self` — `integrate_motion` (position += velocity·dt), `integrate_aabbs` (world-space min/max += velocity·dt), `aabb_overlap_count` (N² broadphase oracle), and the sharded `aabb_overlap_count_range`.
- **Interface:** pub fns `integrate_motion`, `integrate_aabbs` (both `[*]`-arg, →`void`), `aabb_overlap_count`, `aabb_overlap_count_range` (→`u32`); private `inline aabbsOverlap`. 7 asserts / 4 fns.
- **Used by:** `integrate_motion`/`integrate_aabbs` run on the tick path via `sim/systems/movement.zig`; the overlap counts are the oracle/bench surface used by `parallel_for_bench.zig`, `sim/broadphase.zig` (as the diff target), and the `main.zig` aggregator.
- **Cleanup:**
  - [x] (rule 3, S) The integration loops assert `dt >= 0` + `isFinite(dt)` but not `count <= ENTITIES_PER_CHUNK`; a paired cap assert would catch a bad count before the SoA walk (rule 11) and pair with the writer in `movement.integrateChunk`. — Done: added `assert(count <= limits.ENTITIES_PER_CHUNK)` to `integrate_motion` and `integrate_aabbs`.
  - [ ] (rule 10, note) `aabb_overlap_count`/`_range` are oracle/bench-only (the sim integrates motion but doesn't yet call either broadphase); the header justifies keeping them as the SAP oracle. Keep.
  - Strengths: exemplary rule-20 hot-loop extraction (primitive args, no `self`, `@Vector(4,f32)` so ReleaseFast emits a single FMLA), `u32` counts (rule 15), `i_first <= i_last <= count` split asserts on the sharded variant.
- **Status:** CLEANED

## `sim/decal_ring.zig` (289 lines, rank 3)

- **Does:** Fixed-cap decal ring (`MAX_DECALS = 512`). `weapons.update` pushes one decal per impacting shot; the snapshot writer copies the live decals out oldest-first into `WorldSnapshot.decals[]` for the FX pass. Decals outlive the per-tick snapshot, hence the separate ring.
- **Interface:** `DecalRing` struct (~24 KB, size-bounded L73-75). pub fns `initInPlace` (`noinline`, out-pointer), `push` (→`void`), `liveCount` (→`u32`), `clear` (→`void`), `copyLive` (→`u32`). 9 asserts / 5 fns.
- **Used by:** Imported as `decal` by `sim/weapons.zig` (push), `sim/systems/snapshot_write.zig` (copyLive), `engine.zig`, `bench/soak_peer.zig`. Hot symbols: `DecalRing`, `push`, `copyLive`.
- **Cleanup:**
  - This is the canonical rule-9 example, correct as written: `decal_ring.zig` imported as `decal`, instances spelled `decals: *decal.DecalRing` (singular module / plural instance). No naming drift, no `_mod` suffix.
  - Strengths: `MAX_DECALS` cap from `limits.zig`; off-by-one is explicit and labelled — `start = (head + cap - count) % cap` with `index`/`count`/`size` called out per rule 18; `push` has paired entry/exit asserts; `copyLive` post-asserts `written == n`. A model ring.
- **Status:** CLEANED

## `sim/hit_spark_ring.zig` (265 lines, rank 3)

- **Does:** Fixed-cap hit-spark ring (`MAX_HIT_SPARKS = 64`) — the body/head-hit FX complement to `decal_ring`. `weapons.update` pushes one spark when a shot resolves to a `.capsule` hit; the snapshot writer copies live sparks into `WorldSnapshot.hit_sparks[]` for the FX pass to fade.
- **Interface:** `HitSparkRing` struct (size-bounded 2K..8K, L83-84). pub fns `initInPlace`, `push` (→`void`), `liveCount` (→`u32`), `clear` (→`void`), `copyLive` (→`u32`). 9 asserts / 5 fns — byte-for-byte the `decal_ring` shape.
- **Used by:** Imported as `hit_spark` by `sim/weapons.zig` (push) and `engine.zig` (owns the buffer, attaches via `simAttachHitSparkRing`). Hot symbols: `HitSparkRing`, `push`.
- **Cleanup:**
  - [ ] (rule 1/10, S) Copy-paste triplet with `decal_ring`/`tracer_ring` — identical struct shape and four-method surface differing only in the snapshot POD type and cap. A generic `Ring(T, cap)` leaf would remove ~2× duplication, but the explicit per-type code keeps the wire POD concrete and the caps grep-able; acceptable triage, flag for a future consolidation pass. — deferred: ring consolidation (`Ring(T,cap)`) deliberately triaged; no action this pass.
  - Strengths: `hit_spark`/`HitSparkRing`/`hit_sparks` rule-9 naming; `MAX_HIT_SPARKS` cap; off-by-one parity with `decal_ring`.
- **Status:** CLEANED

## `sim/tracer_ring.zig` (264 lines, rank 3)

- **Does:** Fixed-cap tracer ring (`MAX_TRACERS = 128`). Every fired shot pushes one tracer; the FX pass reads live tracers from `WorldSnapshot.tracers[]` and fades them over ~3 ticks (≈23 ms). The ring keeps every emitted tracer until it saturates, then overwrites oldest-first.
- **Interface:** `TracerRing` struct (size-bounded 4K..16K, L82-83). pub fns `initInPlace`, `push` (→`void`), `liveCount` (→`u32`), `clear` (→`void`), `copyLive` (→`u32`). 9 asserts / 5 fns.
- **Used by:** Imported as `tracer` by `sim/weapons.zig` (push), `sim/systems/snapshot_write.zig` (copyLive), `engine.zig`, `bench/soak_peer.zig`. Hot symbols: `TracerRing`, `push`, `copyLive`.
- **Cleanup:**
  - [ ] (rule 1/10, S) Third member of the identical ring triplet (see `hit_spark_ring`) — same `Ring(T, cap)` extraction note. — deferred: ring consolidation (`Ring(T,cap)`) deliberately triaged; no action this pass.
  - Strengths: `tracer`/`TracerRing`/`tracers` rule-9 naming; `MAX_TRACERS` cap from `limits.zig`; off-by-one parity with `decal_ring`; primitive-by-value `push`.
- **Status:** CLEANED

## `sim/components.zig` (190 lines, rank 3)

- **Does:** The v1 ECS component set for the Phase-4 budget gate — re-exports `Transform`/`Velocity` PODs from `core/transform.zig`, defines `BoxBounds`, and provides id registration + archetype-mask helpers.
- **Interface:** `Transform`/`Velocity` (re-exports), `BoxBounds` (`extern struct`, 32 B/align 16, pinned L81-82), `Ids` struct. pub fns `register` (→`Ids`), `movingCollidableMask` (→`ComponentMask`), `staticCollidableMask`. 4 asserts / 3 fns.
- **Used by:** Imported as `components` by `sim/systems/movement.zig`, `sim/physics.zig`, `parallel_for_bench.zig`, `engine.zig`, `bench/soak_peer.zig`; `core/transform.zig` is the POD source.
- **Cleanup:**
  - [ ] (rule 1/10, S) Re-export shim for `Transform`/`Velocity` — a smell the rule-9/10 lens flags, but justified: it co-locates the v1 component set + masks while the PODs live in `core/` to avoid a `sim → core` layering inversion. Keep + annotated.
  - [x] (rule 16, S) Header says "Phase 7 will add `Health`, `Owner`, `Weapon` … as components," but `Health`/`Weapon` shipped as standalone non-component modules (`sim/health.zig`, `sim/weapons.zig`). Update the forward-looking note so it doesn't promise an ECS shape that didn't happen. — Done: header now records that `Health`/`Weapon` shipped as standalone per-slot modules keyed by player/connection slot, not ECS components.
  - [x] (rule 3, S) `register` + the two mask helpers carry only 4 asserts / 3 fns; `register` could assert the returned ids are distinct and `< MAX_COMPONENT_TYPES` (rule 11). — Done: `register` now asserts the three ids are pairwise-distinct and each `< limits.MAX_COMPONENT_TYPES`.
  - Strengths: `BoxBounds` size/align pinned; masks derived from the archetype ids.
- **Status:** CLEANED

## `sim/systems/lagcomp.zig` (311 lines, rank 3)

- **Does:** Builds the `CapsuleTarget` arrays a fire is hit-tested against. `buildLagcompCapsules` resolves a peer's rewound fire via `player_history` and the firer's reported `view_tick` (falling back to live capsules offline/bots); `packLivePeerCapsules` builds the host's live-fire targets.
- **Interface:** pub fns `buildLagcompCapsules` (→`u32`, 38 lines) and `packLivePeerCapsules` (→`u32`); private leaves `packLiveCapsulesForPeerFirer`, `packCapsulesFromSlot`, etc. 11 asserts / 5 fns.
- **Used by:** Imported by `sim/tick.zig` (host fire) and `sim/systems/peer_input.zig` (peer fire); referenced by `weapons`/`figure` docs.
- **Cleanup:**
  - [x] (rule 16, S) Header cited "Architecture Cleanup item 3" (shared by all six `systems/` headers + `tick.zig`). Done: `docs/ARCHITECTURE_CLEANUP.md` shipped its work and was deleted, so the dead (Architecture Cleanup item N) tags were stripped from every `systems/*` header and `tick.zig`; the prose is self-standing. Closed under cross-cutting finding 6.
  - Strengths: `buildLagcompCapsules` is 38 lines, decomposed into private leaves (rule 5) with the count self-documented in the header; `firer_slot < MAX_NET_PLAYERS` + active-state preconditions; the `out` array is `MAX_HIT_CAPSULES`-capped; the no-history fallback is stated in positive form (rule 11: "no history means live targets").
- **Status:** CLEANED

## `sim/systems/snapshot_write.zig` (284 lines, rank 3)

- **Does:** The per-tick snapshot writeback extracted from `tick.zig` — packs the local player + every active peer (plus live decals + tracers) into a claimed `WorldSnapshot` buffer. `tickOnce` claims/publishes the buffer; this module only fills it.
- **Interface:** pub fn `writeSnapshot` (→`void`); private leaves `writePlayers` (61 lines), and the decal/tracer copy helpers. 7 asserts / 7 fns.
- **Used by:** `sim/tick.zig` only.
- **Cleanup:**
  - [ ] (rule 5, S) Private `writePlayers` is 61 lines (L165) — under 70 but the largest leaf; watch it on the next `PlayerSnapshot` field addition.
  - [x] (rule 3, S) 7 asserts / 7 fns ≈ 1/fn — some pack leaves sit under the 2/fn bar; add `count <= cap` asserts on each so they pair with the reader in `net/snapshot_delta.zig` (rule 11). — Done: `writePlayerZero` asserts `player_count == 1` and `<= MAX_PLAYERS`; `writePeerSnapshotSlot` asserts `hp <= MAX_HP` + finite pose.
  - Buffer-bleed (rule 21) is handled deliberately and documented (L60-66): the producer **intentionally** leaves the trailing arrays past `[0..count)` un-zeroed because the contract is "indices `[0..count)` valid, rest don't-care" and the delta encoder reads only `0..count`; `_pad*` fields are zero-initialised at construction. A justified triage, not a bleed.
  - Strengths: deterministic ascending peer append (PLAN decision 11 / rule 11), `u32` counts.
- **Status:** CLEANED

## `sim/systems/peer_input.zig` (212 lines, rank 3)

- **Does:** The per-tick walk extracted from `tick.zig` that advances every active peer from its looked-up (or carried-forward) input, fires its weapon against the shared rings, and applies any resulting damage. The most coupled of the sim systems.
- **Interface:** pub fn `applyPeerInputs` (→`void`); private `applyOnePeerInput` (140 lines). 5 asserts / 2 fns.
- **Used by:** `sim/tick.zig` only (once per tick, after the local player update, before ECS integration).
- **Cleanup:**
  - [x] (rule 5, M) Private `applyOnePeerInput` is 140 lines (L73) — 2× the limit; the header itself flags it as the most-coupled system. Keep the per-slot control flow in the parent and extract the lag-comp capsule build, the weapon-fire, and the damage-apply stages into leaves. — Done: extracted `buildPeerFireCapsules` / `firePeerWeapon` / `applyPeerHit` leaves; the parent is now a flat per-slot dispatch.
  - [x] (rule 3, M) 5 asserts across 2 fns, concentrated in `applyPeerInputs` — `applyOnePeerInput` dereferences peer handles; assert the slot is `.active` and the firer id is alive before deref (rule 3/11) at the top of the long body. — Done: each extracted leaf asserts `slot < MAX_NET_PLAYERS` and `pp.state[slot] == .active` (the damage leaf asserts `slot < PLAYER_ID_HOST`) before dereferencing peer handles.
  - [x] (rule 16, S) "Architecture Cleanup item 3" doc-drift (shared, all six systems headers). Done: the dead (Architecture Cleanup item N) tag was stripped from this header. Closed under cross-cutting finding 6.
  - Strengths: carry-forward `last_input_cmd` on a one-tick UDP drop; input bounded by the lookup ring's cap.
- **Status:** CLEANED

## `sim/systems/respawn.zig` (111 lines, rank 3)

- **Does:** The top-of-tick walk extracted from `tick.zig` that revives every dead slot whose death-tick + delay has elapsed; called _first_ each tick so this tick's input applies to the freshly-respawned pose. Two leaves reset a peer slot or the host. A network client skips the walk; `adoptOwnPlayer` puts the server's word on its health, grenades and rounds into its sim instead. On a server `admitPeer` and `retirePeer` bring people into the match and out of it, and `benchHost` keeps an unplayed host out.
- **Interface:** pub fn `applyRespawns` (→`void`); private `resetPeerSlot`/`resetHost`. 5 asserts / 3 fns.
- **Used by:** `sim/tick.zig` only.
- **Cleanup:**
  - [x] (rule 16, S) "Architecture Cleanup item 3" doc-drift (shared, all six systems headers). Done: the dead (Architecture Cleanup item N) tag was stripped from this header. Closed under cross-cutting finding 6.
  - Strengths: walks the `HEALTH_TABLE_SIZE`-capped table; gated on `isRespawnReady`; deterministic round-robin spawn picker keyed by `respawn_count[slot]` (rule 11 positive ordering); well-asserted for its size (5 / 3 clears the 2/fn bar).
- **Status:** CLEANED

## `sim/systems/melee.zig` (rank 3)

- **Does:** Decides who a melee swing hits. A hit strips a whole shield, or kills if none is left. The swing and its dash live in `game/player.zig`, because clients predict them.
- **Interface:** `resolve`, `reaches`, `damageTo`, `REACH_M`.
- **Used by:** `sim/tick.zig`; the duels and bots use `reaches`, `damageTo` and `REACH_M`.

## `sim/systems/grenade.zig` (rank 3)

- **Does:** Throws, bounces and sets off grenades, and decides who a blast hurts. Walls block it and teammates are safe, but the thrower is not. A client shows its own throws and those the server reports, and hurts nobody.
- **Interface:** `Grenades`, `Throw`, `ThrowLog`, `handle`, `showThrow` (a client flies another player's throw), `step`, `harmTo`, `copyLive`, `adoptCount` (a client takes the server's count, which travels in `PlayerSnapshot.flags`), `BLAST_RADIUS_M`, `BURST_TICKS`.
- **Used by:** `sim/tick.zig`, `sim/systems/peer_input.zig`, `sim/systems/snapshot_write.zig`, `gfx/fx.zig`, `engine/frame_loop.zig` and VOPR.

## `sim/combat_log.zig` (rank 3)

- **Does:** Keeps the last 256 hits for the HUD. Nothing in the simulation reads it.
- **Interface:** `CombatLog` (`push`, `next`), `Hit`, `Kind`.
- **Used by:** `sim/systems/damage.zig` writes it; `gfx/combat_hud.zig` reads it.

## `sim/systems/damage.zig` (rank 3)

- **Does:** Every hit ends in `strike`, whether bullet, melee or blast: it applies damage, records the hit and scores a kill in the live phase. `applyDamageFromCapsuleHit` turns a resolved `.capsule` shot into an HP deduction — `.head` → `headshotDamage` (lethal once shields are down), `.body` → `DAMAGE_PER_HIT` — on the target's health-table slot. Called from both the host (`tickOnce`) and peer (`peer_input`) fire paths.
- **Interface:** `applyDamageFromCapsuleHit`, `strike`, `playerOf`, `weaponOf`, `fighterId`, `play`, `confirmHostHit`.
- **Used by:** `sim/tick.zig` (host fire) and `sim/systems/peer_input.zig` (peer fire).
- **Cleanup:**
  - [x] (rule 16, S) "Architecture Cleanup item 3" doc-drift (shared, all six systems headers). Done: the dead (Architecture Cleanup item N) tag was stripped from this header. Closed under cross-cutting finding 6.
  - A model small system: dense for its size (asserts capsule id `!= HIT_ID_NONE`, `<= 0xFF`, and `target_id != firer_id` for the self-hit guard), the region switch is total over `HitRegion` so a future `.limb` lights up (rule 11), early-return on a non-`.capsule` miss, and the `u64`→`u32` tick truncation is explicit for the wire (rule 15).
- **Status:** CLEANED

## `sim/systems/movement.zig` (67 lines, rank 3)

- **Does:** The per-tick physics dispatch extracted from `tick.zig` — scans every moving-collidable archetype and integrates motion + AABBs via the `physics.zig` hot loops. A true leaf: it takes primitive args (`world`, `ids`, `dt`), not `*SimState`, so it has no upward dependency on the tick driver (rule 20).
- **Interface:** pub fn `integrateMovingCollidables` (→`void`); private `integrateChunk` + `IntegrateCtx`. 1 assert / 2 fns.
- **Used by:** `sim/tick.zig` only.
- **Cleanup:**
  - [x] (rule 3, M) **Lowest assert density in the subsystem** — 1 assert across 2 fns. `integrateMovingCollidables` has none on its archetype scan; assert `world.archetype_count <= MAX_ARCHETYPES` and `required != 0` before the loop (rule 11), and `integrateChunk` asserts `entity_count <= cap` but not that the resolved SoA bases are non-null before handing them to the hot loops (rule 3 paired write/read). — Done: `integrateMovingCollidables` asserts `required != 0` + `archetype_count <= MAX_ARCHETYPES` before the scan; `integrateChunk` asserts the three resolved SoA bases are non-null (`@intFromPtr(...) != 0`) before the hot loops.
  - [x] (rule 16, S) "Architecture Cleanup item 3" doc-drift (shared, all six systems headers). Done: the dead (Architecture Cleanup item N) tag was stripped from this header. Closed under cross-cutting finding 6.
  - Strengths: a clean rule-20 leaf (primitive args, no upward tick dependency); archetype scan bounded by `MAX_ARCHETYPES`; inclusion-mask test admits future super-set archetypes.
- **Status:** CLEANED
