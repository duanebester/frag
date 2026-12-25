//! Sun shadow map and sky image, both drawn at startup.
//!
//! The sun never moves and the map rarely does, so one depth image seen from the sun
//! gives crisp shadows on every surface for the price of a few texture
//! reads. The sky and its clouds are fixed for the same reason, and
//! reading them back is far cheaper than redoing the noise per pixel.
//! Both share the opaque pass's shader library.
const std = @import("std");
const assert = std.debug.assert;
const buffers = @import("buffers.zig");
const cocoa = @import("../platform/cocoa.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const metal_api = @import("../platform/metal_api.zig");
const objc = @import("../platform/objc.zig");
const pipelines = @import("pipelines.zig");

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
    /// Where the pieces were when the shadows were last drawn.
    drawn: buffers.Motions,
};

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
    self.pipeline = try makePipeline(options.device, options.pso.library, .{ .vertex = "sun_vertex", .fragment = null });
    self.depth_stencil = options.pso.depth_stencil;

    const command = objc.msg0(objc.Id, options.queue, objc.sel("commandBuffer")) orelse return error.SunMapFailed;
    try drawShadows(self, command, options.mesh, &buffers.Motions.still);
    try drawSky(self, command, options);
    objc.msg0(void, command, objc.sel("commit"));
    objc.msg0(void, command, objc.sel("waitUntilCompleted"));
    if (objc.msg0(objc.Id, command, objc.sel("error")) != null) return error.SunMapFailed;
}

/// Redraw the shadows if the pieces moved since last time. Metal runs
/// this before any later pass in the same command buffer reads them.
pub fn refresh(self: *SunMap, command: objc.Id, mesh: *const buffers.StaticMesh, motions: *const buffers.Motions) void {
    assert(command != null);
    assert(mesh.piece_count <= motions.offsets.len);
    // The blend is light and casts no shadow.
    if (std.meta.eql(motions.offsets, self.drawn.offsets)) return;
    // A frame with stale shadows beats a dropped one; the next one retries.
    drawShadows(self, command, mesh, motions) catch return;
}

fn drawShadows(self: *SunMap, command: objc.Id, mesh: *const buffers.StaticMesh, motions: *const buffers.Motions) error{SunMapFailed}!void {
    assert(command != null);
    assert(self.pipeline != null);
    const pass = objc.msg0(objc.Id, objc.cls("MTLRenderPassDescriptor"), objc.sel("renderPassDescriptor"));
    const depth = objc.msg0(objc.Id, pass, objc.sel("depthAttachment"));
    objc.msg(void, depth, objc.sel("setTexture:"), .{self.texture});
    objc.msg(void, depth, objc.sel("setLoadAction:"), .{@as(c_ulong, @backingInt(metal_api.MTLLoadAction.clear))});
    objc.msg(void, depth, objc.sel("setStoreAction:"), .{@as(c_ulong, @backingInt(metal_api.MTLStoreAction.store))});
    objc.msg(void, depth, objc.sel("setClearDepth:"), .{@as(f64, 1)});

    const encoder = objc.msg(objc.Id, command, objc.sel("renderCommandEncoderWithDescriptor:"), .{pass}) orelse return error.SunMapFailed;
    objc.msg(void, encoder, objc.sel("setRenderPipelineState:"), .{self.pipeline});
    objc.msg(void, encoder, objc.sel("setDepthStencilState:"), .{self.depth_stencil});
    // Both sides cast shadows, so an open edge can never leak light.
    objc.msg(void, encoder, objc.sel("setCullMode:"), .{@as(c_ulong, @backingInt(metal_api.MTLCullMode.none))});
    objc.msg(void, encoder, objc.sel("setVertexBuffer:offset:atIndex:"), .{ mesh.vertex_buffer, @as(c_ulong, 0), @as(c_ulong, 0) });
    objc.msg(void, encoder, objc.sel("setVertexBytes:length:atIndex:"), .{ @as(?*const anyopaque, @ptrCast(&self.matrix)), @as(c_ulong, @sizeOf(math.Mat4)), @as(c_ulong, 3) });
    buffers.drawPieces(mesh, encoder, motions);
    objc.msg0(void, encoder, objc.sel("endEncoding"));
    self.drawn = motions.*;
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

/// Bind for the opaque pass, next to its other vertex-stage inputs.
pub fn bind(self: *const SunMap, encoder: objc.Id) void {
    assert(encoder != null);
    assert(self.texture != null);
    objc.msg(void, encoder, objc.sel("setVertexBytes:length:atIndex:"), .{ @as(?*const anyopaque, @ptrCast(&self.matrix)), @as(c_ulong, @sizeOf(math.Mat4)), @as(c_ulong, 3) });
    objc.msg(void, encoder, objc.sel("setFragmentTexture:atIndex:"), .{ self.texture, @as(c_ulong, 0) });
    objc.msg(void, encoder, objc.sel("setFragmentTexture:atIndex:"), .{ self.sky, @as(c_ulong, 1) });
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
