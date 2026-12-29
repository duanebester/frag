//! Entry point for the boar hunt, a game of its own on frag's engine. What
//! makes it one is in `hunt/hunt.zig`.

const std = @import("std");
const assert = std.debug.assert;

const hunts = @import("hunt/hunt.zig");
const launch = @import("launch.zig");
const limits = @import("limits.zig");
const memories = @import("hunt/memory.zig");
const net_cli = @import("net/cli.zig");
const socket = @import("platform/socket.zig");
const touches = @import("game/touch.zig");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var net_config = net_cli.parseArgs(args) catch |err| {
        printUsage(err);
        return err;
    };
    const adviser = fill(&net_config) catch |err| {
        printUsage(err);
        return err;
    };

    const hunt = try init.arena.allocator().create(hunts.Hunt);
    const home = init.environ_map.get("HOME") orelse "";
    const memory: memories.Memory = if (home.len > 0) try memories.load(init.io, init.gpa, init.arena.allocator(), home) else .{};
    hunt.initInPlace(adviser, &memory, if (home.len > 0) .{ .io = init.io, .home = home } else null);
    defer hunt.deinit();
    const game = hunt.game();
    return launch.run(init, &.{ .net_config = net_config, .map = &hunt.level.desc, .gun = "honey_badger", .spare_gun = "fix", .game = &game });
}

/// A boar that was shot stays dead, and the herd needs three losses to learn
/// to charge. With all it can have, five are left to do it.
const BOARS_DEFAULT: u32 = limits.MAX_HOGS;

/// A hunt is offline only: clients would draw and hit people instead of boars.
/// Returns where the herd's language model listens, if it has one. The engine
/// must not see it, or it would lead a team of people with it.
fn fill(net_config: *net_cli.Config) !?socket.Endpoint {
    if (net_config.mode != .offline) return error.HuntOnline;
    if (net_config.map != null) return error.HuntElsewhere;
    const adviser = net_config.adviser;
    // `--adviser` turns the director on as well.
    if (adviser != null) net_config.director = false;
    net_config.adviser = null;
    // Boars take no sides, and the herd needs no director of its own.
    if (net_config.director or net_config.teammate_count > 0) return error.HuntWithTeams;
    if (net_config.bot_count > limits.MAX_HOGS) return error.TooManyBoars;
    if (!net_config.bots_explicit) net_config.bot_count = BOARS_DEFAULT;
    net_config.phone = touches.HUNT;
    assert(net_config.bot_count <= limits.MAX_HOGS);
    assert(net_config.phone.motion);
    return adviser;
}

fn printUsage(err: anyerror) void {
    std.debug.print(
        "error: {s}\nusage: fraghunt [--bots N] [--adviser HOST:PORT] [--gun NAME] [--look NAME] [--screen N] [--windowed] [--no-sync]\n" ++
            "  Hunt boars in a wheat field from dusk into the night. N switches between\n" ++
            "  your eyes, night vision and a thermal sight, and Q between your two guns.\n" ++
            "  Boars wreck what stands in the lanes, and win with five of the eight. The\n" ++
            "  herd learns from every boar you shoot: it hides behind the bales, raids and\n" ++
            "  charges. It remembers, and every level is a new field. To make it forget,\n" ++
            "  delete ~/Library/Application Support/frag/herd.zon.\n" ++
            "  --bots N      N boars, up to {d} (default {d})\n" ++
            "  --adviser HOST:PORT  let a local language model lead the herd (llama-server)\n" ++
            "  --gun NAME    hold another gun: battle_rifle, carbine, honey_badger, fix or your own .zon file\n" ++
            "  --look NAME   start in another look: tron, noir, sumi or your own .metal file; L switches\n" ++
            "  --screen N    open on that screen; 1 has the menu bar\n" ++
            "  --no-sync     two frames per refresh, shown at once; may tear; Y switches\n",
        .{ @errorName(err), limits.MAX_HOGS, BOARS_DEFAULT },
    );
}

test "hunt: a herd unless told otherwise, and never online, elsewhere or in teams" {
    const testing = std.testing;
    var plain = try net_cli.parseArgs(&.{"fraghunt"});
    try testing.expectEqual(null, try fill(&plain));
    try testing.expectEqual(BOARS_DEFAULT, plain.bot_count);
    var empty = try net_cli.parseArgs(&.{ "fraghunt", "--bots", "0" });
    _ = try fill(&empty);
    try testing.expectEqual(0, empty.bot_count);
    var led = try net_cli.parseArgs(&.{ "fraghunt", "--adviser", "127.0.0.1:8001" });
    try testing.expectEqual(8001, (try fill(&led)).?.host_port);
    try testing.expect(!led.director);
    const Case = struct { args: []const []const u8, wanted: anyerror };
    for ([_]Case{
        .{ .args = &.{ "fraghunt", "--server" }, .wanted = error.HuntOnline },
        .{ .args = &.{ "fraghunt", "--map", "aerie" }, .wanted = error.HuntElsewhere },
        .{ .args = &.{ "fraghunt", "--director" }, .wanted = error.HuntWithTeams },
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
    _ = @import("hunt/counsel.zig");
    _ = @import("hunt/farm.zig");
    _ = @import("hunt/hog.zig");
    _ = @import("hunt/hog_field.zig");
    _ = @import("hunt/hunt.zig");
    _ = @import("hunt/memory.zig");
    _ = @import("hunt/orders.zig");
    _ = @import("hunt/plan.zig");
    _ = @import("hunt/rules.zig");
}
