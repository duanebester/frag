//! Owner of `Renderer` state: the Metal device, command queue, and
//! `CAMetalLayer`, plus the depth texture, cached drawable size, and the
//! one-shot display refresh-rate probe. This module stands that state up
//! (`initInPlace`) and keeps it in step with the window
//! (`syncDrawableSize`, `ensureDepthTexture`). The per-frame render path
//! -- acquire drawable, encode passes, present -- lives in
//! `gfx/frame.zig`, not here.
//!
//! Why vsync via `setDisplaySyncEnabled:true`
//! -------------------------------------------
//! `nextDrawable` blocks until the system is willing to hand us a
//! drawable. With display sync enabled and a shallow drawable pool
//! (`MAX_DRAWABLES`), this gives us free 120 Hz pacing on a ProMotion
//! panel without a CVDisplayLink. Phase 6 will swap to a
//! display-link-driven render thread.
//!
//! Pixel format
//! ------------
//! v1 uses `bgra8unorm_srgb`. `bgra10_xr_srgb` with the Display P3 colorspace is a possible follow-up;
//! the `MTLPixelFormat` enum in `metal_api.zig` already exposes the
//! value.
//!
//! Depth attachment
//! ----------------
//! `Renderer` owns a single `depth32float` texture sized to the
//! drawable in pixels. It's `StorageModePrivate` (GPU-only) because
//! we never read it from the CPU and `RenderTarget`-only because we
//! never sample it from a shader (Phase 6.3's shadow cascade will
//! grow a separate depth texture for the light view). It is recreated
//! on resize -- see `ensureDepthTexture`.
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

const on_phone = builtin.target.os.tag == .ios;

comptime {
    assert(builtin.target.cpu.arch == .aarch64);
    assert(builtin.target.os.tag.isDarwin());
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

    /// Clear color for the color attachment, read by the opaque pass in
    /// `gfx/frame.zig`. Linear-space; the layer's `bgra8unorm_srgb`
    /// pixel format gamma-encodes on write.
    clear_color: metal_api.MTLClearColor,

    /// Color attachment pixel format -- mirrors the layer setting.
    /// Pinned in `Renderer` so the PSO build site has a single
    /// authoritative source (`renderer.color_format`).
    color_format: metal_api.MTLPixelFormat,

    /// What the frame is drawn into, `EDGE_SAMPLES` colours per pixel. The
    /// GPU averages them into the drawable when the encoder ends.
    color_texture: objc.Id,

    /// Depth attachment for Phase 6.1's opaque pass.
    /// `depth32float`, `RenderTarget` usage, `Memoryless` storage. Sized to `drawable_pixels`.
    depth_texture: objc.Id,
    depth_format: metal_api.MTLPixelFormat,

    /// How far each pixel's surface is along the view axis, in metres.
    /// Metal cannot hand a shader the depth attachment while it is in
    /// use, so the scene writes this copy for bullet holes to read.
    surface_texture: objc.Id,
    surface_format: metal_api.MTLPixelFormat,

    /// The scene without the HUD, for an overlay that has to look around a
    /// pixel (`gfx/frame.zig`). It is real memory, so it is null unless the game
    /// asked for it with `keepScene`.
    scene_texture: objc.Id,
    /// `limits.PAST_PICTURES` layers for past scenes, each as large as the
    /// scene's smaller copy `past_level`. Null when the scene is.
    past_texture: objc.Id,
    past_level: u32,

    /// Nominal refresh rate of the main display in Hz, queried once
    /// at init via CVDisplayLink. ProMotion = 120, vanilla = 60.
    /// Logged at startup so the dev knows whether the engine is
    /// pacing on a 120 Hz or 60 Hz panel.
    display_refresh_hz: f64,

    /// The last frame's committed command buffer, retained, or null
    /// before the first frame. `gfx/frame.zig` waits on it before the
    /// next frame acquires a drawable, which is what holds the CPU to
    /// `limits.MAX_FRAMES_IN_FLIGHT` (1) frame ahead of the GPU.
    in_flight_command_buffer: objc.Id,
};

// =============================================================================
// CVDisplayLink probe (refresh-rate query only)
// =============================================================================
//
// Phase 1 doesn't yet drive rendering from the display link; we just
// query the nominal refresh period so the startup banner can report
// it. Phase 6 will graduate this to a real callback-driven render
// thread.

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

/// Refresh rate of the screen the view is on. `CVDisplayLinkCreateWithActiveCGDisplays`
/// reports the first active display (the built-in panel on a laptop), so on
/// a 60 Hz external monitor it said 120 Hz. `NSScreen.maximumFramesPerSecond`
/// answers for the window's own screen; the CV probe stays as the fallback
/// for a view not yet in a window.
fn screenRefreshHz(ns_view: objc.Id) f64 {
    assert(ns_view != null);
    const window = objc.msg0(objc.Id, ns_view, objc.sel("window"));
    if (window == null) return probeDisplayRefreshHz();
    const screen = objc.msg0(objc.Id, window, objc.sel("screen"));
    if (screen == null) return probeDisplayRefreshHz();
    const fps = objc.msg0(i64, screen, objc.sel("maximumFramesPerSecond"));
    if (fps <= 0) return probeDisplayRefreshHz();
    if (on_phone) assert(fps <= 120);
    assert(fps < 1000);
    return @floatFromInt(fps);
}

fn probeDisplayRefreshHz() f64 {
    // iOS has no CVDisplayLink, and every iPhone manages this much.
    if (on_phone) return 60.0;
    var link: CVDisplayLinkRef = null;
    const rc = CVDisplayLinkCreateWithActiveCGDisplays(&link);
    if (rc != 0 or link == null) return 60.0;
    defer CVDisplayLinkRelease(link);

    const period = CVDisplayLinkGetNominalOutputVideoRefreshPeriod(link);
    if (period.time_value <= 0 or period.time_scale <= 0) return 60.0;

    // The guard above returns early on non-positive values; assert the
    // invariant so the divide below can't produce inf/NaN. `time_value`
    // is the denominator (Hz = time_scale / time_value), so it is the
    // critical non-zero check (rule 18).
    assert(period.time_value != 0);
    assert(period.time_scale > 0);

    const value: f64 = @floatFromInt(period.time_value);
    const scale: f64 = @floatFromInt(period.time_scale);
    // Period is `time_value / time_scale` seconds per frame; Hz is its
    // reciprocal.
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

    // Apple Silicon always returns a device; assert it because every
    // call below would crash on null.
    self.device = metal_api.MTLCreateSystemDefaultDevice();
    assert(self.device != null);

    createCommandQueueAndLayer(self, ns_view, content_size, scale_factor);

    self.drawable_pixels = .{
        .width = content_size.width * scale_factor,
        .height = content_size.height * scale_factor,
    };

    // Scene clear color (hot pink); see the `clear_color` field doc.
    self.clear_color = metal_api.MTLClearColor.init(1.0, 0.078, 0.576, 1.0);
    self.color_format = metal_api.MTLPixelFormat.bgra8unorm_srgb;
    self.depth_format = metal_api.MTLPixelFormat.depth32float;

    self.surface_format = metal_api.MTLPixelFormat.r32float;
    createTileTextures(self);
    self.scene_texture = null;
    self.past_texture = null;
    self.past_level = 0;

    // Probed once so the startup banner can distinguish ProMotion
    // (120 Hz) from vanilla (60 Hz). Phase 6 graduates this to a live
    // callback-driven loop.
    self.display_refresh_hz = screenRefreshHz(ns_view);
    assert(self.display_refresh_hz > 0);

    // No frame submitted yet; `gfx/frame.zig` owns this from here.
    self.in_flight_command_buffer = null;
}

/// Give the layer its spare drawable (`limits.MAX_DRAWABLES`) or take it back.
/// Main thread only. Drawables already handed out stay valid.
pub fn setDrawableCount(self: *const Renderer, count: u32) void {
    assert(self.layer != null);
    assert(count >= limits.DRAWABLES_START);
    assert(count <= limits.MAX_DRAWABLES);
    objc.msg(void, self.layer, objc.sel("setMaximumDrawableCount:"), .{@as(c_ulong, count)});
    assert(objc.msg0(c_ulong, self.layer, objc.sel("maximumDrawableCount")) == count);
}

/// Wait for the screen's refresh before showing a frame, or show each one at
/// once, even halfway down the picture.
pub fn setDisplaySync(self: *const Renderer, on: bool) void {
    assert(self.layer != null);
    // An iPhone always waits, and its layer has no such setting.
    if (on_phone) return;
    objc.msg(void, self.layer, objc.sel("setDisplaySyncEnabled:"), .{on});
    assert(objc.msg0(bool, self.layer, objc.sel("displaySyncEnabled")) == on);
}

/// Create the command queue, build the `CAMetalLayer`, configure it, and
/// wire it into `ns_view`. Split out of `initInPlace` to keep that
/// function under the 70-line limit (CLAUDE rule 5).
fn createCommandQueueAndLayer(
    self: *Renderer,
    ns_view: objc.Id,
    content_size: metal_api.CGSize,
    scale_factor: f64,
) void {
    assert(self.device != null);
    assert(ns_view != null);

    self.command_queue = objc.msg0(objc.Id, self.device, objc.sel("newCommandQueue"));
    assert(self.command_queue != null);

    if (on_phone) {
        // `FragTouchView` was made with a Metal layer.
        self.layer = objc.msg0(objc.Id, ns_view, objc.sel("layer"));
        assert(self.layer != null);
        configureLayer(self.layer, self.device, content_size, scale_factor);
        return;
    }

    // `+[CAMetalLayer layer]` returns an autoreleased instance; AppKit
    // retains it when we attach it via `setLayer:`, so we don't manage
    // its lifecycle here.
    self.layer = objc.msg0(objc.Id, objc.cls("CAMetalLayer"), objc.sel("layer"));
    assert(self.layer != null);
    configureLayer(self.layer, self.device, content_size, scale_factor);

    // Order matters: `setWantsLayer:YES` first opts the view into Core
    // Animation, then `setLayer:` replaces the default backing layer.
    // Reversed, the view stays backed by the default `CALayer` and
    // composes ours as a sublayer -- a wasted compositor pass.
    objc.msg(void, ns_view, objc.sel("setWantsLayer:"), .{@as(bool, true)});
    objc.msg(void, ns_view, objc.sel("setLayer:"), .{self.layer});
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
    const old_color = self.color_texture;
    const old_depth = self.depth_texture;
    const old_surface = self.surface_texture;
    defer {
        // Release after the new texture is in place; that way a
        // crash in the alloc path leaves the renderer with a
        // working (if mismatched) texture rather than a dangling
        // null pointer.
        objc.msg0(void, old_color, objc.sel("release"));
        objc.msg0(void, old_depth, objc.sel("release"));
        objc.msg0(void, old_surface, objc.sel("release"));
    }

    self.drawable_pixels = drawable_size;
    createTileTextures(self);
    if (self.scene_texture) |old_scene| {
        const old_past = self.past_texture;
        self.scene_texture = null;
        self.past_texture = null;
        keepScene(self);
        objc.msg0(void, old_scene, objc.sel("release"));
        objc.msg0(void, old_past, objc.sel("release"));
    }
    return true;
}

/// Force the layer's `drawableSize` to match `ns_view`'s current bounds
/// in pixels (= bounds points x `scale_factor`). Returns the new pixel
/// size so the caller can assert it changed.
///
/// Why this exists (perf lever 3). In windowed mode AppKit keeps a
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

/// Colour, depth and its readable copy always match the drawable, so they
/// are only ever made together.
fn createTileTextures(self: *Renderer) void {
    assert(self.drawable_pixels.width > 0);
    assert(self.drawable_pixels.height > 0);
    const width: c_ulong = @intFromFloat(self.drawable_pixels.width);
    const height: c_ulong = @intFromFloat(self.drawable_pixels.height);
    self.color_texture = createTileTexture(self.device, self.color_format, width, height);
    self.depth_texture = createTileTexture(self.device, self.depth_format, width, height);
    self.surface_texture = createTileTexture(self.device, self.surface_format, width, height);
}

/// Make `scene_texture`, one colour a pixel and as large as the drawable, with
/// smaller copies of itself that `gfx/rg.zig` fills in.
pub fn keepScene(self: *Renderer) void {
    assert(self.device != null);
    assert(self.scene_texture == null);
    const desc = objc.msg(objc.Id, objc.cls("MTLTextureDescriptor"), objc.sel("texture2DDescriptorWithPixelFormat:width:height:mipmapped:"), .{
        @as(c_ulong, @backingInt(self.color_format)),
        @as(c_ulong, @intFromFloat(self.drawable_pixels.width)),
        @as(c_ulong, @intFromFloat(self.drawable_pixels.height)),
        @as(bool, true),
    });
    assert(desc != null);
    const usage = @backingInt(metal_api.MTLTextureUsage.render_target) | @backingInt(metal_api.MTLTextureUsage.shader_read);
    objc.msg(void, desc, objc.sel("setUsage:"), .{@as(c_ulong, usage)});
    objc.msg(void, desc, objc.sel("setStorageMode:"), .{@as(c_ulong, @backingInt(metal_api.MTLStorageMode.private))});
    self.scene_texture = objc.msg(objc.Id, self.device, objc.sel("newTextureWithDescriptor:"), .{desc});
    assert(self.scene_texture != null);
    keepPast(self);
}

/// Make `past_texture`. Its layers are as large as one of the scene's smaller
/// copies, so that filling one is a plain copy.
fn keepPast(self: *Renderer) void {
    assert(self.scene_texture != null);
    assert(self.past_texture == null);
    const width: u32 = @intFromFloat(self.drawable_pixels.width);
    const height: u32 = @intFromFloat(self.drawable_pixels.height);
    self.past_level = 0;
    while (height >> @intCast(self.past_level) > limits.PAST_ROWS_MAX) self.past_level += 1;
    const desc = objc.msg(objc.Id, objc.cls("MTLTextureDescriptor"), objc.sel("texture2DDescriptorWithPixelFormat:width:height:mipmapped:"), .{
        @as(c_ulong, @backingInt(self.color_format)),
        @as(c_ulong, @max(width >> @intCast(self.past_level), 1)),
        @as(c_ulong, @max(height >> @intCast(self.past_level), 1)),
        @as(bool, false),
    });
    assert(desc != null);
    objc.msg(void, desc, objc.sel("setTextureType:"), .{@as(c_ulong, @backingInt(metal_api.MTLTextureType.type_2d_array))});
    objc.msg(void, desc, objc.sel("setArrayLength:"), .{@as(c_ulong, limits.PAST_PICTURES)});
    objc.msg(void, desc, objc.sel("setUsage:"), .{@as(c_ulong, @backingInt(metal_api.MTLTextureUsage.shader_read))});
    objc.msg(void, desc, objc.sel("setStorageMode:"), .{@as(c_ulong, @backingInt(metal_api.MTLStorageMode.private))});
    self.past_texture = objc.msg(objc.Id, self.device, objc.sel("newTextureWithDescriptor:"), .{desc});
    assert(self.past_texture != null);
}

/// Copy the finished scene into layer `picture` of `past_texture`.
pub fn takePicture(self: *const Renderer, command_buffer: objc.Id, picture: u32) void {
    assert(self.past_texture != null);
    assert(picture < limits.PAST_PICTURES);
    const corner: metal_api.MTLOrigin = .{ .x = 0, .y = 0, .z = 0 };
    const size: metal_api.MTLSize = .{
        .width = objc.msg0(c_ulong, self.past_texture, objc.sel("width")),
        .height = objc.msg0(c_ulong, self.past_texture, objc.sel("height")),
        .depth = 1,
    };

    const encoder = objc.msg0(objc.Id, command_buffer, objc.sel("blitCommandEncoder"));
    assert(encoder != null);
    defer objc.msg0(void, encoder, objc.sel("endEncoding"));

    objc.msg(void, encoder, objc.sel("copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:toTexture:destinationSlice:destinationLevel:destinationOrigin:"), .{
        self.scene_texture, @as(c_ulong, 0),       @as(c_ulong, self.past_level), corner, size,
        self.past_texture,  @as(c_ulong, picture), @as(c_ulong, 0),               corner,
    });
}

/// Build a `RenderTarget`-only `Memoryless` 2D texture
/// sized to `width x height`. The whole frame draws in one encoder
/// (`gfx/rg.zig`), so it never leaves tile memory: no bandwidth and
/// no 236 MB allocation at 5120x2880 with four samples a pixel.
///
/// Out-of-line so the call site is one line and the verbose
/// descriptor wiring stays out of `Renderer.initInPlace`.
fn createTileTexture(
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
        @as(c_ulong, @backingInt(format)),
        width,
        height,
        @as(bool, false),
    });
    assert(desc != null);

    // Explicit usage + storage (CLAUDE rule 19).
    const set_usage = objc.sel("setUsage:");
    objc.msg(void, desc, set_usage, .{
        @as(c_ulong, @backingInt(metal_api.MTLTextureUsage.render_target)),
    });

    const set_storage_mode = objc.sel("setStorageMode:");
    objc.msg(void, desc, set_storage_mode, .{
        @as(c_ulong, @backingInt(metal_api.MTLStorageMode.memoryless)),
    });

    const set_texture_type = objc.sel("setTextureType:");
    objc.msg(void, desc, set_texture_type, .{
        @as(c_ulong, @backingInt(metal_api.MTLTextureType.type_2d_multisample)),
    });

    const set_sample_count = objc.sel("setSampleCount:");
    objc.msg(void, desc, set_sample_count, .{@as(c_ulong, limits.EDGE_SAMPLES)});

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
        @backingInt(metal_api.MTLPixelFormat.bgra8unorm_srgb),
    });

    // Match the panel's pixel density. Without this, the layer renders
    // at 1× and Core Animation upscales — visible blurriness on Retina.
    const set_contents_scale = objc.sel("setContentsScale:");
    objc.msg(void, layer, set_contents_scale, .{scale_factor});

    // Vsync on. Phase 1 cadence comes from `nextDrawable` blocking
    // until the system has a drawable to give us. Phase 6 will revisit.
    if (!on_phone) objc.msg(void, layer, objc.sel("setDisplaySyncEnabled:"), .{@as(bool, true)});

    // Drawable-pool depth: start at 2, one under the CAMetalLayer default,
    // so `nextDrawable` blocks near scanout and input is latched late.
    // `setDrawableCount` adds the spare if the display returns buffers
    // late. See `limits.MAX_DRAWABLES`.
    const set_max_drawables = objc.sel("setMaximumDrawableCount:");
    objc.msg(void, layer, set_max_drawables, .{@as(c_ulong, limits.DRAWABLES_START)});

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
