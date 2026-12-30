//! Guns written as ZON text, so a player can design their own without
//! rebuilding the game.
//!
//! A gun file says how the gun in your own hands looks, and which of the
//! game's weapons it shoots like. Shots leave the eye and the server decides
//! what they do, so nobody else has to know the file, and it cannot invent a
//! stronger weapon. Everyone else sees the usual rifle.
//!
//! A file looks like this. `battle_rifle.zon` is a complete one to copy:
//!
//!     .{
//!         .title = "MY RIFLE",           // optional: what the settings panel calls it
//!         .muzzle = .{ 0.58, 0, 0 },     // where the flash and tracers start
//!         .scope = .{ 0.062, 0, 0.1 },   // zooming brings this to the eye
//!         .zoom = 2,                     // optional: how much it magnifies, 1 to 12
//!         .sight = .scope,               // optional: .scope, or .holo for a window with a red ring
//!         .shoots = .rifle,              // optional: .rifle, .sniper or .pistol
//!         .display = .{ .at = .{ 0.0635, 0, 0.06 }, .half_height = 0.0155 }, // rounds left
//!         .front_hand = .{ 0.27, 0, -0.058 },  // optional: the front palm
//!         .colors = .{ .accent = 0xFF7A1A },   // optional: metal, shell, accent, steel, glass
//!         .parts = .{
//!             .{ .box = .{ .from = .{ -0.2, 0, 0 }, .to = .{ 0.2, 0, 0 }, .from_half = .{ 0.03, 0.02 }, .to_half = .{ 0.03, 0.02 } } },
//!             .{ .rod = .{ .from = .{ 0.2, 0, 0 }, .to = .{ 0.58, 0, 0 }, .from_radius = 0.01, .to_radius = 0.008, .material = .steel } },
//!         },
//!     }
//!
//! A box runs from `from` to `to`. Its halves are half its height and half
//! its width at each end, so different ones make it taper, and
//! `roll_degrees` turns it about its length. A rod has eight sides, or is a
//! smooth cylinder with `.round = true`. Parts are `.metal` unless `material`
//! says otherwise. `.moves = .bolt` slides a part back with each shot, and
//! `.moves = .magazine` drops it during a reload, before the front hand brings
//! it back.

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const plates = @import("../geom/plates.zig");
const rifle = @import("../geom/rifle.zig");
const snapshot = @import("../core/snapshot.zig");

pub const Named = struct { name: []const u8, source: [:0]const u8 };

/// The built-in guns, the default one first.
pub const named = [_]Named{
    .{ .name = "battle_rifle", .source = @embedFile("battle_rifle.zon") },
    .{ .name = "carbine", .source = @embedFile("carbine.zon") },
    .{ .name = "honey_badger", .source = @embedFile("honey_badger.zon") },
    .{ .name = "fix", .source = @embedFile("fix.zon") },
    .{ .name = "pistol", .source = @embedFile("pistol.zon") },
};

pub fn find(name: []const u8) ?[:0]const u8 {
    comptime assert(named.len > 0);
    for (named) |entry| {
        assert(entry.source.len > 0);
        if (std.mem.eql(u8, entry.name, name)) return entry.source;
    }
    return null;
}

const Point = [3]f32;
const Paint = enum { metal, shell, accent, steel, glass };
const Moves = enum { none, bolt, magazine };

const Part = union(enum) {
    box: struct {
        from: Point,
        to: Point,
        from_half: [2]f32,
        to_half: [2]f32,
        roll_degrees: f32 = 0,
        material: Paint = .metal,
        moves: Moves = .none,
    },
    rod: struct { from: Point, to: Point, from_radius: f32, to_radius: f32, round: bool = false, material: Paint = .metal, moves: Moves = .none },
};

const Text = struct {
    title: []const u8 = "YOUR GUN",
    muzzle: Point,
    scope: Point,
    zoom: f32 = 2,
    sight: rifle.Sight = .scope,
    shoots: snapshot.WeaponKind = .rifle,
    display: struct { at: Point, half_height: f32 },
    front_hand: ?Point = null,
    /// 0xRRGGBB, as picture editors write them.
    colors: struct { metal: ?u24 = null, shell: ?u24 = null, accent: ?u24 = null, steel: ?u24 = null, glass: ?u24 = null } = .{},
    parts: []const Part,
};

/// Why `error.UnfitGun` was returned. `part` counts from 1, and 0 means the
/// gun as a whole.
pub const Fault = struct { part: u32, reason: []const u8 };

/// Read a gun. Everything in the result lives in `arena`. On
/// `error.ParseZon`, `diagnostics` says which line is wrong and why, and on
/// `error.UnfitGun`, `fault` does.
pub fn parse(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    source: [:0]const u8,
    diagnostics: *std.zon.parse.Diagnostics,
    fault: *Fault,
) !rifle.Gun {
    const text = try std.zon.parse.fromSlice(Text, .{
        .gpa = gpa,
        .arena = arena,
        .source = source,
        .diagnostics = diagnostics,
    });
    if (wholeFault(&text)) |reason| {
        fault.* = .{ .part = 0, .reason = reason };
        return error.UnfitGun;
    }
    var pieces: std.ArrayList(rifle.Piece) = try .initCapacity(arena, limits.MAX_GUN_PIECES);
    for (text.parts, 1..) |part, number| {
        const reason = try appendPart(&pieces, part) orelse continue;
        fault.* = .{ .part = @intCast(number), .reason = reason };
        return error.UnfitGun;
    }
    assert(pieces.items.len >= text.parts.len);
    assert(pieces.items.len <= limits.MAX_GUN_PIECES);
    var gun: rifle.Gun = .{
        .pieces = pieces.items,
        .kind = text.shoots,
        .title = text.title,
        .fit = .{
            .muzzle = vector(text.muzzle),
            .scope = vector(text.scope),
            .zoom = text.zoom,
            .sight = text.sight,
            .display = math.Vec4.fromVec3(vector(text.display.at), text.display.half_height),
        },
    };
    if (text.front_hand) |palm| gun.fit.front_hand = vector(palm);
    if (rifle.magazineFoot(gun.pieces)) |foot| gun.fit.magazine = foot;
    inline for (@typeInfo(Paint).@"enum".field_names) |name| {
        if (@field(text.colors, name)) |hex| gun.fit.tints[@backingInt(@field(rifle.Material, name))] = linearColor(hex);
    }
    return gun;
}

/// What is wrong with the gun apart from its parts, or null.
fn wholeFault(text: *const Text) ?[]const u8 {
    if (text.parts.len == 0) return "has no parts";
    if (!isTitle(text.title)) return "has a title that is not 1 to 12 characters from space to ~";
    for ([_]Point{ text.muzzle, text.scope, text.display.at, text.front_hand orelse text.muzzle }) |point| {
        if (!rifle.withinReach(vector(point))) return "has its muzzle, scope, display or front hand too far from the grip: X may be -0.6 to 1.0, Y and Z -0.3 to 0.3";
    }
    // Beyond this a target 100 m away crosses the scope in a step.
    if (!(text.zoom >= 1 and text.zoom <= 12)) return "has a zoom outside 1 to 12";
    // Smaller digits cannot be read, and larger ones hide the fight.
    if (!(text.display.half_height >= 0.006 and text.display.half_height <= 0.03)) return "has a display with a half height outside 0.006 to 0.03";
    return null;
}

/// Whether the panel has room for it, and the HUD letters.
fn isTitle(title: []const u8) bool {
    if (title.len == 0 or title.len > 12) return false;
    for (title) |character| if (character < ' ' or character > '~') return false;
    assert(title.len > 0);
    return true;
}

/// Boxes in a rod with eight sides.
const FLAT_BOXES: u32 = 4;
/// And in a round one. On a 5K screen the corners of a scope stand out by half
/// a pixel with 40 sides, which still shows. With 80 it is an eighth of one, so
/// the outline is a circle as far as the pixels can tell.
const ROUND_BOXES: u32 = 40;

/// Add one part, or say why it does not fit.
fn appendPart(pieces: *std.ArrayList(rifle.Piece), part: Part) !?[]const u8 {
    var box: rifle.Piece = undefined;
    var flat: [FLAT_BOXES]rifle.Piece = undefined;
    const outline: []const rifle.Piece = switch (part) {
        .box => |b| outline: {
            box = .{
                .from = b.from,
                .to = b.to,
                .from_half = b.from_half,
                .to_half = b.to_half,
                .roll = std.math.degreesToRadians(b.roll_degrees),
                .material = materialOf(b.material),
                .joint = jointOf(b.moves),
            };
            break :outline (&box)[0..1];
        },
        .rod => |r| outline: {
            // The boxes compare equal radii, which NaN never is.
            if (!std.math.isFinite(r.from_radius) or !std.math.isFinite(r.to_radius)) return "has a radius that is not a number";
            box = .{
                .from = r.from,
                .to = r.to,
                .from_half = @splat(r.from_radius),
                .to_half = @splat(r.to_radius),
                .round = r.round,
                .material = materialOf(r.material),
                .joint = jointOf(r.moves),
            };
            flat = plates.rod(FLAT_BOXES, box);
            break :outline &flat;
        },
    };
    // A round rod is checked as the eight-sided one around it. Its own boxes
    // are slivers, which would be too thin to draw if they stood alone.
    for (outline) |*piece| if (rifle.fault(piece)) |reason| return reason;
    var round: [ROUND_BOXES]rifle.Piece = undefined;
    if (box.round) round = plates.rod(ROUND_BOXES, box);
    const added: []const rifle.Piece = if (box.round) &round else outline;
    assert(added.len > 0);
    if (pieces.items.len + added.len > limits.MAX_GUN_PIECES) {
        return std.fmt.comptimePrint("is one too many: a gun may have {d} boxes, a rod counts as {d} and a round one as {d}", .{ limits.MAX_GUN_PIECES, FLAT_BOXES, ROUND_BOXES });
    }
    pieces.appendSliceAssumeCapacity(added);
    return null;
}

fn materialOf(paint: Paint) rifle.Material {
    return switch (paint) {
        inline else => |tag| @field(rifle.Material, @tagName(tag)),
    };
}

fn jointOf(moves: Moves) rifle.Joint {
    return switch (moves) {
        inline else => |tag| @field(rifle.Joint, @tagName(tag)),
    };
}

fn vector(point: Point) math.Vec3 {
    return math.Vec3.init(point[0], point[1], point[2]);
}

/// The light a screen colour stands for, which is what the shader works in.
fn linearColor(hex: u24) math.Vec4 {
    var out: [3]f32 = undefined;
    for (&out, [_]u5{ 16, 8, 0 }) |*channel, shift| {
        const byte: u8 = @truncate(hex >> shift);
        const encoded = @as(f32, @floatFromInt(byte)) / 255.0;
        channel.* = if (encoded <= 0.04045) encoded / 12.92 else std.math.pow(f32, (encoded + 0.055) / 1.055, 2.4);
        assert(channel.* >= 0);
        assert(channel.* <= 1);
    }
    return math.Vec4.init(out[0], out[1], out[2], 0);
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

fn expectFault(arena: std.mem.Allocator, source: [:0]const u8, part: u32, reason_start: []const u8) !void {
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    var fault: Fault = undefined;
    try testing.expectError(error.UnfitGun, parse(testing.allocator, arena, source, &diagnostics, &fault));
    try testing.expectEqual(part, fault.part);
    try testing.expect(std.mem.startsWith(u8, fault.reason, reason_start));
}

test "every built-in gun is fit, and its barrel ends at its muzzle" {
    // A flash that starts inside the barrel or in the air is easy to miss
    // when a gun is edited.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const bench = try testing.allocator.create(rifle.Workbench);
    defer testing.allocator.destroy(bench);
    for (named) |entry| {
        var diagnostics: std.zon.parse.Diagnostics = undefined;
        var fault: Fault = undefined;
        const gun = parse(testing.allocator, arena.allocator(), entry.source, &diagnostics, &fault) catch |err| {
            if (err == error.UnfitGun) std.debug.print("{s}: part {d} {s}\n", .{ entry.name, fault.part, fault.reason });
            return err;
        };
        var tip: f32 = 0;
        for (gun.pieces) |piece| tip = @max(tip, @max(piece.from[0], piece.to[0]));
        try testing.expectApproxEqAbs(gun.fit.muzzle.x(), tip, 1e-5);
        const model = rifle.build(bench, &gun);
        for (model.vertices) |vertex| try testing.expect(vertex.position.isFinite() and vertex.normal.isFinite());
    }
}

test "gun file: text becomes the gun it describes" {
    // Asymmetric numbers, so a swapped axis or end shows up.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    var fault: Fault = undefined;
    const gun = try parse(testing.allocator, arena.allocator(),
        \\.{
        \\    .muzzle = .{ 0.4, 0.01, -0.02 },
        \\    .scope = .{ 0.05, 0.02, 0.09 },
        \\    .zoom = 7.5,
        \\    .shoots = .sniper,
        \\    .display = .{ .at = .{ 0.06, -0.01, 0.05 }, .half_height = 0.012 },
        \\    .front_hand = .{ 0.2, 0.03, -0.04 },
        \\    .colors = .{ .steel = 0xFF8000 },
        \\    .parts = .{
        \\        .{ .rod = .{ .from = .{ 0.1, 0, 0.01 }, .to = .{ 0.4, 0, 0.02 }, .from_radius = 0.01, .to_radius = 0.02, .material = .steel } },
        \\        .{ .box = .{ .from = .{ -0.1, 0, 0 }, .to = .{ 0.1, 0.01, 0 }, .from_half = .{ 0.01, 0.02 }, .to_half = .{ 0.03, 0.04 }, .roll_degrees = 90, .material = .glass, .moves = .magazine } },
        \\    },
        \\}
    , &diagnostics, &fault);
    try testing.expectEqual(5, gun.pieces.len);
    const box = gun.pieces[4];
    try testing.expectEqual([3]f32{ 0.1, 0.01, 0 }, box.to);
    try testing.expectEqual([2]f32{ 0.03, 0.04 }, box.to_half);
    try testing.expectApproxEqAbs(std.math.pi / 2.0, box.roll, 1e-6);
    try testing.expectEqual(rifle.Material.glass, box.material);
    try testing.expectEqual(rifle.Joint.magazine, box.joint);
    try testing.expectEqual(math.Vec3.init(0.2, 0.03, -0.04), gun.fit.front_hand);
    try testing.expectEqual(math.Vec4.init(0.06, -0.01, 0.05, 0.012), gun.fit.display);
    try testing.expectEqual(7.5, gun.fit.zoom);
    try testing.expectEqual(.sniper, gun.kind);
    // sRGB 128 is 21.6% of the light of 255, not half of it.
    const steel = gun.fit.tints[@backingInt(rifle.Material.steel)];
    try testing.expectEqual(1, steel.x());
    try testing.expectApproxEqAbs(0.2159, steel.y(), 1e-4);
    try testing.expectEqual(0, steel.z());
    // The colours not named keep the rifle's own.
    try testing.expectEqual(rifle.TINTS[0], gun.fit.tints[0]);
}

test "gun file: a bad part is refused with its number, not baked" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const head = ".{ .muzzle = .{ 0.4, 0, 0 }, .scope = .{ 0, 0, 0.1 }, .display = .{ .at = .{ 0, 0, 0.05 }, .half_height = 0.01 }, .parts = .{";
    const good = ".{ .rod = .{ .from = .{ 0, 0, 0 }, .to = .{ 0.4, 0, 0 }, .from_radius = 0.01, .to_radius = 0.01 } },";
    const cases = [_]struct { part: [:0]const u8, reason: []const u8 }{
        .{ .part = ".{ .rod = .{ .from = .{ 0, 0, 0 }, .to = .{ 0, 0.2, 0 }, .from_radius = 0.01, .to_radius = 0.01 } },", .reason = "runs straight sideways" },
        .{ .part = ".{ .rod = .{ .from = .{ 0, 0, 0 }, .to = .{ 0.1, 0, 0 }, .from_radius = nan, .to_radius = 0.01 } },", .reason = "has a radius" },
        .{ .part = ".{ .rod = .{ .from = .{ 0, 0, 0 }, .to = .{ nan, 0, 0 }, .from_radius = 0.01, .to_radius = 0.01 } },", .reason = "is too far" },
        .{ .part = ".{ .rod = .{ .from = .{ 0, 0, 0 }, .to = .{ 0.1, 0, 0 }, .from_radius = -0.01, .to_radius = 0.01 } },", .reason = "has a half size" },
        .{ .part = ".{ .rod = .{ .from = .{ 0.1, 0, 0 }, .to = .{ 0.1, 0, 0 }, .from_radius = 0.01, .to_radius = 0.01 } },", .reason = "is shorter" },
        .{ .part = ".{ .rod = .{ .from = .{ 0.3, 0.13, 0.13 }, .to = .{ 0.4, 0.13, 0.13 }, .from_radius = 0.01, .to_radius = 0.01 } },", .reason = "covers the crosshair" },
    };
    inline for (cases) |case| {
        try expectFault(arena.allocator(), head ++ good ++ case.part ++ "} }", 2, case.reason);
    }
    var crowded: std.ArrayList(u8) = .empty;
    try crowded.appendSlice(arena.allocator(), head);
    for (0..limits.MAX_GUN_PIECES / 4 + 1) |_| try crowded.appendSlice(arena.allocator(), good);
    try crowded.appendSlice(arena.allocator(), "} }");
    try expectFault(arena.allocator(), try crowded.toOwnedSliceSentinel(arena.allocator(), 0), limits.MAX_GUN_PIECES / 4 + 1, "is one too many");
    try expectFault(arena.allocator(), head ++ "} }", 0, "has no parts");
    try expectFault(arena.allocator(), ".{ .zoom = 0," ++ head[2..] ++ good ++ "} }", 0, "has a zoom");
    try expectFault(arena.allocator(), ".{ .title = \"THIRTEEN LONG\"," ++ head[2..] ++ good ++ "} }", 0, "has a title");
}
