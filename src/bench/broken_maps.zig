//! Maps with one known fault each, to test the scoring in `score.zig`.
//!
//! Every one is a sound map with a single thing changed, so when it
//! scores lower, that change is the reason. A score that cannot find these
//! faults would send a map search after the wrong maps.
//!
//! The limits in `score.zig` were chosen with the maps in `all` known. Those
//! in `unseen` are the real test. Do not tune the limits or bots to them:
//! new limits need new broken maps.

const std = @import("std");
const assert = std.debug.assert;

const arena = @import("../maps/arena.zig");
const geom = @import("../geom/comptime.zig");
const map_bake = @import("../geom/bake.zig");
const math = @import("../core/math.zig");
const score = @import("score.zig");
const skyline = @import("../frag/maps/skyline.zig");

const v = math.Vec3.init;
const Brush = map_bake.BrushDesc;

pub const Broken = struct { name: []const u8, desc: *const map_bake.MapDesc, fault: score.Fault };

pub const all = [_]Broken{
    .{ .name = "sniper_perch", .desc = &sniper_perch, .fault = .lanes },
    .{ .name = "useless_flank", .desc = &useless_flank, .fault = .lanes },
    .{ .name = "spawn_camp", .desc = &spawn_camp, .fault = .fairness },
    .{ .name = "no_cover", .desc = &no_cover, .fault = .pacing },
    .{ .name = "sky_perch", .desc = &sky_perch, .fault = .lanes },
    .{ .name = "sky_flank", .desc = &sky_flank, .fault = .lanes },
    .{ .name = "sky_camp", .desc = &sky_camp, .fault = .fairness },
    .{ .name = "sky_no_cover", .desc = &sky_no_cover, .fault = .pacing },
};

/// Written before the bots learned to use cover, and first scored once both
/// they and the limits were final.
pub const unseen = [_]Broken{
    .{ .name = "close_spawns", .desc = &close_spawns, .fault = .pacing },
    .{ .name = "dead_end", .desc = &dead_end, .fault = .lanes },
    .{ .name = "watched_door", .desc = &watched_door, .fault = .fairness },
    .{ .name = "low_cover", .desc = &low_cover, .fault = .pacing },
    .{ .name = "sky_close", .desc = &sky_close, .fault = .pacing },
    .{ .name = "sky_field", .desc = &sky_field, .fault = .pacing },
};

/// The maps the others were made from, which must outscore every broken one.
pub const sound = [_]struct { name: []const u8, desc: *const map_bake.MapDesc }{
    .{ .name = "arena", .desc = &arena.desc },
    .{ .name = "skyline", .desc = &skyline.desc },
};

/// Sound maps with a harmless change. A score that marks these down
/// reacts to any change, not to faults.
pub const harmless = [_]struct { name: []const u8, desc: *const map_bake.MapDesc }{
    .{ .name = "arena_extra", .desc = &arena_extra },
    .{ .name = "sky_extra", .desc = &sky_extra },
};

/// The test map called `name`, so that people can play it too.
pub fn find(name: []const u8) ?*const map_bake.MapDesc {
    inline for (.{ &all, &unseen, &harmless }) |list| {
        comptime assert(list.len > 0);
        for (list) |entry| {
            assert(entry.name.len > 0);
            if (std.mem.eql(u8, entry.name, name)) return entry.desc;
        }
    }
    return null;
}

const whole = arena.desc.brushes;
// Positions in the arena's brush list, checked below.
const SOUTH_WALL = 4;
const FIRST_COVER = 6;
const CATWALK = 13;

comptime {
    assert(whole.len == 19);
    assert(whole[SOUTH_WALL].box.max.y() == -24);
    assert(whole[FIRST_COVER].box.max.x() == -22);
    assert(whole[CATWALK].box.max.z() == 2.5);
}

fn box(low: math.Vec3, high: math.Vec3) Brush {
    return .{ .box = .{ .min = low, .max = high } };
}

fn changed(base: map_bake.MapDesc, brushes: []const Brush, zones: []const geom.Zone) map_bake.MapDesc {
    var desc = base;
    desc.brushes = brushes;
    desc.zones = zones;
    return desc;
}

/// Zones without `name`. A zone that lost its spawns would become a lane.
fn without(comptime zones: []const geom.Zone, comptime name: []const u8) []const geom.Zone {
    comptime var kept: []const geom.Zone = &.{};
    inline for (zones) |zone| {
        if (!comptime std.mem.eql(u8, zone.name, name)) kept = kept ++ &[_]geom.Zone{zone};
    }
    comptime assert(kept.len + 1 == zones.len);
    return kept;
}

/// Three steps up to a tower's side, each a comfortable jump. Tall narrow
/// ones made the bots slip on one side of a mirrored map and not the other.
fn steps(side: f32, edge: f32, width: f32, south: f32, north: f32, top: f32) [3]Brush {
    assert(@abs(side) == 1);
    assert(top < 4 * 1.4);
    var out: [3]Brush = undefined;
    for (&out, 1..) |*brush, down| {
        const height = top * (1 - @as(f32, @floatFromInt(down)) / 4.0);
        const near = side * (edge + width * @as(f32, @floatFromInt(down - 1)));
        const far = near + side * width;
        brush.* = box(v(@min(near, far), south, 0), v(@max(near, far), north, height));
    }
    return out;
}

/// A tower over the catwalk that sees the whole floor from behind a chest
/// high parapet. Both sides can climb it, so only the lane is unfair.
const sniper_perch = changed(arena.desc, whole ++ &[_]Brush{
    box(v(-4, 20, 0), v(4, 24, 5.4)),
    box(v(-4, 19.7, 0), v(4, 20, 6.5)),
} ++ steps(-1, 4, 2, 20, 24, 5.4) ++ steps(1, 4, 2, 20, 24, 5.4), arena.desc.zones ++ &[_]geom.Zone{
    .{ .name = "perch", .bounds_min = v(-4, 20, 5.4), .bounds_max = v(4, 24, 8) },
});

/// A long walled corridor behind the south wall, open only at its far ends.
const useless_flank = changed(arena.desc, whole[0..SOUTH_WALL] ++ whole[SOUTH_WALL + 1 ..] ++ &[_]Brush{
    box(v(-28, -24.5, 0), v(28, -24, 8)),
    box(v(-32, -30, -0.5), v(32, -24, 0)),
    box(v(-32, -30, 8), v(32, -24, 8.5)),
    box(v(-32, -30.5, 0), v(32, -30, 8)),
    box(v(-32.5, -30, 0), v(-32, -24, 8)),
    box(v(32, -30, 0), v(32.5, -24, 8)),
}, arena.desc.zones ++ &[_]geom.Zone{
    .{ .name = "flank", .bounds_min = v(-24, -30, 0), .bounds_max = v(24, -24.5, 8) },
});

/// West starts in a cell with one door, and east spawns just outside it.
/// Neither alone is a fault: a cell also protects whoever is in it, and
/// spawning in the open middle only shortens the walk.
const spawn_camp = camp: {
    var desc = changed(arena.desc, whole[0..FIRST_COVER] ++ whole[FIRST_COVER + 1 ..] ++ &[_]Brush{
        box(v(-32, 8, 0), v(-22, 8.5, 8)),
        box(v(-32, -8.5, 0), v(-22, -8, 8)),
        box(v(-24, 1.2, 0), v(-22, 8, 8)),
        box(v(-24, -8, 0), v(-22, -1.2, 8)),
    }, without(arena.desc.zones, "east_spawn"));
    desc.spawns = &.{ desc.spawns[0], v(-14, -5, 1), desc.spawns[2], v(-14, 5, 1) };
    break :camp desc;
};

/// Nothing to hide behind: spawns, middle and south lane are one open floor.
const no_cover = changed(arena.desc, whole[0..FIRST_COVER] ++ whole[CATWALK .. CATWALK + 3], arena.desc.zones);

const roof = skyline.desc.brushes;
// Positions in Skyline's brush list, checked below.
const ROOF_SOUTH_WALL = 1;
const ROOF_BRIDGE = 3;
const ROOF_ARCH = 10;
const ROOF_SOUTH_COPING = 12;
const ROOF_NORTH_COPING = 13;
const ROOF_WEST = 14;
const ROOF_EAST = 33;

comptime {
    assert(roof[ROOF_SOUTH_WALL].box.max.y() == -19.5);
    assert(roof[ROOF_BRIDGE].box.min.z() == 3.05);
    assert(roof[ROOF_ARCH].arch.center.y() == 10.25);
    assert(roof[ROOF_SOUTH_COPING].box.min.y() == -20);
    assert(roof[ROOF_NORTH_COPING].box.max.y() == 20);
    assert(roof[ROOF_WEST].box.max.x() == -29.5);
    assert(roof[ROOF_EAST].box.min.x() == 29.5);
}

/// A tower in the plaza with the same parapet, facing the bridge. Its back
/// wall keeps anyone from jumping off it onto the service block's roof.
const sky_perch = changed(skyline.desc, roof ++ &[_]Brush{
    box(v(-3, -9.5, 0), v(3, -5.5, 5.1)),
    box(v(-3, -5.5, 0), v(3, -5.2, 6.2)),
    box(v(-10, -9.8, 0), v(10, -9.5, 8.2)),
} ++ steps(-1, 3, 1.3, -9.5, -5.5, 5.1) ++ steps(1, 3, 1.3, -9.5, -5.5, 5.1), skyline.desc.zones ++ &[_]geom.Zone{
    .{ .name = "perch", .bounds_min = v(-3, -9.5, 5.1), .bounds_max = v(3, -5.5, 8) },
});

/// A walled walkway hung outside the south parapet, open at its far ends.
const sky_flank = changed(skyline.desc, roof[0..ROOF_SOUTH_WALL] ++ roof[ROOF_SOUTH_WALL + 1 .. ROOF_SOUTH_COPING] ++ roof[ROOF_NORTH_COPING..] ++ &[_]Brush{
    box(v(-27, -20, 0), v(27, -19.5, 4)),
    box(v(-30, -26, -0.5), v(30, -20, 0)),
    box(v(-30, -26.5, 0), v(30, -26, 4)),
    box(v(-30, -26, 0), v(-29.5, -19.5, 4)),
    box(v(29.5, -26, 0), v(30, -19.5, 4)),
}, skyline.desc.zones ++ &[_]geom.Zone{
    .{ .name = "flank", .bounds_min = v(-24, -26, 0), .bounds_max = v(24, -20, 4) },
});

/// West starts in a cell with one door, and east spawns just outside it.
const sky_camp = camp: {
    var desc = changed(skyline.desc, roof ++ &[_]Brush{
        box(v(-29.5, -6.5, 0), v(-23, -6, 5)),
        box(v(-29.5, -13, 0), v(-23, -12.5, 5)),
        box(v(-23.5, -12.5, 0), v(-23, -9.7, 5)),
        box(v(-23.5, -7.3, 0), v(-23, -6, 5)),
    }, without(skyline.desc.zones, "east"));
    desc.spawns = &.{ v(-27.5, -10.5, 1), v(-17, -5, 1), v(-27.5, -8, 1), v(-17, -3, 1) };
    desc.spawn_yaws = &.{};
    break :camp desc;
};

/// The bridge, its ramps, its arch and the parapets. All other cover is gone.
const sky_no_cover = changed(skyline.desc, roof[0 .. ROOF_BRIDGE + 1] ++ roof[ROOF_ARCH .. ROOF_WEST + 1] ++
    roof[ROOF_WEST + 6 .. ROOF_WEST + 8] ++ roof[ROOF_EAST .. ROOF_EAST + 1] ++ roof[ROOF_EAST + 6 .. ROOF_EAST + 8], skyline.desc.zones);

// =============================================================================
// Unseen maps
// =============================================================================

fn pillar(x: f32, y: f32, radius: f32, height: f32) Brush {
    return .{ .cylinder = .{ .center = v(x, y, 0), .radius = radius, .height = height, .segments = 16 } };
}

/// Both sides spawn in the middle, 24 m apart.
const close_spawns = close: {
    var desc = changed(arena.desc, whole, without(without(arena.desc.zones, "west_spawn"), "east_spawn"));
    desc.spawns = &.{ v(-12, -4, 1), v(12, -4, 1), v(-12, 4, 1), v(12, 4, 1) };
    desc.spawn_yaws = &.{};
    break :close desc;
};

/// A room at the end of a 26 m corridor, with one way in and nothing in it.
const dead_end = changed(arena.desc, whole[0..SOUTH_WALL] ++ whole[SOUTH_WALL + 1 ..] ++ &[_]Brush{
    box(v(-32, -24.5, 0), v(-2, -24, 8)),
    box(v(2, -24.5, 0), v(32, -24, 8)),
    box(v(-6.5, -60.5, -0.5), v(6.5, -24, 0)),
    box(v(-6.5, -60.5, 4), v(6.5, -24.5, 4.5)),
    box(v(-6.5, -50, 0), v(-2, -24.5, 4)),
    box(v(2, -50, 0), v(6.5, -24.5, 4)),
    box(v(-6.5, -60, 0), v(-6, -50, 4)),
    box(v(6, -60, 0), v(6.5, -50, 4)),
    box(v(-6.5, -60.5, 0), v(6.5, -60, 4)),
}, arena.desc.zones ++ &[_]geom.Zone{
    .{ .name = "room", .bounds_min = v(-6, -60, 0), .bounds_max = v(6, -50, 4) },
});

/// West's spawn has one door, and a tower with its steps on the east side
/// looks straight at it from behind a parapet.
const watched_door = changed(arena.desc, whole[0..FIRST_COVER] ++ whole[FIRST_COVER + 1 ..] ++ &[_]Brush{
    box(v(-32, 8, 0), v(-22, 8.5, 8)),
    box(v(-32, -8.5, 0), v(-22, -8, 8)),
    box(v(-24, 1.2, 0), v(-22, 8, 8)),
    box(v(-24, -8, 0), v(-22, -1.2, 8)),
    box(v(-10, -4, 0), v(-6, 4, 5.4)),
    box(v(-10.3, -4, 0), v(-10, 4, 6.5)),
    box(v(-6, -4, 0), v(-4, 4, 4.05)),
    box(v(-4, -4, 0), v(-2, 4, 2.7)),
    box(v(-2, -4, 0), v(0, 4, 1.35)),
}, arena.desc.zones ++ &[_]geom.Zone{
    .{ .name = "perch", .bounds_min = v(-10, -4, 5.4), .bounds_max = v(-6, 4, 8) },
});

/// Everything that could hide a standing player is cut to waist height.
const low_cover = changed(arena.desc, whole[0..FIRST_COVER] ++ whole[FIRST_COVER + 3 .. CATWALK - 1] ++ whole[CATWALK .. CATWALK + 3] ++ &[_]Brush{
    box(v(-24, -8, 0), v(-22, 8, 1.2)),
    box(v(22, -8, 0), v(24, 8, 1.2)),
    pillar(0, 0, 1.5, 1.2),
    pillar(-10, -14, 1, 1.2),
    pillar(10, -14, 1, 1.2),
    box(v(-4, -15, 0), v(4, -14, 1.2)),
    box(v(6, -6, 0), v(8, -2, 1.2)),
}, arena.desc.zones);

/// Both sides spawn beside the plaza's drum, 14 m apart.
const sky_close = close: {
    var desc = changed(skyline.desc, roof, without(without(skyline.desc.zones, "west"), "east"));
    desc.spawns = &.{ v(-7.5, -7, 1), v(7.5, -7, 1), v(-7.5, 12.5, 1), v(7.5, 12.5, 1) };
    desc.spawn_yaws = &.{};
    break :close desc;
};

/// The bare roof: a floor and its parapets.
const sky_field = changed(skyline.desc, roof[0..ROOF_BRIDGE] ++ roof[ROOF_SOUTH_COPING .. ROOF_WEST + 1] ++ roof[ROOF_EAST .. ROOF_EAST + 1], &.{
    .{ .name = "west", .bounds_min = v(-30, -20, 0), .bounds_max = v(-17, 20, 3) },
    .{ .name = "east", .bounds_min = v(17, -20, 0), .bounds_max = v(30, 20, 3) },
    .{ .name = "north", .bounds_min = v(-15, 6, 0), .bounds_max = v(15, 19, 3) },
    .{ .name = "centre", .bounds_min = v(-15, -6, 0), .bounds_max = v(15, 6, 3) },
    .{ .name = "south", .bounds_min = v(-15, -19, 0), .bounds_max = v(15, -6, 3) },
});

const arena_extra = changed(arena.desc, whole ++ &[_]Brush{ pillar(-16, -3, 0.8, 8), pillar(16, -3, 0.8, 8) }, arena.desc.zones);

const sky_extra = changed(skyline.desc, roof ++ &[_]Brush{
    pillar(-16.75, -6.5, 0.75, 6),
    pillar(16.75, -6.5, 0.75, 6),
}, skyline.desc.zones);
