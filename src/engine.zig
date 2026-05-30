//! Top-level engine for gooey3 — Phase 1 + Phase 4 Pass 2.
//!
//! Owns the platform handles (NSApp, NSWindow, Metal renderer), the
//! job system, the ECS world, the triple-buffered snapshot ring, and
//! the sim tick driver. Per CLAUDE rule 14, the struct is large
//! enough to require out-pointer init (`initInPlace`) so we don't put
//! it on the stack at the call site.
//!
//! Frame loop shape (Phase 4 Pass 2)
//! ---------------------------------
//! Thread 0 (calling thread = JobSystem worker[0]):
//!   1. push autorelease pool (frame-scope)
//!   2. cocoa.pumpEvents — drains AppKit events onto the input ring
//!   3. drain the input ring → log to stderr (Phase 7 wires it
//!      to the sim command queue properly)
//!   4. tick.tickAdvance — runs 0..MAX_SUBSTEPS_PER_FRAME sim ticks
//!      based on the wall-clock; each tick integrates physics and
//!      publishes a snapshot to the triple-buffer ring
//!   5. metal.drawClearFrame — clears the drawable, presents (Phase
//!      6 will read the published snapshot pair and render the world)
//!   6. pop autorelease pool
//!
//! Phase 6 will split steps 4 / 5 onto a CVDisplayLink-driven render
//! thread (sim moves to its own pthread that registers as a JobSystem
//! worker); the per-tick sim work shape is unchanged.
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

const ai_bot = @import("ai/bot.zig");
const ao_mod = @import("geom/ao.zig");
const app_delegate = @import("platform/app_delegate.zig");
// `_mod` suffix mirrors `decal_ring_mod` / `tracer_ring_mod` so the
// module import doesn't shadow the same-name `audio_event_ring`
// field on `Engine`. CLAUDE rule 9 (don't overload names).
const audio_event_ring_mod = @import("audio/event_ring.zig");
const audio_mixer = @import("audio/mixer.zig");
const audio_sounds = @import("audio/sounds.zig");
const archetype = @import("ecs/archetype.zig");
const box_map = @import("maps/box_map.zig");
const bvh_mod = @import("core/bvh.zig");
const clock = @import("platform/clock.zig");
const cocoa = @import("platform/cocoa.zig");
const coreaudio = @import("platform/coreaudio.zig");
const components = @import("sim/components.zig");
const decal_ring_mod = @import("sim/decal_ring.zig");
const frame_stats = @import("frame_stats.zig");
const tracer_ring_mod = @import("sim/tracer_ring.zig");
const gfx_buffers = @import("gfx/buffers.zig");
const gfx_camera = @import("gfx/camera.zig");
const gfx_frame = @import("gfx/frame.zig");
const gfx_fx = @import("gfx/fx.zig");
const gfx_peers = @import("gfx/peers.zig");
const gfx_hud = @import("gfx/hud.zig");
const gfx_pipelines = @import("gfx/pipelines.zig");
const gfx_rg = @import("gfx/rg.zig");
const gfx_shaders = @import("gfx/shaders.zig");
const input = @import("platform/input.zig");
const input_state_mod = @import("game/input_state.zig");
const jobs = @import("jobs/mod.zig");
const math = @import("core/math.zig");
const metal = @import("platform/metal.zig");
const metal_api = @import("platform/metal_api.zig");
const mouse = @import("platform/mouse.zig");
const objc = @import("platform/objc.zig");
const limits = @import("limits.zig");
const net_cli = @import("net/cli.zig");
const net_mod = @import("net/net.zig");
const peer_players_mod = @import("sim/peer_players.zig");
const health_mod = @import("sim/health.zig");
const input_history_mod = @import("sim/input_history.zig");
const player_history_mod = @import("sim/player_history.zig");
const socket_mod = @import("platform/socket.zig");
const transport_mod = @import("net/transport.zig");
const snapshot = @import("sim/snapshot.zig");
const tick = @import("sim/tick.zig");

comptime {
    assert(builtin.target.os.tag == .macos);
}

pub const Engine = struct {
    // Platform handles. `objc.Id` is `?*anyopaque`; non-null after init.
    ns_app: objc.Id,
    window: cocoa.Window,
    ns_view: objc.Id,

    // Input
    input_ring: input.EventRing,
    input_owner: input.Owner,

    /// Held-state derived from the input ring. Engine drains the
    /// ring each frame, applies events to `input_state`, then
    /// snapshots a `FrameCommand` and hands it to `tickAdvance`.
    /// Pass 7.1: this replaces Phase 1's stderr-log drain.
    input_state: input_state_mod.InputState,

    /// Mouse capture handle (Pass 7.2). Hides the cursor and
    /// decouples it from physical motion so the player can spin
    /// freely without the cursor running into screen edges. Engine
    /// captures during init and releases during deinit — a future
    /// pass will tie capture to window-focus events.
    mouse_capture: mouse.MouseCapture,

    // Quit plumbing. The `app_delegate.Owner` holds a pointer back
    // into `running` below; the delegate id is the registered
    // GooeyAppDelegate instance attached to NSApp + the window.
    // AppKit holds weak refs, so the delegate must outlive the
    // run loop — storing it inside `Engine` does that.
    quit_owner: app_delegate.Owner,
    delegate: objc.Id,

    // Renderer
    renderer: metal.Renderer,

    // Phase 3 — job system. Heap-allocated; the calling thread is
    // attached as worker[0] in `initInPlace`, helpers are spawned
    // when `MAX_WORKERS > 1` so Pass 3's bench can fan-out across
    // P-cores without further setup.
    job_system: *jobs.JobSystem,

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
    // lives in `.rodata` via `box_map.map`; only the BVH and AO
    // pool are heap-allocated (each is several MiB and would
    // overflow the main thread's stack — CLAUDE rule 14).
    bvh: *bvh_mod.Bvh,
    ao: *ao_mod.AoPool,

    /// Pass 7.3 — decal ring. ~24 KiB; heap-allocated alongside the
    /// BVH because SimState's "few pointers + counters" budget
    /// would balloon if we inlined it. Lives for the engine's
    /// lifetime; reset to empty on a future map change.
    decal_ring: *decal_ring_mod.DecalRing,

    /// Pass 7.4 — tracer ring. ~6 KiB; heap-allocated for symmetry
    /// with the decal ring. Lives for the engine's lifetime.
    /// Hitscan tracers are pushed onto it from `weapons.update`
    /// and copied into `WorldSnapshot.tracers[]` every tick.
    tracer_ring: *tracer_ring_mod.TracerRing,

    /// Pass 7.5.1 — audio event SPSC ring. ~12 KiB; heap-allocated
    /// because the events array is too big to inline (CLAUDE rule
    /// 14) and because the cache-line alignment of the read/write
    /// counters matters for false-sharing avoidance. Sim is the
    /// sole producer; the CoreAudio render callback's mixer is
    /// the sole consumer. Lives for the engine's lifetime; never
    /// reset.
    audio_event_ring: *audio_event_ring_mod.AudioEventRing,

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
    peer_players: *peer_players_mod.PeerPlayers,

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
    input_history: ?*input_history_mod.InputHistory,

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
    player_history: ?*player_history_mod.PlayerHistory,

    // Per-init timing for the level bake. Reported in the startup
    // banner so a future regression in BVH/AO build time shows up
    // in stderr without needing an external profiler.
    bvh_build_ns: u64,
    ao_bake_ns: u64,

    // Phase 6.1 — lit static-mesh rendering. The mesh's three
    // `MTLBuffer` handles + index count are inlined; the PSO bundles
    // the compiled MSL library, pipeline state, and depth-stencil
    // state. The camera is a fixed pose for now (Phase 7 will read
    // from the snapshot ring).
    mesh: gfx_buffers.StaticMesh,
    opaque_pso: gfx_pipelines.OpaquePso,
    camera: gfx_camera.Camera,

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

    /// HUD PSO build time (MSL compile + pipeline). Phase 6.2 banner
    /// reports it. Smaller than `pso_build_ns` because the HUD MSL
    /// is shorter and there's no depth-stencil state.
    hud_pso_build_ns: u64,

    /// Pass 7.4 — FX render pass state.
    /// `fx_pso` is the compiled MSL + pipeline + depth-stencil for
    /// the FX pass (decals + tracers; the muzzle flash lives in
    /// the HUD pass as a fullscreen overlay — see `gfx/hud.zig`).
    /// `fx_buffers` is the triple-buffered ring of `MTLBuffer`s
    /// used to hand per-frame instance data to the GPU.
    /// `fx_frame` is the CPU-side staging for the current frame's
    /// instance list — produced from the snapshot every frame.
    fx_pso: gfx_pipelines.FxPso,
    fx_buffers: gfx_fx.FxBuffers,
    fx_frame: gfx_fx.FxFrame,

    /// FX PSO build time (MSL compile + pipeline + depth-stencil).
    /// Reported in the startup banner.
    fx_pso_build_ns: u64,

    /// Pass 7.7 — peer-capsule render state.
    /// `peer_pso` is the compiled MSL + pipeline + depth-stencil
    /// for the peer pass (one instanced capsule per visible peer).
    /// `peer_buffers` holds the shared static two-cylinder bot mesh
    /// (vertex + index buffers uploaded once at init from
    /// `geom/bot_proxy.zig`) plus the triple-buffered ring of
    /// per-frame instance MTLBuffers.
    /// `peer_frame` is the CPU-side staging for the current frame's
    /// instance list — populated from the published snapshot by
    /// `produceFxFrame`'s sibling helper `producePeerFrame`.
    peer_pso: gfx_pipelines.PeerPso,
    peer_buffers: gfx_peers.PeerBuffers,
    peer_frame: gfx_peers.PeerFrame,

    /// Peer PSO build time (MSL compile + pipeline + depth-stencil).
    /// Reported in the startup banner alongside the other PSO
    /// timings so a regression in any of them surfaces in stderr.
    peer_pso_build_ns: u64,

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
    /// Total sim ticks run since startup. Useful for the upcoming
    /// Pass 3 replay determinism harness and as a debug-log
    /// sanity check ("is sim actually running?").
    sim_tick_total: u64,

    // Per-frame timing — logs FPS once per second to stderr.
    stats: frame_stats.FrameStats,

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
    /// inline + ~2.4 MiB for its heap-allocated SnapshotHistory.
    ///
    /// Why optional vs. a sentinel value: the cost of net is the
    /// socket+history allocation, both of which a hostile
    /// configuration (no network stack, no free port) can fail.
    /// A `null` lets the engine continue offline if those fail;
    /// CLAUDE rule 17 (handle every error) applied to the init
    /// path.
    net: ?*net_mod.NetState,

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

    /// Pass 7.6 — inline AI agent pool. One `Bot` per peer slot;
    /// only `[0, bot_count)` are valid. Sized for `MAX_BOTS =
    /// MAX_NET_PLAYERS = 32` so the slot index space matches
    /// `peer_players` exactly. ~2.3 KiB inline (`Bot` is ~73 B
    /// post-padding); fits comfortably alongside the other
    /// inline sim-state fields.
    ///
    /// `bot_count = 0` means no AI — the array is initialised
    /// but never read. The engine activates peer slots
    /// `[0, bot_count)` once at init and registers
    /// `botContextLookup` as sim's per-peer input adapter
    /// (replacing the network path's `netLookupInputForSim`).
    bots: [ai_bot.MAX_BOTS]ai_bot.Bot,

    /// Pass 7.6 — adapter context handed to sim alongside
    /// `botContextLookup`. Holds borrowed pointers into
    /// `peer_players`, `sim.player` (the observer), `bvh`, and
    /// the `bots` array above. Stored inline because (a) sim
    /// keeps a `*anyopaque` to its address forever, so the
    /// address must be stable (and Engine is heap-allocated
    /// — inline is fine), and (b) it's tiny (~48 B).
    ///
    /// Initialised to a sentinel on `Engine.initInPlace` even
    /// when `bot_count == 0` so a future hot-reload that
    /// flips bots on doesn't need to mutate the struct shape.
    bot_context: ai_bot.BotContext,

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
/// gpa no further until `deinit`.
pub noinline fn initInPlace(
    self: *Engine,
    gpa: std.mem.Allocator,
    net_config: net_cli.Config,
) !void {
    // Field-by-field init to avoid creating a struct literal on the
    // stack (CLAUDE rule 14). Order matters: clock first because
    // every other module asserts initialised, then ObjC plumbing,
    // then NSApp, then the window, then the renderer.
    self.gpa = gpa;
    clock.init();

    // 1. NSApp
    self.ns_app = cocoa.initApplication();

    // 2. Window
    self.window = cocoa.createWindow(.{});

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
    self.quit_owner = .{ .running = &self.running };

    app_delegate.registerDelegateClass();
    self.delegate = app_delegate.createDelegate(&self.quit_owner);
    cocoa.setApplicationDelegate(self.ns_app, self.delegate);
    cocoa.setWindowDelegate(&self.window, self.delegate);

    // Install a minimal main menu. Without this, AppKit has nowhere
    // to dispatch Cmd+Q (it walks the menu tree looking for a
    // matching `keyEquivalent`), so the keystroke falls through to
    // the view's `keyDown:` and `[NSApp terminate:]` is never
    // called — which means our delegate never runs. The single
    // "Quit gooey3" item is enough to wire the system path.
    cocoa.installMinimalMainMenu(self.ns_app, "gooey3");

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

    // 7. Job system. Calling thread becomes worker[0]; helpers are
    // spawned when `MAX_WORKERS > 1` so Pass 3's parallel benches
    // can fan-out without further setup. Pass 2's `tickOnce` runs
    // physics serially today — helpers sit in the steal loop and
    // wake up when sim eventually kicks (Pass 3+).
    self.job_system = try gpa.create(jobs.JobSystem);
    errdefer gpa.destroy(self.job_system);
    try self.job_system.initInPlace(gpa, .{ .workers = limits.MAX_WORKERS });
    errdefer self.job_system.deinit();
    self.job_system.attachCallingThread();
    if (limits.MAX_WORKERS > 1) self.job_system.spawnHelpers();

    // 8. Static level geometry — BVH and per-vertex AO. Built
    // *before* sim init so `simInitInPlace` can hand the BVH
    // pointer to the player's capsule sweep. The vertex/index
    // slices live in `.rodata`; only the BVH and AO pool need
    // heap allocations. PLAN budgets are < 20 ms BVH + < 30 ms AO
    // = < 50 ms total; we measure both and stash the results so
    // the startup banner can print them.
    self.bvh = try gpa.create(bvh_mod.Bvh);
    errdefer gpa.destroy(self.bvh);
    bvh_mod.initInPlace(self.bvh);

    const t_bvh_start = clock.nowNanoseconds();
    bvh_mod.buildFromMesh(self.bvh, box_map.map.vertices, box_map.map.indices);
    self.bvh_build_ns = clock.nowNanoseconds() - t_bvh_start;

    self.ao = try gpa.create(ao_mod.AoPool);
    errdefer gpa.destroy(self.ao);
    ao_mod.initInPlace(self.ao);

    const t_ao_start = clock.nowNanoseconds();
    ao_mod.bakeFromMesh(self.ao, self.bvh, box_map.map.vertices);
    self.ao_bake_ns = clock.nowNanoseconds() - t_ao_start;

    // 8.4. Decal ring (Pass 7.3). ~24 KiB heap allocation; lives
    // for the engine's lifetime, accumulates hitscan decals across
    // ticks. Initialised empty; the snapshot writer copies its
    // live entries into `WorldSnapshot.decals[]` every tick.
    self.decal_ring = try gpa.create(decal_ring_mod.DecalRing);
    errdefer gpa.destroy(self.decal_ring);
    decal_ring_mod.initInPlace(self.decal_ring);

    // 8.4b. Tracer ring (Pass 7.4). ~6 KiB heap allocation; lives
    // for the engine's lifetime alongside the decal ring. Each
    // hitscan shot pushes one tracer here, and `writeSnapshot`
    // copies live entries into the per-tick `WorldSnapshot.tracers[]`
    // for the FX pass to consume.
    self.tracer_ring = try gpa.create(tracer_ring_mod.TracerRing);
    errdefer gpa.destroy(self.tracer_ring);
    tracer_ring_mod.initInPlace(self.tracer_ring);

    // 8.4c. Audio event SPSC ring (Pass 7.5.1). ~12 KiB; lives for
    // the engine's lifetime. Decouples sim from the audio thread
    // so events fired in 2-substep frames are never lost (the bug
    // that motivated the refactor; see `audio/event_ring.zig`).
    // Allocated before sim init because `simInitInPlace` borrows
    // the pointer; allocated before mixer init because
    // `audio_mixer.initInPlace` does too.
    self.audio_event_ring = try gpa.create(audio_event_ring_mod.AudioEventRing);
    errdefer gpa.destroy(self.audio_event_ring);
    audio_event_ring_mod.initInPlace(self.audio_event_ring);

    // 8.4d. Pass 8.7.2 — per-peer Player simulation state. Allocated
    // unconditionally (offline / client modes never call
    // `simAttachPeerPlayers`, leaving the allocation effectively
    // unused; the alternative — conditional allocation — would
    // complicate `deinit` ordering and the freed-vs-leaked dance).
    // ~3.3 KiB cost is invisible at the engine level.
    //
    // Pass 7.6 — also reused by the offline `--bots N` path
    // (active slots `[0, bot_count)` carry bot capsules).
    self.peer_players = try gpa.create(peer_players_mod.PeerPlayers);
    errdefer gpa.destroy(self.peer_players);
    peer_players_mod.peerPlayersInitInPlace(self.peer_players);

    // 8.4d.1. Pass 7.6 — initialise the AI bot pool + adapter
    // context. The bot array always exists (zero-cost when
    // bot_count == 0; the adapter is never wired into sim in
    // that case). Seeding is deterministic in (engine seed,
    // slot) so a future replay harness can re-derive bot
    // choices from CLI args alone. The seed is a fixed
    // constant for v1 — a future `--bot-seed N` flag is
    // trivial to add once we have a use case.
    initBotsInPlace(self, net_config.bot_count);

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
    if (net_config.mode == .client) {
        const h = try gpa.create(input_history_mod.InputHistory);
        errdefer gpa.destroy(h);
        input_history_mod.inputHistoryInitInPlace(h);
        self.input_history = h;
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
    if (net_config.mode == .server) {
        const h = try gpa.create(player_history_mod.PlayerHistory);
        errdefer gpa.destroy(h);
        player_history_mod.playerHistoryInitInPlace(h);
        self.player_history = h;
    }

    // 8.5. Sim tick driver — borrows the world / snapshot / id
    // triple plus the BVH for capsule-vs-mesh sweep and the decal
    // ring for hitscan emit. The player capsule spawns at box-map
    // spawn 0 facing the +Y axis (yaw = π/2), which lines up with
    // the Phase 6.1 fallback camera that pointed across the arena.
    const spawn = box_map.map.spawns[0];
    tick.simInitInPlace(
        &self.sim,
        self.world,
        self.snapshots,
        self.component_ids,
        self.bvh,
        self.decal_ring,
        self.tracer_ring,
        self.audio_event_ring,
        spawn,
        std.math.pi * 0.5,
    );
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

    // Pass 8.7.6: server mode wires the player capsule history
    // into sim so `tickOnce` records the just-published player
    // block after each publish. Client / offline modes leave it
    // null (the allocation above is also null in those modes),
    // and `tickOnce` short-circuits on null — the client /
    // offline path stays bit-for-bit identical to Pass 8.7.5.
    tick.simAttachPlayerHistory(&self.sim, self.player_history);

    // 8.6. Held-state input. Initialised after `input_ring` so the
    // first event the ring delivers (typically a synthesised
    // mouseEntered) lands in a fully-zeroed state.
    input_state_mod.initInPlace(&self.input_state);

    // 8.7. Mouse capture handle (Pass 7.2). Initialised unarmed;
    // armed at the bottom of `initInPlace` (after the window is
    // shown so the warp target is meaningful).
    mouse.initInPlace(&self.mouse_capture);

    // 8b. Phase 6.1 — GPU buffers, opaque PSO, camera. Order:
    //   * Mesh upload first — cheap (~5 KiB) and validates the
    //     `box_map.map` -> `engine.ao` parallel-array invariant
    //     before the much-more-expensive PSO build.
    //   * PSO build second — dominated by MSL compile (a few ms
    //     in `ReleaseFast`).
    //   * Camera last — pure data, no allocations.
    gfx_buffers.initInPlace(
        &self.mesh,
        self.renderer.device,
        box_map.map.vertices,
        box_map.map.indices,
        self.ao.slice(),
    );

    const t_pso_start = clock.nowNanoseconds();
    try gfx_pipelines.initInPlace(
        &self.opaque_pso,
        self.renderer.device,
        self.renderer.color_format,
        self.renderer.depth_format,
        1, // sample_count -- no MSAA in 6.1
    );
    self.pso_build_ns = clock.nowNanoseconds() - t_pso_start;
    self.opaque_pso.build_ns = self.pso_build_ns;

    self.camera = gfx_camera.Camera.fromSpawnPair(
        box_map.map.spawns[0],
        box_map.map.spawns[1],
    );

    // 8c. Phase 6.2 — render graph + HUD. Order:
    //   * HUD PSO before render graph because the graph is rebuilt
    //     every frame and reads no PSO state at construction time.
    //   * HUD frame initialised empty; first `update()` happens at
    //     the top of the first frame.
    const t_hud_pso_start = clock.nowNanoseconds();
    try gfx_pipelines.hudInitInPlace(
        &self.hud_pso,
        self.renderer.device,
        self.renderer.color_format,
        1, // sample_count -- HUD never uses MSAA
    );
    self.hud_pso_build_ns = clock.nowNanoseconds() - t_hud_pso_start;
    self.hud_pso.build_ns = self.hud_pso_build_ns;

    gfx_rg.graphInitInPlace(&self.graph);
    gfx_hud.initInPlace(&self.hud);
    self.resize_count = 0;

    // 8d. Phase 7 Pass 7.4 — FX pass. Build the PSO (MSL compile +
    // pipeline + depth-stencil), allocate the triple-buffered
    // `MTLBuffer` ring (3 * MAX_FX_INSTANCES * 64 B ≈ 192 KiB on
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
        1, // sample_count -- no MSAA
    );
    self.fx_pso_build_ns = clock.nowNanoseconds() - t_fx_pso_start;
    self.fx_pso.build_ns = self.fx_pso_build_ns;

    gfx_fx.fxBuffersInitInPlace(&self.fx_buffers, self.renderer.device);
    gfx_fx.fxFrameInitInPlace(&self.fx_frame);

    // 8d.1 Pass 7.7 — peer-capsule render pass. PSO build is the
    // dominant cost (~ms MSL compile); the static capsule mesh
    // upload is microseconds (~5 KiB total) and the triple-
    // buffered instance ring is one `newBufferWithLength:` per
    // slot. Ordered after FX so a failure in either PSO build
    // surfaces at the same point in init for diagnostic ease.
    const t_peer_pso_start = clock.nowNanoseconds();
    try gfx_pipelines.peerInitInPlace(
        &self.peer_pso,
        self.renderer.device,
        self.renderer.color_format,
        self.renderer.depth_format,
        1, // sample_count -- no MSAA
    );
    self.peer_pso_build_ns = clock.nowNanoseconds() - t_peer_pso_start;
    self.peer_pso.build_ns = self.peer_pso_build_ns;

    gfx_peers.peerBuffersInitInPlace(&self.peer_buffers, self.renderer.device);
    gfx_peers.peerFrameInitInPlace(&self.peer_frame);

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

    // 9. Counters. `running` was set in step 3a so the delegate had
    // a valid flag to point at; do not re-initialise here.
    self.frame_index = 0;
    self.frames_dropped = 0;
    self.sim_tick_total = 0;
    self.last_fire_ns = 0;
    self.last_observed_shots_fired = 0;

    // Frame stats anchor on the current clock; must be after
    // `clock.init()` above.
    frame_stats.initInPlace(&self.stats);

    // Audio diagnostic anchor. We seed to *now* so the first
    // `[audio]` line fires ~1 s after the run loop starts, in
    // step with the FPS line.
    self.last_audio_log_ns = clock.nowNanoseconds();
    self.last_net_log_ns = self.last_audio_log_ns;

    // 9b. Pass 8.6 — network state. Allocated only when CLI asks
    // for it. Init failures (`socket()` errno, OOM) collapse to
    // "continue in offline mode" + a stderr line; the engine
    // stays useful for the rest of its run rather than aborting
    // because of a missing network stack. CLAUDE rule 17.
    self.net_config = net_config;
    self.net = null;
    if (net_config.mode != .offline) {
        const ns = try gpa.create(net_mod.NetState);
        errdefer gpa.destroy(ns);
        const start_tick: u32 = @intCast(self.sim.tick_index);
        net_mod.initInPlace(ns, gpa, net_config, start_tick) catch |err| {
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
                net_mod.netLookupInputForSim,
            );
        }
    }

    // 9d. Pass 7.6 — offline bot mode. When `bot_count > 0`
    // (CLI gate already enforced `mode == .offline`), activate
    // peer slots `[0, bot_count)` and wire sim's peer-apply
    // loop into the bot adapter. The bot's `botContextLookup`
    // replaces the network's `netLookupInputForSim` as the
    // per-peer input source; from sim's perspective the wires
    // are identical. CLAUDE rule 8: control plane in init,
    // data plane in tick.
    if (self.bot_count > 0) {
        assert(net_config.mode == .offline);
        activateBotPeerSlots(self);
        tick.simAttachPeerPlayers(
            &self.sim,
            self.peer_players,
            @ptrCast(&self.bot_context),
            ai_bot.botContextLookup,
        );
        // Bots respawn on a short cadence (3 s) rather than the
        // human delay (4 s), so they stay in the fight. The host
        // keeps the human delay (resolved separately in
        // `applyRespawns`). See `health.BOT_RESPAWN_DELAY_TICKS`
        // for the rationale.
        self.sim.peer_respawn_delay_ticks = health_mod.BOT_RESPAWN_DELAY_TICKS;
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

    logStartupBanner(self);
}

/// Tear down the engine — reverse order of `initInPlace`. Must be
/// called *after* the caller disarms its sentinel allocator (we free
/// what we allocated).
///
/// AppKit handles (`NSApp`, the window, the delegate) are managed by
/// the runtime's autorelease pool and are not freed here; Metal
/// objects are owned by the `Renderer` and released when the
/// process exits. Phase 6 will add an explicit Metal teardown so
/// in-flight command buffers are drained before the device is
/// released.
pub fn deinit(self: *Engine) void {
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
    if (self.net) |ns| {
        net_mod.deinit(ns);
        self.gpa.destroy(ns);
        self.net = null;
    }

    // Release the mouse next so the cursor is visible during any
    // teardown errors that surface in stderr. Idempotent through
    // the `armed` flag, so a never-captured engine (e.g. capture
    // failed during init) still cleans up safely.
    mouse.release(&self.mouse_capture);

    self.job_system.shutdown();
    self.job_system.deinit();
    self.gpa.destroy(self.job_system);
    self.gpa.destroy(self.mixer);
    if (self.player_history) |h| self.gpa.destroy(h);
    if (self.input_history) |h| self.gpa.destroy(h);
    self.gpa.destroy(self.peer_players);
    self.gpa.destroy(self.audio_event_ring);
    self.gpa.destroy(self.tracer_ring);
    self.gpa.destroy(self.decal_ring);
    self.gpa.destroy(self.ao);
    self.gpa.destroy(self.bvh);
    self.gpa.destroy(self.snapshots);
    self.gpa.destroy(self.world);
}

fn logStartupBanner(self: *const Engine) void {
    const size = cocoa.getContentSize(&self.window);
    std.debug.print(
        "gooey3 phase 1: window {d:.0}x{d:.0} @ {d:.1}x backing scale, drawable {d:.0}x{d:.0}px, display {d:.1} Hz\n",
        .{
            size.width,
            size.height,
            self.window.scale_factor,
            self.renderer.drawable_pixels.width,
            self.renderer.drawable_pixels.height,
            self.renderer.display_refresh_hz,
        },
    );
    // Phase 5 banner — vertex/index/tri/node counts plus build
    // timings. PLAN gates: BVH < 20 ms, AO < 30 ms.
    const ms_bvh = @as(f64, @floatFromInt(self.bvh_build_ns)) / 1.0e6;
    const ms_ao = @as(f64, @floatFromInt(self.ao_bake_ns)) / 1.0e6;
    std.debug.print(
        "gooey3 phase 5: map verts={d} indices={d} tris={d} bvh_nodes={d} bvh_ms={d:.2} ao_ms={d:.2}\n",
        .{
            box_map.map.vertices.len,
            box_map.map.indices.len,
            self.bvh.tri_count,
            self.bvh.node_count,
            ms_bvh,
            ms_ao,
        },
    );
    // Phase 6.1 banner — mesh + PSO + camera. Reports MSL compile
    // time (the dominant init cost in 6.1) and total GPU bytes
    // resident. PLAN gate: render at 120 Hz, GPU < 0.5 ms.
    const ms_pso = @as(f64, @floatFromInt(self.pso_build_ns)) / 1.0e6;
    std.debug.print(
        "gooey3 phase 6.1: gpu_bytes={d} pso_ms={d:.2} cam_eye=({d:.1},{d:.1},{d:.1})\n",
        .{
            gfx_buffers.bytesUploaded(&self.mesh),
            ms_pso,
            self.camera.eye.x(),
            self.camera.eye.y(),
            self.camera.eye.z(),
        },
    );
    // Phase 6.2 banner — render graph + HUD. Reports the HUD PSO
    // build time + the graph's pass cap so a future bump to
    // MAX_PASSES_PER_FRAME shows up in stderr.
    const ms_hud_pso = @as(f64, @floatFromInt(self.hud_pso_build_ns)) / 1.0e6;
    std.debug.print(
        "gooey3 phase 6.2: hud_pso_ms={d:.2} hud_bar_cap={d} rg_pass_cap={d}\n",
        .{
            ms_hud_pso,
            gfx_hud.HUD_BAR_CAPACITY,
            limits.MAX_PASSES_PER_FRAME,
        },
    );
    // Phase 7 Pass 7.1 banner — player capsule + first-person
    // camera. Reports spawn point, initial yaw, and the sim hz.
    // Controls: WASD = walk, Space = jump, Esc = quit.
    std.debug.print(
        "gooey3 phase 7.1: player spawn=({d:.1},{d:.1},{d:.1}) yaw_deg={d:.0} sim_hz={d} (WASD/Space/Esc)\n",
        .{
            self.sim.player.position.x(),
            self.sim.player.position.y(),
            self.sim.player.position.z(),
            self.sim.player.yaw * 180.0 / std.math.pi,
            limits.SIM_HZ,
        },
    );
    // Phase 7 Pass 7.2 banner — capsule-vs-mesh sweep + mouse
    // capture. Reports the player capsule dims, sweep tunables,
    // and whether mouse capture armed successfully.
    std.debug.print(
        "gooey3 phase 7.2: capsule h={d:.2}m r={d:.2}m sweep_iters={d} skin={d:.4}m mouse_capture={s}\n",
        .{
            @import("game/player.zig").PLAYER_HEIGHT,
            @import("game/player.zig").PLAYER_RADIUS,
            @import("sim/capsule.zig").MAX_PUSH_ITERATIONS,
            @import("sim/capsule.zig").SKIN_M,
            if (self.mouse_capture.armed) "armed" else "disarmed",
        },
    );
    // Phase 7 Pass 7.3 banner — hitscan + crosshair. Reports the
    // weapon's fire rate, hitscan range, decal ring capacity, and
    // crosshair gap (left-mouse fires).
    const weapons_mod = @import("sim/weapons.zig");
    const sim_hz_f: f32 = @floatFromInt(limits.SIM_HZ);
    const cooldown_f: f32 = @floatFromInt(weapons_mod.FIRE_COOLDOWN_TICKS);
    const rpm: f32 = (sim_hz_f / cooldown_f) * 60.0;
    std.debug.print(
        "gooey3 phase 7.3: weapon rpm={d:.0} range={d:.0}m decal_cap={d} crosshair_gap={d:.0}px (LMB fires)\n",
        .{
            rpm,
            weapons_mod.HITSCAN_MAX_RANGE_M,
            limits.MAX_DECALS,
            gfx_hud.HUD_CROSSHAIR_GAP_PX,
        },
    );
    // Phase 7 Pass 7.4 banner — FX pass + HUD muzzle flash.
    // Reports the FX PSO build time, max instance count, tracer
    // lifetime, decal fade duration, and the HUD flash's total
    // decay duration so a future regression in any of them shows
    // up in stderr without needing a profiler.
    const ms_fx_pso = @as(f64, @floatFromInt(self.fx_pso_build_ns)) / 1.0e6;
    const decal_fade_s: f32 =
        @as(f32, @floatFromInt(gfx_fx.FX_DECAL_FADE_TICKS)) / sim_hz_f;
    const tracer_life_ms: f32 =
        @as(f32, @floatFromInt(gfx_fx.FX_TRACER_LIFETIME_TICKS)) /
        sim_hz_f * 1000.0;
    const flash_ms: f32 =
        @as(f32, @floatFromInt(gfx_hud.HUD_FLASH_DURATION_NS)) / 1.0e6;
    std.debug.print(
        "gooey3 phase 7.4: fx_pso_ms={d:.2} fx_max_instances={d} decal_fade_s={d:.0} tracer_life_ms={d:.0} flash_ms={d:.0} flash_peak={d:.2}\n",
        .{
            ms_fx_pso,
            gfx_fx.MAX_FX_INSTANCES,
            decal_fade_s,
            tracer_life_ms,
            flash_ms,
            gfx_hud.HUD_FLASH_PEAK_ALPHA,
        },
    );
    // Phase 7 Pass 7.7 banner — peer-capsule render proxies.
    // Reports the peer PSO build time, max simultaneous capsules,
    // and the baked mesh's vertex/index counts so a tessellation
    // bump surfaces in stderr alongside the other render budgets.
    const ms_peer_pso = @as(f64, @floatFromInt(self.peer_pso_build_ns)) / 1.0e6;
    const bot_proxy = @import("geom/bot_proxy.zig");
    std.debug.print(
        "gooey3 phase 7.7: peer_pso_ms={d:.2} max_peers={d} bot_verts={d} bot_tris={d}\n",
        .{
            ms_peer_pso,
            gfx_peers.MAX_PEER_INSTANCES,
            bot_proxy.TOTAL_VERTS,
            bot_proxy.TOTAL_INDICES / 3,
        },
    );
    // Phase 7 Pass 7.5 banner — audio. Reports whether the AU
    // armed (silence-on-failure is non-fatal), the sound palette's
    // `.rodata` bytes, the voice pool capacity, and the per-callback
    // deadline so a regression in any of them shows up in stderr
    // without needing an external audio profiler.
    const buffer_ms: f32 =
        @as(f32, @floatFromInt(limits.AUDIO_BUFFER_FRAMES)) /
        @as(f32, @floatFromInt(limits.AUDIO_SAMPLE_RATE)) * 1000.0;
    std.debug.print(
        "gooey3 phase 7.5: audio={s} sample_rate={d}Hz buffer={d}fr ({d:.2}ms) voices={d} sounds_kib={d:.1} init_errors={d}\n",
        .{
            if (self.audio.armed) "armed" else "silent",
            limits.AUDIO_SAMPLE_RATE,
            limits.AUDIO_BUFFER_FRAMES,
            buffer_ms,
            limits.MAX_SOUND_VOICES,
            @as(f32, @floatFromInt(audio_sounds.totalBytes())) / 1024.0,
            self.audio.init_errors,
        },
    );
    // Phase 8 Pass 8.6 banner — net plumbing. Reports the active
    // mode, the bound endpoint (server) or the target endpoint
    // (client), and the connection caps. Offline mode prints a
    // short line for symmetry so the banner block is consistent
    // across runs.
    logNetStartupBanner(self);
    // Phase 7 Pass 7.6 banner — AI bots. Reports the bot count
    // (0 in single-player or networked modes), the per-bot
    // tunables, and the seeding policy. Stays silent on a
    // zero-bot run to keep the banner block compact for the
    // single-player case.
    if (self.bot_count > 0) {
        // Bot fire cadence in seconds, derived from the tap
        // interval so the banner can't drift from the constant.
        const bot_fire_period_s: f32 =
            @as(f32, @floatFromInt(ai_bot.BOT_FIRE_INTERVAL_TICKS)) /
            @as(f32, @floatFromInt(limits.SIM_HZ));
        std.debug.print(
            "gooey3 phase 7.6: bots={d} sight={d:.0}m aim_cap={d:.0}pts/tick fire_thresh={d:.3}rad fire_every={d:.1}s seed=0x{x}\n",
            .{
                self.bot_count,
                ai_bot.SIGHT_RANGE_M,
                ai_bot.MAX_AIM_DELTA_POINTS_PER_TICK,
                ai_bot.FIRE_ANGLE_THRESHOLD_RAD,
                bot_fire_period_s,
                BOT_SEED_V1,
            },
        );
    }
}

/// Print the Phase 8.7.2 net banner. Split out so `logStartupBanner`
/// stays under the 70-line CLAUDE rule 5 budget.
fn logNetStartupBanner(self: *const Engine) void {
    switch (self.net_config.mode) {
        .offline => std.debug.print(
            "gooey3 phase 8.7.2: net=offline (single-player)\n",
            .{},
        ),
        .server => {
            const ns = self.net.?;
            const ep = transport_mod.transportLocalEndpoint(&ns.transport) catch socket_mod.Endpoint{
                .host_addr = 0,
                .host_port = 0,
                ._pad = 0,
            };
            std.debug.print(
                "gooey3 phase 8.7.2: net=server bound=0.0.0.0:{d} max_peers={d} history_slots={d} input_ring={d} peer_players={d}\n",
                .{
                    ep.host_port,
                    limits.MAX_NET_CONNECTIONS,
                    @import("net/snapshot_history.zig").SNAPSHOT_HISTORY_CAPACITY,
                    limits.INPUT_RING_TICKS_PER_PEER,
                    limits.MAX_NET_PLAYERS,
                },
            );
        },
        .client => {
            const cfg = self.net_config;
            const addr = cfg.connect_endpoint.host_addr;
            std.debug.print(
                "gooey3 phase 8.7.2: net=client target={d}.{d}.{d}.{d}:{d} handshake_retries={d}\n",
                .{
                    (addr >> 24) & 0xFF,
                    (addr >> 16) & 0xFF,
                    (addr >> 8) & 0xFF,
                    addr & 0xFF,
                    cfg.connect_endpoint.host_port,
                    @import("net/handshake.zig").DEFAULT_CONFIG.max_handshake_attempts,
                },
            );
        },
    }
}

/// Run one frame. Returns false when the engine should stop (e.g. the
/// user hit Cmd+Q and AppKit is unwinding).
pub fn runOneFrame(self: *Engine) bool {
    assert(self.running);

    const pool = cocoa.pushAutoreleasePool();
    defer cocoa.popAutoreleasePool(pool);

    // Anchor for the CPU-work measurement that lands in `frame_stats`
    // alongside the wall-clock cadence. Captured *before* anything
    // else so it covers the AppKit event pump too — if pumpEvents
    // ever stalls, that cost shows up in the bars rather than
    // hiding inside vsync.
    const cpu_work_start_ns: u64 = clock.nowNanoseconds();

    // 1. Pump events. After this returns, the input ring contains
    // every event AppKit has buffered up.
    _ = cocoa.pumpEvents(self.ns_app);

    // 2. Drain the input ring into `input_state`. Pass 7.1: events
    // flip held-key bits and accumulate mouse delta; the engine no
    // longer logs every event to stderr (too noisy under continuous
    // mouse motion). The Escape key sets `quit_requested` which we
    // honour at the end of the frame.
    _ = drainInputRingIntoState(&self.input_ring, &self.input_state);
    if (self.input_state.quit_requested) self.running = false;

    // 3. Resize check. AppKit may have resized the drawable since
    // last frame; `ensureDepthTexture` recreates the depth attachment
    // when the cached pixel size disagrees with the layer's. The
    // poll is two ObjC sends + one comparison — cheap.
    if (metal.ensureDepthTexture(&self.renderer)) {
        self.resize_count += 1;
        std.debug.print(
            "[gfx] resize → {d:.0}x{d:.0} px (count={d})\n",
            .{
                self.renderer.drawable_pixels.width,
                self.renderer.drawable_pixels.height,
                self.resize_count,
            },
        );
    }

    // 4. Advance sim. `tickAdvance` consults the monotonic clock,
    // runs 0..MAX_SUBSTEPS_PER_FRAME ticks (each integrates physics,
    // updates the player capsule from `frame_cmd`, and publishes
    // one snapshot), and returns the count actually run. The first
    // call seeds the clock and returns 0 — the next frame is when
    // sim starts ticking.
    //
    // `takeFrame` zeroes the accumulated mouse delta on `input_state`
    // so the next frame starts fresh; held-key bits stay live.
    const frame_cmd = input_state_mod.takeFrame(&self.input_state);
    const now_ns = clock.nowNanoseconds();
    const ticks_run = tick.tickAdvance(&self.sim, now_ns, &frame_cmd);
    self.sim_tick_total += ticks_run;

    // 4b. Network drive. The handshake / poll / send pipeline is
    // tick-driven (not frame-driven) so the wire cadence stays
    // pinned to sim regardless of render speed. We run it once
    // per frame and feed it the most-recent published snapshot,
    // identified by `sim.tick_index` (sim has already incremented
    // past the latest publish, so we subtract 1 to recover the
    // tick the snapshot was published at).
    //
    // The `if (net) |ns|` guard is what makes the offline path
    // bit-for-bit identical to Phase 7 — no socket, no extra
    // syscalls, no diagnostic lines.
    if (self.net) |ns| {
        const now_tick: u32 = @intCast(self.sim.tick_index);
        const latest_published: ?*const snapshot.WorldSnapshot = if (self.sim.initialised)
            snapshot.renderClaim(self.snapshots).latest
        else
            null;
        net_mod.netTick(ns, now_tick, latest_published);

        // Pass 8.7.1 — client emits its predicted input for the
        // freshest sim tick. The function is a no-op on server
        // and offline, no-op pre-connection, and dedups same-
        // tick re-calls internally; it's safe to invoke every
        // frame. We pass `now_tick` (the sim's *next* tick to
        // produce, i.e. one past the freshest publish) so the
        // server's ring records under the same tick the client
        // intends to predict next — Pass 8.7.2's apply path
        // will read inputs from `tick_index - delay` and apply
        // them as it runs sim forward.
        //
        // Skipping when `ticks_run == 0` keeps the wire load
        // tied to sim cadence: a frame that didn't advance sim
        // produces no new input either. CLAUDE rule 8 (batching).
        //
        // Pass 8.7.7 — stamp the firer's reported view-tick on
        // the outgoing copy of `frame_cmd` so the server's lag-
        // comp rewind (Pass 8.7.8) knows which historic tick of
        // peer capsule poses the hitscan should run against.
        // `ns.counters.latest_decoded_tick` is the highest server
        // snapshot tick this client has decoded; 0 → "no snapshot
        // decoded yet", which the server interprets as "no
        // rewind requested" and the rewind path falls back to
        // the current-tick hit-test. We stamp on a *copy* of
        // `frame_cmd` (rather than mutating the original) so
        // sim's own `tickAdvance` already ran against the
        // unstamped value — view_tick has no effect on local
        // prediction (the field rides along through input_history
        // for free) but stamping a value that sim already passed
        // through `player_mod.update` would be a confusing
        // ordering invariant.
        if (ns.mode == .client and ticks_run > 0) {
            var stamped = frame_cmd;
            stamped.view_tick = ns.counters.latest_decoded_tick;
            net_mod.clientSendInput(ns, now_tick, stamped);
        }

        // Pass 8.7.2 — reconcile sim's `peer_players` against the
        // transport's connection table. Done in server mode only;
        // the client never simulates remote peers in v1. Done
        // *after* `netTick` so a peer admitted by this frame's
        // handshake response is visible to next frame's sim. The
        // reconciliation is idempotent — it activates only on the
        // first frame a peer is connected and deactivates only on
        // the first frame after it leaves, so the call has no cost
        // on stable-state frames (the 90%+ case).
        if (ns.mode == .server) {
            reconcilePeerPlayers(self, ns);
        }

        // Pass 8.7.3 — client-side prediction reconciliation. The
        // server's latest snapshot is in `ns.latest_decoded`; sim's
        // input history holds the client's predicted state for
        // every tick since the ring's window started. `netReconcileLocal`
        // compares the two for the snapshot's tick; on mismatch it
        // snaps sim's local player to authoritative and replays
        // the buffered commands forward.
        //
        // Done *after* `netTick` so a snapshot just-decoded this
        // frame is reconcilable in the same frame. Done *after*
        // peer-player reconciliation only because the two are
        // independent code paths sharing a frame; their order
        // doesn't matter.
        //
        // Skipping the call entirely on server / offline keeps
        // the offline path bit-for-bit identical to Pass 7 (no
        // history allocated either; see `initInPlace`).
        if (ns.mode == .client and self.input_history != null) {
            _ = net_mod.netReconcileLocal(
                ns,
                self.input_history.?,
                &self.sim.player,
                self.sim.tick_index,
                self.bvh,
            );
        }
    }

    // 5. Update HUD: rebuild the instance list from the FrameStats
    // ring. Done before the draw because the HUD context that goes
    // into the render graph reads `self.hud.instances`.
    //
    // Pass 7.3 (crosshair): read `PLAYER_FLAG_FIRING` from the
    // latest published snapshot so the crosshair flashes red on
    // the firing tick. The FIRING bit is fine here — a missed
    // frame just leaves the crosshair white for one extra frame,
    // imperceptible at 120 Hz.
    const firing = readFiringFlag(self);

    // Pass 7.4 (muzzle flash, counter-based): drive the flash off
    // the monotonic `shots_fired` counter in the latest published
    // snapshot, not the FIRING bit. The bit lives in a single
    // snapshot and disappears when sim publishes 3+ snapshots
    // between renders (multi-substep frames under load) — the
    // firing-marked snapshot gets overwritten before render can
    // observe it, dropping the flash entirely. The counter is
    // cumulative — even if intermediate snapshots are dropped,
    // `view.latest.players[0].shots_fired` reflects the true
    // total, so any net increase since last frame means at least
    // one shot happened and we re-arm `last_fire_ns`. Same
    // architectural pattern as Pass 7.5.1 used to fix audio-event
    // loss across multi-substep frames.
    const latest_shots = readShotsFiredCount(self);
    if (latest_shots != self.last_observed_shots_fired) {
        // Three legal transitions, in order of frequency:
        //   1. Increment: `latest > observed`. A new host shot
        //      landed since the previous render frame — re-arm
        //      `last_fire_ns` so the flash decay restarts.
        //   2. u32 wrap: `observed == maxInt(u32)` AND
        //      `latest == 0`. Treated as an increment for flash
        //      purposes (the just-wrapped shot is real). At
        //      9.85 Hz auto-fire this is ~13 years away; we
        //      handle it for completeness only.
        //   3. Respawn reset: `latest == 0` AND
        //      `observed != maxInt(u32)`. The host died and
        //      `respawnHost` called `weapons.initInPlace` which
        //      zeroes `shots_fired` (the symmetric peer-side
        //      reset goes through `peerActivate` — see
        //      `peer_players.zig`'s "re-activate clears
        //      mid-session fire state" test for the same
        //      invariant). The respawn instant is *not* a fire
        //      event, so silently re-anchor without re-arming
        //      `last_fire_ns`. Without this branch the prior
        //      monotonic-only assertion fired the moment a peer
        //      killed the host (4 capsule hits at 25 dmg) and
        //      sim's `respawnHost` then zeroed `shots_fired` —
        //      the only legal non-increment, non-wrap shape.
        //
        // CLAUDE rule 11: each branch reads as a positive
        // invariant; rule 3: two assertions, each recording an
        // independent property of the transition.
        const wrapped = self.last_observed_shots_fired == std.math.maxInt(u32) and
            latest_shots == 0;
        const is_new_shot = latest_shots > self.last_observed_shots_fired or wrapped;
        if (is_new_shot) {
            self.last_fire_ns = now_ns;
        } else {
            // Decrement-without-wrap: the host died and
            // respawned since the previous render frame, and
            // `weapons.initInPlace` zeroed `shots_fired`.
            //
            // Why we cannot tighten this to `latest_shots == 0`,
            // even with the Pass 7.7 follow-up alive-gate that
            // freezes `shots_fired` during the dead window:
            // sim's `applyRespawns` runs at the TOP of `tickOnce`,
            // then `weapons.update` runs later in the SAME tick.
            // If LMB is held across the respawn boundary, the
            // sequence within one sim tick is
            //   shots_fired := 0 (respawn)
            //   shots_fired := 1 (fire, cooldown was zeroed too)
            // and the only snapshot that tick publishes carries
            // `shots_fired = 1`. Render never observes the
            // intermediate `0` because no snapshot is published
            // between the two mutations. To get a `== 0`
            // observation render would need either a separate
            // "respawned this tick" signal in the snapshot or
            // sim's apply path to publish twice on the respawn
            // tick — both out of scope for the muzzle-flash
            // watcher's reliability needs.
            //
            // The genuinely-tight bound is the branch's own
            // implication: the outer `!=` plus `!is_new_shot`
            // jointly give `latest < observed`. Asserting it
            // positively documents the invariant for the next
            // reader. CLAUDE rule 11: positive form.
            assert(latest_shots < self.last_observed_shots_fired);
        }
        assert(latest_shots != self.last_observed_shots_fired);
        self.last_observed_shots_fired = latest_shots;
    }
    const flash_intensity = gfx_hud.computeFlashIntensity(self.last_fire_ns, now_ns);

    // Pass 7.7 follow-up (death freeze) — local-player death state
    // for the HUD's dim overlay + draining respawn bar. Read
    // straight from sim's inline `HealthState`: the sim already ran
    // this frame's ticks above on this same (main) thread, so the
    // read is current and race-free. `hp == 0` is the dead state;
    // `hostRespawnRemaining` turns the host's death tick into the
    // `[0, 1]` drain fraction. Offline / server modes drive this
    // honestly; a client's local host slot never dies in its own
    // health table (the server is authoritative), so the overlay
    // there awaits the networked-death seam — documented, not wired.
    const host_dead = self.sim.health.hp[health_mod.HOST_INDEX] == 0;
    const respawn_remaining = hostRespawnRemaining(self, host_dead);
    gfx_hud.update(
        &self.hud,
        &self.stats,
        self.renderer.display_refresh_hz,
        @floatCast(self.renderer.drawable_pixels.width),
        @floatCast(self.renderer.drawable_pixels.height),
        firing,
        flash_intensity,
        host_dead,
        respawn_remaining,
    );

    // 6. Draw the lit scene + FX + HUD via the render graph. Build
    // the per-pass contexts on the stack — they're small (a few
    // pointers each) and the graph stores their addresses, not
    // copies.
    //
    // `now_ns` was captured before `tickAdvance`; reuse it so the
    // interp alpha is consistent with the sim's `last_tick_ns`
    // anchor that just got advanced (i.e. alpha=0 right after
    // publish, climbing toward 1 as the next tick approaches).
    const uniforms = buildFrameUniforms(self, now_ns);
    const opaque_ctx = gfx_frame.OpaqueContext{
        .mesh = &self.mesh,
        .pso = &self.opaque_pso,
        .uniforms = &uniforms,
    };

    // 6a. Pass 7.4 — produce the per-frame FX instance list from
    // the published snapshot. `produceFxFrame` is split out
    // (CLAUDE rule 5) because it touches the snapshot ring and the
    // function would push `runOneFrame` past its 70-line budget.
    produceFxFrame(self);
    const fx_buffer = gfx_fx.fxBuffersUpload(&self.fx_buffers, self.frame_index, &self.fx_frame);
    const fx_uniforms: gfx_shaders.FxUniforms = .{ .view_proj = uniforms.view_proj };
    const fx_ctx = gfx_frame.FxContext{
        .pso = &self.fx_pso,
        // When `instance_count == 0` the buffer is null and the
        // graph skips the FX pass entirely; binding null would
        // trip a Metal validation assertion otherwise.
        .instance_buffer = fx_buffer orelse null,
        .instance_count = self.fx_frame.instance_count,
        .uniforms = &fx_uniforms,
    };

    // 6b. Pass 7.7 — produce the per-frame peer instance list
    // from the published snapshot. Skips `players[0]` (the local
    // viewer); emits one instance per active peer slot. The
    // upload is null when there are no peers, which the render
    // graph uses to skip the peer pass entirely (saves a Metal
    // command-encoder allocation in single-player frames).
    producePeerFrame(self);
    const peer_buffer = gfx_peers.peerBuffersUpload(
        &self.peer_buffers,
        self.frame_index,
        &self.peer_frame,
    );
    const peer_uniforms: gfx_shaders.PeerUniforms = .{
        .view_proj = uniforms.view_proj,
        .sun_dir = .{ .v = .{
            box_map.map.sun_dir.x(),
            box_map.map.sun_dir.y(),
            box_map.map.sun_dir.z(),
            gfx_shaders.default_ambient,
        } },
    };
    const peer_ctx = gfx_frame.PeerContext{
        .pso = &self.peer_pso,
        .vertex_buffer = self.peer_buffers.vertex_buffer,
        .index_buffer = self.peer_buffers.index_buffer,
        // When `instance_count == 0` the buffer is null and the
        // graph skips the peer pass entirely; binding null would
        // trip a Metal validation assertion otherwise.
        .instance_buffer = peer_buffer orelse null,
        .index_count = self.peer_buffers.index_count,
        .instance_count = self.peer_frame.instance_count,
        .uniforms = &peer_uniforms,
    };

    const hud_ctx = gfx_frame.HudContext{
        .pso = &self.hud_pso,
        .frame = &self.hud,
    };
    var vsync_wait_ns: u64 = 0;
    if (!gfx_frame.drawFrame(
        &self.renderer,
        &self.graph,
        &opaque_ctx,
        &peer_ctx,
        &fx_ctx,
        &hud_ctx,
        &vsync_wait_ns,
    )) {
        // `nextDrawable` returned nil — common during display
        // reconfiguration. We bump a counter and keep going.
        self.frames_dropped += 1;
    }

    // 7. Record this frame's wall-clock time + CPU work time. The
    // reporter flushes a one-liner to stderr at most once per
    // `report_interval_ns` (1 s).
    //
    // CPU work = (now - cpu_work_start) - vsync_wait. Subtracting
    // the vsync stall is the whole point: with display-sync on,
    // `nextDrawable` absorbs all our slack so the wall-clock frame
    // time is pinned to 1/refresh regardless of load. The bars on
    // the HUD must reflect actual headroom, which is what this
    // delta gives us. Saturating subtract guards against the
    // pathological case where the clock measurements are near-
    // identical and noise pushes the difference negative.
    const cpu_work_end_ns: u64 = clock.nowNanoseconds();
    assert(cpu_work_end_ns >= cpu_work_start_ns);
    const wall_ns: u64 = cpu_work_end_ns - cpu_work_start_ns;
    const cpu_work_ns: u64 = if (wall_ns > vsync_wait_ns) wall_ns - vsync_wait_ns else 0;
    frame_stats.recordFrame(&self.stats, cpu_work_ns);

    // 7b. Periodic audio diagnostic. Sim pushes audio events
    // into the SPSC ring; the OS-owned audio thread drains them
    // through `mixer.process`. If `shots_fired` advances but
    // `events_drained_total` doesn't, the bug is in the
    // sim→ring→mixer plumbing. If `ring_overruns` is non-zero
    // the producer is outpacing the consumer (audio thread
    // stalled — should never happen in normal play). If both
    // counters advance but no sound is audible, the bug is
    // downstream of CoreAudio (system volume, output device
    // routing, etc.).
    logAudioDiagnostic(self);

    // 7c. Periodic net diagnostic. Mirrors the audio cadence so
    // a developer scanning stderr sees both lines side-by-side
    // once per second. Offline mode is a no-op.
    logNetDiagnostic(self);

    self.frame_index += 1;
    return self.running;
}

/// Print a one-line audio diagnostic at most once per
/// `stats.report_interval_ns` (1 s). Reads diagnostic counters
/// only — never mutates mixer or backend state. Counters are
/// monotonic single-writer values; reading them from the main
/// thread without synchronisation is safe (we may see a slightly
/// stale value, never a torn one for u64 on aarch64).
fn logAudioDiagnostic(self: *Engine) void {
    const now_ns = clock.nowNanoseconds();
    if (now_ns < self.last_audio_log_ns) return; // monotonic clock; defensive
    const elapsed_ns: u64 = now_ns - self.last_audio_log_ns;
    if (elapsed_ns < self.stats.report_interval_ns) return;
    self.last_audio_log_ns = now_ns;

    const weapons_mod = @import("sim/weapons.zig");
    const armed_str: []const u8 = if (self.audio.armed) "armed" else "silent";
    const shots_fired: u32 = self.sim.weapon.shots_fired;
    const fire_drained: u32 = self.mixer.events_by_sound_id[weapons_mod.SOUND_ID_FIRE];
    const impact_drained: u32 = self.mixer.events_by_sound_id[weapons_mod.SOUND_ID_IMPACT];
    const last_id: u8 = self.mixer.last_voice_sound_id;
    const last_dist: f32 = self.mixer.last_voice_distance;
    const last_gl: f32 = self.mixer.last_voice_gain_l;
    const last_gr: f32 = self.mixer.last_voice_gain_r;
    const cb_invocations: u64 = self.audio.callback_invocations;
    // Pass 7.5.1 ring diagnostics: `overruns` should stay at 0
    // under any realistic load; `pending` is the instantaneous
    // backlog (typically 0–2 between callbacks).
    const ring_overruns: u64 = self.audio_event_ring.overruns_total.load(.monotonic);
    const ring_pending: u64 = audio_event_ring_mod.pendingCount(self.audio_event_ring);

    // `fire_drained` and `impact_drained` should track
    // `shots_fired` (every shot emits a fire event; only hits emit
    // an impact event). If `impact_drained < shots_fired - misses`,
    // hits are landing but the mixer isn't seeing them — a sim
    // → ring bug. `last_*` shows the last started voice's
    // listener-relative distance and stereo gains; gain near zero
    // explains "event drained but no sound heard."
    std.debug.print(
        "[audio] {s} cb={d} shots={d} fire={d} impact={d} active={d} ring={d}/{d} overruns={d} | last id={d} dist={d:.2}m L={d:.2} R={d:.2}\n",
        .{
            armed_str,
            cb_invocations,
            shots_fired,
            fire_drained,
            impact_drained,
            audio_mixer.activeVoiceCount(self.mixer),
            ring_pending,
            audio_event_ring_mod.Capacity,
            ring_overruns,
            last_id,
            last_dist,
            last_gl,
            last_gr,
        },
    );
}

/// Print a one-line net diagnostic at most once per
/// `stats.report_interval_ns` (1 s). Offline mode is a no-op so
/// stderr stays uncluttered when net isn't engaged.
///
/// Server line: connected/pending peer counts + the cumulative
/// deltas-sent / bytes-sent / baseline-hit-rate. A stalled handshake
/// shows up as `connected=0 pending=N`; a stalled send shows up
/// as `sent=N bytes=...` not advancing.
///
/// Client line: connection state + the latest decoded tick. A
/// healthy connection has `latest_decoded` advancing at roughly
/// the server's send cadence; a stalled receive shows up as
/// `decoded` not advancing or `errors` growing.
fn logNetDiagnostic(self: *Engine) void {
    const ns = self.net orelse return;
    const now_ns = clock.nowNanoseconds();
    if (now_ns < self.last_net_log_ns) return; // monotonic clock; defensive
    const elapsed_ns: u64 = now_ns - self.last_net_log_ns;
    if (elapsed_ns < self.stats.report_interval_ns) return;
    self.last_net_log_ns = now_ns;

    const connected = net_mod.connectedPeerCount(ns);
    const pending = net_mod.pendingPeerCount(ns);
    const c = &ns.counters;

    switch (ns.mode) {
        .server => {
            const total = c.baseline_hits_total + c.baseline_misses_total;
            const hit_pct: f32 = if (total == 0)
                0.0
            else
                @as(f32, @floatFromInt(c.baseline_hits_total)) /
                    @as(f32, @floatFromInt(total)) * 100.0;
            // Pass 8.7.1: inputs_in surfaces the recv path
            // health. Decode errors / stale drops / duplicates
            // appear on the second half so a sustained issue is
            // visible without expanding the line into a HUD.
            // Pass 8.7.2: peer_sim_active surfaces the count of
            // peer players sim is currently advancing. Lags
            // connected by at most one frame (reconciliation
            // runs after netTick), so a steady-state mismatch is
            // a bug in the reconcile loop.
            const peer_sim_active = peer_players_mod.peerCount(self.peer_players);
            // Pass 8.7.9: lag-comp counters surface the rewind
            // health. `latest_tick` is the most recent recorded
            // history slot — should track sim's tick index minus
            // one (the sentinel-skip on tick 0). `rewound` is the
            // running count of fires that consulted the ring;
            // `cap_hits` is the subset that landed on a peer
            // (peer-vs-peer hit rate proxy). `oow` (out-of-window)
            // should stay at 0 on a healthy LAN; sustained
            // non-zero means a peer's view-tick is more than
            // ~1 s behind sim's latest publish — RTT, bandwidth,
            // or per-peer stall investigation territory. The
            // block reads zeroed when no history is attached
            // (server-only feature) which prints visibly as
            // `latest=0 rewound=0 cap_hits=0 oow=0`.
            var lagcomp_latest: u32 = 0;
            var lagcomp_rewound: u64 = 0;
            var lagcomp_cap_hits: u64 = 0;
            var lagcomp_oow: u64 = 0;
            if (self.player_history) |hist| {
                lagcomp_latest = hist.latest_tick;
                lagcomp_rewound = hist.rewound_fires_total;
                lagcomp_cap_hits = hist.capsule_hits_total;
                lagcomp_oow = hist.out_of_window_drops_total;
            }
            // Pass 8.7.10: damage / death / respawn counters
            // sourced from sim's inline `HealthState`. `dmg` is
            // the total damage applications that actually
            // landed on a live target (capsule hits that
            // weren't on a corpse); `deaths` is the subset that
            // killed; `respawns` should track `deaths` with a
            // 1-second delay per kill. `host_hp` surfaces the
            // local player's current HP so an operator can
            // verify the server's own player got shot. The
            // block reads from `sim.health` unconditionally
            // because the table is inline (no optional pointer
            // to nil-check, unlike `player_history`).
            const dmg_total = self.sim.health.damage_applied_total;
            const deaths_total = self.sim.health.deaths_total;
            const respawns_total = self.sim.health.respawns_total;
            const host_hp = self.sim.health.hp[health_mod.HOST_INDEX];
            // Pass 8.8: synthetic packet-loss accounting. The
            // `loss_send` field surfaces the cumulative send-side
            // drops attributable to the `--loss` CLI flag. On a
            // non-loss run the field stays at 0 for the entire
            // process lifetime; we still emit it so an operator
            // can confirm the no-loss path is wired correctly.
            const loss_send_total = ns.transport.synthetic_send_drops_total;
            std.debug.print(
                "[net] server peers={d}/{d} pending={d} sent={d} bytes={d} errors={d} baseline_hit={d:.1}% inputs_in={d} accepted={d} dec_err={d} stale={d} dup={d} peer_sim={d} lagcomp latest={d} rewound={d} cap_hits={d} oow={d} dmg={d} deaths={d} respawns={d} host_hp={d} loss_send={d}\n",
                .{
                    connected,
                    limits.MAX_NET_CONNECTIONS,
                    pending,
                    c.deltas_sent_total,
                    c.delta_bytes_sent_total,
                    c.delta_send_errors_total,
                    hit_pct,
                    c.inputs_received_total,
                    c.inputs_accepted_total,
                    c.input_decode_errors_total,
                    c.inputs_dropped_stale_total,
                    c.inputs_dropped_duplicate_total,
                    peer_sim_active,
                    lagcomp_latest,
                    lagcomp_rewound,
                    lagcomp_cap_hits,
                    lagcomp_oow,
                    dmg_total,
                    deaths_total,
                    respawns_total,
                    host_hp,
                    loss_send_total,
                },
            );
        },
        .client => {
            const conn_state = ns.transport.connections[ns.client_handshake.server_conn_index].state;
            const state_str: []const u8 = switch (conn_state) {
                .invalid => "invalid",
                .pending => "pending",
                .connected => "connected",
                .disconnected => "disconnected",
            };
            // Pass 8.7.1: inputs_out surfaces the client's send
            // path. `send_err` should stay 0; a sustained non-
            // zero means the kernel send buffer is full (game-
            // breaking on a LAN, recoverable on the internet).
            // Pass 8.7.3: reconcile_* counters surface the
            // prediction reconciliation health. `snapped` should
            // stay near zero on a healthy LAN (predictions match
            // authoritative); a sustained non-zero value points
            // at a sim divergence between client and server.
            // `replay_ticks` divided by `snapped` is the average
            // replay depth — should track the round-trip latency
            // in ticks (~RTT × SIM_HZ).
            const rc = &ns.reconcile_counters;
            // Pass 8.8: same `loss_send` surface on the client
            // side. Mirrors the server line so an operator
            // running both ends sees symmetric loss accounting.
            const loss_send_total = ns.transport.synthetic_send_drops_total;
            std.debug.print(
                "[net] client {s} decoded={d} errors={d} latest_tick={d} handshake_reqs={d} inputs_out={d} send_err={d} my_slot={d} reconcile invocs={d} in_sync={d} snapped={d} replay_ticks={d} too_long={d} loss_send={d}\n",
                .{
                    state_str,
                    c.deltas_decoded_total,
                    c.delta_decode_errors_total,
                    c.latest_decoded_tick,
                    ns.client_handshake.handshake_requests_sent_total,
                    c.inputs_sent_total,
                    c.input_send_errors_total,
                    ns.client_my_slot,
                    rc.invocations_total,
                    rc.in_sync_total,
                    rc.snapped_total,
                    rc.replay_ticks_total,
                    rc.replay_too_long_total,
                    loss_send_total,
                },
            );
        },
        .offline => unreachable,
    }
}

/// Build the per-frame uniform blob handed to the opaque PSO.
///
/// Pass 7.1: the camera is now derived from the published snapshot
/// pair, lerped by `alpha = (now - last_tick_ns) / TICK_PERIOD_NS`.
/// The fixed Phase 6.1 camera (`self.camera.viewProj(aspect)`) is
/// kept as a fallback for the very first frame, before sim has
/// published its first non-empty snapshot — without it the renderer
/// would briefly show a degenerate camera looking from (0,0,0)
/// toward (0,0,0).
///
/// `params.x` (ambient) and `params.y` (ao_strength) are pulled from
/// the `gfx_shaders` defaults; a future debug HUD can override them
/// without touching this function.
fn buildFrameUniforms(self: *const Engine, now_ns: u64) gfx_shaders.FrameUniforms {
    assert(self.renderer.drawable_pixels.height > 0);
    const aspect: f32 = @floatCast(
        self.renderer.drawable_pixels.width / self.renderer.drawable_pixels.height,
    );
    const view_proj = composeViewProj(self, now_ns, aspect);
    return .{
        .view_proj = view_proj,
        .sun_dir = math.Vec4.fromVec3(box_map.map.sun_dir, 0.0),
        .albedo = gfx_shaders.default_albedo,
        .params = math.Vec4.init(
            gfx_shaders.default_ambient,
            gfx_shaders.default_ao_strength,
            0.0,
            0.0,
        ),
    };
}

/// Compose the view-projection matrix for the current frame.
///
/// Decision tree:
///   * Sim hasn't ticked yet (`!initialised`)        → fixed camera
///   * Latest snapshot has no players (player_count = 0) → fixed
///     camera (this only happens between init and first tick)
///   * Otherwise → snapshot-interpolated camera
///
/// The interpolation alpha is `(now - last_tick_ns) / TICK_PERIOD_NS`
/// clamped to [0, 1]. With sim at 128 Hz and render at 120 Hz, this
/// produces a smooth camera that lags ~one tick (~7.8 ms) behind real
/// time — the standard render-side interpolation tradeoff.
fn composeViewProj(self: *const Engine, now_ns: u64, aspect: f32) math.Mat4 {
    if (!self.sim.initialised) return self.camera.viewProj(aspect);

    const view = snapshot.renderClaim(self.snapshots);
    if (view.latest.player_count == 0) return self.camera.viewProj(aspect);

    // Lag-comp interp: alpha goes from 0 right after publish to 1
    // just before next publish. Render trails sim by one tick.
    var alpha: f32 = 0.0;
    if (now_ns > self.sim.last_tick_ns) {
        const elapsed_f: f32 = @floatFromInt(now_ns - self.sim.last_tick_ns);
        const period_f: f32 = @floatFromInt(tick.TICK_PERIOD_NS);
        alpha = std.math.clamp(elapsed_f / period_f, 0.0, 1.0);
    }

    const cam = gfx_camera.fromPlayerSnapshots(
        &view.prev.players[0],
        &view.latest.players[0],
        alpha,
    );
    return cam.viewProj(aspect);
}

/// Build the FX instance list for the current frame from the
/// published snapshot. Only the lerped eye position is needed
/// after Pass 7.4's muzzle-flash relocation — tracers use it for
/// their billboard up-axis, decals don't use it at all.
///
/// Why we don't reuse `composeViewProj`'s intermediate `Camera`
/// ------------------------------------------------------------
/// `composeViewProj` already throws away the per-snapshot Camera
/// it builds. Re-deriving the eye here from the snapshot keeps
/// the data flow clean: render reads the snapshot exactly once per
/// frame, in `runOneFrame`. The cost is one quaternion-derived
/// matrix per frame — negligible compared to the FX upload itself
/// — and we avoid stashing per-frame state on `Engine` that exists
/// purely to ferry data between `composeViewProj` and `produceFx`.
fn produceFxFrame(self: *Engine) void {
    if (!self.sim.initialised) {
        self.fx_frame.instance_count = 0;
        return;
    }
    const view = snapshot.renderClaim(self.snapshots);
    if (view.latest.player_count == 0) {
        self.fx_frame.instance_count = 0;
        return;
    }

    // Build the same alpha as `composeViewProj` so the FX eye
    // tracks the rendered camera frame-perfectly. CLAUDE rule 10
    // — don't duplicate the alpha math; pull it out into a helper.
    const alpha = renderInterpAlpha(self);
    const cam = gfx_camera.fromPlayerSnapshots(
        &view.prev.players[0],
        &view.latest.players[0],
        alpha,
    );

    gfx_fx.produce(&self.fx_frame, .{
        .snap = view.latest,
        .eye = cam.eye,
    });
}

/// Build the peer-capsule instance list for the current frame from
/// the published snapshot. Skips `players[0]` (the local viewer);
/// emits one instance per active peer slot. Pre-spawn (sim not yet
/// initialised) or empty-snapshot frames produce an empty list,
/// which the render graph uses to skip the peer pass entirely.
///
/// Why we don't interpolate peer poses (Pass 7.7 v1 limitation)
/// -------------------------------------------------------------
/// The local camera is built via `gfx_camera.fromPlayerSnapshots`
/// which lerps `prev` <-> `latest` by render-tick alpha. Peer
/// capsules use `latest` only, so they snap to each authoritative
/// tick boundary (7.8 ms at 128 Hz sim). At 120 Hz render this is
/// invisible for stationary peers and barely noticeable on moving
/// peers (≤ 1 frame of stutter at the tick boundary).
///
/// A future pass could add a `producePeerFrameLerped` that builds
/// a per-peer slerp between `prev.players[i]` and `latest.players[i]`
/// keyed by `player_ids[i]` (since slot index is *not* stable
/// across snapshots when peers join/leave). v1 ships the simpler
/// path. CLAUDE rule 7 — the visual delta is well under the noise
/// floor that the back-of-envelope budget cares about.
fn producePeerFrame(self: *Engine) void {
    if (!self.sim.initialised) {
        self.peer_frame.instance_count = 0;
        return;
    }
    const view = snapshot.renderClaim(self.snapshots);
    if (view.latest.player_count == 0) {
        self.peer_frame.instance_count = 0;
        return;
    }
    gfx_peers.produce(&self.peer_frame, view.latest);
}

/// Compute the snapshot-interp alpha for the current render frame.
/// Shared between `composeViewProj` and `produceFxFrame` so the FX
/// basis tracks the rendered camera bit-for-bit. CLAUDE rule 10:
/// avoid duplication of the cadence-derived alpha calculation.
fn renderInterpAlpha(self: *const Engine) f32 {
    if (!self.sim.initialised) return 0.0;
    const now_ns = clock.nowNanoseconds();
    if (now_ns <= self.sim.last_tick_ns) return 0.0;
    const elapsed_f: f32 = @floatFromInt(now_ns - self.sim.last_tick_ns);
    const period_f: f32 = @floatFromInt(tick.TICK_PERIOD_NS);
    return std.math.clamp(elapsed_f / period_f, 0.0, 1.0);
}

/// Read `PLAYER_FLAG_FIRING` for `players[0]` across both published
/// snapshots. Returns false before sim has produced its first
/// snapshot (in which case the crosshair stays in idle colour).
///
/// Why we OR across `prev` and `latest`. The FIRING bit is sticky
/// for exactly one sim tick (`weapons.update` clears it on the
/// next tick). At 128 Hz sim vs 120 Hz render the tick periods are
/// 7.81 ms and 8.33 ms respectively, so sim publishes ~7% more
/// often than render samples — roughly every 14 render frames sim
/// double-publishes between two `renderClaim`s. On those frames a
/// FIRING tick that landed in the older publish would be invisible
/// to render (the firing snapshot becomes `prev`, the not-firing
/// one becomes `latest`) and the shot's muzzle flash + crosshair
/// flash would be dropped while the shot itself (hitscan, audio,
/// decal) still happened. Widening the visible window to two sim
/// ticks (~15.6 ms) covers every realistic sim/render cadence pair
/// and gracefully degrades for the rare 3-substep frame.
///
/// Split out so `runOneFrame` stays readable per CLAUDE rule 5.
/// CLAUDE rule 11 — positive invariant: "player exists AND firing
/// in prev or latest" rather than "no player OR not firing".
fn readFiringFlag(self: *const Engine) bool {
    if (!self.sim.initialised) return false;
    const view = snapshot.renderClaim(self.snapshots);
    const latest_firing = view.latest.player_count > 0 and
        (view.latest.players[0].flags & snapshot.PLAYER_FLAG_FIRING) != 0;
    const prev_firing = view.prev.player_count > 0 and
        (view.prev.players[0].flags & snapshot.PLAYER_FLAG_FIRING) != 0;
    return latest_firing or prev_firing;
}

/// Read `players[0].shots_fired` from the latest published
/// snapshot. Returns 0 before sim has produced its first publish
/// (the seeded zero-init buffers). Unlike `readFiringFlag`, we
/// only need `latest` — the counter is monotonic, so the freshest
/// snapshot strictly dominates `prev` for change detection.
/// Reading from `latest.players[0]` touches a cache line
/// `composeViewProj` will hit two function calls later, so this
/// is effectively free.
///
/// Split out so `runOneFrame` stays readable per CLAUDE rule 5.
/// CLAUDE rule 11 — positive invariant in the asserts at the
/// call site: "counter advanced" rather than "counter not stale".
fn readShotsFiredCount(self: *const Engine) u32 {
    if (!self.sim.initialised) return 0;
    const view = snapshot.renderClaim(self.snapshots);
    if (view.latest.player_count == 0) return 0;
    return view.latest.players[0].shots_fired;
}

/// Fraction of the host's respawn window still remaining, in
/// `[0, 1]`: 1.0 the instant the host dies, draining to 0.0 when
/// the respawn becomes ready. The HUD turns this into the
/// draining respawn bar's fill width. Returns 0 when alive (the
/// HUD ignores the value in that case, but a defined return keeps
/// the call site total).
///
/// Reads sim's live tick + the host's `death_tick`; the host
/// always uses the human `RESPAWN_DELAY_TICKS` window (peers and
/// bots can differ via `peer_respawn_delay_ticks`, but the local
/// player is always a human). Single-threaded with the sim step,
/// so the read is current.
///
/// CLAUDE rule 17: a cosmetic HUD readout must never abort a
/// frame, so the "clock ran backwards" negative space recovers to
/// a full bar rather than asserting.
fn hostRespawnRemaining(self: *const Engine, host_dead: bool) f32 {
    if (!host_dead) return 0.0;
    const delay: u32 = health_mod.RESPAWN_DELAY_TICKS;
    assert(delay >= 1); // health.zig pins this at comptime; restate locally.
    const death_tick: u32 = self.sim.health.death_tick[health_mod.HOST_INDEX];
    const now_tick: u32 = @intCast(self.sim.tick_index & 0xFFFF_FFFF);
    if (now_tick < death_tick) return 1.0; // see doc comment.
    const elapsed: u32 = now_tick - death_tick;
    const elapsed_clamped: u32 = if (elapsed < delay) elapsed else delay;
    const remaining_ticks: u32 = delay - elapsed_clamped;
    const fraction: f32 =
        @as(f32, @floatFromInt(remaining_ticks)) / @as(f32, @floatFromInt(delay));
    // Pair of post-conditions (CLAUDE rule 3): the fraction is a
    // well-formed `[0, 1]` the HUD's own asserts also require.
    assert(fraction >= 0.0);
    assert(fraction <= 1.0);
    return fraction;
}

/// Reconcile sim's `peer_players` with the transport's connection
/// table for Pass 8.7.2. For each connection slot:
///   * `connected` and `peer_players[slot].state == inactive`:
///     activate at the box-map spawn picked by
///     `peer_players.peerSpawnForSlot`.
///   * not `connected` (pending / disconnected / invalid) and
///     `peer_players[slot].state == active`: deactivate so the
///     next snapshot drops the peer.
///   * stable states (both active+connected or both
///     inactive+!connected): no-op.
///
/// Idempotent on stable-state frames. Called once per frame in
/// server mode after `netTick`.
///
/// CLAUDE rule 5: 26 lines.
fn reconcilePeerPlayers(self: *Engine, ns: *const net_mod.NetState) void {
    assert(ns.mode == .server);
    const pp = self.peer_players;

    // Cap the scan at the transport's high-water mark; slots
    // beyond it have never been brought up by the connection
    // table and can't be `connected`. Walking only the live
    // range keeps the cost proportional to actual peer count.
    var slot: u32 = 0;
    while (slot < ns.transport.connection_high_water) : (slot += 1) {
        const conn_connected = ns.transport.connections[slot].state == .connected;
        const peer_active = pp.state[slot] == .active;
        if (conn_connected and !peer_active) {
            const spawn = peer_players_mod.peerSpawnForSlot(slot);
            peer_players_mod.peerActivate(pp, slot, spawn.xy, spawn.yaw);
            // Pass 8.7.10 — reset the peer's HP table entry on
            // a fresh activation. Without this, a slot whose
            // prior occupant died and disconnected mid-respawn
            // would carry the dead state into the new
            // connection. `healthResetSlot` preserves the
            // per-slot `respawn_count` so the spawn-picker
            // rotation continues across slot reuse.
            health_mod.healthResetSlot(&self.sim.health, slot);
        } else if (!conn_connected and peer_active) {
            peer_players_mod.peerDeactivate(pp, slot);
        }
        // else: stable; no-op.
    }
    // Post: every connected peer below the high water has an
    // active slot. CLAUDE rule 3 — the matching invariant is
    // expensive to check in full (linear scan), so we sample
    // the slot we just touched.
    if (ns.transport.connection_high_water > 0) {
        const top = ns.transport.connection_high_water - 1;
        if (ns.transport.connections[top].state == .connected) {
            assert(pp.state[top] == .active);
        }
    }
}

/// Pass 7.6 — initialise the AI bot pool + adapter context.
/// Called from `initInPlace` after `peer_players` is up but
/// before sim's attach. The adapter context holds borrowed
/// pointers that the bot lookup callback dereferences per
/// tick; storing them inline keeps the address space stable
/// for the function-pointer pair sim retains.
///
/// Seed: fixed constant in v1 (`BOT_SEED_V1`). The seed is
/// mixed with the per-slot index inside `botInitInPlace` so
/// every bot gets an independent RNG stream. A future `--bot-
/// seed N` CLI flag is the trivial generalisation; we don't
/// add the flag until there's a use case (regression debug,
/// recorded match replay) that needs to vary it.
///
/// `bot_count` is the CLI-validated value; the CLI gate has
/// already enforced `bot_count <= MAX_NET_PLAYERS`, so the
/// assertion here is the witness, not a defense.
///
/// CLAUDE rule 5: 20 lines.
fn initBotsInPlace(self: *Engine, bot_count: u32) void {
    assert(bot_count <= ai_bot.MAX_BOTS);

    self.bot_count = bot_count;

    // Initialise every bot slot — even the unused ones — so a
    // future hot-reload that flips a slot on doesn't observe
    // an uninitialised `Bot`. Cost is one `botDriverInitInPlace`
    // call per slot — a few hundred ns total, paid once.
    var i: u32 = 0;
    while (i < ai_bot.MAX_BOTS) : (i += 1) {
        ai_bot.botInitInPlace(&self.bots[i], BOT_SEED_V1, i);
    }

    // Adapter context. Holds the pointer pair sim needs at
    // every lookup. Pointer to `self.sim.player` is the host's
    // capsule (the AI's perception target); `self.bvh` is the
    // static-level BVH for line-of-sight rays.
    self.bot_context = .{
        .bots = &self.bots,
        .peer_players = self.peer_players,
        .observer = &self.sim.player,
        .bvh = self.bvh,
        .bot_count = bot_count,
    };

    // Post: bot_count fits and the adapter sees what we set.
    assert(self.bot_count == bot_count);
    assert(self.bot_context.bot_count == bot_count);
}

/// Fixed RNG seed for v1's bots. Mixed per-slot in
/// `botInitInPlace`. A future `--bot-seed N` flag would
/// replace this constant; for now the bots play the same
/// match every run, which makes regression debugging easier.
const BOT_SEED_V1: u64 = 0xB07_5EED_BEEF_C0DE;

/// Pass 7.6 — activate the first `bot_count` peer slots so
/// sim's `applyPeerInputs` walks them on every tick. Called
/// once at init after the bot pool is up; bots never
/// deactivate (no disconnect / death cycle gating slot
/// lifecycle in offline mode).
///
/// Spawn poses come from `peerSpawnForSlot`, which round-
/// robins over the box-map's two opposing spawns. A future
/// per-slot spawn picker would replace the helper call here
/// with a richer policy (e.g. "don't spawn bot N on top of
/// bot N-1"); v1 accepts the round-robin overlap because
/// the bots spread out within ~1 s of sim time.
///
/// CLAUDE rule 5: 14 lines.
fn activateBotPeerSlots(self: *Engine) void {
    assert(self.bot_count > 0);
    assert(self.bot_count <= ai_bot.MAX_BOTS);

    var slot: u32 = 0;
    while (slot < self.bot_count) : (slot += 1) {
        const spawn = peer_players_mod.peerSpawnForSlot(slot);
        peer_players_mod.peerActivate(self.peer_players, slot, spawn.xy, spawn.yaw);
        // Mirror the per-slot HP reset the network path does
        // in `reconcilePeerPlayers` so a fresh bot spawn
        // starts at full HP. Symmetric idiom.
        health_mod.healthResetSlot(&self.sim.health, slot);
    }
}

/// Drain every input event and apply it to `state`. Returns the
/// number of events drained for diagnostics.
///
/// The loop is bounded by `INPUT_RING_CAPACITY` because that is the
/// strict upper bound on how many events can be sitting in an SPSC
/// ring — not by `MAX_EVENTS_PER_PUMP`, which bounds a single pump
/// call's throughput (a different invariant). Today the two share a
/// value; once they diverge, the ring cap is the right one here.
fn drainInputRingIntoState(ring: *input.EventRing, state: *input_state_mod.InputState) u32 {
    var events_drained: u32 = 0;
    var i: u32 = 0;
    while (i < limits.INPUT_RING_CAPACITY) : (i += 1) {
        const ev = ring.pop() orelse break;
        events_drained += 1;
        input_state_mod.applyEvent(state, ev);
    }
    // Strict-less-than: the loop only reaches the cap if `pop` kept
    // returning events for `INPUT_RING_CAPACITY` consecutive iterations
    // *without* hitting the empty case — i.e. the ring was completely
    // full and somehow stayed that way. SPSC semantics make that
    // unreachable (the consumer drains as it goes), so the assertion
    // is a real DoS check, not a tautology.
    assert(i < limits.INPUT_RING_CAPACITY);
    if (ring.dropped_count > 0) {
        std.debug.print(
            "[input] dropped={d} events; raise INPUT_RING_CAPACITY\n",
            .{ring.dropped_count},
        );
        ring.dropped_count = 0;
    }
    return events_drained;
}

/// Run the engine until the user quits. The quit path goes through
/// our `GooeyAppDelegate` — Cmd+Q (NSApp terminate:), the red close
/// button, and Cmd+W all flip `running = false` and return
/// `NSTerminateCancel` / `NO`, which keeps AppKit from calling
/// `exit(0)`. We then unwind cleanly through this loop and back to
/// `main`, where Phase 6 will get a place to drain in-flight Metal
/// command buffers before the device deallocates.
pub fn run(self: *Engine) void {
    while (runOneFrame(self)) {}
    assert(!self.running);
}
