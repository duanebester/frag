//! The HUD's letters: the system font, drawn once into one gray texture.
//!
//! Every letter at every size the HUD uses is baked at startup, and again
//! when the window changes height. A frame then costs one quad and one
//! texture lookup per letter, and never waits for a font. Each size is
//! drawn at the exact pixels it covers, because a scaled letter is blurred.
//!
//! The texture reads straight from the memory CoreText draws into, so there
//! is no copy to upload. That is safe only because the frame loop waits for
//! the last frame's GPU work before it looks for a new window size.

const std = @import("std");
const assert = std.debug.assert;

const coretext = @import("../platform/coretext.zig");
const metal_api = @import("../platform/metal_api.zig");
const objc = @import("../platform/objc.zig");

/// A multiple of 256, which every GPU accepts as the row length of a
/// texture that lives in a buffer.
pub const ATLAS_WIDTH: u32 = 2560;
pub const ATLAS_HEIGHT: u32 = 2048;
pub const ATLAS_BYTES: u32 = ATLAS_WIDTH * ATLAS_HEIGHT;

/// The HUD's unit is 1/1080 of the screen height. Letters are baked for
/// screens up to 2880 pixels high and stretched on anything taller.
const UNIT_MAX: f32 = 2880.0 / 1080.0;
/// Clear pixels around each letter, so its neighbours never bleed in.
const PADDING: u32 = 2;

/// Symbols the kill feed draws between the names. They are control codes,
/// which no message can contain.
pub const HEADSHOT = 1;
pub const FIST = 2;
pub const GRENADE = 3;
/// And those on buttons, after Lucide's `settings`, `info` and `x`
/// (`LICENSE-LUCIDE`).
pub const GEAR = 4;
pub const INFO = 5;
pub const CROSS = 6;
const feed_icons = [_]u8{ HEADSHOT, FIST, GRENADE };
const button_icons = [_]u8{ GEAR, INFO, CROSS };

pub const Style = enum { small, feed, body, heading, score, title };
const STYLES = @typeInfo(Style).@"enum".field_names.len;

const Spec = struct {
    /// Height of a capital letter in HUD units.
    cap: f32,
    first: u8 = ' ',
    last: u8 = '~',
    icons: []const u8 = &.{},
};

/// The two largest sizes hold only what they show, or they would need an
/// atlas twice as big.
const specs = [STYLES]Spec{
    .{ .cap = 14 },
    .{ .cap = 18, .icons = &feed_icons },
    .{ .cap = 21, .icons = &(feed_icons ++ button_icons) },
    .{ .cap = 28, .icons = &button_icons },
    .{ .cap = 35, .first = '0', .last = '9' },
    .{ .cap = 91, .first = 'A', .last = 'Z' },
};

pub const Glyph = struct {
    /// Where it is in the atlas. A space has no width.
    x: u16 = 0,
    y: u16 = 0,
    width: u16 = 0,
    height: u16 = 0,
    /// From the pen on the baseline to the top left corner, `rise` upwards.
    left: f32 = 0,
    rise: f32 = 0,
    /// To the next letter. 0 means this style does not have the character.
    advance: f32 = 0,
};

pub const Letters = struct {
    /// Indexed by character.
    table: [STYLES][128]Glyph,
    /// Height of a capital in baked pixels: whole, so its top edge is sharp.
    caps: [STYLES]f32,
    /// Screen pixels per baked pixel. 1 on every screen up to `UNIT_MAX`.
    stretch: f32,

    /// Draw every letter for a screen `height_px` high. Everything that can
    /// fail comes first, so a failure leaves the old letters usable.
    pub noinline fn bake(self: *Letters, pixels: []u8, height_px: f32) error{FontFailed}!void {
        assert(pixels.len == ATLAS_BYTES);
        assert(height_px >= 1);
        const unit = @min(height_px / 1080.0, UNIT_MAX);
        const bitmap = try coretext.Bitmap.open(pixels, ATLAS_WIDTH, ATLAS_HEIGHT);
        defer bitmap.close();

        var fonts: [STYLES]coretext.Font = undefined;
        var opened: u32 = 0;
        defer for (fonts[0..opened]) |font| font.close();
        for (&fonts, specs) |*font, spec| {
            font.* = try coretext.Font.open(@max(4, @round(spec.cap * unit)));
            opened += 1;
        }

        @memset(pixels, 0);
        self.stretch = height_px / 1080.0 / unit;
        var shelf: Shelf = .{};
        for (&self.table, &self.caps, specs, fonts) |*row, *cap, spec, font| {
            row.* = @splat(.{});
            cap.* = @max(4, @round(spec.cap * unit));
            shelf.nextRow();
            for (spec.first..spec.last + 1) |character| row[character] = bakeLetter(bitmap, &shelf, font, @intCast(character));
            for (spec.icons) |icon| row[icon] = bakeIcon(bitmap, &shelf, icon, cap.*);
        }
        assert(self.stretch >= 1);
    }

    pub fn glyph(self: *const Letters, style: Style, character: u8) *const Glyph {
        assert(character < 128);
        const found = &self.table[@backingInt(style)][character];
        // Every message is written in the alphabet of its style.
        assert(found.advance > 0);
        return found;
    }

    /// Height of a capital letter on screen, in pixels.
    pub fn capHeight(self: *const Letters, style: Style) f32 {
        const height = self.caps[@backingInt(style)] * self.stretch;
        assert(height > 0);
        return height;
    }

    /// Width of `text` on screen, in pixels.
    pub fn widthOf(self: *const Letters, style: Style, text: []const u8) f32 {
        assert(text.len > 0);
        assert(text.len <= 64);
        var width: f32 = 0;
        for (text) |character| width += self.glyph(style, character).advance;
        return width * self.stretch;
    }
};

/// Fills the atlas left to right in rows, each as high as its tallest letter.
const Shelf = struct {
    x: u32 = 0,
    y: u32 = 0,
    height: u32 = 0,

    fn nextRow(self: *Shelf) void {
        self.x = 0;
        self.y += self.height;
        self.height = 0;
        assert(self.y <= ATLAS_HEIGHT);
    }

    fn place(self: *Shelf, width: u32, height: u32) struct { x: u32, y: u32 } {
        assert(width <= ATLAS_WIDTH);
        if (self.x + width > ATLAS_WIDTH) self.nextRow();
        self.height = @max(self.height, height);
        // The sizes are fixed and a test bakes the largest screen, so
        // running out means that `specs` outgrew the atlas.
        assert(self.y + self.height <= ATLAS_HEIGHT);
        defer self.x += width;
        return .{ .x = self.x, .y = self.y };
    }
};

fn bakeLetter(bitmap: coretext.Bitmap, shelf: *Shelf, font: coretext.Font, character: u8) Glyph {
    const shape = font.shapeOf(character);
    const box = shape.bounds;
    if (box.size.width <= 0 or box.size.height <= 0) return .{ .advance = shape.advance };
    // Whole pixels around the ink, so that the baseline stays on one.
    const left: f32 = @floatCast(@floor(box.origin.x));
    const bottom: f32 = @floatCast(@floor(box.origin.y));
    const right: f32 = @floatCast(@ceil(box.origin.x + box.size.width));
    const top: f32 = @floatCast(@ceil(box.origin.y + box.size.height));
    assert(right > left);
    assert(top > bottom);
    const glyph = reserve(shelf, .{ .left = left, .rise = top, .width = right - left, .height = top - bottom, .advance = shape.advance });
    const pen = penOf(&glyph);
    bitmap.drawGlyph(font, shape.glyph, pen.x, pen.y);
    return glyph;
}

const Ink = struct { left: f32, rise: f32, width: f32, height: f32, advance: f32 };

fn reserve(shelf: *Shelf, ink: Ink) Glyph {
    assert(ink.width > 0);
    assert(ink.height > 0);
    const width = @as(u32, @intFromFloat(ink.width)) + 2 * PADDING;
    const height = @as(u32, @intFromFloat(ink.height)) + 2 * PADDING;
    const at = shelf.place(width, height);
    return .{
        .x = @intCast(at.x),
        .y = @intCast(at.y),
        .width = @intCast(width),
        .height = @intCast(height),
        .left = ink.left - PADDING,
        .rise = ink.rise + PADDING,
        .advance = ink.advance,
    };
}

/// Where the pen goes in the bitmap, whose y counts from the bottom.
fn penOf(glyph: *const Glyph) struct { x: f32, y: f32 } {
    assert(glyph.width > 0);
    const from_top = @as(f32, @floatFromInt(glyph.y)) + glyph.rise;
    assert(from_top <= ATLAS_HEIGHT);
    return .{ .x = @as(f32, @floatFromInt(glyph.x)) - glyph.left, .y = ATLAS_HEIGHT - from_top };
}

/// A symbol a little taller than a capital and centred on it. Those of the feed
/// are built from boxes and circles on a grid that is 1 wide and 1 high.
fn bakeIcon(bitmap: coretext.Bitmap, shelf: *Shelf, icon: u8, cap: f32) Glyph {
    assert(cap >= 4);
    const size = @round(cap * 1.25);
    const drop = @round((size - cap) * 0.5);
    const glyph = reserve(shelf, .{ .left = 0, .rise = size - drop, .width = size, .height = size, .advance = size });
    const pen = penOf(&glyph);
    const pencil: Pencil = .{ .bitmap = bitmap, .x = pen.x, .y = pen.y - drop, .size = size };
    switch (icon) {
        HEADSHOT => {
            pencil.circle(0.5, 0.5, 0.36);
            bitmap.setInk(false);
            pencil.circle(0.5, 0.5, 0.25);
            bitmap.setInk(true);
            pencil.circle(0.5, 0.5, 0.1);
            for ([_]f32{ 0, 0.76 }) |end| {
                pencil.box(end, 0.445, 0.24, 0.11);
                pencil.box(0.445, end, 0.11, 0.24);
            }
        },
        FIST => {
            // Four knuckles, and a thumb across them.
            for (0..4) |finger| {
                const x = 0.03 + 0.24 * @as(f32, @floatFromInt(finger));
                pencil.circle(x + 0.105, 0.79, 0.105);
                pencil.box(x, 0.46, 0.21, 0.33);
            }
            pencil.box(0.03, 0.24, 0.72, 0.17);
            pencil.circle(0.75, 0.325, 0.085);
            pencil.box(0.12, 0.05, 0.63, 0.14);
        },
        GRENADE => {
            pencil.circle(0.46, 0.36, 0.36);
            pencil.box(0.34, 0.68, 0.24, 0.14);
            pencil.box(0.34, 0.86, 0.46, 0.11);
            pencil.box(0.74, 0.58, 0.1, 0.39);
        },
        GEAR => pencil.gear(),
        INFO => {
            pencil.wheel(10);
            pencil.line(.{ 12, 16 }, .{ 12, 12 });
            // A dot is a line of almost no length.
            pencil.line(.{ 12, 8 }, .{ 12.01, 8 });
        },
        CROSS => {
            pencil.line(.{ 18, 6 }, .{ 6, 18 });
            pencil.line(.{ 6, 6 }, .{ 18, 18 });
        },
        else => unreachable,
    }
    return glyph;
}

const ICON_GRID: f32 = 24;
const ICON_PEN: f32 = 2.0 / ICON_GRID;
const GEAR_RADIUS: f32 = 2.34;
/// Lines in each arc of the gear. Its longest is half a circle, and even on the
/// largest screen they stray from it by a tenth of a pixel.
const ARC_LINES = 12;

const Pencil = struct {
    bitmap: coretext.Bitmap,
    x: f32,
    y: f32,
    size: f32,

    fn box(self: *const Pencil, x: f32, y: f32, width: f32, height: f32) void {
        assert(x + width <= 1.001);
        assert(y + height <= 1.001);
        self.bitmap.fillRect(self.scaled(x, y, width, height));
    }

    fn circle(self: *const Pencil, x: f32, y: f32, radius: f32) void {
        assert(x - radius >= -0.001);
        assert(y - radius >= -0.001);
        self.bitmap.fillEllipse(self.scaled(x - radius, y - radius, radius * 2, radius * 2));
    }

    /// The rim of Lucide's gear: twelve arcs of one radius, which bulge
    /// outwards and inwards in turns.
    fn gear(self: *const Pencil) void {
        const steps = [_][2]f32{
            .{ 4.659, 0 },      .{ 3.319, 1.915 },  .{ 2.33, 4.033 },   .{ 0, 3.831 },
            .{ -2.33, 4.033 },  .{ -3.319, 1.915 }, .{ -4.659, 0 },     .{ -3.32, -1.915 },
            .{ -2.33, -4.033 }, .{ 0, -3.831 },     .{ 2.329, -4.033 }, .{ 3.319, -1.915 },
        };
        var rim: [steps.len * ARC_LINES]coretext.Point = undefined;
        var at: [2]f32 = .{ 9.671, 4.136 };
        for (steps, 0..) |step, index| {
            const next: [2]f32 = .{ at[0] + step[0], at[1] + step[1] };
            self.arc(rim[index * ARC_LINES ..][0..ARC_LINES], at, next, index % 2 == 0);
            at = next;
        }
        assert(std.math.hypot(at[0] - 9.671, at[1] - 4.136) < 0.01);
        self.bitmap.stroke(&rim, self.size * ICON_PEN, true);
        self.wheel(3);
    }

    /// Points on the short arc between two others, without the last. `clockwise`
    /// is as seen on the screen.
    fn arc(self: *const Pencil, points: *[ARC_LINES]coretext.Point, from: [2]f32, to: [2]f32, clockwise: bool) void {
        const half: [2]f32 = .{ (to[0] - from[0]) * 0.5, (to[1] - from[1]) * 0.5 };
        const reach = std.math.hypot(half[0], half[1]);
        assert(reach > 0);
        assert(reach <= GEAR_RADIUS);
        const side: f32 = if (clockwise) 1 else -1;
        const away = side * @sqrt(GEAR_RADIUS * GEAR_RADIUS - reach * reach) / reach;
        const middle: [2]f32 = .{ from[0] + half[0] - half[1] * away, from[1] + half[1] + half[0] * away };
        const start = std.math.atan2(from[1] - middle[1], from[0] - middle[0]);
        const turn = side * 2 * std.math.asin(reach / GEAR_RADIUS);
        for (points, 0..) |*point, index| {
            const angle = start + turn * @as(f32, @floatFromInt(index)) / ARC_LINES;
            point.* = self.spot(.{ middle[0] + GEAR_RADIUS * @cos(angle), middle[1] + GEAR_RADIUS * @sin(angle) });
        }
    }

    /// A circle around the middle.
    fn wheel(self: *const Pencil, radius: f32) void {
        assert(radius > 0);
        assert(radius + 1 <= ICON_GRID * 0.5);
        var rim: [64]coretext.Point = undefined;
        for (&rim, 0..) |*point, index| {
            const angle = 2.0 * std.math.pi * @as(f32, @floatFromInt(index)) / rim.len;
            point.* = self.spot(.{ 12 + radius * @cos(angle), 12 + radius * @sin(angle) });
        }
        self.bitmap.stroke(&rim, self.size * ICON_PEN, true);
    }

    fn line(self: *const Pencil, from: [2]f32, to: [2]f32) void {
        assert(from[0] != to[0] or from[1] != to[1]);
        assert(self.size > 0);
        self.bitmap.stroke(&.{ self.spot(from), self.spot(to) }, self.size * ICON_PEN, false);
    }

    /// Lucide draws on a square of 24, from the top left.
    fn spot(self: *const Pencil, at: [2]f32) coretext.Point {
        assert(at[0] >= 0 and at[0] <= ICON_GRID);
        assert(at[1] >= 0 and at[1] <= ICON_GRID);
        return .{ .x = self.x + at[0] / ICON_GRID * self.size, .y = self.y + (1 - at[1] / ICON_GRID) * self.size };
    }

    fn scaled(self: *const Pencil, x: f32, y: f32, width: f32, height: f32) coretext.Rect {
        assert(self.size > 0);
        assert(width > 0);
        return .{
            .origin = .{ .x = self.x + x * self.size, .y = self.y + y * self.size },
            .size = .{ .width = width * self.size, .height = height * self.size },
        };
    }
};

/// The letters and the texture that shows them.
pub const Atlas = struct {
    letters: Letters,
    buffer: objc.Id,
    texture: objc.Id,

    pub noinline fn initInPlace(self: *Atlas, device: objc.Id, height_px: f32) error{FontFailed}!void {
        assert(device != null);
        self.buffer = objc.msg(objc.Id, device, objc.sel("newBufferWithLength:options:"), .{
            @as(c_ulong, ATLAS_BYTES), @as(c_ulong, @backingInt(metal_api.MTLResourceOptions.storage_mode_shared)),
        }) orelse return error.FontFailed;
        errdefer objc.msg0(void, self.buffer, objc.sel("release"));

        try self.letters.bake(self.memory(), height_px);
        self.texture = try makeTexture(self.buffer);
        assert(self.texture != null);
    }

    fn memory(self: *const Atlas) []u8 {
        assert(self.buffer != null);
        const contents = objc.msg0(?[*]u8, self.buffer, objc.sel("contents"));
        return contents.?[0..ATLAS_BYTES];
    }

    /// Follow the window to a new height. No GPU work may be in flight.
    pub fn resize(self: *Atlas, height_px: f32) void {
        assert(height_px >= 1);
        self.letters.bake(self.memory(), height_px) catch {
            // The old letters stay, at the wrong size but readable.
            std.debug.print("[gfx] could not draw the letters for {d:.0} px\n", .{height_px});
        };
        assert(self.letters.stretch > 0);
    }
};

fn makeTexture(buffer: objc.Id) error{FontFailed}!objc.Id {
    assert(buffer != null);
    const desc = objc.msg(objc.Id, objc.cls("MTLTextureDescriptor"), objc.sel("texture2DDescriptorWithPixelFormat:width:height:mipmapped:"), .{
        @as(c_ulong, @backingInt(metal_api.MTLPixelFormat.r8unorm)), @as(c_ulong, ATLAS_WIDTH), @as(c_ulong, ATLAS_HEIGHT), @as(bool, false),
    });
    assert(desc != null);
    objc.msg(void, desc, objc.sel("setUsage:"), .{@as(c_ulong, @backingInt(metal_api.MTLTextureUsage.shader_read))});
    objc.msg(void, desc, objc.sel("setStorageMode:"), .{@as(c_ulong, @backingInt(metal_api.MTLStorageMode.shared))});
    return objc.msg(objc.Id, buffer, objc.sel("newTextureWithDescriptor:offset:bytesPerRow:"), .{
        desc, @as(c_ulong, 0), @as(c_ulong, ATLAS_WIDTH),
    }) orelse error.FontFailed;
}

const testing = std.testing;

fn inkIn(pixels: []const u8, glyph: *const Glyph, margin: u32) u64 {
    var sum: u64 = 0;
    for (glyph.y + margin..glyph.y + glyph.height - margin) |y| {
        for (glyph.x + margin..glyph.x + glyph.width - margin) |x| sum += pixels[y * ATLAS_WIDTH + x];
    }
    return sum;
}

test "letters: every one is drawn inside its own box, from the smallest window to past the largest" {
    const pixels = try testing.allocator.alloc(u8, ATLAS_BYTES);
    defer testing.allocator.free(pixels);
    const letters = try testing.allocator.create(Letters);
    defer testing.allocator.destroy(letters);
    for ([_]f32{ 240, 1080, 1440, 2880, 4320 }) |height_px| {
        try letters.bake(pixels, height_px);
        var boxes: u64 = 0;
        for (&letters.table) |*row| for (row) |*glyph| {
            if (glyph.width == 0) continue;
            const inside = inkIn(pixels, glyph, PADDING);
            try testing.expect(inside > 0);
            // Nothing in the padding: a neighbour, or ink past the box.
            try testing.expectEqual(inside, inkIn(pixels, glyph, 0));
            boxes += inside;
        };
        // And none outside every box. Overlapping boxes would count twice.
        var total: u64 = 0;
        for (pixels) |value| total += value;
        try testing.expectEqual(total, boxes);
    }
}

test "letters: capitals stand on the baseline, and descenders hang below it" {
    const pixels = try testing.allocator.alloc(u8, ATLAS_BYTES);
    defer testing.allocator.free(pixels);
    const letters = try testing.allocator.create(Letters);
    defer testing.allocator.destroy(letters);
    try letters.bake(pixels, 2160);
    try testing.expectEqual(56, letters.capHeight(.heading));
    const capital = letters.glyph(.heading, 'H');
    // The first and last rows of ink, counted from the pen's row.
    const top = capital.rise - PADDING;
    const bottom = capital.rise - @as(f32, @floatFromInt(capital.height - PADDING));
    try testing.expectApproxEqAbs(56, top, 1);
    try testing.expectApproxEqAbs(0, bottom, 1);
    const tail = letters.glyph(.heading, 'g');
    try testing.expect(tail.rise - @as(f32, @floatFromInt(tail.height - PADDING)) < -5);
    // Letters have their own widths, and a screen twice as tall doubles them.
    try testing.expect(letters.widthOf(.heading, "WWW") > 2 * letters.widthOf(.heading, "III"));
    const wide = letters.widthOf(.heading, "Killed by Ember");
    try letters.bake(pixels, 4320);
    try testing.expectApproxEqRel(2 * wide, letters.widthOf(.heading, "Killed by Ember"), 0.02);
}
