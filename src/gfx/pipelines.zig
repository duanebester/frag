//! Pipeline state objects -- Phase 6.1.
//!
//! `OpaquePso` bundles the four runtime objects that together describe
//! the static-lit opaque draw call:
//!
//!   1. `library`           -- compiled MSL `MTLLibrary`
//!   2. `pipeline_state`    -- `MTLRenderPipelineState` (immutable)
//!   3. `depth_stencil`     -- `MTLDepthStencilState`   (immutable)
//!   4. `vertex_fn`/`fragment_fn` -- `MTLFunction` handles
//!
//! In Phase 6.1 the engine owns exactly one of these (one PSO, one
//! draw). Phase 6.2's render graph will accumulate one PSO per pass;
//! Phase 7 will add decals/FX/HUD/viewmodel PSOs. The shape of this
//! struct doesn't change -- just the count.
//!
//! Why every PSO state is spelled out (CLAUDE rule 19)
//! ---------------------------------------------------
//! Apple's Metal defaults are sensible for *2D UI* (no depth, no
//! cull, alpha blend on). For an FPS renderer every default is
//! wrong: we want depth on, back-face cull on, no blend. Instead of
//! relying on `MTLRenderPipelineDescriptor` defaults we set every
//! field explicitly so a future Apple SDK update can't silently
//! break our render path.
//!
//! What gets `release()`d, what doesn't
//! ------------------------------------
//! * `library`, `vertex_fn`, `fragment_fn`, the `MTLRenderPipelineDescriptor`,
//!   and the `MTLDepthStencilDescriptor` are released after the PSO
//!   is built -- the pipeline state retains everything it needs.
//! * `pipeline_state` and `depth_stencil` are held for the engine's
//!   lifetime; process exit releases them via the runtime.
//!
//! Init-time autorelease pool
//! --------------------------
//! `[NSString stringWithUTF8String:]` returns autoreleased instances.
//! NSApp installs a main pool when it starts (the app delegate gets
//! one at the top of the run loop), but `Engine.initInPlace` runs
//! *before* the run loop, so we push our own short-lived pool around
//! the PSO build. This is a one-shot at startup.

const std = @import("std");
const assert = std.debug.assert;

const cocoa = @import("../platform/cocoa.zig");
const metal_api = @import("../platform/metal_api.zig");
const objc = @import("../platform/objc.zig");
const shaders = @import("shaders.zig");

// =============================================================================
// OpaquePso
// =============================================================================

/// Compiled Metal pipeline + depth-stencil state for the static-lit
/// opaque pass. Bundled together because both must be bound on the
/// encoder before the draw call -- splitting them risks the engine
/// loop binding one and forgetting the other.
pub const OpaquePso = struct {
    /// Compiled `MTLLibrary`. Held so re-querying functions in a
    /// future hot-reload path is a single message send. Released by
    /// `deinit` (today: never, until we add hot reload).
    library: objc.Id,
    /// `MTLRenderPipelineState` -- the immutable, validated, complete
    /// pipeline. Bind via `setRenderPipelineState:` on the encoder.
    pipeline_state: objc.Id,
    /// `MTLDepthStencilState` -- holds depth-write + compare config.
    /// Bind via `setDepthStencilState:` on the encoder. Required for
    /// any pass with a depth attachment.
    depth_stencil: objc.Id,
    /// PSO build time in nanoseconds, for the startup banner.
    build_ns: u64,
};

// =============================================================================
// HudPso (Phase 6.2)
// =============================================================================

/// Compiled pipeline state for the HUD pass. Same shape as
/// `OpaquePso` but with three configuration deltas:
///
///   1. **No depth attachment.** HUD draws on top of the opaque
///      pass output and writes only color. The PSO declares
///      `depth_attachment_pixel_format = invalid` so binding a depth
///      texture in the render-pass descriptor would fail validation.
///   2. **Alpha blending on.** Source-over (premultiplied) alpha:
///      `out = src * 1 + dst * (1 - src.a)`. The HUD producer can
///      emit transparent backgrounds and translucent overlays.
///   3. **No `depth_stencil` field.** The encoder still needs a
///      `MTLDepthStencilState` *if* the render pass has a depth
///      attachment, but the HUD pass has none -- so we never bind
///      one. Field omitted to make that obvious at every call site.
pub const HudPso = struct {
    library: objc.Id,
    pipeline_state: objc.Id,
    /// PSO build time in nanoseconds, for the startup banner.
    build_ns: u64,
};

// =============================================================================
// FxPso (Phase 7 Pass 7.4)
// =============================================================================

/// Compiled pipeline state for the peer-capsule pass (Pass 7.7).
/// Same configuration as `OpaquePso` (depth on, depth-write on,
/// no blending, back-face cull on the encoder, CCW winding) but
/// shares the FX pass's color attachment via load=.load so the
/// peer pass doesn't clear the level geometry the opaque pass
/// just drew. The peer pass writes color **and** depth so the FX
/// pass that follows can occlude tracers behind peer capsules.
///
/// Why a separate PSO from `OpaquePso`: the shader code is
/// different (instanced + per-instance yaw rotation + tint),
/// which means a different MSL library + different vertex/fragment
/// function names. The depth-stencil state is identical, but the
/// MSL library binding is what forces the split.
pub const PeerPso = struct {
    library: objc.Id,
    pipeline_state: objc.Id,
    /// Same `less + write on` state as the opaque pass; held
    /// separately so a future blend-mode-only delta wouldn't have
    /// to fork it again.
    depth_stencil: objc.Id,
    /// PSO build time in nanoseconds, for the startup banner.
    build_ns: u64,
};

/// Compiled pipeline state for the FX pass (decals, tracers,
/// muzzle flashes). Configuration deltas vs. `OpaquePso` /
/// `HudPso`:
///
///   1. **Depth attachment present, depth read on, write off.** The
///      FX pass shares the opaque pass's depth buffer (load=.load)
///      so a tracer streak passing behind a wall is correctly
///      occluded. Depth write is *off* so a tracer doesn't punch
///      a hole in the depth for any future post-process pass
///      reading depth.
///   2. **Source-over premultiplied alpha blending on**, identical
///      to the HUD PSO. Decal hole rgb is dark with low alpha,
///      tracer rgb is bright with high alpha; both compose
///      correctly under `(src.rgb + dst.rgb * (1 - src.a))`.
///   3. **Cull mode is set on the encoder, not the PSO.** A future
///      pass that wants single-sided FX (e.g. a particle system
///      with normals) can flip the encoder's cullMode without
///      touching the PSO.
pub const FxPso = struct {
    library: objc.Id,
    pipeline_state: objc.Id,
    /// `MTLDepthStencilState` configured with `less + write off` so
    /// the FX pass tests against the opaque pass's depth without
    /// modifying it.
    depth_stencil: objc.Id,
    /// PSO build time in nanoseconds, for the startup banner.
    build_ns: u64,
};

// =============================================================================
// Errors
// =============================================================================

pub const PsoError = error{
    /// `newLibraryWithSource:options:error:` returned nil. The MSL
    /// did not compile -- usually a syntax error in `shaders.zig`.
    /// Inspect stderr for the `localizedDescription` we emit.
    MslCompileFailed,
    /// `newFunctionWithName:` returned nil for an entry point that
    /// `shaders.zig` named -- the MSL compiled but an entry point
    /// disappeared (typo in `shaders.zig` constants).
    EntryPointNotFound,
    /// `newRenderPipelineStateWithDescriptor:error:` returned nil.
    /// The pipeline descriptor is invalid (mismatched pixel formats,
    /// missing function, etc.). Inspect stderr.
    PipelineCreationFailed,
    /// `newDepthStencilStateWithDescriptor:` returned nil. Should be
    /// unreachable on Apple Silicon -- the depth-stencil descriptor
    /// is dead simple.
    DepthStencilCreationFailed,
};

// =============================================================================
// Public API
// =============================================================================

/// Compile MSL, build the pipeline state and depth-stencil state,
/// and write the result into `self`. Out-pointer per CLAUDE rule 13.
/// `noinline` per CLAUDE rule 14 -- the function touches a couple of
/// hundred bytes of selector caches and intermediate ObjC handles.
///
/// `color_format`/`depth_format` are the formats of the final render
/// pass attachments, *not* layer settings. Phase 6.1 uses
/// `bgra8unorm_srgb` (matches the layer) and `depth32float`.
///
/// `build_ns` is left zero. The caller wraps the call in their own
/// `clock.nowNanoseconds()` and writes the delta to `self.build_ns`
/// for the startup banner. Keeping the timing concern outside this
/// module avoids an upward import into `core/clock.zig` and lets the
/// caller batch timing across multiple PSO builds (Phase 7).
pub noinline fn initInPlace(
    self: *OpaquePso,
    device: objc.Id,
    color_format: metal_api.MTLPixelFormat,
    depth_format: metal_api.MTLPixelFormat,
    sample_count: u32,
) PsoError!void {
    assert(device != null);
    assert(sample_count >= 1);

    // Wrap PSO build in our own autorelease pool: NSStrings created
    // via `stringWithUTF8String:` are autoreleased and would otherwise
    // leak into the main pool (which doesn't drain until the first
    // event-pump iteration). One-shot at init -- not a hot path.
    const pool = cocoa.pushAutoreleasePool();
    defer cocoa.popAutoreleasePool(pool);

    self.library = try compileLibrary(device, shaders.opaque_msl);
    errdefer release(self.library);

    const vertex_fn = try newFunction(self.library, shaders.opaque_vertex_fn_name);
    defer release(vertex_fn);

    const fragment_fn = try newFunction(self.library, shaders.opaque_fragment_fn_name);
    defer release(fragment_fn);

    self.pipeline_state = try buildPipelineState(
        device,
        vertex_fn,
        fragment_fn,
        color_format,
        depth_format,
        sample_count,
    );
    errdefer release(self.pipeline_state);

    self.depth_stencil = try buildDepthStencilState(device);
    errdefer release(self.depth_stencil);

    self.build_ns = 0;
}

/// Compile MSL, build the HUD pipeline state, and write the result
/// into `self`. Mirrors `OpaquePso.initInPlace` but produces a PSO
/// configured for blended overlay drawing -- see `HudPso` for the
/// configuration deltas.
///
/// `color_format` matches the opaque pass's color attachment (the
/// HUD writes into the same drawable). The HUD has no depth
/// attachment, so no `depth_format` parameter.
pub noinline fn hudInitInPlace(
    self: *HudPso,
    device: objc.Id,
    color_format: metal_api.MTLPixelFormat,
    sample_count: u32,
) PsoError!void {
    assert(device != null);
    assert(sample_count >= 1);

    const pool = cocoa.pushAutoreleasePool();
    defer cocoa.popAutoreleasePool(pool);

    self.library = try compileLibrary(device, shaders.hud_msl);
    errdefer release(self.library);

    const vertex_fn = try newFunction(self.library, shaders.hud_vertex_fn_name);
    defer release(vertex_fn);

    const fragment_fn = try newFunction(self.library, shaders.hud_fragment_fn_name);
    defer release(fragment_fn);

    self.pipeline_state = try buildHudPipelineState(
        device,
        vertex_fn,
        fragment_fn,
        color_format,
        sample_count,
    );
    errdefer release(self.pipeline_state);

    self.build_ns = 0;
}

/// Compile MSL, build the FX pipeline state + depth-stencil state,
/// and write the result into `self`. Mirrors `OpaquePso.initInPlace`
/// but uses `shaders.fx_msl` and configures depth read-only +
/// alpha blend. See `FxPso` for the configuration deltas.
///
/// `color_format` and `depth_format` match the opaque pass; the FX
/// pass shares both attachments with opaque (loads, doesn't clear).
pub noinline fn peerInitInPlace(
    self: *PeerPso,
    device: objc.Id,
    color_format: metal_api.MTLPixelFormat,
    depth_format: metal_api.MTLPixelFormat,
    sample_count: u32,
) PsoError!void {
    assert(device != null);
    assert(sample_count >= 1);

    const pool = cocoa.pushAutoreleasePool();
    defer cocoa.popAutoreleasePool(pool);

    self.library = try compileLibrary(device, shaders.peer_msl);
    errdefer release(self.library);

    const vertex_fn = try newFunction(self.library, shaders.peer_vertex_fn_name);
    defer release(vertex_fn);

    const fragment_fn = try newFunction(self.library, shaders.peer_fragment_fn_name);
    defer release(fragment_fn);

    // Reuses `buildPipelineState` (the opaque builder): same
    // blending-off, depth-write-on, all-channels-write
    // configuration. The peer pass's encoder configures cull mode
    // + winding at draw time, identical to how the opaque pass
    // works. CLAUDE rule 10 — don't duplicate the descriptor build.
    self.pipeline_state = try buildPipelineState(
        device,
        vertex_fn,
        fragment_fn,
        color_format,
        depth_format,
        sample_count,
    );
    errdefer release(self.pipeline_state);

    // Same `less + write-on` state the opaque pass uses. We build
    // it twice (once for opaque, once for peer) rather than
    // sharing a handle so a future blend/depth-mode delta on
    // either pass doesn't accidentally affect the other. CLAUDE
    // rule 22 — paired allocation.
    self.depth_stencil = try buildDepthStencilState(device);
    errdefer release(self.depth_stencil);

    self.build_ns = 0;
}

pub noinline fn fxInitInPlace(
    self: *FxPso,
    device: objc.Id,
    color_format: metal_api.MTLPixelFormat,
    depth_format: metal_api.MTLPixelFormat,
    sample_count: u32,
) PsoError!void {
    assert(device != null);
    assert(sample_count >= 1);

    const pool = cocoa.pushAutoreleasePool();
    defer cocoa.popAutoreleasePool(pool);

    self.library = try compileLibrary(device, shaders.fx_msl);
    errdefer release(self.library);

    const vertex_fn = try newFunction(self.library, shaders.fx_vertex_fn_name);
    defer release(vertex_fn);

    const fragment_fn = try newFunction(self.library, shaders.fx_fragment_fn_name);
    defer release(fragment_fn);

    self.pipeline_state = try buildFxPipelineState(
        device,
        vertex_fn,
        fragment_fn,
        color_format,
        depth_format,
        sample_count,
    );
    errdefer release(self.pipeline_state);

    self.depth_stencil = try buildFxDepthStencilState(device);
    errdefer release(self.depth_stencil);

    self.build_ns = 0;
}

// =============================================================================
// Internals -- library + function
// =============================================================================

fn compileLibrary(device: objc.Id, msl: [:0]const u8) PsoError!objc.Id {
    assert(device != null);
    assert(msl.len > 0);

    // Wrap the MSL in an NSString.
    const ns_string_cls = objc.cls("NSString");
    const string_with_utf8 = objc.sel("stringWithUTF8String:");
    const ns_msl: objc.Id = objc.msg(objc.Id, ns_string_cls, string_with_utf8, .{
        @as([*:0]const u8, msl.ptr),
    });
    assert(ns_msl != null);

    // Compile. The `error:` out-parameter receives an `NSError*` on
    // failure; we localise + log it so the dev sees the actual MSL
    // diagnostic, not just a generic "compile failed".
    var ns_error: objc.Id = null;
    const new_lib = objc.sel("newLibraryWithSource:options:error:");
    const library: objc.Id = objc.msg(objc.Id, device, new_lib, .{
        ns_msl,
        @as(?*anyopaque, null),
        &ns_error,
    });
    if (library == null) {
        logNsError("MSL compile", ns_error);
        return PsoError.MslCompileFailed;
    }
    return library;
}

fn newFunction(library: objc.Id, name: [:0]const u8) PsoError!objc.Id {
    assert(library != null);
    assert(name.len > 0);

    const ns_string_cls = objc.cls("NSString");
    const string_with_utf8 = objc.sel("stringWithUTF8String:");
    const ns_name: objc.Id = objc.msg(objc.Id, ns_string_cls, string_with_utf8, .{
        @as([*:0]const u8, name.ptr),
    });
    assert(ns_name != null);

    const new_function_with_name = objc.sel("newFunctionWithName:");
    const function: objc.Id = objc.msg(objc.Id, library, new_function_with_name, .{ns_name});
    if (function == null) {
        std.debug.print(
            "[gfx.pipelines] entry point '{s}' not found in compiled library\n",
            .{name},
        );
        return PsoError.EntryPointNotFound;
    }
    return function;
}

// =============================================================================
// Internals -- pipeline state
// =============================================================================

fn buildPipelineState(
    device: objc.Id,
    vertex_fn: objc.Id,
    fragment_fn: objc.Id,
    color_format: metal_api.MTLPixelFormat,
    depth_format: metal_api.MTLPixelFormat,
    sample_count: u32,
) PsoError!objc.Id {
    assert(device != null);
    assert(vertex_fn != null);
    assert(fragment_fn != null);

    // Allocate + init the descriptor. We `release` it at the end of
    // the function -- the pipeline state retains the parts it needs.
    const desc_cls = objc.cls("MTLRenderPipelineDescriptor");
    const alloc_sel = objc.sel("alloc");
    const init_sel = objc.sel("init");
    const allocated: objc.Id = objc.msg0(objc.Id, desc_cls, alloc_sel);
    assert(allocated != null);
    const desc: objc.Id = objc.msg0(objc.Id, allocated, init_sel);
    assert(desc != null);
    defer release(desc);

    // Vertex + fragment functions.
    const set_vertex_fn = objc.sel("setVertexFunction:");
    objc.msg(void, desc, set_vertex_fn, .{vertex_fn});

    const set_fragment_fn = objc.sel("setFragmentFunction:");
    objc.msg(void, desc, set_fragment_fn, .{fragment_fn});

    // Sample count -- 1 = no MSAA. Phase 6.3 may upgrade to 4x.
    const set_sample_count = objc.sel("setSampleCount:");
    objc.msg(void, desc, set_sample_count, .{@as(c_ulong, sample_count)});

    // Color attachment 0 -- bgra8unorm_srgb, no blending, all channels
    // written. Spelling out every state per CLAUDE rule 19.
    const color_attachments_sel = objc.sel("colorAttachments");
    const attachments: objc.Id = objc.msg0(objc.Id, desc, color_attachments_sel);
    assert(attachments != null);

    const subscript_sel = objc.sel("objectAtIndexedSubscript:");
    const attach0: objc.Id = objc.msg(objc.Id, attachments, subscript_sel, .{@as(c_ulong, 0)});
    assert(attach0 != null);

    const set_pixel_format = objc.sel("setPixelFormat:");
    objc.msg(void, attach0, set_pixel_format, .{@as(c_ulong, @intFromEnum(color_format))});

    const set_blending_enabled = objc.sel("setBlendingEnabled:");
    objc.msg(void, attach0, set_blending_enabled, .{@as(bool, false)});

    // Even with blending disabled, set the factors explicitly so a
    // future flip of `setBlendingEnabled:` to true doesn't pick up
    // surprise defaults. CLAUDE rule 19.
    const one: c_ulong = @intFromEnum(metal_api.MTLBlendFactor.one);
    const zero: c_ulong = @intFromEnum(metal_api.MTLBlendFactor.zero);
    objc.msg(void, attach0, objc.sel("setSourceRGBBlendFactor:"), .{one});
    objc.msg(void, attach0, objc.sel("setDestinationRGBBlendFactor:"), .{zero});
    objc.msg(void, attach0, objc.sel("setSourceAlphaBlendFactor:"), .{one});
    objc.msg(void, attach0, objc.sel("setDestinationAlphaBlendFactor:"), .{zero});

    const set_write_mask = objc.sel("setWriteMask:");
    objc.msg(void, attach0, set_write_mask, .{
        @as(c_ulong, @intFromEnum(metal_api.MTLColorWriteMask.all)),
    });

    // Depth attachment format -- the PSO declares which depth format
    // it can be used with. The actual depth texture is bound at draw
    // time on the render-pass descriptor.
    const set_depth_attachment_format = objc.sel("setDepthAttachmentPixelFormat:");
    objc.msg(void, desc, set_depth_attachment_format, .{
        @as(c_ulong, @intFromEnum(depth_format)),
    });

    // We don't use stencil. Set it to invalid explicitly so the PSO
    // doesn't declare compatibility with a stencil format we haven't
    // wired up.
    const set_stencil_attachment_format = objc.sel("setStencilAttachmentPixelFormat:");
    objc.msg(void, desc, set_stencil_attachment_format, .{
        @as(c_ulong, @intFromEnum(metal_api.MTLPixelFormat.invalid)),
    });

    // Build the pipeline state. The `error:` out-param mirrors
    // `compileLibrary` -- localise on failure for the dev's sanity.
    var ns_error: objc.Id = null;
    const new_psos = objc.sel("newRenderPipelineStateWithDescriptor:error:");
    const pso: objc.Id = objc.msg(objc.Id, device, new_psos, .{ desc, &ns_error });
    if (pso == null) {
        logNsError("pipeline state", ns_error);
        return PsoError.PipelineCreationFailed;
    }
    return pso;
}

// =============================================================================
// Internals -- HUD pipeline state
// =============================================================================

/// HUD-specific pipeline build. The deltas vs. `buildPipelineState`:
///   * No depth attachment (`depth_attachment_pixel_format = invalid`).
///   * Alpha blending enabled, source-over premultiplied.
///   * No cull mode set on the PSO -- the encoder sets `cullMode:none`
///     at draw time so HUD quads aren't backface-culled regardless of
///     winding.
fn buildHudPipelineState(
    device: objc.Id,
    vertex_fn: objc.Id,
    fragment_fn: objc.Id,
    color_format: metal_api.MTLPixelFormat,
    sample_count: u32,
) PsoError!objc.Id {
    assert(device != null);
    assert(vertex_fn != null);
    assert(fragment_fn != null);

    const desc_cls = objc.cls("MTLRenderPipelineDescriptor");
    const allocated: objc.Id = objc.msg0(objc.Id, desc_cls, objc.sel("alloc"));
    assert(allocated != null);
    const desc: objc.Id = objc.msg0(objc.Id, allocated, objc.sel("init"));
    assert(desc != null);
    defer release(desc);

    objc.msg(void, desc, objc.sel("setVertexFunction:"), .{vertex_fn});
    objc.msg(void, desc, objc.sel("setFragmentFunction:"), .{fragment_fn});
    objc.msg(void, desc, objc.sel("setSampleCount:"), .{@as(c_ulong, sample_count)});

    // Color attachment 0 with source-over premultiplied alpha.
    const attachments: objc.Id = objc.msg0(objc.Id, desc, objc.sel("colorAttachments"));
    assert(attachments != null);
    const attach0: objc.Id = objc.msg(
        objc.Id,
        attachments,
        objc.sel("objectAtIndexedSubscript:"),
        .{@as(c_ulong, 0)},
    );
    assert(attach0 != null);

    objc.msg(void, attach0, objc.sel("setPixelFormat:"), .{
        @as(c_ulong, @intFromEnum(color_format)),
    });

    // Blending on. Source-over premultiplied:
    //   out.rgb = src.rgb * 1 + dst.rgb * (1 - src.a)
    //   out.a   = src.a   * 1 + dst.a   * (1 - src.a)
    // Producers should pre-multiply alpha; straight-alpha producers
    // can either pre-multiply themselves or accept the slight color
    // shift on translucent overlays. CLAUDE rule 19 -- spell out
    // every blend factor instead of relying on Apple's defaults.
    objc.msg(void, attach0, objc.sel("setBlendingEnabled:"), .{@as(bool, true)});

    const one: c_ulong = @intFromEnum(metal_api.MTLBlendFactor.one);
    const inv_src_alpha: c_ulong = @intFromEnum(
        metal_api.MTLBlendFactor.one_minus_source_alpha,
    );

    objc.msg(void, attach0, objc.sel("setSourceRGBBlendFactor:"), .{one});
    objc.msg(void, attach0, objc.sel("setDestinationRGBBlendFactor:"), .{inv_src_alpha});
    objc.msg(void, attach0, objc.sel("setSourceAlphaBlendFactor:"), .{one});
    objc.msg(void, attach0, objc.sel("setDestinationAlphaBlendFactor:"), .{inv_src_alpha});

    objc.msg(void, attach0, objc.sel("setWriteMask:"), .{
        @as(c_ulong, @intFromEnum(metal_api.MTLColorWriteMask.all)),
    });

    // No depth + no stencil. CLAUDE rule 19 -- spell out the absence.
    objc.msg(void, desc, objc.sel("setDepthAttachmentPixelFormat:"), .{
        @as(c_ulong, @intFromEnum(metal_api.MTLPixelFormat.invalid)),
    });
    objc.msg(void, desc, objc.sel("setStencilAttachmentPixelFormat:"), .{
        @as(c_ulong, @intFromEnum(metal_api.MTLPixelFormat.invalid)),
    });

    var ns_error: objc.Id = null;
    const pso: objc.Id = objc.msg(
        objc.Id,
        device,
        objc.sel("newRenderPipelineStateWithDescriptor:error:"),
        .{ desc, &ns_error },
    );
    if (pso == null) {
        logNsError("hud pipeline state", ns_error);
        return PsoError.PipelineCreationFailed;
    }
    return pso;
}

// =============================================================================
// Internals -- FX pipeline state
// =============================================================================

/// FX-specific pipeline build. The deltas vs. `buildPipelineState`:
///   * Depth attachment present (read), but the depth-stencil state
///     bound at draw time disables writes.
///   * Alpha blending enabled, source-over premultiplied (same as
///     HUD).
fn buildFxPipelineState(
    device: objc.Id,
    vertex_fn: objc.Id,
    fragment_fn: objc.Id,
    color_format: metal_api.MTLPixelFormat,
    depth_format: metal_api.MTLPixelFormat,
    sample_count: u32,
) PsoError!objc.Id {
    assert(device != null);
    assert(vertex_fn != null);
    assert(fragment_fn != null);

    const desc_cls = objc.cls("MTLRenderPipelineDescriptor");
    const allocated: objc.Id = objc.msg0(objc.Id, desc_cls, objc.sel("alloc"));
    assert(allocated != null);
    const desc: objc.Id = objc.msg0(objc.Id, allocated, objc.sel("init"));
    assert(desc != null);
    defer release(desc);

    objc.msg(void, desc, objc.sel("setVertexFunction:"), .{vertex_fn});
    objc.msg(void, desc, objc.sel("setFragmentFunction:"), .{fragment_fn});
    objc.msg(void, desc, objc.sel("setSampleCount:"), .{@as(c_ulong, sample_count)});

    // Color attachment 0 with source-over premultiplied alpha.
    const attachments: objc.Id = objc.msg0(objc.Id, desc, objc.sel("colorAttachments"));
    assert(attachments != null);
    const attach0: objc.Id = objc.msg(
        objc.Id,
        attachments,
        objc.sel("objectAtIndexedSubscript:"),
        .{@as(c_ulong, 0)},
    );
    assert(attach0 != null);

    objc.msg(void, attach0, objc.sel("setPixelFormat:"), .{
        @as(c_ulong, @intFromEnum(color_format)),
    });

    // Source-over premultiplied alpha. CLAUDE rule 19 — spell out
    // every blend factor.
    objc.msg(void, attach0, objc.sel("setBlendingEnabled:"), .{@as(bool, true)});

    const one: c_ulong = @intFromEnum(metal_api.MTLBlendFactor.one);
    const inv_src_alpha: c_ulong = @intFromEnum(
        metal_api.MTLBlendFactor.one_minus_source_alpha,
    );

    objc.msg(void, attach0, objc.sel("setSourceRGBBlendFactor:"), .{one});
    objc.msg(void, attach0, objc.sel("setDestinationRGBBlendFactor:"), .{inv_src_alpha});
    objc.msg(void, attach0, objc.sel("setSourceAlphaBlendFactor:"), .{one});
    objc.msg(void, attach0, objc.sel("setDestinationAlphaBlendFactor:"), .{inv_src_alpha});

    objc.msg(void, attach0, objc.sel("setWriteMask:"), .{
        @as(c_ulong, @intFromEnum(metal_api.MTLColorWriteMask.all)),
    });

    // Depth attachment matches opaque; we *will* test against it.
    objc.msg(void, desc, objc.sel("setDepthAttachmentPixelFormat:"), .{
        @as(c_ulong, @intFromEnum(depth_format)),
    });
    objc.msg(void, desc, objc.sel("setStencilAttachmentPixelFormat:"), .{
        @as(c_ulong, @intFromEnum(metal_api.MTLPixelFormat.invalid)),
    });

    var ns_error: objc.Id = null;
    const pso: objc.Id = objc.msg(
        objc.Id,
        device,
        objc.sel("newRenderPipelineStateWithDescriptor:error:"),
        .{ desc, &ns_error },
    );
    if (pso == null) {
        logNsError("fx pipeline state", ns_error);
        return PsoError.PipelineCreationFailed;
    }
    return pso;
}

/// FX-specific depth-stencil state: same `less` compare as opaque
/// (so a tracer behind a wall is correctly occluded), but with
/// `setDepthWriteEnabled:false` so the FX pass doesn't disturb the
/// depth buffer for any future depth-reading pass. Effectively a
/// "depth-test only" state.
fn buildFxDepthStencilState(device: objc.Id) PsoError!objc.Id {
    assert(device != null);

    const desc_cls = objc.cls("MTLDepthStencilDescriptor");
    const allocated: objc.Id = objc.msg0(objc.Id, desc_cls, objc.sel("alloc"));
    assert(allocated != null);
    const desc: objc.Id = objc.msg0(objc.Id, allocated, objc.sel("init"));
    assert(desc != null);
    defer release(desc);

    // Compare: less. A decal at the wall surface (slightly nudged
    // toward the camera by `FX_DECAL_DEPTH_BIAS_M`) passes; a
    // tracer behind a wall fails.
    objc.msg(void, desc, objc.sel("setDepthCompareFunction:"), .{
        @as(c_ulong, @intFromEnum(metal_api.MTLCompareFunction.less)),
    });
    // Write off — the entire reason this state is separate from the
    // opaque depth-stencil state.
    objc.msg(void, desc, objc.sel("setDepthWriteEnabled:"), .{@as(bool, false)});

    const new_dss = objc.sel("newDepthStencilStateWithDescriptor:");
    const state: objc.Id = objc.msg(objc.Id, device, new_dss, .{desc});
    if (state == null) return PsoError.DepthStencilCreationFailed;
    return state;
}

// =============================================================================
// Internals -- depth-stencil state
// =============================================================================

fn buildDepthStencilState(device: objc.Id) PsoError!objc.Id {
    assert(device != null);

    const desc_cls = objc.cls("MTLDepthStencilDescriptor");
    const alloc_sel = objc.sel("alloc");
    const init_sel = objc.sel("init");
    const allocated: objc.Id = objc.msg0(objc.Id, desc_cls, alloc_sel);
    assert(allocated != null);
    const desc: objc.Id = objc.msg0(objc.Id, allocated, init_sel);
    assert(desc != null);
    defer release(desc);

    // `less` + write-on. Standard "closer fragments win" depth state.
    // Apple's default is `always` + write-off, which is "no depth
    // testing" -- not what we want for any 3D scene.
    const set_compare = objc.sel("setDepthCompareFunction:");
    objc.msg(void, desc, set_compare, .{
        @as(c_ulong, @intFromEnum(metal_api.MTLCompareFunction.less)),
    });

    const set_write = objc.sel("setDepthWriteEnabled:");
    objc.msg(void, desc, set_write, .{@as(bool, true)});

    const new_dss = objc.sel("newDepthStencilStateWithDescriptor:");
    const state: objc.Id = objc.msg(objc.Id, device, new_dss, .{desc});
    if (state == null) return PsoError.DepthStencilCreationFailed;
    return state;
}

// =============================================================================
// Helpers
// =============================================================================

/// `[obj release]`. Single-call shim so the call site reads naturally
/// next to `defer`.
fn release(obj: objc.Id) void {
    if (obj == null) return;
    const release_sel = objc.sel("release");
    objc.msg0(void, obj, release_sel);
}

/// Pull `localizedDescription` out of an `NSError*` and log it to
/// stderr. Best-effort -- if the error pointer is null we just print
/// a generic failure message.
fn logNsError(stage: []const u8, ns_error: objc.Id) void {
    if (ns_error == null) {
        std.debug.print("[gfx.pipelines] {s} failed (no NSError)\n", .{stage});
        return;
    }
    const localized_desc_sel = objc.sel("localizedDescription");
    const desc: objc.Id = objc.msg0(objc.Id, ns_error, localized_desc_sel);
    if (desc == null) {
        std.debug.print("[gfx.pipelines] {s} failed (no description)\n", .{stage});
        return;
    }
    const utf8_sel = objc.sel("UTF8String");
    const c_str: ?[*:0]const u8 = objc.msg0(?[*:0]const u8, desc, utf8_sel);
    if (c_str) |cs| {
        std.debug.print("[gfx.pipelines] {s} failed: {s}\n", .{ stage, cs });
    } else {
        std.debug.print("[gfx.pipelines] {s} failed (no UTF8 description)\n", .{stage});
    }
}
