//! Shows where the thumbs go: the buttons, and the stick while it is held. On a
//! Mac only the two in the corners are left, for the mouse.
//! `game/touch.zig` decides where they are and what they do.

const std = @import("std");
const assert = std.debug.assert;

const glyphs = @import("glyphs.zig");
const hud = @import("hud.zig");
const math = @import("../core/math.zig");
const touch = @import("../game/touch.zig");

const PLATE = [3]f32{ 0.02, 0.03, 0.04 };
const WHITE = [3]f32{ 0.92, 0.95, 1.0 };
/// The same share of a button on a phone as on a Mac, whose HUD is smaller.
const ICONS: glyphs.Style = if (@import("builtin").target.os.tag == .ios) .heading else .body;
/// Faint enough to see an enemy through.
const PLATE_ALPHA: f32 = 0.30;
/// In the corners there is only sky, and a white icon has to show on a cloud.
const CORNER_ALPHA: f32 = 0.60;
const RING_POINTS: f32 = 1.5;

/// `scale` is pixels per point. The stats draw their graph where the settings
/// button is, so it steps aside while they show.
pub fn append(controls: *const touch.Controls, frame: *hud.HudFrame, letters: *const glyphs.Letters, scale: f32, stats: bool) void {
    assert(scale >= 1);
    const before = frame.instance_count;
    for (std.enums.values(touch.Button)) |button| {
        if (!controls.has(button)) continue;
        if (button == .settings and stats) continue;
        const in_corner = button == .stats or button == .settings;
        const disc = controls.place(button);
        const held = controls.isHeld(button);
        appendDisc(frame, disc, scale, if (held) paint(WHITE, 0.45) else paint(PLATE, if (in_corner) CORNER_ALPHA else PLATE_ALPHA));
        appendRing(frame, disc, scale, 0.6);
        const words = labelOf(button);
        const style = if (in_corner) ICONS else .small;
        const x = disc.center.x * scale - letters.widthOf(style, words) * 0.5;
        const y = disc.center.y * scale - letters.capHeight(style) * 0.5;
        hud.appendText(frame, letters, style, words, x, y, paint(WHITE, 0.9));
    }
    if (controls.stickThumb() != null) {
        const origin = controls.stick_origin;
        const way = controls.walk();
        const knob: touch.Point = .{ .x = origin.x + way.x * touch.STICK_RADIUS, .y = origin.y - way.y * touch.STICK_RADIUS };
        appendRing(frame, .{ .center = origin, .radius = touch.STICK_RADIUS }, scale, 0.45);
        appendDisc(frame, .{ .center = knob, .radius = touch.STICK_RADIUS * 0.45 }, scale, paint(WHITE, 0.45));
    }
    assert(frame.instance_count - before <= hud.HUD_TOUCH_INSTANCES);
}

fn labelOf(button: touch.Button) []const u8 {
    return switch (button) {
        .fire => "FIRE",
        .zoom => "ZOOM",
        .jump => "JUMP",
        .reload => "LOAD",
        .grenade => "NADE",
        .melee => "HIT",
        .stats => &.{glyphs.INFO},
        .settings => &.{glyphs.GEAR},
    };
}

fn appendDisc(frame: *hud.HudFrame, disc: touch.Disc, scale: f32, color: math.Vec4) void {
    hud.appendShape(frame, boxOf(disc, scale), color, .{ .kind = .disc });
}

fn appendRing(frame: *hud.HudFrame, disc: touch.Disc, scale: f32, alpha: f32) void {
    hud.appendShape(frame, boxOf(disc, scale), paint(WHITE, alpha), .{ .kind = .ring, .angle = RING_POINTS / disc.radius });
}

fn boxOf(disc: touch.Disc, scale: f32) hud.Box {
    assert(disc.radius > 0);
    const size = disc.radius * 2 * scale;
    return .{ .x = (disc.center.x - disc.radius) * scale, .y = (disc.center.y - disc.radius) * scale, .width = size, .height = size };
}

/// Premultiplied, as the HUD blends.
fn paint(rgb: [3]f32, alpha: f32) math.Vec4 {
    assert(alpha >= 0);
    assert(alpha <= 1);
    return math.Vec4.init(rgb[0] * alpha, rgb[1] * alpha, rgb[2] * alpha, alpha);
}
