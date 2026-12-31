//! The wheat of `hog_field.zig`: one instanced draw after the level, in
//! the same encoder. Each tuft is 16 bytes and 18 vertices made in the vertex
//! shader (`field.metal`), so the whole field is about 0.7 MB and never
//! changes after init. Only the wind's clock goes up each frame.

const std = @import("std");
const assert = std.debug.assert;

const hog_field = @import("hog_field.zig");
const limits = @import("../limits.zig");
const metal_api = @import("../platform/metal_api.zig");
const objc = @import("../platform/objc.zig");
const plans = @import("plan.zig");
const pipelines = @import("../gfx/pipelines.zig");
const shaders = @import("shaders.zig");

/// Six stalks of three corners.
const TUFT_VERTICES: c_ulong = 18;
/// The wind repeats this often, so that its clock stays exact in an f32.
const WIND_PERIOD_NS: u64 = 3600 * std.time.ns_per_s;

pub const Crop = struct {
    pso: pipelines.SolidPso,
    tufts: objc.Id,
    tuft_count: u32,
};

pub noinline fn initInPlace(self: *Crop, device: objc.Id, formats: pipelines.Formats, plan: *const plans.Plan) !void {
    assert(device != null);
    assert(formats.sample_count > 0);
    try pipelines.solidInitInPlace(&self.pso, device, .{
        .msl = shaders.field_msl,
        .vertex = "crop_vertex",
        .fragment = "crop_fragment",
    }, formats.color, formats.depth, formats.surface, formats.sample_count);

    const bytes: c_ulong = limits.MAX_CROP_TUFTS * @sizeOf(hog_field.Tuft);
    const shared: c_ulong = @backingInt(metal_api.MTLResourceOptions.storage_mode_shared);
    self.tufts = objc.msg(objc.Id, device, objc.sel("newBufferWithLength:options:"), .{ bytes, shared });
    if (self.tufts == null) return error.CropFailed;
    sow(self, plan);
}

/// Replace the wheat with the one for `plan`. No frame may be reading it.
pub fn sow(self: *Crop, plan: *const plans.Plan) void {
    assert(self.tufts != null);
    const contents = objc.msg0(?*anyopaque, self.tufts, objc.sel("contents"));
    self.tuft_count = hog_field.plant(plan, @ptrCast(@alignCast(contents.?)));
    assert(self.tuft_count > 0);
}

/// Draw the wheat with what the level left bound: the frame's uniforms, the
/// sun's matrix, its shadows and which land this is.
pub fn draw(context: *const anyopaque, encoder: objc.Id, now_ns: u64) void {
    const self: *const Crop = @ptrCast(@alignCast(context));
    assert(encoder != null);
    assert(self.tuft_count > 0);
    const time_s: f32 = @floatCast(@as(f64, @floatFromInt(now_ns % WIND_PERIOD_NS)) / std.time.ns_per_s);
    objc.msg(void, encoder, objc.sel("setRenderPipelineState:"), .{self.pso.pipeline_state});
    objc.msg(void, encoder, objc.sel("setDepthStencilState:"), .{self.pso.depth_stencil});
    // A stalk has no thickness, so both of its sides show. The next pass
    // sets its own culling.
    objc.msg(void, encoder, objc.sel("setCullMode:"), .{@as(c_ulong, @backingInt(metal_api.MTLCullMode.none))});
    objc.msg(void, encoder, objc.sel("setVertexBuffer:offset:atIndex:"), .{ self.tufts, @as(c_ulong, 0), @as(c_ulong, 0) });
    objc.msg(void, encoder, objc.sel("setVertexBytes:length:atIndex:"), .{ @as(?*const anyopaque, @ptrCast(&time_s)), @as(c_ulong, @sizeOf(f32)), @as(c_ulong, 4) });
    objc.msg(void, encoder, objc.sel("drawPrimitives:vertexStart:vertexCount:instanceCount:"), .{
        @as(c_ulong, @backingInt(metal_api.MTLPrimitiveType.triangle)), @as(c_ulong, 0), TUFT_VERTICES, @as(c_ulong, self.tuft_count),
    });
}
