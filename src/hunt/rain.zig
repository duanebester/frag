//! Rain, or snow on the snowy map: one instanced draw after the wheat, in the
//! same encoder. A drop is one thin triangle that the vertex shader
//! (`rain.metal`) places in a box of air around the eye, so there is no buffer
//! and nothing to update. Drops stay put in the world as the hunter moves
//! through them.

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");
const metal_api = @import("../platform/metal_api.zig");
const objc = @import("../platform/objc.zig");
const pipelines = @import("../gfx/pipelines.zig");
const shaders = @import("shaders.zig");

/// The clock starts over this often, so that it stays exact in an f32. All
/// drops jump then, which looks like rain too.
const PERIOD_NS: u64 = 600 * std.time.ns_per_s;

pub fn initInPlace(self: *pipelines.SolidPso, device: objc.Id, formats: pipelines.Formats) !void {
    assert(device != null);
    assert(formats.sample_count > 0);
    try pipelines.solidInitInPlace(self, device, .{
        .msl = shaders.rain_msl,
        .vertex = "rain_vertex",
        .fragment = "rain_fragment",
    }, formats.color, formats.depth, formats.surface, formats.sample_count);
}

/// Draw `strength` of a full rain, from 0 to 1, with the frame's uniforms that
/// the level left bound.
pub fn draw(self: *const pipelines.SolidPso, encoder: objc.Id, strength: f32, now_ns: u64) void {
    assert(encoder != null);
    assert(strength >= 0);
    assert(strength <= 1);
    const drops: u32 = @intFromFloat(strength * limits.MAX_RAIN_DROPS);
    if (drops == 0) return;
    const time_s: f32 = @floatCast(@as(f64, @floatFromInt(now_ns % PERIOD_NS)) / std.time.ns_per_s);
    objc.msg(void, encoder, objc.sel("setRenderPipelineState:"), .{self.pipeline_state});
    objc.msg(void, encoder, objc.sel("setDepthStencilState:"), .{self.depth_stencil});
    objc.msg(void, encoder, objc.sel("setCullMode:"), .{@as(c_ulong, @backingInt(metal_api.MTLCullMode.none))});
    objc.msg(void, encoder, objc.sel("setVertexBytes:length:atIndex:"), .{ @as(?*const anyopaque, @ptrCast(&time_s)), @as(c_ulong, @sizeOf(f32)), @as(c_ulong, 4) });
    objc.msg(void, encoder, objc.sel("drawPrimitives:vertexStart:vertexCount:instanceCount:"), .{
        @as(c_ulong, @backingInt(metal_api.MTLPrimitiveType.triangle)), @as(c_ulong, 0), @as(c_ulong, 3), @as(c_ulong, drops),
    });
}
