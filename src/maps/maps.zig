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
const arena = @import("arena.zig");
const skyline = @import("skyline.zig");

/// The shape every map producer feeds into. An alias today
/// (`geom.BakedMap`); kept as its own name so future producers can
/// grow map-level fields (e.g. a generator seed for §6.6's wire
/// identity) without every call site importing `geom` directly.
pub const Map = geom.BakedMap;

/// The live map for this process. Starts at the comptime bake of the default
/// arena so unit tests and tools have a map with zero setup; the engine
/// replaces it exactly once at init with its startup bake (`activate`).
pub var active: *const Map = &arena.map;

/// Description the engine bakes at init. One place to change when the
/// map comes from a CLI flag, a file, or the handshake.
pub const default_desc: *const map_bake.MapDesc = &arena.desc;

/// The built-in maps, default first.
pub const named = [_]struct { name: []const u8, desc: *const map_bake.MapDesc }{
    .{ .name = "arena", .desc = default_desc },
    .{ .name = "skyline", .desc = &skyline.desc },
    .{ .name = "skyline_shifting", .desc = &skyline.shifting },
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
