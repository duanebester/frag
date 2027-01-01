//! Sun shadow maps and sky image. The level's shadows and the sky are drawn
//! at startup, the players' shadows every frame.
//!
//! The sun never moves and the map rarely does, so one depth image seen from the sun
//! gives crisp shadows on every surface for the price of a few texture
//! reads. The sky and its clouds are fixed for the same reason, and
//! reading them back is far cheaper than redoing the noise per pixel.
//! Both share the opaque pass's shader library.
//!
//! Players move all the time, so they get a second, smaller depth image
//! through the same matrix. Redrawing the level's with them in it would cost
//! 32 MiB of writes a frame; this way a pixel only has to look in two places.
const std = @import("std");
const assert = std.debug.assert;
const buffers = @import("buffers.zig");
const cocoa = @import("../platform/cocoa.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const metal_api = @import("../platform/metal_api.zig");
const objc = @import("../platform/objc.zig");
const pipelines = @import("pipelines.zig");
const shaders = @import("shaders.zig");

pub const SunMap = struct {
    /// World to the sun's clip space. Vertex slot 3.
    matrix: math.Mat4,
    /// Fragment texture 0.
    texture: objc.Id,
    /// Texture 1 on both stages: sky colour, with cloud cover in alpha.
    sky: objc.Id,
    /// Draws the shadows again while pieces of the map slide.
    pipeline: objc.Id,
    depth_stencil: objc.Id,
    /// Fragment texture 2: the players alone, seen from the sun.
    figures: objc.Id,
    /// A bit for each cell of `figures` that a player could reach this frame.
    /// Fragment slot 6.
    near: NearMap,
    /// Null until `attachFigures`.
    figure_pipeline: objc.Id,
    /// Where the pieces were when the shadows were last drawn.
    drawn: buffers.Motions,
    /// Set when the level itself changed, so its shadows are out of date.
    stale: bool,
};

const NearMap = [limits.FIGURE_CELLS * limits.FIGURE_CELLS / 32]u32;

comptime {
    assert(limits.FIGURE_CELLS % 32 == 0);
    assert(@sizeOf(NearMap) <= 4096); // What `setFragmentBytes` takes.
}

pub const Options = struct {
    device: objc.Id,
    queue: objc.Id,
    pso: *const pipelines.OpaquePso,
    mesh: *const buffers.StaticMesh,
    bounds_min: math.Vec3,
    bounds_max: math.Vec3,
    sun_dir: math.Vec3,
};

pub noinline fn initInPlace(self: *SunMap, options: *const Options) error{SunMapFailed}!void {
    assert(options.device != null);
    assert(options.queue != null);
    const pool = cocoa.pushAutoreleasePool();
    defer cocoa.popAutoreleasePool(pool);

    self.matrix = fit(options.bounds_min, options.bounds_max, options.sun_dir);
    self.texture = try makeTexture(options.device, .depth16unorm, limits.SUN_MAP_SIZE);
    self.sky = try makeTexture(options.device, .rgba16float, limits.SKY_IMAGE_SIZE);
    self.figures = try makeTexture(options.device, .depth16unorm, limits.FIGURE_MAP_SIZE);
    self.figure_pipeline = null;
    self.near = @splat(0);
    self.stale = false;
    self.pipeline = try makePipeline(options.device, options.pso.library, .{ .vertex = "sun_vertex", .fragment = null });
    self.depth_stencil = options.pso.depth_stencil;

    const command = objc.msg0(objc.Id, options.queue, objc.sel("commandBuffer")) orelse return error.SunMapFailed;
    try drawShadows(self, command, options.mesh, &buffers.Motions.still);
    try drawSky(self, command, options);
    objc.msg0(void, command, objc.sel("commit"));
    objc.msg0(void, command, objc.sel("waitUntilCompleted"));
    if (objc.msg0(objc.Id, command, objc.sel("error")) != null) return error.SunMapFailed;
}

/// Redraw the shadows if anything moved since last time. Metal runs
/// this before any later pass in the same command buffer reads them.
pub fn refresh(self: *SunMap, command: objc.Id, mesh: *const buffers.StaticMesh, motions: *const buffers.Motions) void {
    assert(command != null);
    assert(mesh.piece_count <= motions.offsets.len);
    // The blend is light and casts no shadow.
    if (!self.stale and std.meta.eql(motions.offsets, self.drawn.offsets)) return;
    // A frame with stale shadows beats a dropped one; the next one retries.
    drawShadows(self, command, mesh, motions) catch return;
    self.stale = false;
}

/// The figures' shader library is only built once the level's sun map is
/// known to exist, so their pipeline comes later than the rest.
pub fn attachFigures(self: *SunMap, device: objc.Id, library: objc.Id) error{SunMapFailed}!void {
    assert(device != null);
    assert(self.figure_pipeline == null);
    self.figure_pipeline = try makePipeline(device, library, .{ .vertex = shaders.peer_shadow_fn_name, .fragment = null });
}

/// Farthest any part of a figure is from its middle, plus what the shadow's
/// soft edge adds. The feet of a galloping hog reach farther than a runner's.
const FIGURE_REACH_M: f32 = 1.7;

/// Note where this frame's players can cast a shadow.
pub fn markFigures(self: *SunMap, casters: []const shaders.PeerInstance) void {
    assert(casters.len <= limits.MAX_PLAYERS);
    self.near = @splat(0);
    for (casters) |*caster| {
        const middle = self.matrix.mulPoint(math.Vec3.init(caster.centre.x(), caster.centre.y(), caster.centre.z()));
        // Pieces fly up to half again as fast as the push and get some speed
        // of their own. See `fly` in `peers.metal`.
        const push = math.Vec3.init(caster.push.x(), caster.push.y(), caster.push.z());
        const size = std.math.hypot(caster.facing.x(), caster.facing.y());
        const reach = FIGURE_REACH_M * size + caster.centre.w() * (1.5 * push.length() + 6);
        const across = cellSpan(middle.x() * 0.5 + 0.5, 0.5 * reach * rowLength(&self.matrix, 0)) orelse continue;
        const down = cellSpan(0.5 - middle.y() * 0.5, 0.5 * reach * rowLength(&self.matrix, 1)) orelse continue;
        for (down.first..down.last + 1) |row| for (across.first..across.last + 1) |column| {
            const bit = row * limits.FIGURE_CELLS + column;
            self.near[bit / 32] |= @as(u32, 1) << @intCast(bit % 32);
        };
    }
}

/// The cells within `reach` of `middle`, both as shares of the image's edge.
/// Null if none is in the image.
fn cellSpan(middle: f32, reach: f32) ?struct { first: usize, last: usize } {
    assert(std.math.isFinite(middle));
    assert(reach > 0);
    if (middle + reach < 0 or middle - reach > 1) return null;
    const cells: f32 = limits.FIGURE_CELLS;
    const first = std.math.clamp((middle - reach) * cells, 0, cells - 1);
    const last = std.math.clamp((middle + reach) * cells, 0, cells - 1);
    return .{ .first = @intFromFloat(first), .last = @intFromFloat(last) };
}

/// How far one metre goes along an axis of the sun's clip space, at most.
fn rowLength(matrix: *const math.Mat4, row: u2) f32 {
    const length = math.Vec3.init(matrix.cols[0].v[row], matrix.cols[1].v[row], matrix.cols[2].v[row]).length();
    assert(length > 0);
    return length;
}

/// Start this frame's image of the players, cleared, with everything bound
/// but their buffers. The caller draws and ends the encoder. Null if Metal
/// has no encoder, which leaves last frame's shadows for one more.
pub fn beginFigures(self: *const SunMap, command: objc.Id) objc.Id {
    assert(command != null);
    assert(self.figure_pipeline != null);
    const encoder = beginDepth(self, command, self.figures, self.figure_pipeline) orelse return null;
    // The matrix fits the map. Someone thrown above it still casts a shadow.
    objc.msg(void, encoder, objc.sel("setDepthClipMode:"), .{@as(c_ulong, @backingInt(metal_api.MTLDepthClipMode.clamp))});
    return encoder;
}

fn drawShadows(self: *SunMap, command: objc.Id, mesh: *const buffers.StaticMesh, motions: *const buffers.Motions) error{SunMapFailed}!void {
    assert(command != null);
    assert(self.pipeline != null);
    const encoder = beginDepth(self, command, self.texture, self.pipeline) orelse return error.SunMapFailed;
    objc.msg(void, encoder, objc.sel("setVertexBuffer:offset:atIndex:"), .{ mesh.vertex_buffer, @as(c_ulong, 0), @as(c_ulong, 0) });
    buffers.drawPieces(mesh, encoder, motions);
    objc.msg0(void, encoder, objc.sel("endEncoding"));
    self.drawn = motions.*;
}

/// An encoder that clears `target` and draws depth seen from the sun.
fn beginDepth(self: *const SunMap, command: objc.Id, target: objc.Id, pipeline: objc.Id) objc.Id {
    assert(target != null);
    assert(pipeline != null);
    const pass = objc.msg0(objc.Id, objc.cls("MTLRenderPassDescriptor"), objc.sel("renderPassDescriptor"));
    const depth = objc.msg0(objc.Id, pass, objc.sel("depthAttachment"));
    objc.msg(void, depth, objc.sel("setTexture:"), .{target});
    objc.msg(void, depth, objc.sel("setLoadAction:"), .{@as(c_ulong, @backingInt(metal_api.MTLLoadAction.clear))});
    objc.msg(void, depth, objc.sel("setStoreAction:"), .{@as(c_ulong, @backingInt(metal_api.MTLStoreAction.store))});
    objc.msg(void, depth, objc.sel("setClearDepth:"), .{@as(f64, 1)});

    const encoder = objc.msg(objc.Id, command, objc.sel("renderCommandEncoderWithDescriptor:"), .{pass}) orelse return null;
    objc.msg(void, encoder, objc.sel("setRenderPipelineState:"), .{pipeline});
    objc.msg(void, encoder, objc.sel("setDepthStencilState:"), .{self.depth_stencil});
    // Both sides cast shadows, so an open edge can never leak light.
    objc.msg(void, encoder, objc.sel("setCullMode:"), .{@as(c_ulong, @backingInt(metal_api.MTLCullMode.none))});
    objc.msg(void, encoder, objc.sel("setVertexBytes:length:atIndex:"), .{ @as(?*const anyopaque, @ptrCast(&self.matrix)), @as(c_ulong, @sizeOf(math.Mat4)), @as(c_ulong, 3) });
    return encoder;
}

fn drawSky(self: *const SunMap, command: objc.Id, options: *const Options) error{SunMapFailed}!void {
    assert(command != null);
    assert(self.sky != null);
    const pipeline = try makePipeline(options.device, options.pso.library, .{ .vertex = "sky_vertex", .fragment = "sky_fragment" });
    defer objc.msg0(void, pipeline, objc.sel("release"));

    const pass = objc.msg0(objc.Id, objc.cls("MTLRenderPassDescriptor"), objc.sel("renderPassDescriptor"));
    const attachments = objc.msg0(objc.Id, pass, objc.sel("colorAttachments"));
    const color = objc.msg(objc.Id, attachments, objc.sel("objectAtIndexedSubscript:"), .{@as(c_ulong, 0)});
    objc.msg(void, color, objc.sel("setTexture:"), .{self.sky});
    // One triangle covers every pixel, so there is nothing to load.
    objc.msg(void, color, objc.sel("setLoadAction:"), .{@as(c_ulong, @backingInt(metal_api.MTLLoadAction.dont_care))});
    objc.msg(void, color, objc.sel("setStoreAction:"), .{@as(c_ulong, @backingInt(metal_api.MTLStoreAction.store))});

    const encoder = objc.msg(objc.Id, command, objc.sel("renderCommandEncoderWithDescriptor:"), .{pass}) orelse return error.SunMapFailed;
    defer objc.msg0(void, encoder, objc.sel("endEncoding"));

    const toward_sun = math.Vec4.fromVec3(options.sun_dir.neg(), 0);
    objc.msg(void, encoder, objc.sel("setRenderPipelineState:"), .{pipeline});
    objc.msg(void, encoder, objc.sel("setFragmentBytes:length:atIndex:"), .{ @as(?*const anyopaque, @ptrCast(&toward_sun)), @as(c_ulong, @sizeOf(math.Vec4)), @as(c_ulong, 0) });
    objc.msg(void, encoder, objc.sel("drawPrimitives:vertexStart:vertexCount:"), .{ @as(c_ulong, @backingInt(metal_api.MTLPrimitiveType.triangle)), @as(c_ulong, 0), @as(c_ulong, 3) });
}

/// Bind for the opaque pass, next to its other vertex-stage inputs. The
/// figures that follow in the same encoder read them from there too.
pub fn bind(self: *const SunMap, encoder: objc.Id) void {
    assert(encoder != null);
    assert(self.texture != null);
    objc.msg(void, encoder, objc.sel("setVertexBytes:length:atIndex:"), .{ @as(?*const anyopaque, @ptrCast(&self.matrix)), @as(c_ulong, @sizeOf(math.Mat4)), @as(c_ulong, 3) });
    objc.msg(void, encoder, objc.sel("setFragmentTexture:atIndex:"), .{ self.texture, @as(c_ulong, 0) });
    objc.msg(void, encoder, objc.sel("setFragmentTexture:atIndex:"), .{ self.sky, @as(c_ulong, 1) });
    objc.msg(void, encoder, objc.sel("setFragmentTexture:atIndex:"), .{ self.figures, @as(c_ulong, 2) });
    objc.msg(void, encoder, objc.sel("setFragmentBytes:length:atIndex:"), .{ @as(?*const anyopaque, @ptrCast(&self.near)), @as(c_ulong, @sizeOf(NearMap)), @as(c_ulong, 6) });
    objc.msg(void, encoder, objc.sel("setVertexTexture:atIndex:"), .{ self.sky, @as(c_ulong, 1) });
}

fn makeTexture(device: objc.Id, format: metal_api.MTLPixelFormat, pixels: u32) error{SunMapFailed}!objc.Id {
    assert(device != null);
    assert(pixels > 0);
    const size: c_ulong = pixels;
    const desc = objc.msg(objc.Id, objc.cls("MTLTextureDescriptor"), objc.sel("texture2DDescriptorWithPixelFormat:width:height:mipmapped:"), .{
        @as(c_ulong, @backingInt(format)), size, size, @as(bool, false),
    });
    assert(desc != null);
    const usage = @backingInt(metal_api.MTLTextureUsage.render_target) | @backingInt(metal_api.MTLTextureUsage.shader_read);
    objc.msg(void, desc, objc.sel("setUsage:"), .{@as(c_ulong, usage)});
    objc.msg(void, desc, objc.sel("setStorageMode:"), .{@as(c_ulong, @backingInt(metal_api.MTLStorageMode.private))});
    return objc.msg(objc.Id, device, objc.sel("newTextureWithDescriptor:"), .{desc}) orelse error.SunMapFailed;
}

/// A null fragment function means depth only: the sun map. Otherwise the
/// pipeline writes the sky image.
fn makePipeline(device: objc.Id, library: objc.Id, names: struct { vertex: [:0]const u8, fragment: ?[:0]const u8 }) error{SunMapFailed}!objc.Id {
    assert(device != null);
    assert(library != null);
    const desc = objc.msg0(objc.Id, objc.cls("MTLRenderPipelineDescriptor"), objc.sel("new"));
    assert(desc != null);
    defer objc.msg0(void, desc, objc.sel("release"));

    const vertex = try findFunction(library, names.vertex);
    defer objc.msg0(void, vertex, objc.sel("release"));

    objc.msg(void, desc, objc.sel("setVertexFunction:"), .{vertex});
    if (names.fragment) |name| {
        const fragment = try findFunction(library, name);
        defer objc.msg0(void, fragment, objc.sel("release"));

        objc.msg(void, desc, objc.sel("setFragmentFunction:"), .{fragment});
        const attachments = objc.msg0(objc.Id, desc, objc.sel("colorAttachments"));
        const color = objc.msg(objc.Id, attachments, objc.sel("objectAtIndexedSubscript:"), .{@as(c_ulong, 0)});
        objc.msg(void, color, objc.sel("setPixelFormat:"), .{@as(c_ulong, @backingInt(metal_api.MTLPixelFormat.rgba16float))});
    } else {
        objc.msg(void, desc, objc.sel("setDepthAttachmentPixelFormat:"), .{@as(c_ulong, @backingInt(metal_api.MTLPixelFormat.depth16unorm))});
    }
    var failure: objc.Id = null;
    return objc.msg(objc.Id, device, objc.sel("newRenderPipelineStateWithDescriptor:error:"), .{ desc, &failure }) orelse error.SunMapFailed;
}

fn findFunction(library: objc.Id, name: [:0]const u8) error{SunMapFailed}!objc.Id {
    assert(library != null);
    assert(name.len > 0);
    const text = objc.msg(objc.Id, objc.cls("NSString"), objc.sel("stringWithUTF8String:"), .{@as([*:0]const u8, name.ptr)});
    return objc.msg(objc.Id, library, objc.sel("newFunctionWithName:"), .{text}) orelse error.SunMapFailed;
}

/// Orthographic view along `sun_dir` that just contains the bounds.
fn fit(bounds_min: math.Vec3, bounds_max: math.Vec3, sun_dir: math.Vec3) math.Mat4 {
    assert(bounds_min.x() < bounds_max.x());
    assert(@abs(sun_dir.z()) < 0.99);
    const view = math.Mat4.lookAtRH(math.Vec3.zero, sun_dir, math.Vec3.z_axis);
    var box: ?math.AABB = null;
    for (0..8) |corner| {
        const point = view.mulPoint(math.Vec3.init(
            if (corner & 1 == 0) bounds_min.x() else bounds_max.x(),
            if (corner & 2 == 0) bounds_min.y() else bounds_max.y(),
            if (corner & 4 == 0) bounds_min.z() else bounds_max.z(),
        ));
        const clean = math.Vec3.init(point.x(), point.y(), point.z());
        box = if (box) |known| known.expand(clean) else math.AABB.fromPoint(clean);
    }
    const margin = math.Vec3.init(0.5, 0.5, 0.5);
    const low = box.?.min.sub(margin);
    const high = box.?.max.add(margin);
    const size = high.sub(low);
    const projection = math.Mat4{ .cols = .{
        math.Vec4.init(2 / size.x(), 0, 0, 0),
        math.Vec4.init(0, 2 / size.y(), 0, 0),
        math.Vec4.init(0, 0, -1 / size.z(), 0),
        math.Vec4.init(-(low.x() + high.x()) / size.x(), -(low.y() + high.y()) / size.y(), high.z() / size.z(), 1),
    } };
    return projection.mul(view);
}

test "the sun map contains the bounds and puts lit points in front" {
    // Corners must land inside clip space, and moving toward the sun must
    // lower depth without moving sideways, or shadows would drift.
    const testing = std.testing;
    const sun_dir = math.Vec3.init(0.48, -0.64, -0.6);
    const matrix = fit(math.Vec3.init(-30, -20, -1), math.Vec3.init(30, 20, 13), sun_dir);
    for ([_]math.Vec3{ math.Vec3.init(-30, 20, 13), math.Vec3.init(30, -20, -1), math.Vec3.init(-30, -20, -1) }) |corner| {
        const clip = matrix.mulPoint(corner);
        try testing.expect(@abs(clip.x()) < 1);
        try testing.expect(@abs(clip.y()) < 1);
        try testing.expect(clip.z() > 0 and clip.z() < 1);
    }
    const near = matrix.mulPoint(math.Vec3.init(3, 2, 1).sub(sun_dir.scale(5)));
    const far = matrix.mulPoint(math.Vec3.init(3, 2, 1));
    try testing.expect(near.z() < far.z());
    try testing.expectApproxEqAbs(near.x(), far.x(), 1e-5);
    try testing.expectApproxEqAbs(near.y(), far.y(), 1e-5);
}

test "every part of a figure, whole or in pieces, lies in marked cells" {
    // The shader skips unmarked cells, so a miss would cut a shadow off. The
    // sweep places figures all over, at the edges and outside the map.
    const testing = std.testing;
    var sun: SunMap = undefined;
    sun.matrix = fit(math.Vec3.init(-30, -20, -1), math.Vec3.init(30, 20, 13), math.Vec3.init(0.48, -0.64, -0.6));
    var marked: u32 = 0;
    for (0..200) |i| {
        const f: f32 = @floatFromInt(i);
        const centre = math.Vec3.init(@sin(f * 1.7) * 36, @cos(f * 2.3) * 25, 6 + 7 * @sin(f));
        const dead: f32 = if (i % 3 == 0) 0.4 else 0;
        markFigures(&sun, &.{.{ .centre = math.Vec4.fromVec3(centre, dead), .facing = math.Vec4.init(1, 0, 0, 0), .color = math.Vec4.init(0, 0, 0, 0), .push = math.Vec4.init(4, 0, 2, 0), .body = math.Vec4.zero, .arms = math.Vec4.zero, .more = math.Vec4.zero }});
        for (0..64) |k| {
            const turn: f32 = @floatFromInt(k);
            const away = math.Vec3.init(@sin(turn * 2.1), @cos(turn * 1.3), @sin(turn * 0.7)).normalize();
            // At most 1.5 of the push and 5.7 of its own speed.
            const point = sun.matrix.mulPoint(centre.add(away.scale(1.0)).add(math.Vec3.init(6 + 3.2, 0, 3).scale(dead)));
            if (@abs(point.x()) >= 1 or @abs(point.y()) >= 1) continue;
            const column: usize = @intFromFloat((point.x() * 0.5 + 0.5) * limits.FIGURE_CELLS);
            const row: usize = @intFromFloat((0.5 - point.y() * 0.5) * limits.FIGURE_CELLS);
            const bit = row * limits.FIGURE_CELLS + column;
            try testing.expect(sun.near[bit / 32] >> @intCast(bit % 32) & 1 != 0);
            marked += 1;
        }
    }
    try testing.expect(marked > 5000);
    markFigures(&sun, &.{});
    for (sun.near) |word| try testing.expectEqual(@as(u32, 0), word);
}
