//! Maps written as ZON text, so a map can be made or changed without
//! rebuilding the game.
//!
//! The file mirrors `bake.MapDesc`, with points as plain triples:
//!
//!     .{
//!         .brushes = .{
//!             .{ .box = .{ .min = .{ -8, -6, -0.5 }, .max = .{ 8, 6, 0 } } },
//!             .{ .wedge = .{ .min = .{ 1, -2, 0 }, .max = .{ 3, 1, 2 }, .rising_axis = .y } },
//!         },
//!         .spawns = .{ .{ -6, 0, 1 }, .{ 6, 0, 1 } },
//!         .sun_dir = .{ 0.3, 0.4, -0.866 },
//!         .zones = .{ .{ .name = "mid", .min = .{ -2, -2, 0 }, .max = .{ 2, 2, 3 } } },
//!         .updrafts = .{ .{ .min = .{ -5, 0, 0 }, .max = .{ -3, 2, 3 } } }, // lifts
//!     }
//!
//! This module only reads the text. `bake.bake` still judges the numbers,
//! so a file gets exactly the checks a built-in map does.

const std = @import("std");
const assert = std.debug.assert;

const bake = @import("../../geom/bake.zig");
const carve = @import("../../geom/carve.zig");
const geom = @import("../../geom/comptime.zig");
const math = @import("../../core/math.zig");

const Point = [3]f32;

const Shape = union(enum) {
    box: struct { min: Point, max: Point, material: bake.Material = .plain },
    wedge: struct { min: Point, max: Point, rising_axis: geom.RisingAxis, material: bake.Material = .plain },
    cylinder: struct { center: Point, radius: f32, height: f32, segments: u32, material: bake.Material = .plain },
    arch: struct {
        center: Point,
        radius_x: f32,
        radius_z: f32,
        thickness: f32,
        width: f32,
        segments: u32,
        material: bake.Material = .plain,
    },
    carved: struct { min: Point, max: Point, cuts: []const Opening, material: bake.Material = .plain },
};

const Opening = struct { min: Point, max: Point, along: carve.Along = .y, rise: f32 = 0 };

const Area = struct { name: []const u8, min: Point, max: Point };

const Column = struct { min: Point, max: Point };

const Text = struct {
    brushes: []const Shape,
    spawns: []const Point,
    spawn_yaws: []const f32 = &.{},
    sun_dir: Point,
    zones: []const Area = &.{},
    updrafts: []const Column = &.{},
    death_below: ?f32 = null,
};

/// Read a map. Everything in the result lives in `arena`. On
/// `error.ParseZon`, `diagnostics` says which line is wrong and why.
pub fn parse(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    source: [:0]const u8,
    diagnostics: *std.zon.parse.Diagnostics,
) !bake.MapDesc {
    const text = try std.zon.parse.fromSlice(Text, .{
        .gpa = gpa,
        .arena = arena,
        .source = source,
        .diagnostics = diagnostics,
    });
    const brushes = try arena.alloc(bake.BrushDesc, text.brushes.len);
    for (brushes, text.brushes) |*brush, shape| brush.* = try brushFrom(arena, shape);
    const spawns = try arena.alloc(math.Vec3, text.spawns.len);
    for (spawns, text.spawns) |*spawn, point| spawn.* = vector(point);
    const zones = try arena.alloc(geom.Zone, text.zones.len);
    for (zones, text.zones) |*zone, area| {
        zone.* = .{ .name = area.name, .bounds_min = vector(area.min), .bounds_max = vector(area.max) };
    }
    const updrafts = try arena.alloc(math.AABB, text.updrafts.len);
    for (updrafts, text.updrafts) |*updraft, column| updraft.* = .{ .min = vector(column.min), .max = vector(column.max) };
    assert(brushes.len == text.brushes.len);
    assert(spawns.len == text.spawns.len);
    return .{
        .brushes = brushes,
        .spawns = spawns,
        .spawn_yaws = text.spawn_yaws,
        .sun_dir = vector(text.sun_dir),
        .zones = zones,
        .updrafts = updrafts,
        .death_below = text.death_below,
    };
}

fn vector(point: Point) math.Vec3 {
    return math.Vec3.init(point[0], point[1], point[2]);
}

fn brushFrom(arena: std.mem.Allocator, shape: Shape) !bake.BrushDesc {
    return switch (shape) {
        .box => |b| .{ .box = .{ .min = vector(b.min), .max = vector(b.max), .material = b.material } },
        .wedge => |w| .{ .wedge = .{
            .min = vector(w.min),
            .max = vector(w.max),
            .rising_axis = w.rising_axis,
            .material = w.material,
        } },
        .cylinder => |c| .{ .cylinder = .{
            .center = vector(c.center),
            .radius = c.radius,
            .height = c.height,
            .segments = c.segments,
            .material = c.material,
        } },
        .arch => |a| .{ .arch = .{
            .center = vector(a.center),
            .radius_x = a.radius_x,
            .radius_z = a.radius_z,
            .thickness = a.thickness,
            .width = a.width,
            .segments = a.segments,
            .material = a.material,
        } },
        .carved => |wall| carved: {
            const cuts = try arena.alloc(carve.Cut, wall.cuts.len);
            for (cuts, wall.cuts) |*cut, opening| cut.* = .{
                .min = vector(opening.min),
                .max = vector(opening.max),
                .along = opening.along,
                .rise = opening.rise,
            };
            break :carved .{ .carved = .{
                .min = vector(wall.min),
                .max = vector(wall.max),
                .cuts = cuts,
                .material = wall.material,
            } };
        },
    };
}

test "map file: text becomes the same map as the description it mirrors" {
    // Asymmetric numbers, so a swapped axis or corner shows up.
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const desc = try parse(testing.allocator, arena.allocator(),
        \\.{
        \\    .brushes = .{
        \\        .{ .box = .{ .min = .{ -8, -6, -0.5 }, .max = .{ 9, 7, 0 }, .material = .runner } },
        \\        .{ .wedge = .{ .min = .{ 1, -2, 0 }, .max = .{ 3, 1, 2 }, .rising_axis = .y } },
        \\        .{ .cylinder = .{ .center = .{ 5, 3, 0 }, .radius = 0.75, .height = 3, .segments = 12 } },
        \\        .{ .carved = .{ .min = .{ 0, 4, 0 }, .max = .{ 3, 5, 3 }, .cuts = .{.{ .min = .{ -1, 4.2, 0 }, .max = .{ 4, 4.8, 2 }, .along = .x, .rise = 0.25 }} } },
        \\    },
        \\    .spawns = .{.{ -6, 2, 1 }},
        \\    .sun_dir = .{ 0, 0.6, -0.8 },
        \\    .zones = .{.{ .name = "mid", .min = .{ -2, -1, 0 }, .max = .{ 2, 1, 3 } }},
        \\    .updrafts = .{.{ .min = .{ -5, 1, 0 }, .max = .{ -3, 2, 4 } }},
        \\}
    , &diagnostics);
    try bake.validate(&desc);
    try testing.expectEqual(math.Vec3.init(9, 7, 0), desc.brushes[0].box.max);
    try testing.expectEqual(bake.Material.runner, desc.brushes[0].box.material);
    try testing.expectEqual(geom.RisingAxis.y, desc.brushes[1].wedge.rising_axis);
    try testing.expectEqual(@as(f32, 3), desc.brushes[2].cylinder.height);
    try testing.expectEqual(carve.Cut{
        .min = math.Vec3.init(-1, 4.2, 0),
        .max = math.Vec3.init(4, 4.8, 2),
        .along = .x,
        .rise = 0.25,
    }, desc.brushes[3].carved.cuts[0]);
    try testing.expectEqual(math.Vec3.init(-6, 2, 1), desc.spawns[0]);
    try testing.expectEqualStrings("mid", desc.zones[0].name);
    try testing.expectEqual(math.Vec3.init(-5, 1, 0), desc.updrafts[0].min);
    try testing.expectEqual(math.Vec3.init(-3, 2, 4), desc.updrafts[0].max);

    try testing.expectError(error.ParseZon, parse(testing.allocator, arena.allocator(), ".{ .brushs = .{} }", &diagnostics));
}
