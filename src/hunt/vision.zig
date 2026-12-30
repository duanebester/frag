//! What the hunter sees through: their own eyes, with or without a flashlight,
//! night vision or a thermal sight. The flashlight lights the scene where it is
//! drawn (`harvest.metal`). The last two repaint the finished scene in one draw
//! before the HUD (`vision.metal`): night vision in the encoder the scene used, and
//! the thermal sight from a texture, because a blur needs a pixel's neighbours.

const std = @import("std");
const assert = std.debug.assert;

const objc = @import("../platform/objc.zig");
const metal_api = @import("../platform/metal_api.zig");
const pipelines = @import("../gfx/pipelines.zig");

pub const Vision = enum(u32) {
    eyes = 0,
    night = 1,
    thermal = 2,
    lamp = 3,

    /// What one press of the key changes it to, for a hunter with a flashlight
    /// or one who left it at home.
    pub fn next(self: Vision, has_lamp: bool) Vision {
        return switch (self) {
            .eyes => if (has_lamp) .lamp else .night,
            .lamp => .night,
            .night => .thermal,
            .thermal => .eyes,
        };
    }

    /// Whether the finished scene is painted over.
    pub fn repaints(self: Vision) bool {
        return self == .night or self == .thermal;
    }

    pub fn note(self: Vision) []const u8 {
        return switch (self) {
            .eyes => KEY_HINT ++ "LIGHT AND GOGGLES OFF",
            .lamp => KEY_HINT ++ "FLASHLIGHT",
            .night => KEY_HINT ++ "NIGHT VISION",
            .thermal => KEY_HINT ++ "THERMAL",
        };
    }
};

/// A phone has a button for it instead of a key.
const KEY_HINT = if (@import("builtin").target.os.tag == .ios) "" else "N: ";

/// Mirrored in `vision.metal`.
pub const Uniforms = extern struct {
    gain: f32,
    seed: f32,
    aspect: f32,
};

comptime {
    assert(@sizeOf(Uniforms) == 12);
    assert(@offsetOf(Uniforms, "aspect") == 8);
}

pub const night_program = programOf("night_fragment");
pub const thermal_program = programOf("thermal_fragment");

fn programOf(fragment: [:0]const u8) pipelines.Program {
    assert(fragment.len > 0);
    return .{ .msl = @embedFile("vision.metal"), .vertex = "vision_vertex", .fragment = fragment };
}

pub const Context = struct {
    pso: *const pipelines.HudPso,
    /// What the thermal sight reads, and null for night vision.
    scene: objc.Id,
    uniforms: Uniforms,
};

/// At night the scene is about a quarter as bright as at dusk. Goggles make up
/// for it, so they show the field equally well at any hour.
const NIGHT_GAIN: f32 = 2.9;

pub fn uniformsFor(options: struct { night: f32, aspect: f32, now_ns: u64 }) Uniforms {
    assert(options.night >= -1);
    assert(options.night <= 1);
    assert(options.aspect > 0);
    // New grain 30 times per second. Faster than that it turns to gray.
    const step = options.now_ns / (std.time.ns_per_s / 30) % 64;
    return .{
        .gain = std.math.lerp(1, NIGHT_GAIN, @max(options.night, 0)),
        .seed = @floatFromInt(step),
        .aspect = options.aspect,
    };
}

/// The `rg.EncodeFn` of the pass.
pub fn encode(encoder: objc.Id, ctx: ?*const anyopaque) void {
    assert(encoder != null);
    assert(ctx != null);
    const self: *const Context = @ptrCast(@alignCast(ctx.?));
    objc.msg(void, encoder, objc.sel("setRenderPipelineState:"), .{self.pso.pipeline_state});
    objc.msg(void, encoder, objc.sel("setDepthStencilState:"), .{self.pso.depth_stencil});
    for ([_]objc.Sel{ objc.sel("setVertexBytes:length:atIndex:"), objc.sel("setFragmentBytes:length:atIndex:") }) |set_bytes| {
        objc.msg(void, encoder, set_bytes, .{ @as(?*const anyopaque, @ptrCast(&self.uniforms)), @as(c_ulong, @sizeOf(Uniforms)), @as(c_ulong, 0) });
    }
    if (self.scene) |scene| objc.msg(void, encoder, objc.sel("setFragmentTexture:atIndex:"), .{ scene, @as(c_ulong, 0) });
    objc.msg(void, encoder, objc.sel("drawPrimitives:vertexStart:vertexCount:"), .{
        @as(c_ulong, @backingInt(metal_api.MTLPrimitiveType.triangle)), @as(c_ulong, 0), @as(c_ulong, 3),
    });
}
