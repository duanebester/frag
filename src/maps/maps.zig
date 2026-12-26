//! The map indirection point (docs/MILESTONE_MAPS.md §6.1).
//!
//! Every one of the ~15 sites that used to `@import("maps/box_map.zig")`
//! directly should instead `@import("maps/maps.zig")` and read
//! `maps.active.*`. That single indirection is what makes every later
//! producer (frozen test fixture, seeded generator, data file,
//! LLM-emitted brushes — see the doc's §6 table) a small diff instead
//! of a repeat of this file's own migration.
//!
//! `active` defaults to a comptime bake and is replaced once at init.
//! docs/MILESTONE_MAPS.md §3 ("the hard line"): the level bakes once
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

/// The map played when nobody names one. Online play always uses it, because
/// the handshake does not say which map the server runs.
pub const default_desc: *const map_bake.MapDesc = &skyline.desc;

/// The built-in maps, default first.
pub const named = [_]struct { name: []const u8, desc: *const map_bake.MapDesc }{
    .{ .name = "skyline", .desc = default_desc },
    .{ .name = "skyline_shifting", .desc = &skyline.shifting },
    .{ .name = "aerie", .desc = &aerie.desc },
    .{ .name = "lift_yard", .desc = &lift_yard.desc },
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

var activated: bool = false;

/// Install the startup-baked map. Called once, at init, before the
/// first frame; MILESTONE_MAPS.md §3's hard line (the level is frozen
/// for the match) is enforced here rather than by convention.
pub fn activate(map: *const Map) void {
    assert(!activated);
    assert(map.vertices.len > 0);
    active = map;
    activated = true;
}
