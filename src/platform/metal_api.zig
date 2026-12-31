//! Metal API type definitions for frag.
//!
//! Hand-rolled clean Zig types that mirror `<Metal/Metal.h>`. Inspired
//! by the gooey1 sibling at `gooey/src/platform/macos/metal/api.zig`,
//! reduced to the subset Phase 1 actually exercises:
//!
//!   - `MTLClearColor` / `MTLViewport` for clear-pass setup
//!   - `MTLLoadAction` / `MTLStoreAction` for the render-pass descriptor
//!   - `MTLPixelFormat` for layer configuration
//!   - `CGSize` for `setDrawableSize:`
//!   - `MTLCreateSystemDefaultDevice` extern
//!
//! Later phases will extend this file with vertex descriptors, blend
//! state, and pipeline-creation types — but every addition is gated on
//! "we're about to use it", per CLAUDE rule 1 (zero technical debt).
//!
//! All sizes/alignments match Apple's documented ABI for arm64 macOS.
//! Reference: <https://developer.apple.com/documentation/metal>

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

comptime {
    assert(builtin.target.cpu.arch == .aarch64);
    assert(builtin.target.os.tag.isDarwin());
}

// =============================================================================
// Geometry types (CoreGraphics + Metal)
// =============================================================================

/// `CGFloat` on arm64 macOS is `double`. `CGSize` is `(double, double)`.
/// We reproduce it here to avoid pulling in a CoreGraphics header.
pub const CGSize = extern struct {
    width: f64,
    height: f64,
};

pub const CGPoint = extern struct {
    x: f64,
    y: f64,
};

pub const CGRect = extern struct {
    origin: CGPoint,
    size: CGSize,
};

/// `NSRange` — `(NSUInteger location, NSUInteger length)`. Both are
/// `unsigned long` (8 bytes) on arm64 macOS, so this is two `c_ulong`.
/// Passed by value to `-[MTLCounterSampleBuffer resolveCounterRange:]`
/// (perf tier 1b). Reproduced here to avoid pulling in a Foundation
/// header; the C ABI passes the 16-byte aggregate in two GPRs, which
/// the `objc.msg` call-site cast handles like any other extern struct.
pub const NSRange = extern struct {
    location: c_ulong,
    length: c_ulong,
};

/// `<https://developer.apple.com/documentation/metal/mtlclearcolor>`.
/// Four doubles. Used for `setClearColor:` on a render-pass descriptor.
pub const MTLClearColor = extern struct {
    red: f64,
    green: f64,
    blue: f64,
    alpha: f64,

    pub fn init(r: f64, g: f64, b: f64, a: f64) MTLClearColor {
        return .{ .red = r, .green = g, .blue = b, .alpha = a };
    }
};

/// `<https://developer.apple.com/documentation/metal/mtlsize>`.
pub const MTLSize = extern struct {
    width: c_ulong,
    height: c_ulong,
    depth: c_ulong,
};

comptime {
    assert(@sizeOf(MTLSize) == 24);
}

/// `<https://developer.apple.com/documentation/metal/mtlorigin>`.
pub const MTLOrigin = extern struct {
    x: c_ulong,
    y: c_ulong,
    z: c_ulong,
};

comptime {
    assert(@sizeOf(MTLOrigin) == 24);
}

/// `<https://developer.apple.com/documentation/metal/mtlviewport>`.
pub const MTLViewport = extern struct {
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    znear: f64,
    zfar: f64,
};

// =============================================================================
// Enums
// =============================================================================

/// `<https://developer.apple.com/documentation/metal/mtlcountersamplingpoint>`.
/// Where in the GPU pipeline a `MTLCounterSampleBuffer` sample may be
/// taken. Apple Silicon supports **stage-boundary** sampling (start of
/// vertex stage, end of fragment stage) for render encoders; the
/// draw/dispatch/blit/tile boundaries are for other GPU families. Tier
/// 1b queries `supportsCounterSampling:` with `at_stage_boundary`
/// before wiring anything up and no-ops the whole feature when it's
/// unsupported (open question on counter-set availability).
pub const MTLCounterSamplingPoint = enum(c_ulong) {
    at_stage_boundary = 0,
    at_draw_boundary = 1,
    at_blit_boundary = 2,
    at_dispatch_boundary = 3,
    at_tile_dispatch_boundary = 4,
};

/// `MTLCounterDontSample` (`NSUIntegerMax`) — written into a stage's
/// sample index on a `MTLRenderPassSampleBufferAttachmentDescriptor`
/// to mean "do not take a timestamp at this stage boundary". Tier 1b
/// times only the vertex-start → fragment-end span, so the two
/// interior boundaries are set to this sentinel.
pub const MTL_COUNTER_DONT_SAMPLE: c_ulong = std.math.maxInt(c_ulong);

/// `MTLCounterErrorValue` (`UINT64_MAX`) — the value a resolved
/// timestamp carries when the GPU could not record it (e.g. the pass
/// stage never executed). Tier 1b's resolve loop drops any sample that
/// reads as this sentinel rather than feeding garbage into the ring.
pub const MTL_COUNTER_ERROR_VALUE: u64 = std.math.maxInt(u64);

// Compile-time check: ObjC `NSUInteger` and our enum tag size must match.
// On arm64 macOS, `NSUInteger` is `unsigned long` (8 bytes / `c_ulong`).
comptime {
    assert(@sizeOf(c_ulong) == 8);
}

/// `<https://developer.apple.com/documentation/metal/mtldepthclipmode>`.
/// What happens to geometry in front of or behind the depth range.
pub const MTLDepthClipMode = enum(c_ulong) {
    clip = 0,
    clamp = 1,
};

/// `<https://developer.apple.com/documentation/metal/mtlloadaction>`.
/// What to do with the contents of an attachment when a render pass starts.
pub const MTLLoadAction = enum(c_ulong) {
    dont_care = 0,
    load = 1,
    clear = 2,
};

/// `<https://developer.apple.com/documentation/metal/mtlstoreaction>`.
/// What to do with the contents of an attachment when a render pass ends.
pub const MTLStoreAction = enum(c_ulong) {
    dont_care = 0,
    store = 1,
    multisample_resolve = 2,
    store_and_multisample_resolve = 3,
    unknown = 4,
    custom_sample_depth_store = 5,
};

/// `<https://developer.apple.com/documentation/metal/mtlpixelformat>`.
/// Subset relevant to Phase 1 + 6.1 — `bgra8unorm_srgb` for the
/// CAMetalLayer color attachment, `depth32float` for the depth
/// attachment. `bgra10_xr_srgb` is a
/// future option for Display P3 wide-gamut output (Phase 6.3),
/// listed here to keep the option open without the runtime cost.
pub const MTLPixelFormat = enum(c_ulong) {
    invalid = 0,
    r8unorm = 10,
    r32float = 55,
    bgra8unorm = 80,
    bgra8unorm_srgb = 81,
    rgba16float = 115,
    bgr10a2unorm = 94,
    bgra10_xr = 552,
    bgra10_xr_srgb = 553,
    depth16unorm = 250,
    depth32float = 252,
};

// =============================================================================
// Phase 6.1 — pipeline / draw / depth / texture types
// =============================================================================
//
// Every value is spelled out as a literal Apple constant. The Metal
// headers' enum integer values are part of their stable ABI; the
// names map 1:1 to `<Metal/MTLTypes.h>` and friends.

/// `<https://developer.apple.com/documentation/metal/mtlprimitivetype>`.
pub const MTLPrimitiveType = enum(c_ulong) {
    point = 0,
    line = 1,
    line_strip = 2,
    triangle = 3,
    triangle_strip = 4,
};

/// `MTLDataType`. The only type that `gfx/pipelines.zig` sets a function
/// constant of.
pub const MTLDataType = enum(c_ulong) {
    uint = 33,
};

/// `<https://developer.apple.com/documentation/metal/mtlindextype>`.
/// `maps.active.indices` is `[]const u32`, so we always bind `uint32`.
pub const MTLIndexType = enum(c_ulong) {
    uint16 = 0,
    uint32 = 1,
};

/// `<https://developer.apple.com/documentation/metal/mtlcomparefunction>`.
/// Phase 6.1's depth state uses `less` (closer fragments win, far
/// plane is +z), `setDepthWriteEnabled:true`. Listed values are 0..7.
pub const MTLCompareFunction = enum(c_ulong) {
    never = 0,
    less = 1,
    equal = 2,
    less_equal = 3,
    greater = 4,
    not_equal = 5,
    greater_equal = 6,
    always = 7,
};

/// `<https://developer.apple.com/documentation/metal/mtlcullmode>`.
/// We cull `back` faces — every brush in `geom/comptime.zig` emits
/// counter-clockwise winding when viewed from outside the solid.
pub const MTLCullMode = enum(c_ulong) {
    none = 0,
    front = 1,
    back = 2,
};

/// `<https://developer.apple.com/documentation/metal/mtlwinding>`.
/// Apple Metal default is `clockwise` (= front-facing). The geom
/// generators emit CCW winding, so we set `counter_clockwise` at PSO
/// build time. Don't take the default — CLAUDE rule 19.
pub const MTLWinding = enum(c_ulong) {
    clockwise = 0,
    counter_clockwise = 1,
};

/// `<https://developer.apple.com/documentation/metal/mtlstoragemode>`.
/// On Apple Silicon, `shared` puts the buffer in unified memory
/// directly addressable by both CPU and GPU — no copy on submit.
/// `private` is GPU-only (used for the depth texture, since the CPU
/// never reads it back). Bits 4..5 of `MTLResourceOptions`.
pub const MTLStorageMode = enum(c_ulong) {
    shared = 0,
    managed = 1,
    private = 2,
    memoryless = 3,
};

/// `<https://developer.apple.com/documentation/metal/mtlresourceoptions>`.
/// Bitmask. Phase 6.1 only needs `storage_mode_shared` (= 0) for the
/// vertex/index/AO buffers. The depth texture goes through
/// `MTLTextureDescriptor.setStorageMode:` and so doesn't use this.
pub const MTLResourceOptions = enum(c_ulong) {
    storage_mode_shared = 0,
    storage_mode_managed = 1 << 4, // 16
    storage_mode_private = 2 << 4, // 32
    storage_mode_memoryless = 3 << 4, // 48
};

/// `<https://developer.apple.com/documentation/metal/mtltextureusage>`.
/// Bitmask. Phase 6.1's depth texture is a `render_target` (written
/// during the pass, never sampled) — explicit usage opt-in lets the
/// driver pick the best storage layout. We OR shader_read in for
/// completeness only when we actually sample it (Phase 6.3 shadow).
pub const MTLTextureUsage = enum(c_ulong) {
    unknown = 0,
    shader_read = 1,
    shader_write = 2,
    render_target = 4,
    pixel_format_view = 16,
};

/// `<https://developer.apple.com/documentation/metal/mtltexturetype>`.
pub const MTLTextureType = enum(c_ulong) {
    type_1d = 0,
    type_2d = 2,
    type_2d_array = 3,
    type_2d_multisample = 4,
    type_3d = 7,
};

/// `<https://developer.apple.com/documentation/metal/mtlblendfactor>`.
/// Listed for Phase 6.1's PSO descriptor (we explicitly set
/// `setBlendingEnabled:NO`, but spell out blend factors at build time
/// per CLAUDE rule 19 to make the opaque-pass intent surface in
/// review). Decals/FX in Phase 7 will use real blend factors.
pub const MTLBlendFactor = enum(c_ulong) {
    zero = 0,
    one = 1,
    source_color = 2,
    one_minus_source_color = 3,
    source_alpha = 4,
    one_minus_source_alpha = 5,
    destination_color = 6,
    one_minus_destination_color = 7,
    destination_alpha = 8,
    one_minus_destination_alpha = 9,
};

/// `<https://developer.apple.com/documentation/metal/mtlcolorwritemask>`.
/// We always write all four channels in Phase 6.1 (= 15 = `0xF`).
pub const MTLColorWriteMask = enum(c_ulong) {
    none = 0,
    red = 1,
    green = 2,
    blue = 4,
    alpha = 8,
    all = 15,
};

// =============================================================================
// Extern: Metal framework entry points
// =============================================================================

/// Create the system's default Metal device. Returns `null` on systems
/// without Metal support — but on Apple Silicon this is unreachable, so
/// we assert non-null at the call site.
///
/// Note: this is the only Metal framework function we call as a C
/// function. Everything else flows through `objc_msgSend`.
pub extern "c" fn MTLCreateSystemDefaultDevice() ?*anyopaque;

// =============================================================================
// Tests
// =============================================================================

test "MTLClearColor layout matches ABI" {
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(MTLClearColor));
    try std.testing.expectEqual(@as(usize, 8), @alignOf(MTLClearColor));
}

test "CGSize layout matches ABI" {
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(CGSize));
    try std.testing.expectEqual(@as(usize, 8), @alignOf(CGSize));
}

test "CGRect layout matches ABI" {
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(CGRect));
    try std.testing.expectEqual(@as(usize, 8), @alignOf(CGRect));
}

test "MTLLoadAction enum values match Apple constants" {
    try std.testing.expectEqual(@as(c_ulong, 0), @backingInt(MTLLoadAction.dont_care));
    try std.testing.expectEqual(@as(c_ulong, 2), @backingInt(MTLLoadAction.clear));
}
