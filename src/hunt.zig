//! Entry point for the hog hunt, a game of its own on frag's engine. What
//! makes it one is in `hunt/hunt.zig`.

const std = @import("std");
const assert = std.debug.assert;

const engine = @import("engine.zig");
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

    // On an iPhone the player chooses, unless whoever started the app has.
    const asks = engine.on_phone and args.len <= 1;
    var guest = net_config;
    if (asks) {
        net_config = try net_cli.parseArgs(&.{ "fraghunt", "--server" });
        _ = try fill(&net_config);
        guest = try net_cli.parseArgs(&.{ "fraghunt", "--client", "127.0.0.1:1" });
        _ = try fill(&guest);
    }

    const hunt = try init.arena.allocator().create(hunts.Hunt);
    const home = init.environ_map.get("HOME") orelse "";
    const memory: memories.Memory = if (home.len > 0) try memories.load(init.io, init.gpa, init.arena.allocator(), home) else .{};
    hunt.initInPlace(adviser, &memory, if (home.len > 0) .{ .io = init.io, .home = home } else null, net_config.mode != .offline);
    defer hunt.deinit();
    hunt.startOn(net_config.level orelse 1);
    const game = hunt.game();
    return launch.run(init, &.{
        .net_config = net_config,
        .map = &hunt.round.level.desc,
        .guns = &.{ "honey_badger", "fix", "pistol" },
        .game = &game,
        .lobby = if (asks) .{ .title = "HOG HUNT", .guest = guest } else null,
    });
}

/// What a hunt is announced as on the local network. An iPhone app has to name
/// it in its Info.plist too (`build/ios.zig`).
const SERVICE = "_hoghunt._udp";
/// Stands for the map in the handshake. Fields change during a hunt, so the
/// news says which one is played, and a guest checks it (`hunt/round.zig`).
const FIELD_ID: u64 = 0x4846_4945_4C44_0001;

/// Little stays on the glass. A jump gets the hunter out of a hog's way, and a
/// reload before the next charge saves him from an empty gun during it. A tap
/// on the phone switches the goggles or the gun (`game/motion.zig`).
const PHONE: touches.Kit = .{
    .motion = true,
    .vibrates = true,
    // 20 cm at 20 m. A scripted hunter with unsteady hands then lands 36 shots
    // in a hundred instead of 26. Twice as much help makes it 50.
    .aim_help_rad = 0.01,
    .buttons = .initMany(&.{ .fire, .zoom, .jump, .reload, .stats, .settings }),
};

/// A hog that was shot stays dead, and the herd needs three losses to learn
/// to charge. With all it can have, five are left to do it.
const HOGS_DEFAULT: u32 = limits.MAX_HOGS;

/// Settle what a hunt needs in each mode. A client has no herd of its own.
/// Returns where the herd's language model listens, if it has one. The engine
/// must not see it, or it would lead a team of people with it.
fn fill(net_config: *net_cli.Config) !?socket.Endpoint {
    if (net_config.map != null) return error.HuntElsewhere;
    if (net_config.level) |level| if (level > limits.ZOMBIE_LEVEL) return error.NoSuchLevel;
    const adviser = net_config.adviser;
    // `--adviser` turns the director on as well.
    if (adviser != null) net_config.director = false;
    net_config.adviser = null;
    // Hogs take no sides, and the herd needs no director of its own.
    if (net_config.director or net_config.teammate_count > 0) return error.HuntWithTeams;
    if (net_config.bot_count > limits.MAX_HOGS) return error.TooManyHogs;
    if (net_config.mode != .client and !net_config.bots_explicit) net_config.bot_count = HOGS_DEFAULT;
    if (net_config.mode != .offline) {
        net_config.map_card.id = FIELD_ID;
        net_config.map_card.setName("hog_field");
    }
    if (net_config.mode == .server) {
        if (net_config.bot_count == 0) return error.HuntWithoutHogs;
        net_config.beast_slots = limits.MAX_HOGS;
        net_config.service = SERVICE;
    }
    net_config.phone = PHONE;
    assert(net_config.bot_count <= limits.MAX_HOGS);
    assert(net_config.phone.motion);
    return adviser;
}

fn printUsage(err: anyerror) void {
    std.debug.print(
        "error: {s}\nusage: fraghunt [--server [PORT] | --client HOST:PORT] [--bots N] [--level N] [--adviser HOST:PORT] [--gun NAME] [--look NAME] [--screen N] [--windowed] [--no-sync]\n" ++
            "  Hunt hogs in a wheat field by day, at dusk and at night. N switches between\n" ++
            "  your eyes, a flashlight, night vision and a thermal sight, and Q between your two guns.\n" ++
            "  A comma opens the settings, where you choose those guns\n" ++
            "  and a suppressor, which scares fewer hogs.\n" ++
            "  Hogs wreck what stands in the lanes, and win with five of the eight. The\n" ++
            "  herd learns from every hog you shoot: it hides behind the bales, raids and\n" ++
            "  charges. It remembers, and every level is a new field. To make it forget,\n" ++
            "  delete ~/Library/Application Support/frag/herd.zon.\n" ++
            "  --server      let others on this network join, on an iPhone from its start screen\n" ++
            "  --client HOST:PORT  join a hunt at that address\n" ++
            "  --bots N      N hogs, up to {d} (default {d})\n" ++
            "  --level N     start on level N, up to {d}; the settings have it too\n" ++
            "  --adviser HOST:PORT  let a local language model lead the herd (llama-server)\n" ++
            "  --gun NAME    hold another gun: battle_rifle, carbine, honey_badger, fix, pistol or your own .zon file\n" ++
            "  --look NAME   start in another look: tron, noir, sumi or your own .metal file; L switches\n" ++
            "  --screen N    open on that screen; 1 has the menu bar\n" ++
            "  --no-sync     two frames per refresh, shown at once; may tear; Y switches\n",
        .{ @errorName(err), limits.MAX_HOGS, HOGS_DEFAULT, limits.ZOMBIE_LEVEL },
    );
}

test "hunt: a herd unless told otherwise or a guest, and never elsewhere or in teams" {
    const testing = std.testing;
    var plain = try net_cli.parseArgs(&.{"fraghunt"});
    try testing.expectEqual(null, try fill(&plain));
    try testing.expectEqual(HOGS_DEFAULT, plain.bot_count);
    var empty = try net_cli.parseArgs(&.{ "fraghunt", "--bots", "0" });
    _ = try fill(&empty);
    try testing.expectEqual(0, empty.bot_count);
    var led = try net_cli.parseArgs(&.{ "fraghunt", "--adviser", "127.0.0.1:8001" });
    try testing.expectEqual(8001, (try fill(&led)).?.host_port);
    try testing.expect(!led.director);
    var host = try net_cli.parseArgs(&.{ "fraghunt", "--server" });
    _ = try fill(&host);
    try testing.expectEqual(HOGS_DEFAULT, host.bot_count);
    try testing.expectEqual(limits.MAX_HOGS, host.beast_slots);
    var guest = try net_cli.parseArgs(&.{ "fraghunt", "--client", "10.0.0.2:24816" });
    _ = try fill(&guest);
    try testing.expectEqual(0, guest.bot_count);
    // Or the host would turn the guest away.
    try testing.expectEqual(host.map_card.id, guest.map_card.id);
    var late = try net_cli.parseArgs(&.{ "fraghunt", "--level", "12" });
    _ = try fill(&late);
    try testing.expectEqual(12, late.level);
    for ([_][]const u8{ "0", "x" }) |bad| try testing.expectError(error.BadLevel, net_cli.parseArgs(&.{ "fraghunt", "--level", bad }));
    try testing.expectError(error.ConflictingModes, net_cli.parseArgs(&.{ "fraghunt", "--level", "4", "--client", "10.0.0.2:24816" }));
    const Case = struct { args: []const []const u8, wanted: anyerror };
    for ([_]Case{
        .{ .args = &.{ "fraghunt", "--server", "--bots", "0" }, .wanted = error.HuntWithoutHogs },
        .{ .args = &.{ "fraghunt", "--map", "aerie" }, .wanted = error.HuntElsewhere },
        .{ .args = &.{ "fraghunt", "--director" }, .wanted = error.HuntWithTeams },
        .{ .args = &.{ "fraghunt", "--teammates", "1" }, .wanted = error.HuntWithTeams },
        .{ .args = &.{ "fraghunt", "--bots", "9" }, .wanted = error.TooManyHogs },
        .{ .args = &.{ "fraghunt", "--level", "14" }, .wanted = error.NoSuchLevel },
    }) |case| {
        var config = try net_cli.parseArgs(case.args);
        try testing.expectError(case.wanted, fill(&config));
    }
}

// Only what no other test binary reaches; the engine's own tests run with
// frag's (`main.zig`).
comptime {
    _ = @import("platform/nearby.zig");
    _ = @import("hunt/herd.zig");
    _ = @import("hunt/counsel.zig");
    _ = @import("hunt/farm.zig");
    _ = @import("hunt/hog.zig");
    _ = @import("hunt/hog_field.zig");
    _ = @import("hunt/hunt.zig");
    _ = @import("hunt/memory.zig");
    _ = @import("hunt/news.zig");
    _ = @import("hunt/orders.zig");
    _ = @import("hunt/plan.zig");
    _ = @import("hunt/recording_test.zig");
    _ = @import("hunt/round.zig");
    _ = @import("hunt/rules.zig");
    _ = @import("hunt/terrain.zig");
    _ = @import("hunt/together_test.zig");
    _ = @import("hunt/words.zig");
}
