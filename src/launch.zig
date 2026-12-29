//! Everything between a game's own `main` and its first frame, which is the
//! same for every game: the gun, the look, the saved settings, the engine and
//! the allocator that nothing may use once the engine runs.

const std = @import("std");
const assert = std.debug.assert;

const arena = @import("core/arena.zig");
const engine = @import("engine.zig");
const gameplay = @import("engine/game.zig");
const guns = @import("guns/guns.zig");
const limits = @import("limits.zig");
const looks = @import("gfx/look.zig");
const map_bake = @import("geom/bake.zig");
const net_cli = @import("net/cli.zig");
const rifle = @import("geom/rifle.zig");
const settings = @import("game/settings.zig");
const socket = @import("platform/socket.zig");

/// What a game's `main` settles.
pub const Plan = struct {
    net_config: net_cli.Config,
    map: *const map_bake.MapDesc,
    /// Held unless the command line names another.
    gun: []const u8,
    /// The one Q changes to, in a game that gives the player two. It must be
    /// of another kind than `gun`.
    spare_gun: ?[]const u8 = null,
    game: *const gameplay.Game,
    /// Asked on an iPhone before the game starts, or null.
    lobby: ?Lobby = null,
};

/// Lets the player start a game or join one nearby. `Plan.net_config` is for
/// the one who starts it.
pub const Lobby = struct {
    title: [:0]const u8,
    /// For a player who joins. The address comes from the lobby.
    guest: net_cli.Config,
};

/// Play until the player quits. Never returns on an iPhone.
pub fn run(init: std.process.Init, plan: *const Plan) !void {
    assert(plan.map.spawns.len > 0);
    assert(plan.gun.len > 0);
    const gun = try loadGun(init.io, init.gpa, init.arena.allocator(), plan.net_config.gun orelse plan.gun);
    var spare_gun: ?rifle.Gun = null;
    if (plan.spare_gun) |name| spare_gun = try loadGun(init.io, init.gpa, init.arena.allocator(), name);
    // The player asked for a gun like the spare one, so the usual one is spare.
    if (spare_gun) |spare| if (spare.kind == gun.kind) {
        spare_gun = try loadGun(init.io, init.gpa, init.arena.allocator(), plan.gun);
    };

    if (plan.net_config.look) |name| try checkLook(init.io, name);

    const home = init.environ_map.get("HOME") orelse "";
    const saved: settings.Settings = if (home.len > 0) try settings.load(init.io, init.gpa, init.arena.allocator(), home) else .{};

    // Wrap `init.gpa` in a sentinel that traps post-init allocations.
    // We don't store the sentinel inside `Engine` because the engine
    // is itself heap-allocated *through* the sentinel's allocator —
    // the wrapper has to outlive every allocation made through it,
    // and `main`'s stack is the most natural owner.
    var sentinel: arena.Sentinel = undefined;
    sentinel.initInPlace(init.gpa);
    const gpa = sentinel.allocator();

    const eng = try gpa.create(engine.Engine);
    defer gpa.destroy(eng);

    const ready: Ready = .{ .engine = eng, .sentinel = &sentinel, .io = init.io, .plan = plan, .gun = &gun, .spare_gun = if (spare_gun) |*spare| spare else null, .saved = &saved };
    // An iPhone has no window yet. UIKit calls back once it does, and this
    // stack stays underneath, because `launch` never returns.
    if (engine.on_phone) @import("platform/uikit.zig").launch(.{ .context = @constCast(&ready), .start = startOnPhone });
    try start(&ready, &plan.net_config);
    // Note: `engine.deinit` is called *after* the disarm below; we
    // can't `defer` it ahead of `sentinel.armed = false` because
    // teardown frees memory and a still-armed sentinel would abort.

    // Disarm before any teardown frees runs. Tearing the engine
    // down is the inverse of init: we *want* to free what we allocated.
    sentinel.armed = false;
    const chosen = engine.currentSettings(eng);
    engine.deinit(eng);
    if (home.len > 0 and !std.meta.eql(chosen, saved)) {
        settings.save(init.io, home, &chosen) catch |err| std.debug.print("warning: cannot save the settings: {s}\n", .{@errorName(err)});
    }
}

/// Everything that is settled before there is a window.
const Ready = struct {
    engine: *engine.Engine,
    sentinel: *arena.Sentinel,
    io: std.Io,
    plan: *const Plan,
    gun: *const rifle.Gun,
    spare_gun: ?*const rifle.Gun,
    saved: *const settings.Settings,
};

/// Build the engine and run it: on a Mac until the player quits.
fn start(ready: *const Ready, net_config: *const net_cli.Config) !void {
    assert(net_config.bot_count == 0 or net_config.mode != .client);
    try engine.initInPlace(ready.engine, ready.sentinel.allocator(), ready.io, net_config.*, ready.plan.map, ready.gun, ready.spare_gun, ready.plan.game);
    engine.useSettings(ready.engine, ready.saved);

    // From here on, any alloc/free through the sentinel aborts the process.
    // The engine's frame loop touches no allocator — `runOneFrame`
    // only walks pre-allocated pools, the AppKit autorelease pool,
    // and Metal's command-buffer pool (which is owned by Metal, not
    // by us). Phase 4 Pass 2's sim runs on the calling thread and
    // also never reaches it.
    ready.sentinel.arm();
    engine.run(ready.engine);
}

fn startOnPhone(context: *anyopaque) void {
    const ready: *const Ready = @ptrCast(@alignCast(context));
    const lobby = if (ready.plan.lobby) |*wanted| wanted else return startOrPanic(ready, &ready.plan.net_config);
    if (engine.on_phone) @import("platform/lobby.zig").open(.{ .title = lobby.title, .service = ready.plan.net_config.service.?, .context = context, .chosen = startChosen });
}

fn startChosen(context: *anyopaque, host: ?socket.Endpoint) void {
    const ready: *const Ready = @ptrCast(@alignCast(context));
    const endpoint = host orelse return startOrPanic(ready, &ready.plan.net_config);
    assert(endpoint.host_port != 0);
    var guest = ready.plan.lobby.?.guest;
    guest.connect_endpoint = endpoint;
    startOrPanic(ready, &guest);
}

fn startOrPanic(ready: *const Ready, net_config: *const net_cli.Config) void {
    start(ready, net_config) catch |err| std.debug.panic("cannot start: {s}", .{@errorName(err)});
}

/// The gun called `name`, or the one in the file `name` if it ends in
/// `.zon`. Prints what is wrong before it returns an error.
fn loadGun(io: std.Io, gpa: std.mem.Allocator, gun_arena: std.mem.Allocator, name: []const u8) !rifle.Gun {
    const source = guns.find(name) orelse source: {
        if (!std.mem.endsWith(u8, name, ".zon")) {
            std.debug.print("error: no gun named {s}\nguns: any .zon file,", .{name});
            for (guns.named) |entry| std.debug.print(" {s}", .{entry.name});
            std.debug.print("\n", .{});
            return error.UnknownGun;
        }
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, name, gun_arena, .limited(limits.MAX_GUN_FILE_BYTES)) catch |err| {
            std.debug.print("error: cannot read {s}\n", .{name});
            return err;
        };
        break :source try gun_arena.dupeSentinel(u8, bytes, 0);
    };
    assert(source.len == 0 or source[source.len] == 0);
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    var fault: guns.Fault = undefined;
    return guns.parse(gpa, gun_arena, source, &diagnostics, &fault) catch |err| {
        if (err == error.ParseZon) diagnostics.log(name);
        if (err == error.UnfitGun and fault.part == 0) std.debug.print("error: {s}: the gun {s}\n", .{ name, fault.reason });
        if (err == error.UnfitGun and fault.part > 0) std.debug.print("error: {s}: part {d} {s}\n", .{ name, fault.part, fault.reason });
        return err;
    };
}

/// Refuse a look that is neither built in nor a file. A mistake inside the
/// file is for the running game to report, where it can still be mended.
fn checkLook(io: std.Io, name: []const u8) !void {
    if (looks.find(name) != null) return;
    if (name.len == 0 or !looks.isFile(name)) {
        std.debug.print("error: no look named {s}\nlooks: any .metal file,", .{name});
        for (looks.named) |entry| std.debug.print(" {s}", .{entry.name});
        std.debug.print("\n", .{});
        return error.UnknownLook;
    }
    std.Io.Dir.cwd().access(io, name, .{}) catch |err| {
        std.debug.print("error: cannot read {s}\n", .{name});
        return err;
    };
}
