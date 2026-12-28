//! The map indirection point.
//!
//! Every one of the ~15 sites that used to `@import("maps/box_map.zig")`
//! directly should instead `@import("maps/maps.zig")` and read
//! `maps.active.*`. That single indirection is what makes every later
//! producer (frozen test fixture, seeded generator, data file,
//! LLM-emitted brushes — see the doc's §6 table) a small diff instead
//! of a repeat of this file's own migration.
//!
//! `active` defaults to a comptime bake and is replaced once at init.
//! The hard line: the level bakes once
//! and is immutable for the lifetime of the match — nothing downstream
//! may reassign `active` mid-match. When a later step (§7 step 4+)
//! makes the live map init-time-selected (CLI seed, embedded data, a
//! network handshake), this is the only file that changes; every
//! consumer already reads through the pointer.

const std = @import("std");
const assert = std.debug.assert;

const geom = @import("../geom/comptime.zig");
const map_bake = @import("../geom/bake.zig");
const aerie = @import("aerie.zig");
const arena = @import("arena.zig");
const hog_field = @import("hog_field.zig");
const lift_yard = @import("lift_yard.zig");
const skyline = @import("skyline.zig");

/// The shape every map producer feeds into. An alias today
/// (`geom.BakedMap`); kept as its own name so future producers can
/// grow map-level fields (e.g. a generator seed for §6.6's wire
/// identity) without every call site importing `geom` directly.
pub const Map = geom.BakedMap;

/// The live map for this process. Starts at the comptime bake of the old
/// arena, which nobody plays any more, so unit tests and the soaks have a map
/// with zero setup. The game and the server replace it exactly once at init
/// with their startup bake (`activate`).
pub var active: *const Map = &arena.map;

/// The map played when nobody names one.
pub const default_desc: *const map_bake.MapDesc = &skyline.desc;

/// The built-in maps, default first.
pub const named = [_]struct { name: []const u8, desc: *const map_bake.MapDesc }{
    .{ .name = "skyline", .desc = default_desc },
    .{ .name = "skyline_shifting", .desc = &skyline.shifting },
    .{ .name = "aerie", .desc = &aerie.desc },
    .{ .name = "lift_yard", .desc = &lift_yard.desc },
    .{ .name = "hog_field", .desc = &hog_field.desc },
};

/// The built-in map called `name`.
pub fn find(name: []const u8) ?*const map_bake.MapDesc {
    comptime assert(named[0].desc == default_desc);
    for (named) |entry| {
        assert(entry.name.len > 0);
        if (std.mem.eql(u8, entry.name, name)) return entry.desc;
    }
    return null;
}

/// Whether teams can play `desc`: its spawns alternate between two ends.
/// Generated maps are laid out like Skyline.
pub fn hasTwoEnds(desc: *const map_bake.MapDesc) bool {
    assert(desc.spawns.len > 0);
    return desc == &skyline.desc or desc == &skyline.shifting or desc.look == .rooftop;
}

/// Whether `desc` is a hunt: the bots are boars, the first spawn is the
/// hunter's and the rest are theirs.
pub fn isHunt(desc: *const map_bake.MapDesc) bool {
    assert(desc.spawns.len > 0);
    if (desc.look != .field) return false;
    assert(desc.spawns.len > 1);
    return true;
}

/// The same number on two machines means that people collide with the same
/// walls, start in the same places, rise in the same lifts and fall to the
/// same death. Floats are hashed bit by bit, since any difference counts.
pub fn fingerprint(map: *const Map) u64 {
    assert(map.vertices.len > 0);
    assert(map.spawns.len > 0);
    var hash = std.hash.XxHash3.init(0);
    hash.update(std.mem.sliceAsBytes(map.vertices));
    hash.update(std.mem.sliceAsBytes(map.indices));
    for (map.spawns) |spawn| hashPoint(&hash, spawn);
    for (map.spawn_yaws) |yaw| hash.update(std.mem.asBytes(&yaw));
    for (map.updrafts) |*lift| {
        hashPoint(&hash, lift.min);
        hashPoint(&hash, lift.max);
    }
    const deadly = map.death_below orelse -std.math.inf(f32);
    hash.update(std.mem.asBytes(&deadly));
    return hash.final();
}

/// Lane by lane, because a `Vec3` has a fourth that means nothing.
fn hashPoint(hash: *std.hash.XxHash3, point: @import("../core/math.zig").Vec3) void {
    assert(point.isFinite());
    const lanes = [3]f32{ point.x(), point.y(), point.z() };
    comptime assert(@sizeOf(@TypeOf(lanes)) == 12);
    hash.update(std.mem.asBytes(&lanes));
}

var activated: bool = false;

/// Install the startup-baked map. Called once, at init, before the
/// first frame; the hard line (the level is frozen
/// for the match) is enforced here rather than by convention.
pub fn activate(map: *const Map) void {
    assert(!activated);
    assert(map.vertices.len > 0);
    active = map;
    activated = true;
}
