//! Per-frame render encoding -- Phase 6.2 + Phase 7 Pass 7.4.
//!
//! The frame is split across two entry points (lever 5b):
//! `acquireDrawable` blocks on `nextDrawable` for the vsync wait,
//! and `encodeAndPresent` builds a `rg.Graph` describing the frame's
//! render passes, executes the graph against a single command buffer,
//! then presents and commits. The frame loop calls them with input +
//! sim work in between, so the just-in-time late-latch can sample the
//! freshest input after the wait. `encodeAndPresent` runs six passes,
//! which `rg.zig` draws in one encoder so the image never leaves tile
//! memory between them:
//!
//!   1. **opaque** -- clears color + depth, draws the box-map mesh
//!      with the `OpaquePso`. CCW back-face culling, depth on +
//!      write on. Stores depth so the peer + FX passes can read it.
//!   2. **peers**  -- loads color + depth, draws one capsule per
//!      remote player / bot with a `SolidPso`. CCW back-face
//!      culling (the capsule mesh is closed). Writes color *and*
//!      depth so the FX pass that follows can occlude tracers
//!      behind peer capsules. Skipped entirely when no peers are
//!      visible (`PeerFrame.instance_count == 0`). (Pass 7.7)
//!   3. **viewmodel** -- draws the player's own rifle, unless they are
//!      dead. Its depth is squeezed in front of the world's.
//!   4. **fx**     -- loads color + depth (no clear), draws decals,
//!      tracers, and sparks with the `FxPso`. Source-
//!      over premultiplied alpha, depth read-only (test on, write
//!      off), no cull (so wall decals work from either side).
//!      Skipped entirely when `FxFrame.instance_count == 0`.
//!   5. **overlay** -- a game may repaint all of that, such as with a thermal sight
//!      would show it. Skipped while the player uses their own eyes.
//!   6. **hud**    -- loads the FX output (no clear), draws the
//!      frame-time histogram + crosshair with the `HudPso`. Source-
//!      over premultiplied alpha, depth ignored, no cull.
//!
//! Why two `ctx` structs and not one
//! ----------------------------------
//! Each pass's encode callback only needs the data for *its* pass,
//! and the type-erased `ctx: ?*const anyopaque` punches through Zig's
//! type system once. Two structs means two `@alignCast` + two
//! `@ptrCast` at the call site -- one per callback, each visible
//! and explicit. A single mega-context would let one pass's
//! callback reach state belonging to another (e.g. the HUD reading
//! opaque uniforms), which is exactly the impedance the render
//! graph is supposed to introduce.
//!
//! Allocation discipline
//! ---------------------
//! `encodeAndPresent` runs after the sentinel allocator is armed. It
//! must not allocate -- every ObjC method dispatch is on an existing
//! object or returns autoreleased into the per-frame pool. The
//! `MTLRenderPassDescriptor`s built inside `rg.execute` are
//! autoreleased; the encoders are not retained beyond `endEncoding`.

const std = @import("std");
const assert = std.debug.assert;

const buffers = @import("buffers.zig");
const clock = @import("../platform/clock.zig");
const gpu_counters = @import("gpu_counters.zig");
const gpu_timer = @import("gpu_timer.zig");
const hud = @import("hud.zig");
const limits = @import("../limits.zig");
const metal = @import("../platform/metal.zig");
const metal_api = @import("../platform/metal_api.zig");
const objc = @import("../platform/objc.zig");
const pass_stats = @import("../telemetry/pass_stats.zig");
const present_timer = @import("present_timer.zig");
const peers = @import("peers.zig");
const pipelines = @import("pipelines.zig");
const rg = @import("rg.zig");
const shaders = @import("shaders.zig");
const smoke = @import("smoke.zig");
const sun_map = @import("sun_map.zig");

// =============================================================================
// Pass contexts
// =============================================================================

/// Inputs to the opaque pass's encode callback. Engine constructs
/// this once per frame and passes the address as the pass `ctx`.
pub const OpaqueContext = struct {
    mesh: *const buffers.StaticMesh,
    pso: *const pipelines.OpaquePso,
    uniforms: *const shaders.FrameUniforms,
    /// Baked sun shadows, for maps whose shader reads them.
    sun: ?*sun_map.SunMap,
    /// Where the map's pieces are.
    motions: buffers.Motions,
    /// What a game draws beside the map, and the time by which it moves.
    scenery: ?Scenery,
    now_ns: u64,
    /// Drawn with instead of the usual pipeline, unless null (`look.zig`).
    look: objc.Id,
};

/// A game's own draw calls in the opaque pass. They come right after the map
/// and find its uniforms and its sun still bound.
pub const Scenery = struct {
    ctx: *const anyopaque,
    draw: *const fn (ctx: *const anyopaque, encoder: objc.Id, now_ns: u64) void,
};

/// What a game gets to make an overlay from.
pub const View = struct {
    night: f32,
    aspect: f32,
    now_ns: u64,
    /// Where an overlay can have the finished scene put (`Overlay`), and
    /// the past ones it had kept, smaller and one a layer. A new texture means
    /// that they are gone.
    scene: objc.Id,
    past: objc.Id,
};

/// A game's own paint over the finished scene, which the HUD goes on top of.
pub const Overlay = struct {
    ctx: *const anyopaque,
    encode: rg.EncodeFn,
    /// `View.scene` if it reads the scene from there, or null if each pixel only
    /// needs itself. Null is cheaper, because the image then stays in tile memory.
    scene: objc.Id,
    /// Which layer of `View.past` to keep this scene in, once the overlay is
    /// drawn. Needs `scene`.
    keep: ?u32,
};

/// Inputs to the HUD pass's encode callback. `frame` carries the
/// per-frame instance buffer + viewport size; `pso` is the static
/// HUD pipeline. The opaque output is not in here -- the HUD reads
/// it implicitly via the color attachment's `load = .load` action.
pub const HudContext = struct {
    pso: *const pipelines.HudPso,
    frame: *const hud.HudFrame,
    /// The atlas of `gfx/glyphs.zig`.
    letters: objc.Id,
};

/// Inputs to the peer pass's encode callback (Pass 7.7). Holds the
/// shared static capsule mesh handles (`vertex_buffer`,
/// `index_buffer`, `index_count`), the per-frame instance buffer
/// (one of the triple-buffered slots from `PeerBuffers`), the
/// instance count to draw, and the per-frame uniforms (view-proj +
/// sun direction + ambient). The depth attachment is shared with
/// the opaque pass via `load = .load`; the encode callback never
/// sees the depth texture directly.
pub const PeerContext = struct {
    pso: *const pipelines.SolidPso,
    vertex_buffer: objc.Id,
    index_buffer: objc.Id,
    instance_buffer: objc.Id,
    /// What the first `beast_count` look like. The rest are runners, and so is
    /// the local player's shadow.
    beast: peers.Figure,
    beast_count: u32,
    instance_count: u32,
    /// How many cast a shadow: those drawn, and then the local player.
    caster_count: u32,
    uniforms: *const shaders.PeerUniforms,
    /// Drawn with instead of the usual pipeline, unless null (`look.zig`).
    look: objc.Id,
};

/// Inputs to the viewmodel pass: the rifle and where it is this frame.
pub const ViewmodelContext = struct {
    pso: *const pipelines.SolidPso,
    mesh: *const buffers.StaticMesh,
    uniforms: *const shaders.ViewmodelUniforms,
    /// False while the player is dead.
    visible: bool,
    /// Drawn with instead of the usual pipeline, unless null (`look.zig`).
    look: objc.Id,
};

/// Inputs to the FX pass's encode callback. `pso` is the static FX
/// pipeline; `instance_buffer` is the per-frame `MTLBuffer` (one
/// of the triple-buffered slots from `FxBuffers`); `instance_count`
/// is the actual count to draw; `uniforms` is the view-projection
/// blob. The depth attachment is shared with the opaque pass via
/// `load = .load` on the render-pass descriptor; the encode
/// callback never sees the depth texture directly.
pub const FxContext = struct {
    pso: *const pipelines.FxPso,
    instance_buffer: objc.Id,
    instance_count: u32,
    /// What the buffer starts with, `instance_count` of them, to see which
    /// shapes to draw.
    instances: []const shaders.FxInstance,
    copies_depths: bool,
    uniforms: *const shaders.FxUniforms,
    smoke: *const smoke.Smoke,
    /// Behind the instances in the same buffer.
    puff_count: u32,
    /// Drawn with instead of the usual pipeline, unless null (`look.zig`).
    look: objc.Id,
};

// =============================================================================
// Public API
// =============================================================================

/// Block until the previous frame's command buffer has completed on the
/// GPU, then release it. Returns the nanoseconds spent waiting.
///
/// This is the `limits.MAX_FRAMES_IN_FLIGHT` (1) gate. The frame loop
/// calls it before `acquireDrawable`, so input is latched only once the
/// GPU queue is empty and a slow GPU frame delays the next frame's
/// input instead of queueing behind it. With 3 drawables and no gate a
/// fast CPU could submit a second frame while the first still rendered,
/// and the player would see input one frame staler. Teardown also calls
/// it so no frame is still rendering when the engine goes away.
pub fn waitForInFlightFrame(renderer: *metal.Renderer) u64 {
    assert(renderer.command_queue != null);
    const command_buffer = renderer.in_flight_command_buffer;
    if (command_buffer == null) return 0;

    const before_ns: u64 = clock.nowNanoseconds();
    objc.msg0(void, command_buffer, objc.sel("waitUntilCompleted"));
    const after_ns: u64 = clock.nowNanoseconds();
    assert(after_ns >= before_ns);

    // Paired with the `retain` in `submitFrame` (CLAUDE rule 22).
    objc.msg0(void, command_buffer, objc.sel("release"));
    renderer.in_flight_command_buffer = null;
    return after_ns - before_ns;
}

/// Acquire the next drawable, blocking under display sync (lever 5b
/// split of the former `drawFrame`).
///
/// Returns the drawable `id`, or `null` when `nextDrawable` returned nil
/// (Metal can do this during display reconfig); the caller treats `null`
/// as a dropped frame and skips the encode + sim work, mirroring the old
/// `drawFrame` early-return contract so the photon↔input pairing stays
/// 1:1 (no `present_timer.attach` happens without a drawable).
///
/// `vsync_wait_ns_out` receives the wall-clock time spent blocked inside
/// `nextDrawable` waiting for vsync / a free drawable. With
/// `setDisplaySyncEnabled:YES` this is typically 1/refresh minus our
/// prior CPU work — i.e. it absorbs the slack so cadence stays pinned to
/// the panel. Subtracting it from the wall-clock frame time gives an
/// honest "CPU work this frame" reading for the HUD. Always written
/// (even on the nil path), so the caller can rely on it after the call.
///
/// Why this is its own function under lever 5b: the frame loop acquires
/// the drawable *first* (paying the vsync wait), then late-latches input
/// and runs sim, then calls `encodeAndPresent`. Splitting the block off
/// `drawFrame` is what lets the input drain see the events that arrive
/// *during* the wait, which the old "drain then block" order missed.
pub fn acquireDrawable(renderer: *const metal.Renderer, vsync_wait_ns_out: *u64) objc.Id {
    assert(renderer.layer != null);

    // Initialise the out-param up-front so every return path leaves it
    // well-defined (CLAUDE rule 11: handle the negative space).
    vsync_wait_ns_out.* = 0;

    const before_drawable_ns: u64 = clock.nowNanoseconds();
    const drawable: objc.Id = objc.msg0(objc.Id, renderer.layer, objc.sel("nextDrawable"));
    const after_drawable_ns: u64 = clock.nowNanoseconds();
    assert(after_drawable_ns >= before_drawable_ns);
    vsync_wait_ns_out.* = after_drawable_ns - before_drawable_ns;

    // May be null — the caller's documented dropped-frame path.
    return drawable;
}

/// Encode and present one frame onto an already-acquired `drawable`
/// (lever 5b split of the former `drawFrame`).
///
/// Returns `false` only when the render graph fails to compile (a
/// validation bug, not a runtime event); the caller counts that as a
/// dropped frame. The nil-`nextDrawable` case is handled upstream by
/// `acquireDrawable`, so by the time we get here the drawable is live.
///
/// `latency_input_ns` is the newest (freshest) fresh fire/look input
/// timestamp the frame acted on (ns, mach scale; 0 if none) for the
/// perf tier 2 click-to-photon measurement — the input the frame's
/// render actually reflects, so it's the cause the player perceives
/// (lever 1). It is enqueued and the drawable's present
/// handler is attached together (`present_timer`) so the photon stays
/// paired 1:1 with this input. Under lever 5b this is the input the
/// just-in-time late-latch captured moments earlier, so the pairing now
/// charges latency to genuinely fresher hardware input.
///
/// `present_at_time_s` is this frame's scanout deadline (lever 5a), in
/// the `CACurrentMediaTime()` timebase, read from the
/// CADisplayLink's `targetTimestamp` and threaded down from the frame
/// loop. We present with `presentDrawable:atTime:` so the compositor
/// schedules scanout against the deadline instead of "next vsync after
/// commit." A value of 0 means "present as soon as possible" — Metal's
/// documented behaviour for `atTime:0.0` — which is exactly the
/// pre-lever-5a `presentDrawable:` semantics, so a path with no deadline
/// (a null display-link sender) degrades cleanly.
///
/// `noinline` per CLAUDE rule 14 -- the function pulls in selectors
/// + autoreleased intermediates; inlining would bloat
/// `engine.runOneFrame`.
pub noinline fn encodeAndPresent(
    renderer: *metal.Renderer,
    graph: *rg.Graph,
    opaque_ctx: *const OpaqueContext,
    peer_ctx: *const PeerContext,
    viewmodel_ctx: *const ViewmodelContext,
    fx_ctx: *const FxContext,
    overlay: ?Overlay,
    hud_ctx: *const HudContext,
    drawable: objc.Id,
    latency_input_ns: u64,
    present_at_time_s: f64,
) bool {
    assert(renderer.device != null);
    assert(renderer.command_queue != null);
    assert(renderer.depth_texture != null);
    // `acquireDrawable` already handled the nil-drawable dropped path.
    assert(drawable != null);
    // 0 = "present ASAP" sentinel; negative would be a display-link bug.
    assert(present_at_time_s >= 0);

    const drawable_texture: objc.Id = objc.msg0(objc.Id, drawable, objc.sel("texture"));
    assert(drawable_texture != null);

    // Reset the graph -- a fresh drawable means fresh textures each frame.
    rg.reset(graph);

    // 3z. Begin per-pass GPU timing for this frame (perf tier 1b):
    // advance to the next sample-buffer region. No-op when unsupported.
    gpu_counters.beginFrame();

    // 3a-3d. Assemble the pass list. Each `add*Pass` leaf owns its
    // explicit pass state per CLAUDE rule 19; this parent stays the
    // skip-logic skeleton (CLAUDE rule 5). The optional peer/fx passes
    // are skipped when empty, saving a Metal command-encoder allocation.
    const targets = frameTargets(renderer, drawable_texture);
    const scene = if (overlay) |over| over.scene else null;
    const world = frameTargets(renderer, scene orelse drawable_texture);
    if (overlay) |over| {
        if (over.keep != null) assert(scene != null);
    }
    addOpaquePass(graph, opaque_ctx, &world);
    if (peer_ctx.instance_count > 0) addPeerPass(graph, peer_ctx, &world);
    if (viewmodel_ctx.visible) addViewmodelPass(graph, viewmodel_ctx, &world);
    if (fx_ctx.instance_count > 0) addFxPass(graph, fx_ctx, &world);
    if (overlay) |over| {
        // With a scene the encoder ends here, and memoryless depth cannot be kept.
        if (scene != null) graph.passes[graph.pass_count - 1].depth.?.store = metal_api.MTLStoreAction.dont_care;
        addOverlayPass(graph, &targets, .{
            .name = "overlay",
            // It then begins the run that the HUD ends, which is timed as the HUD.
            .timing_id = if (scene != null) pass_stats.PASS_HUD else null,
            .load = if (scene != null) .clear else .load,
            .encode = over.encode,
            .ctx = over.ctx,
        });
    }
    assert(hud_ctx.pso.pipeline_state != null);
    addOverlayPass(graph, &targets, .{ .name = "hud", .timing_id = pass_stats.PASS_HUD, .load = .load, .encode = encodeHud, .ctx = @ptrCast(hud_ctx) });

    // 4. Validate before allocating the command buffer.
    if (!rg.compile(graph)) {
        std.debug.print("[gfx.frame] render graph failed to compile\n", .{});
        return false;
    }

    // 5-7. Build the command buffer, execute every pass, attach the
    // GPU/per-pass/present timers, then present-at-time + commit. The
    // linear submission tail lives in `submitFrame` so this parent
    // stays the skip-logic skeleton (CLAUDE rule 5).
    assert(renderer.in_flight_command_buffer == null);
    renderer.in_flight_command_buffer = submitFrame(
        renderer,
        graph,
        opaque_ctx,
        peer_ctx,
        fx_ctx,
        if (overlay) |over| over.keep else null,
        drawable,
        latency_input_ns,
        present_at_time_s,
    );

    return true;
}

fn frameTargets(renderer: *const metal.Renderer, drawable_texture: objc.Id) FrameTargets {
    assert(drawable_texture != null);
    assert(renderer.drawable_pixels.width > 0);
    // Per-frame viewport, shared by every pass in v1.
    const viewport = metal_api.MTLViewport{
        .x = 0,
        .y = 0,
        .width = renderer.drawable_pixels.width,
        .height = renderer.drawable_pixels.height,
        .znear = 0.0,
        .zfar = 1.0,
    };

    return .{
        .drawable_texture = drawable_texture,
        .color_texture = renderer.color_texture,
        .depth_texture = renderer.depth_texture,
        .surface_texture = renderer.surface_texture,
        .clear_color = renderer.clear_color,
        .viewport = viewport,
    };
}

// =============================================================================
// Pass assembly
// =============================================================================

/// The per-frame render targets + shared viewport every pass binds.
/// Bundled into one struct (CLAUDE rule 9) because the textures
/// are all `objc.Id` and trivially transposable
/// at a call site, and one struct keeps each `add*Pass` leaf's
/// signature short.
const FrameTargets = struct {
    /// Shown to the player, or read by an overlay that is. Each pixel is the
    /// average of its samples in `color_texture`.
    drawable_texture: objc.Id,
    color_texture: objc.Id,
    depth_texture: objc.Id,
    surface_texture: objc.Id,
    clear_color: metal_api.MTLClearColor,
    viewport: metal_api.MTLViewport,
};

/// Append the opaque pass: clear colour + depth, draw the box-map
/// mesh. Depth `store=.store` so the peer/FX passes that may run next
/// can read it for occlusion (a tracer behind a wall must be hidden).
/// Every load/store/clear/cull/winding is spelled out (CLAUDE rule 19).
fn addOpaquePass(graph: *rg.Graph, ctx: *const OpaqueContext, targets: *const FrameTargets) void {
    assert(targets.color_texture != null);
    assert(targets.depth_texture != null);
    rg.addPass(graph, .{
        .name = "opaque",
        .color = .{
            .texture = targets.color_texture,
            .resolve = targets.drawable_texture,
            .load = metal_api.MTLLoadAction.clear,
            .store = metal_api.MTLStoreAction.multisample_resolve,
            .clear = targets.clear_color,
        },
        .depth = .{
            .texture = targets.depth_texture,
            .load = metal_api.MTLLoadAction.clear,
            // store: the peer/FX passes read depth after we run.
            .store = metal_api.MTLStoreAction.store,
            // Far plane in [0, 1] Z-clip.
            .clear_value = 1.0,
            .surface = targets.surface_texture,
        },
        .viewport = targets.viewport,
        .cull_mode = metal_api.MTLCullMode.back,
        .front_facing = metal_api.MTLWinding.counter_clockwise,
        .timing_id = pass_stats.PASS_OPAQUE,
        .encode = encodeOpaque,
        .ctx = @ptrCast(ctx),
    });
}

/// Append the peer pass (Pass 7.7): load colour + depth, draw one
/// capsule per remote player / bot. Writes colour *and* depth so the
/// FX pass that follows can occlude tracers correctly. Same CCW
/// back-face cull as opaque (the capsule mesh is closed; CCW from
/// outside). Called only when at least one peer is visible.
fn addPeerPass(graph: *rg.Graph, ctx: *const PeerContext, targets: *const FrameTargets) void {
    assert(targets.color_texture != null);
    assert(targets.depth_texture != null);
    assert(ctx.instance_count > 0);
    rg.addPass(graph, .{
        .name = "peers",
        .color = .{
            .texture = targets.color_texture,
            .resolve = targets.drawable_texture,
            .load = metal_api.MTLLoadAction.load,
            .store = metal_api.MTLStoreAction.multisample_resolve,
            .clear = targets.clear_color,
        },
        .depth = .{
            .texture = targets.depth_texture,
            .load = metal_api.MTLLoadAction.load,
            // store: the FX pass that follows reads depth.
            .store = metal_api.MTLStoreAction.store,
            .clear_value = 1.0,
            .surface = targets.surface_texture,
        },
        .viewport = targets.viewport,
        .cull_mode = metal_api.MTLCullMode.back,
        .front_facing = metal_api.MTLWinding.counter_clockwise,
        .timing_id = pass_stats.PASS_PEERS,
        .encode = encodePeers,
        .ctx = @ptrCast(ctx),
    });
}

/// Append the viewmodel pass. Same attachments and culling as the peers,
/// so the encoder carries straight on.
fn addViewmodelPass(graph: *rg.Graph, ctx: *const ViewmodelContext, targets: *const FrameTargets) void {
    assert(targets.color_texture != null);
    assert(ctx.visible);
    rg.addPass(graph, .{
        .name = "viewmodel",
        .color = .{
            .texture = targets.color_texture,
            .resolve = targets.drawable_texture,
            .load = metal_api.MTLLoadAction.load,
            .store = metal_api.MTLStoreAction.multisample_resolve,
            .clear = targets.clear_color,
        },
        .depth = .{
            .texture = targets.depth_texture,
            .load = metal_api.MTLLoadAction.load,
            // store: the FX pass that follows reads depth.
            .store = metal_api.MTLStoreAction.store,
            .clear_value = 1.0,
            .surface = targets.surface_texture,
        },
        .viewport = targets.viewport,
        .cull_mode = metal_api.MTLCullMode.back,
        .front_facing = metal_api.MTLWinding.counter_clockwise,
        .timing_id = pass_stats.PASS_VIEWMODEL,
        .encode = encodeViewmodel,
        .ctx = @ptrCast(ctx),
    });
}

/// Append the FX pass: load colour + depth (don't clear either), draw
/// decals, tracers, and hit sparks. No cull: a tracer billboard whose
/// winding lands away from the camera should still render. Depth
/// `store=.dont_care` since the HUD pass that follows uses no depth.
/// Called only when there's something to draw.
fn addFxPass(graph: *rg.Graph, ctx: *const FxContext, targets: *const FrameTargets) void {
    assert(targets.color_texture != null);
    assert(targets.depth_texture != null);
    assert(ctx.instance_count > 0);
    rg.addPass(graph, .{
        .name = "fx",
        .color = .{
            .texture = targets.color_texture,
            .resolve = targets.drawable_texture,
            .load = metal_api.MTLLoadAction.load,
            .store = metal_api.MTLStoreAction.multisample_resolve,
            // Unused when load=.load, spelled out per CLAUDE rule 19.
            .clear = targets.clear_color,
        },
        .depth = .{
            .texture = targets.depth_texture,
            .load = metal_api.MTLLoadAction.load,
            // dont_care: the HUD pass that follows ignores depth.
            .store = metal_api.MTLStoreAction.dont_care,
            .clear_value = 1.0,
            .surface = targets.surface_texture,
        },
        .viewport = targets.viewport,
        .cull_mode = metal_api.MTLCullMode.none,
        .front_facing = metal_api.MTLWinding.counter_clockwise,
        .timing_id = pass_stats.PASS_FX,
        .encode = encodeFx,
        .ctx = @ptrCast(ctx),
    });
}

/// Append a game's overlay or the HUD pass. `load` keeps the prior pass's colour
/// to draw over. Only an overlay that has the scene as a texture, and covers
/// every pixel, may `clear`. Their
/// screen-aligned shapes need no depth test and no cull (the
/// pixel-space winding flips to CW after the y-flip into NDC, so
/// disabling cull means we don't have to reason about it).
fn addOverlayPass(graph: *rg.Graph, targets: *const FrameTargets, overlay: struct { name: [:0]const u8, timing_id: ?u32, load: metal_api.MTLLoadAction, encode: rg.EncodeFn, ctx: *const anyopaque }) void {
    assert(targets.color_texture != null);
    assert(targets.depth_texture != null);
    rg.addPass(graph, .{
        .name = overlay.name,
        .color = .{
            .texture = targets.color_texture,
            .resolve = targets.drawable_texture,
            .load = overlay.load,
            .store = metal_api.MTLStoreAction.multisample_resolve,
            // Unused when load=.load, spelled out per CLAUDE rule 19.
            .clear = targets.clear_color,
        },
        // Never tested or written. Declaring it lets the HUD stay in the
        // encoder the scene used, and dropping it at the end is what
        // allows the depth texture to be memoryless.
        .depth = .{
            .texture = targets.depth_texture,
            .load = overlay.load,
            .store = metal_api.MTLStoreAction.dont_care,
            .clear_value = 1.0,
            .surface = targets.surface_texture,
        },
        .viewport = targets.viewport,
        .cull_mode = metal_api.MTLCullMode.none,
        .front_facing = metal_api.MTLWinding.counter_clockwise,
        .timing_id = overlay.timing_id,
        .encode = overlay.encode,
        .ctx = overlay.ctx,
    });
}

/// Build the command buffer, execute every pass, attach the GPU /
/// per-pass / present timers, then present-at-time + commit. Split
/// out of `encodeAndPresent` (CLAUDE rule 5) so the parent stays the
/// skip-logic skeleton; this is the linear submission tail.
///
/// Order matters: every timer attaches **before** `commit`/present so
/// its completion handler is registered before the buffer can finish,
/// and the present is scheduled before `commit` (Metal validation
/// rejects a present after commit). `present_timer.attach` enqueues
/// this frame's input timestamp paired 1:1 with the drawable's
/// presented photon. `present_at_time_s` is the scanout deadline
/// (`presentDrawable:atTime:`); 0 is Metal's "present ASAP" sentinel.
///
/// Returns the committed command buffer, retained: the autorelease pool
/// drains at the end of the frame, and `waitForInFlightFrame` needs it
/// next frame.
fn submitFrame(
    renderer: *const metal.Renderer,
    graph: *rg.Graph,
    opaque_ctx: *const OpaqueContext,
    peer_ctx: *const PeerContext,
    fx_ctx: *const FxContext,
    keep: ?u32,
    drawable: objc.Id,
    latency_input_ns: u64,
    present_at_time_s: f64,
) objc.Id {
    assert(renderer.command_queue != null);
    assert(drawable != null);
    assert(present_at_time_s >= 0);

    const command_buffer: objc.Id = objc.msg0(
        objc.Id,
        renderer.command_queue,
        objc.sel("commandBuffer"),
    );
    assert(command_buffer != null);

    if (opaque_ctx.sun) |sun| {
        sun_map.refresh(sun, command_buffer, opaque_ctx.mesh, &opaque_ctx.motions);
        castShadows(sun, command_buffer, peer_ctx);
    }
    if (fx_ctx.puff_count > 0) smoke.draw(fx_ctx.smoke, command_buffer, &.{
        .buffer = fx_ctx.instance_buffer,
        .offset_bytes = fx_ctx.instance_count * @sizeOf(shaders.FxInstance),
        .count = fx_ctx.puff_count,
        .uniforms = fx_ctx.uniforms,
        .look = fx_ctx.look,
    });
    rg.execute(graph, command_buffer);
    if (keep) |picture| metal.takePicture(renderer, command_buffer, picture);

    // Whole-frame GPU timer, per-pass GPU counter resolver, and the
    // click-to-photon present handler. Each no-ops when unbound
    // (headless paths). Attached on the present path only, so a dropped
    // `nextDrawable` neither attaches a handler nor enqueues an input,
    // keeping the photon↔input pairing 1:1.
    gpu_timer.attach(command_buffer);
    gpu_counters.attach(command_buffer);
    present_timer.attach(drawable, latency_input_ns);

    if (present_at_time_s > 0) {
        objc.msg(void, command_buffer, objc.sel("presentDrawable:atTime:"), .{ drawable, present_at_time_s });
    } else {
        // At once. Any time at all, even one long past, holds the frame rate
        // to 120 with display sync off.
        objc.msg(void, command_buffer, objc.sel("presentDrawable:"), .{drawable});
    }
    objc.msg0(void, command_buffer, objc.sel("commit"));

    // Released by `waitForInFlightFrame` (CLAUDE rule 22).
    const retained: objc.Id = objc.msg0(objc.Id, command_buffer, objc.sel("retain"));
    assert(retained == command_buffer);
    return retained;
}

// =============================================================================
// Pass encoding -- shared vertex stage
// =============================================================================

/// The PSO + vertex-stage bindings the opaque and peer passes share:
/// the pipeline state, depth-stencil state, two vertex buffers (slot
/// 0 + slot 1), and the per-frame uniforms inlined at slot 2 on both
/// the vertex and fragment stages. Bundled into an options struct
/// (CLAUDE rule 9) because four of the handles are `objc.Id` and a
/// transposed pair would bind the wrong buffer silently.
const MeshStageBinding = struct {
    pso_state: objc.Id,
    depth_stencil: objc.Id,
    /// Bound at vertex slot 0 -- the mesh vertex buffer for both passes.
    buffer_slot0: objc.Id,
    /// Bound at vertex slot 1 -- the AO buffer (opaque) or the
    /// per-frame instance buffer (peers).
    buffer_slot1: objc.Id,
    /// Per-frame uniforms, bound at slot 2 on both stages.
    uniforms: ?*const anyopaque,
    uniforms_len: c_ulong,
};

/// Bind the PSO + the shared vertex stage common to the opaque and
/// peer passes, leaving each callback as just its asserts + draw call
/// (CLAUDE rule 5). The render graph has already set viewport / cull /
/// winding before the callback runs.
fn bindMeshStage(encoder: objc.Id, binding: MeshStageBinding) void {
    assert(encoder != null);
    assert(binding.pso_state != null);
    assert(binding.depth_stencil != null);
    assert(binding.buffer_slot0 != null);
    assert(binding.buffer_slot1 != null);
    assert(binding.uniforms != null);

    objc.msg(void, encoder, objc.sel("setRenderPipelineState:"), .{binding.pso_state});
    objc.msg(void, encoder, objc.sel("setDepthStencilState:"), .{binding.depth_stencil});

    const set_vertex_buffer = objc.sel("setVertexBuffer:offset:atIndex:");
    objc.msg(void, encoder, set_vertex_buffer, .{
        binding.buffer_slot0,
        @as(c_ulong, 0),
        @as(c_ulong, 0),
    });
    objc.msg(void, encoder, set_vertex_buffer, .{
        binding.buffer_slot1,
        @as(c_ulong, 0),
        @as(c_ulong, 1),
    });

    // Uniforms at slot 2 on both stages (inlined via setVertexBytes /
    // setFragmentBytes -- well under the 4 KiB ceiling for both ABIs).
    const set_vertex_bytes = objc.sel("setVertexBytes:length:atIndex:");
    objc.msg(void, encoder, set_vertex_bytes, .{
        binding.uniforms,
        binding.uniforms_len,
        @as(c_ulong, 2),
    });
    const set_fragment_bytes = objc.sel("setFragmentBytes:length:atIndex:");
    objc.msg(void, encoder, set_fragment_bytes, .{
        binding.uniforms,
        binding.uniforms_len,
        @as(c_ulong, 2),
    });
}

// =============================================================================
// Pass encoding -- opaque
// =============================================================================

/// `EncodeFn` for the opaque pass. Casts `ctx` back to
/// `*const OpaqueContext` and binds the static mesh + PSO + per-frame
/// uniforms. The render graph has already set viewport / cull / winding.
fn encodeOpaque(encoder: objc.Id, ctx: ?*const anyopaque) void {
    assert(encoder != null);
    assert(ctx != null);
    const op: *const OpaqueContext = @ptrCast(@alignCast(ctx.?));

    assert(op.mesh.vertex_buffer != null);
    assert(op.mesh.ao_buffer != null);
    assert(op.mesh.index_buffer != null);
    assert(op.mesh.index_count > 0);
    assert(op.pso.pipeline_state != null);
    assert(op.pso.depth_stencil != null);

    // Bind the PSO + shared vertex stage: the mesh vertex buffer at
    // slot 0, the AO buffer or the light at slot 1, and `FrameUniforms` at slot 2
    // on both stages (see `bindMeshStage`).
    bindMeshStage(encoder, .{
        .pso_state = op.look orelse op.pso.pipeline_state,
        .depth_stencil = op.pso.depth_stencil,
        .buffer_slot0 = op.mesh.vertex_buffer,
        .buffer_slot1 = op.mesh.lights[op.mesh.light_source] orelse op.mesh.ao_buffer,
        .uniforms = @ptrCast(op.uniforms),
        .uniforms_len = @sizeOf(shaders.FrameUniforms),
    });
    if (op.sun) |sun| sun_map.bind(sun, encoder);
    if (op.mesh.lights[0] == null) {
        drawStaticMesh(encoder, op.mesh);
        if (op.scenery) |scenery| scenery.draw(scenery.ctx, encoder, op.now_ns);
        return;
    }
    assert(op.scenery == null);
    objc.msg(void, encoder, objc.sel("setVertexBuffer:offset:atIndex:"), .{ op.mesh.lights[op.mesh.light_target], @as(c_ulong, 0), @as(c_ulong, 4) });
    buffers.drawPieces(op.mesh, encoder, &op.motions);
}

/// One non-instanced indexed draw of a whole mesh.
fn drawStaticMesh(encoder: objc.Id, mesh: *const buffers.StaticMesh) void {
    assert(mesh.index_buffer != null);
    assert(mesh.index_count > 0);
    const draw_indexed = objc.sel(
        "drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:",
    );
    objc.msg(void, encoder, draw_indexed, .{
        @as(c_ulong, @backingInt(metal_api.MTLPrimitiveType.triangle)),
        @as(c_ulong, mesh.index_count),
        @as(c_ulong, @backingInt(metal_api.MTLIndexType.uint32)),
        mesh.index_buffer,
        @as(c_ulong, 0),
    });
}

// =============================================================================
// Pass encoding -- viewmodel
// =============================================================================

/// `EncodeFn` for the viewmodel pass: one draw of the rifle.
fn encodeViewmodel(encoder: objc.Id, ctx: ?*const anyopaque) void {
    assert(encoder != null);
    assert(ctx != null);
    const vc: *const ViewmodelContext = @ptrCast(@alignCast(ctx.?));
    bindMeshStage(encoder, .{
        .pso_state = vc.look orelse vc.pso.pipeline_state,
        .depth_stencil = vc.pso.depth_stencil,
        .buffer_slot0 = vc.mesh.vertex_buffer,
        .buffer_slot1 = vc.mesh.ao_buffer,
        .uniforms = @ptrCast(vc.uniforms),
        .uniforms_len = @sizeOf(shaders.ViewmodelUniforms),
    });
    drawStaticMesh(encoder, vc.mesh);
}

// =============================================================================
// Pass encoding -- peers (Pass 7.7)
// =============================================================================

/// `EncodeFn` for the peer pass. Casts `ctx` back to
/// `*const PeerContext`, binds the peer PSO + depth-stencil state,
/// the shared static capsule mesh (vertex buffer at slot 0,
/// index buffer passed to the draw call), the per-frame
/// instance buffer at slot 1, and the per-frame uniforms via
/// `setVertexBytes:` (80 B, well under the 4 KiB ceiling).
/// Issues one
/// `drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:instanceCount:`
/// call to emit `index_count` triangles per instance,
/// `instance_count` instances total.
fn encodePeers(encoder: objc.Id, ctx: ?*const anyopaque) void {
    assert(encoder != null);
    assert(ctx != null);
    const pc: *const PeerContext = @ptrCast(@alignCast(ctx.?));

    assert(pc.pso.pipeline_state != null);
    assert(pc.pso.depth_stencil != null);
    assert(pc.vertex_buffer != null);
    assert(pc.index_buffer != null);
    assert(pc.instance_buffer != null);
    assert(pc.instance_count > 0);

    // Bind the PSO + shared vertex stage: the capsule vertex buffer at
    // slot 0, the per-frame instance buffer at slot 1, and
    // `PeerUniforms` at slot 2 on both stages (the fragment stage uses
    // it for sun_dir + ambient). Same `less + write on` PSO state as
    // the opaque pass -- the peer mesh is opaque solid geometry, so
    // overlapping peers resolve via depth and the FX pass that follows
    // can read peer depth via load=.load. See `bindMeshStage`.
    bindMeshStage(encoder, .{
        .pso_state = pc.look orelse pc.pso.pipeline_state,
        .depth_stencil = pc.pso.depth_stencil,
        .buffer_slot0 = pc.vertex_buffer,
        .buffer_slot1 = pc.instance_buffer,
        .uniforms = @ptrCast(pc.uniforms),
        .uniforms_len = @sizeOf(shaders.PeerUniforms),
    });

    drawFigures(encoder, pc, pc.instance_count);
}

/// Draw everyone as the sun sees them, for the level and the figures to look
/// up. Runs with nobody there too, or the last shadows would stay.
fn castShadows(sun: *const sun_map.SunMap, command_buffer: objc.Id, pc: *const PeerContext) void {
    assert(command_buffer != null);
    assert(pc.caster_count >= pc.instance_count);
    const encoder = sun_map.beginFigures(sun, command_buffer);
    if (encoder == null) return;
    defer objc.msg0(void, encoder, objc.sel("endEncoding"));

    if (pc.caster_count == 0) return;
    const set_vertex_buffer = objc.sel("setVertexBuffer:offset:atIndex:");
    objc.msg(void, encoder, set_vertex_buffer, .{ pc.vertex_buffer, @as(c_ulong, 0), @as(c_ulong, 0) });
    objc.msg(void, encoder, set_vertex_buffer, .{ pc.instance_buffer, @as(c_ulong, 0), @as(c_ulong, 1) });
    drawFigures(encoder, pc, pc.caster_count);
}

/// Draw the first `count` instances, each as what it is.
fn drawFigures(encoder: objc.Id, pc: *const PeerContext, count: u32) void {
    assert(count > 0);
    assert(pc.beast_count <= pc.instance_count);
    if (pc.beast_count > 0) drawFigure(encoder, pc, pc.beast, .{ .first = 0, .count = pc.beast_count });
    const runners = count - pc.beast_count;
    if (runners > 0) drawFigure(encoder, pc, peers.RUNNER, .{ .first = pc.beast_count, .count = runners });
}

/// One instanced indexed draw of some of the instances.
fn drawFigure(encoder: objc.Id, pc: *const PeerContext, figure: peers.Figure, instances: struct { first: u32, count: u32 }) void {
    assert(instances.count > 0);
    assert(figure.index_count > 0);
    assert(instances.first + instances.count <= pc.caster_count);
    assert(pc.instance_buffer != null);
    const draw_indexed = objc.sel(
        "drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:instanceCount:baseVertex:baseInstance:",
    );
    objc.msg(void, encoder, draw_indexed, .{
        @as(c_ulong, @backingInt(metal_api.MTLPrimitiveType.triangle)),
        @as(c_ulong, figure.index_count),
        @as(c_ulong, @backingInt(metal_api.MTLIndexType.uint32)),
        pc.index_buffer,
        @as(c_ulong, figure.first_index * @sizeOf(u32)),
        @as(c_ulong, instances.count),
        @as(c_long, 0),
        @as(c_ulong, instances.first),
    });
}

// =============================================================================
// Pass encoding -- FX
// =============================================================================

/// `EncodeFn` for the FX pass. Casts `ctx` back to `*const FxContext`,
/// binds the FX PSO + depth-stencil state, the per-frame instance
/// buffer (one of the triple-buffered slots from `FxBuffers`), and
/// the view-projection uniforms via `setVertexBytes:` (only 80 B,
/// well under the 4 KiB ceiling). Issues one
/// `drawPrimitives:vertexStart:vertexCount:instanceCount:` call to
/// emit `instance_count` quads with 6 vertices per instance.
fn encodeFx(encoder: objc.Id, ctx: ?*const anyopaque) void {
    assert(encoder != null);
    assert(ctx != null);
    const fx: *const FxContext = @ptrCast(@alignCast(ctx.?));

    assert(fx.pso.depth_stencil != null);
    assert(fx.instance_buffer != null);
    assert(fx.instance_count > 0);
    assert(fx.instances.len == fx.instance_count);

    if (fx.copies_depths) copyDepths(encoder, fx.pso);

    // The depth-stencil is `less + write off` so the FX pass tests against
    // the opaque pass's depth without modifying it.
    objc.msg(void, encoder, objc.sel("setDepthStencilState:"), .{fx.pso.depth_stencil});

    // Vertex stage:
    //   slot 0: instance buffer (FxInstance[]) -- MTLBuffer (large,
    //           past the 4 KiB setVertexBytes ceiling).
    //   slot 1: uniforms (FxUniforms)         -- inlined via
    //           setVertexBytes (80 B, well under 4 KiB).
    const set_vertex_buffer = objc.sel("setVertexBuffer:offset:atIndex:");
    objc.msg(void, encoder, set_vertex_buffer, .{
        fx.instance_buffer,
        @as(c_ulong, 0),
        @as(c_ulong, 0),
    });

    const set_vertex_bytes = objc.sel("setVertexBytes:length:atIndex:");
    objc.msg(void, encoder, set_vertex_bytes, .{
        @as(?*const anyopaque, @ptrCast(fx.uniforms)),
        @as(c_ulong, @sizeOf(shaders.FxUniforms)),
        @as(c_ulong, 1),
    });

    // The fragment stage needs the tile's depths, bound above, and the smoke.
    objc.msg(void, encoder, objc.sel("setFragmentTexture:atIndex:"), .{ fx.smoke.color, @as(c_ulong, 0) });
    objc.msg(void, encoder, objc.sel("setFragmentTexture:atIndex:"), .{ fx.smoke.depths, @as(c_ulong, 1) });

    drawShapes(encoder, fx);
}

/// Put one depth per pixel where the effects can read it (`fx_msl`).
fn copyDepths(encoder: objc.Id, pso: *const pipelines.FxPso) void {
    assert(encoder != null);
    assert(pso.depths_state != null);
    const tile: metal_api.MTLSize = .{ .width = limits.TILE_WIDTH, .height = limits.TILE_HEIGHT, .depth = 1 };
    objc.msg(void, encoder, objc.sel("setRenderPipelineState:"), .{pso.depths_state});
    objc.msg(void, encoder, objc.sel("setThreadgroupMemoryLength:offset:atIndex:"), .{ @as(c_ulong, limits.TILE_DEPTH_BYTES), @as(c_ulong, 0), @as(c_ulong, 0) });
    objc.msg(void, encoder, objc.sel("dispatchThreadsPerTile:"), .{tile});
}

/// Draw the instances in order, because they cover each other, with one draw
/// for each run of the same shape. The vertex shader makes a quad of each.
fn drawShapes(encoder: objc.Id, fx: *const FxContext) void {
    assert(encoder != null);
    assert(fx.instances.len > 0);
    const draw_primitives = objc.sel("drawPrimitives:vertexStart:vertexCount:instanceCount:baseInstance:");
    var first: usize = 0;
    // Bounded: every run holds at least one instance.
    while (first < fx.instances.len) {
        const shape = shapeOf(&fx.instances[first]);
        var end = first + 1;
        while (end < fx.instances.len and shapeOf(&fx.instances[end]) == shape) end += 1;
        const state = fx.pso.shape_states.get(shape);
        assert(state != null);
        objc.msg(void, encoder, objc.sel("setRenderPipelineState:"), .{state});
        objc.msg(void, encoder, draw_primitives, .{
            @as(c_ulong, @backingInt(metal_api.MTLPrimitiveType.triangle)),
            @as(c_ulong, 0),
            @as(c_ulong, 6),
            @as(c_ulong, end - first),
            @as(c_ulong, first),
        });
        first = end;
    }
}

fn shapeOf(instance: *const shaders.FxInstance) shaders.FxShape {
    const number = instance.center.w();
    assert(number >= 0);
    assert(number < std.enums.values(shaders.FxShape).len);
    return @fromBackingInt(@as(u8, @intFromFloat(number)));
}

// =============================================================================
// Pass encoding -- HUD
// =============================================================================

/// `EncodeFn` for the HUD pass. Casts `ctx` back to
/// `*const HudContext`, binds the HUD PSO, uploads the instance
/// buffer + uniforms via `setVertexBytes:`, and issues one
/// `drawPrimitives:vertexStart:vertexCount:instanceCount:` call to
/// emit `instance_count` rectangles with 6 vertices per instance.
///
/// Returns early without drawing when the HUD has no instances --
/// the producer can produce an empty list (e.g. before any frames
/// have been recorded), and we don't want to issue a draw with
/// `instance_count = 0` (Metal validation rejects it).
fn encodeHud(encoder: objc.Id, ctx: ?*const anyopaque) void {
    assert(encoder != null);
    assert(ctx != null);
    const hd: *const HudContext = @ptrCast(@alignCast(ctx.?));

    const instances = hud.instanceBytes(hd.frame);
    if (instances.len == 0) return;

    assert(hd.pso.pipeline_state != null);

    // The depth state must be replaced: the encoder still holds the one
    // the scene tested with.
    assert(hd.pso.depth_stencil != null);
    objc.msg(void, encoder, objc.sel("setRenderPipelineState:"), .{hd.pso.pipeline_state});
    objc.msg(void, encoder, objc.sel("setDepthStencilState:"), .{hd.pso.depth_stencil});
    assert(hd.letters != null);
    objc.msg(void, encoder, objc.sel("setFragmentTexture:atIndex:"), .{ hd.letters, @as(c_ulong, 0) });

    // Vertex stage: slot 0 holds the instances and slot 1 the uniforms, both
    // inlined with `setVertexBytes:`.
    const set_vertex_bytes = objc.sel("setVertexBytes:length:atIndex:");
    const uniforms = hud.uniforms(hd.frame);
    objc.msg(void, encoder, set_vertex_bytes, .{
        @as(?*const anyopaque, @ptrCast(&uniforms)),
        @as(c_ulong, @sizeOf(shaders.HudUniforms)),
        @as(c_ulong, 1),
    });

    // Going over 4 KiB silently drops the draw, and only under Metal's
    // validation layer, so the list goes up in chunks that fit. The chunks
    // keep their order, and with it what is on top of what.
    const chunk_max: usize = @divFloor(4096, @sizeOf(shaders.HudInstance));
    const draw_primitives = objc.sel(
        "drawPrimitives:vertexStart:vertexCount:instanceCount:",
    );
    var start: usize = 0;
    while (start < instances.len) : (start += chunk_max) {
        const chunk = instances[start..@min(start + chunk_max, instances.len)];
        assert(chunk.len > 0);
        assert(chunk.len * @sizeOf(shaders.HudInstance) <= 4096);
        objc.msg(void, encoder, set_vertex_bytes, .{
            @as(?*const anyopaque, @ptrCast(chunk.ptr)),
            @as(c_ulong, chunk.len * @sizeOf(shaders.HudInstance)),
            @as(c_ulong, 0),
        });
        // Six vertices make the two triangles of each rectangle.
        objc.msg(void, encoder, draw_primitives, .{
            @as(c_ulong, @backingInt(metal_api.MTLPrimitiveType.triangle)),
            @as(c_ulong, 0),
            @as(c_ulong, 6),
            @as(c_ulong, chunk.len),
        });
    }
}
