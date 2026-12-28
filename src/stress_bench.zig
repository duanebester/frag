//! Render stress-scene sweep harness — `zig build stress`.
//!
//! perf tier 3: "finds the
//! actual render cliffs." The CPU benches (`zig build bench`,
//! `zig build bot-soak`) run tiny scenes; bottlenecks hide at scale.
//! This harness sweeps one render axis at a time toward its
//! `limits.zig` cap and reports CPU-encode + GPU time per step, so the
//! knee in the curve is visible ("the cliff *is* the
//! bottleneck").
//!
//! Offscreen, not windowed (open question)
//! ---------------------------------------------------
//! We render into an offscreen `MTLTexture` color+depth pair rather
//! than a `CAMetalLayer` drawable. This keeps the harness headless —
//! it runs in CI next to `bot-soak`, needs no `NSWindow`, no event
//! pump, no display. The documented trade-off is that we do **not**
//! capture `nextDrawable` / present cost (that is perf tier 2's
//! click-to-photon job); we measure the encode + GPU-execute cost of
//! the scene, which is exactly what the render-scaling cliffs live in.
//!
//! What we reuse vs. what is synthetic
//! -----------------------------------
//! We drive the *production* render graph (`gfx/rg.zig`) and the
//! *production* opaque PSO (`gfx/pipelines.zig` + `gfx/shaders.zig`):
//! the numbers reflect the real encode path, not a toy one. Only the
//! geometry is synthetic — a flat camera-facing grid whose triangle
//! count we dial up per step (`buildGrid`). One small grid feeds the
//! draw-call / instance sweeps (so per-draw overhead dominates), one
//! large grid feeds the triangle sweep (drawn as index prefixes).
//!
//! GPU timing: synchronous, not the live ring
//! -------------------------------------------
//! The live engine reads GPU time off a completion-handler ring
//! (`gfx/gpu_timer.zig` → `telemetry/gpu_stats.zig`, perf tier 1a) because
//! it must not block the frame. A bench has no such constraint, so we
//! take the simpler, exact path: `commit`, `waitUntilCompleted`, then
//! read `GPUEndTime - GPUStartTime` straight off the command buffer.
//! No ring, no cross-thread block ABI — one sample per iteration,
//! reduced with the same `bench/util.zig` `medianAndP99` every other
//! gate uses.
//!
//! Axes covered (and what is deferred)
//! -----------------------------------
//! Four of the five axes: draw calls, instances/draw, and
//! triangles drive the *opaque* pipeline; overdraw drives the
//! *production HUD* PSO (`gfx/pipelines.zig` `HudPso`) — blend-enabled,
//! depth-less — compositing N identical fullscreen translucent layers
//! in a single instanced draw. One draw, not N, so the number isolates
//! fill rate / TBDR-tile read-modify-write (the stated
//! overdraw bottleneck) from draw-submission cost, which the draw-call
//! axis already owns. Only the entity sweep is deferred: it is
//! CPU/ECS-bound, not a render-path axis (it overlaps the Phase-4 sim
//! gate + `parallel_for_bench`'s 4096-entity gate), so it does not
//! belong in this offscreen *render* harness (CLAUDE rule 10 — keep a
//! bench's scope to what it actually measures).
//!
//! CLAUDE notes: rule 2 (statically-sized sample arrays, all GPU
//! buffers allocated before the sweep loop), rule 4 (every step list
//! capped at the matching `limits.zig` constant), rule 7 (predict the
//! slope, then measure where reality diverges — the cliff column),
//! rule 20 (the geometry builder is a standalone fn over primitives).

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

const bench_util = @import("bench/util.zig");
const field = @import("bench/field_scene.zig");
const accel = @import("core/bvh.zig");
const buffers = @import("gfx/buffers.zig");
const clock = @import("platform/clock.zig");
const cocoa = @import("platform/cocoa.zig");
const limits = @import("limits.zig");
const math = @import("core/math.zig");
const mesh = @import("core/mesh.zig");
const metal_api = @import("platform/metal_api.zig");
const objc = @import("platform/objc.zig");
const pipelines = @import("gfx/pipelines.zig");
const rg = @import("gfx/rg.zig");
const shaders = @import("gfx/shaders.zig");

const Sample = bench_util.Sample;
const fmtNs = bench_util.fmtNs;

// =============================================================================
// Tunables
// =============================================================================

/// Offscreen render-target resolution. Matches the default window size
/// (`limits.DEFAULT_WINDOW_WIDTH/HEIGHT`) so fill-rate numbers are
/// representative of the shipping target, not a tiny debug viewport.
const WIDTH_PX: u32 = limits.DEFAULT_WINDOW_WIDTH;
const HEIGHT_PX: u32 = limits.DEFAULT_WINDOW_HEIGHT;

/// Per-step timing budget: `WARMUP` discarded frames (warm the PSO
/// cache + the driver's first-use allocations) then `ITERATIONS`
/// recorded ones reduced with `medianAndP99`. 64 samples is the same
/// order the other gates use and converges p99 without dragging the
/// total runtime past a few seconds.
const WARMUP: u32 = 16;
const ITERATIONS: u32 = 64;

comptime {
    assert(ITERATIONS > 0);
    assert(WARMUP > 0);
}

/// Small mesh for the draw-call and instance sweeps: a 2×2 grid = 8
/// triangles. Small on purpose — we want per-draw / per-instance
/// overhead to dominate, not raw triangle volume (the
/// draw-call axis exposes "Metal encoder / PSO-bind cost per call").
const SMALL_CELLS_X: u32 = 2;
const SMALL_CELLS_Y: u32 = 2;

/// Large mesh for the triangle sweep: a 240×200 grid = 96 000
/// triangles, the ceiling of PLAN §6's 30k–80k target band plus
/// headroom. Index count 288 000 ≤ `MAX_INDICES_TOTAL` (524 288) and
/// vertex count 48 441 ≤ `MAX_VERTICES_TOTAL` (262 144) — asserted in
/// `main` before upload.
const BIG_CELLS_X: u32 = 240;
const BIG_CELLS_Y: u32 = 200;

/// Overdraw stress ceiling: how many identical fullscreen translucent
/// layers the overdraw sweep composites in one instanced draw. Back-of-
/// envelope (CLAUDE rule 7): at `2560x1440` one layer is ~3.69M blended
/// fragments, so 64 layers ≈ 236M blend read-modify-writes per frame —
/// deep enough to surface the fill-rate knee without dragging a single
/// step past tens of milliseconds. The layers ride in one
/// `setVertexBytes:` upload (no GPU buffer), so the count is bounded by
/// Apple's 4 KiB ceiling (`64 * @sizeOf(HudInstance)` = 2048 B) as well
/// as the encoder's `MAX_INSTANCES_PER_DRAW` — both asserted below.
const OVERDRAW_MAX_LAYERS: u32 = 64;

comptime {
    assert(OVERDRAW_MAX_LAYERS > 0);
    assert(OVERDRAW_MAX_LAYERS <= limits.MAX_INSTANCES_PER_DRAW);
    // One instanced `setVertexBytes:` upload; stay under Apple's 4 KiB
    // validation ceiling the same way `gfx/hud.zig` does (CLAUDE rule 4).
    assert(OVERDRAW_MAX_LAYERS * @sizeOf(shaders.HudInstance) <= 4096);
}

// =============================================================================
// Synthetic geometry (pure — CLAUDE rule 20)
// =============================================================================

/// Vertex count of a `cells_x × cells_y` grid: one shared vertex per
/// cell corner, so `(cells_x + 1) × (cells_y + 1)`. CLAUDE rule 18:
/// cells are a count, corners are count+1 — the +1 is the off-by-one
/// the grid lives or dies on.
fn gridVertexCount(cells_x: u32, cells_y: u32) u32 {
    assert(cells_x > 0);
    assert(cells_y > 0);
    return (cells_x + 1) * (cells_y + 1);
}

/// Index count of a `cells_x × cells_y` grid: two triangles per cell,
/// three indices per triangle.
fn gridIndexCount(cells_x: u32, cells_y: u32) u32 {
    assert(cells_x > 0);
    assert(cells_y > 0);
    return cells_x * cells_y * 2 * 3;
}

/// Fill caller-owned slices with a flat camera-facing grid spanning
/// the `[-1, 1]²` square at `z = 0`, normals toward +Z (the camera),
/// AO pinned to 1.0 (the sweep measures throughput, not shading
/// realism). Pure over primitive slices so the inner loops have no
/// `self` to chase through registers (CLAUDE rule 20).
///
/// The three slices are parallel: `vertices` and `ao` are both indexed
/// by vertex, `indices` references them. Caller sizes them via
/// `gridVertexCount` / `gridIndexCount`; we assert the exact lengths so
/// a miscount trips here, not as a GPU buffer overrun later (rule 11).
fn buildGrid(
    vertices: []mesh.Vertex,
    indices: []u32,
    ao: []f32,
    cells_x: u32,
    cells_y: u32,
) void {
    assert(cells_x > 0);
    assert(cells_y > 0);
    assert(vertices.len == gridVertexCount(cells_x, cells_y));
    assert(ao.len == vertices.len);
    assert(indices.len == gridIndexCount(cells_x, cells_y));

    const verts_x = cells_x + 1;
    const verts_y = cells_y + 1;
    const step_x = 2.0 / @as(f32, @floatFromInt(cells_x));
    const step_y = 2.0 / @as(f32, @floatFromInt(cells_y));
    const normal = math.Vec3.init(0.0, 0.0, 1.0);

    var row: u32 = 0;
    while (row < verts_y) : (row += 1) {
        var col: u32 = 0;
        while (col < verts_x) : (col += 1) {
            const idx = row * verts_x + col;
            const px = -1.0 + step_x * @as(f32, @floatFromInt(col));
            const py = -1.0 + step_y * @as(f32, @floatFromInt(row));
            vertices[idx] = .{ .position = math.Vec3.init(px, py, 0.0), .normal = normal };
            ao[idx] = 1.0;
        }
    }

    // Two CCW triangles per cell (viewed from +Z). Cull is disabled on
    // the pass, so winding is cosmetic here — but we emit the same CCW
    // the geom generators use so a future cull-on variant Just Works.
    var write: u32 = 0;
    var cy: u32 = 0;
    while (cy < cells_y) : (cy += 1) {
        var cx: u32 = 0;
        while (cx < cells_x) : (cx += 1) {
            const v00 = cy * verts_x + cx;
            const v10 = v00 + 1;
            const v01 = v00 + verts_x;
            const v11 = v01 + 1;
            indices[write + 0] = v00;
            indices[write + 1] = v10;
            indices[write + 2] = v11;
            indices[write + 3] = v00;
            indices[write + 4] = v11;
            indices[write + 5] = v01;
            write += 6;
        }
    }
    assert(write == indices.len);
}

// =============================================================================
// Cliff detection (pure — tested)
// =============================================================================

/// True if the cost jump from the previous step to the current one is
/// *superlinear* in the swept count — i.e. the engine is doing more
/// than its fair share of extra work per added unit. The threshold is
/// 1.5× the count ratio: doubling the draw count and seeing time grow
/// past 3× is a cliff; seeing it grow ~2× is healthy scaling.
///
/// The worked example — 128→0.9 ms, 256→2.8 ms — lands at a
/// time ratio of 3.1× against a count ratio of 2.0× (threshold 3.0×),
/// so 256 is flagged; 64→128 at 2.25× against 3.0× is not. The test
/// below pins exactly that example.
fn isCliff(prev_count: u32, prev_ns: u64, cur_count: u32, cur_ns: u64) bool {
    assert(prev_count > 0);
    assert(cur_count > prev_count);
    if (prev_ns == 0) return false; // No baseline to compare against.

    const count_ratio = @as(f64, @floatFromInt(cur_count)) / @as(f64, @floatFromInt(prev_count));
    const time_ratio = @as(f64, @floatFromInt(cur_ns)) / @as(f64, @floatFromInt(prev_ns));
    return time_ratio > count_ratio * 1.5;
}

/// Walks a sweep step-by-step and reports whether *this* step is the
/// first superlinear jump. Holds the previous step's count + cost so
/// the sweep loops stay pure control flow (CLAUDE rule 5) and the two
/// sweep drivers don't each re-implement the "flag only the first
/// cliff" bookkeeping (rule 10). `flagged` latches on the first cliff so
/// later steps past the knee don't each light up.
const CliffTracker = struct {
    prev_count: u32 = 0,
    prev_ns: u64 = 0,
    flagged: bool = false,

    /// Feed one step's swept `count` and chosen `cost_ns` (GPU when
    /// valid, else CPU); returns true exactly once — on the first step
    /// whose cost jump is superlinear in the count (`isCliff`).
    fn step(self: *CliffTracker, count: u32, cost_ns: u64) bool {
        assert(count > 0);
        var is_cliff = false;
        if (self.prev_count > 0 and !self.flagged) {
            is_cliff = isCliff(self.prev_count, self.prev_ns, count, cost_ns);
            if (is_cliff) self.flagged = true;
        }
        self.prev_count = count;
        self.prev_ns = cost_ns;
        return is_cliff;
    }
};

// =============================================================================
// Render-pass encode (one stress draw batch)
// =============================================================================

/// Inputs to the stress pass's encode callback. Holds the shared mesh
/// buffers + opaque PSO + uniforms, plus the three knobs the sweep
/// dials: how many indices each draw submits, how many draws to issue,
/// and how many instances per draw.
const StressContext = struct {
    pso: *const pipelines.OpaquePso,
    vertex_buffer: objc.Id,
    ao_buffer: objc.Id,
    index_buffer: objc.Id,
    uniforms: *const shaders.FrameUniforms,
    index_count: u32,
    draw_count: u32,
    instance_count: u32,
};

/// Encode callback (`rg.EncodeFn`). Binds the PSO + buffers + uniforms
/// once, then issues `draw_count` instanced indexed draws. State is
/// bound a single time outside the loop so the per-draw number isolates
/// *draw submission* cost, not state-change cost (documented in the
/// banner). Mirrors `gfx/frame.zig`'s `encodeOpaque` binding layout
/// (slot 0 = vertices, 1 = AO, 2 = uniforms).
fn encodeStress(encoder: objc.Id, ctx: ?*const anyopaque) void {
    assert(encoder != null);
    assert(ctx != null);
    const sc: *const StressContext = @ptrCast(@alignCast(ctx.?));
    assert(sc.pso.pipeline_state != null);
    assert(sc.index_count > 0);
    assert(sc.draw_count > 0);
    assert(sc.instance_count > 0);

    objc.msg(void, encoder, objc.sel("setRenderPipelineState:"), .{sc.pso.pipeline_state});
    objc.msg(void, encoder, objc.sel("setDepthStencilState:"), .{sc.pso.depth_stencil});

    const set_vertex_buffer = objc.sel("setVertexBuffer:offset:atIndex:");
    objc.msg(void, encoder, set_vertex_buffer, .{ sc.vertex_buffer, @as(c_ulong, 0), @as(c_ulong, 0) });
    objc.msg(void, encoder, set_vertex_buffer, .{ sc.ao_buffer, @as(c_ulong, 0), @as(c_ulong, 1) });

    const uniform_bytes: c_ulong = @sizeOf(shaders.FrameUniforms);
    objc.msg(void, encoder, objc.sel("setVertexBytes:length:atIndex:"), .{
        @as(?*const anyopaque, @ptrCast(sc.uniforms)), uniform_bytes, @as(c_ulong, 2),
    });
    objc.msg(void, encoder, objc.sel("setFragmentBytes:length:atIndex:"), .{
        @as(?*const anyopaque, @ptrCast(sc.uniforms)), uniform_bytes, @as(c_ulong, 2),
    });

    encodeDrawLoop(encoder, sc.index_buffer, sc.index_count, sc.draw_count, sc.instance_count);
}

/// The hot draw loop, extracted over primitives (CLAUDE rule 20): no
/// `self`, no struct-field chasing, just the repeated draw command. The
/// instanced variant is used uniformly — `instance_count == 1` is the
/// ordinary single-draw case, so there is one code path, not two.
fn encodeDrawLoop(
    encoder: objc.Id,
    index_buffer: objc.Id,
    index_count: u32,
    draw_count: u32,
    instance_count: u32,
) void {
    assert(encoder != null);
    assert(index_buffer != null);
    assert(index_count > 0);
    assert(draw_count > 0);

    const draw_indexed = objc.sel(
        "drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:instanceCount:",
    );
    const prim: c_ulong = @backingInt(metal_api.MTLPrimitiveType.triangle);
    const itype: c_ulong = @backingInt(metal_api.MTLIndexType.uint32);

    var i: u32 = 0;
    while (i < draw_count) : (i += 1) {
        objc.msg(void, encoder, draw_indexed, .{
            prim,
            @as(c_ulong, index_count),
            itype,
            index_buffer,
            @as(c_ulong, 0),
            @as(c_ulong, instance_count),
        });
    }
}

// =============================================================================
// Overdraw pass encode (N fullscreen translucent layers)
// =============================================================================

/// Inputs to the overdraw pass's encode callback. The production HUD
/// PSO (source-over premultiplied alpha, no depth attachment) composites
/// `instances.len` identical fullscreen translucent rectangles. With
/// blending on and no depth test every layer survives, so each of the
/// `WIDTH_PX x HEIGHT_PX` pixels is read-modify-written once per layer —
/// the fill-rate / TBDR-tile signal the overdraw axis exists to expose.
const OverdrawContext = struct {
    pso: *const pipelines.HudPso,
    uniforms: *const shaders.HudUniforms,
    /// `len` identical fullscreen `HudInstance`s; `len` is the layer
    /// count for this step. Bound in one `setVertexBytes:` upload.
    instances: []const shaders.HudInstance,
};

/// Encode callback (`rg.EncodeFn`) for the overdraw sweep. Mirrors
/// `gfx/frame.zig`'s `encodeHud` binding layout exactly (slot 0 =
/// instance buffer, slot 1 = `HudUniforms`, 6 verts/instance synthesised
/// from `vertex_id`) so the number reflects the *production* HUD encode
/// path, not a toy one. A single instanced draw issues every layer, so
/// the measured cost is fill, not submission (CLAUDE rule 8).
fn encodeOverdraw(encoder: objc.Id, ctx: ?*const anyopaque) void {
    assert(encoder != null);
    assert(ctx != null);
    const oc: *const OverdrawContext = @ptrCast(@alignCast(ctx.?));
    assert(oc.pso.pipeline_state != null);
    assert(oc.instances.len > 0);

    // Same 4 KiB `setVertexBytes:` ceiling `gfx/frame.zig` asserts; the
    // pool is capped at `OVERDRAW_MAX_LAYERS` so this always holds, but
    // assert at the write too (CLAUDE rule 3 — pair the cap with a
    // point-of-use check).
    const instance_bytes: c_ulong = @intCast(oc.instances.len * @sizeOf(shaders.HudInstance));
    assert(instance_bytes <= 4096);

    objc.msg(void, encoder, objc.sel("setRenderPipelineState:"), .{oc.pso.pipeline_state});

    const set_vertex_bytes = objc.sel("setVertexBytes:length:atIndex:");
    objc.msg(void, encoder, set_vertex_bytes, .{
        @as(?*const anyopaque, @ptrCast(oc.instances.ptr)), instance_bytes, @as(c_ulong, 0),
    });
    objc.msg(void, encoder, set_vertex_bytes, .{
        @as(?*const anyopaque, @ptrCast(oc.uniforms)),
        @as(c_ulong, @sizeOf(shaders.HudUniforms)),
        @as(c_ulong, 1),
    });

    // 6 vertices per instance (two CCW tris -> one quad); one instance
    // per overdraw layer. The HUD vertex shader synthesises the corners
    // from `vid % 6`, so no vertex/index buffer is bound.
    const draw_primitives = objc.sel("drawPrimitives:vertexStart:vertexCount:instanceCount:");
    objc.msg(void, encoder, draw_primitives, .{
        @as(c_ulong, @backingInt(metal_api.MTLPrimitiveType.triangle)),
        @as(c_ulong, 0),
        @as(c_ulong, 6),
        @as(c_ulong, @intCast(oc.instances.len)),
    });
}

// =============================================================================
// Metal setup
// =============================================================================

/// Cached selectors + the offscreen render targets + queue, built once
/// and reused across every step. Grouped so `main` reads as setup →
/// sweep → teardown.
const Gpu = struct {
    device: objc.Id,
    queue: objc.Id,
    width: u32,
    height: u32,
    color_texture: objc.Id,
    depth_texture: objc.Id,
    sel_command_buffer: objc.Sel,
    sel_commit: objc.Sel,
    sel_wait: objc.Sel,
    sel_gpu_start: objc.Sel,
    sel_gpu_end: objc.Sel,
};

/// Build the device, queue, offscreen color+depth textures, and resolve
/// the per-frame selectors once. `noinline` per CLAUDE rule 14 — it
/// touches a fistful of selector caches and intermediate ObjC handles.
noinline fn gpuInitInPlace(self: *Gpu, options: struct { scale: u32, readback: bool }) void {
    assert(options.scale == 1 or options.scale == 2);
    self.width = WIDTH_PX * options.scale;
    self.height = HEIGHT_PX * options.scale;
    const device = metal_api.MTLCreateSystemDefaultDevice();
    assert(device != null);
    self.device = device;

    self.queue = objc.msg0(objc.Id, self.device, objc.sel("newCommandQueue"));
    assert(self.queue != null);

    // Color target matches the opaque PSO's format (bgra8unorm_srgb);
    // depth is depth32float, like the live renderer. Both are
    // private except for the lab's color comparison after timing.
    self.color_texture = makeRenderTargetTexture(
        self.device,
        metal_api.MTLPixelFormat.bgra8unorm_srgb,
        self.width,
        self.height,
        if (options.readback) .shared else .private,
    );
    self.depth_texture = makeRenderTargetTexture(
        self.device,
        metal_api.MTLPixelFormat.depth32float,
        self.width,
        self.height,
        .private,
    );
    assert(self.color_texture != null);
    assert(self.depth_texture != null);
    assert(self.color_texture != self.depth_texture); // rg.compile rejects aliasing.

    self.sel_command_buffer = objc.sel("commandBuffer");
    self.sel_commit = objc.sel("commit");
    self.sel_wait = objc.sel("waitUntilCompleted");
    self.sel_gpu_start = objc.sel("GPUStartTime");
    self.sel_gpu_end = objc.sel("GPUEndTime");
}

/// Build a 2D `render_target` texture sized to
/// `width × height`. Same shape as `platform/metal.zig`'s private
/// `createDepthTexture`, reproduced here because that one is file-
/// private and we need a color variant too. Every descriptor field is
/// spelled out (CLAUDE rule 19) even where it is the factory default.
fn makeRenderTargetTexture(
    device: objc.Id,
    format: metal_api.MTLPixelFormat,
    width: u32,
    height: u32,
    storage: metal_api.MTLStorageMode,
) objc.Id {
    assert(device != null);
    assert(width > 0);
    assert(height > 0);

    const pool = cocoa.pushAutoreleasePool();
    defer cocoa.popAutoreleasePool(pool);

    const desc_cls = objc.cls("MTLTextureDescriptor");
    const desc: objc.Id = objc.msg(
        objc.Id,
        desc_cls,
        objc.sel("texture2DDescriptorWithPixelFormat:width:height:mipmapped:"),
        .{
            @as(c_ulong, @backingInt(format)),
            @as(c_ulong, width),
            @as(c_ulong, height),
            @as(bool, false),
        },
    );
    assert(desc != null);

    objc.msg(void, desc, objc.sel("setUsage:"), .{
        @as(c_ulong, @backingInt(metal_api.MTLTextureUsage.render_target)),
    });
    objc.msg(void, desc, objc.sel("setStorageMode:"), .{
        @as(c_ulong, @backingInt(storage)),
    });
    objc.msg(void, desc, objc.sel("setSampleCount:"), .{@as(c_ulong, 1)});
    objc.msg(void, desc, objc.sel("setTextureType:"), .{
        @as(c_ulong, @backingInt(metal_api.MTLTextureType.type_2d)),
    });

    const texture: objc.Id = objc.msg(
        objc.Id,
        device,
        objc.sel("newTextureWithDescriptor:"),
        .{desc},
    );
    assert(texture != null);
    return texture;
}

// =============================================================================
// Per-step timing
// =============================================================================

/// One step's reduced timings. GPU fields are zero + `gpu_valid == 0`
/// when the device never populated the command-buffer timestamps (e.g.
/// a CI runner without a real GPU); the caller prints "n/a" then.
const StepResult = struct {
    cpu_median_ns: u64,
    cpu_p99_ns: u64,
    gpu_median_ns: u64,
    gpu_p99_ns: u64,
    gpu_valid: u32,
};

/// What to render for one frame, handed to the axis-agnostic timing
/// core. The opaque sweeps point `encode` at `encodeStress` with depth
/// on; the overdraw sweep points it at `encodeOverdraw` with depth off
/// (the HUD PSO declares no depth attachment, so binding a depth target
/// would fail Metal validation). Keeping the plan in one struct lets a
/// single tested `runStep` serve both PSO paths (CLAUDE rule 5/10).
const FramePlan = struct {
    encode: rg.EncodeFn,
    ctx: ?*const anyopaque,
    /// Bind the offscreen depth target. `true` for the opaque grid
    /// passes, `false` for the depth-less HUD/overdraw pass.
    use_depth: bool,
    save_depth: bool = false,
};

/// Time one configured `FramePlan`: `WARMUP` discarded frames then
/// `ITERATIONS` recorded ones, each measuring CPU encode time
/// (wall-clock around graph build + execute) and GPU execute time
/// (`GPUEndTime - GPUStartTime` after `waitUntilCompleted`).
///
/// The sample arrays are fixed-size stack buffers (CLAUDE rule 2 — no
/// per-step allocation). `noinline` because the per-frame ObjC sends
/// would otherwise bloat the sweep loop's frame (rule 14).
noinline fn runStep(gpu: *const Gpu, graph: *rg.Graph, plan: FramePlan) StepResult {
    assert(plan.ctx != null);
    assert(gpu.color_texture != null);
    if (plan.use_depth) assert(gpu.depth_texture != null);

    var cpu_samples: [ITERATIONS]Sample = undefined;
    var gpu_samples: [ITERATIONS]Sample = undefined;
    var gpu_valid: u32 = 0;

    var iter: u32 = 0;
    while (iter < WARMUP + ITERATIONS) : (iter += 1) {
        const pool = cocoa.pushAutoreleasePool();
        defer cocoa.popAutoreleasePool(pool);

        const cpu_ns = encodeOneFrame(gpu, graph, plan);
        const command_buffer = cpu_ns.command_buffer;

        objc.msg0(void, command_buffer, gpu.sel_commit);
        objc.msg0(void, command_buffer, gpu.sel_wait);
        if (objc.msg0(objc.Id, command_buffer, objc.sel("error")) != null) @panic("Metal benchmark command failed");

        if (iter < WARMUP) continue; // Discard warmups after the wait.
        const slot = iter - WARMUP;
        cpu_samples[slot] = cpu_ns.encode_ns;

        const gpu_ns = readGpuDurationNs(gpu, command_buffer);
        if (gpu_ns) |ns| {
            gpu_samples[slot] = ns;
            gpu_valid += 1;
        } else {
            gpu_samples[slot] = 0;
        }
    }

    const cpu = bench_util.medianAndP99(cpu_samples[0..]);
    var result: StepResult = .{
        .cpu_median_ns = cpu.median,
        .cpu_p99_ns = cpu.p99,
        .gpu_median_ns = 0,
        .gpu_p99_ns = 0,
        .gpu_valid = gpu_valid,
    };
    // Reduce GPU samples only when every recorded frame reported a
    // timestamp; a partial set would skew the order statistics with
    // zeros (CLAUDE rule 11: handle the negative space explicitly).
    if (gpu_valid == ITERATIONS) {
        const g = bench_util.medianAndP99(gpu_samples[0..]);
        result.gpu_median_ns = g.median;
        result.gpu_p99_ns = g.p99;
    }
    return result;
}

/// Build + execute one frame's render graph and return the CPU encode
/// time alongside the (committed-by-caller) command buffer. Split out
/// of `runStep` so the timing loop keeps the control flow and this
/// keeps the ObjC encode sequence (CLAUDE rule 5).
fn encodeOneFrame(
    gpu: *const Gpu,
    graph: *rg.Graph,
    plan: FramePlan,
) struct { encode_ns: u64, command_buffer: objc.Id } {
    assert(plan.ctx != null);
    assert(gpu.color_texture != null);

    const viewport = metal_api.MTLViewport{
        .x = 0,
        .y = 0,
        .width = @floatFromInt(gpu.width),
        .height = @floatFromInt(gpu.height),
        .znear = 0.0,
        .zfar = 1.0,
    };

    const t_start = clock.nowNanoseconds();

    rg.reset(graph);
    rg.addPass(graph, .{
        .name = "stress",
        .color = .{
            .resolve = null,
            .texture = gpu.color_texture,
            .load = metal_api.MTLLoadAction.clear,
            .store = metal_api.MTLStoreAction.store,
            .clear = metal_api.MTLClearColor.init(0.02, 0.02, 0.03, 1.0),
        },
        // Depth only when the plan asks for it: the opaque grid passes
        // test+write depth; the overdraw pass uses the depth-less HUD
        // PSO, so binding a depth target would fail Metal validation
        // (CLAUDE rule 19 — the attachment is chosen, not defaulted).
        .depth = if (plan.use_depth) rg.DepthAction{
            .texture = gpu.depth_texture,
            .load = metal_api.MTLLoadAction.clear,
            .store = if (plan.save_depth) .store else .dont_care,
            .clear_value = 1.0,
            .surface = null,
        } else null,
        .viewport = viewport,
        // Cull disabled: the synthetic geometry (camera-facing grid or
        // fullscreen quad) is single-sided and faces the camera, so
        // there is nothing to cull — and it keeps the measurement robust
        // against a winding slip (CLAUDE rule 19: explicit, not
        // defaulted).
        .cull_mode = metal_api.MTLCullMode.none,
        .front_facing = metal_api.MTLWinding.counter_clockwise,
        .timing_id = null, // Synchronous GPU read; per-pass counters off.
        .encode = plan.encode,
        .ctx = plan.ctx,
    });

    const ok = rg.compile(graph);
    assert(ok);

    const command_buffer = objc.msg0(objc.Id, gpu.queue, gpu.sel_command_buffer);
    assert(command_buffer != null);
    rg.execute(graph, command_buffer);

    const t_end = clock.nowNanoseconds();
    assert(t_end >= t_start);
    return .{ .encode_ns = t_end - t_start, .command_buffer = command_buffer };
}

/// Read `GPUEndTime - GPUStartTime` (seconds, `f64`) off a completed
/// command buffer and convert to nanoseconds. Returns null when the
/// timestamps are unpopulated or non-increasing — the same guard
/// `gfx/gpu_timer.zig` uses (CLAUDE rule 11).
fn readGpuDurationNs(gpu: *const Gpu, command_buffer: objc.Id) ?u64 {
    assert(command_buffer != null);
    const gpu_start: f64 = objc.msg0(f64, command_buffer, gpu.sel_gpu_start);
    const gpu_end: f64 = objc.msg0(f64, command_buffer, gpu.sel_gpu_end);
    if (gpu_end > gpu_start) {
        return @intFromFloat((gpu_end - gpu_start) * 1_000_000_000.0);
    }
    return null;
}

// =============================================================================
// Sweep driver + printing
// =============================================================================

const Axis = enum { draw_calls, instances, triangles };

/// Optional pass/fail gate for the one representative in-budget step of
/// a sweep, fed to `bench/util.printRow` against a PLAN §6 target.
const Gate = struct {
    /// Step value at which to emit the gated row.
    at_value: u32,
    /// Gate the GPU number when true, the CPU-encode number when false.
    use_gpu: bool,
    target_median_ns: u64,
    target_p99_ns: u64,
    label: []const u8,
};

/// Run one axis sweep: for each value in `steps`, configure the
/// `StressContext`, time it, print a row, and flag the first cliff.
/// `noinline` per rule 14. Keeps the control flow (the step loop, the
/// cliff bookkeeping); the timing and geometry live in their own leaves.
noinline fn runSweep(
    gpu: *const Gpu,
    graph: *rg.Graph,
    base: StressContext,
    axis: Axis,
    small: *const buffers.StaticMesh,
    big: *const buffers.StaticMesh,
    steps: []const u32,
    gate: ?Gate,
    verdict: *bench_util.Verdict,
) void {
    assert(steps.len > 0);
    printSweepHeader(axis, small, big);

    const label = axisRowLabel(axis);
    var cliff: CliffTracker = .{};

    for (steps) |value| {
        var sc = base;
        applyStep(&sc, axis, value, small, big);
        const r = runStep(gpu, graph, .{ .encode = encodeStress, .ctx = @ptrCast(&sc), .use_depth = true });

        // The cliff is judged on GPU time when available, else CPU.
        const cost_ns = if (r.gpu_valid == ITERATIONS) r.gpu_median_ns else r.cpu_median_ns;
        const is_cliff = cliff.step(value, cost_ns);

        printStepRow(label, value, r, is_cliff);

        if (gate) |g| {
            if (value == g.at_value) emitGate(g, r, verdict);
        }
    }
    std.debug.print("\n", .{});
}

/// Run the overdraw sweep: composite `layers` identical fullscreen
/// translucent rectangles for each step, timing the production HUD PSO
/// (depth off). Separate from `runSweep` because it drives a different
/// PSO + binding layout with none of the opaque sweep's mesh inputs
/// (CLAUDE rule 5 — disjoint control flow, not a branchy union). Shares
/// the timing core (`runStep`) and the cliff bookkeeping (`CliffTracker`).
///
/// No PLAN §6 gate: there is no published per-layer fill budget, and the
/// whole-frame GPU budget is already gated by the triangle sweep. This
/// axis is exploratory — it finds the fill-rate knee ("the
/// cliff *is* the bottleneck"), like the ungated instance sweep.
noinline fn runOverdrawSweep(
    gpu: *const Gpu,
    graph: *rg.Graph,
    hud_pso: *const pipelines.HudPso,
    uniforms: *const shaders.HudUniforms,
    layer_pool: []const shaders.HudInstance,
    steps: []const u32,
) void {
    assert(steps.len > 0);
    assert(hud_pso.pipeline_state != null);
    printOverdrawHeader();

    var cliff: CliffTracker = .{};

    for (steps) |layers| {
        assert(layers > 0);
        assert(layers <= layer_pool.len);
        var oc: OverdrawContext = .{
            .pso = hud_pso,
            .uniforms = uniforms,
            .instances = layer_pool[0..layers],
        };
        const r = runStep(gpu, graph, .{ .encode = encodeOverdraw, .ctx = @ptrCast(&oc), .use_depth = false });

        const cost_ns = if (r.gpu_valid == ITERATIONS) r.gpu_median_ns else r.cpu_median_ns;
        const is_cliff = cliff.step(layers, cost_ns);

        printStepRow("layers", layers, r, is_cliff);
    }
    std.debug.print("\n", .{});
}

/// Apply one step value to the swept dimension, leaving the others at
/// their batch defaults. Centralises the per-axis state change so the
/// sweep loop holds no axis-specific branching (CLAUDE rule 5).
fn applyStep(
    sc: *StressContext,
    axis: Axis,
    value: u32,
    small: *const buffers.StaticMesh,
    big: *const buffers.StaticMesh,
) void {
    switch (axis) {
        .draw_calls => {
            bindMesh(sc, small);
            sc.draw_count = value;
            sc.instance_count = 1;
        },
        .instances => {
            bindMesh(sc, small);
            sc.draw_count = 1;
            sc.instance_count = value;
        },
        .triangles => {
            bindMesh(sc, big);
            // `value` is a triangle count; 3 indices per triangle.
            sc.index_count = value * 3;
            sc.draw_count = 1;
            sc.instance_count = 1;
            assert(sc.index_count <= big.index_count);
        },
    }
    assert(sc.index_count > 0);
    assert(sc.draw_count > 0);
    assert(sc.instance_count > 0);
}

/// Point a context's buffer handles + default index count at a mesh.
fn bindMesh(sc: *StressContext, m: *const buffers.StaticMesh) void {
    assert(m.vertex_buffer != null);
    assert(m.index_count > 0);
    sc.vertex_buffer = m.vertex_buffer;
    sc.ao_buffer = m.ao_buffer;
    sc.index_buffer = m.index_buffer;
    sc.index_count = m.index_count;
}

fn printSweepHeader(axis: Axis, small: *const buffers.StaticMesh, big: *const buffers.StaticMesh) void {
    const small_tris = small.index_count / 3;
    const big_tris = big.index_count / 3;
    switch (axis) {
        .draw_calls => std.debug.print(
            "=== draw-call sweep (mesh {d} tris, instances 1, {d}x{d}, PSO bound once) ===\n",
            .{ small_tris, WIDTH_PX, HEIGHT_PX },
        ),
        .instances => std.debug.print(
            "=== instance sweep (mesh {d} tris, 1 draw, {d}x{d}) ===\n",
            .{ small_tris, WIDTH_PX, HEIGHT_PX },
        ),
        .triangles => std.debug.print(
            "=== triangle sweep (1 draw, 1 instance, max {d} tris, {d}x{d}) ===\n",
            .{ big_tris, WIDTH_PX, HEIGHT_PX },
        ),
    }
}

fn printOverdrawHeader() void {
    std.debug.print(
        "=== overdraw sweep (fullscreen translucent layers, HUD blend PSO, no depth, 1 instanced draw, {d}x{d}) ===\n",
        .{ WIDTH_PX, HEIGHT_PX },
    );
}

/// The left-column label for an axis's per-step rows. Pulled out of
/// `printStepRow` so that row printer can serve both the axis sweeps and
/// the overdraw sweep (which passes its own "layers" literal).
fn axisRowLabel(axis: Axis) []const u8 {
    return switch (axis) {
        .draw_calls => "draws",
        .instances => "instances",
        .triangles => "tris",
    };
}

fn printStepRow(label: []const u8, value: u32, r: StepResult, is_cliff: bool) void {
    const cpu = fmtNs(r.cpu_median_ns);
    const cpu_p = fmtNs(r.cpu_p99_ns);
    const cliff = if (is_cliff) "  <- cliff" else "";

    if (r.gpu_valid == ITERATIONS) {
        const g = fmtNs(r.gpu_median_ns);
        const g_p = fmtNs(r.gpu_p99_ns);
        std.debug.print(
            "  {s:<10}{d:>6}   cpu-encode {d:>6.2} {s:<3} (p99 {d:>6.2} {s:<3})   gpu {d:>6.2} {s:<3} (p99 {d:>6.2} {s:<3}){s}\n",
            .{ label, value, cpu.value, cpu.unit, cpu_p.value, cpu_p.unit, g.value, g.unit, g_p.value, g_p.unit, cliff },
        );
    } else {
        std.debug.print(
            "  {s:<10}{d:>6}   cpu-encode {d:>6.2} {s:<3} (p99 {d:>6.2} {s:<3})   gpu n/a (timestamps unavailable){s}\n",
            .{ label, value, cpu.value, cpu.unit, cpu_p.value, cpu_p.unit, cliff },
        );
    }
}

/// Emit a `[PASS]`/`[FAIL]` row for the gated step against its PLAN §6
/// target. Skips the GPU gate (with a note) when timestamps were
/// unavailable, so a GPU-less CI runner reports "skipped" rather than a
/// spurious FAIL.
fn emitGate(g: Gate, r: StepResult, verdict: *bench_util.Verdict) void {
    if (g.use_gpu) {
        if (r.gpu_valid == ITERATIONS) {
            verdict.record(bench_util.printRow(g.label, r.gpu_median_ns, r.gpu_p99_ns, g.target_median_ns, g.target_p99_ns));
        } else {
            // No timestamps on this runner (e.g. a GPU-less CI box) —
            // report "skipped" and do NOT fold a verdict in, so a
            // missing counter set never spuriously fails `perf-gate`.
            std.debug.print("  {s:<32} gpu timestamps unavailable — gate skipped\n", .{g.label});
        }
    } else {
        verdict.record(bench_util.printRow(g.label, r.cpu_median_ns, r.cpu_p99_ns, g.target_median_ns, g.target_p99_ns));
    }
}

// =============================================================================
// Uniforms
// =============================================================================

/// Build the per-frame uniforms: a camera at +Z looking at the origin,
/// so the `[-1, 1]²` grid roughly fills the frustum. Lighting values
/// are the engine defaults — they don't affect timing, but a sane sun
/// keeps the (unread) output meaningful if someone captures it.
fn buildUniforms() shaders.FrameUniforms {
    const aspect: f32 = @as(f32, @floatFromInt(WIDTH_PX)) / @as(f32, @floatFromInt(HEIGHT_PX));
    const proj = math.Mat4.perspectiveRH_ZO(std.math.degreesToRadians(60.0), aspect, 0.1, 100.0);
    const view = math.Mat4.lookAtRH(
        math.Vec3.init(0.0, 0.0, 3.0),
        math.Vec3.zero,
        math.Vec3.y_axis,
    );
    return .{
        .view_proj = math.Mat4.mul(proj, view),
        .sun_dir = math.Vec4.init(-0.4, -0.8, -0.4, 0.0),
        .albedo = shaders.default_albedo,
        .params = math.Vec4.init(
            shaders.level_ambient,
            shaders.default_ao_strength,
            shaders.default_floor_scale,
            shaders.default_ceiling_glow,
        ),
        .sky = shaders.default_sky,
        .ground = shaders.default_ground,
    };
}

/// HUD uniforms for the overdraw pass: `viewport_size.xy` is the
/// drawable size the HUD vertex shader divides by to map the pixel-space
/// rect into NDC. `zw` is reserved (the HUD shader ignores it). A
/// fullscreen `(0,0,WIDTH,HEIGHT)` rect therefore maps to the whole
/// `[-1,1]` clip square.
fn buildOverdrawUniforms() shaders.HudUniforms {
    return .{ .viewport_size = math.Vec4.init(
        @floatFromInt(WIDTH_PX),
        @floatFromInt(HEIGHT_PX),
        0.0,
        0.0,
    ) };
}

/// Fill `pool` with identical fullscreen translucent `HudInstance`s —
/// the overdraw sweep slices the first N for an N-layer step. Each rect
/// covers the whole drawable in pixel space (top-left origin), so every
/// layer touches every pixel.
///
/// The colour is low-alpha and premultiplied to match the HUD blend
/// (`out = src + dst*(1 - src.a)`). Note timing is independent of the
/// alpha value: the blend ROP read-modify-writes the tile on every
/// layer regardless of how transparent it is — a translucent value just
/// keeps the (unread) output honest. Pure over the slice (CLAUDE rule
/// 20).
fn fillOverdrawInstances(pool: []shaders.HudInstance) void {
    assert(pool.len > 0);
    const fullscreen: shaders.HudInstance = .{
        .rect = math.Vec4.init(0.0, 0.0, @floatFromInt(WIDTH_PX), @floatFromInt(HEIGHT_PX)),
        .color = math.Vec4.init(0.04, 0.04, 0.05, 0.2),
    };
    for (pool) |*inst| inst.* = fullscreen;
}

// =============================================================================
// main
// =============================================================================

pub fn main(init: std.process.Init) !void {
    clock.init();

    var gpa_state: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len >= 2 and std.mem.eql(u8, args[1], "--field-lab")) {
        if (args.len > 3) return error.ExpectedOptionalCaptureDirectory;
        return runFields(gpa, init.io, if (args.len == 3) args[2] else null);
    }

    printHeader();

    var gpu: Gpu = undefined;
    gpuInitInPlace(&gpu, .{ .scale = 1, .readback = false });

    var pso: pipelines.OpaquePso = undefined;
    var hud_pso: pipelines.HudPso = undefined;
    try initPipelines(&gpu, &pso, &hud_pso);

    var small: buffers.StaticMesh = undefined;
    var big: buffers.StaticMesh = undefined;
    try uploadGrids(gpa, gpu.device, &small, &big);

    const uniforms = buildUniforms();

    // Overdraw layer pool: a fixed-cap stack array (CLAUDE rule 2 — no
    // per-step allocation) of identical fullscreen translucent rects.
    // The sweep slices the first N for an N-layer step and binds them in
    // one `setVertexBytes:` upload, so the pool never reaches the GPU as
    // a buffer.
    const overdraw_uniforms = buildOverdrawUniforms();
    var overdraw_layers: [OVERDRAW_MAX_LAYERS]shaders.HudInstance = undefined;
    fillOverdrawInstances(overdraw_layers[0..]);

    var graph: rg.Graph = undefined;
    rg.graphInitInPlace(&graph);

    const base: StressContext = .{
        .pso = &pso,
        .vertex_buffer = small.vertex_buffer,
        .ao_buffer = small.ao_buffer,
        .index_buffer = small.index_buffer,
        .uniforms = &uniforms,
        .index_count = small.index_count,
        .draw_count = 1,
        .instance_count = 1,
    };

    var verdict: bench_util.Verdict = .{};
    runGeometrySweeps(&gpu, &graph, base, &small, &big, &verdict);
    const overdraw_steps = [_]u32{ 1, 2, 4, 8, 16, 32, 64 };
    comptime assert(overdraw_steps[overdraw_steps.len - 1] == OVERDRAW_MAX_LAYERS);
    runOverdrawSweep(&gpu, &graph, &hud_pso, &overdraw_uniforms, overdraw_layers[0..], overdraw_steps[0..]);

    std.debug.print("done.\n", .{});

    // Exit non-zero if a gated row regressed. On the PASS path this
    // returns so the `defer gpa_state.deinit()` leak check still runs.
    verdict.exitOnFailure();
}

fn printHeader() void {
    std.debug.print("\n", .{});
    std.debug.print("frag render stress sweep — perf tier 3\n", .{});
    std.debug.print("optimisation:  {s}\n", .{@tagName(builtin.mode)});
    std.debug.print("render target: {d}x{d} offscreen (bgra8unorm_srgb + depth32float)\n", .{ WIDTH_PX, HEIGHT_PX });
    std.debug.print("MAX_DRAW_CALLS={d}  MAX_INSTANCES_PER_DRAW={d}  OVERDRAW_MAX_LAYERS={d}\n", .{ limits.MAX_DRAW_CALLS, limits.MAX_INSTANCES_PER_DRAW, OVERDRAW_MAX_LAYERS });
    std.debug.print("\n", .{});

    if (builtin.mode == .debug) {
        std.debug.print(
            "WARNING: running under Debug. Numbers will be 5-10x slower than ReleaseFast.\n" ++
                "Re-run with `zig build stress -Doptimize=ReleaseFast` for the budget gates.\n\n",
            .{},
        );
    }
}

fn initPipelines(gpu: *const Gpu, pso: *pipelines.OpaquePso, hud_pso: *pipelines.HudPso) !void {
    assert(gpu.device != null);
    // Opaque PSO — the production pipeline, built against our offscreen
    // attachment formats. Wrapped in its own pool inside the call.
    try pipelines.initInPlace(
        pso,
        gpu.device,
        metal_api.MTLPixelFormat.bgra8unorm_srgb,
        metal_api.MTLPixelFormat.depth32float,
        metal_api.MTLPixelFormat.invalid,
        1, // sample_count — no MSAA.
    );

    // HUD PSO — the production blend-enabled, depth-less pipeline the
    // overdraw sweep composites with. Same color format as the opaque
    // PSO so both render into our offscreen color target.
    try pipelines.hudInitInPlace(
        hud_pso,
        gpu.device,
        metal_api.MTLPixelFormat.bgra8unorm_srgb,
        metal_api.MTLPixelFormat.invalid,
        metal_api.MTLPixelFormat.invalid,
        1, // sample_count — no MSAA.
    );
}

/// The draw-call, instance and triangle sweeps, with their two gates.
fn runGeometrySweeps(
    gpu: *Gpu,
    graph: *rg.Graph,
    base: StressContext,
    small: *const buffers.StaticMesh,
    big: *const buffers.StaticMesh,
    verdict: *bench_util.Verdict,
) void {
    // Step lists, each capped at the matching limit (CLAUDE rule 4).
    const draw_steps = [_]u32{ 1, 2, 4, 8, 16, 32, 64, 128, 256 };
    const instance_steps = [_]u32{ 1, 4, 16, 64, 256, 1024, 4096 };
    const triangle_steps = [_]u32{ 2_000, 8_000, 16_000, 32_000, 64_000, 80_000, 96_000 };
    comptime {
        assert(draw_steps[draw_steps.len - 1] == limits.MAX_DRAW_CALLS);
        assert(instance_steps[instance_steps.len - 1] == limits.MAX_INSTANCES_PER_DRAW);
    }

    // Gates tie the in-budget step to PLAN §6:
    //   * draw calls 128 (mid of the 50-150 band) → CPU render
    //     submission < 0.5 ms / < 1 ms.
    //   * triangles 80k (top of the 30k-80k band) → GPU per frame
    //     < 2 ms / < 4 ms.
    // perf tier 5: fold the two gated rows (CPU-encode @128 draws,
    // GPU @80k tris) into one verdict and exit non-zero on regression
    // so `zig build perf-gate` fails the build.

    runSweep(gpu, graph, base, .draw_calls, small, big, draw_steps[0..], .{
        .at_value = 128,
        .use_gpu = false,
        .target_median_ns = 500_000,
        .target_p99_ns = 1_000_000,
        .label = "CPU render submission @128 draws",
    }, verdict);
    runSweep(gpu, graph, base, .instances, small, big, instance_steps[0..], null, verdict);
    runSweep(gpu, graph, base, .triangles, small, big, triangle_steps[0..], .{
        .at_value = 80_000,
        .use_gpu = true,
        .target_median_ns = 2_000_000,
        .target_p99_ns = 4_000_000,
        .label = "GPU per frame @80k tris",
    }, verdict);
}

/// Allocate, fill, and upload the small + large grids. The CPU-side
/// arrays are freed after upload — `gfx_buffers.initInPlace` copies into
/// `MTLBuffer`s (it does not retain the slices). Resource alloc/free is
/// newline-grouped per CLAUDE rule 22.
fn uploadGrids(
    gpa: std.mem.Allocator,
    device: objc.Id,
    small: *buffers.StaticMesh,
    big: *buffers.StaticMesh,
) !void {
    assert(device != null);

    const big_vc = gridVertexCount(BIG_CELLS_X, BIG_CELLS_Y);
    const big_ic = gridIndexCount(BIG_CELLS_X, BIG_CELLS_Y);
    assert(big_vc <= limits.MAX_VERTICES_TOTAL);
    assert(big_ic <= limits.MAX_INDICES_TOTAL);

    try uploadOneGrid(gpa, device, small, SMALL_CELLS_X, SMALL_CELLS_Y);
    try uploadOneGrid(gpa, device, big, BIG_CELLS_X, BIG_CELLS_Y);
}

fn uploadOneGrid(
    gpa: std.mem.Allocator,
    device: objc.Id,
    out: *buffers.StaticMesh,
    cells_x: u32,
    cells_y: u32,
) !void {
    const vc = gridVertexCount(cells_x, cells_y);
    const ic = gridIndexCount(cells_x, cells_y);

    const vertices = try gpa.alloc(mesh.Vertex, vc);
    defer gpa.free(vertices);
    const indices = try gpa.alloc(u32, ic);
    defer gpa.free(indices);
    const ao = try gpa.alloc(f32, vc);
    defer gpa.free(ao);

    buildGrid(vertices, indices, ao, cells_x, cells_y);
    buffers.initInPlace(out, device, vertices, indices, ao);
}

// Field lab: the same view, light, depth state and timer on every path.
const field_source = shaders.opaque_common ++ shaders.opaque_light ++ std.fmt.comptimePrint(
    "\n#define RAY_STEPS {d}\n#define EYE float3({d}, {d}, {d})\n",
    .{ limits.FIELD_RAY_STEPS, field.eye.x(), field.eye.y(), field.eye.z() },
) ++ @embedFile("bench/field.metal");

fn runFields(gpa: std.mem.Allocator, io: std.Io, output: ?[]const u8) !void {
    const directory = if (output) |path| try std.Io.Dir.cwd().openDir(io, path, .{}) else null;
    defer if (directory) |dir| dir.close(io);

    const scene = try gpa.create(field.Scene);
    defer gpa.destroy(scene);

    const tree = try gpa.create(accel.Bvh);
    defer gpa.destroy(tree);

    var uniforms = buildUniforms();
    const projection = math.Mat4.perspectiveRH_ZO(std.math.degreesToRadians(60.0), 16.0 / 9.0, 0.1, 100);
    const view = math.Mat4.lookAtRH(field.eye, field.eye.add(math.Vec3.y_axis), math.Vec3.z_axis);
    uniforms.view_proj = math.Mat4.mul(projection, view);
    uniforms.sun_dir = math.Vec4.init(-0.36, 0.48, -0.8, 0);
    for ([_]u32{ 1, 2 }) |scale| {
        var gpu: Gpu = undefined;
        gpuInitInPlace(&gpu, .{ .scale = scale, .readback = true });
        defer for ([_]objc.Id{ gpu.depth_texture, gpu.color_texture, gpu.queue, gpu.device }) |handle| {
            objc.msg0(void, handle, objc.sel("release"));
        };
        assert(gpu.width * 9 == gpu.height * 16);
        assert(gpu.device != null);
        std.debug.print("\nField lab {s} {d}x{d}, triangles, {d} warmup + {d} samples\n", .{ @tagName(builtin.mode), gpu.width, gpu.height, WARMUP, ITERATIONS });

        const reference = try gpa.alloc([4]u8, gpu.width * gpu.height);
        defer gpa.free(reference);

        const candidate = try gpa.alloc([4]u8, reference.len);
        defer gpa.free(candidate);

        for ([_]field.Mode{ .manual, .extracted, .direct }) |mode| {
            try measureField(&gpu, scene, &uniforms, mode, tree);
            const pixels = if (mode == .manual) reference else candidate;
            readField(&gpu, pixels);
            if (directory) |dir| {
                var name: [64]u8 = undefined;
                const path = try std.fmt.bufPrint(&name, "{s}-{d}x{d}.bgra", .{ @tagName(mode), gpu.width, gpu.height });
                try dir.writeFile(io, .{ .sub_path = path, .data = std.mem.sliceAsBytes(pixels) });
            }
            if (mode != .manual) try compareField(reference, candidate);
        }
    }
}

fn measureField(gpu: *const Gpu, scene: *field.Scene, uniforms: *const shaders.FrameUniforms, mode: field.Mode, tree: *accel.Bvh) !void {
    assert(gpu.device != null);
    assert(gpu.color_texture != null);
    var graph: rg.Graph = undefined;
    rg.graphInitInPlace(&graph);
    var pso: pipelines.OpaquePso = undefined;
    const source = if (mode == .direct) field_source else shaders.opaque_msl;
    try pipelines.initOpaqueSource(&pso, gpu.device, .bgra8unorm_srgb, .depth32float, .invalid, 1, .{
        .msl = source,
        .vertex = shaders.opaque_vertex_fn_name,
        .fragment = shaders.opaque_fragment_fn_name,
        .tron_fragment = null,
    });
    defer for ([_]objc.Id{ pso.pipeline_state, pso.depth_stencil, pso.library }) |handle| {
        objc.msg0(void, handle, objc.sel("release"));
    };

    var context = StressContext{
        .pso = &pso,
        .uniforms = uniforms,
        .draw_count = 1,
        .instance_count = 1,
        .index_count = 3,
        .vertex_buffer = null,
        .ao_buffer = null,
        .index_buffer = null,
    };
    // The direct shader still needs an authoritative surface for hitscan.
    // Build it independently so no run inherits another run's geometry.
    const collision_mode: field.Mode = if (mode == .direct) .extracted else mode;
    var samples: [ITERATIONS]Sample = undefined;
    for (&samples) |*elapsed| {
        const start = clock.nowNanoseconds();
        scene.build(collision_mode);
        elapsed.* = clock.nowNanoseconds() - start;
    }
    accel.buildFromMesh(tree, scene.vertices[0..scene.vertex_count], scene.indices[0..scene.index_count]);
    if (mode != .direct) {
        const ambient: [4 * limits.FIELD_MAX_QUADS]f32 = @splat(1);
        var uploaded: buffers.StaticMesh = undefined;
        buffers.initInPlace(&uploaded, gpu.device, scene.vertices[0..scene.vertex_count], scene.indices[0..scene.index_count], ambient[0..scene.vertex_count]);
        bindMesh(&context, &uploaded);
        std.debug.print("  {s} median geometry {d} ns, {d} bytes uploaded\n", .{ @tagName(mode), bench_util.medianAndP99(&samples).median, buffers.bytesUploaded(&uploaded) });
    }
    defer if (mode != .direct) {
        for ([_]objc.Id{ context.vertex_buffer, context.ao_buffer, context.index_buffer }) |handle| objc.msg0(void, handle, objc.sel("release"));
    };
    const plan = FramePlan{ .encode = if (mode == .direct) encodeField else encodeStress, .ctx = &context, .use_depth = true };
    const result = runStep(gpu, &graph, plan);
    printStepRow(@tagName(mode), @divExact(context.index_count, 3), result, false);
    if (result.gpu_valid != ITERATIONS) return error.MissingGpuTime;
    try checkDepth(gpu, &graph, &plan, tree, &uniforms.view_proj);
}

// One extra untimed draw keeps the depth store and readback out of the benchmark.
fn checkDepth(gpu: *const Gpu, graph: *rg.Graph, plan: *const FramePlan, tree: *const accel.Bvh, matrix: *const math.Mat4) !void {
    assert(plan.use_depth);
    assert(tree.tri_count > 0);
    const pool = cocoa.pushAutoreleasePool();
    defer cocoa.popAutoreleasePool(pool);

    const stride: c_ulong = gpu.width * @sizeOf(f32);
    const size = stride * gpu.height;
    const buffer = objc.msg(objc.Id, gpu.device, objc.sel("newBufferWithLength:options:"), .{
        size, @as(c_ulong, @backingInt(metal_api.MTLResourceOptions.storage_mode_shared)),
    }) orelse return error.NoDepthBuffer;
    defer objc.msg0(void, buffer, objc.sel("release"));

    var capture = plan.*;
    capture.save_depth = true;
    const command = encodeOneFrame(gpu, graph, capture).command_buffer;
    const blit = objc.msg0(objc.Id, command, objc.sel("blitCommandEncoder")) orelse return error.NoBlitEncoder;
    const Triple = extern struct { x: c_ulong, y: c_ulong, z: c_ulong };
    const zero: c_ulong = 0;
    objc.msg(void, blit, objc.sel("copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:toBuffer:destinationOffset:destinationBytesPerRow:destinationBytesPerImage:"), .{
        gpu.depth_texture, zero, zero, Triple{ .x = 0, .y = 0, .z = 0 }, Triple{ .x = gpu.width, .y = gpu.height, .z = 1 }, buffer, zero, stride, size,
    });
    objc.msg0(void, blit, objc.sel("endEncoding"));
    objc.msg0(void, command, gpu.sel_commit);
    objc.msg0(void, command, gpu.sel_wait);
    if (objc.msg0(objc.Id, command, objc.sel("error")) != null) return error.DepthCopyFailed;
    const depth = objc.msg0([*]const f32, buffer, objc.sel("contents"));
    try field.compareDepth(tree, matrix, depth[0 .. gpu.width * gpu.height], gpu.width);
}

fn encodeField(encoder: objc.Id, ctx: ?*const anyopaque) void {
    assert(encoder != null);
    assert(ctx != null);
    const context: *const StressContext = @ptrCast(@alignCast(ctx.?));
    objc.msg(void, encoder, objc.sel("setRenderPipelineState:"), .{context.pso.pipeline_state});
    objc.msg(void, encoder, objc.sel("setDepthStencilState:"), .{context.pso.depth_stencil});
    const binding = .{ context.uniforms, @as(c_ulong, @sizeOf(shaders.FrameUniforms)), @as(c_ulong, 2) };
    objc.msg(void, encoder, objc.sel("setVertexBytes:length:atIndex:"), binding);
    objc.msg(void, encoder, objc.sel("setFragmentBytes:length:atIndex:"), binding);
    objc.msg(void, encoder, objc.sel("drawPrimitives:vertexStart:vertexCount:"), .{
        @as(c_ulong, @backingInt(metal_api.MTLPrimitiveType.triangle)), @as(c_ulong, 0), @as(c_ulong, 3),
    });
}

fn readField(gpu: *const Gpu, pixels: [][4]u8) void {
    assert(pixels.len == gpu.width * gpu.height);
    assert(gpu.color_texture != null);
    const Region = extern struct { origin: [3]c_ulong, size: [3]c_ulong };
    const region = Region{ .origin = .{ 0, 0, 0 }, .size = .{ gpu.width, gpu.height, 1 } };
    objc.msg(void, gpu.color_texture, objc.sel("getBytes:bytesPerRow:fromRegion:mipmapLevel:"), .{
        pixels.ptr, @as(c_ulong, 4 * gpu.width), region, @as(c_ulong, 0),
    });
}

// Ignore small lighting differences from facet normals. Catch empty
// draws and gross camera or geometry drift independently of GPU timing.
fn compareField(reference: []const [4]u8, candidate: []const [4]u8) !void {
    assert(reference.len > 0);
    assert(reference.len == candidate.len);
    var changed: u32 = 0;
    var bright: u32 = 0;
    for (reference, candidate) |a, b| {
        if (a[1] > 100) bright += 1;
        for (0..3) |channel| {
            if (@abs(@as(i16, a[channel]) - b[channel]) > 16) {
                changed += 1;
                break;
            }
        }
    }
    std.debug.print("  {d}/{d} pixels differ from manual by >16 in any RGB channel\n", .{ changed, reference.len });
    if (bright < reference.len / 10 or changed > reference.len / 100) return error.FieldImageMismatch;
}

test {
    _ = field;
}

// =============================================================================
// Tests (pure helpers only — the Metal path needs a device + frameworks)
// =============================================================================

const testing = std.testing;

test "gridVertexCount / gridIndexCount: a 2x2 grid is 9 verts, 8 tris" {
    try testing.expectEqual(@as(u32, 9), gridVertexCount(2, 2)); // (2+1)*(2+1).
    try testing.expectEqual(@as(u32, 24), gridIndexCount(2, 2)); // 8 tris * 3 indices.
}

test "buildGrid fills exactly, spans [-1,1], and references only real verts" {
    var vertices: [9]mesh.Vertex = undefined;
    var indices: [24]u32 = undefined;
    var ao: [9]f32 = undefined;
    buildGrid(vertices[0..], indices[0..], ao[0..], 2, 2);

    // Corner span: first vertex at (-1,-1), last at (+1,+1).
    try testing.expectEqual(@as(f32, -1.0), vertices[0].position.x());
    try testing.expectEqual(@as(f32, -1.0), vertices[0].position.y());
    try testing.expectEqual(@as(f32, 1.0), vertices[8].position.x());
    try testing.expectEqual(@as(f32, 1.0), vertices[8].position.y());

    // Every index is in range, every AO is 1.0.
    for (indices) |ix| try testing.expect(ix < 9);
    for (ao) |a| try testing.expectEqual(@as(f32, 1.0), a);
}

test "isCliff flags the 256-draw example but not the 128 step" {
    // 64->128: count 2x, time 0.4->0.9 ms = 2.25x < 3.0x threshold.
    try testing.expect(!isCliff(64, 400_000, 128, 900_000));
    // 128->256: count 2x, time 0.9->2.8 ms = 3.11x > 3.0x threshold.
    try testing.expect(isCliff(128, 900_000, 256, 2_800_000));
}

test "isCliff: no baseline (prev_ns 0) is never a cliff" {
    try testing.expect(!isCliff(1, 0, 2, 1_000_000));
}

test "CliffTracker latches on the first cliff and stays quiet after" {
    // Methodology: replay a sweep whose cost grows ~linearly until one
    // superlinear jump, then keeps climbing. Only the first jump should
    // report true — later steps past the knee must stay quiet so the
    // output flags one cliff, not a cascade.
    var cliff: CliffTracker = .{};
    try testing.expect(!cliff.step(64, 400_000)); // First step: no baseline.
    try testing.expect(!cliff.step(128, 900_000)); // 2.25x < 3.0x threshold.
    try testing.expect(cliff.step(256, 2_800_000)); // 3.11x > threshold: cliff.
    // Still climbing superlinearly, but the tracker has already latched.
    try testing.expect(!cliff.step(512, 9_000_000));
}

test "fillOverdrawInstances writes a fullscreen rect into every slot" {
    var pool: [OVERDRAW_MAX_LAYERS]shaders.HudInstance = undefined;
    fillOverdrawInstances(pool[0..]);
    const w: f32 = @floatFromInt(WIDTH_PX);
    const h: f32 = @floatFromInt(HEIGHT_PX);
    for (pool) |inst| {
        // rect = (x, y, width, height) covering the whole drawable.
        try testing.expectEqual(@as(f32, 0.0), inst.rect.x());
        try testing.expectEqual(@as(f32, 0.0), inst.rect.y());
        try testing.expectEqual(w, inst.rect.z());
        try testing.expectEqual(h, inst.rect.w());
        // Translucent so layers composite (alpha in (0, 1)).
        try testing.expect(inst.color.w() > 0.0);
        try testing.expect(inst.color.w() < 1.0);
    }
}
