//! Skyline: a raised north crossing over an open underpass, with a
//! screened service route south. Only the roof participates in simulation.
const std = @import("std");
const assert = std.debug.assert;
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const additions = @import("../geom/addition.zig");
const accel = @import("../core/bvh.zig");
const bake = @import("../geom/bake.zig");
const carve = @import("../geom/carve.zig");
const geom = @import("../geom/comptime.zig");
const occlusion = @import("../geom/ao.zig");
const surfaces = @import("../geom/canvas.zig");
const rng = @import("../core/rng.zig");
const Vec3 = math.Vec3;
const v = Vec3.init;
const Brush = bake.BrushDesc;
const deck = 3.6;

pub const desc = bake.MapDesc{
    .brushes = &brushes,
    .spawns = &.{ v(-25, -8.5, 1), v(25, -8.5, 1), v(-25, 10.5, 1), v(25, 10.5, 1) },
    .spawn_yaws = &.{ 0.53, std.math.pi - 0.53, -0.65, std.math.pi + 0.65 },
    .sun_dir = v(0.48, -0.64, -0.6),
    .look = .skyline,
    .zones = &.{
        .{ .name = "west", .bounds_min = v(-30, -20, 0), .bounds_max = v(-17, 20, 6) },
        .{ .name = "east", .bounds_min = v(17, -20, 0), .bounds_max = v(30, 20, 6) },
        .{ .name = "bridge", .bounds_min = v(-15, 5, deck), .bounds_max = v(15, 10, 7) },
        .{ .name = "underpass", .bounds_min = v(-10, 5, 0), .bounds_max = v(10, 10, 3) },
        .{ .name = "tunnel", .bounds_min = v(-6.5, -14.4, 0), .bounds_max = v(6.5, -12.6, 2.4) },
        .{ .name = "service", .bounds_min = v(-17, -20, 0), .bounds_max = v(17, -8, 4) },
    },
};

/// Skyline for the director: ten parts change during play, each on its own.
/// The drum, the arch, the ramps, the gates and the service block never
/// move, so there is always something to find your way by.
///
/// Whatever rises waits under the paving. Yellow caps mark the parts that
/// make a way up, like the arrows on the ramps.
pub const shifting = map: {
    @setEvalBranchQuota(20_000);
    break :map bake.MapDesc{
        .brushes = &fixed_brushes,
        .spawns = desc.spawns,
        .spawn_yaws = desc.spawn_yaws,
        .sun_dir = desc.sun_dir,
        .look = .skyline,
        .additions = limits.MAX_ADDITIONS,
        .zones = desc.zones ++ &[_]geom.Zone{
            .{ .name = "plaza", .bounds_min = v(-10, -7.5, 0), .bounds_max = v(10, 4.5, 3) },
            .{ .name = "north", .bounds_min = v(-10, 10.8, 0), .bounds_max = v(10, 19, 3) },
        },
        .parts = &.{
            // The strip under the arch stays, so the gap can still be crossed
            // on a half-metre beam in the open.
            .{ .name = "bridge", .states = &.{
                .{ .name = "whole", .note = "one deck across the middle" },
                .{ .name = "split", .note = "an 8 m gap in the deck", .breaks = "bridge" },
            }, .pieces = &.{
                .{ .offsets = &.{v(-4, 0, 0)}, .brushes = &bridgeHalf(-1) },
                .{ .offsets = &.{v(4, 0, 0)}, .brushes = &bridgeHalf(1) },
            } },
            .{ .name = "barricades", .states = &.{
                .{ .name = "down", .note = "the deck is bare" },
                .{ .name = "up", .note = "low cover on both ends of the deck", .helps = "bridge" },
            }, .pieces = &.{
                riser(v(-11, 7.5, deck), 0.5, 2.2, LOW, .plain),
                riser(v(11, 7.5, deck), 0.5, 2.2, LOW, .plain),
            } },
            .{ .name = "lifts", .states = &.{
                .{ .name = "down", .note = "ramps are the only way to the deck" },
                .{ .name = "up", .note = "whoever stood on them is on the deck", .helps = "bridge" },
            }, .pieces = &.{
                riser(v(-8, 3.6, 0), 2.4, 2.4, deck, .runner),
                riser(v(8, 3.6, 0), 2.4, 2.4, deck, .runner),
            } },
            .{ .name = "pier", .states = &.{
                .{ .name = "down", .note = "the plaza is open" },
                .{ .name = "up", .note = "a wall across the plaza, and a way from the deck to the drum", .breaks = "plaza" },
            }, .pieces = &.{
                riser(v(0, 2.6, 0), 2, 4.6, drum_top, .runner),
            } },
            .{ .name = "plaza", .states = &.{
                .{ .name = "bare", .note = "no cover" },
                .{ .name = "low", .note = "low cover on its south side", .helps = "plaza" },
                .{ .name = "full", .note = "low cover and two walls", .helps = "underpass" },
            }, .pieces = &.{
                stepRiser(v(-4.4, 3.2, 0), 2.6, 0.6, 0, tall_cover),
                stepRiser(v(4.4, 3.2, 0), 2.6, 0.6, 0, tall_cover),
                stepRiser(v(-3.6, -6.3, 0), 2.6, 0.6, LOW, LOW),
                stepRiser(v(3.6, -6.3, 0), 2.6, 0.6, LOW, LOW),
            } },
            .{ .name = "underpass", .states = &.{
                .{ .name = "clear", .note = "a straight view through" },
                .{ .name = "baffled", .note = "two walls block the view, not the way", .breaks = "underpass" },
            }, .pieces = &.{
                riser(v(-3, 6.4, 0), 0.4, 2.6, 2.7, .plain),
                riser(v(3, 8.6, 0), 0.4, 2.6, 2.7, .plain),
            } },
            .{ .name = "tunnel", .states = &.{
                .{ .name = "open", .note = "a covered way through the service block" },
                .{ .name = "shut", .note = "both ends blocked, only the middle door is left", .breaks = "tunnel" },
            }, .pieces = &.{
                riser(v(-3.65, -13.5, 0), 0.4, 1.8, 1.55, .plain),
                riser(v(3.65, -13.5, 0), 0.4, 1.8, 1.55, .plain),
            } },
            .{
                .name = "service",
                .states = &.{
                    .{ .name = "bare", .note = "a long open run along the south wall" },
                    .{ .name = "walls", .note = "walls that end the long view", .breaks = "service", .helps = "tunnel" },
                },
                .pieces = &.{
                    // No low cover here: from its top the parapet is one jump away.
                    blade(v(-3.5, -18.4, 0), 2, WALL),
                    blade(v(3.5, -18.4, 0), 2, WALL),
                    blade(v(-8.8, -15.8, 0), 2.4, WALL),
                    blade(v(8.8, -15.8, 0), 2.4, WALL),
                },
            },
            // No walls here: from the deck anyone could jump onto one, and
            // from there over the parapet.
            .{ .name = "north", .states = &.{
                .{ .name = "bare", .note = "an open run behind the bridge" },
                .{ .name = "cover", .note = "low cover along that run", .helps = "north" },
            }, .pieces = &.{
                riser(v(0, 15.4, 0), 2.6, 0.6, LOW, .plain),
                riser(v(-8, 13, 0), 0.6, 2.4, LOW, .plain),
                riser(v(8, 13, 0), 0.6, 2.4, LOW, .plain),
            } },
            .{ .name = "screens", .states = &.{
                .{ .name = "down", .note = "both ends look at the plaza" },
                .{ .name = "up", .note = "a wall shields the way out of each end", .helps = "service" },
            }, .pieces = &.{
                blade(v(-17.2, -6.9, 0), 3.4, WALL),
                blade(v(17.2, -6.9, 0), 3.4, WALL),
            } },
        },
    };
};
const tall_cover = 2.42;
const drum_top = 3.44;
/// Shoot over it, or hide behind it. `docs/MAP_DESIGN.md` has the heights.
const LOW = 1.1;
/// Blocks the view, and nobody gets on top.
const WALL = 3.0;

/// A block that rises `height` out of the floor at `base`.
fn riser(comptime base: Vec3, comptime wide: f32, comptime deep: f32, comptime height: f32, comptime cap: bake.Material) bake.Piece {
    assert(height > 1);
    const brushes_below = comptime buried(base, wide, deep, height, cap);
    return .{ .offsets = &.{v(0, 0, height)}, .brushes = &brushes_below };
}

/// A block with two more states, each standing some height out of the
/// floor. Zero keeps it down.
fn stepRiser(comptime base: Vec3, comptime wide: f32, comptime deep: f32, comptime first: f32, comptime second: f32) bake.Piece {
    const height = @max(first, second);
    assert(height > 1);
    const brushes_below = comptime buried(base, wide, deep, height, .plain);
    return .{ .offsets = &.{ v(0, 0, first), v(0, 0, second) }, .brushes = &brushes_below };
}

/// A thin wall across x that comes up through the floor at `base`. Its
/// slanted top sheds whoever it lifts: from up there they could jump off the
/// roof.
fn blade(comptime base: Vec3, comptime deep: f32, comptime height: f32) bake.Piece {
    assert(height > 1);
    assert(base.x() != 0);
    const shape = comptime bladeAt(base, deep, height);
    return .{ .offsets = &.{v(0, 0, height)}, .brushes = &shape, .sheds = v(if (base.x() < 0) 1 else -1, 0, 0) };
}

fn bladeAt(base: Vec3, deep: f32, height: f32) [2]Brush {
    assert(height > 1);
    assert(deep > 1);
    const top = base.z() - 0.02;
    const low = v(base.x() - 0.2, base.y() - deep * 0.5, top - height);
    const high = v(base.x() + 0.2, base.y() + deep * 0.5, top - 0.6);
    return .{
        box(low, high, .plain),
        // The high side faces the ends of the map, where low cover and ramps
        // would put its lower edge within a jump.
        .{ .wedge = .{ .min = v(low.x(), low.y(), high.z()), .max = v(high.x(), high.y(), top), .rising_axis = if (base.x() < 0) .minus_x else .x } },
    };
}

/// Just under the paving, with a cap that shows where it is the moment it
/// cracks the surface.
fn buried(base: Vec3, wide: f32, deep: f32, height: f32, cap: bake.Material) [2]Brush {
    assert(wide > 0.3);
    assert(deep > 0.3);
    const top = base.z() - 0.02;
    const x = wide * 0.5;
    const y = deep * 0.5;
    return .{
        box(v(base.x() - x + 0.04, base.y() - y + 0.04, top - height), v(base.x() + x - 0.04, base.y() + y - 0.04, top - 0.12), .plain),
        box(v(base.x() - x, base.y() - y, top - 0.12), v(base.x() + x, base.y() + y, top), cap),
    };
}

/// Skyline without what slides: everything standing on the bridge deck or
/// hanging under it.
const fixed_brushes = fixed: {
    @setEvalBranchQuota(20_000);
    var kept: [brushes.len]Brush = undefined;
    var count = 0;
    for (brushes) |brush| {
        if (onBridge(brush)) continue;
        kept[count] = brush;
        count += 1;
    }
    break :fixed kept[0..count].*;
};

fn onBridge(brush: Brush) bool {
    const b = switch (brush) {
        .box => |b| b,
        else => return false,
    };
    assert(b.min.z() < b.max.z());
    return b.min.z() > 2.7 and @abs(b.min.x() + b.max.x()) < 30 and b.min.y() >= 4.5 and b.min.y() < 10 and b.max.y() <= 10.5;
}

/// One side of the bridge. Its ribs run between the fixed fins below, and
/// its portal clears the arch, so nothing slides through anything.
fn bridgeHalf(comptime side: f32) [12]Brush {
    assert(@abs(side) == 1);
    const mast = 8 * side;
    const team: bake.Material = if (side < 0) .west else .east;
    var out: [12]Brush = undefined;
    out[0] = span(side, 0, 15, v(0, 5, 3.05), v(0, 10, deck), .plain);
    // Shorter than on Skyline: slid out, a longer rail would launch a jump
    // onto the gate pergola.
    out[1] = span(side, 0, 8, v(0, 9.6, deck), v(0, 10, 4.4), .plain);
    out[2] = span(side, 0, 5, v(0, 5, deck), v(0, 5.32, 4.25), .runner);
    out[3] = box(v(mast - 0.6, 5.35, deck), v(mast + 0.6, 6.1, 9), .plain);
    out[4] = box(v(mast - 0.6, 8.9, deck), v(mast + 0.6, 9.6, 9), .plain);
    out[5] = box(v(mast - 0.6, 4.5, 9), v(mast + 0.6, 9.95, 9.5), .plain);
    out[6] = box(v(mast - 0.6, 5.3, 5), v(mast + 0.6, 5.35, 8.6), team);
    for (out[7..], 0..) |*rib, index| {
        const x = (1 + 1.6 * @as(f32, index)) * side;
        rib.* = box(v(x - 0.12, 6.15, 2.78), v(x + 0.12, 8.85, 3.05), .plain);
    }
    return out;
}

/// A box from `near` to `far` metres out along x on one side.
fn span(comptime side: f32, near: f32, far: f32, low: Vec3, high: Vec3, material: bake.Material) Brush {
    assert(near >= 0);
    assert(near < far);
    const a = side * near;
    const b = side * far;
    return box(v(@min(a, b), low.y(), low.z()), v(@max(a, b), high.y(), high.z()), material);
}

const brushes = [_]Brush{
    // `finish` paves the top of this first box.
    box(v(-30, -20, -0.5), v(30, 20, 0), .plain),
    box(v(-30, -20, 0), v(30, -19.5, 1.8), .plain),
    // The north parapet must clear a jump from the 1.2 m cover.
    box(v(-30, 19.5, 0), v(30, 20, 3), .plain),
    box(v(-15, 5, 3.05), v(15, 10, deck), .plain),
    // The rail stops short of the ends: from there it would launch a jump
    // onto the gate pergola, and from the gate roof off the map.
    box(v(-12, 9.6, deck), v(12, 10, 4.4), .plain),
    box(v(-5, 5, deck), v(5, 5.32, 4.25), .runner),
    // The service block: one solid wall with a vaulted tunnel along it, a
    // doorway across it, and windows that look right through both sides.
    // Tunnel and doorway share a crown, so their vaults meet in a cross.
    .{ .carved = .{ .min = v(-6.5, -15.3, 0), .max = v(6.5, -11.7, block_top), .cuts = &.{
        .{ .min = v(-8, -14.4, -1), .max = v(8, -12.6, 2.5), .along = .x, .rise = 0.9 },
        .{ .min = v(-0.9, -17, -1), .max = v(0.9, -10, 2.5), .rise = 0.9 },
        .{ .min = v(-5.2, -17, 1), .max = v(-4.2, -10, 1.95) },
        .{ .min = v(-3.1, -17, 1), .max = v(-2.1, -10, 1.95) },
        .{ .min = v(2.1, -17, 1), .max = v(3.1, -10, 1.95) },
        .{ .min = v(4.2, -17, 1), .max = v(5.2, -10, 1.95) },
        shaft,
    } } },
    .{ .carved = .{ .min = v(-6.9, -15.7, block_top), .max = v(6.9, -11.3, block_roof), .cuts = &.{shaft} } },
    .{ .cylinder = .{ .center = v(0, -2, 0), .radius = 2.25, .height = 3.2, .segments = 40, .material = .plain } },
    .{ .cylinder = .{ .center = v(0, -2, 3.2), .radius = 2.45, .height = 0.24, .segments = 40, .material = .runner } },
    // A tied arch carries the bridge from two pylons, clear of the deck.
    .{ .arch = .{ .center = v(0, 10.25, deck), .radius_x = 14.4, .radius_z = arch_rise, .thickness = 0.55, .width = 0.5, .segments = 56 } },
    box(v(-15, 10, 3.05), v(15, 10.5, deck), .plain),
    // Coping overhangs both long parapets.
    box(v(-30, -20, 1.8), v(30, -19.38, 1.98), .plain),
    box(v(-30, 19.38, 3), v(30, 20, 3.18), .plain),
} ++ half(-1) ++ half(1) ++ structure(-1) ++ structure(1);
const arch_rise = 8.2;
const block_top = 3.1;
const block_roof = 3.35;
/// Lights the crossing from above, through the block and its roof.
const shaft: carve.Cut = .{ .min = v(-0.5, -14, 2), .max = v(0.5, -13, 4) };

/// Structure that gives the walls depth: arch hangers, bridge ribs,
/// louvres, a sun-breaking pergola and pilasters. These are real brushes,
/// so what a player sees is what stops a shot. Everything a player could
/// bump into is either above head height or flush against a wall.
fn structure(comptime side: f32) [57]Brush {
    @setEvalBranchQuota(20_000);
    assert(@abs(side) == 1);
    const gate = 21 * side;
    const edge = 29.75 * side;
    var out: [57]Brush = undefined;
    var count: usize = 0;
    const list = struct {
        fn add(all: *[57]Brush, used: *usize, brush: Brush) void {
            all[used.*] = brush;
            used.* += 1;
        }
    };
    list.add(&out, &count, box(v(14.8 * side - 0.6, 10, 0), v(14.8 * side + 0.6, 10.7, deck + 0.02), .plain));
    list.add(&out, &count, box(v(edge - 0.37, -19.38, 1.8), v(edge + 0.25, 19.38, 1.98), .plain));
    for (0..5) |index| {
        const x = (2.4 + 2.4 * @as(f32, index)) * side;
        const top = deck + 0.1 + arch_rise * @sqrt(1 - (x / 14.4) * (x / 14.4));
        list.add(&out, &count, box(v(x - 0.04, 10.21, deck), v(x + 0.04, 10.29, top), .plain));
        // Ribs under the deck, above a standing player.
        const rib = (1 + 1.6 * @as(f32, index)) * side;
        list.add(&out, &count, box(v(rib - 0.12, 5.02, 2.78), v(rib + 0.12, 9.98, 3.05), .plain));
        const pier = (5 + 5 * @as(f32, index)) * side;
        list.add(&out, &count, box(v(pier - 0.3, -19.5, 0), v(pier + 0.3, -19.36, 1.8), .plain));
        list.add(&out, &count, box(v(pier - 0.3, 19.36, 0), v(pier + 0.3, 19.5, 3), .plain));
    }
    for (0..7) |index| {
        const y = 0.35 + 0.55 * @as(f32, index);
        list.add(&out, &count, box(v(gate - 2.05, y - 0.06, 2.6), v(gate - 1.8, y + 0.06, 5.6), .plain));
        list.add(&out, &count, box(v(gate + 1.8, y - 0.06, 2.6), v(gate + 2.05, y + 0.06, 5.6), .plain));
        const pier = -15 + 5 * @as(f32, index);
        list.add(&out, &count, box(v(edge - 0.39 * side - 0.01, pier - 0.3, 0), v(edge - 0.39 * side + 0.15, pier + 0.3, 1.8), .plain));
    }
    list.add(&out, &count, box(v(gate - 2.4, 4.6, 5.64), v(gate - 2.15, 9.4, 5.96), .plain));
    list.add(&out, &count, box(v(gate + 2.15, 4.6, 5.64), v(gate + 2.4, 9.4, 5.96), .plain));
    for (0..8) |index| {
        const y = 5.1 + 0.57 * @as(f32, index);
        list.add(&out, &count, box(v(gate - 2.15, y - 0.07, 5.7), v(gate + 2.15, y + 0.07, 5.9), .plain));
    }
    // Vents and a stack on the service block, out of reach.
    list.add(&out, &count, .{ .cylinder = .{ .center = v(2.6 * side, -13.5, block_roof), .radius = 0.42, .height = 1.3, .segments = 20, .material = .plain } });
    list.add(&out, &count, .{ .cylinder = .{ .center = v(2.6 * side, -13.5, block_roof + 1.3), .radius = 0.55, .height = 0.16, .segments = 20, .material = .runner } });
    list.add(&out, &count, box(v(1.3 * side - 0.5, -14.3, block_roof), v(1.3 * side + 0.5, -12.7, block_roof + 0.75), .plain));
    list.add(&out, &count, box(v(12.5 * side - 0.8, -12.4, 2.65), v(12.5 * side + 0.8, -10.8, 3.3), .plain));
    assert(count == out.len);
    return out;
}

fn box(minimum: Vec3, maximum: Vec3, material: bake.Material) Brush {
    assert(minimum.x() < maximum.x());
    assert(minimum.y() < maximum.y());
    return .{ .box = .{ .min = minimum, .max = maximum, .material = material } };
}

// Mirror the entire approach, including the height and spacing of cover.
fn half(comptime side: f32) [19]Brush {
    assert(@abs(side) == 1);
    assert(deck < 5);
    const team: bake.Material = if (side < 0) .west else .east;
    const edge = 29.75 * side;
    const ramp = 12.5 * side;
    const gate = 21 * side;
    const mast = 8 * side;
    return .{
        box(v(edge - 0.25, -19.5, 0), v(edge + 0.25, 19.5, 1.8), .plain),
        box(v(gate - 0.6, -14, 0), v(gate + 0.6, -8, 2.7), team),
        // Ends a jump's length short of the north parapet.
        box(v(gate - 0.6, 9, 0), v(gate + 0.6, 12.5, 2.7), team),
        box(v(gate - 1.8, 0, 0), v(gate + 1.8, 4, 5.6), .plain),
        box(v(gate - 2.4, -0.6, 5.6), v(gate + 2.4, 4.6, 6), .plain),
        box(v(gate - 1.25, 0.6, 6), v(gate + 1.25, 3.4, 7.5), team),
        .{ .wedge = .{ .min = v(ramp - 2.5, -5, 0), .max = v(ramp + 2.5, 5, deck), .rising_axis = .y } },
        box(v(ramp - 2.5, 5, 0), v(ramp + 2.5, 10, 3.05), .plain),
        // Tall paired fins frame the bridge without closing the underpass.
        box(v(mast - 0.6, 5.35, 0), v(mast + 0.6, 6.1, 3.05), .plain),
        box(v(mast - 0.6, 8.9, 0), v(mast + 0.6, 9.6, 3.05), .plain),
        box(v(mast - 0.6, 5.35, deck), v(mast + 0.6, 6.1, 9), .plain),
        box(v(mast - 0.6, 8.9, deck), v(mast + 0.6, 9.6, 9), .plain),
        box(v(mast - 0.6, 4.5, 9), v(mast + 0.6, 10.5, 9.5), .plain),
        box(v(mast - 0.6, 5.3, 5), v(mast + 0.6, 5.35, 8.6), team),
        box(v(mast - 1.25, -5, 0), v(mast + 1.25, -3, 1.05), team),
        box(v(ramp - 1.4, -13, 0), v(ramp + 1.4, -10, 2.2), .plain),
        box(v(ramp - 1.8, -13.4, 2.2), v(ramp + 1.8, -9.6, 2.65), .plain),
        box(v(ramp - 2, 14, 0), v(ramp + 2, 16, 1.2), team),
        // Keep the vents above jump reach from the bridge rail.
        .{ .cylinder = .{ .center = v(4.5 * side, 14, 0), .radius = 1.35, .height = 6.2, .segments = 24, .material = .plain } },
    };
}

// The visual mesh lives after the collision mesh in the same pool, so
// neither bullets nor movement ever see the bevels or the city.
pub const Surface = struct {
    vertices: []const geom.Vertex,
    indices: []const u32,
    light: []const f32,
    /// The drawn vertices and indices of each of the map's pieces.
    pieces: [limits.MAX_MAP_PIECES]geom.Piece = undefined,
    piece_count: u32 = 0,
    /// How many of the vertices are the roof, room for additions included.
    /// The city comes after them.
    roof_count: u32 = 0,
};

/// How many of a drawn map's vertices are the map as built. Room for
/// additions comes after them.
fn builtCount(pieces: []const geom.Piece, roof_count: u32) u32 {
    var count = roof_count;
    for (pieces) |*piece| if (piece.slot() != null) {
        count = @min(count, piece.first_vertex);
    };
    assert(count > 0);
    assert(count <= roof_count);
    return count;
}

/// Draw any rooftop `map`. Its first brush is the roof. `canvas` is scratch
/// memory, unless a `Relighter` takes it over.
pub fn finish(canvas: *surfaces.Canvas, map: *const bake.MapDesc, pool: *bake.MapPool, tree: *const accel.Bvh, ambient: *occlusion.AoPool) !Surface {
    assert(tree.tri_count * 3 == pool.map.indices.len);
    assert(map.look.outdoors());
    assert(map.sun_dir.z() < 0);
    const vertices = pool.vertices[pool.map.vertices.len..];
    const indices = pool.indices[pool.map.indices.len..];
    canvas.initInPlace(vertices, indices, &ambient.ao_values);
    var surface: Surface = .{ .vertices = &.{}, .indices = &.{}, .light = &.{} };
    surface.piece_count = try compose(canvas, &pool.carver, map, &surface.pieces);
    surface.roof_count = canvas.vertex_count;
    const built = builtCount(surface.pieces[0..surface.piece_count], surface.roof_count);
    try canvas.bakeLight(tree, .{ .sunlight = map.sun_dir.neg(), .first = 0, .count = built, .workers = limits.LIGHT_WORKERS });
    canvas.finishLight();
    city(canvas);
    ambient.count = canvas.vertex_count;
    surface.vertices = vertices[0..canvas.vertex_count];
    surface.indices = indices[0..canvas.index_count];
    surface.light = ambient.slice();
    return surface;
}

/// Sky light and packed bounce for each drawn vertex, as the shader reads
/// them.
pub fn packLight(canvas: *const surfaces.Canvas, out: [][2]f32) void {
    assert(out.len == canvas.vertex_count);
    assert(out.len <= canvas.light.len);
    for (out, canvas.light[0..out.len], canvas.vertices[0..out.len]) |*pair, open, *vertex| pair.* = .{ open, vertex.position.v[3] };
}

/// Lights the roof again for another layout. Light reaches far beyond the
/// parts that move, so every vertex of the roof is done.
pub const Relighter = struct {
    /// The canvas `finish` drew on, and what it drew.
    canvas: *surfaces.Canvas,
    pieces: [limits.MAX_MAP_PIECES]geom.Piece,
    piece_count: u32,
    roof_count: u32,
    /// The first surface of the first slot.
    slot_patch: u32,
    sunlight: Vec3,
    /// The pieces' vertices as built, one run after another.
    built: []Vec3,

    pub fn init(gpa: std.mem.Allocator, canvas: *surfaces.Canvas, surface: *const Surface, map: *const bake.MapDesc) !Relighter {
        assert(surface.piece_count > 0);
        assert(surface.vertices.ptr == canvas.vertices.ptr);
        const first = surface.pieces[0].first_vertex;
        const built = try gpa.alloc(Vec3, surface.roof_count - first);
        var slots: u32 = 0;
        for (surface.pieces[0..surface.piece_count]) |*piece| slots += @intFromBool(piece.slot() != null);
        for (built, canvas.vertices[first..surface.roof_count]) |*position, *vertex| position.* = vertex.position;
        return .{
            .canvas = canvas,
            .pieces = surface.pieces,
            .piece_count = surface.piece_count,
            .roof_count = surface.roof_count,
            .slot_patch = canvas.patch_count - slots * limits.MAX_ADDITION_PATCHES,
            .sunlight = map.sun_dir.neg(),
            .built = built,
        };
    }

    pub fn deinit(self: *Relighter, gpa: std.mem.Allocator) void {
        assert(self.built.len > 0);
        gpa.free(self.built);
        self.* = undefined;
    }

    pub const Options = struct {
        layout: *const geom.Layout,
        /// What the layout has that was never drawn before, if anything.
        added: ?*const additions.Filling,
        out: [][2]f32,
        cancelled: *const std.atomic.Value(bool),
    };

    /// `tree` must hold the map in that layout. Starts no threads, so it
    /// takes a second or two; run it away from the game.
    pub fn run(self: *Relighter, tree: *const accel.Bvh, options: *const Options) void {
        const out = options.out;
        const cancelled = options.cancelled;
        assert(self.piece_count > 0);
        assert(out.len == self.canvas.vertex_count);
        if (options.added) |new| self.redraw(new);
        self.stand(options.layout);
        // The game takes new pieces from the canvas and moves them itself.
        defer self.stand(&geom.AS_BUILT);
        self.light(tree, 0, builtCount(self.pieces[0..self.piece_count], self.roof_count), cancelled);
        for (self.pieces[0..self.piece_count]) |*piece| {
            if (piece.slot() != null) self.light(tree, piece.first_vertex, piece.vertex_count, cancelled);
        }
        if (cancelled.load(.acquire)) return;
        self.canvas.finishLight();
        packLight(self.canvas, out);
    }

    /// Put every piece where it stands in `layout`.
    fn stand(self: *Relighter, layout: *const geom.Layout) void {
        const first = self.pieces[0].first_vertex;
        assert(first + self.built.len == self.roof_count);
        assert(self.piece_count > 0);
        for (self.pieces[0..self.piece_count]) |*piece| {
            const at = piece.offsets[layout[piece.part]];
            for (self.canvas.vertices[piece.first_vertex..][0..piece.vertex_count], self.built[piece.first_vertex - first ..][0..piece.vertex_count]) |*vertex, built| {
                vertex.position = built.add(at);
            }
        }
    }

    fn light(self: *Relighter, tree: *const accel.Bvh, first: u32, count: u32, cancelled: *const std.atomic.Value(bool)) void {
        assert(first + count <= self.roof_count);
        assert(tree.tri_count > 0);
        if (count == 0) return;
        self.canvas.bakeLight(tree, .{ .sunlight = self.sunlight, .first = first, .count = count, .workers = 1, .cancelled = cancelled }) catch unreachable; // Only starting a thread can fail.
    }

    /// The drawn vertices and indices of a slot.
    pub fn slotPiece(self: *Relighter, slot: u32) *geom.Piece {
        for (self.pieces[0..self.piece_count]) |*piece| {
            if (piece.slot()) |own| if (own == slot) return piece;
        }
        unreachable; // The architect only fills slots the map has.
    }

    /// Draw an addition into its slot's room, under the floor.
    fn redraw(self: *Relighter, new: *const additions.Filling) void {
        const canvas = self.canvas;
        const piece = self.slotPiece(new.slot);
        const patch = self.slot_patch + new.slot * limits.MAX_ADDITION_PATCHES;
        canvas.clearPatches(patch);
        const before = canvas.enter(.{ .vertex = piece.first_vertex, .index = piece.first_index, .patch = patch });
        for (new.what.blocks[0..new.what.count]) |*brush| switch (brush.*) {
            .box => |b| canvas.box(b.min, b.max, @backingInt(b.material), @backingInt(b.material)),
            .wedge => |w| drawRamp(canvas, w.min, w.max, w.rising_axis, @backingInt(w.material)),
            else => unreachable, // `Addition.misfit` lets nothing else through.
        };
        const after = canvas.enter(before);
        piece.vertex_count = after.vertex - piece.first_vertex;
        piece.index_count = after.index - piece.first_index;
        assert(piece.vertex_count <= limits.MAX_ADDITION_VERTICES);
        assert(piece.index_count <= limits.MAX_ADDITION_INDICES);
        assert(after.patch - patch <= limits.MAX_ADDITION_PATCHES);
        piece.offsets = @splat(Vec3.zero);
        piece.offsets[1] = v(0, 0, new.what.rise());
        const first = self.pieces[0].first_vertex;
        for (self.built[piece.first_vertex - first ..][0..piece.vertex_count], canvas.vertices[piece.first_vertex..][0..piece.vertex_count]) |*built, *vertex| {
            built.* = vertex.position.sub(piece.offsets[1]);
        }
    }
};

/// Draw the roof as built. Returns how many pieces it has.
fn compose(canvas: *surfaces.Canvas, carver: *carve.Carver, map: *const bake.MapDesc, pieces: *[limits.MAX_MAP_PIECES]geom.Piece) !u32 {
    assert(canvas.vertex_count == 0);
    assert(map.brushes.len > 0);
    for (map.brushes, 0..) |*brush, index| try draw(canvas, carver, brush, if (index == 0) .roof else null);
    if (map.look == .skyline and map.parts.len == 0) lamps(canvas, -7.2, 7.2);
    for (map.updrafts) |*column| {
        const pad = geom.updraftPad(column);
        canvas.flat(.{ pad[0].position, pad[1].position, pad[2].position, pad[3].position }, pad[0].normal, @backingInt(bake.Material.runner));
    }
    var count: u32 = 0;
    for (map.parts, 0..) |*part, part_index| for (part.pieces) |*piece| {
        const first_vertex = canvas.vertex_count;
        const first_index = canvas.index_count;
        for (piece.brushes) |*brush| try draw(canvas, carver, brush, null);
        const offsets = bake.stateOffsets(piece);
        // Whatever slides sideways is half of the bridge.
        if (offsets[1].x() < 0) lamps(canvas, -7.2, -0.3);
        if (offsets[1].x() > 0) lamps(canvas, 0.3, 7.2);
        pieces[count] = .{
            .part = @intCast(part_index),
            .offsets = offsets,
            .first_vertex = first_vertex,
            .vertex_count = canvas.vertex_count - first_vertex,
            .first_index = first_index,
            .index_count = canvas.index_count - first_index,
        };
        count += 1;
    };
    for (0..map.additions) |slot| {
        pieces[count] = .{
            .part = @intCast(limits.MAX_MAP_PARTS + slot),
            .offsets = @splat(Vec3.zero),
            .first_vertex = canvas.vertex_count,
            .vertex_count = 0,
            .first_index = canvas.index_count,
            .index_count = 0,
        };
        canvas.reserve();
        count += 1;
    }
    return count;
}

/// Render-only materials, after the four in `bake.Material`. Everything
/// from `facade` up is `surfaces.SCENERY_MATERIAL`.
const Finish = enum(u8) { roof = 4, facade = 5, trim = 6, sky = 7, glow = 8 };

fn draw(canvas: *surfaces.Canvas, carver: *carve.Carver, brush: *const Brush, top: ?Finish) !void {
    const material: u8 = switch (brush.*) {
        inline else => |shape| @backingInt(shape.material),
    };
    assert(material < surfaces.SCENERY_MATERIAL);
    switch (brush.*) {
        .box => |b| canvas.box(b.min, b.max, material, if (top) |finish_id| @backingInt(finish_id) else material),
        .cylinder => |c| canvas.cylinder(c.center, c.radius, c.height, c.segments, material),
        .arch => |a| for (0..a.segments) |segment| {
            for (a.quads(@intCast(segment))) |quad| canvas.patch(
                .{ quad[0].position, quad[1].position, quad[2].position, quad[3].position },
                .{ quad[0].normal, quad[1].normal, quad[2].normal, quad[3].normal },
                material,
            );
        },
        .carved => |*wall| try canvas.carved(carver, wall),
        .wedge => |w| drawRamp(canvas, w.min, w.max, w.rising_axis, material),
    }
}

fn drawRamp(canvas: *surfaces.Canvas, low: Vec3, high: Vec3, rising_axis: geom.RisingAxis, material: u8) void {
    assert(material < surfaces.SCENERY_MATERIAL);
    assert(low.z() < high.z());
    const solid = geom.wedgeMesh(low, high, rising_axis);
    // Skip the first quad, which rests on the ground.
    for ([_][4]u32{ .{ 4, 5, 6, 7 }, .{ 8, 9, 10, 11 }, .{ 12, 13, 14, 12 }, .{ 15, 16, 17, 15 } }) |face| {
        var corners: [4]Vec3 = undefined;
        for (&corners, face) |*corner, index| corner.* = solid.vertices[index].position;
        canvas.flat(corners, solid.vertices[face[0]].normal, material);
    }
    // Arrows mark a way up. Steeper than this is not one.
    const run = if (rising_axis == .x or rising_axis == .minus_x) high.x() - low.x() else high.y() - low.y();
    if (high.z() - low.z() < run) for (0..limits.MAX_RAMP_ARROWS) |index| {
        const arms = geom.rampArrow(low, high, rising_axis, @intCast(index)) orelse break;
        for (arms) |arm| canvas.flat(
            .{ arm[0].position, arm[1].position, arm[2].position, arm[3].position },
            arm[0].normal,
            @backingInt(bake.Material.runner),
        );
    };
}

/// Light strips recessed between the bridge ribs, too thin to touch.
fn lamps(canvas: *surfaces.Canvas, from_x: f32, to_x: f32) void {
    assert(canvas.vertex_count > 0);
    assert(from_x < to_x);
    block(canvas, v(from_x, 6.55, 3.03), v(to_x, 6.65, 3.06), .glow, 0);
    block(canvas, v(from_x, 8.35, 3.03), v(to_x, 8.45, 3.06), .glow, 0);
}

fn city(canvas: *surfaces.Canvas) void {
    assert(limits.SKYLINE_TOWERS % 2 == 0);
    assert(canvas.index_count > 0);
    for (0..limits.SKYLINE_TOWERS) |index| tower(canvas, @intCast(index));
    // Inward faces keep the sky visible from inside the cube.
    const first = canvas.index_count;
    block(canvas, v(-1, -1, -1), v(1, 1, 1), .sky, 0);
    var triangle = first;
    while (triangle < canvas.index_count) : (triangle += 3) {
        std.mem.swap(u32, &canvas.indices[triangle], &canvas.indices[triangle + 1]);
    }
}

/// Each number picks a footprint, a height and one of four silhouettes.
fn tower(canvas: *surfaces.Canvas, number: u32) void {
    assert(number < limits.SKYLINE_TOWERS);
    var random = rng.init(0x5C1_11E + @as(u64, number));
    const inner = number % 2 == 0;
    const angle = (@as(f32, @floatFromInt(number)) + rng.next_range_f32(&random, -0.3, 0.3)) *
        (2 * std.math.pi / @as(f32, @floatFromInt(limits.SKYLINE_TOWERS)));
    const distance = if (inner) rng.next_range_f32(&random, 58, 76) else rng.next_range_f32(&random, 96, 140);
    const x = distance * @cos(angle);
    const y = distance * @sin(angle);
    const wide = rng.next_range_f32(&random, 3.5, 7.5);
    const deep = rng.next_range_f32(&random, 3.5, 7.5);
    // Mostly low near the roof, so tall towers stand out against the sky.
    const reach = rng.next_f32(&random);
    const height = if (inner) -6 + 34 * reach * reach else 8 + 52 * reach * reach;
    const base = v(x, y, -40);
    assert(height > base.z());
    switch (number % 4) {
        0 => {
            slab(canvas, base, wide, deep, height, number);
            slab(canvas, v(x + wide * 0.2, y, height), wide * 0.62, deep * 0.7, height + 9, number);
            slab(canvas, v(x + wide * 0.3, y, height + 9), wide * 0.3, deep * 0.4, height + 14, number);
        },
        1 => {
            // A round tower, faceted so window columns stay straight.
            const start = canvas.vertex_count;
            canvas.cylinder(base, wide, height + 40, 20, @backingInt(Finish.facade));
            canvas.cylinder(v(x, y, height), wide * 1.05, 0.7, 20, @backingInt(Finish.trim));
            canvas.cylinder(v(x, y, height + 0.7), wide * 0.55, 3, 20, @backingInt(Finish.trim));
            label(canvas, start, number);
        },
        2 => {
            // Twin blades around a recessed core.
            slab(canvas, v(x - wide * 0.55, y, -40), wide * 0.45, deep, height + 5, number);
            slab(canvas, v(x + wide * 0.55, y, -40), wide * 0.45, deep, height, number);
            slab(canvas, base, wide * 0.3, deep * 0.7, height - 3, number);
        },
        else => {
            slab(canvas, base, wide, deep, height, number);
            block(canvas, v(x - 1.8, y - 1.5, height), v(x + 1.8, y + 1.5, height + 2.6), .trim, number);
            block(canvas, v(x - 0.12, y - 0.12, height + 2.6), v(x + 0.12, y + 0.12, height + 11), .trim, number);
        },
    }
}

fn slab(canvas: *surfaces.Canvas, base: Vec3, wide: f32, deep: f32, height: f32, number: u32) void {
    assert(wide > 0);
    assert(height > base.z());
    block(canvas, v(base.x() - wide, base.y() - deep, base.z()), v(base.x() + wide, base.y() + deep, height), .facade, number);
    block(canvas, v(base.x() - wide - 0.2, base.y() - deep - 0.2, height), v(base.x() + wide + 0.2, base.y() + deep + 0.2, height + 0.7), .trim, number);
}

fn block(canvas: *surfaces.Canvas, low: Vec3, high: Vec3, material: Finish, number: u32) void {
    assert(@backingInt(material) >= surfaces.SCENERY_MATERIAL);
    const solid = geom.boxMesh(low, high);
    const start = canvas.vertex_count;
    for (0..6) |face| {
        const corner = solid.vertices[face * 4 ..][0..4];
        canvas.flat(.{ corner[0].position, corner[1].position, corner[2].position, corner[3].position }, corner[0].normal, @backingInt(material));
    }
    label(canvas, start, number);
}

/// Scenery has no baked bounce, so that lane carries the tower's number.
fn label(canvas: *surfaces.Canvas, start: u32, number: u32) void {
    assert(start < canvas.vertex_count);
    assert(number < limits.SKYLINE_TOWERS);
    for (canvas.vertices[start..canvas.vertex_count]) |*vertex| vertex.position.v[3] = @floatFromInt(number);
}

test "Skyline: the visual mesh hides nothing solid and leaves the routes open" {
    // Compare the GPU mesh with collision: every rooftop vertex must sit on
    // or just inside a solid, and no shot may reach the scenery. Then walk
    // the routes a player depends on.
    const testing = std.testing;
    const pool = try testing.allocator.create(bake.MapPool);
    defer testing.allocator.destroy(pool);

    const tree = try testing.allocator.create(accel.Bvh);
    defer testing.allocator.destroy(tree);

    const ambient = try testing.allocator.create(occlusion.AoPool);
    defer testing.allocator.destroy(ambient);

    const map = try bake.bake(pool, &desc);
    geom.buildTree(tree, map);
    occlusion.initInPlace(ambient);
    const canvas = try testing.allocator.create(surfaces.Canvas);
    defer testing.allocator.destroy(canvas);
    const surface = try finish(canvas, &desc, pool, tree, ambient);
    try testing.expectEqual(map.indices.len, tree.tri_count * 3);
    try testing.expectEqual(surface.vertices.len, surface.light.len);
    for (surface.indices) |index| try testing.expect(index < surface.vertices.len);

    // Aim at triangle centres, slightly off the normal: a ray through a
    // shared edge or box corner can miss every side that meets there.
    var missing: u32 = 0;
    for (0..surface.indices.len / 3) |triangle| {
        const corner = surface.indices[triangle * 3 ..][0..3];
        const n = surface.vertices[corner[0]].normal;
        if (n.v[3] >= surfaces.SCENERY_MATERIAL) continue;
        const a = surface.vertices[corner[0]].position;
        const area = surface.vertices[corner[1]].position.sub(a).cross(surface.vertices[corner[2]].position.sub(a));
        // Triangular faces end in slivers with no area to cover.
        if (v(area.x(), area.y(), area.z()).length() < 1e-6) continue;
        const sum = a.add(surface.vertices[corner[1]].position).add(surface.vertices[corner[2]].position);
        const normal = v(n.x(), n.y(), n.z());
        const outside = v(sum.x(), sum.y(), sum.z()).scale(1.0 / 3.0).add(normal.scale(0.2));
        if (!accel.traceRay(tree, math.Ray.init(outside, normal.neg().add(v(0.0011, 0.0017, 0.0007)).normalize()), 0.3).hit) {
            if (missing < 12) std.debug.print("uncovered {d:.3} {d:.3} {d:.3} normal {d:.3} {d:.3} {d:.3}\n", .{ sum.x() / 3, sum.y() / 3, sum.z() / 3, n.x(), n.y(), n.z() });
            missing += 1;
        }
    }
    try testing.expectEqual(0, missing);

    // Open roof sees most of the sky; the floor under the bridge does not.
    var open: f32 = 0;
    var under: f32 = 1;
    for (surface.vertices, surface.light) |vertex, sky| {
        const p = vertex.position;
        if (vertex.normal.v[3] != 4) continue;
        if (@abs(p.x()) < 1 and @abs(p.y() + 8.5) < 0.5) open = @max(open, sky);
        if (@abs(p.x()) < 1 and @abs(p.y() - 7.5) < 0.5) under = @min(under, sky);
    }
    try testing.expect(open > 0.7);
    try testing.expect(under < 0.35);
    try testing.expect(!accel.traceRay(tree, math.Ray.init(v(28, 0, 4), v(1, 0, 0)), 100).hit);

    // Check the spawn sightlines and both levels of the crossing.
    for (desc.spawns, desc.spawn_yaws) |spawn, yaw| {
        const eye = v(spawn.x(), spawn.y(), 1.6);
        const hit = accel.traceRay(tree, math.Ray.init(eye, v(@cos(yaw), @sin(yaw), 0)), 10);
        try testing.expect(!hit.hit);
    }
    for ([_]f32{ 1.6, deck + 1.6 }) |height| {
        try testing.expect(!accel.traceRay(tree, math.Ray.init(v(-9, 7.5, height), v(1, 0, 0)), 18).hit);
    }
    const capsule = @import("../core/capsule.zig");
    const figure = @import("../geom/figure.zig");
    for ([_]f32{ -12.5, 12.5 }) |x| {
        var position = v(x, -6, 0.9);
        for (0..3 * limits.SIM_HZ) |_| {
            if (position.y() >= 7) break;
            const motion = v(0, 6.0 / 128.0, -18.0 / (128.0 * 128.0));
            position = capsule.moveAndSlide(position, motion, figure.PLAYER_HEIGHT, figure.PLAYER_RADIUS, tree).position;
        }
        try testing.expect(position.y() >= 7);
        try testing.expect(position.z() > deck + 0.8);
    }
}

test "Skyline: an addition is drawn where it stands" {
    // The drawn and the solid shape are made separately and moved by the
    // same offset. Compare them where they wait and once they are up.
    const testing = std.testing;
    const gpa = testing.allocator;
    const pool = try gpa.create(bake.MapPool);
    defer gpa.destroy(pool);
    const tree = try gpa.create(accel.Bvh);
    defer gpa.destroy(tree);
    const ambient = try gpa.create(occlusion.AoPool);
    defer gpa.destroy(ambient);
    const canvas = try gpa.create(surfaces.Canvas);
    defer gpa.destroy(canvas);
    const map = try bake.bake(pool, &shifting);
    geom.buildTree(tree, map);
    occlusion.initInPlace(ambient);
    const surface = try finish(canvas, &shifting, pool, tree, ambient);
    var relighter = try Relighter.init(gpa, canvas, &surface, &shifting);
    defer relighter.deinit(gpa);
    const out = try gpa.alloc([2]f32, surface.vertices.len);
    defer gpa.free(out);

    var layout = geom.AS_BUILT;
    // The light itself is not the question, and takes seconds.
    const cancelled: std.atomic.Value(bool) = .init(true);
    for (std.enums.values(additions.Shape), 0..) |shape, slot| {
        const new: additions.Filling = .{ .slot = @intCast(slot), .what = shape.at(v(3, -9, 0), .minus_y) };
        layout[limits.MAX_MAP_PARTS + slot] = 1;
        relighter.run(tree, &.{ .layout = &layout, .added = &new, .out = out, .cancelled = &cancelled });
        var solid: [additions.SLOT_VERTICES]geom.Vertex = undefined;
        new.what.write(&solid);
        const piece = relighter.slotPiece(new.slot);
        var low = [2]Vec3{ v(99, 99, 99), v(99, 99, 99) };
        var high = [2]Vec3{ low[0].neg(), low[0].neg() };
        for (&solid) |*vertex| {
            low[0] = low[0].min(vertex.position);
            high[0] = high[0].max(vertex.position);
        }
        for (canvas.vertices[piece.first_vertex..][0..piece.vertex_count]) |*vertex| {
            low[1] = low[1].min(vertex.position);
            high[1] = high[1].max(vertex.position);
        }
        try testing.expectApproxEqAbs(-new.what.rise() + new.what.top(), high[1].z(), 0.03);
        for ([_]Vec3{ high[0].sub(high[1]), low[0].sub(low[1]) }, 0..) |apart, end| {
            try testing.expect(@abs(apart.x()) < 1e-3 and @abs(apart.y()) < 1e-3);
            // Only the solid ramp has a skirt.
            if (end == 0 or shape != .ramp) try testing.expect(@abs(apart.z()) < 0.03);
        }
        try testing.expectApproxEqAbs(new.what.rise(), piece.offsets[1].z(), 1e-6);
        for (canvas.indices[piece.first_index..][0..piece.index_count]) |index| {
            try testing.expect(index >= piece.first_vertex and index < piece.first_vertex + piece.vertex_count);
        }
    }
}
