//! Entry point for the boar hunt, a game of its own on frag's engine. What
//! makes it one is in `hunt/hunt.zig`.

const std = @import("std");
const assert = std.debug.assert;

const hog_field = @import("hunt/hog_field.zig");
const hunts = @import("hunt/hunt.zig");
const launch = @import("launch.zig");
const limits = @import("limits.zig");
const net_cli = @import("net/cli.zig");
const touches = @import("game/touch.zig");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var net_config = net_cli.parseArgs(args) catch |err| {
        printUsage(err);
        return err;
    };
    fill(&net_config) catch |err| {
        printUsage(err);
        return err;
    };

    const hunt = try init.arena.allocator().create(hunts.Hunt);
    hunt.initInPlace();
    const game = hunt.game();
    return launch.run(init, &.{ .net_config = net_config, .map = &hog_field.desc, .gun = "honey_badger", .spare_gun = "fix", .game = &game });
}

/// A hunt starts with one boar, and is offline only: clients would draw and
/// hit people instead of boars.
fn fill(net_config: *net_cli.Config) !void {
    if (net_config.mode != .offline) return error.HuntOnline;
    if (net_config.map != null) return error.HuntElsewhere;
    // Boars take no orders and no sides.
    if (net_config.director or net_config.teammate_count > 0) return error.HuntWithTeams;
    if (net_config.bot_count > limits.MAX_HOGS) return error.TooManyBoars;
    if (!net_config.bots_explicit) net_config.bot_count = 1;
    net_config.phone = touches.HUNT;
    assert(net_config.bot_count <= limits.MAX_HOGS);
    assert(net_config.phone.motion);
}

fn printUsage(err: anyerror) void {
    std.debug.print(
        "error: {s}\nusage: fraghunt [--bots N] [--gun NAME] [--look NAME] [--screen N] [--windowed] [--no-sync]\n" ++
            "  Hunt boars in a wheat field from dusk into the night. N switches between\n" ++
            "  your eyes, night vision and a thermal sight, and Q between your two guns.\n" ++
            "  --bots N      N boars, up to {d} (default 1)\n" ++
            "  --gun NAME    hold another gun: battle_rifle, carbine, honey_badger, fix or your own .zon file\n" ++
            "  --look NAME   start in another look: tron, noir or your own .metal file; L switches\n" ++
            "  --screen N    open on that screen; 1 has the menu bar\n" ++
            "  --no-sync     two frames per refresh, shown at once; may tear; Y switches\n",
        .{ @errorName(err), limits.MAX_HOGS },
    );
}

test "hunt: one boar unless told otherwise, and never online, elsewhere or in teams" {
    const testing = std.testing;
    var plain = try net_cli.parseArgs(&.{"fraghunt"});
    try fill(&plain);
    try testing.expectEqual(1, plain.bot_count);
    var empty = try net_cli.parseArgs(&.{ "fraghunt", "--bots", "0" });
    try fill(&empty);
    try testing.expectEqual(0, empty.bot_count);
    const Case = struct { args: []const []const u8, wanted: anyerror };
    for ([_]Case{
        .{ .args = &.{ "fraghunt", "--server" }, .wanted = error.HuntOnline },
        .{ .args = &.{ "fraghunt", "--map", "aerie" }, .wanted = error.HuntElsewhere },
        .{ .args = &.{ "fraghunt", "--teammates", "1" }, .wanted = error.HuntWithTeams },
        .{ .args = &.{ "fraghunt", "--bots", "9" }, .wanted = error.TooManyBoars },
    }) |case| {
        var config = try net_cli.parseArgs(case.args);
        try testing.expectError(case.wanted, fill(&config));
    }
}

// Only what no other test binary reaches; the engine's own tests run with
// frag's (`main.zig`).
comptime {
    _ = @import("hunt/boar.zig");
    _ = @import("hunt/hog.zig");
    _ = @import("hunt/hog_field.zig");
    _ = @import("hunt/hunt.zig");
    _ = @import("hunt/rules.zig");
}
