//! Ways of seeing, for any game that wants them: the player's own eyes, with or
//! without a flashlight, night vision and a thermal sight. The flashlight is
//! for the game's own shaders to draw (`Goggles.lamp`). The other two repaint the
//! finished scene in one draw before the HUD (`vision.metal`): night vision in the
//! encoder the scene used, and the thermal sight from a picture taken a moment
//! ago, because it lags.
//!
//! A game keeps a `Goggles` and passes its own hooks on to it
//! (`engine/game.zig`).

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");
const objc = @import("../platform/objc.zig");
const metal_api = @import("../platform/metal_api.zig");
const frame = @import("frame.zig");
const pipelines = @import("pipelines.zig");

/// How long the screen says which goggles are on.
const NOTE_NS: u64 = 1500 * std.time.ns_per_ms;

pub const Vision = enum(u32) {
    eyes = 0,
    night = 1,
    thermal = 2,
    lamp = 3,

    /// What one press of the key changes it to, for a player with a flashlight
    /// or one without.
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
            .eyes => KEY_HINT ++ "GOGGLES OFF",
            .lamp => KEY_HINT ++ "FLASHLIGHT",
            .night => KEY_HINT ++ "NIGHT VISION",
            .thermal => KEY_HINT ++ "THERMAL",
        };
    }
};

/// A phone has a button for it instead of a key.
const KEY_HINT = if (@import("builtin").target.os.tag == .ios) "" else "N: ";

/// Mirrored in `vision.metal`.
const Uniforms = extern struct {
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
/// something that runs has to lead. That is its price for showing the living in
/// the dark and in fog: sharp and live, nobody would use anything else.
const Feed = struct {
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

/// What one player sees through.
pub const Goggles = struct {
    seeing: Vision,
    /// When they last changed it, or 0 for never.
    changed_ns: u64,
    feed: Feed,
    /// What this frame is painted with. Here because it has to last until the
    /// frame is encoded.
    painted: Context,
    /// Both set by `initGraphics`.
    night_vision: pipelines.HudPso,
    thermal: pipelines.HudPso,

    pub fn initInPlace(self: *Goggles) void {
        self.seeing = .eyes;
        self.changed_ns = 0;
        self.feed.clear();
        assert(!self.seeing.repaints());
    }

    pub fn initGraphics(self: *Goggles, device: objc.Id, formats: pipelines.Formats) !void {
        assert(device != null);
        assert(formats.sample_count > 0);
        try pipelines.hudInitInPlace(&self.night_vision, device, programOf("night_fragment"), formats.color, formats.depth, formats.surface, formats.sample_count);
        try pipelines.hudInitInPlace(&self.thermal, device, programOf("thermal_fragment"), formats.color, formats.depth, formats.surface, formats.sample_count);
    }

    /// Go on to the next way of seeing if the player `tapped` for it. A
    /// flashlight that was left at home goes out.
    pub fn press(self: *Goggles, options: struct { tapped: bool, has_lamp: bool, now_ns: u64 }) void {
        assert(options.now_ns > 0);
        assert(self.changed_ns <= options.now_ns);
        if (!options.has_lamp and self.seeing == .lamp) self.seeing = .eyes;
        if (!options.tapped) return;
        self.seeing = self.seeing.next(options.has_lamp);
        self.changed_ns = options.now_ns;
    }

    /// How bright the flashlight is, from 0 for off to 1.
    pub fn lamp(self: *const Goggles) f32 {
        return if (self.seeing == .lamp) 1 else 0;
    }

    /// What the player sees through, just after a switch.
    pub fn note(self: *const Goggles, now_ns: u64) ?[]const u8 {
        assert(self.changed_ns <= now_ns);
        if (self.changed_ns == 0 or now_ns - self.changed_ns >= NOTE_NS) return null;
        return self.seeing.note();
    }

    /// What to paint over the finished scene, if anything.
    pub fn overlay(self: *Goggles, view: frame.View) ?frame.Overlay {
        assert(view.night >= -1);
        assert(view.aspect > 0);
        const lags = self.seeing == .thermal;
        if (!lags) self.feed.clear();
        if (!self.seeing.repaints()) return null;
        const turn: Feed.Turn = if (lags) self.feed.advance(view.past, view.now_ns) else .{ .show = null, .keep = null };
        self.painted = .{
            .pso = if (lags) &self.thermal else &self.night_vision,
            .past = if (lags) view.past else null,
            .uniforms = uniformsFor(.{ .night = view.night, .aspect = view.aspect, .now_ns = view.now_ns, .picture = turn.show }),
        };
        return .{ .ctx = &self.painted, .encode = encode, .scene = if (lags) view.scene else null, .keep = turn.keep };
    }
};

fn programOf(fragment: [:0]const u8) pipelines.Program {
    assert(fragment.len > 0);
    return .{ .msl = @embedFile("vision.metal"), .vertex = "vision_vertex", .fragment = fragment };
}

const Context = struct {
    pso: *const pipelines.HudPso,
    /// What the thermal sight reads, and null for night vision.
    past: objc.Id,
    uniforms: Uniforms,
};

/// At night the scene is about a quarter as bright as at dusk. Goggles make up
/// for it, so they show the scene equally well at any hour.
const NIGHT_GAIN: f32 = 2.9;

fn uniformsFor(options: struct { night: f32, aspect: f32, now_ns: u64, picture: ?u32 }) Uniforms {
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
fn encode(encoder: objc.Id, ctx: ?*const anyopaque) void {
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
        for (0..rate) |shot| {
            const now_ns = start_ns + shot * std.time.ns_per_s / rate;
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

test "vision: one press goes on to the next way of seeing once, says so for a moment, and skips a flashlight left at home" {
    const testing = std.testing;
    var self: Goggles = undefined;
    self.initInPlace();
    const view: frame.View = .{ .night = 0, .aspect = 1.6, .now_ns = 1, .scene = null, .past = null };
    self.press(.{ .tapped = false, .has_lamp = true, .now_ns = 5 });
    try testing.expect(self.overlay(view) == null);
    try testing.expect(self.note(5) == null);
    try testing.expectEqual(0, self.lamp());
    // The flashlight comes first, and paints nothing over.
    self.press(.{ .tapped = true, .has_lamp = true, .now_ns = 10 });
    try testing.expectEqual(1, self.lamp());
    try testing.expect(self.overlay(view) == null);
    try testing.expect(self.note(10) != null);
    try testing.expect(self.note(10 + NOTE_NS) == null);
    for ([_]u64{ 20, 30 }) |now_ns| {
        self.press(.{ .tapped = true, .has_lamp = true, .now_ns = now_ns });
        try testing.expect(self.overlay(view) != null);
        try testing.expectEqual(0, self.lamp());
    }
    self.press(.{ .tapped = true, .has_lamp = true, .now_ns = 40 });
    try testing.expect(self.overlay(view) == null);
    try testing.expectEqual(0, self.lamp());
    // It goes out when it is left at home, and the next press skips it.
    self.press(.{ .tapped = true, .has_lamp = true, .now_ns = 50 });
    try testing.expectEqual(1, self.lamp());
    self.press(.{ .tapped = false, .has_lamp = false, .now_ns = 60 });
    try testing.expectEqual(.eyes, self.seeing);
    self.press(.{ .tapped = true, .has_lamp = false, .now_ns = 70 });
    try testing.expectEqual(.night, self.seeing);
}
