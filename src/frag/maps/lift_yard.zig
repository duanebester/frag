//! Lift yard: a small rooftop to try lifts on (`core/updraft.zig`). Two of
//! them are the only ways up to a deck in the middle, one for each side.
//! The yard is the same turned half way round, so neither side has the
//! better lift.
//!
//! The deck stands far from the parapets, because a rider thrown off a lift
//! flies farther than any jump from the ground.

const std = @import("std");

const bake = @import("../../geom/bake.zig");
const math = @import("../../core/math.zig");

const v = math.Vec3.init;
const Brush = bake.BrushDesc;

const DECK_M: f32 = 4.5;
/// Leaves riders' feet a metre above the deck.
const AIR_TOP_M: f32 = DECK_M - 1.5;
const PARAPET_M: f32 = 4;

pub const desc: bake.MapDesc = .{
    .brushes = &(ground ++ end(-1) ++ end(1)),
    .spawns = &.{ v(-20, -9, 1), v(20, 9, 1), v(-20, 9, 1), v(20, -9, 1) },
    .spawn_yaws = &.{ 0.4, 0.4 - std.math.pi, -0.4, std.math.pi - 0.4 },
    .sun_dir = v(0.48, -0.64, -0.6),
    .look = .rooftop,
    .updrafts = &.{
        .{ .min = v(-8, -1, 0), .max = v(-6, 1, AIR_TOP_M) },
        .{ .min = v(6, -1, 0), .max = v(8, 1, AIR_TOP_M) },
    },
    .zones = &.{
        .{ .name = "west", .bounds_min = v(-23, -13, 0), .bounds_max = v(-15, 13, 4) },
        .{ .name = "east", .bounds_min = v(15, -13, 0), .bounds_max = v(23, 13, 4) },
        .{ .name = "deck", .bounds_min = v(-6, -4, DECK_M), .bounds_max = v(6, 4, 6.4) },
        .{ .name = "under", .bounds_min = v(-3, -4, 0), .bounds_max = v(3, 4, 3) },
        .{ .name = "north", .bounds_min = v(-12, 5, 0), .bounds_max = v(12, 13, 4) },
        .{ .name = "south", .bounds_min = v(-12, -13, 0), .bounds_max = v(12, -5, 4) },
    },
};

fn box(low: math.Vec3, high: math.Vec3) Brush {
    return .{ .box = .{ .min = low, .max = high } };
}

const ground = [_]Brush{
    box(v(-24, -14, -0.5), v(24, 14, 0)),
    box(v(-24, -14, 0), v(24, -13.5, PARAPET_M)),
    box(v(-24, 13.5, 0), v(24, 14, PARAPET_M)),
    box(v(-3, -4, DECK_M - 0.5), v(3, 4, DECK_M)),
    // Tall enough to give the deck a middle, and the yard a landmark.
    .{ .cylinder = .{ .center = v(0, 0, DECK_M), .radius = 0.8, .height = 3.5, .segments = 24, .material = .runner } },
};

/// What stands on one side: its wall, a pier under the deck with the lift's
/// two side walls, and cover on the way there.
fn end(comptime side: f32) [7]Brush {
    const team: bake.Material = if (side < 0) .west else .east;
    return .{
        across(side, .{ 23.5, 24 }, .{ -13.5, 13.5 }, .{ 0, PARAPET_M }, team),
        across(side, .{ 3, 6 }, .{ -4, 4 }, .{ 0, DECK_M }, .plain),
        across(side, .{ 6, 8.2 }, .{ 1, 1.4 }, .{ 0, DECK_M }, .plain),
        across(side, .{ 6, 8.2 }, .{ -1.4, -1 }, .{ 0, DECK_M }, .plain),
        // Hides the way into the lift from the other end's long views.
        across(side, .{ 13, 13.6 }, .{ -3, 3 }, .{ 0, 3 }, team),
        across(side, .{ 9, 12 }, .{ 7.5, 8.3 }, .{ 0, 1.1 }, team),
        across(side, .{ 9, 12 }, .{ -8.3, -7.5 }, .{ 0, 1.1 }, team),
    };
}

/// A box at `near..far` metres from the middle on `side`, turned half way
/// round for the east.
fn across(side: f32, reach: [2]f32, wide: [2]f32, tall: [2]f32, material: bake.Material) Brush {
    std.debug.assert(@abs(side) == 1);
    std.debug.assert(reach[0] < reach[1]);
    const near = v(side * reach[0], -side * wide[0], tall[0]);
    const far = v(side * reach[1], -side * wide[1], tall[1]);
    return .{ .box = .{ .min = near.min(far), .max = near.max(far), .material = material } };
}
