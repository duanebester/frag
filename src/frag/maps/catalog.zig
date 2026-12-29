//! The maps that come with frag.

const std = @import("std");
const assert = std.debug.assert;

const aerie = @import("aerie.zig");
const lift_yard = @import("lift_yard.zig");
const map_bake = @import("../../geom/bake.zig");
const skyline = @import("skyline.zig");

/// The map played when nobody names one.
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
