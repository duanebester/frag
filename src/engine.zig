//! Top-level engine for frag.
//!
//! Owns the platform handles (NSApp, NSWindow, Metal renderer), the
//! ECS world, the triple-buffered snapshot ring, and
//! the sim tick driver. Per CLAUDE rule 14, the struct is large
//! enough to require out-pointer init (`initInPlace`) so we don't put
//! it on the stack at the call site.
//!
//! Frame loop shape (perf lever 2)
//! -------------------------------
//! `run` hands control to AppKit via `[NSApp run]` (`cocoa.runMainLoop`).
//! A `CADisplayLink` on the main run loop fires `step:` once per vsync,
//! which runs one whole frame on the main thread:
//!   1. push autorelease pool (frame-scope)
//!   2. drain the input ring → `input_state` (AppKit's native event
//!      dispatch already filled the ring; there is no hand-rolled pump)
//!   3. tick.tickAdvance — runs 0..MAX_SUBSTEPS_PER_FRAME sim ticks
//!      based on the wall-clock; each tick integrates physics and
//!      publishes a snapshot to the triple-buffer ring
//!   4. render the published snapshot pair + present
//!   5. pop autorelease pool
//!
//! The whole frame stays single-threaded on thread 0: AppKit, the input
//! ring, and `running` are all thread-0-only, so the CADisplayLink (which
//! fires on the main run loop, not a dedicated thread) needs no atomics
//! or cross-thread signal — see `platform/display_link.zig` for why this
//! beats a CVDisplayLink render thread for a render-on-main engine.
//!
//! Allocator discipline
//! --------------------
//! `initInPlace` is the *only* code path in the engine that touches
//! the gpa. It allocates the World, Snapshots, and JobSystem on
//! the heap (each is too large for the stack — CLAUDE rule 14) and
//! stashes the gpa for the matching `deinit`. After `initInPlace`
//! returns, `main.zig`'s sentinel allocator is armed and any further
//! allocator touch aborts the process.

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

const teams = @import("sim/teams.zig");
const occlusion = @import("geom/ao.zig");
const rifle = @import("geom/rifle.zig");
const app_delegate = @import("platform/app_delegate.zig");
// Singular module noun (`audio_event`) so the import doesn't shadow
// the same-name `audio_event_ring` field on `Engine`, mirroring the
// `decal` / `tracer` ring imports. CLAUDE rule 9 (don't overload names).
const audio_event = @import("audio/event_ring.zig");
const audio_mixer = @import("audio/mixer.zig");
const archetype = @import("ecs/archetype.zig");
const maps = @import("maps/maps.zig");
const outdoor = @import("maps/outdoor.zig");
const canvases = @import("geom/canvas.zig");
const gfx_shaders = @import("gfx/shaders.zig");
const gfx_smoke = @import("gfx/smoke.zig");
const looks = @import("gfx/look.zig");
const gfx_sun_map = @import("gfx/sun_map.zig");
const map_bake = @import("geom/bake.zig");
const accel = @import("core/bvh.zig");
const additions = @import("geom/addition.zig");
const geom = @import("geom/comptime.zig");
const clock = @import("platform/clock.zig");
const cocoa = @import("platform/cocoa.zig");
const coreaudio = @import("platform/coreaudio.zig");
// Domain noun `vsync` rather than `display_link` so the import doesn't
// shadow the `display_link` CADisplayLink field on `Engine` (CLAUDE
// rule 9: don't overload names). The module is the vsync pacing source.
const transport = @import("net/transport.zig");
const vsync = @import("platform/display_link.zig");
const components = @import("sim/components.zig");
const decal = @import("sim/decal_ring.zig");
const hit_spark = @import("sim/hit_spark_ring.zig");
const frame_stats = @import("telemetry/frame_stats.zig");
const gpu_stats = @import("telemetry/gpu_stats.zig");
const hitch_counter = @import("telemetry/hitch_counter.zig");
const drawable_pacing = @import("telemetry/drawable_pacing.zig");
const latency_stats = @import("telemetry/latency_stats.zig");
const pass_stats = @import("telemetry/pass_stats.zig");
const tracer = @import("sim/tracer_ring.zig");
const gfx_buffers = @import("gfx/buffers.zig");
const gfx_camera = @import("gfx/camera.zig");
const gfx_frame = @import("gfx/frame.zig");
const gfx_gpu_counters = @import("gfx/gpu_counters.zig");
const gfx_gpu_timer = @import("gfx/gpu_timer.zig");
const gfx_present_timer = @import("gfx/present_timer.zig");
const gfx_fx = @import("gfx/fx.zig");
const gfx_peers = @import("gfx/peers.zig");
const gfx_viewmodel = @import("gfx/viewmodel.zig");
const gfx_hud = @import("gfx/hud.zig");
const gfx_combat_hud = @import("gfx/combat_hud.zig");
const footwork = @import("audio/steps.zig");
const gfx_glyphs = @import("gfx/glyphs.zig");
const gfx_pipelines = @import("gfx/pipelines.zig");
const gfx_rg = @import("gfx/rg.zig");
const input = @import("platform/input.zig");
const commands = @import("game/input_state.zig");
const panels = @import("game/panel.zig");
const settings = @import("game/settings.zig");
const touches = @import("game/touch.zig");
const motions = @import("game/motion.zig");
const math = @import("core/math.zig");
const mesh = @import("core/mesh.zig");
const metal = @import("platform/metal.zig");
const metal_api = @import("platform/metal_api.zig");
const mouse = @import("platform/mouse.zig");
const objc = @import("platform/objc.zig");
const limits = @import("limits.zig");
const net_cli = @import("net/cli.zig");
const nearby = @import("platform/nearby.zig");
const network = @import("net/net.zig");
const playback = @import("net/playback.zig");
const peers = @import("sim/peer_players.zig");
const input_log = @import("sim/input_history.zig");
const pose_history = @import("sim/player_history.zig");
const snapshot = @import("core/snapshot.zig");
const stages = @import("sim/stage.zig");
const team_spots = @import("sim/team_spots.zig");
const tick = @import("sim/tick.zig");
const vitals = @import("sim/health.zig");

// The frame loop and the diagnostic /
// banner printers were extracted into `engine/` sub-modules so this
// file stays the `Engine` owner (struct + initInPlace + deinit). They
// import `Engine` back from here; Zig resolves the cycle lazily.
const diagnostics = @import("engine/diagnostics.zig");
const gameplay = @import("engine/game.zig");
const frame_loop = @import("engine/frame_loop.zig");

comptime {
    assert(builtin.target.os.tag.isDarwin());
}

/// An iPhone rather than a Mac. The two differ only in who opens the window,
/// who sends the input and who runs the main loop.
pub const on_phone = builtin.target.os.tag == .ios;
const uikit = if (on_phone) @import("platform/uikit.zig") else struct {};
const sensors = if (on_phone) @import("platform/motion.zig") else struct {};
const haptics = if (on_phone) @import("platform/haptics.zig") else struct {};

const GUN_KINDS: u32 = snapshot.WEAPON_KINDS;

pub const Engine = struct {
    // Platform handles. `objc.Id` is `?*anyopaque`; non-null after init.
    ns_app: objc.Id,
    window: cocoa.Window,
    ns_view: objc.Id,

    // Input
    input_ring: input.EventRing,
    input_owner: input.Owner,
    /// Fingers on the glass, which feed the same ring. A Mac has none, and only
    /// uses the area, to place the panel.
    touch: touches.Controls,
    /// The settings, and what the player last saved of them.
    panel: panels.Panel,
    settings_kept: settings.Settings,
    settings_shelf: ?settings.Shelf,
    /// The phone itself, as it turns. Hears nothing unless the game
    /// asks for it (`touches.Kit`).
    motion: if (on_phone) motions.Motion else void,
    /// Hits the player's hands have felt already (`combat_log.jolt`).
    hits_felt: if (on_phone) u64 else void,

    /// Held-state derived from the input ring. Engine drains the
    /// ring each frame, applies events to `input_state`, then
    /// snapshots a `FrameCommand` and hands it to `tickAdvance`.
    /// Pass 7.1: this replaces Phase 1's stderr-log drain.
    input_state: commands.InputState,

    /// Mouse capture handle (Pass 7.2). Hides the cursor and
    /// decouples it from physical motion so the player can spin
    /// freely without the cursor running into screen edges. Engine
    /// captures during init and releases during deinit — a future
    /// pass will tie capture to window-focus events.
    mouse_capture: mouse.MouseCapture,

    // Quit plumbing. The `app_delegate.Owner` holds a pointer back
    // into `running` below; the delegate id is the registered
    // FragAppDelegate instance attached to NSApp + the window.
    // AppKit holds weak refs, so the delegate must outlive the
    // run loop — storing it inside `Engine` does that.
    quit_owner: app_delegate.Owner,
    delegate: objc.Id,

    // Vsync pacing (perf lever 2). `run` drives the frame from a
    // `CADisplayLink` on the main run loop instead of a hand-rolled poll.
    // The link retains `display_link_target`, which holds a pointer back
    // into `display_link_owner` (the decoupled callback + NSApp, mirroring
    // `quit_owner`). All three must outlive `[NSApp run]`, so they live
    // inside `Engine`. Populated by `run`; `null`/undefined until then.
    display_link: objc.Id,
    display_link_target: objc.Id,
    display_link_owner: vsync.Owner,

    /// One-shot latch for perf lever 3 (compositor-frame removal).
    /// Set from `limits.FULLSCREEN_ON_LAUNCH` at init; `stepThunk`
    /// consumes it on the first display-link tick to fire
    /// `cocoa.enterFullScreen` *after* `[NSApp run]` is pumping (never
    /// mid-`initInPlace` — that was the first attempt's launch lockup).
    /// Cleared to `false` once the toggle is requested so it fires once.
    fullscreen_pending: bool,

    // Renderer
    renderer: metal.Renderer,

    // Phase 4 Pass 1 — ECS world + components + snapshot ring.
    // Heap-allocated because each is several KB to several MB
    // (World pool ~2 MB, Snapshots ring ~225 KB).
    world: *archetype.World,
    snapshots: *snapshot.Snapshots,
    component_ids: components.Ids,

    // Phase 4 Pass 2 — sim tick driver. Inline because it's small
    // (a few pointers + counters); just borrows pointers into
    // `world` and `snapshots`.
    sim: tick.SimState,

    // Phase 5 — static level geometry. The vertex/index/plane data
    // lives in `.rodata` via `maps.active`; only the BVH and AO
    // pool are heap-allocated (each is several MiB and would
    // overflow the main thread's stack — CLAUDE rule 14).
    bvh: *accel.Bvh,
    ao: *occlusion.AoPool,

    /// Pass 7.3 — decal ring. ~24 KiB; heap-allocated alongside the
    /// BVH because SimState's "few pointers + counters" budget
    /// would balloon if we inlined it. Lives for the engine's
    /// lifetime; reset to empty on a future map change.
    decal_ring: *decal.DecalRing,

    /// Pass 7.4 — tracer ring. ~6 KiB; heap-allocated for symmetry
    /// with the decal ring. Lives for the engine's lifetime.
    /// Hitscan tracers are pushed onto it from `weapons.update`
    /// and copied into `WorldSnapshot.tracers[]` every tick.
    tracer_ring: *tracer.TracerRing,

    /// Opponent hit-spark ring — the body-hit complement to the
    /// decal ring. ~3 KiB; heap-allocated alongside the decal /
    /// tracer rings (CLAUDE rule 22). The local player's
    /// `weapons.update` pushes one spark per connecting `.capsule`
    /// shot; `writeSnapshot` copies live entries into
    /// `WorldSnapshot.hit_sparks[]` for the FX pass. Attached to
    /// sim via `simAttachHitSparkRing` — only the rendering engine
    /// owns one, so headless paths leave sim's pointer null.
    hit_spark_ring: *hit_spark.HitSparkRing,

    /// Pass 7.5.1 — audio event SPSC ring. ~12 KiB; heap-allocated
    /// because the events array is too big to inline (CLAUDE rule
    /// 14) and because the cache-line alignment of the read/write
    /// counters matters for false-sharing avoidance. Sim is the
    /// sole producer; the CoreAudio render callback's mixer is
    /// the sole consumer. Lives for the engine's lifetime; never
    /// reset.
    audio_event_ring: *audio_event.AudioEventRing,

    /// Pass 8.7.2 — per-peer Player simulation state. ~3.3 KiB;
    /// heap-allocated alongside the other sim-state rings for
    /// symmetry (CLAUDE rule 22 — same allocation idiom as the
    /// decal / tracer / audio rings). Sim borrows the pointer in
    /// server mode via `simAttachPeerPlayers`; offline / client
    /// modes leave sim's `peer_players` field null and this
    /// allocation is dead but cheap to keep around (same shape as
    /// the always-allocated `SnapshotHistory` on `NetState`).
    ///
    /// Lifecycle is reconciled per-frame in `runOneFrame` against
    /// the transport's connection table: a peer that transitioned
    /// `pending → connected` since last frame is activated at its
    /// spawn point; one that transitioned away is deactivated.
    peer_players: *peers.PeerPlayers,

    /// Pass 8.7.3 — client-side input + predicted-state history.
    /// `null` outside client mode (server, offline). ~6.7 KiB;
    /// heap-allocated alongside the other sim-state rings for
    /// symmetry (same `gpa.create` + matching `defer destroy`
    /// idiom as `decal_ring`, `tracer_ring`, etc.). Sim borrows
    /// the pointer via `simAttachInputHistory`; sim's `tickOnce`
    /// pushes the just-completed (cmd, player) pair into the
    /// ring after each player update. The reconciler reads it
    /// from `runOneFrame`'s post-netTick step.
    ///
    /// Why optional rather than always-allocated: the ring is
    /// only meaningful with a server to reconcile against. In
    /// offline / server mode the allocation would be dead weight,
    /// and the determinism replay harness (which builds a sim
    /// without an engine) needs a clean "no history" path to
    /// keep its byte-identical replay invariant intact.
    input_history: ?*input_log.InputHistory,

    /// The other players as an online client draws them. Null for a server
    /// and offline, where the simulation already has everyone.
    others: ?*playback.Playback,

    /// Pass 8.7.6 — server-side per-tick player capsule history.
    /// `null` outside server mode (client, offline). ~262 KiB;
    /// the largest single sim-side allocation in v1 after
    /// `World` and `SnapshotHistory`, but still well inside the
    /// engine's memory envelope. Sim borrows the pointer via
    /// `simAttachPlayerHistory` and `tickOnce` records the
    /// just-published player block after each publish. The
    /// future lag-comp rewind (Pass 8.7.7) reads it from
    /// `weapons.update`.
    ///
    /// Why optional rather than always-allocated (mirroring
    /// `input_history`): the ring is only meaningful when the
    /// server is authoritative over real peers. Client / offline
    /// modes never lag-comp-rewind themselves — the client
    /// trusts the server's hit calls, and offline has no remote
    /// peers to rewind — so the 262 KiB allocation would be
    /// dead weight. The determinism replay harness (which builds
    /// a sim without an engine) needs the null path intact for
    /// its byte-identical replay invariant.
    player_history: ?*pose_history.PlayerHistory,

    // Per-init timing for the level bake. Reported in the startup
    // banner so a future regression in BVH/AO build time shows up
    // in stderr without needing an external profiler.
    /// Wall time of the startup map bake (validate + expand), printed
    /// in the phase 5 banner beside the BVH and AO timings.
    map_bake_ns: u64,
    /// Owns the live map's vertices, indices, spawns, and zones;
    /// `maps.active` points into it for the engine's lifetime.
    map_pool: *map_bake.MapPool,
    bvh_build_ns: u64,
    ao_bake_ns: u64,

    // Phase 6.1 — lit static-mesh rendering. The mesh's three
    // `MTLBuffer` handles + index count are inlined; the PSO bundles
    // the compiled MSL library, pipeline state, and depth-stencil
    // state. The camera is a fixed pose for now (Phase 7 will read
    // from the snapshot ring).
    mesh: gfx_buffers.StaticMesh,
    opaque_pso: gfx_pipelines.OpaquePso,
    /// Plain maps have none; they are lit without shadows.
    sun: ?gfx_sun_map.SunMap,
    /// The game being played.
    game: *const gameplay.Game,
    /// What the game paints over the frame being drawn.
    overlay: ?gfx_frame.Overlay,
    camera: gfx_camera.Camera,

    /// Render-rate view angle (perf lever 4). Yaw/pitch
    /// the camera looks along this frame, integrated from the live
    /// mouse delta every presented frame in `frame_loop` rather than
    /// read from the tick-paced snapshot. Decoupling the *look*
    /// direction from the 128 Hz sim removes the ~7.81 ms `sim_quantize`
    /// term from perceived aim; the eye *position* (movement, a
    /// world-state change) stays snapshot-interpolated, and firing
    /// still resolves on the authoritative tick. Seeded from
    /// `sim.player` at init so it starts equal to the authoritative
    /// angle and tracks it: on every frame that runs a tick (the steady
    /// state at 120 Hz render / 128 Hz sim) it re-anchors to the fresh
    /// authoritative angle, drift-free; on a tickless frame (render
    /// outpacing sim — the fast-panel case) it advances straight from
    /// the live delta so the camera stays responsive sub-tick.
    view_yaw: f32,
    view_pitch: f32,

    /// PSO build time (MSL compile + pipeline + depth-stencil).
    /// Phase 6.1 banner reports it; the gate is < 50 ms total init.
    pso_build_ns: u64,

    // Phase 6.2 — render graph + HUD. The graph is rebuilt every
    // frame (textures rotate per drawable); the HUD frame is
    // populated from `stats` then handed to the HUD pass via
    // `gfx_frame.HudContext`.
    graph: gfx_rg.Graph,
    hud_pso: gfx_pipelines.HudPso,
    hud: gfx_hud.HudFrame,
    /// Score, health, kill feed and hit direction, drawn into `hud`.
    combat_hud: gfx_combat_hud.CombatHud,
    /// Footsteps, jumps and landings, heard from the snapshots drawn.
    steps: footwork.Steps,
    /// Every letter the HUD can draw.
    glyph_atlas: gfx_glyphs.Atlas,

    /// HUD PSO build time (MSL compile + pipeline). Phase 6.2 banner
    /// reports it. Smaller than `pso_build_ns` because the HUD MSL
    /// is shorter and there's no depth-stencil state.
    hud_pso_build_ns: u64,

    /// Pass 7.4 — FX render pass state.
    /// `fx_pso` is the compiled MSL + pipeline + depth-stencil for
    /// the FX pass (decals + tracers; the muzzle flash lives in
    /// the HUD pass as a fullscreen overlay — see `gfx/hud.zig`).
    /// `fx_buffers` is the per-in-flight-frame ring of `MTLBuffer`s
    /// (`MAX_DRAWABLES` slots) used to hand per-frame instance data
    /// to the GPU.
    /// `fx_frame` is the CPU-side staging for the current frame's
    /// instance list — produced from the snapshot every frame.
    fx_pso: gfx_pipelines.FxPso,
    smoke: gfx_smoke.Smoke,
    /// Another way to color everything. `L` puts it on and off.
    look: looks.Look,
    fx_buffers: gfx_fx.FxBuffers,
    fx_frame: gfx_fx.FxFrame,

    /// FX PSO build time (MSL compile + pipeline + depth-stencil).
    /// Reported in the startup banner.
    fx_pso_build_ns: u64,

    /// Pass 7.7 — peer-capsule render state.
    /// `peer_pso` is the compiled MSL + pipeline + depth-stencil
    /// for the peer pass (one instanced capsule per visible peer).
    /// `peer_buffers` holds the shared static bot mesh
    /// (vertex + index buffers uploaded once at init from
    /// `geom/bot_proxy.zig`) plus the per-in-flight-frame ring
    /// (`MAX_DRAWABLES` slots) of per-frame instance MTLBuffers.
    /// `peer_frame` is the CPU-side staging for the current frame's
    /// instance list — populated from the published snapshot by
    /// `produceFxFrame`'s sibling helper `producePeerFrame`.
    peer_pso: gfx_pipelines.SolidPso,
    peer_buffers: gfx_peers.PeerBuffers,
    peer_frame: gfx_peers.PeerFrame,

    /// Peer PSO build time (MSL compile + pipeline + depth-stencil).
    /// Reported in the startup banner alongside the other PSO
    /// timings so a regression in any of them surfaces in stderr.
    peer_pso_build_ns: u64,

    /// The local player's rifle: its mesh, and the render-only recoil
    /// and sway that move it (`gfx/viewmodel.zig`).
    viewmodel_pso: gfx_pipelines.SolidPso,
    /// One gun of each kind, of which a player may have both. Undefined where
    /// `gun_fits` is null.
    gun_meshes: [GUN_KINDS]gfx_buffers.StaticMesh,
    gun_fits: [GUN_KINDS]?rifle.Fit,
    /// The one in view. It follows what the simulation fires.
    gun_held: snapshot.WeaponKind,
    viewmodel: gfx_viewmodel.Viewmodel,

    /// Pass 7.5 — audio. The mixer is heap-allocated alongside the
    /// snapshot ring so its 64-aligned voice pool doesn't bloat
    /// `Engine`'s inline footprint. The `coreaudio.AudioBackend`
    /// is small enough to live inline; it holds the AU instance
    /// handle and the borrowed mixer pointer that the OS-owned
    /// audio thread reads through. The mixer borrows pointers to
    /// `snapshots` (for the listener pose) and `audio_event_ring`
    /// (the only event source after the 7.5.1 refactor).
    mixer: *audio_mixer.Mixer,
    audio: coreaudio.AudioBackend,

    /// Resize counter — incremented each time `metal.ensureDepthTexture`
    /// reports a drawable size change. Reported by `frame_stats` so a
    /// resize spike in the FPS line is correlated with a depth-texture
    /// rebuild rather than a real frame-time regression.
    resize_count: u32,

    // Frame counters (for diagnostics; Phase 1 doesn't expose them).
    frame_index: u64,
    frames_dropped: u64,
    /// True while `runOneFrame` is on the stack. The late-latch pump
    /// (perf lever 5b) calls `sendEvent:` mid-frame, and a title-bar or
    /// menu click there enters AppKit's nested tracking loop, where the
    /// display link (scheduled in common modes) fires `step:` again.
    /// `stepThunk` skips that nested tick instead of starting a second
    /// frame inside the first.
    frame_in_progress: bool,
    /// Total sim ticks run since startup. Useful for the upcoming
    /// Pass 3 replay determinism harness and as a debug-log
    /// sanity check ("is sim actually running?").
    sim_tick_total: u64,

    // Per-frame timing — logs FPS once per second to stderr.
    stats: frame_stats.FrameStats,

    // Whole-frame GPU timing (perf tier 1a). The render path's
    // command-buffer completion handler pushes `GPUEndTime -
    // GPUStartTime` samples onto this ring from a Metal-owned thread;
    // `runOneFrame` drains it on the main thread and logs a `[gpu]`
    // line once per second alongside the `[fps]` line. Inline (not
    // heap) — it's ~2 KiB, under the rule-14 heap threshold, and the
    // `Engine` struct is already heap-allocated as a whole. Named
    // distinctly from the `gpu_stats` import (CLAUDE rule 9: don't
    // overload a name) — module is `gpu_stats`, the instance is
    // `gpu_timing`.
    gpu_timing: gpu_stats.GpuStats,

    // Per-pass GPU timing (perf tier 1b). The render graph stamps
    // each pass with a `timing_id`; `gfx/gpu_counters.zig` writes
    // stage-boundary timestamps into an `MTLCounterSampleBuffer` and,
    // on command-buffer completion, resolves a per-pass duration and
    // pushes it onto this ring from a Metal-owned thread. `runOneFrame`
    // drains it on the main thread and logs a `[pass]` line beside the
    // `[gpu]` line. Inline like `gpu_timing`; module is `pass_stats`,
    // the instance is `pass_timing` (CLAUDE rule 9: don't overload a
    // name). Silently stays empty when the GPU lacks counter sampling.
    pass_timing: pass_stats.PassStats,

    // Frame-time stability gate (perf tier 5). Fed the same per-frame
    // CPU-work number as `stats` from `runOneFrame`; counts frames whose
    // work overran the present budget and emits a PASS/FAIL summary at
    // shutdown. Pure scalar counters — no ring, no heap (CLAUDE rule 2).
    // Module is `hitch_counter`, the instance is `hitches` (CLAUDE rule
    // 9: don't overload a name).
    hitches: hitch_counter.HitchCounter,

    // Late-return detector. Watches frame cadence against engine work and
    // tells `runOneFrame`, once, to give the layer its spare drawable when
    // the display holds buffers past vsync (`limits.MAX_DRAWABLES`).
    // Module is `drawable_pacing`, the instance is `pacing` (CLAUDE rule 9).
    pacing: drawable_pacing.DrawablePacing,

    // Click-to-photon latency (perf tier 2). The render path's present
    // handler pushes the drawable's `presentedTime` onto this ring from a
    // Metal-owned thread; `runOneFrame` pairs each photon with the input
    // timestamp the frame carried (drained in the input phase) and logs a
    // `[latency]` line once per second, beside `[fps]`/`[gpu]`/`[hitch]`.
    // `run` emits a median/p99/worst PASS/FAIL summary at shutdown.
    // Inline like the other telemetry; module is `latency_stats`, the
    // instance is `latency` (CLAUDE rule 9: don't overload a name).
    latency: latency_stats.LatencyStats,

    /// Wall-clock anchor for the once-per-second `[audio]`
    /// diagnostic line emitted from `runOneFrame`. Same cadence
    /// as `stats.report_interval_ns` but tracked separately so a
    /// future per-frame audio sample doesn't have to thread
    /// through the FrameStats reporter. Initialised to the
    /// engine-init clock value; the first print fires ~1 s into
    /// the run.
    last_audio_log_ns: u64,

    /// Wall-clock anchor for the once-per-second `[net]`
    /// diagnostic line. Same cadence + rationale as
    /// `last_audio_log_ns`. 0 when net is offline (`net == null`)
    /// so the if-net-is-null branch can still touch it without a
    /// special case.
    last_net_log_ns: u64,

    /// Pass 8.6 — network state. `null` in `--offline` mode
    /// (single-player, no socket). Allocated alongside the
    /// other large-on-heap state during `initInPlace` when
    /// `config.mode != .offline`. The whole struct is ~19 KiB
    /// inline + ~4.8 MiB for its heap-allocated SnapshotHistory.
    ///
    /// Why optional vs. a sentinel value: the cost of net is the
    /// socket+history allocation, both of which a hostile
    /// configuration (no network stack, no free port) can fail.
    /// A `null` lets the engine continue offline if those fail;
    /// CLAUDE rule 17 (handle every error) applied to the init
    /// path.
    net: ?*network.NetState,

    /// The parsed CLI config the engine launched under. Retained
    /// so the startup banner and the deinit path know which
    /// mode they're in without inspecting `net`'s state (which
    /// is null in offline mode and uninformative as a witness
    /// for the user's intent).
    net_config: net_cli.Config,

    /// Monotonic-clock timestamp of the most recent firing rising
    /// edge, in nanoseconds. The HUD pass uses
    /// `gfx_hud.computeFlashIntensity(last_fire_ns, now_ns)` to
    /// derive the per-frame fullscreen flash alpha (linear decay
    /// over `HUD_FLASH_DURATION_NS`). Initialised to 0; the
    /// intensity helper treats that as "never fired".
    last_fire_ns: u64,

    /// Who is on whose side. `sim.teams` points here in a match with teams,
    /// and on a client the server fills it in.
    teams: teams.Teams,
    /// Where the bots' slots begin. Settled by the mode the player asked for,
    /// which `net_config` no longer says once a server fell back to offline.
    first_bot_slot: u32,
    /// When the player last asked for a side with the key, 0 for never.
    side_asked_ns: u64,
    /// The mouse sensitivity last seen, and when it changed, to say so on
    /// screen.
    sensitivity_seen: f32,
    sensitivity_changed_ns: u64,
    /// Whether frames wait for the screen's refresh, and when the player last
    /// switched it.
    display_sync: bool,
    sync_changed_ns: u64,

    /// `--director` only, on a map with parts that change. The stage moves
    /// them, and the relighter lights the drawn map for each new layout, which
    /// the game chooses (`lightLayout`, `showLayout`).
    stage: ?*stages.Stage,
    relighter: ?outdoor.Relighter,

    /// Pass 7.6 — active bot count, mirroring
    /// `net_config.bot_count` but kept inline so the runtime
    /// branch in `runOneFrame` (if any future work needs one)
    /// doesn't have to re-read the config struct. CLAUDE rule
    /// 10: small scope-shrinking duplicate, justified by
    /// the per-frame hot-path use.
    bot_count: u32,

    /// Last `players[0].shots_fired` value the renderer observed.
    /// Each frame, render compares `view.latest.players[0].shots_fired`
    /// against this; a strict inequality means at least one shot
    /// landed since the previous render frame, so `last_fire_ns`
    /// is re-armed and the muzzle-flash decay restarts. Counter
    /// approach replaces the prior FIRING-bit rising-edge detect:
    /// the bit lives in a single snapshot and disappears when sim
    /// publishes 3+ snapshots between renders (multi-substep
    /// frames under load — same bug class as the audio-event
    /// loss fixed in Pass 7.5.1). The counter is cumulative, so
    /// even if intermediate snapshots are dropped, the freshest
    /// `players[0].shots_fired` reflects the true total. Wraps
    /// at 2^32 (~13 years of sustained 9.85 Hz auto-fire — not
    /// a concern). CLAUDE rule 11: named for the positive
    /// condition it records.
    last_observed_shots_fired: u32,

    /// Monotonic-clock timestamp of the most recent local-player
    /// connect (hit-feedback #1), in nanoseconds. The HUD pass uses
    /// `gfx_hud.computeHitmarkerIntensity(last_hit_ns, now_ns)` to
    /// derive the per-frame hit-marker alpha (linear decay over
    /// `HUD_HITMARKER_DURATION_NS`). Initialised to 0; the intensity
    /// helper treats that as "never connected". Re-armed exactly
    /// like `last_fire_ns`, but off sim's `host_capsule_hits_landed`
    /// counter rather than `shots_fired`.
    last_hit_ns: u64,

    /// Last `host_capsule_hits_landed` value the renderer observed.
    /// Each frame, render compares sim's live counter against this;
    /// an increase means the local player connected since the
    /// previous frame, so `last_hit_ns` is re-armed and the
    /// hit-marker decay restarts. Monotonic by construction (the
    /// counter never resets mid-session), so unlike the
    /// `shots_fired` watcher there is no respawn-decrement case to
    /// handle — only "unchanged" or "increased" (plus the
    /// completeness-only u32 wrap). CLAUDE rule 11: named for the
    /// positive condition it records.
    last_observed_capsule_hits: u32,

    /// Whether the most-recent observed connect was a headshot,
    /// captured at the `last_hit_ns` re-arm instant so the marker
    /// keeps its variant through the whole decay even if sim's
    /// `host_last_hit_region` is overwritten by a later connect.
    /// Meaningless until the first connect; the HUD reads it only
    /// when `computeHitmarkerIntensity > 0`.
    last_hit_was_headshot: bool,
    /// Whether that connect killed, captured at the same instant.
    last_hit_killed: bool,

    /// Shows other people a game that is played here.
    announcement: nearby.Announcement,

    // True until we observe Cmd+Q or some external close request.
    running: bool,

    // Held for the matching `deinit`. Borrowed; the engine does not
    // free the gpa itself.
    gpa: std.mem.Allocator,
};

/// Initialise an `Engine` in place. The struct is ~few-KB once the
/// `EventRing` is in line so we honour CLAUDE rule 13 / 14 and take an
/// out-pointer + `noinline`.
///
/// `gpa` is borrowed for the lifetime of the engine; `deinit` calls
/// it back to free the heap allocations. After `initInPlace` returns,
/// the caller arms its sentinel allocator and the engine touches the
/// gpa no further until `deinit`. `description` is only read here.
pub noinline fn initInPlace(
    self: *Engine,
    gpa: std.mem.Allocator,
    io: std.Io,
    net_config: net_cli.Config,
    description: *const map_bake.MapDesc,
    guns: []const rifle.Gun,
    game: *const gameplay.Game,
) !void {
    if (description.look == .own) assert(game.finishMap != null);
    // Field by field, to keep a struct literal off the stack. The clock
    // comes first because every other module asserts it runs.
    self.gpa = gpa;
    self.game = game;
    self.overlay = null;
    clock.init();

    if (on_phone) {
        initPhone(self, net_config.phone);
    } else {
        initWindow(self, net_config.screen);
        initView(self, &net_config);
    }

    try initWorld(self, gpa);
    errdefer freeWorld(self, gpa);

    try bakeMap(self, gpa, description);
    errdefer gpa.destroy(self.map_pool);

    try initCollision(self, gpa);
    errdefer freeCollision(self, gpa);

    var light: [][2]f32 = &.{};
    defer gpa.free(light);
    const surface = try lightMap(self, gpa, description, net_config.director, &light);
    errdefer freeStage(self, gpa);

    try initSimRings(self, gpa);
    errdefer freeSimRings(self, gpa);

    self.bot_count = net_config.bot_count + net_config.teammate_count;

    try initHistories(self, gpa, net_config.mode);
    errdefer freeHistories(self, gpa);

    initSim(self);
    self.sim.rules = game.rules;

    // Before the window shows, so its first events land in a zeroed state.
    commands.initInPlace(&self.input_state);

    mouse.initInPlace(&self.mouse_capture);

    try initLevelGraphics(self, description, &surface, light);
    self.camera = gfx_camera.Camera.fromSpawnPair(
        maps.active.spawns[0],
        maps.active.spawns[1],
    );

    try initHud(self);
    try initFx(self);
    try initPeerGraphics(self);
    try initRifle(self, gpa, guns);
    initPanel(self, guns, net_config.phone.buttons.contains(.settings), if (net_config.mode == .client) 0 else game.levels);
    try initLook(self, description, io, net_config.look);

    try initAudio(self, gpa);
    errdefer gpa.destroy(self.mixer);

    initCounters(self);
    initTimers(self);

    try initNet(self, gpa, net_config);
    initTeams(self, &net_config);
    if (self.bot_count > 0) try game.startBots(game.context, self);
    if (self.net_config.mode == .client) {
        if (game.follow) |follow| follow(game.context, self);
    }

    showAndCapture(self);
    diagnostics.logStartupBanner(self);
}

/// Bring up AppKit: the app, the window, its input ring and the quit path.
fn initWindow(self: *Engine, screen: ?u32) void {
    // 1. NSApp
    self.ns_app = cocoa.initApplication();

    // 2. Window
    self.window = cocoa.createWindow(.{});
    // A screen that is not there leaves the window where it is.
    if (screen) |number| _ = cocoa.placeOnScreen(&self.window, number);

    // 3. Input wiring. The owner outlives the view because both live
    // inside `Engine` and the `Engine` outlives the run loop.
    self.input_ring = .{};
    self.input_owner = .{ .ring = &self.input_ring };

    input.registerInputViewClass();

    // 3a. Quit plumbing. We bind `running` to `true` *before* the
    // delegate is wired so a stray callback during `setDelegate:`
    // can't observe an uninitialised flag (AppKit shouldn't fire
    // those mid-attach, but we assert positively per CLAUDE rule
    // 11). The delegate is then attached to both NSApp (for Cmd+Q)
    // and the window (for the red close button + Cmd+W).
    self.running = true;
    self.quit_owner = .{
        .running = &self.running,
        // perf lever 3: re-establish input routing + the drawable
        // size after AppKit's fullscreen reparent. Wired unconditionally
        // (even when `FULLSCREEN_ON_LAUNCH` is false) so a user-driven
        // green-button fullscreen is handled too; it only fires on an
        // actual `windowDidEnterFullScreen:`.
        .entered_fullscreen_fn = &enteredFullScreenThunk,
        .entered_fullscreen_context = self,
    };

    app_delegate.registerDelegateClass();
    self.delegate = app_delegate.createDelegate(&self.quit_owner);
    cocoa.setApplicationDelegate(self.ns_app, self.delegate);
    cocoa.setWindowDelegate(&self.window, self.delegate);

    // 3b. Vsync pacing handles (perf lever 2). The CADisplayLink and
    // its target are created in `run` (they need the content view, built
    // below, and must be added to the run loop `[NSApp run]` services).
    // Null the ids now and leave the owner undefined: nothing reads them
    // before `run` fully populates them, and the ObjC `step:` callback
    // they back cannot fire until the link is added to the run loop.
    self.display_link = null;
    self.display_link_target = null;
    self.display_link_owner = undefined;
}

/// Put our view in the window and a Metal layer in the view.
fn initView(self: *Engine, net_config: *const net_cli.Config) void {
    // Install a minimal main menu. Without this, AppKit has nowhere
    // to dispatch Cmd+Q (it walks the menu tree looking for a
    // matching `keyEquivalent`), so the keystroke falls through to
    // the view's `keyDown:` and `[NSApp terminate:]` is never
    // called — which means our delegate never runs. The single
    // "Quit frag" item is enough to wire the system path.
    cocoa.installMinimalMainMenu(self.ns_app, "frag");

    const content_size = cocoa.getContentSize(&self.window);
    const view_frame = metal_api.CGRect{
        .origin = .{ .x = 0, .y = 0 },
        .size = content_size,
    };
    self.ns_view = input.createInputView(&self.input_owner, view_frame);
    cocoa.setContentView(&self.window, self.ns_view);

    // Route keyboard events to our subclass. Without this AppKit's
    // default first responder swallows `keyDown:` and beeps. The
    // tracking area handles `mouseMoved:` independently of first
    // responder status, so motion events work either way.
    const made_first = cocoa.makeFirstResponder(&self.window, self.ns_view);
    assert(made_first);

    // 4. Metal renderer — needs the view's layer to be settable, which
    // happens after `setContentView:` because `setLayer:` is what we
    // actually set during init.
    metal.initInPlace(&self.renderer, self.ns_view, content_size, self.window.scale_factor);
    self.display_sync = net_config.display_sync;
    self.sync_changed_ns = 0;
    metal.setDisplaySync(&self.renderer, self.display_sync);
    self.touch.initInPlace(.{ .width = @floatCast(content_size.width), .height = @floatCast(content_size.height) }, .{ .buttons = .empty });

    // perf lever 3: arm the one-shot fullscreen latch. Consumed on
    // the first display-link tick (`stepThunk`) so the toggle fires
    // under a pumping `[NSApp run]`, not here mid-init. `--windowed`
    // skips it.
    self.fullscreen_pending = limits.FULLSCREEN_ON_LAUNCH and !net_config.windowed;
}

/// `initWindow` and `initView` on an iPhone. UIKit is running by now, and
/// there is nothing to quit, resize or capture.
fn initPhone(self: *Engine, kit: touches.Kit) void {
    const screen = uikit.openScreen();
    self.ns_app = objc.msg0(objc.Id, objc.cls("UIApplication"), objc.sel("sharedApplication"));
    self.window = .{ .ns_window = screen.window, .scale_factor = screen.scale };
    self.ns_view = screen.view;
    self.input_ring = .{};
    self.input_owner = .{ .ring = &self.input_ring };
    self.touch.initInPlace(phoneArea(self), kit);
    self.touch.aim_helps = uikit.isSwitchedOn(AIM_HELP_KEY);
    self.motion.initInPlace();
    self.hits_felt = 0;
    if (kit.vibrates) haptics.init();

    self.running = true;
    self.quit_owner = .{ .running = &self.running };
    self.delegate = null;
    self.display_link = null;
    self.display_link_target = null;
    self.display_link_owner = undefined;
    self.fullscreen_pending = false;

    metal.initInPlace(&self.renderer, self.ns_view, screen.size, screen.scale);
    self.display_sync = true;
    self.sync_changed_ns = 0;
}

/// Its switch is in `build/ios.zig`.
const AIM_HELP_KEY = "aim_help";

fn phoneArea(self: *const Engine) touches.Area {
    const size = uikit.viewSize(self.ns_view);
    const insets = uikit.safeInsets(self.ns_view);
    assert(size.width > 0);
    return .{
        .width = @floatCast(size.width),
        .height = @floatCast(size.height),
        .left = @floatCast(insets.left),
        .right = @floatCast(insets.right),
        .top = @floatCast(insets.top),
        .bottom = @floatCast(insets.bottom),
    };
}

fn onTouch(context: *anyopaque, touch: uikit.Touch) void {
    const self: *Engine = @ptrCast(@alignCast(context));
    const at: touches.Point = .{ .x = touch.x, .y = touch.y };
    switch (touch.phase) {
        // On the panel a finger is the click of a mouse. One that was already
        // down when it opened is still the controls' to lift.
        .began => if (self.panel.open) self.input_ring.push(.{
            .tag = .mouse_button_down,
            .timestamp_ns = touch.timestamp_ns,
            .data = .{ .mouse_button = .{ .button = .left, .x = at.x, .y = at.y, .click_count = 1 } },
        }) else self.touch.press(&self.input_ring, touch.id, at, touch.timestamp_ns),
        .moved => self.touch.move(&self.input_ring, touch.id, at, touch.timestamp_ns),
        .ended => self.touch.lift(&self.input_ring, touch.id, touch.timestamp_ns),
    }
}

/// Before a frame reads its input: what the phone's sensors felt since the
/// last one, and what the player's hands should feel of it.
pub fn feelPhone(self: *Engine) void {
    // A server only bends its own player's shots. On a client this would show
    // hits that do not count.
    const decides = self.net == null or self.net.?.mode == .server;
    self.sim.host_aim_help_rad = if (decides) self.touch.aimHelp(self.input_state.look_scale) else 0;
    if (self.touch.kit.vibrates) vibrate(self);
    if (!self.touch.kit.motion) return;
    const right: f32 = switch (uikit.side()) {
        .bottom_right => -1,
        .bottom_left => 1,
    };
    for (0..limits.MAX_MOTION_SAMPLES) |_| {
        const sample = sensors.take() orelse break;
        self.motion.feel(&self.input_ring, &.{
            .timestamp_ns = sample.timestamp_ns,
            .turn = sample.turn,
            .gravity = sample.gravity,
            .push = sample.push,
            .landed_ns = self.touch.landed_ns,
            .zoomed = self.input_state.zoomed,
            .right = math.Vec3.init(0, right, 0),
        }, self.touch.motionAims() and self.input_state.settings.tilt_aims);
    }
}

/// A tap for a hit, a thud for a kill and a hard jolt for a wound.
fn vibrate(self: *Engine) void {
    assert(self.touch.kit.vibrates);
    const jolt = self.sim.combat.jolt(&self.hits_felt, vitals.HOST_INDEX) orelse return;
    // The sensors must not take it for a tap.
    self.motion.expectBuzz(clock.nowNanoseconds());
    switch (jolt) {
        .hit => haptics.play(.light, 0.7),
        .kill => haptics.play(.heavy, 0.8),
        .hurt => {
            haptics.play(.heavy, 1);
            haptics.play(.rigid, 1);
        },
    }
    assert(self.hits_felt == self.sim.combat.total);
}

/// UIKit runs the main loop from here on.
fn listenToPhone(self: *Engine) void {
    assert(self.display_link != null);
    uikit.listen(.{ .context = self, .touch = onTouch, .layout = onPhoneLayout, .pause = onPhonePause });
    if (!self.touch.kit.motion) return;
    // Without sensors the thumb still aims.
    if (sensors.init()) sensors.setRunning(true);
}

/// The next frame notices the new size (`metal.ensureDepthTexture`).
fn onPhoneLayout(context: *anyopaque) void {
    const self: *Engine = @ptrCast(@alignCast(context));
    self.touch.area = phoneArea(self);
    const pixels = metal.syncDrawableSize(&self.renderer, self.ns_view, self.window.scale_factor);
    assert(pixels.width > 0);
}

/// The match waits while something else is in front of it.
fn onPhonePause(context: *anyopaque, paused: bool) void {
    const self: *Engine = @ptrCast(@alignCast(context));
    assert(self.display_link != null);
    sensors.setRunning(!paused);
    if (paused) {
        self.touch.liftAll(&self.input_ring, clock.nowNanoseconds());
        // iOS may end the app without another word.
        keepSettings(self);
        self.motion.initInPlace();
    } else {
        // They may come from there.
        self.touch.aim_helps = uikit.isSwitchedOn(AIM_HELP_KEY);
        reopenHost(self);
    }
    vsync.setPaused(self.display_link, paused);
    coreaudio.setPaused(&self.audio, paused);
}

/// Allocate the ECS world and the snapshot ring.
fn initWorld(self: *Engine, gpa: std.mem.Allocator) !void {
    // 5. ECS world + components. Allocated before snapshots so the
    // component IDs (which the snapshot writer reads) exist before
    // the snapshot ring is initialised.
    self.world = try gpa.create(archetype.World);
    errdefer gpa.destroy(self.world);
    archetype.worldInitInPlace(self.world);
    self.component_ids = components.register(self.world);

    // 6. Snapshot ring — ~225 KiB; heap-allocated per CLAUDE rule 14.
    self.snapshots = try gpa.create(snapshot.Snapshots);
    errdefer gpa.destroy(self.snapshots);
    snapshot.snapshotsInitInPlace(self.snapshots);
}

fn freeWorld(self: *Engine, gpa: std.mem.Allocator) void {
    gpa.destroy(self.snapshots);
    gpa.destroy(self.world);
}

/// Check the map description, bake it, and make it the active map.
fn bakeMap(self: *Engine, gpa: std.mem.Allocator, description: *const map_bake.MapDesc) !void {
    // 7. Map bake. The description is
    // validated as untrusted input and expanded into a pool allocated
    // here, before `main` arms the sentinel. A rejected map stops init
    // with a named error before Metal buffers or the BVH see it.
    self.map_pool = try gpa.create(map_bake.MapPool);
    errdefer gpa.destroy(self.map_pool);

    const t_map_start = clock.nowNanoseconds();
    const baked_map = map_bake.bake(self.map_pool, description) catch |err| {
        std.debug.print("frag: map rejected at init: {s}\n", .{@errorName(err)});
        return err;
    };
    self.map_bake_ns = clock.nowNanoseconds() - t_map_start;
    maps.activate(baked_map);
}

/// Build what the sim collides with, and the pool its light is baked into.
fn initCollision(self: *Engine, gpa: std.mem.Allocator) !void {
    // 8. Static level geometry — BVH and per-vertex AO. Built
    // *before* sim init so `simInitInPlace` can hand the BVH
    // pointer to the player's capsule sweep. The vertex/index
    // slices live in `.rodata`; only the BVH and AO pool need
    // heap allocations. The budgets are < 20 ms BVH + < 30 ms AO
    // = < 50 ms total; we measure both and stash the results so
    // the startup banner can print them.
    self.bvh = try gpa.create(accel.Bvh);
    errdefer gpa.destroy(self.bvh);

    const t_bvh_start = clock.nowNanoseconds();
    geom.buildTree(self.bvh, maps.active);
    self.bvh_build_ns = clock.nowNanoseconds() - t_bvh_start;

    self.ao = try gpa.create(occlusion.AoPool);
    errdefer gpa.destroy(self.ao);
    occlusion.initInPlace(self.ao);
}

fn freeCollision(self: *Engine, gpa: std.mem.Allocator) void {
    gpa.destroy(self.ao);
    gpa.destroy(self.bvh);
}

/// Bake the light. For the outdoor shader `light` receives it, one pair per
/// drawn vertex, and the caller frees it.
fn lightMap(
    self: *Engine,
    gpa: std.mem.Allocator,
    description: *const map_bake.MapDesc,
    director: bool,
    light: *[][2]f32,
) !outdoor.Surface {
    assert(light.len == 0);
    assert(maps.active.vertices.len > 0);
    self.stage = null;
    self.relighter = null;
    const t_ao_start = clock.nowNanoseconds();
    defer self.ao_bake_ns = clock.nowNanoseconds() - t_ao_start;
    const moves = director and description.parts.len > 0;
    if (description.look == .own) {
        assert(!moves);
        return self.game.finishMap.?(self.game.context, self.map_pool, self.ao);
    }
    if (!description.look.outdoors()) {
        // Only that shader can draw a piece away from where it was baked.
        if (moves) return error.MovingMapNeedsSkylineLook;
        const painted = try map_bake.paintWaysUp(self.map_pool, description);
        occlusion.bakeFromMesh(self.ao, self.bvh, painted.vertices);
        return .{ .vertices = painted.vertices, .indices = painted.indices, .light = self.ao.slice() };
    }
    const canvas = try gpa.create(canvases.Canvas);
    // A map that moves needs it again for every new layout.
    defer if (self.relighter == null) gpa.destroy(canvas);
    const surface = try outdoor.finish(canvas, description, self.map_pool, self.bvh, self.ao);
    light.* = try gpa.alloc([2]f32, surface.vertices.len);
    outdoor.packLight(canvas, light.*);
    if (!moves) return surface;
    const stage = try gpa.create(stages.Stage);
    errdefer gpa.destroy(stage);
    stage.initInPlace(maps.active, self.map_pool.vertices[0..maps.active.vertices.len], self.map_pool.pieces[0..maps.active.pieces.len], self.bvh);
    self.relighter = try outdoor.Relighter.init(gpa, canvas, &surface, description);
    self.stage = stage;
    return surface;
}

fn freeStage(self: *Engine, gpa: std.mem.Allocator) void {
    assert((self.stage == null) == (self.relighter == null));
    if (self.relighter) |*relighter| {
        const canvas = relighter.canvas;
        relighter.deinit(gpa);
        gpa.destroy(canvas);
    }
    if (self.stage) |stage| gpa.destroy(stage);
    self.relighter = null;
    self.stage = null;
}

/// Light the drawn map for the next `layout`, into the buffer no frame reads.
/// `added` is what the layout has that was never drawn before. Slow, so call it
/// away from the main thread, and never from two threads at once.
pub fn lightLayout(self: *Engine, tree: *const accel.Bvh, layout: *const geom.Layout, added: ?*const additions.Filling, cancelled: *const std.atomic.Value(bool)) void {
    assert(self.stage != null);
    assert(tree != self.bvh);
    self.relighter.?.run(tree, &.{
        .layout = layout,
        .added = added,
        .out = gfx_buffers.spareLight(&self.mesh),
        .cancelled = cancelled,
    });
}

/// Draw the map with the light `lightLayout` made from now on, and with
/// whatever it `added`.
pub fn showLayout(self: *Engine, added: ?*const additions.Filling) void {
    assert(self.stage != null);
    assert(self.relighter != null);
    if (added) |new| {
        const canvas = self.relighter.?.canvas;
        gfx_buffers.loadAddition(&self.mesh, self.relighter.?.slotPiece(new.slot), canvas.vertices, canvas.indices);
    }
    gfx_buffers.turnLight(&self.mesh);
}

/// Allocate everything the sim writes each tick.
fn initSimRings(self: *Engine, gpa: std.mem.Allocator) !void {
    // 8.4. Decal ring (Pass 7.3). ~24 KiB heap allocation; lives
    // for the engine's lifetime, accumulates hitscan decals across
    // ticks. Initialised empty; the snapshot writer copies its
    // live entries into `WorldSnapshot.decals[]` every tick.
    self.decal_ring = try gpa.create(decal.DecalRing);
    errdefer gpa.destroy(self.decal_ring);
    decal.initInPlace(self.decal_ring);

    // 8.4b. Tracer ring (Pass 7.4). ~6 KiB heap allocation; lives
    // for the engine's lifetime alongside the decal ring. Each
    // hitscan shot pushes one tracer here, and `writeSnapshot`
    // copies live entries into the per-tick `WorldSnapshot.tracers[]`
    // for the FX pass to consume.
    self.tracer_ring = try gpa.create(tracer.TracerRing);
    errdefer gpa.destroy(self.tracer_ring);
    tracer.initInPlace(self.tracer_ring);

    // 8.4b'. Hit-spark ring — the body-hit complement to the decal
    // ring. ~3 KiB; lives for the engine's lifetime alongside the
    // tracer ring. The local player's connecting `.capsule` shots
    // push one spark each here, and `writeSnapshot` copies live
    // entries into `WorldSnapshot.hit_sparks[]` for the FX pass.
    // Attached to sim below via `simAttachHitSparkRing`.
    self.hit_spark_ring = try gpa.create(hit_spark.HitSparkRing);
    errdefer gpa.destroy(self.hit_spark_ring);
    hit_spark.initInPlace(self.hit_spark_ring);

    // 8.4c. Audio event SPSC ring (Pass 7.5.1). ~12 KiB; lives for
    // the engine's lifetime. Decouples sim from the audio thread
    // so events fired in 2-substep frames are never lost (the bug
    // that motivated the refactor; see `audio/event_ring.zig`).
    // Allocated before sim init because `simInitInPlace` borrows
    // the pointer; allocated before mixer init because
    // `audio_mixer.initInPlace` does too.
    self.audio_event_ring = try gpa.create(audio_event.AudioEventRing);
    errdefer gpa.destroy(self.audio_event_ring);
    audio_event.initInPlace(self.audio_event_ring);

    // 8.4d. Pass 8.7.2 — per-peer Player simulation state. Allocated
    // unconditionally (offline / client modes never call
    // `simAttachPeerPlayers`, leaving the allocation effectively
    // unused; the alternative — conditional allocation — would
    // complicate `deinit` ordering and the freed-vs-leaked dance).
    // ~3.3 KiB cost is invisible at the engine level.
    //
    // Pass 7.6 — also reused by the offline `--bots N` path
    // (active slots `[0, bot_count)` carry bot capsules).
    self.peer_players = try gpa.create(peers.PeerPlayers);
    errdefer gpa.destroy(self.peer_players);
    peers.peerPlayersInitInPlace(self.peer_players);
}

fn freeSimRings(self: *Engine, gpa: std.mem.Allocator) void {
    gpa.destroy(self.peer_players);
    gpa.destroy(self.audio_event_ring);
    gpa.destroy(self.hit_spark_ring);
    gpa.destroy(self.tracer_ring);
    gpa.destroy(self.decal_ring);
}

/// Allocate the history this side of the wire needs, if any.
fn initHistories(self: *Engine, gpa: std.mem.Allocator, mode: net_cli.Mode) !void {
    // 8.4e. Pass 8.7.3 — client-side input history ring. Conditional
    // on client mode because the ring is only meaningful when there's
    // a server to reconcile against; server / offline modes leave it
    // null and skip the per-tick record. The conditional shape is
    // safe here — `deinit` checks for null before destroying.
    //
    // Allocated *before* `simInitInPlace` so the attach call can
    // hand sim the pointer in the same code block (avoids the
    // "forgot to attach" failure mode where the pointer is
    // allocated but sim never sees it).
    self.input_history = null;
    self.others = null;
    if (mode == .client) {
        const h = try gpa.create(input_log.InputHistory);
        errdefer gpa.destroy(h);
        input_log.inputHistoryInitInPlace(h);

        const others = try gpa.create(playback.Playback);
        others.initInPlace();

        self.input_history = h;
        self.others = others;
    }

    // 8.4f. Pass 8.7.6 — server-side player capsule history ring.
    // Conditional on server mode for the same reason
    // `input_history` is conditional on client mode: the ring
    // only earns its 262 KiB on the side that consumes it. The
    // client trusts the server's hit calls and never rewinds;
    // offline has no remote peers to rewind. `deinit` checks
    // for null before destroying.
    //
    // Allocated *before* `simInitInPlace` so the attach call can
    // hand sim the pointer in the same code block (same idiom
    // as `input_history`).
    self.player_history = null;
    if (mode == .server) {
        const h = try gpa.create(pose_history.PlayerHistory);
        errdefer gpa.destroy(h);
        pose_history.playerHistoryInitInPlace(h);
        self.player_history = h;
    }
    // One side predicts and the other rewinds; nobody does both.
    if (self.input_history != null) assert(self.player_history == null);
}

fn freeHistories(self: *Engine, gpa: std.mem.Allocator) void {
    if (self.player_history) |h| gpa.destroy(h);
    if (self.input_history) |h| gpa.destroy(h);
    if (self.others) |others| gpa.destroy(others);
}

/// Start the sim on the baked map and attach its rings.
fn initSim(self: *Engine) void {
    // 8.5. Sim tick driver — borrows the world / snapshot / id
    // triple plus the BVH for capsule-vs-mesh sweep and the decal
    // ring for hitscan emit. The host spawns exactly as it respawns
    // (`respawn.respawnHost`): through `peerSpawnForSlot(0)`, so the
    // map's spawn facing applies to the first life too.
    const spawn = peers.peerSpawnForSlot(0);
    tick.simInitInPlace(
        &self.sim,
        self.world,
        self.snapshots,
        self.component_ids,
        self.bvh,
        self.decal_ring,
        self.tracer_ring,
        self.audio_event_ring,
        spawn.position,
        spawn.yaw,
    );

    // perf lever 4: seed the render-rate view angle from
    // the authoritative spawn pose so the decoupled camera starts equal
    // to `sim.player` and then tracks it. `frame_loop.updateViewAngle`
    // advances these every frame off the live mouse delta.
    self.view_yaw = self.sim.player.yaw;
    self.view_pitch = self.sim.player.pitch;

    // Pass 8.7.2: in server mode, wire sim's peer-apply loop into
    // net's per-peer input ring. The trio (peer_players, ctx,
    // lookup) is attached together; sim's `simAttachPeerPlayers`
    // asserts the both-or-neither invariant on the ctx/lookup
    // pair. Offline + client modes leave sim's pointers null so
    // `tickOnce` short-circuits the apply path and the snapshot
    // writer behaves exactly as in Pass 7.
    //
    // The actual `net` pointer + attach call happens *after* the
    // `NetState` allocation in step 9b below — we keep the
    // peer_players allocation here (near the other sim-state rings)
    // for cache locality with the rest of sim's borrowed pointers,
    // and defer the attach until net exists.
    tick.simAttachPeerPlayers(&self.sim, null, null, null);
    // Pass 8.7.3: client mode wires the input history into sim so
    // `tickOnce` records each predicted tick for the reconciler.
    // Server / offline modes leave it null (the allocation above
    // is also null in those modes), and `tickOnce` short-circuits
    // on null — the offline path stays bit-for-bit identical to
    // Pass 7.
    tick.simAttachInputHistory(&self.sim, self.input_history);
    if (self.others) |others| self.sim.shown = &others.gunfire.shown;
    // Opponent hit-spark FX ring — attached unconditionally because
    // the engine always renders. The local player's connecting
    // `.capsule` shots flash a spark on the struck opponent; the
    // snapshot writer then copies live sparks into the per-tick
    // snapshot for the FX pass. Headless paths (replay / soak /
    // tests) never attach one, so sim's pointer stays null there.
    tick.simAttachHitSparkRing(&self.sim, self.hit_spark_ring);

    // Pass 8.7.6: server mode wires the player capsule history
    // into sim so `tickOnce` records the just-published player
    // block after each publish. Client / offline modes leave it
    // null (the allocation above is also null in those modes),
    // and `tickOnce` short-circuits on null — the client /
    // offline path stays bit-for-bit identical to Pass 8.7.5.
    tick.simAttachPlayerHistory(&self.sim, self.player_history);
}

/// The level's own shaders, or null for a map that no look can repaint.
fn outdoorSource(description: *const map_bake.MapDesc) ?[:0]const u8 {
    assert(description.brushes.len > 0);
    return switch (description.look) {
        .plain, .own => null,
        .skyline => gfx_shaders.outdoorMap(true),
        .rooftop => gfx_shaders.outdoorMap(false),
    };
}

/// The shaders of the figures, which a sun map shades if there is one.
fn figureSource(self: *const Engine) [:0]const u8 {
    if (self.game.figure_msl) |own| {
        assert(self.sun != null);
        return own;
    }
    return if (self.sun != null) gfx_shaders.peer_outdoor_msl else gfx_shaders.peer_msl;
}

fn initLook(self: *Engine, description: *const map_bake.MapDesc, io: std.Io, name: ?[]const u8) !void {
    try looks.initInPlace(&self.look, &.{
        .io = io,
        .name = name orelse looks.named[0].name,
        .worn = name != null,
        .device = self.renderer.device,
        .formats = .{
            .color = self.renderer.color_format,
            .depth = self.renderer.depth_format,
            .surface = self.renderer.surface_format,
            .sample_count = limits.EDGE_SAMPLES,
        },
        .map_msl = outdoorSource(description),
        .player_msl = figureSource(self),
        .now_ns = clock.nowNanoseconds(),
    });
}

/// Upload the level and build the pipeline and sun shadows that draw it.
fn initLevelGraphics(
    self: *Engine,
    description: *const map_bake.MapDesc,
    surface: *const outdoor.Surface,
    light: []const [2]f32,
) !void {
    // 8b. Phase 6.1 — GPU buffers, opaque PSO, camera. Order:
    //   * Upload the visual mesh, which can extend beyond collision.
    //   * PSO build second — dominated by MSL compile (a few ms
    //     in `ReleaseFast`).
    //   * Camera last — pure data, no allocations.
    gfx_buffers.initInPlace(
        &self.mesh,
        self.renderer.device,
        surface.vertices,
        surface.indices,
        surface.light,
    );
    if (description.look.outdoors()) {
        const pieces = if (self.stage != null) surface.pieces[0..surface.piece_count] else &.{};
        gfx_buffers.attachLight(&self.mesh, self.renderer.device, light, pieces);
    }

    const t_pso_start = clock.nowNanoseconds();
    try gfx_pipelines.initOpaqueSource(
        &self.opaque_pso,
        self.renderer.device,
        self.renderer.color_format,
        self.renderer.depth_format,
        self.renderer.surface_format,
        limits.EDGE_SAMPLES,
        if (description.look == .own) self.game.map_msl.? else outdoorSource(description) orelse gfx_shaders.opaque_msl,
    );
    self.pso_build_ns = clock.nowNanoseconds() - t_pso_start;
    self.opaque_pso.build_ns = self.pso_build_ns;

    self.sun = null;
    if (description.look != .plain) {
        // Typed, so the optional itself is set and only its payload is undefined.
        self.sun = @as(gfx_sun_map.SunMap, undefined);
        try gfx_sun_map.initInPlace(&self.sun.?, &.{
            .device = self.renderer.device,
            .queue = self.renderer.command_queue,
            .pso = &self.opaque_pso,
            .mesh = &self.mesh,
            .bounds_min = maps.active.bounds_min,
            .bounds_max = maps.active.bounds_max,
            .sun_dir = maps.active.sun_dir,
        });
    }
    if (self.game.overlay != null) metal.keepScene(&self.renderer);
    if (self.game.initGraphics) |initGraphics| {
        try initGraphics(self.game.context, self.renderer.device, .{
            .color = self.renderer.color_format,
            .depth = self.renderer.depth_format,
            .surface = self.renderer.surface_format,
            .sample_count = limits.EDGE_SAMPLES,
        });
    }
}

/// Draw other vertices in place of the level's from `first` on, starting with
/// the next frame. For a game whose level changes; it changes the collision
/// mesh itself. Waits for the frame that the GPU is still drawing.
pub fn redrawLevel(self: *Engine, first: u32, vertices: []const mesh.Vertex, light: []const f32) void {
    assert(self.stage == null);
    assert(vertices.len == light.len);
    _ = gfx_frame.waitForInFlightFrame(&self.renderer);
    gfx_buffers.rewrite(&self.mesh, first, vertices, light);
    if (self.sun) |*sun| sun.stale = true;
}

fn initHud(self: *Engine) !void {
    // 8c. Phase 6.2 — render graph + HUD. Order:
    //   * HUD PSO before render graph because the graph is rebuilt
    //     every frame and reads no PSO state at construction time.
    //   * HUD frame initialised empty; first `update()` happens at
    //     the top of the first frame.
    const t_hud_pso_start = clock.nowNanoseconds();
    try gfx_pipelines.hudInitInPlace(
        &self.hud_pso,
        self.renderer.device,
        gfx_pipelines.hud_program,
        self.renderer.color_format,
        self.renderer.depth_format,
        self.renderer.surface_format,
        limits.EDGE_SAMPLES,
    );
    self.hud_pso_build_ns = clock.nowNanoseconds() - t_hud_pso_start;
    self.hud_pso.build_ns = self.hud_pso_build_ns;

    gfx_rg.graphInitInPlace(&self.graph);
    gfx_hud.initInPlace(&self.hud);
    self.combat_hud.initInPlace();
    self.side_asked_ns = 0;
    self.sensitivity_seen = self.input_state.settings.sensitivity;
    self.sensitivity_changed_ns = 0;
    self.steps.initInPlace();
    try self.glyph_atlas.initInPlace(self.renderer.device, limits.HUD_SCALE * @as(f32, @floatCast(self.renderer.drawable_pixels.height)));
    self.resize_count = 0;
}

fn initFx(self: *Engine) !void {
    // 8d. Phase 7 Pass 7.4 — FX pass. Build the PSO (MSL compile +
    // pipeline + depth-stencil), allocate the per-in-flight-frame
    // `MTLBuffer` ring (MAX_DRAWABLES * MAX_FX_INSTANCES * 64 B on
    // the GPU's unified heap), and zero-init the CPU-side staging
    // frame. Order: PSO first because it can fail (MSL compile
    // error); buffers second (only `newBufferWithLength:` calls,
    // can't fail in practice on Apple Silicon); staging last.
    const t_fx_pso_start = clock.nowNanoseconds();
    try gfx_pipelines.fxInitInPlace(
        &self.fx_pso,
        self.renderer.device,
        self.renderer.color_format,
        self.renderer.depth_format,
        self.renderer.surface_format,
        limits.EDGE_SAMPLES,
    );
    self.fx_pso_build_ns = clock.nowNanoseconds() - t_fx_pso_start;
    self.fx_pso.build_ns = self.fx_pso_build_ns;
    try gfx_smoke.initInPlace(&self.smoke, self.renderer.device, self.fx_pso.library);

    gfx_fx.fxBuffersInitInPlace(&self.fx_buffers, self.renderer.device);
    gfx_fx.fxFrameInitInPlace(&self.fx_frame);
}

fn initPeerGraphics(self: *Engine) !void {
    // 8d.1 Pass 7.7 — peer-capsule render pass. PSO build is the
    // dominant cost (~ms MSL compile); the static capsule mesh
    // upload is microseconds (~5 KiB total) and the per-in-
    // flight-frame instance ring is one `newBufferWithLength:` per
    // slot. Ordered after FX so a failure in either PSO build
    // surfaces at the same point in init for diagnostic ease.
    const t_peer_pso_start = clock.nowNanoseconds();
    try gfx_pipelines.solidInitInPlace(
        &self.peer_pso,
        self.renderer.device,
        .{
            .msl = figureSource(self),
            .vertex = gfx_shaders.peer_vertex_fn_name,
            .fragment = gfx_shaders.peer_fragment_fn_name,
        },
        self.renderer.color_format,
        self.renderer.depth_format,
        self.renderer.surface_format,
        limits.EDGE_SAMPLES,
    );
    self.peer_pso_build_ns = clock.nowNanoseconds() - t_peer_pso_start;
    self.peer_pso.build_ns = self.peer_pso_build_ns;

    gfx_peers.peerBuffersInitInPlace(&self.peer_buffers, self.renderer.device, self.game.species);
    gfx_peers.peerFrameInitInPlace(&self.peer_frame);
    if (self.sun) |*sun| try gfx_sun_map.attachFigures(sun, self.renderer.device, self.peer_pso.library);
}

/// `has_settings` is whether the game has any. A Mac opens them with a key.
/// `levels` is how many this player may choose from. A guest may not.
fn initPanel(self: *Engine, guns: []const rifle.Gun, has_settings: bool, levels: u32) void {
    assert(guns.len > 0);
    assert(guns.len <= GUN_KINDS);
    var titles: [GUN_KINDS]?[]const u8 = @splat(null);
    for (guns) |*gun| titles[@backingInt(gun.kind)] = gun.title;
    self.panel.initInPlace(.{ .has_settings = has_settings, .tilts = on_phone and self.touch.kit.motion, .titles = titles, .suppressor = self.game.rules.suppressors, .flashlight = self.game.light != null, .levels = levels });
}

/// The first of `guns` is held at the start.
fn initRifle(self: *Engine, gpa: std.mem.Allocator, guns: []const rifle.Gun) !void {
    assert(guns.len > 0);
    const gun = &guns[0];
    // 8d.2 The first-person rifle, drawn with the same kind of pipeline.
    try gfx_pipelines.solidInitInPlace(
        &self.viewmodel_pso,
        self.renderer.device,
        .{
            .msl = gfx_shaders.viewmodel_msl,
            .vertex = gfx_shaders.viewmodel_vertex_fn_name,
            .fragment = gfx_shaders.viewmodel_fragment_fn_name,
        },
        self.renderer.color_format,
        self.renderer.depth_format,
        self.renderer.surface_format,
        limits.EDGE_SAMPLES,
    );
    self.gun_fits = @splat(null);
    self.gun_held = gun.kind;
    for (guns) |*one| {
        const index = @backingInt(one.kind);
        // Two of a kind could not be told apart.
        assert(self.gun_fits[index] == null);
        try gfx_viewmodel.meshInitInPlace(&self.gun_meshes[index], self.renderer.device, gpa, one);
        self.gun_fits[index] = one.fit;
    }
    gfx_viewmodel.initInPlace(&self.viewmodel, &gun.fit);
    // Every command says what the gun shoots like, for the server to apply.
    self.input_state.weapon = gun.kind;
}

fn initAudio(self: *Engine, gpa: std.mem.Allocator) !void {
    // 8e. Phase 7 Pass 7.5 — audio. The mixer is heap-allocated
    // (~1 KiB voice pool + small counters); the CoreAudio backend
    // is inline. Order matters: the mixer must be initialised
    // before the backend so the AU's render callback never sees
    // an uninitialised voice pool. Audio init failures are
    // non-fatal — `audio.armed = false` simply means silence.
    self.mixer = try gpa.create(audio_mixer.Mixer);
    errdefer gpa.destroy(self.mixer);
    audio_mixer.initInPlace(self.mixer, self.snapshots, self.audio_event_ring);

    coreaudio.initInPlace(&self.audio, self.mixer);
}

fn initCounters(self: *Engine) void {
    assert(self.running);
    // 9. Counters. `running` was set in step 3a so the delegate had
    // a valid flag to point at; do not re-initialise here.
    self.frame_index = 0;
    self.frames_dropped = 0;
    self.frame_in_progress = false;
    self.sim_tick_total = 0;
    self.last_fire_ns = 0;
    self.last_observed_shots_fired = 0;
    self.last_hit_ns = 0;
    self.last_observed_capsule_hits = 0;
    self.last_hit_was_headshot = false;
    self.last_hit_killed = false;

    // Frame stats anchor on the current clock; must be after
    // `clock.init()` above.
    frame_stats.initInPlace(&self.stats);
    assert(self.frame_index == 0);
}

/// Wire every timer to the thread that feeds it.
fn initTimers(self: *Engine) void {
    // GPU-frame timing (perf tier 1a). Init the ring, then wire the
    // render path's command-buffer completion handler to it. `bind`
    // resolves the off-thread selectors here on the main thread (the
    // selector cache is not thread-safe) and is the only place that
    // does, so `drawFrame`'s attach + the Metal-thread handler never
    // touch it.
    gpu_stats.initInPlace(&self.gpu_timing);
    gfx_gpu_timer.bind(&self.gpu_timing);

    // Per-pass GPU timing (perf tier 1b). Same shape as perf tier 1a:
    // init the consumer ring, then probe the device for stage-boundary
    // counter sampling and (if supported) wire the resolver to the
    // ring. `init` resolves the off-thread selectors here on the main
    // thread, like `gpu_timer.bind`. When the GPU lacks counter
    // sampling, `init` leaves the feature disabled and every hook is a
    // no-op — the whole-frame perf tier 1a timer above is unaffected.
    pass_stats.initInPlace(&self.pass_timing);
    gfx_gpu_counters.init(self.renderer.device);
    gfx_gpu_counters.bindStats(&self.pass_timing);

    // Frame-time stability gate (perf tier 5). Budget is the live
    // present interval (1 / refresh), so a 120 Hz panel gates at
    // 8.33 ms and a 60 Hz one at 16.67 ms. The renderer probed the
    // refresh during its own init above, so the field is valid here.
    hitch_counter.initInPlace(
        &self.hitches,
        hitch_counter.budgetNanosecondsFromHz(self.renderer.display_refresh_hz),
    );
    // Same interval: a long frame is measured in refresh intervals.
    drawable_pacing.initInPlace(&self.pacing, self.hitches.budget_ns);
    if (on_phone) {
        // An iPhone always hands its buffers back late. With two of them it
        // shows 60 frames a second, and the detector cannot tell when the GPU
        // is busy for more than half a frame.
        self.pacing.raised = true;
        metal.setDrawableCount(&self.renderer, limits.MAX_DRAWABLES);
    }

    // Click-to-photon latency (perf tier 2). Same shape as the GPU
    // timer: init the consumer ring, then wire the render path's present
    // handler to it. `bind` resolves the off-thread selectors here on the
    // main thread (the selector cache is not thread-safe) and is the only
    // place that does, so `drawFrame`'s attach + the Metal-thread handler
    // never touch it.
    latency_stats.initInPlace(&self.latency);
    gfx_present_timer.bind(&self.latency);

    // Audio diagnostic anchor. We seed to *now* so the first
    // `[audio]` line fires ~1 s after the run loop starts, in
    // step with the FPS line.
    self.last_audio_log_ns = clock.nowNanoseconds();
    self.last_net_log_ns = self.last_audio_log_ns;
}

/// Open the network if the command line asked for one.
fn initNet(self: *Engine, gpa: std.mem.Allocator, net_config: net_cli.Config) !void {
    // 9b. Pass 8.6 — network state. Allocated only when CLI asks
    // for it. Init failures (`socket()` errno, OOM) collapse to
    // "continue in offline mode" + a stderr line; the engine
    // stays useful for the rest of its run rather than aborting
    // because of a missing network stack. CLAUDE rule 17.
    self.net_config = net_config;
    // A game whose field changes names itself, and checks the field too.
    if (net_config.map_card.id == 0) self.net_config.map_card.id = maps.fingerprint(maps.active);
    self.net = null;
    self.announcement = .{};
    if (net_config.mode != .offline) {
        const ns = try gpa.create(network.NetState);
        errdefer gpa.destroy(ns);
        const start_tick: u32 = @intCast(self.sim.tick_index);
        network.initInPlace(ns, gpa, self.net_config, start_tick) catch |err| {
            std.debug.print(
                "[net] init failed: {s}; falling back to offline\n",
                .{@errorName(err)},
            );
            gpa.destroy(ns);
            // Mutate the retained config so the banner reports the
            // mode we actually ended up in. `net_config` is value-
            // copied above; safe to overwrite locally.
            self.net_config.mode = .offline;
        };
        if (self.net_config.mode != .offline) self.net = ns;
    }

    // 9c. Pass 8.7.2 — attach sim's peer-apply loop to net's input
    // rings, but *only* in server mode. The client never simulates
    // remote peers in v1 (Pass 8.7.3 will add interp); offline
    // doesn't have a `NetState` at all. Both non-server branches
    // leave sim's peer-players pointer null and the apply loop is
    // a no-op.
    if (self.net) |ns| {
        if (ns.mode == .server) {
            tick.simAttachPeerPlayers(
                &self.sim,
                self.peer_players,
                @ptrCast(ns),
                network.netLookupInputForSim,
            );
            announce(self);
        }
    }
}

/// Let others find the game. Without that they need its address.
fn announce(self: *Engine) void {
    assert(self.net.?.mode == .server);
    const service = self.net_config.service orelse return;
    self.announcement.start(service, self.net_config.listen_endpoint.host_port) catch |err| {
        std.debug.print("[net] nobody can see this game: {s}\n", .{@errorName(err)});
    };
}

/// The app was in the background, where iOS closes what it had open. A client
/// notices the silence by itself and joins again.
fn reopenHost(self: *Engine) void {
    const ns = self.net orelse return;
    if (ns.mode != .server) return;
    assert(self.net_config.listen_endpoint.host_port != 0);
    transport.transportRenewServer(&ns.transport, self.net_config.listen_endpoint) catch |err| {
        std.debug.print("[net] cannot listen again: {s}\n", .{@errorName(err)});
    };
    announce(self);
}

fn initTeams(self: *Engine, net_config: *const net_cli.Config) void {
    assert(self.sim.teams == null);
    self.first_bot_slot = if (net_config.mode == .client) 0 else net_cli.firstBotSlot(net_config);
    self.teams.initInPlace(.{
        .first_slot = self.first_bot_slot,
        .enemies = net_config.bot_count,
        .teammates = net_config.teammate_count,
    });
    if (net_config.teammate_count == 0 and !net_config.has_teams) return;
    assert(net_config.mode != .client);
    // The host already stands on the first western spot.
    team_spots.findTeamSpots(&self.teams, self.bvh);
    self.sim.teams = &self.teams;
}

fn showAndCapture(self: *Engine) void {
    if (on_phone) {
        // The window has been up since `initPhone`, and a finger always aims.
        self.input_state.look_captured = true;
        return;
    }
    // 10. Show the window. Done last so the first user-visible frame is
    // a properly-cleared Metal drawable, not the grey AppKit default.
    cocoa.activateApplication(self.ns_app);
    cocoa.showWindow(&self.window);

    // 11. Capture the mouse. Done after the window is on-screen so
    // the warp target is a real, visible pixel coordinate.
    // Failure to capture is non-fatal (logs to stderr and continues
    // with cursor visible) — see `mouse.capture`.
    const warp_target = mouse.windowContentCentreScreen(&self.window);
    mouse.capture(&self.mouse_capture, warp_target);
    // Input follows the capture from here; Escape frees it (see
    // `InputState.look_captured`) and `frame_loop` re-arms on click.
    commands.beginLook(&self.input_state, clock.nowNanoseconds());
}

/// Tear down the engine — reverse order of `initInPlace`. Must be
/// called *after* the caller disarms its sentinel allocator (we free
/// what we allocated).
///
/// AppKit handles (`NSApp`, the window, the delegate) are managed by
/// the runtime's autorelease pool and are not freed here; Metal
/// objects are owned by the `Renderer` and released when the
/// process exits. An explicit Metal teardown that drains in-flight
/// command buffers before the device is released is still TODO.
pub fn deinit(self: *Engine) void {
    // `run` only returns once the quit path has cleared `running`, and
    // `main` is the sole caller — so teardown never races a live frame.
    assert(!self.running);
    unbindGpu(self);
    looks.deinit(&self.look);

    // Stop the audio render callback FIRST so the OS-owned audio
    // thread can't touch the mixer's snapshot pointer mid-tear-down.
    // `coreaudio.deinit` is idempotent for the unarmed case (init
    // failure on a headless machine).
    coreaudio.deinit(&self.audio);

    // Tear down net before the rest of the heap allocations so a
    // crashing client doesn't leave half-released sockets behind
    // in the kernel. `deinit` closes the socket and frees the two
    // heap allocations (`SnapshotHistory` plus, on client, the
    // decoded-snapshot scratch).
    self.announcement.stop();
    if (self.net) |ns| {
        network.deinit(ns);
        self.gpa.destroy(ns);
        self.net = null;
    }
    // Both arms (offline was-null, or just-torn-down) land here cleared.
    assert(self.net == null);

    // Release the mouse next so the cursor is visible during any
    // teardown errors that surface in stderr. Idempotent through
    // the `armed` flag, so a never-captured engine (e.g. capture
    // failed during init) still cleans up safely.
    mouse.release(&self.mouse_capture);

    // The game's threads read the map and light it, so they end first.
    if (self.game.stop) |stop| stop(self.game.context);
    freeStage(self, self.gpa);
    self.gpa.destroy(self.mixer);
    freeHistories(self, self.gpa);
    freeSimRings(self, self.gpa);
    freeCollision(self, self.gpa);
    self.gpa.destroy(self.map_pool);
    freeWorld(self, self.gpa);
}

/// Cut the GPU threads loose from engine memory and wait out the last frame.
fn unbindGpu(self: *Engine) void {
    // Detach the GPU timer FIRST so a command-buffer completion
    // handler still in flight on a Metal-owned thread reads a null
    // ring pointer and no-ops, rather than touching `self.gpu_timing`
    // as the rest of teardown proceeds. The ring itself is inline in
    // `Engine`, so it lives until the whole struct is freed by the
    // caller — unbinding here closes the only cross-thread window.
    gfx_gpu_timer.unbind();

    // Drain the last frame's GPU work and release its command buffer
    // (the `limits.MAX_FRAMES_IN_FLIGHT` gate's retain), so nothing is
    // still rendering into engine-owned buffers past this point.
    _ = gfx_frame.waitForInFlightFrame(&self.renderer);

    // Same for the per-pass counter resolver (perf tier 1b): detach
    // it before `self.pass_timing` can be torn down so an in-flight
    // completion handler reads a null ring and no-ops.
    gfx_gpu_counters.unbind();

    // Same for the click-to-photon present timer (perf tier 2): detach
    // before `self.latency` can be torn down so an in-flight present
    // handler reads a null ring and no-ops.
    gfx_present_timer.unbind();
}

/// Fixed RNG seed for v1's bots. Mixed per-slot in
/// the squad or the herd. A future `--bot-seed N` flag would
/// replace this constant; for now the bots play the same
/// match every run, which makes regression debugging easier.
pub const BOT_SEED_V1: u64 = 0xB07_5EED_BEEF_C0DE;

/// Forward one vsync tick to the frame loop. The `CADisplayLink` `step:`
/// callback (`platform/display_link.zig`) calls this once per refresh via
/// the `Owner.step_fn` indirection — a thunk, not `runOneFrame` directly,
/// so the display-link module never imports `engine.zig` (CLAUDE rule 6:
/// explicit, cycle-free control flow). Returns `true` to keep running.
///
/// `target_timestamp_s` is this frame's scanout deadline (lever 5a),
/// in the `CACurrentMediaTime()` timebase; we thread it straight into
/// `runOneFrame` so the render path can present against it. It is the only
/// argument — the display-link seam carries nothing else into the frame.
///
/// The `running` pre-check guards `runOneFrame`'s `assert(self.running)`
/// precondition: under `[NSApp run]` the quit delegate can flip `running`
/// false *between* vsync ticks (mid event dispatch), so a tick can land
/// after shutdown began. We report "stop" without entering the frame.
fn stepThunk(context: *anyopaque, target_timestamp_s: f64) bool {
    const self: *Engine = @ptrCast(@alignCast(context));
    assert(self.ns_app != null);
    assert(self.display_link != null);

    // Re-entered from the late-latch pump's nested tracking loop: the
    // outer frame still owns the drawable and the latched input, so this
    // tick is dropped. See `frame_in_progress`.
    if (self.frame_in_progress) {
        self.frames_dropped += 1;
        return true;
    }

    if (self.running) {
        self.frame_in_progress = true;
        const keep_running = drawThisRefresh(self, target_timestamp_s);
        self.frame_in_progress = false;

        // perf lever 3: request native fullscreen exactly once, after
        // the first windowed frame has presented and while `[NSApp run]`
        // is pumping. Firing it here (not in `initInPlace`) is what lets
        // the Space-switch animation actually run instead of locking up
        // the launch. AppKit completes the transition asynchronously and
        // calls back through `onEnteredFullScreen`.
        if (self.fullscreen_pending) {
            self.fullscreen_pending = false;
            cocoa.enterFullScreen(&self.window);
        }

        return keep_running;
    } else {
        return false;
    }
}

/// Draw one frame, or without display sync `limits.FRAMES_PER_REFRESH`. Those
/// share out the time to the next refresh, so the pace follows whatever screen
/// the window is on, and a GPU too slow for all of them draws fewer. Returning
/// at each refresh lets AppKit deliver what does not come as an event, such as
/// the end of the fullscreen switch.
fn drawThisRefresh(self: *Engine, target_timestamp_s: f64) bool {
    assert(self.running);
    assert(self.frame_in_progress);
    if (self.display_sync) return frame_loop.runOneFrame(self, target_timestamp_s);
    const start_ns = clock.nowNanoseconds();
    const target_ns: u64 = @intFromFloat(@max(target_timestamp_s, 0) * std.time.ns_per_s);
    const step_ns = (target_ns -| start_ns) / limits.FRAMES_PER_REFRESH;
    for (0..limits.FRAMES_PER_REFRESH) |index| {
        // The first is always drawn, even when the refresh came late.
        if (index > 0 and clock.nowNanoseconds() >= target_ns) break;
        clock.sleepUntil(start_ns + step_ns * index);
        // No present time: show it at once.
        if (!frame_loop.runOneFrame(self, 0)) return false;
        if (self.display_sync) break;
    }
    return true;
}

/// Thunk bridging `app_delegate.Owner.entered_fullscreen_fn` (an opaque
/// callback, to keep `app_delegate.zig` free of an `engine.zig` import
/// cycle) to the typed engine handler. Mirrors `stepThunk`.
fn enteredFullScreenThunk(context: *anyopaque) void {
    const self: *Engine = @ptrCast(@alignCast(context));
    onEnteredFullScreen(self);
}

/// perf lever 3 — repair the engine state AppKit's native-fullscreen
/// reparent disturbs. Fires from `windowDidEnterFullScreen:` on thread 0
/// once the transition has fully settled, so none of these sends race a
/// `step:` tick (the delegate callback is not nested inside one).
///
/// Three things break across the reparent and are restored in order:
///   1. The `FragInputView` tracking area + first responder — without
///      this `mouseMoved:` stops feeding the input ring (the first
///      attempt's `no_input` flood + frozen newest-input timestamps).
///   2. The Metal drawable size — the layer keeps its windowed size
///      until we resync it to the panel's native pixels; the per-frame
///      `ensureDepthTexture` poll then logs the `[gfx] resize`.
///   3. The `CADisplayLink` — rebuilt from the post-transition view so
///      pacing follows the view onto its new Space.
///
/// CLAUDE rule 5: control flow only; the work lives in leaf helpers.
fn onEnteredFullScreen(self: *Engine) void {
    assert(self.ns_view != null);
    assert(self.window.ns_window != null);

    // Re-fetch the content view: the reparent can swap which view the
    // window reports, and our input handlers must be reinstalled on
    // whatever view is now live. In practice this is the same
    // `FragInputView` object, but we trust the window, not the cache.
    self.ns_view = cocoa.windowContentView(&self.window);
    assert(self.ns_view != null);

    input.installTrackingArea(self.ns_view);
    const made_first = cocoa.makeFirstResponder(&self.window, self.ns_view);
    assert(made_first);

    // Resync the drawable to the panel. `scale_factor` is the creation-
    // time backing scale; on the same display it is unchanged, and v1 is
    // single-display. The next frame's resize poll
    // rebuilds the depth attachment and logs the size.
    const pixels = metal.syncDrawableSize(&self.renderer, self.ns_view, self.window.scale_factor);
    assert(pixels.width > 0);
    assert(pixels.height > 0);

    rebuildDisplayLink(self);

    // The settling frames after the Space switch are not steady state, so
    // keep them out of the latency gate.
    latency_stats.restartWarmup(&self.latency);
}

/// Invalidate the current `CADisplayLink` and create a fresh one bound
/// to `self.ns_view`, re-adding it to the main run loop (perf lever
/// 3, step c). The `display_link_target`/`display_link_owner` pair is
/// reused — only the link object is rebuilt — so `step_fn` continues to
/// route to the same engine. Safe to call from `windowDidEnterFullScreen:`
/// because that fires on a run-loop turn that is not nested inside a
/// `step:` callback, so no tick is in flight on the old link.
fn rebuildDisplayLink(self: *Engine) void {
    assert(self.ns_view != null);
    assert(self.display_link != null);
    assert(self.display_link_target != null);

    const pool = cocoa.pushAutoreleasePool();
    defer cocoa.popAutoreleasePool(pool);

    vsync.invalidate(self.display_link);
    self.display_link = vsync.createForView(self.ns_view, self.display_link_target);
    vsync.addToMainRunLoop(self.display_link);
    assert(self.display_link != null);
}

/// Apply what the player saved, and keep what changes on `shelf`. Call between
/// `initInPlace` and `run`.
pub fn useSettings(self: *Engine, chosen: *const settings.Settings, shelf: ?settings.Shelf) void {
    assert(self.running);
    assert(chosen.sensitivity >= settings.SENSITIVITY_MIN);
    self.input_state.settings = chosen.*;
    self.sensitivity_seen = chosen.sensitivity;
    self.settings_kept = chosen.*;
    self.settings_shelf = shelf;
    // A game with one gun holds that, whatever the player carries in others.
    if (self.panel.offers(.first_gun)) self.input_state.weapon = chosen.guns[0];
    assert(self.gun_fits[@backingInt(self.input_state.weapon)] != null);
}

/// Write the settings down if the player changed any.
pub fn keepSettings(self: *Engine) void {
    const chosen = &self.input_state.settings;
    assert(chosen.sensitivity >= settings.SENSITIVITY_MIN);
    assert(chosen.sensitivity <= settings.SENSITIVITY_MAX);
    if (std.meta.eql(chosen.*, self.settings_kept)) return;
    self.settings_kept = chosen.*;
    const shelf = self.settings_shelf orelse return;
    settings.save(shelf.io, shelf.home, chosen) catch |err| std.debug.print("warning: cannot save the settings: {s}\n", .{@errorName(err)});
}

/// Run the engine until the user quits. The quit path goes through our
/// `FragAppDelegate` — Cmd+Q (NSApp terminate:), the red close button,
/// and Cmd+W all flip `running = false` and return `NSTerminateCancel` /
/// `NO`, which keeps AppKit from calling `exit(0)`. `step:` then sees the
/// flag, calls `stopMainLoop`, and `[NSApp run]` unwinds back here and on
/// to `main`, which is where in-flight Metal command buffers will be
/// drained before the device deallocates (still TODO).
///
/// On an iPhone UIKit already runs the main loop, so this returns at once and
/// the frames follow. iOS ends the process; nothing here ever stops.
pub fn run(self: *Engine) void {
    assert(self.running);
    assert(self.ns_view != null);

    // perf lever 2: drive the frame from a CADisplayLink on the
    // main run loop rather than a hand-rolled `while (runOneFrame) {}`
    // poll. AppKit's `[NSApp run]` pumps events natively and fires `step:`
    // once per vsync, landing the present on the compositor's pacing tick
    // and keeping the whole frame single-threaded on thread 0.
    //
    // Short-lived pool: `createTarget` / `createForView` return
    // autoreleased objects. `addToMainRunLoop` makes the run loop retain
    // the link (which in turn retains the target), so both survive the
    // pop — we just don't want them outliving their usefulness in the
    // outermost pool that only drains at process exit.
    const pool = cocoa.pushAutoreleasePool();

    vsync.registerTargetClass();
    self.display_link_owner = .{
        .step_fn = &stepThunk,
        .context = self,
        .ns_app = self.ns_app,
    };
    self.display_link_target = vsync.createTarget(&self.display_link_owner);
    self.display_link = vsync.createForView(self.ns_view, self.display_link_target);
    vsync.addToMainRunLoop(self.display_link);

    cocoa.popAutoreleasePool(pool);

    if (on_phone) return listenToPhone(self);

    // Hand control to AppKit. Blocks until the quit path (app/window
    // delegate) flips `running` false and `step:` calls `stopMainLoop`.
    cocoa.runMainLoop(self.ns_app);
    assert(!self.running);

    // No more vsync callbacks can fire after `run` returns; tear the link
    // down so it stops retaining the target and releases its run-loop slot.
    assert(self.display_link != null);
    vsync.invalidate(self.display_link);

    // perf tier 5: emit the frame-time stability verdict now that the
    // run is over. We log it rather than exit non-zero here — a player
    // closing the window is not a CI failure, and the live engine has no
    // gated-build contract. The headless `zig build perf-gate` benches
    // own the exit-code gate; this line is the live-run witness that
    // matches their `[PASS]`/`[FAIL]` shape for a dev scanning stderr.
    _ = hitch_counter.flushSummary(&self.hitches);

    // perf tier 2: emit the click-to-photon verdict (median / p99 /
    // worst over the run) on the same live-witness basis as the hitch
    // summary. The headless, CI-gated form is `zig build latency` (the
    // deterministic harness); this is the live NSEvent measurement a dev
    // sees after actually playing. Like the hitch line we log rather
    // than exit non-zero — a windowed run is not a gated build.
    _ = latency_stats.flushSummary(
        &self.latency,
        latency_stats.gateNanosecondsFromHz(self.renderer.display_refresh_hz),
    );
}
