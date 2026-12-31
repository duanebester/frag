//! The settings panel: where everything on it is, and what a click or a finger
//! there changes. `gfx/panel_hud.zig` draws it.
//!
//! Only a game with a settings button on the phone has a panel (`touch.Kit`). A
//! Mac shows no button for it and opens it with the comma key. While it is open
//! it keeps every event to itself, so nothing behind it moves or fires. What it
//! changes is in `InputState.settings`, and the engine writes that down once it
//! closes.

const std = @import("std");
const assert = std.debug.assert;

const input = @import("../platform/input.zig");
const keys = @import("input_state.zig");
const limits = @import("../limits.zig");
const settings = @import("settings.zig");
const snapshot = @import("../core/snapshot.zig");
const touch = @import("touch.zig");

pub const Box = struct {
    x: f32,
    y: f32,
    width: f32,
    height: f32,

    fn holds(self: *const Box, at: touch.Point) bool {
        assert(self.width > 0);
        assert(self.height > 0);
        return at.x >= self.x and at.x < self.x + self.width and at.y >= self.y and at.y < self.y + self.height;
    }
};

pub const Row = enum { level, sensitivity, tilt, first_gun, second_gun, suppressor, flashlight };
const ROWS = @typeInfo(Row).@"enum".field_names.len;
/// Next to one another in a row. One for every gun.
pub const CELLS: u32 = 3;
pub const Cell = struct { row: Row, place: u32 };

/// In the HUD's unit, so that the letters fit at any size of screen.
const WIDTH: f32 = 900;
pub const PADDING: f32 = 28;
const HEAD: f32 = 92;
const ROW: f32 = 84;
const FOOT: f32 = 20;
pub const LABELS: f32 = 250;
const CELL_GAP: f32 = 10;
const CELL_HEIGHT: f32 = 60;
const CELL_WIDTH: f32 = (WIDTH - 2 * PADDING - LABELS - (CELLS - 1) * CELL_GAP) / CELLS;

comptime {
    assert(snapshot.WEAPON_KINDS <= CELLS);
    assert(CELL_WIDTH > 0);
    // The phone's HUD is the larger one, and its screen is 720 units high.
    assert(HEAD + ROWS * ROW + FOOT < 1080.0 / 1.5);
}

/// What there is to set in this game on this device.
pub const Offer = struct {
    /// Whether the game has the panel at all.
    has_settings: bool,
    /// Whether turning the device can aim.
    tilts: bool,
    /// What each gun is called, or null for one that nobody can choose.
    titles: [snapshot.WEAPON_KINDS]?[]const u8,
    suppressor: bool,
    flashlight: bool,
    /// How many levels there are to choose from, or 0.
    levels: u32,
};

pub const Panel = struct {
    offer: Offer,
    open: bool,
    /// The level chosen since the panel opened. It counts once the panel
    /// closes, or every tap on the way to it would start another level.
    level: ?u32,

    pub fn initInPlace(self: *Panel, offer: Offer) void {
        self.offer = offer;
        self.open = false;
        self.level = null;
        assert(self.offers(.sensitivity));
    }

    /// Whether the panel kept `event`. Otherwise it is the game's.
    pub fn take(self: *Panel, state: *keys.InputState, area: *const touch.Area, event: *const input.Event) bool {
        if (!self.offer.has_settings) {
            assert(!self.open);
            return false;
        }
        switch (event.tag) {
            // What was held when the panel opened may be let go later.
            .key_up, .mouse_button_up => return false,
            .key_down => {
                const key = &event.data.key;
                const turns = key.key_code == keys.KEY_COMMA or (self.open and key.key_code == keys.KEY_ESC);
                if (turns and !key.is_repeat) self.turn(state);
                return turns or self.open;
            },
            .mouse_button_down => {
                if (!self.open) return false;
                const button = &event.data.mouse_button;
                if (button.button == .left) self.press(state, area, .{ .x = @floatCast(button.x), .y = @floatCast(button.y) });
                return true;
            },
            .mouse_move, .scroll, .stick => return self.open,
        }
    }

    /// Open it or close it.
    fn turn(self: *Panel, state: *keys.InputState) void {
        if (self.level) |chosen| {
            assert(self.open);
            if (chosen != state.level) state.level_wish = chosen;
        }
        self.level = null;
        self.open = !self.open;
        keys.letGo(state);
        // A Mac's cursor is free while the panel is open, to click on it.
        state.look_captured = !self.open;
    }

    fn press(self: *Panel, state: *keys.InputState, area: *const touch.Area, at: touch.Point) void {
        assert(self.open);
        // Beside the panel is as good as its cross.
        if (!self.box(area).holds(at) or self.cross(area).holds(at)) return self.turn(state);
        for (std.enums.values(Row)) |row| {
            for (0..CELLS) |place| {
                const cell: Cell = .{ .row = row, .place = @intCast(place) };
                if (!self.shows(cell)) continue;
                var target = self.boxOf(area, row, cell.place);
                // A thumb may miss it upwards or downwards.
                const slack = (ROW - CELL_HEIGHT) * 0.5 * unitOf(area);
                target.y -= slack;
                target.height += 2 * slack;
                if (target.holds(at)) return if (row == .level) self.turnLevel(state, cell.place) else choose(state, cell);
            }
        }
    }

    /// The middle cell only shows the number. After the last comes the first.
    fn turnLevel(self: *Panel, state: *const keys.InputState, place: u32) void {
        assert(self.offer.levels > 0);
        if (place == 1) return;
        const shown = self.levelShown(state);
        const step = if (place == 0) self.offer.levels - 1 else 1;
        self.level = (@max(shown, 1) - 1 + step) % self.offer.levels + 1;
    }

    pub fn levelShown(self: *const Panel, state: *const keys.InputState) u32 {
        const shown = self.level orelse state.level;
        assert(self.offer.levels == 0 or shown <= self.offer.levels);
        return shown;
    }

    pub fn offers(self: *const Panel, row: Row) bool {
        return switch (row) {
            .level => self.offer.levels > 0,
            .sensitivity => true,
            .tilt => self.offer.tilts,
            .first_gun, .second_gun => titles: {
                var count: u32 = 0;
                for (self.offer.titles) |title| count += @intFromBool(title != null);
                break :titles count > 1;
            },
            .suppressor => self.offer.suppressor,
            .flashlight => self.offer.flashlight,
        };
    }

    pub fn shows(self: *const Panel, cell: Cell) bool {
        assert(cell.place < CELLS);
        if (!self.offers(cell.row)) return false;
        return switch (cell.row) {
            .level, .sensitivity => true,
            .tilt, .suppressor, .flashlight => cell.place < 2,
            .first_gun, .second_gun => cell.place < snapshot.WEAPON_KINDS and self.offer.titles[cell.place] != null,
        };
    }

    /// In the middle of the screen, in points like `area`.
    pub fn box(self: *const Panel, area: *const touch.Area) Box {
        var rows: f32 = 0;
        for (std.enums.values(Row)) |row| rows += @floatFromInt(@intFromBool(self.offers(row)));
        assert(rows >= 1);
        const unit = unitOf(area);
        const width = WIDTH * unit;
        const height = (HEAD + rows * ROW + FOOT) * unit;
        assert(height < area.height);
        return .{ .x = (area.width - width) * 0.5, .y = (area.height - height) * 0.5, .width = width, .height = height };
    }

    /// The button that closes it.
    pub fn cross(self: *const Panel, area: *const touch.Area) Box {
        const whole = self.box(area);
        const size = HEAD * unitOf(area);
        assert(size < whole.width);
        return .{ .x = whole.x + whole.width - size, .y = whole.y, .width = size, .height = size };
    }

    pub fn boxOf(self: *const Panel, area: *const touch.Area, row: Row, place: u32) Box {
        assert(self.offers(row));
        assert(place < CELLS);
        const whole = self.box(area);
        const unit = unitOf(area);
        var above: f32 = 0;
        for (std.enums.values(Row)) |other| {
            if (@backingInt(other) < @backingInt(row) and self.offers(other)) above += 1;
        }
        const along: f32 = @floatFromInt(place);
        return .{
            .x = whole.x + (PADDING + LABELS + along * (CELL_WIDTH + CELL_GAP)) * unit,
            .y = whole.y + (HEAD + above * ROW + (ROW - CELL_HEIGHT) * 0.5) * unit,
            .width = CELL_WIDTH * unit,
            .height = CELL_HEIGHT * unit,
        };
    }
};

/// Points in one unit of the HUD.
pub fn unitOf(area: *const touch.Area) f32 {
    assert(area.height > 0);
    return area.height * limits.HUD_SCALE / 1080.0;
}

/// Whether a cell shows what is set now. The two rows with a number have no such
/// cell.
pub fn isChosen(chosen: *const settings.Settings, cell: Cell) bool {
    assert(cell.place < CELLS);
    return switch (cell.row) {
        .level, .sensitivity => false,
        .tilt => chosen.tilt_aims == (cell.place == 0),
        .suppressor => chosen.suppressor == (cell.place == 0),
        .flashlight => chosen.flashlight == (cell.place == 0),
        .first_gun => @backingInt(chosen.guns[0]) == cell.place,
        .second_gun => @backingInt(chosen.guns[1]) == cell.place,
    };
}

fn choose(state: *keys.InputState, cell: Cell) void {
    assert(cell.place < CELLS);
    const chosen = &state.settings;
    switch (cell.row) {
        // The panel keeps that one until it closes.
        .level => unreachable,
        // The middle one only shows the number. Two steps of the keys, or it
        // would take twenty taps to double it.
        .sensitivity => if (cell.place != 1) {
            for (0..2) |_| chosen.sensitivity = settings.nudged(chosen.sensitivity, if (cell.place == 0) .down else .up);
        },
        .tilt => chosen.tilt_aims = cell.place == 0,
        .suppressor => chosen.suppressor = cell.place == 0,
        .flashlight => chosen.flashlight = cell.place == 0,
        .first_gun, .second_gun => {
            const kind: snapshot.WeaponKind = @fromBackingInt(@intCast(cell.place));
            chosen.carry(if (cell.row == .first_gun) 0 else 1, kind);
            // In hand when the panel closes, to see what it is.
            state.weapon = kind;
            assert(chosen.guns[0] != chosen.guns[1]);
        },
    }
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

const Desk = struct {
    panel: Panel,
    area: touch.Area,
    state: keys.InputState,

    fn initInPlace(self: *Desk, area: touch.Area) void {
        self.panel.initInPlace(.{ .has_settings = true, .tilts = true, .titles = .{ "A", "B", "C" }, .suppressor = true, .flashlight = true, .levels = 12 });
        self.area = area;
        keys.initInPlace(&self.state);
        self.state.look_captured = true;
    }

    /// The way the engine handles an event.
    fn send(self: *Desk, event: input.Event) void {
        if (!self.panel.take(&self.state, &self.area, &event)) keys.applyEvent(&self.state, event);
    }

    fn key(self: *Desk, tag: input.EventTag, code: u16) void {
        self.send(.{ .tag = tag, .data = .{ .key = .{ .key_code = code, .is_repeat = false, .modifiers = 0 } } });
    }

    fn click(self: *Desk, at: touch.Point) void {
        for ([_]input.EventTag{ .mouse_button_down, .mouse_button_up }) |tag| self.send(.{ .tag = tag, .data = .{ .mouse_button = .{ .button = .left, .x = at.x, .y = at.y, .click_count = 1 } } });
    }

    fn choosing(self: *Desk, row: Row, place: u32) void {
        const target = self.panel.boxOf(&self.area, row, place);
        self.click(.{ .x = target.x + target.width * 0.5, .y = target.y + target.height * 0.5 });
    }
};

const PHONE: touch.Area = .{ .width = 667, .height = 375 };

test "panel: the comma key opens it, and it keeps everything until it closes" {
    var desk: Desk = undefined;
    desk.initInPlace(.{ .width = 1728, .height = 1080 });
    // Until then a click is a shot, wherever the cursor stands.
    desk.click(.{ .x = 44, .y = 40 });
    try testing.expect(!desk.panel.open);
    try testing.expectEqual(1, keys.takeFrame(&desk.state).fire);
    desk.key(.key_down, keys.KEY_SPACE);
    desk.key(.key_down, keys.KEY_COMMA);
    try testing.expect(desk.panel.open);
    try testing.expect(!desk.state.look_captured);
    // The key that was down when it opened is not still down afterwards.
    desk.key(.key_down, keys.KEY_G);
    desk.send(.{ .tag = .mouse_move, .data = .{ .mouse_move = .{ .x = 1, .y = 1, .delta_x = 30, .delta_y = 30 } } });
    desk.send(.{ .tag = .stick, .data = .{ .stick = .{ .right = 1, .forward = 0 } } });
    const command = keys.takeFrame(&desk.state);
    try testing.expectEqual(0, command.jump);
    try testing.expectEqual(0, command.grenade);
    try testing.expectEqual(0, command.move_right);
    try testing.expectEqual(0, command.mouse_delta_x);
    // Escape closes it, and does not quit.
    desk.key(.key_down, keys.KEY_ESC);
    try testing.expect(!desk.panel.open);
    try testing.expect(desk.state.look_captured);
    try testing.expect(!desk.state.quit_requested);
}

test "panel: every cell sets what it says" {
    var desk: Desk = undefined;
    desk.initInPlace(PHONE);
    desk.key(.key_down, keys.KEY_COMMA);
    desk.choosing(.sensitivity, 2);
    desk.choosing(.sensitivity, 2);
    desk.choosing(.sensitivity, 1);
    desk.choosing(.sensitivity, 0);
    try testing.expectApproxEqAbs(1.1, desk.state.settings.sensitivity, 1e-6);
    desk.choosing(.tilt, 1);
    desk.choosing(.flashlight, 1);
    try testing.expect(!desk.state.settings.tilt_aims);
    try testing.expect(!desk.state.settings.flashlight);
    desk.choosing(.tilt, 0);
    try testing.expect(desk.state.settings.tilt_aims);
    try testing.expect(!desk.state.settings.flashlight);
    try testing.expect(!keys.takeFrame(&desk.state).handling.suppressor);
    desk.choosing(.suppressor, 0);
    try testing.expect(keys.takeFrame(&desk.state).handling.suppressor);
    try testing.expect(!desk.state.settings.flashlight);
    // Pistol second, then first, where the rifle was: they trade places.
    desk.choosing(.second_gun, 2);
    try testing.expectEqual([2]snapshot.WeaponKind{ .rifle, .pistol }, desk.state.settings.guns);
    desk.choosing(.first_gun, 2);
    try testing.expectEqual([2]snapshot.WeaponKind{ .pistol, .rifle }, desk.state.settings.guns);
    try testing.expectEqual(.pistol, desk.state.weapon);
    try testing.expect(desk.panel.open);
    desk.click(.{ .x = 2, .y = 200 });
    try testing.expect(!desk.panel.open);
}

test "panel: a level counts once the panel closes, and only if it is another" {
    var desk: Desk = undefined;
    desk.initInPlace(PHONE);
    desk.state.level = 11;
    const Case = struct { taps: []const u32, wish: ?u32 };
    for ([_]Case{
        .{ .taps = &.{}, .wish = null },
        .{ .taps = &.{ 2, 0 }, .wish = null },
        .{ .taps = &.{ 0, 1, 0 }, .wish = 9 },
        // Past the last to the first, and back.
        .{ .taps = &.{ 2, 2 }, .wish = 1 },
        .{ .taps = &.{ 2, 2, 0 }, .wish = 12 },
    }) |case| {
        desk.key(.key_down, keys.KEY_COMMA);
        for (case.taps) |place| desk.choosing(.level, place);
        try testing.expectEqual(null, desk.state.level_wish);
        desk.key(.key_down, keys.KEY_COMMA);
        try testing.expectEqual(case.wish, desk.state.level_wish);
        desk.state.level_wish = null;
    }
    // A guest plays the host's.
    desk.panel.offer.levels = 0;
    try testing.expect(!desk.panel.offers(.level));
}

test "panel: it fits the smallest phone, nothing on it overlaps, and a game without settings has none" {
    var desk: Desk = undefined;
    desk.initInPlace(PHONE);
    const whole = desk.panel.box(&PHONE);
    try testing.expect(whole.x > 0);
    try testing.expect(whole.y > 0);
    var below = whole.y + desk.panel.cross(&PHONE).height;
    for (std.enums.values(Row)) |row| {
        const first = desk.panel.boxOf(&PHONE, row, 0);
        const last = desk.panel.boxOf(&PHONE, row, CELLS - 1);
        try testing.expect(first.y >= below);
        try testing.expect(last.x + last.width <= whole.x + whole.width);
        below = first.y + first.height;
    }
    try testing.expect(below <= whole.y + whole.height);
    desk.panel.offer.has_settings = false;
    desk.key(.key_down, keys.KEY_COMMA);
    try testing.expect(!desk.panel.open);
}
