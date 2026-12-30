//! The parts of CoreText and CoreGraphics that draw letters into memory.
//!
//! The approach comes from Gooey's `text/backends/coretext`: ask the font
//! for a glyph's bounds, then let `CTFontDrawGlyphs` draw it into a gray
//! bitmap. Gooey shapes arbitrary text and caches what it meets. The game
//! writes its own messages, so its whole alphabet is drawn up front
//! (`gfx/glyphs.zig`), and none of this runs during a normal frame.

const std = @import("std");
const assert = std.debug.assert;

const Ref = *anyopaque;

/// `kCGLineCapRound` and `kCGLineJoinRound`.
const ROUND: i32 = 1;

pub const Point = extern struct { x: f64, y: f64 };
const Size = extern struct { width: f64, height: f64 };
/// The origin is the bottom left corner: CoreGraphics' y grows upwards.
pub const Rect = extern struct { origin: Point, size: Size };

const Transform = extern struct { a: f64, b: f64, c: f64, d: f64, tx: f64, ty: f64 };
const identity: Transform = .{ .a = 1, .b = 0, .c = 0, .d = 1, .tx = 0, .ty = 0 };

/// `kCTFontUIFontEmphasizedSystem`: the bold system font. Asking for it by
/// role always works; asking by name can quietly return Helvetica.
const UI_FONT_EMPHASIZED_SYSTEM: u32 = 3;
const ORIENTATION_HORIZONTAL: u32 = 1;
/// `kCGImageAlphaNone`: one gray byte per pixel.
const BITMAP_GRAY: u32 = 0;

extern "c" fn CFRelease(object: Ref) void;
extern "c" fn CTFontCreateUIFontForLanguage(role: u32, size: f64, language: ?Ref) ?Ref;
extern "c" fn CTFontGetCapHeight(font: Ref) f64;
extern "c" fn CTFontGetGlyphsForCharacters(font: Ref, characters: [*]const u16, glyphs: [*]u16, count: isize) bool;
extern "c" fn CTFontGetAdvancesForGlyphs(font: Ref, orientation: u32, glyphs: [*]const u16, advances: ?[*]Size, count: isize) f64;
extern "c" fn CTFontGetBoundingRectsForGlyphs(font: Ref, orientation: u32, glyphs: [*]const u16, bounds: ?[*]Rect, count: isize) Rect;
extern "c" fn CTFontDrawGlyphs(font: Ref, glyphs: [*]const u16, positions: [*]const Point, count: usize, context: Ref) void;
extern "c" fn CGColorSpaceCreateDeviceGray() ?Ref;
extern "c" fn CGColorSpaceRelease(space: Ref) void;
extern "c" fn CGBitmapContextCreate(data: ?*anyopaque, width: usize, height: usize, bits_per_component: usize, bytes_per_row: usize, space: Ref, info: u32) ?Ref;
extern "c" fn CGContextRelease(context: Ref) void;
extern "c" fn CGContextSetGrayFillColor(context: Ref, gray: f64, alpha: f64) void;
extern "c" fn CGContextSetTextMatrix(context: Ref, matrix: Transform) void;
extern "c" fn CGContextSetShouldSmoothFonts(context: Ref, smooth: bool) void;
extern "c" fn CGContextSetGrayStrokeColor(context: Ref, gray: f64, alpha: f64) void;
extern "c" fn CGContextSetLineWidth(context: Ref, width: f64) void;
extern "c" fn CGContextSetLineCap(context: Ref, cap: i32) void;
extern "c" fn CGContextSetLineJoin(context: Ref, join: i32) void;
extern "c" fn CGContextBeginPath(context: Ref) void;
extern "c" fn CGContextAddLines(context: Ref, points: [*]const Point, count: usize) void;
extern "c" fn CGContextClosePath(context: Ref) void;
extern "c" fn CGContextStrokePath(context: Ref) void;
extern "c" fn CGContextFillRect(context: Ref, rect: Rect) void;
extern "c" fn CGContextFillEllipseInRect(context: Ref, rect: Rect) void;

pub const Shape = struct {
    glyph: u16,
    /// From this letter's pen position to the next letter's.
    advance: f32,
    /// Ink, relative to the pen on the baseline.
    bounds: Rect,
};

pub const Font = struct {
    ref: Ref,

    /// The bold system font whose capital letters are `cap_height_px` tall.
    pub fn open(cap_height_px: f32) error{FontFailed}!Font {
        assert(cap_height_px >= 1);
        const probe_size = 100;
        const probe = CTFontCreateUIFontForLanguage(UI_FONT_EMPHASIZED_SYSTEM, probe_size, null) orelse return error.FontFailed;
        defer CFRelease(probe);

        const cap_share = CTFontGetCapHeight(probe) / probe_size;
        assert(cap_share > 0.3);
        assert(cap_share < 1);
        const ref = CTFontCreateUIFontForLanguage(UI_FONT_EMPHASIZED_SYSTEM, cap_height_px / cap_share, null) orelse return error.FontFailed;
        return .{ .ref = ref };
    }

    pub fn close(self: Font) void {
        CFRelease(self.ref);
    }

    pub fn shapeOf(self: Font, character: u8) Shape {
        assert(character >= ' ');
        assert(character <= '~');
        const characters = [1]u16{character};
        var glyph: [1]u16 = undefined;
        // Every system font has the whole of ASCII.
        const found = CTFontGetGlyphsForCharacters(self.ref, &characters, &glyph, 1);
        assert(found);
        var bounds: [1]Rect = undefined;
        _ = CTFontGetBoundingRectsForGlyphs(self.ref, ORIENTATION_HORIZONTAL, &glyph, &bounds, 1);
        const advance = CTFontGetAdvancesForGlyphs(self.ref, ORIENTATION_HORIZONTAL, &glyph, null, 1);
        assert(advance > 0);
        return .{ .glyph = glyph[0], .advance = @floatCast(advance), .bounds = bounds[0] };
    }
};

/// Draws into gray bytes, row 0 at the top. Positions count from the bottom.
pub const Bitmap = struct {
    context: Ref,

    pub fn open(pixels: []u8, width: u32, height: u32) error{FontFailed}!Bitmap {
        assert(width > 0);
        assert(pixels.len == @as(usize, width) * height);
        const gray = CGColorSpaceCreateDeviceGray() orelse return error.FontFailed;
        defer CGColorSpaceRelease(gray);

        const context = CGBitmapContextCreate(pixels.ptr, width, height, 8, width, gray, BITMAP_GRAY) orelse return error.FontFailed;
        CGContextSetTextMatrix(context, identity);
        // Smoothing thickens letters to suit gamma-space blending. The HUD
        // blends in linear light, where they would come out too heavy.
        CGContextSetShouldSmoothFonts(context, false);
        const bitmap: Bitmap = .{ .context = context };
        bitmap.setInk(true);
        return bitmap;
    }

    pub fn close(self: Bitmap) void {
        CGContextRelease(self.context);
    }

    /// Ink adds to the shape, and no ink cuts out of it.
    pub fn setInk(self: Bitmap, ink: bool) void {
        CGContextSetGrayFillColor(self.context, if (ink) 1 else 0, 1);
    }

    pub fn drawGlyph(self: Bitmap, font: Font, glyph: u16, x: f32, y: f32) void {
        // The pen itself may be outside: the ink of some letters starts well
        // to the right of it.
        assert(std.math.isFinite(x));
        assert(std.math.isFinite(y));
        const glyphs = [1]u16{glyph};
        const positions = [1]Point{.{ .x = x, .y = y }};
        CTFontDrawGlyphs(font.ref, &glyphs, &positions, 1, self.context);
    }

    /// Draw along `points` with a round pen, and back to the first if `closed`.
    pub fn stroke(self: Bitmap, points: []const Point, width: f32, closed: bool) void {
        assert(points.len >= 2);
        assert(width > 0);
        CGContextSetGrayStrokeColor(self.context, 1, 1);
        CGContextSetLineWidth(self.context, width);
        CGContextSetLineCap(self.context, ROUND);
        CGContextSetLineJoin(self.context, ROUND);
        CGContextBeginPath(self.context);
        CGContextAddLines(self.context, points.ptr, points.len);
        if (closed) CGContextClosePath(self.context);
        CGContextStrokePath(self.context);
    }

    pub fn fillRect(self: Bitmap, rect: Rect) void {
        assert(rect.size.width > 0);
        assert(rect.size.height > 0);
        CGContextFillRect(self.context, rect);
    }

    pub fn fillEllipse(self: Bitmap, rect: Rect) void {
        assert(rect.size.width > 0);
        assert(rect.size.height > 0);
        CGContextFillEllipseInRect(self.context, rect);
    }
};
