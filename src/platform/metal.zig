//! Metal device + layer + clear-pass for Phase 1.
//!
//! Goal: open a `CAMetalLayer`, attach it to an `NSView`, and submit a
//! single render pass per frame that clears the drawable to hot pink.
//! Everything else (PSOs, vertex buffers, MSAA, render graph, ...) is
//! deferred to Phase 6.
//!
//! Why we ship vsync via `setDisplaySyncEnabled:true` in Phase 1
//! --------------------------------------------------------------
//! `nextDrawable` blocks until the system is willing to hand us a
//! drawable. With display sync enabled and a shallow drawable pool
//! (`MAX_DRAWABLES`), this gives us free 120 Hz pacing on a ProMotion
//! panel without needing a CVDisplayLink yet. Phase 6 will swap to a
//! display-link-driven render thread (PLAN architecture diagram §3),
//! but Phase 1 trades that complexity for one less moving part.
//!
//! Pixel format
//! ------------
//! v1 uses `bgra8unorm_srgb`. PLAN decision 12 calls out
//! `bgra10_xr_srgb` + Display P3 colorspace as a Phase 6.3 follow-up;
//! the `MTLPixelFormat` enum in `metal_api.zig` already exposes the
//! value.
//!
//! Depth attachment (Phase 6.1)
//! ----------------------------
//! `Renderer` owns a single `depth32float` texture sized to the
//! drawable in pixels. It's `StorageModePrivate` (GPU-only) because
//! we never read it from the CPU and `RenderTarget`-only because we
//! never sample it from a shader (Phase 6.3's shadow cascade will
//! grow a separate depth texture for the light view). On resize the
//! texture must be recreated -- Phase 1's window is fixed-size, so
//! we create the texture once at init and live with it.
//!
//! Reference
//! ---------
//! `gooey/src/platform/macos/metal/renderer.zig` and
//! `gooey/src/platform/macos/metal/render_pass.zig` provide the canonical
//! gooey1 patterns. We do not import them per CLAUDE rule 12; we copy
//! shape only.
//!
//! [api]: <https://developer.apple.com/documentation/metal>

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

const objc = @import("objc.zig");
const limits = @import("../limits.zig");
const metal_api = @import("metal_api.zig");

comptime {
    assert(builtin.target.cpu.arch == .aarch64);
    assert(builtin.target.os.tag == .macos);
}

// =============================================================================
// Renderer
// =============================================================================

pub const Renderer = struct {
    device: objc.Id,
    command_queue: objc.Id,
    layer: objc.Id,

    /// Drawable size in *pixels* (= points x scale_factor). Owned by
    /// the Metal layer; we cache it so the viewport setup doesn't
    /// query AppKit on the hot path.
    drawable_pixels: metal_api.CGSize,

    /// Clear color for the color attachment. Phase 1 used hot pink so
    /// an unrendered frame was unmistakable; Phase 6.1 keeps it as a
    /// fallback if the lit pass gets short-circuited (`drawClearFrame`
    /// is still callable). Linear-space; the layer's `bgra8unorm_srgb`
    /// pixel format gamma-encodes on write.
    clear_color: metal_api.MTLClearColor,

    /// Color attachment pixel format -- mirrors the layer setting.
    /// Pinned in `Renderer` so the PSO build site has a single
    /// authoritative source (`renderer.color_format`).
    color_format: metal_api.MTLPixelFormat,

    /// Depth attachment for Phase 6.1's opaque pass.
    /// `depth32float`, `RenderTarget` usage, `Private` storage --
    /// see file header. Sized to `drawable_pixels`.
    depth_texture: objc.Id,
    depth_format: metal_api.MTLPixelFormat,

    /// Nominal refresh rate of the main display in Hz, queried once
    /// at init via CVDisplayLink. ProMotion = 120, vanilla = 60.
    /// Logged at startup so the dev knows whether the engine is
    /// pacing on a 120 Hz or 60 Hz panel.
    display_refresh_hz: f64,
};

// =============================================================================
// CVDisplayLink probe (refresh-rate query only)
// =============================================================================
//
// Phase 1 doesn't yet drive rendering from the display link; we just
// query the nominal refresh period so the startup banner can report
// it. Phase 6 will graduate this to a real callback-driven render
// thread (PLAN architecture diagram §3).

const CVTime = extern struct {
    time_value: i64,
    time_scale: i32,
    flags: i32,
};

const CVDisplayLinkRef = ?*opaque {};

extern "c" fn CVDisplayLinkCreateWithActiveCGDisplays(
    out: *CVDisplayLinkRef,
) i32;
extern "c" fn CVDisplayLinkRelease(link: CVDisplayLinkRef) void;
extern "c" fn CVDisplayLinkGetNominalOutputVideoRefreshPeriod(
    link: CVDisplayLinkRef,
) CVTime;

fn probeDisplayRefreshHz() f64 {
    var link: CVDisplayLinkRef = null;
    const rc = CVDisplayLinkCreateWithActiveCGDisplays(&link);
    if (rc != 0 or link == null) return 60.0;
    defer CVDisplayLinkRelease(link);

    const period = CVDisplayLinkGetNominalOutputVideoRefreshPeriod(link);
    if (period.time_value <= 0 or period.time_scale <= 0) return 60.0;

    const value: f64 = @floatFromInt(period.time_value);
    const scale: f64 = @floatFromInt(period.time_scale);
    // Period is `time_value / time_scale` seconds per frame.
    return scale / value;
}

/// Initialise a renderer in place. Out-pointer style per CLAUDE rule 13.
/// Marked `noinline` because the struct is large enough that inlining
/// could compound stack usage at the call site (CLAUDE rule 14).
///
/// `ns_view` must be a valid `NSView` whose layer we will replace with
/// our `CAMetalLayer`. `scale_factor` is the window's
/// `backingScaleFactor` at creation time.
pub noinline fn initInPlace(
    self: *Renderer,
    ns_view: objc.Id,
    content_size: metal_api.CGSize,
    scale_factor: f64,
) void {
    assert(ns_view != null);
    assert(content_size.width > 0);
    assert(content_size.height > 0);
    assert(scale_factor > 0);

    // Device — Apple Silicon always returns one. We assert non-null
    // because every other call below would crash on a null device.
    const device_ptr = metal_api.MTLCreateSystemDefaultDevice();
    assert(device_ptr != null);
    self.device = device_ptr;

    // Command queue. One per frame's worth of submissions; Phase 6 may
    // grow to multiple if we want to commit shadow + main concurrently,
    // but Phase 1 needs exactly one.
    const new_command_queue = objc.sel("newCommandQueue");
    self.command_queue = objc.msg0(objc.Id, self.device, new_command_queue);
    assert(self.command_queue != null);

    // CAMetalLayer — `+[CAMetalLayer layer]` returns an autoreleased
    // instance. We retain it (or rather, AppKit retains it when we
    // attach it via setLayer:) so we don't need to manage its
    // lifecycle explicitly here.
    const ca_metal_layer_cls = objc.cls("CAMetalLayer");
    const layer_sel = objc.sel("layer");
    self.layer = objc.msg0(objc.Id, ca_metal_layer_cls, layer_sel);
    assert(self.layer != null);

    // Configure the layer.
    configureLayer(self.layer, self.device, content_size, scale_factor);

    // Wire the layer into the view. The order matters:
    //   1. setWantsLayer:YES — opt the view into Core Animation.
    //   2. setLayer: — replace the default backing layer with ours.
    // Reversing them silently leaves the view layer-backed by the
    // default `CALayer`, which then composes our CAMetalLayer as a
    // sublayer; it works but adds a wasted compositor pass.
    const set_wants_layer = objc.sel("setWantsLayer:");
    objc.msg(void, ns_view, set_wants_layer, .{@as(bool, true)});

    const set_layer = objc.sel("setLayer:");
    objc.msg(void, ns_view, set_layer, .{self.layer});

    // Cache pixel-space size for viewport setup.
    self.drawable_pixels = .{
        .width = content_size.width * scale_factor,
        .height = content_size.height * scale_factor,
    };

    // Hot pink (sRGB-encoded). Phase 1 does no shading so the layer's
    // sRGB-encoded format means we hand it sRGB values directly. The
    // values below are 1.0 / 0.078 / 0.576 in linear, which AppKit
    // tools commonly call "shocking pink".
    self.clear_color = metal_api.MTLClearColor.init(1.0, 0.078, 0.576, 1.0);

    // Pixel formats. Color matches the layer; depth is `depth32float`
    // (Phase 6.1's PSO declares the same).
    self.color_format = metal_api.MTLPixelFormat.bgra8unorm_srgb;
    self.depth_format = metal_api.MTLPixelFormat.depth32float;

    // Depth texture matching the drawable size. Phase 6.1's window
    // is fixed-size; resize handling will recreate this texture.
    self.depth_texture = createDepthTexture(
        self.device,
        self.depth_format,
        @intFromFloat(self.drawable_pixels.width),
        @intFromFloat(self.drawable_pixels.height),
    );
    assert(self.depth_texture != null);

    // Probe the panel's refresh rate so the startup banner can
    // distinguish ProMotion (120 Hz) from vanilla (60 Hz). Phase 6
    // will replace this with a live callback-driven loop.
    self.display_refresh_hz = probeDisplayRefreshHz();
    assert(self.display_refresh_hz > 0);
}

// =============================================================================
// Resize handling (Phase 6.2)
// =============================================================================

/// Re-sync renderer state with the current drawable size. Called at
/// the top of every frame: we ask the layer for its current
/// `drawableSize` and -- if it differs from our cached pixel
/// dimensions -- recreate the depth texture and update the cache.
///
/// Why poll instead of subscribing to a resize callback?
/// -------------------------------------------------------
/// AppKit's window-resize callback fires on the main thread, which
/// is the same thread we render on. By the time `runOneFrame` looks
/// at the layer the size is already correct -- a one-line per-frame
/// poll is cheaper than wiring up a `viewDidChangeBackingProperties`
/// observer that would trip the engine's main-thread-only
/// invariant. The poll is two ObjC sends and one comparison: under
/// 100 ns. CLAUDE rule 7 -- not worth a more complex mechanism.
///
/// Side effects when the size changes:
///   1. Old depth texture is `release`d. Apple Silicon's tracked-
///      resource model defers actual deallocation until any
///      in-flight command buffer that referenced the texture has
///      completed.
///   2. New depth texture allocated at the new pixel size, same
///      format (`depth32float`), same usage flags.
///   3. `drawable_pixels` cache updated.
///
/// Returns `true` if a resize occurred (caller may want to log).
pub fn ensureDepthTexture(self: *Renderer) bool {
    assert(self.layer != null);
    assert(self.depth_texture != null);

    // Pull the current drawable size from the layer. Both `width`
    // and `height` are CGFloats (f64) in points but configured as
    // pixels (because `setDrawableSize:` was called with pixel
    // values at init).
    const drawable_size: metal_api.CGSize = objc.msg0(
        metal_api.CGSize,
        self.layer,
        objc.sel("drawableSize"),
    );
    if (drawable_size.width <= 0 or drawable_size.height <= 0) return false;

    // Compare against our cache. CGFloat is f64 so equality is exact
    // for integer pixel sizes.
    if (drawable_size.width == self.drawable_pixels.width and
        drawable_size.height == self.drawable_pixels.height)
    {
        return false;
    }

    // Size has changed. Release the old depth texture and create a
    // fresh one. The release group is below the alloc group per
    // CLAUDE rule 22 -- but here the release happens *before* the
    // alloc because the new texture replaces the old slot.
    const old_depth = self.depth_texture;
    defer {
        // Release after the new texture is in place; that way a
        // crash in the alloc path leaves the renderer with a
        // working (if mismatched) texture rather than a dangling
        // null pointer.
        objc.msg0(void, old_depth, objc.sel("release"));
    }

    self.drawable_pixels = drawable_size;
    self.depth_texture = createDepthTexture(
        self.device,
        self.depth_format,
        @intFromFloat(drawable_size.width),
        @intFromFloat(drawable_size.height),
    );
    assert(self.depth_texture != null);
    return true;
}

/// Force the layer's `drawableSize` to match `ns_view`'s current bounds
/// in pixels (= bounds points x `scale_factor`). Returns the new pixel
/// size so the caller can assert it changed.
///
/// Why this exists (PERF.md lever 3). In windowed mode AppKit keeps a
/// layer-backed view's `CAMetalLayer.drawableSize` in step with the
/// view bounds, so the per-frame `ensureDepthTexture` poll alone catches
/// resizes. The native-fullscreen reparent breaks that coupling — the
/// first attempt's tell-tale was that *no* `[gfx] resize` ever printed,
/// so the drawable stayed windowed-sized while the view filled the
/// panel. Setting `drawableSize` explicitly from the post-transition
/// bounds restores the invariant; the next `ensureDepthTexture` poll
/// then sees the mismatch, rebuilds the depth attachment, and logs the
/// resize. We deliberately do *not* rebuild the depth texture here —
/// keeping that on the single per-frame poll avoids two code paths
/// racing the same `depth_texture` slot (CLAUDE rule 10).
pub fn syncDrawableSize(
    self: *Renderer,
    ns_view: objc.Id,
    scale_factor: f64,
) metal_api.CGSize {
    assert(self.layer != null);
    assert(ns_view != null);
    assert(scale_factor > 0);

    const bounds: metal_api.CGRect = objc.msg0(metal_api.CGRect, ns_view, objc.sel("bounds"));
    assert(bounds.size.width > 0);
    assert(bounds.size.height > 0);

    const pixels = metal_api.CGSize{
        .width = bounds.size.width * scale_factor,
        .height = bounds.size.height * scale_factor,
    };
    const set_drawable_size = objc.sel("setDrawableSize:");
    objc.msg(void, self.layer, set_drawable_size, .{pixels});
    return pixels;
}

// =============================================================================
// Depth texture
// =============================================================================

/// Build a `depth32float` `RenderTarget`-only `Private`-storage 2D
/// texture sized to `width x height`. The Metal driver picks the
/// best memory layout for its access pattern (typically tiled lossless
/// compression on Apple GPUs).
///
/// Out-of-line so the call site is one line and the verbose
/// descriptor wiring stays out of `Renderer.initInPlace`.
fn createDepthTexture(
    device: objc.Id,
    format: metal_api.MTLPixelFormat,
    width: c_ulong,
    height: c_ulong,
) objc.Id {
    assert(device != null);
    assert(width > 0);
    assert(height > 0);

    const desc_cls = objc.cls("MTLTextureDescriptor");
    const desc_factory = objc.sel("texture2DDescriptorWithPixelFormat:width:height:mipmapped:");
    const desc: objc.Id = objc.msg(objc.Id, desc_cls, desc_factory, .{
        @as(c_ulong, @intFromEnum(format)),
        width,
        height,
        @as(bool, false),
    });
    assert(desc != null);

    // Spelling out usage + storage even though `Private` is the
    // default for depth textures created via this factory --
    // CLAUDE rule 19 (explicit options at call sites).
    const set_usage = objc.sel("setUsage:");
    objc.msg(void, desc, set_usage, .{
        @as(c_ulong, @intFromEnum(metal_api.MTLTextureUsage.render_target)),
    });

    const set_storage_mode = objc.sel("setStorageMode:");
    objc.msg(void, desc, set_storage_mode, .{
        @as(c_ulong, @intFromEnum(metal_api.MTLStorageMode.private)),
    });

    const set_sample_count = objc.sel("setSampleCount:");
    objc.msg(void, desc, set_sample_count, .{@as(c_ulong, 1)});

    const set_texture_type = objc.sel("setTextureType:");
    objc.msg(void, desc, set_texture_type, .{
        @as(c_ulong, @intFromEnum(metal_api.MTLTextureType.type_2d)),
    });

    const new_texture_with_desc = objc.sel("newTextureWithDescriptor:");
    const texture: objc.Id = objc.msg(objc.Id, device, new_texture_with_desc, .{desc});
    assert(texture != null);
    return texture;
}

fn configureLayer(
    layer: objc.Id,
    device: objc.Id,
    content_size: metal_api.CGSize,
    scale_factor: f64,
) void {
    assert(layer != null);
    assert(device != null);

    const set_device = objc.sel("setDevice:");
    objc.msg(void, layer, set_device, .{device});

    const set_pixel_format = objc.sel("setPixelFormat:");
    objc.msg(void, layer, set_pixel_format, .{
        @intFromEnum(metal_api.MTLPixelFormat.bgra8unorm_srgb),
    });

    // Match the panel's pixel density. Without this, the layer renders
    // at 1× and Core Animation upscales — visible blurriness on Retina.
    const set_contents_scale = objc.sel("setContentsScale:");
    objc.msg(void, layer, set_contents_scale, .{scale_factor});

    // Vsync on. Phase 1 cadence comes from `nextDrawable` blocking
    // until the system has a drawable to give us. Phase 6 will revisit.
    const set_display_sync = objc.sel("setDisplaySyncEnabled:");
    objc.msg(void, layer, set_display_sync, .{@as(bool, true)});

    // Drawable-pool depth. One shallower than the CAMetalLayer default
    // of 3: we trade throughput headroom we never use (GPU ~1 ms of an
    // 8.33 ms frame) for ~1 frame less present-queue latency. See
    // `limits.MAX_DRAWABLES` for the full rationale (PERF_FINDINGS).
    const set_max_drawables = objc.sel("setMaximumDrawableCount:");
    objc.msg(void, layer, set_max_drawables, .{@as(c_ulong, limits.MAX_DRAWABLES)});

    // Pixel-space drawable size. AppKit geometry is point-based; the
    // GPU operates in pixels.
    const set_drawable_size = objc.sel("setDrawableSize:");
    const drawable_size = metal_api.CGSize{
        .width = content_size.width * scale_factor,
        .height = content_size.height * scale_factor,
    };
    objc.msg(void, layer, set_drawable_size, .{drawable_size});

    // Opaque — we don't blend the window over the desktop. Saves the
    // compositor an alpha pass.
    const set_opaque = objc.sel("setOpaque:");
    objc.msg(void, layer, set_opaque, .{@as(bool, true)});
}

// =============================================================================
// Per-frame: clear-only render pass
// =============================================================================

/// Submit one frame: acquire next drawable, encode a clear pass, present.
/// Returns false if `nextDrawable` returned nil (the system can do this
/// during display reconfiguration); the caller should skip the frame.
///
/// This is intentionally allocation-free: every ObjC call is a method
/// dispatch on an existing object and the only autorelease pressure
/// is from `nextDrawable` itself, which the per-event pool in
/// `cocoa.zig` cannot catch (we run after the event pump). Callers
/// must wrap the frame in their own pool — `engine.zig` does so.
pub fn drawClearFrame(self: *const Renderer) bool {
    assert(self.device != null);
    assert(self.command_queue != null);
    assert(self.layer != null);

    // 1. Grab a drawable. Blocks under display sync until one is free.
    const next_drawable = objc.sel("nextDrawable");
    const drawable: objc.Id = objc.msg0(objc.Id, self.layer, next_drawable);
    if (drawable == null) return false;

    const texture_sel = objc.sel("texture");
    const texture: objc.Id = objc.msg0(objc.Id, drawable, texture_sel);
    assert(texture != null);

    // 2. Build the render-pass descriptor for a single color attachment.
    const pass = makeClearRenderPass(texture, self.clear_color);
    assert(pass != null);

    // 3. Command buffer + encoder.
    const command_buffer_sel = objc.sel("commandBuffer");
    const command_buffer: objc.Id = objc.msg0(objc.Id, self.command_queue, command_buffer_sel);
    assert(command_buffer != null);

    const encoder_sel = objc.sel("renderCommandEncoderWithDescriptor:");
    const encoder: objc.Id = objc.msg(objc.Id, command_buffer, encoder_sel, .{pass});
    assert(encoder != null);

    // No draws in Phase 1; the load-action `clear` already wrote the
    // attachment, so we can immediately end encoding.
    const end_encoding = objc.sel("endEncoding");
    objc.msg0(void, encoder, end_encoding);

    // 4. Present + commit. Order matters: schedule the present *before*
    // commit so the command buffer carries the present command. Calling
    // them in reverse is a Metal validation-layer error.
    const present_drawable = objc.sel("presentDrawable:");
    objc.msg(void, command_buffer, present_drawable, .{drawable});

    const commit = objc.sel("commit");
    objc.msg0(void, command_buffer, commit);

    return true;
}

fn makeClearRenderPass(
    color_texture: objc.Id,
    clear_color: metal_api.MTLClearColor,
) objc.Id {
    assert(color_texture != null);

    const descriptor_cls = objc.cls("MTLRenderPassDescriptor");
    const descriptor_sel = objc.sel("renderPassDescriptor");
    const pass: objc.Id = objc.msg0(objc.Id, descriptor_cls, descriptor_sel);
    assert(pass != null);

    // Color attachment 0 — `[pass colorAttachments]` returns an
    // `MTLRenderPassColorAttachmentDescriptorArray`; we subscript at 0.
    const color_attachments_sel = objc.sel("colorAttachments");
    const color_attachments: objc.Id = objc.msg0(objc.Id, pass, color_attachments_sel);
    assert(color_attachments != null);

    const subscript_sel = objc.sel("objectAtIndexedSubscript:");
    const attachment0: objc.Id = objc.msg(objc.Id, color_attachments, subscript_sel, .{
        @as(c_ulong, 0),
    });
    assert(attachment0 != null);

    const set_texture = objc.sel("setTexture:");
    objc.msg(void, attachment0, set_texture, .{color_texture});

    const set_load_action = objc.sel("setLoadAction:");
    objc.msg(void, attachment0, set_load_action, .{
        @as(c_ulong, @intFromEnum(metal_api.MTLLoadAction.clear)),
    });

    const set_store_action = objc.sel("setStoreAction:");
    objc.msg(void, attachment0, set_store_action, .{
        @as(c_ulong, @intFromEnum(metal_api.MTLStoreAction.store)),
    });

    const set_clear_color = objc.sel("setClearColor:");
    objc.msg(void, attachment0, set_clear_color, .{clear_color});

    return pass;
}
