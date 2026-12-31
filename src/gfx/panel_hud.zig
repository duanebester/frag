//! Draws the settings panel. `game/panel.zig` decides where everything is and
//! what it does.

const std = @import("std");
const assert = std.debug.assert;

const glyphs = @import("glyphs.zig");
const hud = @import("hud.zig");
const math = @import("../core/math.zig");
const panels = @import("../game/panel.zig");
const settings = @import("../game/settings.zig");
const touch = @import("../game/touch.zig");

const PLATE = [3]f32{ 0.02, 0.03, 0.04 };
const WHITE = [3]f32{ 0.92, 0.95, 1.0 };

pub const View = struct {
    panel: *const panels.Panel,
    chosen: *const settings.Settings,
    level: u32,
    area: *const touch.Area,
    letters: *const glyphs.Letters,
    /// Pixels per point.
    scale: f32,
    /// Whether the game waits meanwhile.
    paused: bool,
};

pub fn append(frame: *hud.HudFrame, view: *const View) void {
    assert(view.panel.open);
    assert(view.scale >= 1);
    const before = frame.instance_count;
    // The game shows through, but nothing on it competes with the words.
    hud.appendRect(frame, pixels(view, .{ .x = 0, .y = 0, .width = view.area.width, .height = view.area.height }), paint(PLATE, 0.45));
    const whole = view.panel.box(view.area);
    hud.appendRect(frame, pixels(view, whole), paint(PLATE, 0.88));
    const cross = view.panel.cross(view.area);
    var title = cross;
    title.x = whole.x + panels.PADDING * panels.unitOf(view.area);
    title.width = whole.width;
    write(frame, view, .heading, "SETTINGS", title, .left, paint(WHITE, 1));
    write(frame, view, .heading, &.{glyphs.CROSS}, cross, .middle, paint(WHITE, 1));
    title.x = whole.x;
    title.width = whole.width;
    write(frame, view, .small, if (view.paused) "PAUSED" else "THE GAME GOES ON", title, .middle, paint(WHITE, 0.6));
    for (std.enums.values(panels.Row)) |row| {
        if (view.panel.offers(row)) appendRow(frame, view, row);
    }
    assert(frame.instance_count - before <= hud.HUD_PANEL_INSTANCES);
}

fn appendRow(frame: *hud.HudFrame, view: *const View, row: panels.Row) void {
    assert(view.panel.offers(row));
    var label = view.panel.boxOf(view.area, row, 0);
    label.x = view.panel.box(view.area).x + panels.PADDING * panels.unitOf(view.area);
    label.width = panels.LABELS * panels.unitOf(view.area);
    write(frame, view, .feed, switch (row) {
        .level => "LEVEL",
        .sensitivity => "SENSITIVITY",
        .tilt => "TILT TO AIM",
        .first_gun => "FIRST GUN",
        .second_gun => "SECOND GUN",
        .suppressor => "SUPPRESSOR",
        .flashlight => "FLASHLIGHT",
    }, label, .left, paint(WHITE, 1));
    for (0..panels.CELLS) |place| {
        const cell: panels.Cell = .{ .row = row, .place = @intCast(place) };
        if (view.panel.shows(cell)) appendCell(frame, view, cell);
    }
}

fn appendCell(frame: *hud.HudFrame, view: *const View, cell: panels.Cell) void {
    var number: [8]u8 = undefined;
    const words: []const u8 = switch (cell.row) {
        .level => switch (cell.place) {
            0 => "-",
            1 => std.fmt.bufPrint(&number, "{d}", .{view.level}) catch unreachable, // Two digits
            else => "+",
        },
        .sensitivity => switch (cell.place) {
            0 => "-",
            1 => std.fmt.bufPrint(&number, "{d:.2}", .{view.chosen.sensitivity}) catch unreachable, // At most 10.00
            else => "+",
        },
        .tilt, .suppressor, .flashlight => if (cell.place == 0) "ON" else "OFF",
        .first_gun, .second_gun => view.panel.offer.titles[cell.place].?,
    };
    assert(words.len > 0);
    const box = view.panel.boxOf(view.area, cell.row, cell.place);
    const chosen = panels.isChosen(view.chosen, cell);
    const has_number = cell.row == .sensitivity or cell.row == .level;
    const is_button = !has_number or cell.place != 1;
    if (is_button) hud.appendRect(frame, pixels(view, box), paint(WHITE, if (chosen) 0.95 else 0.12));
    const style: glyphs.Style = if (has_number) .body else .small;
    write(frame, view, style, words, box, .middle, paint(if (chosen) PLATE else WHITE, 1));
}

/// Words halfway down `box`, at its left edge or in its middle.
fn write(frame: *hud.HudFrame, view: *const View, style: glyphs.Style, words: []const u8, box: panels.Box, at: enum { left, middle }, color: math.Vec4) void {
    assert(words.len > 0);
    const target = pixels(view, box);
    // A player's own gun may have a wide name, which loses its end.
    var count = words.len;
    while (count > 1 and view.letters.widthOf(style, words[0..count]) > target.width) count -= 1;
    const shown = words[0..count];
    const width = view.letters.widthOf(style, shown);
    const x = if (at == .left) target.x else target.x + (target.width - width) * 0.5;
    hud.appendText(frame, view.letters, style, shown, x, target.y + (target.height - view.letters.capHeight(style)) * 0.5, color);
}

fn pixels(view: *const View, box: panels.Box) hud.Box {
    assert(box.width > 0);
    assert(box.height > 0);
    return .{ .x = box.x * view.scale, .y = box.y * view.scale, .width = box.width * view.scale, .height = box.height * view.scale };
}

/// Premultiplied, as the HUD blends.
fn paint(rgb: [3]f32, alpha: f32) math.Vec4 {
    assert(alpha >= 0);
    assert(alpha <= 1);
    return math.Vec4.init(rgb[0] * alpha, rgb[1] * alpha, rgb[2] * alpha, alpha);
}

test "panel: with every row and the longest gun names it stays within its share of the HUD" {
    const testing = std.testing;
    const pixel_bytes = try testing.allocator.alloc(u8, glyphs.ATLAS_BYTES);
    defer testing.allocator.free(pixel_bytes);
    const letters = try testing.allocator.create(glyphs.Letters);
    defer testing.allocator.destroy(letters);
    const frame = try testing.allocator.create(hud.HudFrame);
    defer testing.allocator.destroy(frame);
    var panel: panels.Panel = undefined;
    panel.initInPlace(.{ .has_settings = true, .tilts = true, .titles = @splat("WWWWWWWWWWWW"), .suppressor = true, .flashlight = true, .levels = 12 });
    panel.open = true;
    // A small window and a large screen. `append` asserts the rest.
    for ([_]f32{ 600, 2234 }) |height_px| {
        const area: touch.Area = .{ .width = height_px * 0.8, .height = height_px * 0.5 };
        try letters.bake(pixel_bytes, height_px * @import("../limits.zig").HUD_SCALE);
        hud.initInPlace(frame);
        append(frame, &.{ .panel = &panel, .chosen = &.{ .sensitivity = 10 }, .level = 12, .area = &area, .letters = letters, .scale = 2, .paused = false });
        try testing.expect(frame.instance_count > 100);
    }
}
