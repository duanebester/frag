//! What a player sets once and keeps: a small ZON file in their home folder.
//!
//!     .{
//!         .sensitivity = 1.25,
//!         .guns = .{ .pistol, .sniper },
//!     }
//!
//! Whatever is as usual is left out. It is read before the game starts, and
//! written when the settings panel closes or the game ends, and only if
//! something changed, so a file with a mistake in it is never overwritten by
//! just playing. A setting from a newer build is passed over.

const std = @import("std");
const assert = std.debug.assert;

const snapshot = @import("../core/snapshot.zig");

pub const Settings = struct {
    /// How far the mouse turns the view, as a multiple of the usual.
    sensitivity: f32 = 1,
    /// Whether turning an iPhone aims, in a game where it can. Otherwise only
    /// the thumb does.
    tilt_aims: bool = true,
    /// What the player carries in a game that gives them two guns: the one in
    /// hand at first, and the other. Never the same twice.
    guns: [2]snapshot.WeaponKind = .{ .rifle, .sniper },
    /// Whether their guns wear a suppressor, in a game that has them.
    suppressor: bool = false,
    /// Whether they carry a flashlight, in a game that has one.
    flashlight: bool = true,

    /// Carry `kind` as the first gun (0) or the second (1). If it was the
    /// other one, the two trade places.
    pub fn carry(self: *Settings, slot: u1, kind: snapshot.WeaponKind) void {
        const other = 1 - slot;
        if (self.guns[other] == kind) self.guns[other] = self.guns[slot];
        self.guns[slot] = kind;
        assert(self.guns[0] != self.guns[1]);
    }
};

/// Where they are kept. `home` has to outlive the game.
pub const Shelf = struct { io: std.Io, home: []const u8 };

pub const SENSITIVITY_MIN: f32 = 0.1;
pub const SENSITIVITY_MAX: f32 = 10;
/// Steps per unit, 0.05 each.
const SENSITIVITY_STEPS: f32 = 20;
const FILE_BYTES_MAX: u32 = 4096;
const FOLDER = "Library/Application Support/frag";

/// One step up or down, onto a whole step.
pub fn nudged(sensitivity: f32, way: enum { down, up }) f32 {
    assert(sensitivity >= SENSITIVITY_MIN);
    assert(sensitivity <= SENSITIVITY_MAX);
    const step: f32 = if (way == .up) 1 else -1;
    const next = @round(sensitivity * SENSITIVITY_STEPS + step) / SENSITIVITY_STEPS;
    return std.math.clamp(next, SENSITIVITY_MIN, SENSITIVITY_MAX);
}

/// The player's settings, or the usual ones if there is no file. A file with
/// a mistake is reported and left alone.
pub fn load(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, home: []const u8) !Settings {
    assert(home.len > 0);
    const path = try std.fmt.allocPrint(arena, "{s}/" ++ FOLDER ++ "/settings.zon", .{home});
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(FILE_BYTES_MAX)) catch |err| {
        if (err != error.FileNotFound) std.debug.print("warning: cannot read {s}: {s}\n", .{ path, @errorName(err) });
        return .{};
    };
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return parse(gpa, arena, try arena.dupeSentinel(u8, bytes, 0), &diagnostics) catch |err| {
        if (err == error.ParseZon) diagnostics.log(path);
        if (err == error.BadSensitivity) std.debug.print("warning: {s}: sensitivity goes from {d} to {d}\n", .{ path, SENSITIVITY_MIN, SENSITIVITY_MAX });
        if (err == error.SameGuns) std.debug.print("warning: {s}: the two guns are the same\n", .{path});
        return .{};
    };
}

fn parse(gpa: std.mem.Allocator, arena: std.mem.Allocator, source: [:0]const u8, diagnostics: *std.zon.parse.Diagnostics) !Settings {
    const settings = try std.zon.parse.fromSlice(Settings, .{ .gpa = gpa, .arena = arena, .source = source, .diagnostics = diagnostics, .ignore_unknown_fields = true });
    // Written this way round, it refuses a NaN as well.
    if (!(settings.sensitivity >= SENSITIVITY_MIN and settings.sensitivity <= SENSITIVITY_MAX)) return error.BadSensitivity;
    if (settings.guns[0] == settings.guns[1]) return error.SameGuns;
    assert(std.math.isFinite(settings.sensitivity));
    return settings;
}

pub fn save(io: std.Io, home: []const u8, settings: *const Settings) !void {
    assert(home.len > 0);
    assert(settings.sensitivity >= SENSITIVITY_MIN);
    const base = try std.Io.Dir.cwd().openDir(io, home, .{});
    defer base.close(io);

    var folder = try base.createDirPathOpen(io, FOLDER, .{});
    defer folder.close(io);

    var buffer: [FILE_BYTES_MAX]u8 = undefined;
    try folder.writeFile(io, .{ .sub_path = "settings.zon", .data = try write(&buffer, settings) });
}

fn write(buffer: []u8, settings: *const Settings) ![]const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    // Only what somebody changed, so that everybody else gets a new build's
    // usual settings, and a build that does not know a gun rarely meets it.
    try std.zon.stringify.serialize(settings.*, .{ .emit_default_optional_fields = false }, &writer);
    try writer.writeByte('\n');
    assert(writer.buffered().len > 1);
    return writer.buffered();
}

const testing = std.testing;

test "settings: a nudge lands on whole steps and stops at the ends" {
    try testing.expectApproxEqAbs(1.05, nudged(1, .up), 1e-6);
    try testing.expectApproxEqAbs(0.95, nudged(1, .down), 1e-6);
    // Someone wrote 1.33 into the file.
    try testing.expectApproxEqAbs(1.4, nudged(1.33, .up), 1e-6);
    try testing.expectEqual(SENSITIVITY_MIN, nudged(SENSITIVITY_MIN, .down));
    try testing.expectEqual(SENSITIVITY_MAX, nudged(SENSITIVITY_MAX, .up));
    // Up and back down is where it was, however often.
    var value: f32 = 1;
    for (0..40) |_| value = nudged(value, .up);
    for (0..40) |_| value = nudged(value, .down);
    try testing.expectEqual(1, value);
}

test "settings: what is written reads back, and nonsense is refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    var buffer: [256]u8 = undefined;
    const chosen: Settings = .{ .sensitivity = 2.35, .tilt_aims = false, .guns = .{ .pistol, .rifle }, .suppressor = true, .flashlight = false };
    const text = try write(&buffer, &chosen);
    const back = try parse(testing.allocator, arena.allocator(), try arena.allocator().dupeSentinel(u8, text, 0), &diagnostics);
    try testing.expectEqual(chosen, back);
    try testing.expectEqual(1, (try parse(testing.allocator, arena.allocator(), ".{}", &diagnostics)).sensitivity);
    for ([_][:0]const u8{ ".{ .sensitivity = 0 }", ".{ .sensitivity = 11 }", ".{ .sensitivity = -1 }", ".{ .sensitivity = nan }" }) |bad| {
        try testing.expectError(error.BadSensitivity, parse(testing.allocator, arena.allocator(), bad, &diagnostics));
    }
    try testing.expectError(error.SameGuns, parse(testing.allocator, arena.allocator(), ".{ .guns = .{ .sniper, .sniper } }", &diagnostics));
    // A newer build has a setting that this one does not.
    const newer = ".{ .sensitivity = 2, .rumble = .{ .strength = 0.5, .on = true } }";
    try testing.expectEqual(2, (try parse(testing.allocator, arena.allocator(), newer, &diagnostics)).sensitivity);
    // Someone who only changed the mouse has no guns in the file.
    const plain = try write(&buffer, &.{ .sensitivity = 1.25 });
    try testing.expect(std.mem.indexOf(u8, plain, "guns") == null);
}
