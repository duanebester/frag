//! Aerie: three floors stacked over open air, where falling kills.
//!
//! All climbing happens at the edges, so whoever wants height has to show
//! themselves, and the platform in the middle is open to every tower:
//!
//!   * The halls (0 m) are covered and link everything from below. They end
//!     at a lift that throws you out in front of all the towers.
//!   * The deck (4.5 m) joins the four towers to the middle over short
//!     bridges, with a long way round in the north-west.
//!   * The tops (8 m) look down on it all, one for each side.
//!
//! The two ends differ, so sides should take turns. x runs west to east and
//! y south to north, with the middle at the origin.

const std = @import("std");

const bake = @import("../../geom/bake.zig");
const generate = @import("generate.zig");
const geom = @import("../../geom/comptime.zig");
const math = @import("../../core/math.zig");

const v = math.Vec3.init;
const Brush = bake.BrushDesc;
const Span = [2]f32;

const HALL_M: f32 = 0;
const DECK_M: f32 = 4.5;
const TOP_M: f32 = 8;
/// Leaves riders' feet a metre above the deck.
const AIR_TOP_M: f32 = DECK_M - 1.5;
/// Hides somebody who crouches behind it hurt, and can be jumped onto.
const LOW_M: f32 = 1.1;

pub const desc: bake.MapDesc = .{
    .brushes = &(halls ++ middle ++ lift_tower ++ west_tower ++ elbow ++ east_tower ++ library),
    .spawns = &.{
        v(-13, -9, DECK_M + 1),   v(17, -11, DECK_M + 1),
        v(-17, -9, DECK_M + 1),   v(8, -11, DECK_M + 1),
        v(-12.5, 11, DECK_M + 1), v(18, -3.5, DECK_M + 1),
        v(-12.5, 14, DECK_M + 1), v(18.5, -16, DECK_M + 1),
    },
    .sun_dir = v(0.48, -0.64, -0.6),
    .look = .rooftop,
    .death_below = -10,
    .updrafts = &.{.{ .min = v(-1, 19, HALL_M), .max = v(1, 21, AIR_TOP_M) }},
    .zones = &.{
        zone("west_tower", .{ -21, -10.5 }, .{ -12, 3 }, DECK_M),
        zone("library", .{ 1.5, 20.5 }, .{ -18, -9 }, DECK_M),
        zone("middle", .{ -6, 6 }, .{ -6, 6 }, DECK_M),
        zone("lift_tower", .{ -4.5, 4.5 }, .{ 10.5, 23 }, DECK_M),
        zone("halls", .{ -10, 6 }, .{ -18, 19 }, HALL_M),
        zone("west_top", .{ -21, -10.5 }, .{ -4, 3 }, TOP_M),
        zone("east_top", .{ 12, 25 }, .{ -5.5, 2 }, TOP_M),
    },
};

fn zone(name: []const u8, x: Span, y: Span, floor_m: f32) geom.Zone {
    return .{ .name = name, .bounds_min = v(x[0], y[0], floor_m), .bounds_max = v(x[1], y[1], floor_m + 3) };
}

fn block(x: Span, y: Span, z: Span, material: bake.Material) Brush {
    return .{ .box = .{ .min = v(x[0], y[0], z[0]), .max = v(x[1], y[1], z[1]), .material = material } };
}

/// Half a metre of floor to stand on at `top_m`.
fn floor(x: Span, y: Span, top_m: f32) Brush {
    return block(x, y, .{ top_m - 0.5, top_m }, .plain);
}

fn wall(x: Span, y: Span, floor_m: f32, height_m: f32) Brush {
    return block(x, y, .{ floor_m, floor_m + height_m }, .plain);
}

fn ramp(x: Span, y: Span, z: Span, axis: geom.RisingAxis) Brush {
    return .{ .wedge = .{ .min = v(x[0], y[0], z[0]), .max = v(x[1], y[1], z[1]), .rising_axis = axis } };
}

const halls = [_]Brush{
    // Under the middle, then north to the lift, west and south.
    floor(.{ -6, 6 }, .{ -6, 6 }, HALL_M),
    floor(.{ -2, 2 }, .{ 6, 21.3 }, HALL_M),
    floor(.{ -10, -6 }, .{ -3, 0 }, HALL_M),
    floor(.{ 2, 5 }, .{ -13, -6 }, HALL_M),
    floor(.{ 2, 6.5 }, .{ -18, -13 }, HALL_M),
    // Up into the west tower and the library.
    ramp(.{ -19, -10 }, .{ -3, 0 }, .{ HALL_M, DECK_M }, .minus_x),
    ramp(.{ 6.5, 15.5 }, .{ -17, -14 }, .{ HALL_M, DECK_M }, .x),
    // Along both sides of those, up to the deck.
    wall(.{ -18.5, -10 }, .{ 0, 0.3 }, HALL_M, 4),
    wall(.{ -18.5, -10 }, .{ -3.3, -3 }, HALL_M, 4),
    wall(.{ 6.5, 15 }, .{ -14, -13.7 }, HALL_M, 4),
    wall(.{ 6.5, 15 }, .{ -17.3, -17 }, HALL_M, 4),
    // The lift's shaft, open to the south.
    wall(.{ -1.3, -1 }, .{ 19, 21.3 }, HALL_M, 4),
    wall(.{ 1, 1.3 }, .{ 19, 21.3 }, HALL_M, 4),
    wall(.{ -1, 1 }, .{ 21, 21.3 }, HALL_M, 4),
    // Walls to the open air, low where they leave a view.
    wall(.{ -2, -1.7 }, .{ 6, 19 }, HALL_M, LOW_M),
    wall(.{ 1.7, 2 }, .{ 6, 19 }, HALL_M, LOW_M),
    wall(.{ -6, -5.7 }, .{ 0, 6 }, HALL_M, 4),
    wall(.{ -6, -5.7 }, .{ -6, -3 }, HALL_M, 4),
    wall(.{ 5.7, 6 }, .{ -6, 6 }, HALL_M, LOW_M),
    wall(.{ 2, 2.3 }, .{ -18, -6 }, HALL_M, 4),
    // Keeps the long hall from being one line of fire.
    wall(.{ -1.5, 1.5 }, .{ -0.5, 0.5 }, HALL_M, 4),
};

const middle = [_]Brush{
    floor(.{ -6, 6 }, .{ -6, 6 }, DECK_M),
    floor(.{ -1.5, 1.5 }, .{ 6, 10.5 }, DECK_M),
    floor(.{ -10.5, -6 }, .{ -3, 0 }, DECK_M),
    floor(.{ 6, 12 }, .{ -3, 0 }, DECK_M),
    floor(.{ 2, 5 }, .{ -9, -6 }, DECK_M),
    .{ .cylinder = .{ .center = v(0, 0, DECK_M), .radius = 0.8, .height = 7, .segments = 24, .material = .runner } },
    wall(.{ 2, 4 }, .{ -3.8, -3.2 }, DECK_M, LOW_M),
    // The quick ways up: onto the cover, a pillar in the open air, a top.
    wall(.{ -5.2, -3.2 }, .{ 1.6, 2.8 }, DECK_M, LOW_M),
    pillar(-7.8, 2.2),
    wall(.{ 3.5, 5.5 }, .{ 0.7, 1.9 }, DECK_M, LOW_M),
    pillar(8.5, 1.3),
};

const PILLAR_TOP_M: f32 = DECK_M + 2.4;
const PILLAR_RADIUS_M: f32 = 0.7;

fn pillar(x: f32, y: f32) Brush {
    const foot_m = -12;
    return .{ .cylinder = .{ .center = v(x, y, foot_m), .radius = PILLAR_RADIUS_M, .height = PILLAR_TOP_M - foot_m, .segments = 24 } };
}

/// The jumps that this map is about. A miss is death on every one of them.
pub const leaps = [_]generate.Leap{
    // Down from the tops, and across from the elbow.
    .{ .edge = v(-10.5, -3.3, TOP_M), .way = v(1, 0, 0), .gap = 4.5, .rise = DECK_M - TOP_M },
    .{ .edge = v(12, -4.5, TOP_M), .way = v(-1, 0, 0), .gap = 6, .rise = DECK_M - TOP_M },
    .{ .edge = v(-11, 5, DECK_M), .way = v(1, 0, 0), .gap = 5, .rise = 0 },
    // Up to the west top, then to the east top.
    .{ .edge = v(-5.2, 2.2, DECK_M + LOW_M), .way = v(-1, 0, 0), .gap = 1.9, .rise = PILLAR_TOP_M - DECK_M - LOW_M },
    .{ .edge = v(-7.8 - PILLAR_RADIUS_M, 2.2, PILLAR_TOP_M), .way = v(-1, 0, 0), .gap = 2, .rise = TOP_M - PILLAR_TOP_M },
    .{ .edge = v(5.5, 1.3, DECK_M + LOW_M), .way = v(1, 0, 0), .gap = 2.3, .rise = PILLAR_TOP_M - DECK_M - LOW_M },
    .{ .edge = v(8.5 + PILLAR_RADIUS_M, 1.3, PILLAR_TOP_M), .way = v(1, 0, 0), .gap = 2.8, .rise = TOP_M - PILLAR_TOP_M },
};

const lift_tower = [_]Brush{
    // Around the hole that riders come out of.
    floor(.{ -4.5, 4.5 }, .{ 10.5, 19 }, DECK_M),
    floor(.{ -4.5, -1 }, .{ 19, 23 }, DECK_M),
    floor(.{ 1, 4.5 }, .{ 19, 23 }, DECK_M),
    floor(.{ -1, 1 }, .{ 21, 23 }, DECK_M),
    wall(.{ -4.5, 4.5 }, .{ 22.6, 23 }, DECK_M, 3),
    wall(.{ 4.1, 4.5 }, .{ 13, 22.6 }, DECK_M, 3),
    wall(.{ -4.5, -4.1 }, .{ 19, 22.6 }, DECK_M, 3),
    wall(.{ -2.5, 0.5 }, .{ 14, 14.6 }, DECK_M, 3),
};

const west_tower = [_]Brush{
    // Around the ramp that comes up from the halls.
    floor(.{ -21, -10.5 }, .{ -12, -3 }, DECK_M),
    floor(.{ -21, -10.5 }, .{ 0, 3 }, DECK_M),
    floor(.{ -21, -19 }, .{ -3, 0 }, DECK_M),
    floor(.{ -13.5, -10.5 }, .{ -3, 0 }, DECK_M),
    ramp(.{ -21, -18.5 }, .{ -11.5, -4 }, .{ DECK_M, TOP_M }, .y),
    floor(.{ -21, -10.5 }, .{ -4, 3 }, TOP_M),
    block(.{ -21, -20.6 }, .{ -4, 3 }, .{ DECK_M, TOP_M - 0.5 }, .west),
    block(.{ -10.9, -10.5 }, .{ -12, -4 }, .{ DECK_M, DECK_M + 3 }, .west),
    block(.{ -18.5, -10.9 }, .{ -12, -11.6 }, .{ DECK_M, DECK_M + LOW_M }, .west),
    block(.{ -12, -10.5 }, .{ -2.5, 1.5 }, .{ TOP_M, TOP_M + LOW_M }, .west),
};

/// The long way round. Its edge is one good jump from the middle.
const elbow = [_]Brush{
    floor(.{ -14, -11 }, .{ 3, 19 }, DECK_M),
    floor(.{ -11, -4.5 }, .{ 16, 19 }, DECK_M),
    wall(.{ -11.4, -11 }, .{ 10, 16 }, DECK_M, 3),
    wall(.{ -14, -13.7 }, .{ 3, 19 }, DECK_M, LOW_M),
    wall(.{ -8, -7.6 }, .{ 17.6, 19 }, DECK_M, LOW_M),
};

const east_tower = [_]Brush{
    floor(.{ 12, 21 }, .{ -5.5, 2 }, DECK_M),
    floor(.{ 17.5, 20.5 }, .{ -9, -5.5 }, DECK_M),
    floor(.{ 12, 21 }, .{ -5.5, 2 }, TOP_M),
    block(.{ 12, 21 }, .{ 1.6, 2 }, .{ DECK_M, TOP_M - 0.5 }, .east),
    block(.{ 20.6, 21 }, .{ -5.5, 1.6 }, .{ DECK_M, TOP_M - 0.5 }, .east),
    block(.{ 12, 12.4 }, .{ -5.5, -3 }, .{ DECK_M, TOP_M - 0.5 }, .east),
    block(.{ 12, 13.5 }, .{ -3.5, 0.5 }, .{ TOP_M, TOP_M + LOW_M }, .east),
    // The only way up starts behind the library, in the open.
    floor(.{ 20.5, 25 }, .{ -18, -14 }, DECK_M),
    ramp(.{ 22, 25 }, .{ -14, -5.5 }, .{ DECK_M, TOP_M }, .y),
    floor(.{ 21, 25 }, .{ -5.5, -1.5 }, TOP_M),
};

const library = [_]Brush{
    // Around the ramp that comes up from the halls.
    floor(.{ 1.5, 20.5 }, .{ -14, -9 }, DECK_M),
    floor(.{ 1.5, 10 }, .{ -18, -14 }, DECK_M),
    floor(.{ 15.5, 20.5 }, .{ -18, -14 }, DECK_M),
    floor(.{ 10, 15.5 }, .{ -18, -17 }, DECK_M),
    block(.{ 6, 16.5 }, .{ -9.4, -9 }, .{ DECK_M, DECK_M + 3 }, .east),
    block(.{ 1.5, 20.5 }, .{ -18, -17.6 }, .{ DECK_M, DECK_M + 3 }, .east),
    block(.{ 1.5, 1.9 }, .{ -17.6, -10 }, .{ DECK_M, DECK_M + 3 }, .east),
    block(.{ 11, 11.6 }, .{ -14, -11.5 }, .{ DECK_M, DECK_M + 3 }, .east),
};
