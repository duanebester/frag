//! Turns the name after `--map` into a map, for the game and the server.

const std = @import("std");
const assert = std.debug.assert;

const broken_maps = @import("../bench/broken_maps.zig");
const clock = @import("../platform/clock.zig");
const drafts = @import("ai/drafts.zig");
const map_bake = @import("../geom/bake.zig");
const catalog = @import("maps/catalog.zig");

pub const Choice = struct {
    /// Finds the same map on another machine: never `random`, but the number
    /// that came out.
    name: []const u8,
    desc: *const map_bake.MapDesc,
};

/// The map called `wanted`, or the default one. Prints the names there are
/// before it fails. What it makes lives as long as the process, so call it
/// before the allocator is sealed.
pub fn choose(gpa: std.mem.Allocator, init_arena: std.mem.Allocator, wanted: ?[]const u8) !Choice {
    comptime assert(catalog.named.len > 0);
    const name = wanted orelse return .{ .name = catalog.named[0].name, .desc = catalog.default_desc };
    if (find(name)) |desc| return .{ .name = name, .desc = desc };
    if (name.len > 0) {
        clock.init();
        if (try drafts.fromName(gpa, name)) |draft| {
            assert(draft.desc.look == .rooftop);
            return .{ .name = try std.fmt.allocPrint(init_arena, "{d}", .{draft.plan.seed}), .desc = &draft.desc };
        }
    }
    printNames(name);
    return error.UnknownMap;
}

/// The scoring's broken maps count too: only a person can tell whether some
/// of them really are broken.
fn find(name: []const u8) ?*const map_bake.MapDesc {
    const found = catalog.find(name) orelse broken_maps.find(name) orelse return null;
    assert(found.brushes.len > 0);
    return found;
}

fn printNames(unknown: []const u8) void {
    assert(find(unknown) == null);
    std.debug.print("error: no map named {s}\nmaps: random, any number (a seed),", .{unknown});
    inline for (.{ &catalog.named, &broken_maps.all, &broken_maps.unseen, &broken_maps.harmless }) |list| {
        for (list) |entry| std.debug.print(" {s}", .{entry.name});
    }
    std.debug.print("\n", .{});
}

test "every map's name fits on a server's card" {
    const card = @import("../net/map_card.zig");
    inline for (.{ &catalog.named, &broken_maps.all, &broken_maps.unseen, &broken_maps.harmless }) |list| {
        for (list) |entry| {
            var shown: card.MapCard = .{};
            shown.setName(entry.name);
            var wire: [card.CARD_BYTES]u8 = undefined;
            card.encode(&shown, &wire);
            try std.testing.expectEqualStrings(entry.name, card.decode(&wire).?.text());
            try std.testing.expect(find(entry.name) != null);
        }
    }
}
