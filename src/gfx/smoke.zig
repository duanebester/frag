//! The smoke and fire of grenades, drawn into a small image of the screen.
//!
//! A blast close by fills the screen many layers deep. Drawn at full size,
//! three of them took 7 ms at 5120x2880, more than a whole frame at 240 fps.
//! Smoke has no fine detail, so its layers are drawn into an image with a
//! sixteenth of those pixels, and the effects pass lays that over the scene
//! once. The image has a fixed size, so its cost does not grow with the
//! screen and a resize leaves it alone.
//!
//! It is drawn before the scene, whose depths never leave tile memory. A
//! second image records how far away the smoke is, and how deep, so the
//! effects pass can hide what lies behind a wall with an edge as sharp as
//! the screen itself.
const std = @import("std");
const assert = std.debug.assert;
const limits = @import("../limits.zig");
const metal_api = @import("../platform/metal_api.zig");
const objc = @import("../platform/objc.zig");
const pipelines = @import("pipelines.zig");
const shaders = @import("shaders.zig");

pub const Smoke = struct {
    /// Premultiplied color. Fragment texture 0 of the effects pass.
    color: objc.Id,
    /// Distance and its square, weighted like the color. Fragment texture 1.
    depths: objc.Id,
    pipeline: objc.Id,
};

/// The puffs of one frame.
pub const Puffs = struct {
    buffer: objc.Id,
    offset_bytes: u32,
    count: u32,
    uniforms: *const shaders.FxUniforms,
    /// Null for the usual pipeline (`look.zig`).
    look: objc.Id,
};

/// `library` is the one the effects pass was built from.
pub fn initInPlace(self: *Smoke, device: objc.Id, library: objc.Id) error{SmokeFailed}!void {
    assert(device != null);
    assert(library != null);
    self.color = try makeImage(device);
    self.depths = try makeImage(device);
    self.pipeline = try makePipeline(device, library, shaders.smoke_fragment_fn_name);
}

/// Metal finishes this before the effects pass of the same command buffer
/// reads the images.
pub fn draw(self: *const Smoke, command: objc.Id, puffs: *const Puffs) void {
    assert(command != null);
    assert(puffs.count > 0);
    const pass = objc.msg0(objc.Id, objc.cls("MTLRenderPassDescriptor"), objc.sel("renderPassDescriptor"));
    const attachments = objc.msg0(objc.Id, pass, objc.sel("colorAttachments"));
    for ([_]objc.Id{ self.color, self.depths }, 0..) |image, index| {
        const attachment = objc.msg(objc.Id, attachments, objc.sel("objectAtIndexedSubscript:"), .{@as(c_ulong, index)});
        objc.msg(void, attachment, objc.sel("setTexture:"), .{image});
        objc.msg(void, attachment, objc.sel("setLoadAction:"), .{@as(c_ulong, @backingInt(metal_api.MTLLoadAction.clear))});
        objc.msg(void, attachment, objc.sel("setStoreAction:"), .{@as(c_ulong, @backingInt(metal_api.MTLStoreAction.store))});
        objc.msg(void, attachment, objc.sel("setClearColor:"), .{metal_api.MTLClearColor.init(0, 0, 0, 0)});
    }

    // Without an encoder the last image stays up for one more frame.
    const encoder = objc.msg(objc.Id, command, objc.sel("renderCommandEncoderWithDescriptor:"), .{pass}) orelse return;
    defer objc.msg0(void, encoder, objc.sel("endEncoding"));

    objc.msg(void, encoder, objc.sel("setRenderPipelineState:"), .{puffs.look orelse self.pipeline});
    objc.msg(void, encoder, objc.sel("setCullMode:"), .{@as(c_ulong, @backingInt(metal_api.MTLCullMode.none))});
    objc.msg(void, encoder, objc.sel("setVertexBuffer:offset:atIndex:"), .{ puffs.buffer, @as(c_ulong, puffs.offset_bytes), @as(c_ulong, 0) });
    objc.msg(void, encoder, objc.sel("setVertexBytes:length:atIndex:"), .{ @as(?*const anyopaque, @ptrCast(puffs.uniforms)), @as(c_ulong, @sizeOf(shaders.FxUniforms)), @as(c_ulong, 1) });
    objc.msg(void, encoder, objc.sel("drawPrimitives:vertexStart:vertexCount:instanceCount:"), .{
        @as(c_ulong, @backingInt(metal_api.MTLPrimitiveType.triangle)), @as(c_ulong, 0), @as(c_ulong, 6), @as(c_ulong, puffs.count),
    });
}

/// Both images hold products that eight bits would show as bands.
const FORMAT = metal_api.MTLPixelFormat.rgba16float;

fn makeImage(device: objc.Id) error{SmokeFailed}!objc.Id {
    assert(device != null);
    const desc = objc.msg(objc.Id, objc.cls("MTLTextureDescriptor"), objc.sel("texture2DDescriptorWithPixelFormat:width:height:mipmapped:"), .{
        @as(c_ulong, @backingInt(FORMAT)), @as(c_ulong, limits.SMOKE_IMAGE_WIDTH), @as(c_ulong, limits.SMOKE_IMAGE_HEIGHT), @as(bool, false),
    });
    assert(desc != null);
    const usage = @backingInt(metal_api.MTLTextureUsage.render_target) | @backingInt(metal_api.MTLTextureUsage.shader_read);
    objc.msg(void, desc, objc.sel("setUsage:"), .{@as(c_ulong, usage)});
    objc.msg(void, desc, objc.sel("setStorageMode:"), .{@as(c_ulong, @backingInt(metal_api.MTLStorageMode.private))});
    return objc.msg(objc.Id, device, objc.sel("newTextureWithDescriptor:"), .{desc}) orelse error.SmokeFailed;
}

/// The same for a look, from source. The caller releases it.
pub fn makeState(device: objc.Id, program: pipelines.Program) !objc.Id {
    assert(device != null);
    const library = try pipelines.compileLibrary(device, program.msl);
    defer objc.msg0(void, library, objc.sel("release"));

    assert(std.mem.eql(u8, program.vertex, shaders.fx_vertex_fn_name));
    return makePipeline(device, library, program.fragment);
}

fn makePipeline(device: objc.Id, library: objc.Id, fragment_name: [:0]const u8) error{SmokeFailed}!objc.Id {
    assert(device != null);
    assert(library != null);
    const desc = objc.msg0(objc.Id, objc.cls("MTLRenderPipelineDescriptor"), objc.sel("new"));
    assert(desc != null);
    defer objc.msg0(void, desc, objc.sel("release"));

    const vertex = try findFunction(library, shaders.fx_vertex_fn_name);
    defer objc.msg0(void, vertex, objc.sel("release"));

    const fragment = try findFunction(library, fragment_name);
    defer objc.msg0(void, fragment, objc.sel("release"));

    objc.msg(void, desc, objc.sel("setVertexFunction:"), .{vertex});
    objc.msg(void, desc, objc.sel("setFragmentFunction:"), .{fragment});
    const attachments = objc.msg0(objc.Id, desc, objc.sel("colorAttachments"));
    // Each layer covers the ones before it, in both images alike, so a
    // distance divided by its alpha is the average of what can be seen.
    const over: c_ulong = @backingInt(metal_api.MTLBlendFactor.one_minus_source_alpha);
    const one: c_ulong = @backingInt(metal_api.MTLBlendFactor.one);
    for (0..2) |index| {
        const attachment = objc.msg(objc.Id, attachments, objc.sel("objectAtIndexedSubscript:"), .{@as(c_ulong, index)});
        objc.msg(void, attachment, objc.sel("setPixelFormat:"), .{@as(c_ulong, @backingInt(FORMAT))});
        objc.msg(void, attachment, objc.sel("setBlendingEnabled:"), .{true});
        objc.msg(void, attachment, objc.sel("setSourceRGBBlendFactor:"), .{one});
        objc.msg(void, attachment, objc.sel("setDestinationRGBBlendFactor:"), .{over});
        objc.msg(void, attachment, objc.sel("setSourceAlphaBlendFactor:"), .{one});
        objc.msg(void, attachment, objc.sel("setDestinationAlphaBlendFactor:"), .{over});
    }
    var failure: objc.Id = null;
    return objc.msg(objc.Id, device, objc.sel("newRenderPipelineStateWithDescriptor:error:"), .{ desc, &failure }) orelse error.SmokeFailed;
}

fn findFunction(library: objc.Id, name: [:0]const u8) error{SmokeFailed}!objc.Id {
    assert(library != null);
    assert(name.len > 0);
    const text = objc.msg(objc.Id, objc.cls("NSString"), objc.sel("stringWithUTF8String:"), .{@as([*:0]const u8, name.ptr)});
    return objc.msg(objc.Id, library, objc.sel("newFunctionWithName:"), .{text}) orelse error.SmokeFailed;
}
