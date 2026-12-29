//! Tiny render graph -- Phase 6.2.
//!
//! `Graph` is a fixed-cap ordered list of `PassDesc`s. Each pass
//! describes its color + (optional) depth attachment, viewport,
//! cull/winding state, and a single encode callback that does the
//! actual `setRenderPipelineState:` / draw work.
//!
//! `compile()` validates the graph (no null attachments, format
//! consistency, count caps). `execute()` walks the array and gives each
//! run of passes that draw over the same attachments one render command
//! encoder. Per pass it sets viewport + cull + winding and calls the
//! encode callback. Sharing matters: every encoder boundary writes the
//! whole image out of tile memory and reads it back.
//!
//! Why this is "tiny"
//! ------------------
//! Real render graphs (Frostbite, FrameGraph, RenderGraph) handle:
//!   * resource lifetime (transient textures, aliasing)
//!   * automatic barrier insertion
//!   * pass culling when outputs are unused
//!   * compute / blit / accel-structure passes alongside render
//!
//! frag does *none* of that yet:
//!   * Every attachment is an externally-owned `MTLTexture` (the
//!     drawable color, the engine-owned depth) -- no aliasing.
//!   * Apple Silicon's Metal driver inserts memory barriers between
//!     sequential render passes against the same texture
//!     automatically; we never need explicit barriers.
//!   * We always execute every declared pass; in v1 the graph is
//!     "opaque, then HUD" and pruning the HUD is a Phase 7 concern.
//!   * Compute / blit not used.
//!
//! What this file *does* buy us:
//!   * One declarative place that describes "what passes run this
//!     frame", instead of imperative scattered calls in `frame.zig`.
//!   * A natural extension point for Phase 6.3's shadow cascade
//!     (one extra pass with a different color/depth attachment) and
//!     Phase 7's decals/FX/viewmodel passes.
//!   * One pass through the pass list at execute-time = one
//!     well-instrumentable hot path for a future GPU-side timing
//!     pass.
//!
//! Allocation discipline
//! ---------------------
//! `Graph` is a value type (~5 KiB at MAX_PASSES_PER_FRAME=32). The
//! engine owns it inline. `addPass` is the only mutator; `execute`
//! is read-only. `MTLRenderPassDescriptor.renderPassDescriptor`
//! returns autoreleased -- the per-frame autorelease pool in
//! `engine.runOneFrame` drains them.

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");
const gpu_counters = @import("gpu_counters.zig");
const metal_api = @import("../platform/metal_api.zig");
const objc = @import("../platform/objc.zig");

// =============================================================================
// Pass description
// =============================================================================

/// Color attachment 0 spec. The render graph supports exactly one
/// color attachment per pass in v1; multi-target rendering (MRT) is
/// a Phase 7 concern (deferred shading is out of scope for v1's
/// box-map renderer).
pub const ColorAction = struct {
    /// Backing `MTLTexture`. Required (non-null).
    texture: objc.Id,
    /// Where the samples of a multisampled `texture` are averaged into, which
    /// `store` must then ask for. Null for a plain texture.
    resolve: objc.Id,
    /// What to do with the existing contents at pass start.
    load: metal_api.MTLLoadAction,
    /// What to do with the new contents at pass end.
    store: metal_api.MTLStoreAction,
    /// Clear value -- only consulted when `load == .clear`.
    clear: metal_api.MTLClearColor,
};

/// Depth attachment spec. Optional; passes that don't read or write
/// depth (the HUD, post-process passes) leave this null.
pub const DepthAction = struct {
    texture: objc.Id,
    load: metal_api.MTLLoadAction,
    store: metal_api.MTLStoreAction,
    /// Clear depth in `[0, 1]` -- only consulted when `load == .clear`.
    /// Metal Z-clip is `[0, 1]` (RH, ZO); 1.0 means "everything is at
    /// the far plane", the canonical clear-to-far value.
    clear_value: f32,
    /// Colour attachment 1: a copy of depth that later passes in the same
    /// encoder can read. Starts at 0 and is never kept. Null for none.
    surface: objc.Id,
};

/// User-supplied per-pass encoding callback. Called with a freshly-
/// created render command encoder; the callback issues
/// `setRenderPipelineState:` + draw calls. The render graph wraps
/// the callback in a `pushDebugGroup:` / `popDebugGroup` pair using
/// the pass `name` so Xcode GPU captures show one group per pass.
///
/// `ctx` is whatever the pass attached when calling `addPass`. The
/// callback casts it to its expected type. Zig has no closures, so
/// this is the standard "userdata pointer" pattern.
pub const EncodeFn = *const fn (encoder: objc.Id, ctx: ?*const anyopaque) void;

/// One declared pass. Fields ordered most-important-first per CLAUDE
/// rule 9 (struct field ordering).
pub const PassDesc = struct {
    /// Short debug label. Surfaces in Xcode's GPU capture as the
    /// render-pass name and as the encoder's `pushDebugGroup:` label.
    /// Stored as a slice into static memory; the graph never copies.
    name: [:0]const u8,
    /// Required color attachment (index 0).
    color: ColorAction,
    /// Optional depth attachment.
    depth: ?DepthAction,
    /// Pixel-space viewport. `znear=0.0`, `zfar=1.0` for v1 (all our
    /// projections target the standard `[0, 1]` Z-clip range).
    viewport: metal_api.MTLViewport,
    /// Backface culling. `.back` for opaque, `.none` for HUD/FX.
    cull_mode: metal_api.MTLCullMode,
    /// Winding order interpretation. The geom generators emit CCW.
    front_facing: metal_api.MTLWinding,
    /// Optional GPU-timing id (perf tier 1b). When non-null,
    /// `executeOne` decorates this pass's render-pass descriptor with
    /// stage-boundary timestamp samples (`gfx/gpu_counters.zig`) tagged
    /// with this id, and `telemetry/pass_stats.zig` folds the resolved
    /// duration into the matching per-pass window. `null` means "don't
    /// time this pass" — spelled out at every call site, like `depth`,
    /// rather than defaulted (CLAUDE rule 19). Must be
    /// `< limits.MAX_TIMED_PASSES` when set.
    timing_id: ?u32,
    /// Encode callback + user pointer. Both must be non-null.
    encode: EncodeFn,
    ctx: ?*const anyopaque,
};

// =============================================================================
// Graph
// =============================================================================

/// Fixed-cap ordered pass list. Sized by `limits.MAX_PASSES_PER_FRAME`
/// (= 32 in v1). At ~152 B per `PassDesc` this is ~4.9 KiB inline,
/// which is fine to put on the engine struct directly. CLAUDE rule
/// 14 doesn't apply -- we're well under the 50 KiB threshold.
pub const Graph = struct {
    passes: [limits.MAX_PASSES_PER_FRAME]PassDesc,
    pass_count: u32,
};

/// Initialise an empty graph. Out-pointer per CLAUDE rule 13.
pub fn graphInitInPlace(self: *Graph) void {
    self.pass_count = 0;
    // We deliberately don't zero the `passes` array -- `addPass`
    // overwrites every field of `passes[pass_count]` before bumping
    // the count, so any stale bits are unreachable.
}

/// Reset the graph for the next frame. The pass list is rebuilt
/// every frame (the textures change as the drawable rotates), so
/// `reset` simply zeroes the count. Called at the top of
/// `gfx_frame.encodeAndPresent` before any `addPass`.
pub fn reset(self: *Graph) void {
    self.pass_count = 0;
}

/// Append one pass. Asserts the cap. CLAUDE rule 4 -- hitting the
/// cap is a code-review event, not a runtime degradation.
pub fn addPass(self: *Graph, desc: PassDesc) void {
    assert(self.pass_count < limits.MAX_PASSES_PER_FRAME);
    assert(desc.color.texture != null);
    assert(desc.viewport.width > 0);
    assert(desc.viewport.height > 0);
    assert(desc.viewport.zfar >= desc.viewport.znear);
    // `desc.encode` is a non-optional fn pointer; type system
    // already proves non-null. We can't assert against `undefined`
    // -- it's UB by definition.
    if (desc.depth) |d| assert(d.texture != null);
    assert((desc.color.resolve != null) == (desc.color.store == .multisample_resolve));
    // A timing id is an index into the per-pass window arrays; reject an
    // out-of-range id at insert time (CLAUDE rule 4 / 11) rather than
    // letting it smash `pass_stats.windows` off-thread later.
    if (desc.timing_id) |id| assert(id < limits.MAX_TIMED_PASSES);

    self.passes[self.pass_count] = desc;
    self.pass_count += 1;
}

/// Validate the graph after all `addPass` calls. Returns `false` if
/// the graph is in a state that would crash Metal validation at
/// execute time. This is a defensive layer on top of `addPass`'s
/// per-pass assertions -- it catches *cross-pass* invariants too.
///
/// What we check:
///   * `pass_count > 0` -- empty graphs aren't useful.
///   * Each pass's invariants hold (re-asserted; redundant with
///     `addPass` in Debug, but `ReleaseFast` strips those).
///   * No pass uses a depth attachment that is the same texture as
///     its color attachment (that's a Metal validation error).
///
/// What we don't check (yet):
///   * Format compatibility between attachments and the pass's PSO
///     (the PSO is opaque to the graph -- the encode callback owns
///     the pipeline binding). Phase 6.3 will revisit if needed.
pub fn compile(self: *const Graph) bool {
    if (self.pass_count == 0) return false;
    var i: u32 = 0;
    while (i < self.pass_count) : (i += 1) {
        const p = &self.passes[i];
        if (p.color.texture == null) return false;
        if (p.depth) |d| {
            if (d.texture == null) return false;
            if (d.texture == p.color.texture) return false;
        }
    }
    return true;
}

/// Execute every pass against `command_buffer`, one encoder per run of
/// passes that `continues` allows to share. The graph does not commit
/// or present; that's the caller's job.
///
/// `noinline` per CLAUDE rule 14: the function pulls in selectors
/// and intermediate ObjC handles for every pass; inlining would
/// bloat `gfx_frame.encodeAndPresent`'s frame.
pub noinline fn execute(self: *const Graph, command_buffer: objc.Id) void {
    assert(command_buffer != null);
    assert(self.pass_count > 0);

    const passes = self.passes[0..self.pass_count];
    var first: usize = 0;
    // Bounded: every run holds at least one pass.
    while (first < passes.len) {
        var end = first + 1;
        while (end < passes.len and continues(&passes[end - 1], &passes[end])) end += 1;
        executeRun(passes[first..end], command_buffer);
        first = end;
    }
}

// =============================================================================
// Internals
// =============================================================================

/// Whether `next` only draws over what `previous` left in the same
/// attachments, so both can stay in tile memory under one encoder.
fn continues(previous: *const PassDesc, next: *const PassDesc) bool {
    assert(previous.color.texture != null);
    assert(next.color.texture != null);
    if (next.color.texture != previous.color.texture) return false;
    if (next.color.resolve != previous.color.resolve) return false;
    if (next.color.load != .load) return false;
    const target = next.depth orelse return previous.depth == null;
    const shared = previous.depth orelse return false;
    return target.texture == shared.texture and target.surface == shared.surface and target.load == .load;
}

/// The first pass decides what the attachments start with and the last
/// decides what is kept. A timed run reports under its first pass's id.
fn executeRun(passes: []const PassDesc, command_buffer: objc.Id) void {
    assert(passes.len > 0);
    assert(command_buffer != null);
    const pass = &passes[0];
    const last = &passes[passes.len - 1];

    // 1. Build the render-pass descriptor. Autoreleased -- drained by
    //    the per-frame pool in `engine.runOneFrame`.
    var merged = pass.*;
    merged.color.store = last.color.store;
    if (merged.depth) |*depth| depth.store = last.depth.?.store;
    const desc = makeRenderPassDescriptor(&merged);
    assert(desc != null);

    // 1b. perf tier 1b: if this pass is timed, decorate the descriptor
    //    with stage-boundary timestamp samples *before* the encoder is
    //    created -- the sample-buffer attachment lives on the descriptor,
    //    not the encoder. No-op when GPU counters are unsupported.
    if (pass.timing_id) |id| gpu_counters.configureDescriptor(desc, id);

    // 2. Create the encoder.
    const encoder: objc.Id = objc.msg(
        objc.Id,
        command_buffer,
        objc.sel("renderCommandEncoderWithDescriptor:"),
        .{desc},
    );
    assert(encoder != null);

    for (passes) |*each| encodePass(each, encoder);
    objc.msg0(void, encoder, objc.sel("endEncoding"));
    if (pass.color.resolve) |image| shrink(image, command_buffer);
}

/// Fill in the smaller copies of an image that has any, for a later pass that
/// blurs it. A drawable has none.
fn shrink(image: objc.Id, command_buffer: objc.Id) void {
    assert(image != null);
    assert(command_buffer != null);
    if (objc.msg0(c_ulong, image, objc.sel("mipmapLevelCount")) == 1) return;

    const encoder = objc.msg0(objc.Id, command_buffer, objc.sel("blitCommandEncoder"));
    assert(encoder != null);
    defer objc.msg0(void, encoder, objc.sel("endEncoding"));

    objc.msg(void, encoder, objc.sel("generateMipmapsForTexture:"), .{image});
}

fn encodePass(pass: *const PassDesc, encoder: objc.Id) void {
    assert(encoder != null);
    assert(pass.viewport.width > 0);

    // 3. Push a debug group named after the pass. Visible in Xcode's
    //    GPU capture timeline; cheap on Apple Silicon.
    const ns_string_cls = objc.cls("NSString");
    const ns_name: objc.Id = objc.msg(
        objc.Id,
        ns_string_cls,
        objc.sel("stringWithUTF8String:"),
        .{@as([*:0]const u8, pass.name.ptr)},
    );
    if (ns_name != null) {
        objc.msg(void, encoder, objc.sel("pushDebugGroup:"), .{ns_name});
    }

    // 4. Viewport + cull + winding. Set for every pass because passes
    //    that share an encoder need different states.
    objc.msg(void, encoder, objc.sel("setViewport:"), .{pass.viewport});
    objc.msg(void, encoder, objc.sel("setCullMode:"), .{
        @as(c_ulong, @backingInt(pass.cull_mode)),
    });
    objc.msg(void, encoder, objc.sel("setFrontFacingWinding:"), .{
        @as(c_ulong, @backingInt(pass.front_facing)),
    });

    // 5. Hand off to the user's encode callback.
    pass.encode(encoder, pass.ctx);

    // 6. Pop debug group.
    if (ns_name != null) {
        objc.msg0(void, encoder, objc.sel("popDebugGroup"));
    }
}

fn makeRenderPassDescriptor(pass: *const PassDesc) objc.Id {
    const desc_cls = objc.cls("MTLRenderPassDescriptor");
    const desc: objc.Id = objc.msg0(
        objc.Id,
        desc_cls,
        objc.sel("renderPassDescriptor"),
    );
    assert(desc != null);

    // Color attachment 0.
    const color_attachments: objc.Id = objc.msg0(
        objc.Id,
        desc,
        objc.sel("colorAttachments"),
    );
    assert(color_attachments != null);
    const color: objc.Id = objc.msg(
        objc.Id,
        color_attachments,
        objc.sel("objectAtIndexedSubscript:"),
        .{@as(c_ulong, 0)},
    );
    assert(color != null);

    objc.msg(void, color, objc.sel("setTexture:"), .{pass.color.texture});
    objc.msg(void, color, objc.sel("setResolveTexture:"), .{pass.color.resolve});
    objc.msg(void, color, objc.sel("setLoadAction:"), .{
        @as(c_ulong, @backingInt(pass.color.load)),
    });
    objc.msg(void, color, objc.sel("setStoreAction:"), .{
        @as(c_ulong, @backingInt(pass.color.store)),
    });
    objc.msg(void, color, objc.sel("setClearColor:"), .{pass.color.clear});

    // Depth attachment, if present.
    if (pass.depth) |d| {
        const depth_attachment: objc.Id = objc.msg0(
            objc.Id,
            desc,
            objc.sel("depthAttachment"),
        );
        assert(depth_attachment != null);
        objc.msg(void, depth_attachment, objc.sel("setTexture:"), .{d.texture});
        objc.msg(void, depth_attachment, objc.sel("setLoadAction:"), .{
            @as(c_ulong, @backingInt(d.load)),
        });
        objc.msg(void, depth_attachment, objc.sel("setStoreAction:"), .{
            @as(c_ulong, @backingInt(d.store)),
        });
        objc.msg(void, depth_attachment, objc.sel("setClearDepth:"), .{
            @as(f64, d.clear_value),
        });
        if (d.surface != null) {
            attachSurface(color_attachments, d.surface);
            objc.msg(void, desc, objc.sel("setTileWidth:"), .{@as(c_ulong, limits.TILE_WIDTH)});
            objc.msg(void, desc, objc.sel("setTileHeight:"), .{@as(c_ulong, limits.TILE_HEIGHT)});
            objc.msg(void, desc, objc.sel("setThreadgroupMemoryLength:"), .{@as(c_ulong, limits.TILE_DEPTH_BYTES)});
        }
    }

    return desc;
}

fn attachSurface(color_attachments: objc.Id, texture: objc.Id) void {
    assert(color_attachments != null);
    assert(texture != null);
    const surface = objc.msg(objc.Id, color_attachments, objc.sel("objectAtIndexedSubscript:"), .{@as(c_ulong, 1)});
    objc.msg(void, surface, objc.sel("setTexture:"), .{texture});
    objc.msg(void, surface, objc.sel("setLoadAction:"), .{@as(c_ulong, @backingInt(metal_api.MTLLoadAction.clear))});
    objc.msg(void, surface, objc.sel("setStoreAction:"), .{@as(c_ulong, @backingInt(metal_api.MTLStoreAction.dont_care))});
    objc.msg(void, surface, objc.sel("setClearColor:"), .{metal_api.MTLClearColor.init(0, 0, 0, 0)});
}

// =============================================================================
// Tests
// =============================================================================
//
// Pure CPU tests -- no Metal device required. We exercise the
// graph's bookkeeping (`addPass` → `pass_count`, `compile` →
// validation), not the `execute` path (which needs live ObjC
// receivers).

const testing = std.testing;

fn fakeEncode(_: objc.Id, _: ?*const anyopaque) void {}

test "graphInitInPlace produces an empty graph" {
    var g: Graph = undefined;
    graphInitInPlace(&g);
    try testing.expectEqual(@as(u32, 0), g.pass_count);
}

test "addPass bumps the count and stores the description" {
    var g: Graph = undefined;
    graphInitInPlace(&g);

    // Construct a pass with a non-null bogus texture pointer. We
    // never dereference it -- the graph only stores the address.
    var bogus_tex: u8 = 0;
    const tex: objc.Id = @ptrCast(&bogus_tex);

    addPass(&g, .{
        .name = "test_pass",
        .color = .{
            .resolve = null,
            .texture = tex,
            .load = .clear,
            .store = .store,
            .clear = .{ .red = 0, .green = 0, .blue = 0, .alpha = 1 },
        },
        .depth = null,
        .viewport = .{ .x = 0, .y = 0, .width = 100, .height = 100, .znear = 0.0, .zfar = 1.0 },
        .cull_mode = .back,
        .front_facing = .counter_clockwise,
        .timing_id = null,
        .encode = fakeEncode,
        .ctx = null,
    });

    try testing.expectEqual(@as(u32, 1), g.pass_count);
    try testing.expectEqualStrings("test_pass", g.passes[0].name);
    try testing.expect(g.passes[0].depth == null);
}

test "compile rejects an empty graph" {
    var g: Graph = undefined;
    graphInitInPlace(&g);
    try testing.expect(!compile(&g));
}

test "compile accepts a single well-formed pass" {
    var g: Graph = undefined;
    graphInitInPlace(&g);

    var bogus_tex: u8 = 0;
    const tex: objc.Id = @ptrCast(&bogus_tex);

    addPass(&g, .{
        .name = "ok",
        .color = .{
            .resolve = null,
            .texture = tex,
            .load = .clear,
            .store = .store,
            .clear = .{ .red = 0, .green = 0, .blue = 0, .alpha = 1 },
        },
        .depth = null,
        .viewport = .{ .x = 0, .y = 0, .width = 100, .height = 100, .znear = 0.0, .zfar = 1.0 },
        .cull_mode = .back,
        .front_facing = .counter_clockwise,
        .timing_id = null,
        .encode = fakeEncode,
        .ctx = null,
    });
    try testing.expect(compile(&g));
}

test "compile rejects a depth attachment that aliases the color attachment" {
    // Same texture as both color and depth would fail Metal
    // validation at execute time. Catching it here means the test
    // surfaces the error at static-analysis time, not on a screen
    // full of black with a stderr message.
    var g: Graph = undefined;
    graphInitInPlace(&g);

    var bogus_tex: u8 = 0;
    const tex: objc.Id = @ptrCast(&bogus_tex);

    addPass(&g, .{
        .name = "bad_alias",
        .color = .{
            .resolve = null,
            .texture = tex,
            .load = .clear,
            .store = .store,
            .clear = .{ .red = 0, .green = 0, .blue = 0, .alpha = 1 },
        },
        .depth = .{
            .texture = tex,
            .load = .clear,
            .store = .dont_care,
            .clear_value = 1.0,
            .surface = null,
        },
        .viewport = .{ .x = 0, .y = 0, .width = 100, .height = 100, .znear = 0.0, .zfar = 1.0 },
        .cull_mode = .back,
        .front_facing = .counter_clockwise,
        .timing_id = null,
        .encode = fakeEncode,
        .ctx = null,
    });
    try testing.expect(!compile(&g));
}

test "reset zeroes the count without touching the slots" {
    var g: Graph = undefined;
    graphInitInPlace(&g);

    var bogus_tex: u8 = 0;
    const tex: objc.Id = @ptrCast(&bogus_tex);
    addPass(&g, .{
        .name = "first",
        .color = .{
            .resolve = null,
            .texture = tex,
            .load = .clear,
            .store = .store,
            .clear = .{ .red = 0, .green = 0, .blue = 0, .alpha = 1 },
        },
        .depth = null,
        .viewport = .{ .x = 0, .y = 0, .width = 100, .height = 100, .znear = 0.0, .zfar = 1.0 },
        .cull_mode = .back,
        .front_facing = .counter_clockwise,
        .timing_id = null,
        .encode = fakeEncode,
        .ctx = null,
    });
    try testing.expectEqual(@as(u32, 1), g.pass_count);

    reset(&g);
    try testing.expectEqual(@as(u32, 0), g.pass_count);
}

test "passes share an encoder only when they draw over the same attachments" {
    // Sharing across a clear or a different target would lose or misplace
    // a pass; not sharing across the game's passes would lose the depth
    // image, which never leaves tile memory.
    var pixels: [3]u8 = undefined;
    const scene = PassDesc{
        .name = "scene",
        .color = .{ .resolve = null, .texture = @ptrCast(&pixels[0]), .load = .clear, .store = .store, .clear = .{ .red = 0, .green = 0, .blue = 0, .alpha = 1 } },
        .depth = .{ .texture = @ptrCast(&pixels[1]), .load = .clear, .store = .store, .clear_value = 1, .surface = null },
        .viewport = .{ .x = 0, .y = 0, .width = 100, .height = 100, .znear = 0, .zfar = 1 },
        .cull_mode = .back,
        .front_facing = .counter_clockwise,
        .timing_id = null,
        .encode = fakeEncode,
        .ctx = null,
    };
    var overlay = scene;
    overlay.color.load = .load;
    overlay.depth.?.load = .load;
    try testing.expect(continues(&scene, &overlay));
    try testing.expect(!continues(&overlay, &scene));

    var other = overlay;
    other.color.texture = @ptrCast(&pixels[2]);
    try testing.expect(!continues(&scene, &other));
    other = overlay;
    other.depth.?.load = .clear;
    try testing.expect(!continues(&scene, &other));
    other.depth = null;
    try testing.expect(!continues(&scene, &other));
}
