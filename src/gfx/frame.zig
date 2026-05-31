//! Per-frame render encoding -- Phase 6.2 + Phase 7 Pass 7.4.
//!
//! The frame is split across two entry points (PERF_FINDINGS lever 5b,
//! §11): `acquireDrawable` blocks on `nextDrawable` for the vsync wait,
//! and `encodeAndPresent` builds a `rg.Graph` describing the frame's
//! render passes, executes the graph against a single command buffer,
//! then presents and commits. The frame loop calls them with input +
//! sim work in between, so the just-in-time late-latch can sample the
//! freshest input after the wait. `encodeAndPresent` runs four passes:
//!
//!   1. **opaque** -- clears color + depth, draws the box-map mesh
//!      with the `OpaquePso`. CCW back-face culling, depth on +
//!      write on. Stores depth so the peer + FX passes can read it.
//!   2. **peers**  -- loads color + depth, draws one capsule per
//!      remote player / bot with the `PeerPso`. CCW back-face
//!      culling (the capsule mesh is closed). Writes color *and*
//!      depth so the FX pass that follows can occlude tracers
//!      behind peer capsules. Skipped entirely when no peers are
//!      visible (`PeerFrame.instance_count == 0`). (Pass 7.7)
//!   3. **fx**     -- loads color + depth (no clear), draws decals,
//!      tracers, and the muzzle flash with the `FxPso`. Source-
//!      over premultiplied alpha, depth read-only (test on, write
//!      off), no cull (so wall decals work from either side).
//!      Skipped entirely when `FxFrame.instance_count == 0`.
//!   4. **hud**    -- loads the FX output (no clear), draws the
//!      frame-time histogram + crosshair with the `HudPso`. Source-
//!      over premultiplied alpha, no depth, no cull.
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
const metal = @import("../platform/metal.zig");
const metal_api = @import("../platform/metal_api.zig");
const objc = @import("../platform/objc.zig");
const pass_stats = @import("../telemetry/pass_stats.zig");
const present_timer = @import("present_timer.zig");
const pipelines = @import("pipelines.zig");
const rg = @import("rg.zig");
const shaders = @import("shaders.zig");

// =============================================================================
// Pass contexts
// =============================================================================

/// Inputs to the opaque pass's encode callback. Engine constructs
/// this once per frame and passes the address as the pass `ctx`.
pub const OpaqueContext = struct {
    mesh: *const buffers.StaticMesh,
    pso: *const pipelines.OpaquePso,
    uniforms: *const shaders.FrameUniforms,
};

/// Inputs to the HUD pass's encode callback. `frame` carries the
/// per-frame instance buffer + viewport size; `pso` is the static
/// HUD pipeline. The opaque output is not in here -- the HUD reads
/// it implicitly via the color attachment's `load = .load` action.
pub const HudContext = struct {
    pso: *const pipelines.HudPso,
    frame: *const hud.HudFrame,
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
    pso: *const pipelines.PeerPso,
    vertex_buffer: objc.Id,
    index_buffer: objc.Id,
    instance_buffer: objc.Id,
    index_count: u32,
    instance_count: u32,
    uniforms: *const shaders.PeerUniforms,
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
    uniforms: *const shaders.FxUniforms,
};

// =============================================================================
// Public API
// =============================================================================

/// Acquire the next drawable, blocking under display sync (lever 5b
/// split of the former `drawFrame`, PERF_FINDINGS §11).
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
/// (lever 5b split of the former `drawFrame`, PERF_FINDINGS §11).
///
/// Returns `false` only when the render graph fails to compile (a
/// validation bug, not a runtime event); the caller counts that as a
/// dropped frame. The nil-`nextDrawable` case is handled upstream by
/// `acquireDrawable`, so by the time we get here the drawable is live.
///
/// `latency_input_ns` is the newest (freshest) fresh fire/look input
/// timestamp the frame acted on (ns, mach scale; 0 if none) for the
/// PERF.md Tier 2 click-to-photon measurement — the input the frame's
/// render actually reflects, so it's the cause the player perceives
/// (PERF_FINDINGS §7 lever 1). It is enqueued and the drawable's present
/// handler is attached together (`present_timer`) so the photon stays
/// paired 1:1 with this input. Under lever 5b this is the input the
/// just-in-time late-latch captured moments earlier, so the pairing now
/// charges latency to genuinely fresher hardware input.
///
/// `present_at_time_s` is this frame's scanout deadline (PERF_FINDINGS
/// lever 5a, §11), in the `CACurrentMediaTime()` timebase, read from the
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
    renderer: *const metal.Renderer,
    graph: *rg.Graph,
    opaque_ctx: *const OpaqueContext,
    peer_ctx: *const PeerContext,
    fx_ctx: *const FxContext,
    hud_ctx: *const HudContext,
    drawable: objc.Id,
    latency_input_ns: u64,
    present_at_time_s: f64,
) bool {
    assert(renderer.device != null);
    assert(renderer.command_queue != null);
    assert(renderer.depth_texture != null);
    // The drawable was acquired by `acquireDrawable`; a nil here would be
    // a caller bug (it must skip this function on the dropped path).
    assert(drawable != null);
    // The deadline is a real time or the 0 "present ASAP" sentinel; a
    // negative value would be a threading bug from the display-link seam.
    assert(present_at_time_s >= 0);

    const color_texture: objc.Id = objc.msg0(objc.Id, drawable, objc.sel("texture"));
    assert(color_texture != null);

    // 2. Build the per-frame viewport. All passes share it in v1; a
    // future shadow-cascade pass will use a different viewport sized
    // to the shadow map.
    const viewport = metal_api.MTLViewport{
        .x = 0,
        .y = 0,
        .width = renderer.drawable_pixels.width,
        .height = renderer.drawable_pixels.height,
        .znear = 0.0,
        .zfar = 1.0,
    };

    // 3. Reset and rebuild the render graph. The textures are
    // different every frame (each frame gets a different drawable),
    // so we can't keep a graph between frames.
    rg.reset(graph);

    // 3z. Begin per-pass GPU timing for this frame (PERF.md Tier 1b):
    // advance to the next sample-buffer region before any pass is
    // configured. No-op when GPU counters are unsupported.
    gpu_counters.beginFrame();

    // 3a. Opaque pass: clear color + depth, draw the box-map mesh.
    // Pass 7.4: depth `store=store` so the FX pass that runs next
    // can read the depth buffer for occlusion (a tracer behind a
    // wall must be hidden).
    rg.addPass(graph, .{
        .name = "opaque",
        .color = .{
            .texture = color_texture,
            .load = metal_api.MTLLoadAction.clear,
            .store = metal_api.MTLStoreAction.store,
            .clear = renderer.clear_color,
        },
        .depth = .{
            .texture = renderer.depth_texture,
            .load = metal_api.MTLLoadAction.clear,
            // store: the FX pass reads depth after we run.
            .store = metal_api.MTLStoreAction.store,
            // Far plane in [0, 1] Z-clip.
            .clear_value = 1.0,
        },
        .viewport = viewport,
        .cull_mode = metal_api.MTLCullMode.back,
        .front_facing = metal_api.MTLWinding.counter_clockwise,
        .timing_id = pass_stats.PASS_OPAQUE,
        .encode = encodeOpaque,
        .ctx = @ptrCast(opaque_ctx),
    });

    // 3b. Peer pass (Pass 7.7): load color + depth, draw one
    // capsule per remote player / bot. Writes color *and* depth
    // so the FX pass that follows can occlude tracers correctly.
    // Same CCW back-face cull as opaque (the capsule mesh is
    // closed; CCW from outside). Skipped when no peers are
    // visible -- avoids one Metal command-encoder allocation in
    // single-player / pre-spawn frames.
    if (peer_ctx.instance_count > 0) {
        rg.addPass(graph, .{
            .name = "peers",
            .color = .{
                .texture = color_texture,
                .load = metal_api.MTLLoadAction.load,
                .store = metal_api.MTLStoreAction.store,
                .clear = renderer.clear_color,
            },
            .depth = .{
                .texture = renderer.depth_texture,
                .load = metal_api.MTLLoadAction.load,
                // store: the FX pass that follows reads depth.
                .store = metal_api.MTLStoreAction.store,
                .clear_value = 1.0,
            },
            .viewport = viewport,
            .cull_mode = metal_api.MTLCullMode.back,
            .front_facing = metal_api.MTLWinding.counter_clockwise,
            .timing_id = pass_stats.PASS_PEERS,
            .encode = encodePeers,
            .ctx = @ptrCast(peer_ctx),
        });
    }

    // 3c. FX pass: load color + depth (don't clear either). Draws
    // decals, tracers, and (if firing this tick) the muzzle flash.
    // Skipped entirely when there's nothing to draw — saves a Metal
    // command-encoder allocation when the player isn't shooting.
    if (fx_ctx.instance_count > 0) {
        rg.addPass(graph, .{
            .name = "fx",
            .color = .{
                .texture = color_texture,
                .load = metal_api.MTLLoadAction.load,
                .store = metal_api.MTLStoreAction.store,
                // Unused when load=.load, spelled out per CLAUDE rule 19.
                .clear = renderer.clear_color,
            },
            .depth = .{
                .texture = renderer.depth_texture,
                .load = metal_api.MTLLoadAction.load,
                // dont_care: HUD pass that follows uses no depth.
                .store = metal_api.MTLStoreAction.dont_care,
                .clear_value = 1.0,
            },
            .viewport = viewport,
            // No cull — wall decals must be visible from either side
            // (the centre is biased toward the camera by
            // `FX_DECAL_DEPTH_BIAS_M`, but a tracer billboard whose
            // CCW winding lands away from the camera should still
            // render).
            .cull_mode = metal_api.MTLCullMode.none,
            .front_facing = metal_api.MTLWinding.counter_clockwise,
            .timing_id = pass_stats.PASS_FX,
            .encode = encodeFx,
            .ctx = @ptrCast(fx_ctx),
        });
    }

    // 3d. HUD pass: load the FX output (don't clear), draw the
    // frame-time histogram. No depth attachment (depth is gone
    // after the FX pass's `dont_care` store action; if FX was
    // skipped, the opaque pass still cleared and stored depth
    // — we just don't load it here).
    rg.addPass(graph, .{
        .name = "hud",
        .color = .{
            .texture = color_texture,
            // load = .load preserves the opaque pass output. Critical:
            // a `.clear` here would obliterate the scene we just drew.
            .load = metal_api.MTLLoadAction.load,
            .store = metal_api.MTLStoreAction.store,
            // Unused when `load == .load`, but spelled out to satisfy
            // the descriptor. CLAUDE rule 19.
            .clear = renderer.clear_color,
        },
        .depth = null,
        .viewport = viewport,
        // No culling -- the HUD's quads are screen-aligned and the
        // shader writes them in pixel-space (top-left origin), which
        // becomes CW after the y-flip into NDC. Disabling cull means
        // we don't have to think about it.
        .cull_mode = metal_api.MTLCullMode.none,
        .front_facing = metal_api.MTLWinding.counter_clockwise,
        .timing_id = pass_stats.PASS_HUD,
        .encode = encodeHud,
        .ctx = @ptrCast(hud_ctx),
    });

    // 4. Validate before allocating the command buffer.
    if (!rg.compile(graph)) {
        std.debug.print("[gfx.frame] render graph failed to compile\n", .{});
        return false;
    }

    // 5. Command buffer.
    const command_buffer: objc.Id = objc.msg0(
        objc.Id,
        renderer.command_queue,
        objc.sel("commandBuffer"),
    );
    assert(command_buffer != null);

    // 6. Execute every pass.
    rg.execute(graph, command_buffer);

    // 6b. Attach the whole-frame GPU timer (PERF.md Tier 1a). The
    // completion handler reads `GPUEndTime - GPUStartTime` off this
    // command buffer once it finishes on the device and pushes one
    // sample onto the `GpuStats` ring `gpu_timer.bind` was wired to
    // at engine init. No-op when unbound (headless paths). Attached
    // before `commit` so the handler is registered before the buffer
    // can possibly complete.
    gpu_timer.attach(command_buffer);

    // 6c. Attach the per-pass GPU counter resolver (PERF.md Tier 1b).
    // Publishes this frame's staged pass count/ids and registers a
    // second completion handler that resolves the stage-boundary
    // timestamps into per-pass durations. No-op when unsupported or
    // when no pass was timed this frame. Attached before `commit`, like
    // the whole-frame timer, so the handler is registered before the
    // buffer can complete.
    gpu_counters.attach(command_buffer);

    // 6d. Attach the click-to-photon present handler (PERF.md Tier 2)
    // and enqueue this frame's pending input timestamp together. The
    // handler reads the drawable's `presentedTime` once it scans out and
    // pushes it onto the `LatencyStats` ring `present_timer.bind` was
    // wired to at engine init; the engine pairs it with the enqueued
    // input. No-op when unbound (headless paths). Done here, on the
    // present path only, so a dropped `nextDrawable` (returned above)
    // neither attaches a handler nor enqueues an input — keeping the
    // photon↔input pairing 1:1. Attached before `presentDrawable:` so
    // the handler is registered before the present is scheduled.
    present_timer.attach(drawable, latency_input_ns);

    // 7. Present-at-time + commit (PERF_FINDINGS lever 5a). Order matters
    // -- Metal validation rejects a present scheduled after commit.
    // `presentDrawable:atTime:` hands the compositor the scanout deadline
    // so it schedules against `present_at_time_s` rather than the implicit
    // "next vsync after commit" of the bare `presentDrawable:`; a 0
    // deadline is Metal's "present ASAP" sentinel (the prior behaviour).
    objc.msg(
        void,
        command_buffer,
        objc.sel("presentDrawable:atTime:"),
        .{ drawable, present_at_time_s },
    );
    objc.msg0(void, command_buffer, objc.sel("commit"));

    return true;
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

    // PSO + depth-stencil.
    objc.msg(void, encoder, objc.sel("setRenderPipelineState:"), .{op.pso.pipeline_state});
    objc.msg(void, encoder, objc.sel("setDepthStencilState:"), .{op.pso.depth_stencil});

    // Vertex stage:
    //   slot 0: vertex buffer
    //   slot 1: ao buffer
    //   slot 2: uniforms (inlined via setVertexBytes)
    const set_vertex_buffer = objc.sel("setVertexBuffer:offset:atIndex:");
    objc.msg(void, encoder, set_vertex_buffer, .{
        op.mesh.vertex_buffer,
        @as(c_ulong, 0),
        @as(c_ulong, 0),
    });
    objc.msg(void, encoder, set_vertex_buffer, .{
        op.mesh.ao_buffer,
        @as(c_ulong, 0),
        @as(c_ulong, 1),
    });

    const uniform_bytes: c_ulong = @sizeOf(shaders.FrameUniforms);
    const set_vertex_bytes = objc.sel("setVertexBytes:length:atIndex:");
    objc.msg(void, encoder, set_vertex_bytes, .{
        @as(?*const anyopaque, @ptrCast(op.uniforms)),
        uniform_bytes,
        @as(c_ulong, 2),
    });

    // Fragment stage: only uniforms (slot 2).
    const set_fragment_bytes = objc.sel("setFragmentBytes:length:atIndex:");
    objc.msg(void, encoder, set_fragment_bytes, .{
        @as(?*const anyopaque, @ptrCast(op.uniforms)),
        uniform_bytes,
        @as(c_ulong, 2),
    });

    // The actual draw.
    const draw_indexed = objc.sel(
        "drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:",
    );
    objc.msg(void, encoder, draw_indexed, .{
        @as(c_ulong, @intFromEnum(metal_api.MTLPrimitiveType.triangle)),
        @as(c_ulong, op.mesh.index_count),
        @as(c_ulong, @intFromEnum(metal_api.MTLIndexType.uint32)),
        op.mesh.index_buffer,
        @as(c_ulong, 0),
    });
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
    assert(pc.index_count > 0);
    assert(pc.instance_count > 0);

    // PSO + depth-stencil. Same `less + write on` state as the
    // opaque pass -- the peer mesh is opaque solid geometry, so
    // overlapping peers resolve via depth and the FX pass that
    // follows can read peer depth via load=.load.
    objc.msg(void, encoder, objc.sel("setRenderPipelineState:"), .{pc.pso.pipeline_state});
    objc.msg(void, encoder, objc.sel("setDepthStencilState:"), .{pc.pso.depth_stencil});

    // Vertex stage:
    //   slot 0: capsule vertex buffer (mesh.Vertex[])
    //   slot 1: per-frame instance buffer (PeerInstance[])
    //   slot 2: uniforms (PeerUniforms) -- inlined via setVertexBytes
    const set_vertex_buffer = objc.sel("setVertexBuffer:offset:atIndex:");
    objc.msg(void, encoder, set_vertex_buffer, .{
        pc.vertex_buffer,
        @as(c_ulong, 0),
        @as(c_ulong, 0),
    });
    objc.msg(void, encoder, set_vertex_buffer, .{
        pc.instance_buffer,
        @as(c_ulong, 0),
        @as(c_ulong, 1),
    });

    const uniform_bytes: c_ulong = @sizeOf(shaders.PeerUniforms);
    const set_vertex_bytes = objc.sel("setVertexBytes:length:atIndex:");
    objc.msg(void, encoder, set_vertex_bytes, .{
        @as(?*const anyopaque, @ptrCast(pc.uniforms)),
        uniform_bytes,
        @as(c_ulong, 2),
    });

    // Fragment stage: PeerUniforms again at slot 2 (for sun_dir + ambient).
    const set_fragment_bytes = objc.sel("setFragmentBytes:length:atIndex:");
    objc.msg(void, encoder, set_fragment_bytes, .{
        @as(?*const anyopaque, @ptrCast(pc.uniforms)),
        uniform_bytes,
        @as(c_ulong, 2),
    });

    // Instanced indexed draw.
    const draw_indexed = objc.sel(
        "drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:instanceCount:",
    );
    objc.msg(void, encoder, draw_indexed, .{
        @as(c_ulong, @intFromEnum(metal_api.MTLPrimitiveType.triangle)),
        @as(c_ulong, pc.index_count),
        @as(c_ulong, @intFromEnum(metal_api.MTLIndexType.uint32)),
        pc.index_buffer,
        @as(c_ulong, 0),
        @as(c_ulong, pc.instance_count),
    });
}

// =============================================================================
// Pass encoding -- FX
// =============================================================================

/// `EncodeFn` for the FX pass. Casts `ctx` back to `*const FxContext`,
/// binds the FX PSO + depth-stencil state, the per-frame instance
/// buffer (one of the triple-buffered slots from `FxBuffers`), and
/// the view-projection uniforms via `setVertexBytes:` (only 64 B,
/// well under the 4 KiB ceiling). Issues one
/// `drawPrimitives:vertexStart:vertexCount:instanceCount:` call to
/// emit `instance_count` quads with 6 vertices per instance.
fn encodeFx(encoder: objc.Id, ctx: ?*const anyopaque) void {
    assert(encoder != null);
    assert(ctx != null);
    const fx: *const FxContext = @ptrCast(@alignCast(ctx.?));

    assert(fx.pso.pipeline_state != null);
    assert(fx.pso.depth_stencil != null);
    assert(fx.instance_buffer != null);
    assert(fx.instance_count > 0);

    // PSO + depth-stencil. The depth-stencil is `less + write off`
    // so the FX pass tests against the opaque pass's depth without
    // modifying it.
    objc.msg(void, encoder, objc.sel("setRenderPipelineState:"), .{fx.pso.pipeline_state});
    objc.msg(void, encoder, objc.sel("setDepthStencilState:"), .{fx.pso.depth_stencil});

    // Vertex stage:
    //   slot 0: instance buffer (FxInstance[]) -- MTLBuffer (large,
    //           past the 4 KiB setVertexBytes ceiling).
    //   slot 1: uniforms (FxUniforms)         -- inlined via
    //           setVertexBytes (64 B, well under 4 KiB).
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

    // No fragment-stage bindings -- the fragment shader just reads
    // the per-instance color forwarded by the vertex stage.

    // Draw 6 vertices per instance, instance_count instances. The
    // vertex shader synthesises the unit-quad corners from `vid`.
    const draw_primitives = objc.sel(
        "drawPrimitives:vertexStart:vertexCount:instanceCount:",
    );
    objc.msg(void, encoder, draw_primitives, .{
        @as(c_ulong, @intFromEnum(metal_api.MTLPrimitiveType.triangle)),
        @as(c_ulong, 0),
        @as(c_ulong, 6),
        @as(c_ulong, fx.instance_count),
    });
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

    // PSO. No depth-stencil for the HUD pass (the descriptor declares
    // depth_attachment_pixel_format=invalid).
    objc.msg(void, encoder, objc.sel("setRenderPipelineState:"), .{hd.pso.pipeline_state});

    // Vertex stage:
    //   slot 0: instance buffer (HudInstance[]) -- inlined via setVertexBytes
    //   slot 1: uniforms (HudUniforms)         -- inlined via setVertexBytes
    const instance_bytes: c_ulong = @intCast(instances.len * @sizeOf(shaders.HudInstance));
    // Apple's `setVertexBytes:` validation layer enforces a hard
    // 4 KiB ceiling on macOS via the newer
    // `setVertexBytes:length:attributeStride:atIndex:` selector
    // (which Metal calls under the hood for buffer-binding-style
    // instanced draws). Going over silently drops the HUD draw
    // *only* when validation is on; without validation Metal
    // accepts up to 64 KiB on macOS, so the bug only surfaces with
    // `MTL_DEBUG_LAYER=1`. CLAUDE rule 11 -- assert positively.
    assert(instance_bytes <= 4096);

    const set_vertex_bytes = objc.sel("setVertexBytes:length:atIndex:");
    objc.msg(void, encoder, set_vertex_bytes, .{
        @as(?*const anyopaque, @ptrCast(instances.ptr)),
        instance_bytes,
        @as(c_ulong, 0),
    });

    const uniforms = hud.uniforms(hd.frame);
    objc.msg(void, encoder, set_vertex_bytes, .{
        @as(?*const anyopaque, @ptrCast(&uniforms)),
        @as(c_ulong, @sizeOf(shaders.HudUniforms)),
        @as(c_ulong, 1),
    });

    // No fragment-stage bindings -- the fragment shader just reads
    // the per-instance color from the vertex output.

    // Draw 6 vertices per instance (two CCW tris making a quad);
    // instance_count instances total. The vertex shader synthesises
    // the unit-quad corners from `vid % 6`.
    const draw_primitives = objc.sel(
        "drawPrimitives:vertexStart:vertexCount:instanceCount:",
    );
    const instance_count: c_ulong = @intCast(instances.len);
    objc.msg(void, encoder, draw_primitives, .{
        @as(c_ulong, @intFromEnum(metal_api.MTLPrimitiveType.triangle)),
        @as(c_ulong, 0),
        @as(c_ulong, 6),
        instance_count,
    });
}
