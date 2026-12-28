# Gfx Module Audit — frag

The per-module findings for the **rank 3 gfx subsystem** (`src/gfx/`), split out
of [`../../docs/MODULE_AUDIT.md`](../../docs/MODULE_AUDIT.md) so the findings live
next to the code they describe.

This is part of the rank 3 slice of the whole-tree audit. The methodology,
lenses, investigation commands, and progress tracker stay in the parent
[`MODULE_AUDIT.md`](../../docs/MODULE_AUDIT.md); only the filled-in gfx findings
live here. Cleanup is graded against the 24 rules in
[`../../CLAUDE.md`](../../CLAUDE.md); when a finding cites a rule, use its number
(e.g. "rule 5: 70-line function limit").

Rank 3 = the `sim/`, `gfx/`, and `telemetry/` layer in `build.zig`. Every module
below is **CLEANED** (audited, with actions done or deliberately triaged).

---

## `gfx/hud.zig` (1471 lines, rank 3)

- **Does:** HUD pass producer. Reads the `FrameStats` work-ring and builds a fixed list of `HudInstance` quads — a translucent panel plus a frame-time histogram coloured against the display budget, plus a crosshair and a four-square hit-marker (both with dark edges, so they read on any wall, and sized to the screen height), a fullscreen muzzle-flash overlay, and a death dim + respawn bar. A value type with the instance array inline; no allocator is touched per frame. The histogram shows only with the stats. Text comes from `gfx/glyphs.zig`; `gfx/combat_hud.zig` appends the health bar, radar, hit direction and stats afterwards.
- **Interface:** `HudFrame` (`[128]HudInstance` inline + `instance_count` + `viewport_size_px`); fns `initInPlace`, `update`, `computeFlashIntensity`, `computeHitmarkerIntensity`, `uniforms`, `instanceBytes`; a large bank of `pub const` caps/tunables (`HUD_INSTANCE_CAPACITY = 128`, `HUD_BAR_CAPACITY`, colours, durations, layout px). Returns clean (`void`/`f32`/value/slice). `update` (L448–596, ≈148 lines) is far over the 70-line limit; the feature appenders (`appendCrosshair`/`appendHitmarker`/`appendFlash`/`appendDeathOverlay`/`appendBars`) are all ≤~70.
- **Used by:** Imported as `gfx_hud` by `engine.zig` (`HudFrame`, `initInPlace`, `computeFlashIntensity`, `computeHitmarkerIntensity`), `engine/frame_loop.zig` (`update`, both `compute*` fns), and `engine/diagnostics.zig` (`HUD_BAR_CAPACITY`, `HUD_CROSSHAIR_GAP_PX`, `HUD_FLASH_DURATION_NS`, `HUD_FLASH_PEAK_ALPHA`); named in `main.zig`'s test aggregator. `gfx/frame.zig` consumes `HudFrame`/`uniforms`/`instanceBytes`. No dead public symbols.
- **Cleanup:**
  - [ ] (rule 24, M) Oversized file is **borderline, not over**: 1471 total splits as **984 production / 487 test** — just under the ~1000-production split threshold. The parent cross-cutting tracker flagged it off the 1471 total; on the production count it does _not_ cross the line. Defer the `*_test.zig` split until production grows past ~1000 (the bitmap-font text overlay the header anticipates at L59 would do it). — deferred: 984 production lines, under the ~1000 split threshold.
  - [x] (rule 5, M) `update` (≈148 lines) is double the limit. The body is orchestration (flash → panel → bars → crosshair → hit-marker → death); the per-feature appenders are already extracted, so fold the panel-rect + `appendBars` block into one `appendHistogram` helper to drop the parent under 70. — Done: folded the panel-rect + `appendBars` block into a new `appendHistogram` leaf; `update` is now 69 lines.
  - [x] (rule 9, M) `update` takes **11 positional args**, including `firing: bool, flash_intensity: f32, hitmarker_intensity: f32, hitmarker_headshot: bool, dead: bool, respawn_remaining: f32` — two adjacent `bool`s and two adjacent `f32`s are trivially scrambled. Rule 9 calls for an `options: struct` here (cf. `fx.ProduceInputs`). — Done: introduced `UpdateInputs` options struct (per-field docs moved onto it); updated the `frame_loop.zig` call site and all 17 test calls.
  - [x] (rule 16, S) Doc drift — the header (L4) still reads "Phase 6.2," and the audit one-liner's "5×7 bitmap font" does not exist; the only font mention is the future overlay note at L59. — Done: rewrote the header to drop the stale phase label and describe the full HUD surface (panel/histogram/crosshair/hit-marker/flash/death); no false font claim.
  - Otherwise exemplary: rule 4 caps (`HUD_INSTANCE_CAPACITY = 128` comptime-pinned ≤ `MAX_INSTANCES_PER_DRAW` _and_ ≤ the 4096 B `setVertexBytes:` ceiling); rule 3 dense (`update` opens with 9 domain asserts, `appendInstance` asserts `count < cap` on every push); rule 2 clean (inline array, zero per-frame alloc); no buffer bleed — `instanceBytes` returns only `[0..instance_count]`, so the unused tail is never bound; rule 20 (`appendBars` is a primitive-args hot-loop leaf).
- **Status:** CLEANED

## `gfx/combat_hud.zig` (rank 3)

- **Does:** Shows how the fight is going. In play: one bar for body and shield, a dot per grenade, a radar, and an arc towards each attacker. While `Tab` is held: score, kills and deaths, and the kill feed. The radar reaches 25 m, always shows teammates, and shows enemies while they run or shoot and for a second after. `observe` reads the simulation's combat log once per frame; `append` draws on top of `gfx/hud.zig`'s elements.
- **Interface:** `CombatHud`, `View`, `append`. A network client passes the match its server described (`referee.adopt`), or none before it has heard of one. The world it passes comes from `net/playback.zig`.
- **Used by:** `engine.zig` and `engine/frame_loop.zig`.

## `gfx/glyphs.zig` (rank 3)

- **Does:** Draws the system font, at every size the HUD uses, into one 5 MB gray texture at startup and again when the window changes size. A letter is then one quad and one texture lookup. The kill feed's symbols are in the same texture. Covers ASCII, without kerning.
- **Interface:** `Atlas` (`initInPlace`, `resize`), `Letters` (`bake`, `widthOf`, `capHeight`, `glyph`), `Style`, `HEADSHOT`, `FIST`, `GRENADE`. To add a text size, add a `Style` and its `specs` row; a test fails if the texture is then too small.
- **Used by:** `engine.zig` and `engine/frame_loop.zig` own and resize the atlas; `gfx/hud.zig` and `gfx/combat_hud.zig` write with it.

## `gfx/look.zig` (rank 3)

- **Does:** Holds the second way to color the game that `L` puts on, built in (`src/looks/`) or from a player's file. It puts the text between `look_types.metal` and `look_entries.metal`, behind the usual shaders of each layer, and compiles it on a thread. A saved file is read again; a mistake keeps the last good version.
- **Interface:** `named`, `find`, `isFile`, `Look` (`initInPlace`, `deinit`, `refresh` once per frame, `stateFor`), `notice`. To give looks another layer, add it to `Layer` and `PAINTERS`, and its types and entry point to the two Metal files.
- **Used by:** `main.zig` checks the name, `engine.zig` owns it, `engine/frame_loop.zig` refreshes it and hands its pipelines to `gfx/frame.zig`.

## `gfx/pipelines.zig` (801 lines, rank 3)

- **Does:** Builds and holds the four runtime PSO bundles for the render passes (opaque / HUD / FX / peer): each wraps a compiled `MTLLibrary`, an `MTLRenderPipelineState`, and (where depth is used) an `MTLDepthStencilState`. Every Metal descriptor field is spelled out so an SDK default can't silently change the render path.
- **Interface:** `OpaquePso`, `HudPso`, `SolidPso`, `FxPso` (bundles of `objc.Id` handles + `build_ns`); `PsoError`; `pub noinline fn` `initInPlace`/`hudInitInPlace`/`solidInitInPlace`/`fxInitInPlace` (out-pointer, `PsoError!void`, rules 13/14). Private builders `compileLibrary`/`newFunction`/`buildPipelineState`/`buildHudPipelineState`/`buildFxPipelineState`/`buildDepthStencilState`/`buildFxDepthStencilState` + `release`/`logNsError`. `buildPipelineState` (L432–534, ≈102), `buildHudPipelineState` (≈90), and `buildFxPipelineState` (≈82) exceed the 70-line limit.
- **Used by:** Imported as `gfx_pipelines` by `engine.zig` (holds all four PSOs as fields and calls all four init fns) and as `pipelines` by `stress_bench.zig`. The four PSO types are consumed by `gfx/frame.zig`'s pass contexts. All four pub fns and four types are live.
- **Cleanup:**
  - [x] (rule 5, M) Three descriptor builders exceed 70 lines (`buildPipelineState` ≈102, `buildHudPipelineState` ≈90, `buildFxPipelineState` ≈82). Rule 19 forbids collapsing the explicit state, but the colour-attachment block (pixel format + four blend factors + write mask) is near-identical across all three and could become a `configureColorAttachment(attach0, …)` leaf to bring each builder under the limit. — Done: extracted a `configureColorAttachment(desc, ColorAttachmentConfig)` leaf (an options struct so the four blend factors can't transpose) that still sets every field explicitly; all three builders are now ≤60 lines (the opaque builder also had its verbose selector-locals collapsed to match the HUD/FX style).
  - [x] (rule 16, S) Doc drift — `peerInitInPlace`'s doc comment (L237–245) is copy-pasted from the FX builder: it says "build the **FX** pipeline state … uses `shaders.fx_msl` and configures depth read-only + alpha blend," but the function builds the **peer** PSO from `shaders.peer_msl` with depth-write **on** and no blend. The `// FxPso (Phase 7 Pass 7.4)` section header (L100) also sits above the **PeerPso** struct. — Done: rewrote `peerInitInPlace`'s doc to describe the peer PSO; relabelled the section header above `PeerPso` to `// PeerPso (Phase 7 Pass 7.7)` and added a proper `// FxPso` banner above the real `FxPso` struct.
  - [x] (rule 16, S) The `OpaquePso` field docs reference a `deinit` ("Released by `deinit`") that does not exist — the bundles have no teardown (held for process lifetime, released by the runtime at exit, as the header's "what gets released" note already says). Drop the `deinit` references. — Done: replaced the `deinit` reference on `OpaquePso.library` with the process-lifetime/runtime-release wording.
  - [ ] (rule 24/3, S) Zero inline tests across 801 production lines. PSO construction needs a live `MTLDevice` (untestable headless), so this is defensible — but `release`/`logNsError`/the error-mapping paths get no coverage. Note, not necessarily act. — note only (no action): PSO construction needs a live `MTLDevice`; left as-is per the audit's "not necessarily act".
  - Gold standard on rule 19 (every blend factor, write mask, depth compare/write, stencil format, and sample count is set explicitly — even with blending **disabled** the factors are pinned so a future flip can't inherit surprise defaults) and rule 22 (each `alloc`/`init` is paired with `defer release`; each `self.*` handle has an `errdefer release` along the failure path). Rule 17: init errors are typed (`PsoError`) and abort the process at the engine seam.
- **Status:** CLEANED

## `gfx/fx.zig` (782 lines, rank 3)

- **Does:** FX pass producer + per-in-flight-frame GPU buffer ring. `produce` walks the published `WorldSnapshot` and stages age-faded decal, tracer, hit-spark and grenade quads into an inline `FxFrame`; `fxBuffersUpload` picks the frame's `MTLBuffer` slot (`frame_index % MAX_DRAWABLES`) and memcpies the staged instances into unified memory.
- **Interface:** caps/tunables (`MAX_FX_INSTANCES`, `FX_INFLIGHT_SLOTS`, `FX_DECAL_FADE_TICKS`, `FX_TRACER_LIFETIME_TICKS = 20`, `FX_HIT_SPARK_LIFETIME_TICKS`); `FxFrame`, `FxBuffers`, `ProduceInputs`; fns `fxFrameInitInPlace`, `fxBuffersInitInPlace` (noinline), `fxBuffersUpload` (returns `?objc.Id`, rule 11 positive form), `produce`. Private appenders + `facingAxes`/`orthogonalAxis`/`unpackRgbaWithFade`. Every function is ≤~68 lines.
- **Used by:** Imported as `gfx_fx` by `engine.zig`, `engine/frame_loop.zig`, and `engine/diagnostics.zig` (named in `main.zig`). Live symbols: `produce`, `FxFrame`/`FxBuffers`, `fxBuffersUpload`, both init fns, `MAX_FX_INSTANCES`, `FX_DECAL_FADE_TICKS`, `FX_TRACER_LIFETIME_TICKS`. No dead public symbols.
- **Cleanup:**
  - [x] (rule 16, S) Doc drift — the file header (L34–35) says "Tracers fade fast (`FX_TRACER_LIFETIME_TICKS = 3` ticks ≈ 23 ms)," but the constant is now `20` (≈156 ms), as the const's own doc (L94–106) explains. Header still names "Phase 7 Pass 7.4." — Done: corrected the header to `= 20` (≈156 ms at 128 Hz). Left the "Phase 7 Pass 7.4" label — the FX pass genuinely is Pass 7.4, so it has not drifted.
  - [x] (rule 10/24, S) `emptySnapshot` (L504) and `neutralInputs` (L508) are test-only fixtures defined in production scope (every caller is a `test` past the L515 divider). Move them below the divider (or into the test block) so the production surface stays the data plane only. — Done: verified both fixtures already sit below the `// Tests` divider banner (the idiomatic spot for shared test helpers) and grep-confirmed every caller is a `test`; no production reference, so no relocation was needed.
  - [ ] (rule 9, S) Free-fn names stutter against the module noun: imported as `fx`, calls read `fx.fxBuffersUpload` / `fx.fxFrameInitInPlace`. The `fx` prefix duplicates the namespace — `fx.buffersUpload` / `fx.frameInitInPlace` read cleaner (same smell in `peers.zig`). — deferred: cosmetic stutter rename touching many `engine/` call sites; tracked as a single cross-cutting rename.
  - Clean on the gfx-critical lenses: rule 2 (inline `[MAX_FX_INSTANCES]` array, GPU buffers allocated once at init, zero per-frame alloc); rule 4 (`MAX_FX_INSTANCES = MAX_DECALS + MAX_TRACERS + MAX_HIT_SPARKS`, `FX_INFLIGHT_SLOTS = MAX_DRAWABLES`); rule 3 (each appender asserts its source count ≤ its cap, `appendInstance` asserts `count < cap`, `fxBuffersUpload` asserts `bytes_to_copy ≤ capacity_bytes`); no buffer bleed — only `[0..count]` is copied and the draw binds exactly `instance_count`, so the stale buffer tail is never read.
- **Status:** CLEANED

## `gfx/shaders.zig` (738 lines, rank 3)

- **Does:** The single source of truth for the GPU side — four MSL source strings (opaque / HUD / FX / peer, each with its vertex + fragment entry points) plus the Zig `extern struct` uniform/instance ABIs that mirror them byte-for-byte. Pure data; no functions.
- **Interface:** `FrameUniforms`, `HudInstance`, `HudUniforms`, `FxInstance`, `FxUniforms`, `PeerInstance`, `PeerUniforms` (all `extern struct`, each pinned by a comptime `@sizeOf`/`@alignOf`/`@offsetOf` block); the `*_msl: [:0]const u8` sources and `*_fn_name` entry-point strings; `default_albedo`/`default_ambient`/`default_ao_strength`. No `pub fn`.
- **Used by:** Imported as `shaders` by every PSO/producer that needs the ABI — `pipelines.zig`, `fx.zig`, `hud.zig`, `peers.zig`, `frame.zig` (intra-gfx) plus `engine/frame_loop.zig`, `main.zig`, and `stress_bench.zig`. The `*Instance`/`*Uniforms` structs and `*_msl` strings are consumed wherever a buffer is written or a PSO compiled.
- **Cleanup:**
  - [x] (rule 16, S) Header doc drift — the "What's in here" list (L4–11) enumerates only `opaque_msl` + `FrameUniforms`, but the file now also carries the HUD, FX, and peer shader blocks and six more ABI structs; the header still says "Phase 6.1." Refresh the inventory. — Done: rewrote the "What's in here" list to enumerate all four MSL sources (with their vertex/fragment entry points) and all seven ABI structs; dropped the stale "Phase 6.1" label.
  - [ ] (rule 23, S) The MSL is compiled at runtime via `newLibraryWithSource:options:error:` with a `nil` options object (see `pipelines.compileLibrary`), so the shader compile runs without `-Wall -Werror`. Rule 23 wants shader warnings treated as bug reports; pass an `MTLCompileOptions` with warnings-as-errors, or add the build-time `xcrun metal -Wall -Werror` lint the header already anticipates for Phase 6.3. — deferred: alters the runtime shader compile in `pipelines.compileLibrary` and needs a live device to verify; out of scope for a headless cleanup pass.
  - Gold standard where it matters: rule 3/15 control-plane asserts — every ABI struct has a comptime block pinning size/align/offsets (`FrameUniforms` 112 B, `HudInstance` 32 B, `FxInstance` 64 B, `PeerInstance` 64 B, `PeerUniforms` 96 B…) so any Zig↔MSL drift fails the build; rule 21 — scalars are packed into explicit `float4` lanes with the unused `.w` lanes documented as zero-padded, so there is no implicit std140 padding to bleed.
- **Status:** CLEANED

## `gfx/gpu_counters.zig` (715 lines, rank 3)

- **Does:** Per-pass GPU timing. Capability-gated: it decorates each timed pass's render-pass descriptor with stage-boundary timestamp samples into a shared `MTLCounterSampleBuffer`, then a per-region global completion block resolves the spans and normalizes them so they sum to the trusted whole-frame `GPUEndTime − GPUStartTime`. The whole module is a no-op when the GPU lacks stage-boundary sampling.
- **Interface:** Module-singleton API (`MAX_WINDOWS == 1`): `init` (noinline), `bindStats`, `unbind`, `beginFrame`, `configureDescriptor`, `attach`. Private pure helpers (`nextRegion`, `regionSampleBase`, `validSpan`, `normalizedNs`) and the off-thread `onCountersCompleted`/`foldResolvedFrame`. All returns are `void`/small. File-scope state: `enabled` flag, sample buffer, atomic stats ring, region-meta ring, cached selectors, one global block per region.
- **Used by:** Imported as `gfx_gpu_counters` by `engine.zig` (`init`, `bindStats`, `unbind`) and as `gpu_counters` by `rg.zig` (`configureDescriptor`, in `executeRun`) and `frame.zig` (`beginFrame`, `attach`). All six entry points are live.
- **Cleanup:**
  - [x] (rule 16, M) Doc drift on a missing doc — the header cited `PERF.md Tier 1a/1b` and `PERF.md §12`. Done: dead citations stripped — `Tier 1a/1b` → `perf tier 1a/1b`, the `§12` open-question pointer dropped (the comment already states the question). Closed under cross-cutting finding 6.
  - Exceptionally disciplined for a cross-thread module: rule 2 (one global block **per in-flight region**, zero per-frame allocation — the region index is baked into a trailing block field so a capture-free global block still knows which frame to resolve); rule 4 (`REGIONS = MAX_DRAWABLES + 1`, `MAX_TIMED_PASSES` cap, comptime `REGIONS >= 2`); rule 3 (the pure helpers all assert their index domain); rule 7 (the +1 region buys a plain release/acquire publish instead of a generation fence). Every public entry short-circuits on `enabled`/null-ring, so headless paths are safe.
- **Status:** CLEANED

## `gfx/frame.zig` (709 lines, rank 3)

- **Does:** Per-frame render encoding. `acquireDrawable` blocks on `nextDrawable` (measuring the vsync wait into an out-param); `encodeAndPresent` builds an `rg.Graph` of up to five passes (opaque → peers → viewmodel → fx → hud), executes it against one command buffer, attaches the GPU/per-pass/present timers, then presents-at-time and commits.
- **Interface:** Pass-context structs `OpaqueContext`/`HudContext`/`PeerContext`/`FxContext`; `acquireDrawable` (returns the `objc.Id` drawable, nullable on a dropped frame), `encodeAndPresent` (noinline; returns `bool`, false only on a graph-compile failure). Private `EncodeFn` callbacks `encodeOpaque`/`encodePeers`/`encodeFx`/`encodeHud`. `encodeAndPresent` (L192–433, ≈242 lines) is the largest function in the subsystem.
- **Used by:** Imported as `gfx_frame` by `engine/frame_loop.zig` (`acquireDrawable`, `encodeAndPresent`) and `engine.zig` (the four `*Context` types). The contexts are filled by the frame loop each frame.
- **Cleanup:**
  - [x] (rule 5, L) `encodeAndPresent` (≈242 lines) is far over 70. Most of the body is four declarative `rg.addPass(.{…})` literals; per rule 5 ("control flow in the parent, computation in helpers") the optional `peers`/`fx` blocks and the `hud` block could move into `addOpaquePass`/`addPeerPass`/`addFxPass`/`addHudPass` leaves taking the contexts + textures, leaving the parent as the skip-logic skeleton. — Done: extracted `addOpaquePass`/`addPeerPass`/`addFxPass`/`addHudPass` leaves (each taking the ctx + a new `FrameTargets` struct that bundles the colour/depth textures so they can't transpose) plus a `submitFrame` leaf for the linear command-buffer/timer/present tail; `encodeAndPresent` is now 68 lines and is pure skip-logic. Every explicit pass-state field (rule 19) is preserved in the leaves.
  - [x] (rule 5, S) `encodeOpaque` (≈74) and `encodePeers` (≈76) edge just over the limit; the shared PSO + buffer-binding preamble could be a small leaf. — Done: extracted `bindMeshStage(encoder, MeshStageBinding)` (options struct so the `objc.Id` handles can't transpose) for the shared PSO + depth-stencil + two-vertex-buffer + uniforms preamble; `encodeOpaque` is now 36 lines and `encodePeers` 42.
  - [x] (rule 16, M) Doc drift on missing docs — the header and per-fn docs cited `PERF_FINDINGS §7/§11` and `PERF.md Tier 1a/1b/2`. Done: filenames and `§N` pointers stripped; the `lever 5a/5b` and `tier` labels kept as plain shorthand. Closed under cross-cutting finding 6.
  - [ ] (rule 24/3, S) Zero inline tests across 709 production lines; the module is a Metal-encoding orchestrator (needs a live device + drawable), so this is defensible, but the encode callbacks get no headless coverage. — note only (no action): Metal-encoding orchestrator needs a live device + drawable; left as-is.
  - Strong where it counts: rule 3 (each encode callback asserts every bound handle non-null **and** `op.mesh.index_count > 0` before the indexed draw — the read-side pair to `buffers.initInPlace`'s write-side count assert); rule 19 (every pass spells out load/store/clear, cull mode, and winding — even the unused `.clear` on a `load=.load` pass); rule 2 (the path runs under the sentinel allocator and only touches autoreleased ObjC intermediates).
- **Status:** CLEANED

## `gfx/peers.zig` (515 lines, rank 3)

- **Does:** The render-side complement to `geom/bot_proxy.zig`. `produce` walks `WorldSnapshot.players[1..player_count]`, skips the local viewer (slot 0) and any `PLAYER_ID_NONE` slots, and stages one `PeerInstance` (pose, stride, tint, hit flash) per live peer, plus one per peer killed in the last 1.6 s, whose pieces `peers.metal` throws apart; `peerBuffersUpload` picks the frame's `MTLBuffer` slot and memcpies the staged instances in.
- **Interface:** `MAX_PEER_INSTANCES = MAX_PLAYERS − 1`, `PEER_INFLIGHT_SLOTS = MAX_DRAWABLES`; `PeerFrame`, `PeerBuffers`; fns `peerFrameInitInPlace`, `peerBuffersInitInPlace` (noinline), `peerBuffersUpload` (`?objc.Id`), `produce`. Private `appendPeer`/`colorForId`. All functions short.
- **Used by:** Imported as `gfx_peers` by `engine.zig`, `engine/frame_loop.zig`, and `engine/diagnostics.zig` (named in `main.zig`). Live: `produce`, `PeerFrame`/`PeerBuffers`, `peerBuffersUpload`, both init fns, `MAX_PEER_INSTANCES`. (The bare `peers.*` grep hits belong to `sim/peer_players.zig`, a different module sharing the `peers` alias — the gfx symbols are the `gfx_peers.*` set.)
- **Cleanup:**
  - [x] (rule 16, S) Doc drift — the header (L11) calls the GPU ring a "**triple-buffered** ring" while the very next clause says "one slot per inflight drawable," and `PEER_INFLIGHT_SLOTS = MAX_DRAWABLES = 2` → it is **double**-buffered. `fx.zig`'s twin gets this right ("one-MTLBuffer-per-in-flight-frame"); match that wording. — Done: reworded both spots (header L11 + the upload note) to "one `MTLBuffer` per in-flight frame" and called out `PEER_INFLIGHT_SLOTS = MAX_DRAWABLES = 2` → double-buffered.
  - [ ] (rule 9, S) Same stutter as `fx.zig`: `peers.peerBuffersUpload` / `peers.peerFrameInitInPlace` duplicate the module noun. — deferred: cosmetic stutter rename touching many `engine/` call sites; tracked with the `fx.zig` rename.
  - [x] (rule 10/24, S) `emptySnapshot` is a test fixture sitting in production scope just above the L347 test divider; move it below. — Done: verified `emptySnapshot` already sits below the `// Tests` divider banner; grep-confirmed every caller is a `test`, so no relocation was needed (same finding as `fx.zig`).
  - Clean on the gfx-critical lenses: rule 21 — `appendPeer` writes an **explicit zero** into the unused `.centre.w` lane (cited in-code as rule 21); rule 3 (`produce` asserts `player_count ≤ MAX_PLAYERS`, `appendPeer` asserts `count < cap`, upload asserts `bytes_to_copy ≤ capacity_bytes`); rule 2 (inline frame array + init-time buffers, zero per-frame alloc); rule 11 (renders the alive set positively, with a defensive `PLAYER_ID_NONE` guard); no buffer bleed (copies `[0..count]`, draw binds `instance_count`).
- **Status:** CLEANED

## `gfx/viewmodel.zig` (rank 3)

- **Does:** Moves the local player's gun, whichever file it came from (`guns/guns.zig`, `geom/rifle.zig`). `Viewmodel.fit` holds the gun's muzzle, scope, zoom, display and colours. It does the kick, sway, bob, raise, reload and zoom, and a spring that lets it trail the player and swing past its rest, all render-only. `moveHead` gives the camera the scope's zoom, a lean into a strafe and a jolt per shot. Both turn about the crosshair, so the aim point stays put. `scopeShare` says when the view through the scope, drawn by `gfx/combat_hud.zig`, replaces the rifle. `lensScale` slows the mouse to match the zoom, and `barrelShift` moves the start of the viewer's own tracers to where this gun's barrel is drawn. The rounds left go to the fragment shader, which lights them as seven-segment digits on the back of the block on top of the rifle. `uniforms` turns that pose into one matrix whose depth is squeezed toward the near plane, so the rifle never cuts into walls and needs no depth clear.
- **Interface:** `Viewmodel`, `initInPlace`, `meshInitInPlace`, `update(UpdateInputs)`, `lensScale`, `moveHead`, `barrelShift`, `uniforms`.
- **Used by:** `engine.zig` and `engine/frame_loop.zig`. The shader is `viewmodel.metal`.

## `gfx/rg.zig` (491 lines, rank 3)

- **Does:** A tiny fixed-cap render graph. `Graph` is an inline array of up to `MAX_PASSES_PER_FRAME` `PassDesc`s; `addPass` appends (asserting caps), `compile` validates cross-pass invariants, and `execute` walks the list building one `MTLRenderCommandEncoder` per run of passes that share attachments (descriptor + viewport/cull/winding + the pass's encode callback + a debug group).
- **Interface:** `ColorAction`, `DepthAction`, `EncodeFn` (type-erased `ctx: ?*const anyopaque`), `PassDesc`, `Graph`; fns `graphInitInPlace`, `reset`, `addPass`, `compile` (returns `bool`), `execute` (noinline). Private `continues`/`executeRun`/`encodePass`/`makeRenderPassDescriptor`. All functions well under 70 lines.
- **Used by:** Imported as `gfx_rg` by `engine.zig` (`graphInitInPlace`, owns the `Graph`) and as `rg` by `frame.zig` (`reset`/`addPass`/`compile`/`execute`) and `stress_bench.zig`. `EncodeFn`/`Graph`/`PassDesc` are the frame loop's render-graph vocabulary.
- **Cleanup:**
  - [x] (rule 16, S) Doc drift — `executeOne` cited `PERF.md Tier 1b`. Done: stripped to `perf tier 1b`. (The header's "Phase 6.2/6.3/7" scaffolding is separate descriptive future-work, untouched here.) Closed under cross-cutting finding 6.
  - [ ] (rule 10, S) `compile` returns `bool` where rule 10 prefers `void`, but here the bool is load-bearing (`frame.zig` counts a false as a dropped frame) and `addPass` already asserts the per-pass invariants — the return is justified. Note, don't act. — note only (no action): the `bool` is load-bearing and justified; left as-is.
  - Model fixed-cap data plane: rule 4 (`addPass` asserts `pass_count < MAX_PASSES_PER_FRAME` and `timing_id < MAX_TIMED_PASSES` at insert time, rejecting an out-of-range id before it can smash `pass_stats` off-thread); rule 3 (every encoder handle asserted non-null; `addPass` validates colour texture/viewport/depth); rule 19 (every load/store/clear set explicitly in `makeRenderPassDescriptor`); rule 2 (value type, engine-owned inline, autoreleased descriptors drained by the per-frame pool).
- **Status:** CLEANED

## `gfx/camera.zig` (443 lines, rank 3)

- **Does:** The render-side camera. `Camera` (`extern struct`: eye/target/up + fov/near/far) composes one `proj * view` per frame; the snapshot constructors lerp eye position + shortest-arc yaw between two `PlayerSnapshot`s (or take live view angles) so 120 Hz render interpolates 128 Hz sim smoothly.
- **Interface:** `Camera` with methods `init`, `fromSpawnPair`, `viewProj`; free fns `fromPlayerSnapshots`, `fromSnapshotEyeWithViewAngles`, `lerpAngleShortest`. Returns clean (`Camera`/`Mat4`/`f32`); all functions well under 70 lines.
- **Used by:** Imported as `gfx_camera` by `engine.zig` and `engine/frame_loop.zig` (named in `main.zig`). Live: `fromPlayerSnapshots` + `fromSnapshotEyeWithViewAngles` (frame_loop), `viewProj` (3 sites), `Camera`/`eye`.
- **Cleanup:**
  - [x] (rule 16, M) Doc drift — the header is written for an unlanded future: "In Phase 6.1 the camera is a render-side concept … When Phase 7 lands, the player capsule will publish its eye into the `WorldSnapshot` and the renderer will read from there." Phase 7 **has** landed — `fromPlayerSnapshots`/`fromSnapshotEyeWithViewAngles` already read the snapshot. Rewrite to present tense. — Done: rewrote the header (and the now-inverted "Why we don't lerp" section, which described the opposite of current behaviour) to present tense; dropped the "Phase 6.1" label and `fromSpawnPair`'s stale "until Phase 7" framing.
  - [ ] (rule 1/10, M) `Camera.fromSpawnPair` (L108) is the Phase 6.1 fixed-pose default with **zero production callers** (grep: only its own test at L296) now that the snapshot cameras drive the renderer. Per the deletion policy it is vestigial phase scaffolding — delete it (and its test). `Camera.init` survives as the shared constructor it calls. — NOT deleted: the grep-verify guard failed — `engine.zig`'s `initInPlace` (≈L902) still calls `fromSpawnPair` to seed the first-frame fallback camera (used until sim publishes its first snapshot; cf. `PROGRESS.md` Pass 7.1). The audit's "zero production callers" claim is incorrect, so per the deletion policy the symbol stays. Updated its doc comment to describe it as the first-frame fallback rather than Phase-6.1 scaffolding.
  - [x] (rule 10, S) `lerpAngleShortest` is `pub` but has no external caller — it is reached only internally by `fromPlayerSnapshots` (L179) and by tests. Demote to private. — Done: grep-confirmed no caller outside `camera.zig`; demoted `pub fn` → `fn` and updated its doc (same-file tests still reach it).
  - Otherwise clean: rule 3 (`init` splits six degenerate-input asserts; `viewProj` asserts `aspect > 0`); rule 15 (`extern struct`, explicit `f32` fields); value type, no allocation.
- **Status:** CLEANED

## `gfx/present_timer.zig` (241 lines, rank 3)

- **Does:** Click-to-photon present timer. `attach` enqueues the frame's input timestamp **and** registers a hand-built global `addPresentedHandler:` block on the drawable; the off-thread block reads `presentedTime` after scanout and pushes it onto a `telemetry/latency_stats.zig` ring, preserving a 1:1 input↔photon pairing.
- **Interface:** `bind`, `unbind`, `attach`. Module-singleton state: an atomic ring pointer, two cached selectors, one global `BlockLayout`. All returns `void`.
- **Used by:** Imported as `gfx_present_timer` by `engine.zig` (`bind`/`unbind`); `attach` is called from `frame.encodeAndPresent`.
- **Cleanup:**
  - [x] (rule 16, S) Doc drift on missing docs — cited `PERF.md Tier 2` and `PERF_FINDINGS §7 lever 1`. Done: stripped to `perf tier 2` and `lever 1`. Closed under cross-cutting finding 6.
  - Textbook zero-alloc cross-thread instrument: rule 2/12 (a hand-rolled global block per the clang Block ABI — never `Block_copy`'d, reused every frame, no block-runtime dependency); rule 3 (`bind` asserts both selectors resolved; `attach`/`onPresented` assert the drawable, and `onPresented` drops a `0` `presentedTime` rather than push a bogus sample — rule 11 negative space); the `BlockLayout` ABI shape is pinned by an inline test; `unbind` makes teardown race-safe (a late handler reads null and no-ops).
- **Status:** CLEANED

## `gfx/gpu_timer.zig` (214 lines, rank 3)

- **Does:** Whole-frame GPU timer. `attach` registers a hand-built global `addCompletedHandler:` block on the command buffer; the off-thread block reads `GPUEndTime − GPUStartTime` and pushes one sample onto a `telemetry/gpu_stats.zig` ring.
- **Interface:** `bind`, `unbind`, `attach`. The same singleton + global-block shape as `present_timer.zig` (atomic ring pointer, cached selectors, one `BlockLayout`). All returns `void`.
- **Used by:** Imported as `gfx_gpu_timer` by `engine.zig` (`bind`/`unbind`); `attach` is called from `frame.encodeAndPresent`.
- **Cleanup:**
  - [x] (rule 16, S) Doc drift — the header cited `PERF.md Tier 1a`. Done: stripped to `perf tier 1a`. Closed under cross-cutting finding 6.
  - The canonical sibling of `present_timer.zig`/`gpu_counters.zig` and an exemplar to copy from: rule 2/12 (a global zero-capture block, never heap-copied, no block-runtime import — rationale documented at length); rule 3 (selector + ring asserts on `bind`, command-buffer assert in the handler); the single-renderer module global is justified by `MAX_WINDOWS == 1`; teardown is race-safe via the atomic ring.
- **Status:** CLEANED

## `gfx/buffers.zig` (170 lines, rank 3)

- **Does:** Uploads the one static box-map mesh into three shared-storage `MTLBuffer`s (vertex 32 B, AO 4 B, index `u32`) once at init, then `StaticMesh` holds the handles + counts for the renderer to bind. Unified memory, so the upload is a single `newBufferWithBytes:` copy with no staging blit.
- **Interface:** `StaticMesh` (three `objc.Id` handles + `vertex_count`/`index_count: u32`); `initInPlace` (noinline, out-pointer, rules 13/14); `bytesUploaded` (returns `u32`).
- **Used by:** Imported as `gfx_buffers` by `engine.zig` (owns the `StaticMesh`, calls `initInPlace`) and `engine/diagnostics.zig` (`bytesUploaded`); `frame.encodeOpaque` binds `vertex_buffer`/`ao_buffer`/`index_buffer` and reads `index_count`. Also `buffers` in `stress_bench.zig`.
- **Cleanup:**
  - [ ] (rule 16, S) Minor doc drift — the header is "Phase 6.1" and frames the missing `deinit`/hot-reload as a "Phase 6.3 will revisit." No missing-doc references; lowest priority. — left as-is: the "Phase 6.1" label still accurately describes this unchanged one-mesh uploader (it has not drifted like hud/shaders/camera did), so per the "refresh only if clearly stale; otherwise leave" guidance no change was made.
  - Exemplary leaf: rule 3 (write-side count asserts — `vertices.len > 0`, `indices.len % 3 == 0`, `ao_values.len == vertices.len`, and both `≤ MAX_VERTICES_TOTAL`/`MAX_INDICES_TOTAL`; the read-side pair lives in `frame.encodeOpaque`'s `index_count > 0` assert — rule 3 paired write/read across the module seam); rule 4 (limits caps); rule 15 (`u32` counts); rule 2/13/14 (one init-time upload, out-pointer, noinline, zero per-frame alloc); `bytesUploaded` is covered by a pure inline test.
- **Status:** CLEANED
