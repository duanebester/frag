//! What the hunter sees through: their own eyes, with or without a flashlight,
//! night vision or a thermal sight. The flashlight lights the scene where it is
//! drawn (`harvest.metal`). The last two repaint the finished scene in one draw
//! before the HUD (`vision.metal`): night vision in the encoder the scene used, and
//! the thermal sight from a picture taken a moment ago, because it lags.

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");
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
    /// Which past picture the thermal sight shows, or -1 for none.
    picture: i32,
};

comptime {
    assert(@sizeOf(Uniforms) == 16);
    assert(@offsetOf(Uniforms, "picture") == 12);
}

/// The thermal sight's video. As on a real one the picture is new only so many
/// times a second, and late. The crosshair is not, so whoever turns or shoots at
/// a running hog has to lead. That is its price for showing hogs in the dark and
/// in fog: sharp and live, nobody would use anything else.
pub const Feed = struct {
    /// Whose layers the pictures are in.
    image: objc.Id,
    /// When each was taken, or 0 for none.
    taken_ns: [limits.PAST_PICTURES]u64,
    newest: u32,

    const GAP_NS: u64 = std.time.ns_per_s / 15;
    const LAG_NS: u64 = 150 * std.time.ns_per_ms;
    comptime {
        // One that is still to be shown is never taken over.
        assert(GAP_NS * (limits.PAST_PICTURES - 1) >= LAG_NS);
    }

    pub const Turn = struct { show: ?u32, keep: ?u32 };

    /// Forget all pictures. The sight then starts with a dark screen.
    pub fn clear(self: *Feed) void {
        self.image = null;
        self.taken_ns = @splat(0);
        self.newest = 0;
        assert(self.taken_ns[self.newest] == 0);
    }

    /// Which picture to show this frame, and where to keep this frame's, if it
    /// is time for another.
    pub fn advance(self: *Feed, image: objc.Id, now_ns: u64) Turn {
        assert(now_ns > 0);
        assert(self.taken_ns[self.newest] <= now_ns);
        if (image != self.image) {
            self.clear();
            self.image = image;
        }
        var show: ?u32 = null;
        for (self.taken_ns, 0..) |taken_ns, index| {
            if (taken_ns == 0 or now_ns - taken_ns < LAG_NS) continue;
            if (show) |best| if (self.taken_ns[best] > taken_ns) continue;
            show = @intCast(index);
        }
        const last_ns = self.taken_ns[self.newest];
        if (last_ns != 0 and now_ns - last_ns < GAP_NS) return .{ .show = show, .keep = null };
        self.newest = (self.newest + 1) % limits.PAST_PICTURES;
        self.taken_ns[self.newest] = now_ns;
        return .{ .show = show, .keep = self.newest };
    }
};

pub const night_program = programOf("night_fragment");
pub const thermal_program = programOf("thermal_fragment");

fn programOf(fragment: [:0]const u8) pipelines.Program {
    assert(fragment.len > 0);
    return .{ .msl = @embedFile("vision.metal"), .vertex = "vision_vertex", .fragment = fragment };
}

pub const Context = struct {
    pso: *const pipelines.HudPso,
    /// What the thermal sight reads, and null for night vision.
    past: objc.Id,
    uniforms: Uniforms,
};

/// At night the scene is about a quarter as bright as at dusk. Goggles make up
/// for it, so they show the field equally well at any hour.
const NIGHT_GAIN: f32 = 2.9;

pub fn uniformsFor(options: struct { night: f32, aspect: f32, now_ns: u64, picture: ?u32 }) Uniforms {
    assert(options.night >= -1);
    assert(options.night <= 1);
    assert(options.aspect > 0);
    // New grain 30 times per second. Faster than that it turns to gray.
    const step = options.now_ns / (std.time.ns_per_s / 30) % 64;
    return .{
        .gain = std.math.lerp(1, NIGHT_GAIN, @max(options.night, 0)),
        .seed = @floatFromInt(step),
        .aspect = options.aspect,
        .picture = if (options.picture) |picture| @intCast(picture) else -1,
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
    if (self.past) |past| objc.msg(void, encoder, objc.sel("setFragmentTexture:atIndex:"), .{ past, @as(c_ulong, 0) });
    objc.msg(void, encoder, objc.sel("drawPrimitives:vertexStart:vertexCount:"), .{
        @as(c_ulong, @backingInt(metal_api.MTLPrimitiveType.triangle)), @as(c_ulong, 0), @as(c_ulong, 3),
    });
}

test "vision: the thermal sight is dark at first, then late by the same little while, and never shows what it is taking" {
    const testing = std.testing;
    var pictures: [2]u32 = undefined;
    var feed: Feed = undefined;
    feed.clear();
    // 120 frames a second, then a phone that manages 24.
    for ([_]u64{ 120, 24 }, &pictures) |rate, *image| {
        const start_ns: u64 = std.time.ns_per_s;
        var taken: [limits.PAST_PICTURES]u64 = @splat(0);
        var kept: u32 = 0;
        for (0..rate) |frame| {
            const now_ns = start_ns + frame * std.time.ns_per_s / rate;
            const turn = feed.advance(@ptrCast(image), now_ns);
            if (turn.show) |show| {
                const late_ns = now_ns - taken[show];
                try testing.expect(late_ns >= 150 * std.time.ns_per_ms);
                try testing.expect(late_ns <= 250 * std.time.ns_per_ms);
                try testing.expect(turn.keep != show);
            } else try testing.expect(now_ns - start_ns < 150 * std.time.ns_per_ms);
            if (turn.keep) |keep| {
                taken[keep] = now_ns;
                kept += 1;
            }
        }
        try testing.expect(kept >= 12 and kept <= 15);
        // Another texture, as after a resize, holds none of these pictures.
        feed.taken_ns = @splat(0);
        feed.image = null;
    }
}
