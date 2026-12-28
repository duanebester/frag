//! MSL shader strings + matching Zig uniform ABI.
//!
//! What's in here
//! --------------
//! Five null-terminated MSL sources, each carrying its own vertex +
//! fragment entry points, and the Zig `extern struct` ABIs that mirror
//! the MSL structs byte-for-byte (each pinned by a comptime
//! `@sizeOf`/`@alignOf`/`@offsetOf` block):
//!
//! 1. `opaque_msl` (`opaque_vertex`/`opaque_fragment`) -- the
//!    static-lit opaque pass; ABI `FrameUniforms`.
//! 2. `hud_msl` (`hud_vertex`/`hud_fragment`) -- the HUD overlay
//!    pass; ABIs `HudInstance` + `HudUniforms`.
//! 3. `fx_msl` (`fx_vertex`/`fx_fragment`) -- the FX pass (decals,
//!    tracers, hit sparks); ABIs `FxInstance` + `FxUniforms`.
//! 4. `peer_msl` (`peer_vertex`/`peer_fragment`) -- the player and
//!    bot pass, in `peers.metal`; ABIs `PeerInstance` + `PeerUniforms`.
//! 5. `viewmodel_msl` (`viewmodel_vertex`/`viewmodel_fragment`) -- the
//!    first-person rifle, in `viewmodel.metal`; ABI `ViewmodelUniforms`.
//!
//! Each producer fills its uniforms/instances per frame and binds
//! them at the buffer slots documented next to each MSL source.
//!
//! Why MSL is here as a string and not a precompiled metallib
//! ----------------------------------------------------------
//! `frag` ships a single executable with no external assets.
//! Compiling MSL at process init takes a handful of
//! milliseconds (Apple's frontend is fast on small shaders) and lets
//! us keep one source-of-truth for the GPU code visible right next
//! to the Zig data layout. Phase 6.3 may add a build-time `xcrun
//! metal` step that produces a `.metallib` blob baked into `.rodata`,
//! but for the v1 box map (~50 lines of MSL) the compile cost is
//! invisible against startup latency.
//!
//! Why `float4` everywhere instead of `float3`
//! -------------------------------------------
//! MSL `float3` has size 12 and alignment 16, which means a struct
//! containing `float3 a; float b;` packs into 16 bytes -- different
//! from Zig's `extern struct { Vec3 a; f32 b; }` which is 20 bytes
//! (Zig's `Vec3` is `@Vector(4, f32)`, size 16). Using `float4`
//! everywhere (and packing scalars into the unused lanes) makes the
//! ABI identical on both sides without std140-style padding rules.
//!
//! Buffer-binding ABI (no vertex descriptor)
//! ------------------------------------------
//!   buffer(0): `device const Vertex* vertices`   -- from `core/mesh.zig`
//!   buffer(1): `device const float*  ao_pool`    -- from `geom/ao.zig`
//!   buffer(2): `constant FrameUniforms& U`       -- from this file
//!
//! The vertex shader indexes both arrays by `[[vertex_id]]`. We
//! deliberately skip `MTLVertexDescriptor` + `[[stage_in]]` because
//! the buffer-binding form lets the MSL `struct Vertex` mirror the
//! Zig `extern struct Vertex` 1:1; no impedance mismatch to debug.
//!
//! Lighting model
//! --------------
//! `final = albedo * mix(1, ao, ao_strength) * (ambient + (1 - ambient) * lambert)`
//! where `lambert = max(dot(n, -sun_dir), 0)`, then graded by facing for
//! the Mirror's Edge look: up-facing surfaces (floors, walkable tops)
//! are scaled darker, and down-facing ones (the ceiling) glow like light
//! panels instead of sitting in shadow. Facing blends over a band of
//! `n.z`, so ramps land between floor and wall. The geom generators
//! emit outward-facing normals; `maps.active.sun_dir` points *from*
//! the sun *toward* the world (Phase 5 convention). Output is in
//! linear space; sRGB encoding happens implicitly via the layer's
//! `bgra8unorm_srgb` pixel format.

const std = @import("std");
const assert = std.debug.assert;

const bot_proxy = @import("../geom/bot_proxy.zig");
const hog = @import("../geom/hog.zig");
const hog_field = @import("../maps/hog_field.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const rifle = @import("../geom/rifle.zig");

// =============================================================================
// FrameUniforms -- Zig side
// =============================================================================

/// Per-frame uniforms bound at MSL buffer slot 2. Layout matches the
/// MSL `FrameUniforms` struct in `opaque_msl` byte-for-byte: every
/// field is a `Vec4` (or `Mat4`, which is four `Vec4`s), so the
/// struct is naturally 16-aligned with no padding holes.
///
/// Field meanings:
///   * `view_proj`: `proj * view` matrix; transforms world to clip.
///   * `sun_dir.xyz`: unit direction *from sun toward world* (Lambert
///     uses `dot(n, -sun_dir)`). `.w` is how much of the way to full night
///     it is on the hog field, and 0 elsewhere.
///   * `albedo.xyz`: base linear-space color of the level surfaces.
///     `.w` is unused, must be 0.
///   * `params.x`: ambient floor in `[0, 1]`. 0 = pitch-black shadow.
///   * `params.y`: AO strength in `[0, 1]`. 0 = no AO modulation,
///     1 = full per-vertex AO.
///   * `params.z`: floor albedo scale in `(0, 1]`, applied to up-facing
///     surfaces. Darker floors ground the bright walls.
///   * `params.w`: ceiling glow in `[0, 1]`: the lit level of
///     down-facing surfaces, which the sun never reaches.
///   * `sky.xyz`: ambient tint from above, and the fog color. `.w`:
///     fog density per metre (exponential fog).
///   * `ground.xyz`: ambient tint from below (warm floor bounce). `.w`
///     unused, must be 0.
pub const FrameUniforms = extern struct {
    view_proj: math.Mat4,
    sun_dir: math.Vec4,
    albedo: math.Vec4,
    params: math.Vec4,
    sky: math.Vec4,
    ground: math.Vec4,
};

comptime {
    // Pinned size + offsets so a future field addition has to update
    // both Zig and MSL at the same time, not silently drift. CLAUDE
    // rule 3 -- split assertions for precise failure info.
    assert(@sizeOf(FrameUniforms) == 64 + 16 * 5);
    assert(@sizeOf(FrameUniforms) == 144);
    assert(@alignOf(FrameUniforms) == 16);
    assert(@offsetOf(FrameUniforms, "view_proj") == 0);
    assert(@offsetOf(FrameUniforms, "sun_dir") == 64);
    assert(@offsetOf(FrameUniforms, "albedo") == 80);
    assert(@offsetOf(FrameUniforms, "params") == 96);
    assert(@offsetOf(FrameUniforms, "sky") == 112);
    assert(@offsetOf(FrameUniforms, "ground") == 128);
}

// =============================================================================
// Default uniform values
// =============================================================================

/// Default lighting: a near-white albedo (high-key, Mirror's Edge), a 25% ambient
/// floor (so unlit faces aren't pitch black on a 16:9 panel where the
/// black point is visibly grey), and full AO modulation. Tunable from
/// the engine if a level dictates.
pub const default_albedo: math.Vec4 = math.Vec4.init(0.95, 0.95, 0.93, 0.0);
pub const default_ambient: f32 = 0.25;
/// The level's ambient floor, higher than players' `default_ambient`:
/// the Mirror's Edge look is high-key, and vertical walls catch little
/// of a high sun, so at 25% they settled at a muddy mid grey. Players
/// keep 25%, which leaves bots darker than the white walls behind them
/// and easy to pick out.
pub const level_ambient: f32 = 0.75;
pub const default_ao_strength: f32 = 1.0;
/// Floors at 30% of the wall albedo: a mid grey after sRGB encoding,
/// dark enough that the white geometry above reads as the bright part.
pub const default_floor_scale: f32 = 0.30;
/// The ceiling sits at 95% of the wall albedo regardless of the sun,
/// like an overcast skylight, the brightest surface in view.
pub const default_ceiling_glow: f32 = 0.95;

/// Shadowed faces pick up a cool sky tint from above and a warm bounce
/// from below, the cheap stand-in for baked global illumination that
/// keeps an all-white level from reading flat. Each averages ~1 so the
/// ambient floor's overall level is unchanged.
pub const default_sky: math.Vec4 = math.Vec4.init(0.88, 0.94, 1.06, default_fog_density);
pub const default_ground: math.Vec4 = math.Vec4.init(1.08, 1.0, 0.90, 0.0);
/// Exponential fog: 1 - exp(-0.005 x 60) ≈ 26% at 60 m, the far end of
/// the arena, toward the sky color. Light enough that no sightline is
/// hidden; players are drawn by a separate pass with no fog, so an
/// enemy never fades.
pub const default_fog_density: f32 = 0.005;

comptime {
    assert(default_fog_density >= 0.0);
    assert(default_floor_scale > 0.0);
    assert(default_floor_scale <= 1.0);
    assert(default_ceiling_glow <= 1.0);
}

// =============================================================================
// MSL source -- opaque pass
// =============================================================================

/// Vertex + fragment shader source for the opaque pass. Null-terminated
/// because `[NSString stringWithUTF8String:]` requires a C string;
/// `[:0]const u8` makes the slice usable as both a sized blob and a
/// null-terminated pointer.
///
/// The multiline-literal form produces one linear `.rodata` blob --
/// no runtime fix-up. An MSL syntax error here surfaces as a
/// `newLibraryWithSource:` failure during `OpaquePso.initInPlace`,
/// which we propagate to the caller as `error.MslCompileFailed`.
pub const opaque_common =
    \\#include <metal_stdlib>
    \\using namespace metal;
    \\
    \\// Mirrors Zig `core/mesh.zig` `Vertex` (32 B = float4 + float4).
    \\// `position.xyz` and `normal.xyz` are the meaningful lanes;
    \\// `.w` is zero-padded by the comptime geom generators.
    \\struct Vertex {
    \\    float4 position;
    \\    float4 normal;
    \\};
    \\
    \\// Mirrors Zig `gfx/shaders.zig` `FrameUniforms` (144 B).
    \\struct FrameUniforms {
    \\    float4x4 view_proj;
    \\    float4   sun_dir;
    \\    float4   albedo;
    \\    float4   params; // x=ambient, y=ao_strength, z=floor_scale, w=ceiling_glow
    \\    float4   sky;    // xyz=ambient from above + fog color, w=fog density
    \\    float4   ground; // xyz=ambient from below
    \\};
    \\
    \\// Linear albedo per `geom/bake.zig` `Material`, indexed by the id the
    \\// bake writes into `normal.w`. Entry 0 (plain) is replaced by
    \\// `U.albedo` so the level's base color stays tunable per frame.
    \\constant float3 MATERIAL_ALBEDO[4] = {
    \\    float3(0.95, 0.95, 0.93), // plain: near-white (U.albedo wins)
    \\    float3(0.90, 0.50, 0.03), // runner: yellow
    \\    float3(0.04, 0.28, 0.80), // west: blue
    \\    float3(0.78, 0.03, 0.02), // east: red
    \\};
    \\
    \\// What solid geometry leaves behind: its colour, and how far away it
    \\// is along the view axis, for `fx_msl` to project bullet holes onto.
    \\// Negative on what moves, which takes no holes.
    \\struct Surface {
    \\    float4 color [[color(0)]];
    \\    float depth [[color(1)]];
    \\};
    \\
    \\struct VsOut {
    \\    float4 position [[position]];
    \\    float3 normal;
    \\    float  ao;
    \\    float  view_depth;
    \\    uint   material [[flat]];
    \\};
    \\
;

pub const opaque_msl: [:0]const u8 = opaque_common ++ opaque_light ++
    \\vertex VsOut opaque_vertex(
    \\    uint vid                              [[vertex_id]],
    \\    device   const Vertex*       vertices [[buffer(0)]],
    \\    device   const float*        ao_pool  [[buffer(1)]],
    \\    constant const FrameUniforms& U       [[buffer(2)]])
    \\{
    \\    VsOut out;
    \\    float3 world_pos = vertices[vid].position.xyz;
    \\    out.position = U.view_proj * float4(world_pos, 1.0);
    \\    out.normal   = vertices[vid].normal.xyz;
    \\    out.ao       = ao_pool[vid];
    \\    // Clip w is the view-space distance along the camera axis.
    \\    out.view_depth = out.position.w;
    \\    out.material = min(uint(vertices[vid].normal.w), 3u);
    \\    return out;
    \\}
    \\
    \\fragment Surface opaque_fragment(
    \\    VsOut in                              [[stage_in]],
    \\    constant const FrameUniforms& U       [[buffer(2)]])
    \\{
    \\    return { light_surface(in, U), in.view_depth };
    \\}
;

/// Both field and raster measurements use the same lighting and fog.
pub const opaque_light =
    \\inline float4 light_surface(VsOut in, constant const FrameUniforms& U)
    \\{
    \\    float3 n        = normalize(in.normal);
    \\    float  lambert  = saturate(dot(n, -U.sun_dir.xyz));
    \\    float  ambient  = U.params.x;
    \\    float  ao_str   = U.params.y;
    \\    float  ao       = mix(1.0, in.ao, ao_str);
    \\    // Hemisphere ambient: sky tint on up-facing, ground bounce on
    \\    // down-facing, blended by facing.
    \\    float3 hemi     = mix(U.ground.xyz, U.sky.xyz, n.z * 0.5 + 0.5);
    \\    float3 sun_lit  = ambient * hemi + (1.0 - ambient) * lambert;
    \\    // Facing grade. Up-facing blends toward the floor scale; down-
    \\    // facing replaces sun light with the ceiling glow. The 0.3-0.9
    \\    // band keeps walls untouched and puts 17-degree ramps near floor.
    \\    float  up       = smoothstep(0.3, 0.9, n.z);
    \\    float  down     = smoothstep(0.3, 0.9, -n.z);
    \\    // Only plain floors darken: a colored walkway stays saturated.
    \\    bool   plain    = in.material == 0u;
    \\    float  floor_k  = plain ? mix(1.0, U.params.z, up) : 1.0;
    \\    float3 level    = mix(sun_lit, float3(U.params.w), down) * floor_k;
    \\    float3 albedo   = plain ? U.albedo.xyz : MATERIAL_ALBEDO[in.material];
    \\    float3 lit      = albedo * ao * level;
    \\    float  fog      = 1.0 - exp(-U.sky.w * in.view_depth);
    \\    return float4(mix(lit, U.sky.xyz, fog), 1.0);
    \\}
;

/// MSL entry-point names. Used by `OpaquePso.initInPlace` to look up
/// the compiled functions. Pinned here because a typo on either side
/// is otherwise a runtime "function not found" failure deep inside
/// pipeline init -- having both names in one place catches the typo
/// at the test level.
pub const opaque_vertex_fn_name: [:0]const u8 = "opaque_vertex";
pub const opaque_fragment_fn_name: [:0]const u8 = "opaque_fragment";

// =============================================================================
// HUD -- Phase 6.2
// =============================================================================

/// What the fragment shader draws inside a HUD instance's rectangle.
pub const HudShape = extern struct {
    kind: Kind = .solid,
    /// `glyph` only: the letter's box in the atlas of `gfx/glyphs.zig`, in
    /// texels.
    atlas_origin: [2]u16 = .{ 0, 0 },
    atlas_size: [2]u16 = .{ 0, 0 },
    /// `arc` only: where on the ring the arc is centred, in radians
    /// clockwise from straight up.
    angle: f32 = 0,

    pub const Kind = enum(u32) {
        solid = 0,
        glyph = 1,
        arc = 2,
        /// Clear in the middle, full colour in the corners.
        edges = 3,
        disc = 4,
        /// The outer edge of a disc. `angle` is its thickness instead, as a
        /// share of the radius.
        ring = 5,
        /// Everything outside a circle in the middle. The rectangle covers
        /// the screen, and `angle` is the circle's radius instead, as a
        /// share of the rectangle's half height.
        scope = 6,
    };
};

/// Per-quad instance data for the HUD pass. One instance is one
/// colored axis-aligned rectangle in *pixel space* (top-left
/// origin: x grows right, y grows down). The vertex shader converts
/// pixel space to NDC using `HudUniforms.viewport_size`.
///
/// Layout matches the MSL `HudInstance` struct in `hud_msl`. Both
/// sides are 48 B = three 16-byte lanes; no padding holes.
///
/// Field meanings:
///   * `rect.x`, `rect.y`: top-left corner of the rectangle, pixels.
///   * `rect.z`: width  in pixels (`> 0`).
///   * `rect.w`: height in pixels (`> 0`).
///   * `color`: linear-space premultiplied RGBA. The HUD PSO uses
///     `(srcColor * 1) + (dstColor * (1 - srcAlpha))` blending, so
///     `color.rgb` should already be multiplied by `color.a` if you
///     want a non-stained look. The HUD producer (`gfx/hud.zig`)
///     emits straight-alpha values and a parallel pre-mul step is
///     deferred to the producer for clarity.
pub const HudInstance = extern struct {
    /// `(x, y, width, height)` in pixels. Top-left origin.
    rect: math.Vec4,
    /// Linear-space RGBA. `.a` controls blend weight.
    color: math.Vec4,
    shape: HudShape = .{},
};

comptime {
    // Pinned size + offsets so the MSL side and the producer (`hud.zig`)
    // see the same ABI. CLAUDE rule 3 -- split assertions.
    assert(@sizeOf(HudInstance) == 48);
    assert(@alignOf(HudInstance) == 16);
    assert(@offsetOf(HudInstance, "shape") == 32);
    assert(@sizeOf(HudShape) == 16);
    assert(@offsetOf(HudInstance, "rect") == 0);
    assert(@offsetOf(HudInstance, "color") == 16);
}

/// Per-frame uniforms for the HUD pass. Bound at MSL buffer slot 1
/// (slot 0 is the instance buffer). Two `Vec4` lanes = 32 B; identical
/// layout on both sides.
///
/// Field meanings:
///   * `viewport_size.xy`: drawable pixels (width, height). The
///     vertex shader divides pixel-space coords by this to get NDC.
///   * `viewport_size.zw`: reserved (set to 0). Phase 6.3's HUD will
///     use them for a global tint / fade alpha.
pub const HudUniforms = extern struct {
    viewport_size: math.Vec4,
};

comptime {
    assert(@sizeOf(HudUniforms) == 16);
    assert(@alignOf(HudUniforms) == 16);
    assert(@offsetOf(HudUniforms, "viewport_size") == 0);
}

/// HUD vertex + fragment shader. Six-corners-per-quad expansion via
/// `[[vertex_id]]` -- no vertex buffer needed, the shader synthesises
/// the unit-quad corners from `vid % 6`. Per-instance rect+color come
/// from the instance buffer at `[[buffer(0)]]`. This is the standard
/// "draw quads without a vertex buffer" pattern; it lets the HUD
/// producer keep one CPU-side array of `HudInstance` and bind it
/// directly via `setVertexBuffer:` (or `setVertexBytes:` for small
/// counts).
///
/// We do *not* use `triangle_strip` because we want one
/// `drawPrimitives:vertexStart:vertexCount:instanceCount:` call to
/// emit `instance_count` independent rectangles. With `triangle`
/// primitive type and `vertexCount = 6 * instance_count`... no wait,
/// instanced rendering replays the same N vertices per instance, so
/// `vertexCount = 6` and `instanceCount = N` is correct. The shader
/// uses `vid` (0..5) for the corner and `iid` for the instance index.
pub const hud_msl: [:0]const u8 =
    \\#include <metal_stdlib>
    \\using namespace metal;
    \\
    \\struct HudInstance {
    \\    float4 rect;  // x, y, w, h in pixels (top-left origin)
    \\    float4 color; // linear RGBA
    \\    uint4  shape; // kind, atlas origin, atlas size, arc angle
    \\};
    \\
    \\struct HudUniforms {
    \\    float4 viewport_size; // xy = (width, height) px; zw reserved
    \\};
    \\
    \\struct VsHudOut {
    \\    float4 position [[position]];
    \\    float4 color [[flat]];
    \\    uint4  shape [[flat]];
    \\    float2 uv;
    \\};
    \\
    \\// Six corners of the unit quad in (u, v) space. Two CCW tris
    \\// when the framebuffer's y axis grows down (pixel space) -- which
    \\// becomes CW after the y-flip into NDC. The HUD PSO disables
    \\// face culling so winding doesn't matter, but we keep CCW-in-uv
    \\// for consistency with the opaque pass.
    \\constant float2 hud_unit_quad[6] = {
    \\    float2(0.0, 0.0), float2(1.0, 0.0), float2(1.0, 1.0),
    \\    float2(0.0, 0.0), float2(1.0, 1.0), float2(0.0, 1.0),
    \\};
    \\
    \\vertex VsHudOut hud_vertex(
    \\    uint vid                                 [[vertex_id]],
    \\    uint iid                                 [[instance_id]],
    \\    device   const HudInstance*  instances  [[buffer(0)]],
    \\    constant const HudUniforms&  U          [[buffer(1)]])
    \\{
    \\    VsHudOut out;
    \\    HudInstance inst = instances[iid];
    \\    float2 uv  = hud_unit_quad[vid];
    \\    float2 px  = inst.rect.xy + uv * inst.rect.zw;
    \\    // Pixel space (top-left origin) -> NDC ([-1, 1], y up).
    \\    float2 ndc = (px / U.viewport_size.xy) * 2.0 - 1.0;
    \\    ndc.y = -ndc.y;
    \\    out.position = float4(ndc, 0.0, 1.0);
    \\    out.color    = inst.color;
    \\    out.shape    = inst.shape;
    \\    out.uv       = uv;
    \\    return out;
    \\}
    \\
    \\// How much of the shape covers this point, 0 to 1. Kinds match
    \\// `HudShape.Kind`.
    \\static float hud_coverage(uint4 shape, float2 uv, texture2d<float> letters) {
    \\    if (shape.x == 1) {
    \\        // Boxes sit on whole pixels, so this reads single texels, except
    \\        // on screens so tall that letters are stretched.
    \\        constexpr sampler smooth(coord::pixel, address::clamp_to_edge, filter::linear);
    \\        float2 origin = float2(shape.y & 0xffff, shape.y >> 16);
    \\        float2 size = float2(shape.z & 0xffff, shape.z >> 16);
    \\        return letters.sample(smooth, origin + uv * size, level(0)).r;
    \\    }
    \\    float2 p = uv * 2.0 - 1.0;
    \\    if (shape.x == 6) {
    \\        // Pixels are square, so their steps give the screen's shape.
    \\        float step_y = fwidth(p.y);
    \\        float away = length(float2(p.x * step_y / fwidth(p.x), p.y));
    \\        float radius = as_type<float>(shape.w);
    \\        return smoothstep(radius - step_y, radius + step_y, away);
    \\    }
    \\    if (shape.x >= 4) {
    \\        float away = length(p);
    \\        float soft = 2.0 * fwidth(p.x);
    \\        float disc = 1.0 - smoothstep(1.0 - soft, 1.0, away);
    \\        if (shape.x == 4) return disc;
    \\        float inner = 1.0 - as_type<float>(shape.w);
    \\        return disc * smoothstep(inner - soft, inner, away);
    \\    }
    \\    if (shape.x == 2) {
    \\        // Angle clockwise from up; y grows down in the rectangle.
    \\        float off = atan2(p.x, -p.y) - as_type<float>(shape.w);
    \\        off = abs(off - 2.0 * M_PI_F * round(off / (2.0 * M_PI_F)));
    \\        // Thick in the middle and pointed at both ends, so the eye
    \\        // goes to the direction itself.
    \\        float along = off / 0.42;
    \\        float half_thick = 0.065 * saturate(1.0 - along * along);
    \\        float edge = abs(length(p) - 0.93) - half_thick;
    \\        float soft = 0.008;
    \\        return half_thick > 0.0 ? 1.0 - smoothstep(-soft, soft, edge) : 0.0;
    \\    }
    \\    return smoothstep(0.55, 1.35, length(p));
    \\}
    \\
    \\fragment float4 hud_fragment(
    \\    VsHudOut in               [[stage_in]],
    \\    texture2d<float> letters [[texture(0)]])
    \\{
    \\    if (in.shape.x == 0) return in.color;
    \\    return in.color * hud_coverage(in.shape, in.uv, letters);
    \\}
;

pub const hud_vertex_fn_name: [:0]const u8 = "hud_vertex";
pub const hud_fragment_fn_name: [:0]const u8 = "hud_fragment";

// =============================================================================
// FX -- Phase 7 Pass 7.4
// =============================================================================

/// One instanced quad in world space. Used for decals (camera-facing
/// quads that find the surface behind them), tracers (thin streaks
/// from eye to contact, billboarded around the streak axis), and
/// muzzle flashes (camera-facing billboards at the eye).
///
/// Encoding
/// --------
/// The vertex shader treats the quad as `center + axis_u * (uv.x *
/// length_u) + axis_v * (uv.y * length_v)` where `uv` is one of
/// six unit-quad corners (±0.5, ±0.5). `axis_u`/`axis_v` are unit
/// vectors; the lengths live in `.w` of each. This lets the CPU
/// producer encode three different FX kinds with one struct shape
/// — the only difference is which world-space basis it picks.
///
/// `color` is **straight RGBA** in linear space; the FX shader
/// premultiplies in the fragment stage (a future refactor may move
/// this to the producer). Alpha drives the source-over blend; the
/// fragment output is `color.rgb * color.a + dst * (1 - color.a)`.
///
/// Layout matches the MSL `FxInstance` struct in `fx_msl`. Total
/// 64 B, 16-aligned; CLAUDE rule 3 — every offset pinned at
/// comptime so a future field add lights up the assertion at
/// compile time.
pub const FxInstance = extern struct {
    /// World-space center; `.w` is the `FxShape` the fragment shader
    /// cuts out of the quad.
    center: math.Vec4,
    /// World-space U-axis direction `xyz` + length-along-U in `.w`.
    /// For decals: any axis facing the camera, length = 2 * decal
    ///             radius. The shader projects onto the surface.
    /// For tracers: along-ray direction (origin -> end),
    ///             length = |end - origin|.
    /// For muzzle: camera-right, length = 2 * muzzle radius.
    axis_u: math.Vec4,
    /// World-space V-axis direction `xyz` + length-along-V in `.w`.
    /// For decals: the other camera-facing axis, same length.
    /// For tracers: billboard up-axis (perpendicular to streak
    ///              and view direction), length = 2 * tracer
    ///              radius.
    /// For muzzle: camera-up, length = 2 * muzzle radius.
    axis_v: math.Vec4,
    /// Linear-space straight-alpha RGBA. Fade scaling already baked
    /// in by the producer; the shader premultiplies in-fragment.
    color: math.Vec4,
};

/// What the fragment shader draws inside an FX quad. The values are
/// repeated in `fx_msl`.
///
/// A `puff` is fire that cools to smoke, and reads its color as heat in x,
/// a random number in y, the height of its center above the ground in z and
/// opacity in w. A `glow` lights the surfaces around its center. A `chunk`
/// is a jagged lump, and reads a random number in x and opacity in w. A
/// `wisp` is a soft stripe in its own color, which shows on white walls.
///
/// Puffs are drawn into a small image of their own (`smoke_fragment`). One
/// `smoke` then lays that over the scene. Its center and lengths are on the
/// screen, from -1 to 1, and it has no color.
pub const FxShape = enum(u8) { hole = 0, streak = 1, spark = 2, ball = 3, shell = 4, puff = 5, glow = 6, chunk = 7, wisp = 8, smoke = 9 };

comptime {
    assert(@sizeOf(FxInstance) == 64);
    assert(@alignOf(FxInstance) == 16);
    assert(@offsetOf(FxInstance, "center") == 0);
    assert(@offsetOf(FxInstance, "axis_u") == 16);
    assert(@offsetOf(FxInstance, "axis_v") == 32);
    assert(@offsetOf(FxInstance, "color") == 48);
}

/// Per-frame uniforms for the FX pass. Same `view_proj` matrix as
/// the opaque pass but in its own struct so a future bloom or
/// tone-mapping uniform can land in the FX path without disturbing
/// the opaque pass's ABI.
pub const FxUniforms = extern struct {
    view_proj: math.Mat4,
    /// Camera position; `.w` is 1 while a look is worn (`look.zig`), else 0.
    eye: math.Vec4,
    /// `x` is how far away the middle of all smoke is. The smoke's distances
    /// count from there, because their squares are kept in 16 bits, which is
    /// too coarse for those from the eye. The rest is unused.
    smoke: math.Vec4,
};

comptime {
    assert(@sizeOf(FxUniforms) == 96);
    assert(@alignOf(FxUniforms) == 16);
}

/// FX vertex + fragment shader. Six-corners-per-quad expansion via
/// `[[vertex_id]]`, instanced by `[[instance_id]]`. The vertex
/// shader builds the quad in world space from the per-instance
/// basis and projects via `view_proj`; the fragment shader emits a
/// premultiplied source-over color.
pub const fx_msl: [:0]const u8 = std.fmt.comptimePrint(
    "constant unsigned int TILE_WIDTH = {d}, TILE_HEIGHT = {d};\n",
    .{ limits.TILE_WIDTH, limits.TILE_HEIGHT },
) ++
    \\#include <metal_stdlib>
    \\using namespace metal;
    \\
    \\struct Pixel {
    \\    float4 color [[color(0)]];
    \\    float surface [[color(1)]];
    \\};
    \\
    \\// Runs between the scene and the effects: one depth per pixel, moved to
    \\// where the effects can read it. If they read the attachment itself, Metal
    \\// would run them once for each sample, at four times the cost. One sample
    \\// will do, because smoke and light have soft edges.
    \\kernel void fx_depths(
    \\    imageblock<Pixel, imageblock_layout_implicit> pixels,
    \\    threadgroup float* depths [[threadgroup(0)]],
    \\    ushort2 at [[thread_position_in_threadgroup]])
    \\{
    \\    depths[at.y * TILE_WIDTH + at.x] = pixels.read(at, 0, imageblock_data_rate::sample).surface;
    \\}
    \\
    \\struct FxInstance {
    \\    float4 center;  // xyz = world position, w = shape
    \\    float4 axis_u;  // xyz = unit U-axis, w = length along U
    \\    float4 axis_v;  // xyz = unit V-axis, w = length along V
    \\    float4 color;   // straight-alpha linear RGBA
    \\};
    \\
    \\struct FxUniforms {
    \\    float4x4 view_proj;
    \\    float4 eye;
    \\    float4 smoke;
    \\};
    \\
    \\constant uint HOLE = 0, STREAK = 1, BALL = 3, SHELL = 4, PUFF = 5, GLOW = 6, CHUNK = 7, WISP = 8, SMOKE = 9;
    \\
    \\struct VsFxOut {
    \\    float4 position [[position]];
    \\    float4 color [[flat]];
    \\    float3 place; // xy = place in the quad, -1 to 1; y is scaled by z
    \\    uint shape [[flat]];
    \\    // Holes only: the line of sight, its length along the view axis,
    \\    // and the hole as an offset from the eye with its radius in w.
    \\    float3 ray;
    \\    float depth;
    \\    float4 hole [[flat]];
    \\};
    \\
    \\// Six corners of a centred unit quad in (u, v) ∈ [-0.5, 0.5].
    \\// Two CCW tris when looking down -axis_u × axis_v; the FX PSO
    \\// disables face culling, so either winding shows.
    \\constant float2 fx_unit_quad[6] = {
    \\    float2(-0.5, -0.5), float2(+0.5, -0.5), float2(+0.5, +0.5),
    \\    float2(-0.5, -0.5), float2(+0.5, +0.5), float2(-0.5, +0.5),
    \\};
    \\
    \\vertex VsFxOut fx_vertex(
    \\    uint vid                                [[vertex_id]],
    \\    uint iid                                [[instance_id]],
    \\    device   const FxInstance*  instances  [[buffer(0)]],
    \\    constant const FxUniforms&  U          [[buffer(1)]])
    \\{
    \\    VsFxOut out;
    \\    FxInstance inst = instances[iid];
    \\    float2 uv = fx_unit_quad[vid];
    \\    float3 world_pos = inst.center.xyz
    \\                     + inst.axis_u.xyz * (inst.axis_u.w * uv.x)
    \\                     + inst.axis_v.xyz * (inst.axis_v.w * uv.y);
    \\    out.shape    = uint(inst.center.w);
    \\    out.place    = float3(uv * 2.0, 1.0);
    \\    out.hole     = float4(inst.center.xyz - U.eye.xyz, 0.5 * inst.axis_u.w);
    \\    // Pull the quad to the near side of the sphere, so the wall cannot
    \\    // hide it but anything in front still does. It stays ahead of an eye
    \\    // inside the sphere, where it covers everything on that side.
    \\    if (out.shape == HOLE || out.shape == GLOW) {
    \\        float away = length(out.hole.xyz);
    \\        world_pos -= out.hole.xyz / max(away, 1e-4) * min(out.hole.w, max(away - 0.2, 0.0));
    \\    }
    \\    if (out.shape == STREAK) {
    \\        // Draw every streak as wide as it would look from 4 m. At true
    \\        // size it is a fat wedge by the muzzle and vanishes far away.
    \\        // Width follows depth, so `place` carries depth to undo it.
    \\        float3 along = inst.center.xyz + inst.axis_u.xyz * (inst.axis_u.w * uv.x);
    \\        float depth = (U.view_proj * float4(along, 1.0)).w;
    \\        world_pos = along + inst.axis_v.xyz * (inst.axis_v.w * uv.y * depth / 4.0);
    \\        out.place.yz = float2(uv.y * 2.0 * depth, depth);
    \\    }
    \\    out.position = U.view_proj * float4(world_pos, 1.0);
    \\    out.color    = inst.color;
    \\    out.ray      = world_pos - U.eye.xyz;
    \\    out.depth    = out.position.w;
    \\    if (out.shape == PUFF) out.depth -= U.smoke.x;
    \\    // Black holes would not show on the black walls of some looks.
    \\    if (out.shape == HOLE && U.eye.w > 0.0) out.color.rgb = float3(1.0, 0.45, 0.08);
    \\    if (out.shape == SMOKE) {
    \\        // Already on the screen. The ray carries its place in the image.
    \\        out.position = float4(world_pos.xy, 0.0, 1.0);
    \\        out.depth = U.smoke.x;
    \\        out.ray = float3(world_pos.xy * float2(0.5, -0.5) + 0.5, 0.0);
    \\    }
    \\    return out;
    \\}
    \\
    \\// Even-looking values for whole numbers, in two steps, because the smoke
    \\// asks for eight in every pixel of every layer.
    \\inline float fx_hash(float2 p) {
    \\    return fract(52.9829 * fract(dot(p, float2(0.06711, 0.00584))));
    \\}
    \\
    \\// Smooth noise in [0, 1].
    \\inline float fx_noise(float2 p) {
    \\    float2 i = floor(p), f = fract(p);
    \\    f = f * f * (3.0 - 2.0 * f);
    \\    return mix(mix(fx_hash(i), fx_hash(i + float2(1, 0)), f.x),
    \\               mix(fx_hash(i + float2(0, 1)), fx_hash(i + float2(1, 1)), f.x), f.y);
    \\}
    \\
    \\// Which shape a pipeline draws, set when it is built. One shader for all of
    \\// them costs up to a third more, although every pixel takes one branch.
    \\constant uint SHAPE [[function_constant(0)]];
    \\// Holes take the scene's depth from its attachment instead of from
    \\// `fx_depths`. They then run once for each sample, which costs them nothing
    \\// that could be measured, while the copy costs 0.08 ms at 5120x2880. Smoke
    \\// and light are too much work for that.
    \\constant bool PER_SAMPLE = SHAPE == HOLE;
    \\constant bool PER_PIXEL = !PER_SAMPLE;
    \\
    \\fragment float4 fx_fragment(VsFxOut in [[stage_in]],
    \\                            threadgroup const float* depths [[threadgroup(0), function_constant(PER_PIXEL)]],
    \\                            float own_depth [[color(1), function_constant(PER_SAMPLE)]],
    \\                            texture2d<float> smoke [[texture(0)]], texture2d<float> smoke_depths [[texture(1)]]) {
    \\    uint2 at = uint2(in.position.xy) % uint2(TILE_WIDTH, TILE_HEIGHT);
    \\    float surface = PER_SAMPLE ? own_depth : depths[at.y * TILE_WIDTH + at.x];
    \\    float3 color = in.color.rgb;
    \\    float alpha = in.color.a;
    \\    float2 p = float2(in.place.x, in.place.y / in.place.z);
    \\    float r = length(p);
    \\    if (SHAPE == HOLE) {
    \\        // A sphere of paint around the impact: whatever visible surface
    \\        // passes through it gets marked, so holes bend around corners
    \\        // and never hang in the air. `surface` is the distance the scene
    \\        // left in this pixel.
    \\        // The rim is a pixel wide: the step across the quad, scaled to the
    \\        // slope of the wall. `fwidth` of anything made from `surface` left
    \\        // light specks in the rim. The scale is capped because around a
    \\        // corner it is no slope, and the rim there would blur.
    \\        float flat_r = r, step_r = fwidth(r);
    \\        r = length(in.ray * (surface / in.depth) - in.hole.xyz) / in.hole.w;
    \\        float edge = clamp(step_r * clamp(r / max(flat_r, 1e-4), 1.0, 2.0), 1e-4, 0.25);
    \\        float hole = saturate((0.5 - r) / edge + 0.5);
    \\        float dust = 0.5 * saturate((1.0 - r) * 2.0);
    \\        alpha *= max(hole, dust * dust * 2.0);
    \\    } else if (SHAPE == STREAK) {
    \\        // Alpha runs from 1 to 0 over the streak's life. Use it to pull
    \\        // the tail toward the impact, so the shot reads as moving. It
    \\        // starts slowly, and the taper is steep, because the first few
    \\        // metres from the barrel fill most of the shooter's screen.
    \\        float tail = (1.0 - alpha) * (1.0 - alpha);
    \\        float reach = pow(saturate((p.x * 0.5 + 0.5 - tail) / max(1.0 - tail, 1e-3)), 0.35);
    \\        float across = abs(p.y) / max(reach, 1e-3);
    \\        float core = 1.0 - smoothstep(0.15, 0.45, across);
    \\        float glow = saturate(1.0 - across);
    \\        // The glow is a deeper tint, so it shows on white walls too.
    \\        color = mix(color * color * color * color, float3(1.0), core);
    \\        alpha = max(core, 0.6 * glow * glow) * reach * min(1.0, 2.0 * alpha);
    \\    } else if (SHAPE == BALL) {
    \\        // Shaded as if round and lit from above, with a dark rim so it
    \\        // stands out on white walls.
    \\        float edge = max(fwidth(r), 1e-4);
    \\        float facing = sqrt(saturate(1.0 - r * r));
    \\        color = mix(float3(0.02), color * (0.75 + 0.5 * facing) + 0.25 * facing * facing, smoothstep(0.35, 0.55, facing));
    \\        alpha *= saturate((1.0 - r) / edge + 0.5);
    \\    } else if (SHAPE == SHELL) {
    \\        // A thin bright rim, faint inside, like a pressure wave.
    \\        float rim = smoothstep(0.80, 0.97, r) * (1.0 - smoothstep(0.97, 1.0, r));
    \\        color = mix(color, float3(1.0), 0.35 * rim);
    \\        alpha *= rim + 0.10 * step(r, 0.97);
    \\    } else if (SHAPE == SMOKE) {
    \\        // All the smoke in the frame, a few layers of it in every pixel.
    \\        constexpr sampler smooth(filter::linear, address::clamp_to_edge);
    \\        float4 layers = smoke.sample(smooth, in.ray.xy);
    \\        if (layers.a < 0.004) return float4(0.0);
    \\        float4 far = smoke_depths.sample(smooth, in.ray.xy);
    \\        float middle = far.x / far.a;
    \\        float spread = 1.5 * sqrt(max(far.y / far.a - middle * middle, 0.0));
    \\        // The share of it in front of the scene. Even one thin layer fades
    \\        // over 0.6 m, or a flat quad shows where it meets a wall. Sky is 0,
    \\        // and people and the rifle are negative.
    \\        float seen = abs(surface);
    \\        float front = seen > 0.0 ? saturate((seen - in.depth - middle + spread) / (2.0 * spread + 0.6)) : 1.0;
    \\        float left = 1.0 - pow(1.0 - min(layers.a, 0.999), front);
    \\        return layers * (left / layers.a);
    \\    } else if (SHAPE == GLOW) {
    \\        // Light the way a lamp would: near surfaces that face it.
    \\        float3 seen = in.ray * (surface / in.depth);
    \\        float3 from = seen - in.hole.xyz;
    \\        float away = length(from) / in.hole.w;
    \\        if (away >= 1.0 || surface <= 0.0) return float4(0.0);
    \\        float3 normal = cross(dfdx(seen), dfdy(seen));
    \\        normal *= (dot(normal, seen) > 0.0 ? -1.0 : 1.0) / max(length(normal), 1e-9);
    \\        float facing = saturate(dot(normal, -from) / max(length(from), 1e-4));
    \\        float near = saturate(1.0 - away);
    \\        alpha *= surface > 0.0 ? near * near * (0.2 + 0.8 * facing) : 0.0;
    \\    } else if (SHAPE == CHUNK) {
    \\        // Five straight cuts at uneven places leave a jagged lump, and
    \\        // a crease splits it into a lit face and a dark one.
    \\        float outside = -1.0;
    \\        for (uint i = 0; i < 5; i++) {
    \\            float2 pick = float2(in.color.r * 57.0 + float(i) * 7.0, float(i) * 13.0 + 3.0);
    \\            float turn = 1.2566 * (float(i) + 0.6 * fx_hash(pick));
    \\            outside = max(outside, dot(p, float2(cos(turn), sin(turn))) - 0.35 - 0.35 * fx_hash(pick + 5.0));
    \\        }
    \\        color = mix(float3(0.03), float3(0.16, 0.16, 0.18), step(0.0, p.x + 0.4 * p.y));
    \\        alpha *= saturate(0.5 - outside / max(fwidth(outside), 1e-4));
    \\    } else if (SHAPE == WISP) {
    \\        float across = saturate(1.0 - abs(p.y));
    \\        alpha *= smoothstep(0.0, 0.6, across) * saturate(1.0 - p.x * p.x);
    \\    } else {
    \\        // A white-hot point inside a round flash.
    \\        float flash = saturate(1.0 - r);
    \\        color = mix(color, float3(1.0), smoothstep(0.55, 0.85, flash));
    \\        alpha *= smoothstep(0.0, 0.6, flash);
    \\    }
    \\    // Premultiply the straight-alpha producer's color so the
    \\    // PSO's source-over blend (src=ONE, dst=ONE_MINUS_SRC_ALPHA)
    \\    // produces the right output: out.rgb = in.rgb * in.a +
    \\    // dst.rgb * (1 - in.a), out.a = in.a + dst.a * (1 - in.a).
    \\    return float4(color * alpha, alpha);
    \\}
    \\
    \\struct SmokeOut {
    \\    float4 color [[color(0)]];
    \\    float4 depths [[color(1)]];
    \\};
    \\
    \\inline SmokeOut smoke_out(float3 color, float alpha, float depth) {
    \\    return SmokeOut{ float4(color * alpha, alpha), float4(depth * alpha, depth * depth * alpha, 0.0, alpha) };
    \\}
    \\
    \\inline float4 puff_color(VsFxOut in) {
    \\    float2 p = in.place.xy;
    \\    float r = length(p);
    \\    if (r >= 1.0) return float4(0.0);
    \\    float heat = in.color.r;
    \\    float2 q = p * 1.7 + in.color.g * 91.0;
    \\    // It boils as it cools.
    \\    float n = 0.65 * fx_noise(q + 0.8 * heat) + 0.35 * fx_noise(q * 2.7 - 1.5 * heat);
    \\    float body = 1.0 - r + 0.9 * (n - 0.5);
    \\    float temperature = heat * (0.45 + 1.1 * body);
    \\    float3 color = mix(float3(0.05, 0.05, 0.06), float3(0.32, 0.32, 0.34), saturate(n + 0.35 * p.y));
    \\    color = mix(color, float3(0.95, 0.16, 0.01), smoothstep(0.08, 0.30, temperature));
    \\    color = mix(color, float3(1.0, 0.58, 0.08), smoothstep(0.30, 0.60, temperature));
    \\    color = mix(color, float3(1.0, 0.96, 0.80), smoothstep(0.62, 0.95, temperature));
    \\    float alpha = in.color.a * smoothstep(0.08, 0.42, body) * (1.0 - smoothstep(0.85, 1.0, r));
    \\    // Seen at a low angle, fading by distance leaves a hairline on the
    \\    // ground, so thin it by height too, unevenly to leave no straight edge.
    \\    float height = in.color.b + in.ray.z - in.hole.z;
    \\    alpha *= smoothstep(0.0, 0.25 + 1.3 * n, height);
    \\    return float4(color, alpha);
    \\}
    \\
    \\// One puff, drawn into the images of `gfx/smoke.zig`.
    \\fragment SmokeOut smoke_fragment(VsFxOut in [[stage_in]]) {
    \\    float4 color = puff_color(in);
    \\    return smoke_out(color.rgb, color.a, in.depth);
    \\}
;

pub const fx_vertex_fn_name: [:0]const u8 = "fx_vertex";
pub const fx_fragment_fn_name: [:0]const u8 = "fx_fragment";
pub const fx_depths_fn_name: [:0]const u8 = "fx_depths";
pub const smoke_fragment_fn_name: [:0]const u8 = "smoke_fragment";

/// Reads the images of `sun_map.zig`. Goes before any shader that is shaded.
pub const sunlight_msl = sunlightStepping(0.06);
/// The hog field is twice as wide as a roof, so its shadows' texels are too.
const field_sunlight_msl = sunlightStepping(0.15);

/// Lookups start `metres` off the surface. That has to be more than the
/// filter's radius, or slanted walls shadow themselves in stripes.
fn sunlightStepping(comptime metres: f32) [:0]const u8 {
    return std.fmt.comptimePrint(
        "constant unsigned int FIGURE_CELLS = {d}, FIGURE_MAP_SIZE = {d};\nconstant float SUN_STEP = {d};\n",
        .{ limits.FIGURE_CELLS, limits.FIGURE_MAP_SIZE, metres },
    ) ++ @embedFile("sunlight.metal");
}

// =============================================================================
// Peer pass -- Phase 7 Pass 7.7
// =============================================================================

/// One visible player or bot, as `peers.metal` reads it.
pub const PeerInstance = extern struct {
    /// Capsule centre; `.w` is seconds since death, 0 while alive.
    centre: math.Vec4,
    /// Cos and sin of yaw, then the stride's angle and size in `[0, 1]`.
    facing: math.Vec4,
    /// Linear team tint; `.w` is the hit flash in `[0, 1]`.
    color: math.Vec4,
    /// Velocity a kill gives the pieces; `.w` is 1 while shielded.
    push: math.Vec4,
};

comptime {
    assert(@sizeOf(PeerInstance) == 64);
    assert(@alignOf(PeerInstance) == 16);
}

pub const PeerUniforms = extern struct {
    view_proj: math.Mat4,
    /// `xyz` = unit sun direction (toward world). `.w` = ambient floor in [0,1].
    sun_dir: math.Vec4,
    /// Camera position; `.w` is the same night share as in `FrameUniforms`.
    eye: math.Vec4,
};

comptime {
    assert(@sizeOf(PeerUniforms) == 96);
    assert(@alignOf(PeerUniforms) == 16);
}

/// The level, the city and the sky of an outdoor map. Only Skyline has marks
/// painted in front of its ramps.
pub fn outdoorMap(comptime ramp_marks: bool) [:0]const u8 {
    return opaque_common ++ sunlight_msl ++
        (if (ramp_marks) "constant bool RAMP_MARKS = true;\n" else "constant bool RAMP_MARKS = false;\n") ++
        @embedFile("skyline.metal");
}

/// The hog field and its wheat. The lanes come from the map, so the paint and
/// the gaps in the wheat cannot part.
pub const field_msl: [:0]const u8 = opaque_common ++ field_sunlight_msl ++ field_places ++ @embedFile("harvest.metal") ++ @embedFile("field.metal");
const field_places = places: {
    var text: []const u8 = std.fmt.comptimePrint(
        "constant float LANE_SWAY = {d}, LANE_BEND = {d}, TRACK_HALF = {d};\nconstant float2 CLEARING = float2({d}, {d});\nconstant uint LANE_COUNT = {d};\nconstant float3 LANES[{d}] = {{",
        .{ hog_field.LANE_SWAY, hog_field.LANE_BEND, hog_field.TRACK_HALF, hog_field.CLEARING.y, hog_field.CLEARING.radius, hog_field.lanes.len, hog_field.lanes.len },
    );
    for (hog_field.lanes) |lane| text = text ++ std.fmt.comptimePrint(" float3({d}, {d}, {d}),", .{ lane.y, lane.half, lane.turn });
    break :places text ++ " };\n";
};

/// Figures on maps with a sun map, which shades them, and on those without.
pub const peer_outdoor_msl: [:0]const u8 = "#define OUTDOORS 1\n#define FIELD 0\n" ++ sunlight_msl ++ peer_common;
pub const peer_msl: [:0]const u8 = "#define OUTDOORS 0\n#define FIELD 0\n" ++ peer_common;
pub const peer_field_msl: [:0]const u8 = "#define OUTDOORS 1\n#define FIELD 1\n" ++ field_sunlight_msl ++ @embedFile("harvest.metal") ++ peer_common;
/// The figure's joints come from the mesh, so the two cannot disagree.
const peer_common = std.fmt.comptimePrint(
    "constant float HIP_Z = {d}, KNEE_Z = {d};\nconstant unsigned int PIECE_VERTS = {d};\n",
    .{ bot_proxy.HIP_Z, bot_proxy.KNEE_Z, bot_proxy.PIECE_VERTS },
) ++ std.fmt.comptimePrint(
    "constant float2 HOG_FRONT_HIP = float2({d}, {d}), HOG_REAR_HIP = float2({d}, {d}), HOG_NECK = float2({d}, {d});\nconstant float HOG_KNEE_Z = {d};\n",
    .{ hog.FRONT_HIP[0], hog.FRONT_HIP[1] + hog.GROUND_Z, hog.REAR_HIP[0], hog.REAR_HIP[1] + hog.GROUND_Z, hog.NECK[0], hog.NECK[1] + hog.GROUND_Z, hog.KNEE_Z + hog.GROUND_Z },
) ++ @embedFile("peers.metal");

pub const peer_vertex_fn_name: [:0]const u8 = "peer_vertex";
pub const peer_shadow_fn_name: [:0]const u8 = "peer_shadow_vertex";
pub const peer_fragment_fn_name: [:0]const u8 = "peer_fragment";

// =============================================================================
// Viewmodel pass -- the local player's rifle
// =============================================================================

/// Everything `viewmodel.metal` needs for the one rifle it draws. The
/// directions and the eye are in the rifle's own space.
pub const ViewmodelUniforms = extern struct {
    /// Rifle space to clip space, recoil and sway included.
    clip: math.Mat4,
    /// Where the front hand and the magazine are, against their places on a
    /// rifle held ready. Both turn and move without stretching.
    hand: math.Mat4,
    magazine: math.Mat4,
    /// `xyz` = unit direction from the sun. `.w` = ambient floor in [0,1].
    sun: math.Vec4,
    /// `xyz` = world up; `.w` is 0.
    up: math.Vec4,
    /// `xyz` = camera position; `.w` = the rounds from which the display is red.
    eye: math.Vec4,
    /// Flash size in `[0, 1]`, flash roll in radians, bolt travel in
    /// metres, rounds to show on the display.
    state: math.Vec4,
    /// The rest is `rifle.Fit`, which no frame changes, but for `muzzle.w`:
    /// the share of the sun that reaches the rifle.
    muzzle: math.Vec4,
    display: math.Vec4,
    tints: [rifle.TINTS.len]math.Vec4,
};

comptime {
    assert(@sizeOf(ViewmodelUniforms) == 400);
    assert(@alignOf(ViewmodelUniforms) == 16);
}

pub const viewmodel_msl: [:0]const u8 = std.fmt.comptimePrint(
    "constant float DISPLAY_ASPECT = {d};\nconstant unsigned int TINT_COUNT = {d};\n",
    .{ rifle.DISPLAY_ASPECT, rifle.TINTS.len },
) ++ @embedFile("viewmodel.metal");

pub const viewmodel_vertex_fn_name: [:0]const u8 = "viewmodel_vertex";
pub const viewmodel_fragment_fn_name: [:0]const u8 = "viewmodel_fragment";

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "FrameUniforms layout is 144 B with field offsets at 0/64/80/96/112/128" {
    // The MSL side asserts the same offsets via its own struct
    // declaration; this test catches Zig-side drift. If either side
    // changes we want a *test* failure, not a runtime crash.
    try testing.expectEqual(@as(usize, 144), @sizeOf(FrameUniforms));
    try testing.expectEqual(@as(usize, 16), @alignOf(FrameUniforms));
    try testing.expectEqual(@as(usize, 0), @offsetOf(FrameUniforms, "view_proj"));
    try testing.expectEqual(@as(usize, 64), @offsetOf(FrameUniforms, "sun_dir"));
    try testing.expectEqual(@as(usize, 80), @offsetOf(FrameUniforms, "albedo"));
    try testing.expectEqual(@as(usize, 96), @offsetOf(FrameUniforms, "params"));
    try testing.expectEqual(@as(usize, 112), @offsetOf(FrameUniforms, "sky"));
    try testing.expectEqual(@as(usize, 128), @offsetOf(FrameUniforms, "ground"));
}

test "opaque_msl is non-empty, null-terminated, and contains both entry points" {
    // Smoke test -- a dropped string segment would otherwise fail
    // with a "function not found" error during PSO build, which is
    // hard to localise. Catching it here means the test binary
    // surfaces the typo before the renderer even starts.
    try testing.expect(opaque_msl.len > 0);
    try testing.expect(opaque_msl[opaque_msl.len] == 0);
    try testing.expect(std.mem.indexOf(u8, opaque_msl, "vertex VsOut opaque_vertex") != null);
    try testing.expect(std.mem.indexOf(u8, opaque_msl, "fragment Surface opaque_fragment") != null);
    try testing.expect(std.mem.indexOf(u8, opaque_msl, "[[buffer(0)]]") != null);
    try testing.expect(std.mem.indexOf(u8, opaque_msl, "[[buffer(1)]]") != null);
    try testing.expect(std.mem.indexOf(u8, opaque_msl, "[[buffer(2)]]") != null);
}

test "default uniform values are sane (in range, sRGB-friendly)" {
    try testing.expect(default_ambient >= 0.0 and default_ambient <= 1.0);
    try testing.expect(default_ao_strength >= 0.0 and default_ao_strength <= 1.0);
    try testing.expect(default_albedo.x() > 0.0 and default_albedo.x() <= 1.0);
    try testing.expect(default_albedo.y() > 0.0 and default_albedo.y() <= 1.0);
    try testing.expect(default_albedo.z() > 0.0 and default_albedo.z() <= 1.0);
    // .w is the unused lane.
    try testing.expectEqual(@as(f32, 0.0), default_albedo.w());
}

test "HudInstance layout is 48 B with rect at 0 / color at 16" {
    try testing.expectEqual(@as(usize, 48), @sizeOf(HudInstance));
    try testing.expectEqual(@as(usize, 16), @alignOf(HudInstance));
    try testing.expectEqual(@as(usize, 0), @offsetOf(HudInstance, "rect"));
    try testing.expectEqual(@as(usize, 16), @offsetOf(HudInstance, "color"));
}

test "HudUniforms layout is 16 B and 16-aligned" {
    try testing.expectEqual(@as(usize, 16), @sizeOf(HudUniforms));
    try testing.expectEqual(@as(usize, 16), @alignOf(HudUniforms));
    try testing.expectEqual(@as(usize, 0), @offsetOf(HudUniforms, "viewport_size"));
}

test "FxInstance layout: 64 B, fields at 0/16/32/48" {
    try testing.expectEqual(@as(usize, 64), @sizeOf(FxInstance));
    try testing.expectEqual(@as(usize, 16), @alignOf(FxInstance));
    try testing.expectEqual(@as(usize, 0), @offsetOf(FxInstance, "center"));
    try testing.expectEqual(@as(usize, 16), @offsetOf(FxInstance, "axis_u"));
    try testing.expectEqual(@as(usize, 32), @offsetOf(FxInstance, "axis_v"));
    try testing.expectEqual(@as(usize, 48), @offsetOf(FxInstance, "color"));
}

test "FxUniforms layout: 96 B (one mat4, the eye and the smoke)" {
    try testing.expectEqual(@as(usize, 96), @sizeOf(FxUniforms));
    try testing.expectEqual(@as(usize, 16), @alignOf(FxUniforms));
}

test "fx_msl is non-empty, null-terminated, and contains its entry points" {
    try testing.expect(fx_msl.len > 0);
    try testing.expectEqual(@as(u8, 0), fx_msl.ptr[fx_msl.len]);
    try testing.expect(std.mem.indexOf(u8, fx_msl, fx_vertex_fn_name) != null);
    try testing.expect(std.mem.indexOf(u8, fx_msl, fx_fragment_fn_name) != null);
    try testing.expect(std.mem.indexOf(u8, fx_msl, fx_depths_fn_name) != null);
    try testing.expect(std.mem.indexOf(u8, fx_msl, smoke_fragment_fn_name) != null);
}

test "peer_msl is non-empty, null-terminated, and contains both entry points" {
    // Mirrors the opaque-msl smoke test. A typo'd entry-point name
    // here would surface as `error.EntryPointNotFound` deep inside
    // pipeline init; the test catches it for free at compile-test
    // time.
    try testing.expect(peer_msl.len > 0);
    try testing.expectEqual(@as(u8, 0), peer_msl.ptr[peer_msl.len]);
    try testing.expect(std.mem.indexOf(u8, peer_msl, peer_vertex_fn_name) != null);
    try testing.expect(std.mem.indexOf(u8, peer_msl, peer_fragment_fn_name) != null);
    try testing.expect(std.mem.indexOf(u8, peer_msl, "[[buffer(0)]]") != null);
    try testing.expect(std.mem.indexOf(u8, peer_msl, "[[buffer(1)]]") != null);
    try testing.expect(std.mem.indexOf(u8, peer_msl, "[[buffer(2)]]") != null);
    try testing.expect(std.mem.indexOf(u8, peer_msl, "[[instance_id]]") != null);
}

test "hud_msl is non-empty, null-terminated, and contains both entry points" {
    // Mirrors the opaque-msl smoke test. A typo'd entry-point name
    // here would surface as `error.EntryPointNotFound` deep inside
    // pipeline init; catching it at the test level is much cheaper.
    try testing.expect(hud_msl.len > 0);
    try testing.expect(hud_msl[hud_msl.len] == 0);
    try testing.expect(std.mem.indexOf(u8, hud_msl, "vertex VsHudOut hud_vertex") != null);
    try testing.expect(std.mem.indexOf(u8, hud_msl, "fragment float4 hud_fragment") != null);
    try testing.expect(std.mem.indexOf(u8, hud_msl, "[[buffer(0)]]") != null);
    try testing.expect(std.mem.indexOf(u8, hud_msl, "[[buffer(1)]]") != null);
    try testing.expect(std.mem.indexOf(u8, hud_msl, "[[vertex_id]]") != null);
    try testing.expect(std.mem.indexOf(u8, hud_msl, "[[instance_id]]") != null);
}
