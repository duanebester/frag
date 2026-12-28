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
    /// future hot-reload path is a single message send. Held for the
    /// process lifetime; released by the runtime at exit (the bundle
    /// has no teardown -- see the header's "what gets released" note).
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
/// `OpaquePso` but with two configuration deltas:
///
///   1. **Depth ignored.** HUD draws on top of the scene and writes
///      only color. In the game it shares the scene's encoder, so the
///      PSO must declare that depth format, and `depth_stencil` always
///      passes and never writes.
///   2. **Alpha blending on.** Source-over (premultiplied) alpha:
///      `out = src * 1 + dst * (1 - src.a)`. The HUD producer can
///      emit transparent backgrounds and translucent overlays.
pub const HudPso = struct {
    library: objc.Id,
    pipeline_state: objc.Id,
    depth_stencil: objc.Id,
    /// PSO build time in nanoseconds, for the startup banner.
    build_ns: u64,
};

// =============================================================================
// SolidPso
// =============================================================================

/// Compiled pipeline state for solid models drawn over the level: the
/// players and bots, and the first-person rifle.
/// Same configuration as `OpaquePso` (depth on, depth-write on,
/// no blending, back-face cull on the encoder, CCW winding) but
/// shares the FX pass's color attachment via load=.load so the
/// peer pass doesn't clear the level geometry the opaque pass
/// just drew. The peer pass writes color **and** depth so the FX
/// pass that follows can occlude tracers behind peer capsules.
///
/// Why a separate PSO from `OpaquePso`: the shader code is
/// different (posed models with their own materials),
/// which means a different MSL library + different vertex/fragment
/// function names. The depth-stencil state is identical, but the
/// MSL library binding is what forces the split.
pub const SolidPso = struct {
    library: objc.Id,
    pipeline_state: objc.Id,
    /// Same `less + write on` state as the opaque pass; held
    /// separately so a future blend-mode-only delta wouldn't have
    /// to fork it again.
    depth_stencil: objc.Id,
    /// PSO build time in nanoseconds, for the startup banner.
    build_ns: u64,
};

// =============================================================================
// FxPso (Phase 7 Pass 7.4)
// =============================================================================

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
    /// One for each shape. Null for puffs, which `gfx/smoke.zig` draws.
    shape_states: std.enums.EnumArray(shaders.FxShape, objc.Id),
    /// Runs once per tile before the effects, to hand them the scene's depth.
    depths_state: objc.Id,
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
    surface_format: metal_api.MTLPixelFormat,
    sample_count: u32,
) PsoError!void {
    assert(device != null);
    assert(sample_count >= 1);
    return initOpaqueSource(self, device, color_format, depth_format, surface_format, sample_count, shaders.opaque_msl);
}

/// The field benchmark changes the surface evaluator, keeping all raster
/// and depth state identical to the game's opaque pass.
pub fn initOpaqueSource(
    self: *OpaquePso,
    device: objc.Id,
    color_format: metal_api.MTLPixelFormat,
    depth_format: metal_api.MTLPixelFormat,
    surface_format: metal_api.MTLPixelFormat,
    sample_count: u32,
    source: [:0]const u8,
) PsoError!void {
    assert(device != null);
    assert(sample_count >= 1);

    // Wrap PSO build in our own autorelease pool: NSStrings created
    // via `stringWithUTF8String:` are autoreleased and would otherwise
    // leak into the main pool (which doesn't drain until the first
    // event-pump iteration). One-shot at init -- not a hot path.
    const pool = cocoa.pushAutoreleasePool();
    defer cocoa.popAutoreleasePool(pool);

    self.library = try compileLibrary(device, source);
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
        surface_format,
        sample_count,
    );
    errdefer release(self.pipeline_state);

    self.depth_stencil = try buildDepthStencilState(device);
    errdefer release(self.depth_stencil);

    self.build_ns = 0;
}

/// Compile `program`, which is `hud_program` or another overlay, build
/// its pipeline state, and write the result into `self`. Mirrors `OpaquePso.initInPlace` but produces a PSO
/// configured for blended overlay drawing -- see `HudPso` for the
/// configuration deltas.
///
/// `color_format` matches the opaque pass's color attachment (the
/// HUD writes into the same drawable). `depth_format` matches whatever
/// the encoder has attached, or `invalid` for a color-only target.
pub noinline fn hudInitInPlace(
    self: *HudPso,
    device: objc.Id,
    program: Program,
    color_format: metal_api.MTLPixelFormat,
    depth_format: metal_api.MTLPixelFormat,
    surface_format: metal_api.MTLPixelFormat,
    sample_count: u32,
) PsoError!void {
    assert(device != null);
    assert(sample_count >= 1);

    const pool = cocoa.pushAutoreleasePool();
    defer cocoa.popAutoreleasePool(pool);

    self.library = try compileLibrary(device, program.msl);
    errdefer release(self.library);

    const vertex_fn = try newFunction(self.library, program.vertex);
    defer release(vertex_fn);

    const fragment_fn = try newFunction(self.library, program.fragment);
    defer release(fragment_fn);

    // The same blended build as FX; only the depth state differs.
    self.pipeline_state = try buildBlendedPipelineState(
        device,
        vertex_fn,
        fragment_fn,
        color_format,
        depth_format,
        surface_format,
        sample_count,
    );
    errdefer release(self.pipeline_state);

    self.depth_stencil = try buildReadOnlyDepthState(device, .always);
    errdefer release(self.depth_stencil);

    self.build_ns = 0;
}

/// MSL source and its two entry points.
pub const Program = struct {
    msl: [:0]const u8,
    vertex: [:0]const u8,
    fragment: [:0]const u8,
};

pub const hud_program: Program = .{ .msl = shaders.hud_msl, .vertex = shaders.hud_vertex_fn_name, .fragment = shaders.hud_fragment_fn_name };

/// What a pipeline draws into.
pub const Formats = struct {
    color: metal_api.MTLPixelFormat,
    depth: metal_api.MTLPixelFormat,
    surface: metal_api.MTLPixelFormat,
    sample_count: u32,
};

/// Just the pipeline state of `program`, for a look (`look.zig`). It is drawn
/// with everything else of the pass it stands in for. The caller releases it.
pub fn solidState(device: objc.Id, program: Program, formats: Formats) PsoError!objc.Id {
    assert(device != null);
    assert(formats.sample_count >= 1);
    const library = try compileLibrary(device, program.msl);
    defer release(library);

    const vertex_fn = try newFunction(library, program.vertex);
    defer release(vertex_fn);

    const fragment_fn = try newFunction(library, program.fragment);
    defer release(fragment_fn);

    return buildPipelineState(device, vertex_fn, fragment_fn, formats.color, formats.depth, formats.surface, formats.sample_count);
}

/// Compile `program`, build its pipeline state + depth-stencil state,
/// and write the result into `self`. Mirrors `OpaquePso.initInPlace`:
/// depth-write **on** and blending **off**, reusing the opaque builder.
/// See `SolidPso` for why the split exists despite the identical
/// depth/blend state.
///
/// `color_format` and `depth_format` match the opaque pass; solid
/// passes share both attachments with it (load, don't clear).
pub noinline fn solidInitInPlace(
    self: *SolidPso,
    device: objc.Id,
    program: Program,
    color_format: metal_api.MTLPixelFormat,
    depth_format: metal_api.MTLPixelFormat,
    surface_format: metal_api.MTLPixelFormat,
    sample_count: u32,
) PsoError!void {
    assert(device != null);
    assert(sample_count >= 1);

    const pool = cocoa.pushAutoreleasePool();
    defer cocoa.popAutoreleasePool(pool);

    self.library = try compileLibrary(device, program.msl);
    errdefer release(self.library);

    const vertex_fn = try newFunction(self.library, program.vertex);
    defer release(vertex_fn);

    const fragment_fn = try newFunction(self.library, program.fragment);
    defer release(fragment_fn);

    // Reuses `buildPipelineState` (the opaque builder): same
    // blending-off, depth-write-on, all-channels-write
    // configuration. The pass's encoder configures cull mode
    // + winding at draw time, identical to how the opaque pass
    // works. CLAUDE rule 10 — don't duplicate the descriptor build.
    self.pipeline_state = try buildPipelineState(
        device,
        vertex_fn,
        fragment_fn,
        color_format,
        depth_format,
        surface_format,
        sample_count,
    );
    errdefer release(self.pipeline_state);

    // Same `less + write-on` state the opaque pass uses. We build
    // it once per program rather than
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
    surface_format: metal_api.MTLPixelFormat,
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

    self.shape_states = .initFill(null);
    errdefer for (self.shape_states.values) |state| if (state != null) release(state);
    for (std.enums.values(shaders.FxShape)) |shape| {
        if (shape == .puff) continue;
        const fragment_fn = try newShapeFunction(self.library, shape);
        defer release(fragment_fn);

        self.shape_states.set(shape, try buildBlendedPipelineState(device, vertex_fn, fragment_fn, color_format, depth_format, surface_format, sample_count));
    }

    self.depths_state = try buildTileState(device, self.library, color_format, surface_format, sample_count);
    errdefer release(self.depths_state);

    self.depth_stencil = try buildReadOnlyDepthState(device, .less);
    errdefer release(self.depth_stencil);

    self.build_ns = 0;
}

// =============================================================================
// Internals -- library + function
// =============================================================================

pub fn compileLibrary(device: objc.Id, msl: [:0]const u8) PsoError!objc.Id {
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

/// `fx_fragment`, compiled for one shape only.
fn newShapeFunction(library: objc.Id, shape: shaders.FxShape) PsoError!objc.Id {
    assert(library != null);
    assert(shape != .puff);
    const constants = objc.msg0(objc.Id, objc.cls("MTLFunctionConstantValues"), objc.sel("new"));
    assert(constants != null);
    defer release(constants);

    const value: u32 = @backingInt(shape);
    objc.msg(void, constants, objc.sel("setConstantValue:type:atIndex:"), .{
        @as(?*const anyopaque, @ptrCast(&value)), @as(c_ulong, @backingInt(metal_api.MTLDataType.uint)), @as(c_ulong, 0),
    });
    const name = objc.msg(objc.Id, objc.cls("NSString"), objc.sel("stringWithUTF8String:"), .{@as([*:0]const u8, shaders.fx_fragment_fn_name.ptr)});
    var ns_error: objc.Id = null;
    const function = objc.msg(objc.Id, library, objc.sel("newFunctionWithName:constantValues:error:"), .{ name, constants, &ns_error });
    if (function == null) {
        logNsError("effect shader", ns_error);
        return PsoError.EntryPointNotFound;
    }
    return function;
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

/// Colour-attachment-0 configuration shared by every PSO builder:
/// pixel format, blend enable, the four blend factors, and the write
/// mask. Bundled into an options struct (CLAUDE rule 9) so the four
/// blend factors can't be transposed at a call site. The opaque and
/// peer passes disable blending but still pin the factors; the HUD
/// and FX passes enable source-over premultiplied alpha.
const ColorAttachmentConfig = struct {
    pixel_format: metal_api.MTLPixelFormat,
    blending_enabled: bool,
    source_rgb_factor: metal_api.MTLBlendFactor,
    destination_rgb_factor: metal_api.MTLBlendFactor,
    source_alpha_factor: metal_api.MTLBlendFactor,
    destination_alpha_factor: metal_api.MTLBlendFactor,
    write_mask: metal_api.MTLColorWriteMask,
};

/// Set every field of a render pipeline descriptor's colour
/// attachment 0 explicitly (CLAUDE rule 19): pixel format, blend
/// enable, the four blend factors (set even when blending is disabled
/// so a future enable can't inherit surprise defaults), and the write
/// mask. Factored out of the opaque/HUD/FX/peer builders so the
/// near-identical block lives in exactly one place (CLAUDE rule 5/10).
fn configureColorAttachment(desc: objc.Id, config: ColorAttachmentConfig) void {
    assert(desc != null);
    assert(config.pixel_format != metal_api.MTLPixelFormat.invalid);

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
        @as(c_ulong, @backingInt(config.pixel_format)),
    });

    objc.msg(void, attach0, objc.sel("setBlendingEnabled:"), .{config.blending_enabled});

    objc.msg(void, attach0, objc.sel("setSourceRGBBlendFactor:"), .{
        @as(c_ulong, @backingInt(config.source_rgb_factor)),
    });
    objc.msg(void, attach0, objc.sel("setDestinationRGBBlendFactor:"), .{
        @as(c_ulong, @backingInt(config.destination_rgb_factor)),
    });
    objc.msg(void, attach0, objc.sel("setSourceAlphaBlendFactor:"), .{
        @as(c_ulong, @backingInt(config.source_alpha_factor)),
    });
    objc.msg(void, attach0, objc.sel("setDestinationAlphaBlendFactor:"), .{
        @as(c_ulong, @backingInt(config.destination_alpha_factor)),
    });

    objc.msg(void, attach0, objc.sel("setWriteMask:"), .{
        @as(c_ulong, @backingInt(config.write_mask)),
    });
}

/// Attachment 1, the readable depth copy (`rg.DepthAction.surface`). Solid
/// geometry writes it and overlays leave it alone. Every pipeline in an
/// encoder must name it, so `invalid` is only for targets without one.
fn configureSurfaceAttachment(desc: objc.Id, format: metal_api.MTLPixelFormat, write_mask: metal_api.MTLColorWriteMask) void {
    assert(desc != null);
    assert(format == .invalid or format == .r32float);
    if (format == .invalid) return;
    const attachments = objc.msg0(objc.Id, desc, objc.sel("colorAttachments"));
    const surface = objc.msg(objc.Id, attachments, objc.sel("objectAtIndexedSubscript:"), .{@as(c_ulong, 1)});
    objc.msg(void, surface, objc.sel("setPixelFormat:"), .{@as(c_ulong, @backingInt(format))});
    objc.msg(void, surface, objc.sel("setBlendingEnabled:"), .{false});
    objc.msg(void, surface, objc.sel("setWriteMask:"), .{@as(c_ulong, @backingInt(write_mask))});
}

fn buildPipelineState(
    device: objc.Id,
    vertex_fn: objc.Id,
    fragment_fn: objc.Id,
    color_format: metal_api.MTLPixelFormat,
    depth_format: metal_api.MTLPixelFormat,
    surface_format: metal_api.MTLPixelFormat,
    sample_count: u32,
) PsoError!objc.Id {
    assert(device != null);
    assert(vertex_fn != null);
    assert(fragment_fn != null);

    // Allocate + init the descriptor; `release` it at the end -- the
    // pipeline state retains the parts it needs.
    const desc_cls = objc.cls("MTLRenderPipelineDescriptor");
    const allocated: objc.Id = objc.msg0(objc.Id, desc_cls, objc.sel("alloc"));
    assert(allocated != null);
    const desc: objc.Id = objc.msg0(objc.Id, allocated, objc.sel("init"));
    assert(desc != null);
    defer release(desc);

    // Vertex + fragment functions + sample count (1 = no MSAA).
    objc.msg(void, desc, objc.sel("setVertexFunction:"), .{vertex_fn});
    objc.msg(void, desc, objc.sel("setFragmentFunction:"), .{fragment_fn});
    objc.msg(void, desc, objc.sel("setSampleCount:"), .{@as(c_ulong, sample_count)});

    // Color attachment 0 -- no blending, all channels written. The
    // shared leaf pins every blend factor even with blending off so a
    // future enable can't inherit surprise defaults (CLAUDE rule 19).
    configureColorAttachment(desc, .{
        .pixel_format = color_format,
        .blending_enabled = false,
        .source_rgb_factor = .one,
        .destination_rgb_factor = .zero,
        .source_alpha_factor = .one,
        .destination_alpha_factor = .zero,
        .write_mask = .all,
    });

    configureSurfaceAttachment(desc, surface_format, .all);

    // Depth attachment format -- the PSO declares which depth format it
    // can be used with; the texture is bound at draw time. Stencil set
    // to invalid explicitly so the PSO doesn't declare compatibility
    // with a stencil format we haven't wired up (CLAUDE rule 19).
    objc.msg(void, desc, objc.sel("setDepthAttachmentPixelFormat:"), .{
        @as(c_ulong, @backingInt(depth_format)),
    });
    objc.msg(void, desc, objc.sel("setStencilAttachmentPixelFormat:"), .{
        @as(c_ulong, @backingInt(metal_api.MTLPixelFormat.invalid)),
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
// Internals -- blended pipeline state (FX and HUD)
// =============================================================================

/// Pipeline build for overlays. The deltas vs. `buildPipelineState`:
///   * The depth-stencil state bound at draw time disables writes.
///   * Alpha blending enabled, source-over premultiplied. Producers
///     pre-multiply alpha.
fn buildBlendedPipelineState(
    device: objc.Id,
    vertex_fn: objc.Id,
    fragment_fn: objc.Id,
    color_format: metal_api.MTLPixelFormat,
    depth_format: metal_api.MTLPixelFormat,
    surface_format: metal_api.MTLPixelFormat,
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

    // Color attachment 0 with source-over premultiplied alpha. The
    // shared leaf spells out every blend factor (CLAUDE rule 19).
    configureColorAttachment(desc, .{
        .pixel_format = color_format,
        .blending_enabled = true,
        .source_rgb_factor = .one,
        .destination_rgb_factor = .one_minus_source_alpha,
        .source_alpha_factor = .one,
        .destination_alpha_factor = .one_minus_source_alpha,
        .write_mask = .all,
    });

    configureSurfaceAttachment(desc, surface_format, .none);

    // Must match the encoder's depth attachment, tested or not.
    objc.msg(void, desc, objc.sel("setDepthAttachmentPixelFormat:"), .{
        @as(c_ulong, @backingInt(depth_format)),
    });
    objc.msg(void, desc, objc.sel("setStencilAttachmentPixelFormat:"), .{
        @as(c_ulong, @backingInt(metal_api.MTLPixelFormat.invalid)),
    });

    var ns_error: objc.Id = null;
    const pso: objc.Id = objc.msg(
        objc.Id,
        device,
        objc.sel("newRenderPipelineStateWithDescriptor:error:"),
        .{ desc, &ns_error },
    );
    if (pso == null) {
        logNsError("blended pipeline state", ns_error);
        return PsoError.PipelineCreationFailed;
    }
    return pso;
}

/// The pipeline for `fx_depths`. Its attachments must match the encoder's.
fn buildTileState(
    device: objc.Id,
    library: objc.Id,
    color_format: metal_api.MTLPixelFormat,
    surface_format: metal_api.MTLPixelFormat,
    sample_count: u32,
) PsoError!objc.Id {
    assert(device != null);
    assert(surface_format == .r32float);
    const tile_fn = try newFunction(library, shaders.fx_depths_fn_name);
    defer release(tile_fn);

    const desc = objc.msg0(objc.Id, objc.msg0(objc.Id, objc.cls("MTLTileRenderPipelineDescriptor"), objc.sel("alloc")), objc.sel("init"));
    assert(desc != null);
    defer release(desc);

    objc.msg(void, desc, objc.sel("setTileFunction:"), .{tile_fn});
    objc.msg(void, desc, objc.sel("setRasterSampleCount:"), .{@as(c_ulong, sample_count)});
    objc.msg(void, desc, objc.sel("setThreadgroupSizeMatchesTileSize:"), .{true});
    const attachments = objc.msg0(objc.Id, desc, objc.sel("colorAttachments"));
    for ([_]metal_api.MTLPixelFormat{ color_format, surface_format }, 0..) |format, index| {
        const attachment = objc.msg(objc.Id, attachments, objc.sel("objectAtIndexedSubscript:"), .{@as(c_ulong, index)});
        objc.msg(void, attachment, objc.sel("setPixelFormat:"), .{@as(c_ulong, @backingInt(format))});
    }

    var ns_error: objc.Id = null;
    const make = objc.sel("newRenderPipelineStateWithTileDescriptor:options:reflection:error:");
    const state = objc.msg(objc.Id, device, make, .{ desc, @as(c_ulong, 0), @as(?*anyopaque, null), &ns_error });
    if (state == null) {
        logNsError("tile pipeline state", ns_error);
        return PsoError.PipelineCreationFailed;
    }
    return state;
}

/// Depth state for overlays, which never write depth. FX compares with
/// `less`, like opaque, so a tracer behind a wall is hidden; the HUD
/// compares with `always`.
fn buildReadOnlyDepthState(device: objc.Id, compare: metal_api.MTLCompareFunction) PsoError!objc.Id {
    assert(device != null);

    const desc_cls = objc.cls("MTLDepthStencilDescriptor");
    const allocated: objc.Id = objc.msg0(objc.Id, desc_cls, objc.sel("alloc"));
    assert(allocated != null);
    const desc: objc.Id = objc.msg0(objc.Id, allocated, objc.sel("init"));
    assert(desc != null);
    defer release(desc);

    objc.msg(void, desc, objc.sel("setDepthCompareFunction:"), .{
        @as(c_ulong, @backingInt(compare)),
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
        @as(c_ulong, @backingInt(metal_api.MTLCompareFunction.less)),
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
