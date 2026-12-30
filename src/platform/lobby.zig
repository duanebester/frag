//! What an iPhone shows before a game that people play together: a button that
//! starts a game, and one for every game that somebody near has started.
//!
//! UIKit draws it, because the engine does not run yet. It has to know which
//! of the two this is before it opens a network.

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

const limits = @import("../limits.zig");
const metal_api = @import("metal_api.zig");
const nearby = @import("nearby.zig");
const objc = @import("objc.zig");
const socket = @import("socket.zig");
const uikit = @import("uikit.zig");
const versions = @import("../core/version.zig");

comptime {
    assert(builtin.target.os.tag == .ios);
}

pub const Options = struct {
    title: [:0]const u8,
    /// The kind of game to look for, as its host announces it.
    service: [:0]const u8,
    context: *anyopaque,
    /// Called once. `host` is null to start a game here, or whose to join.
    chosen: *const fn (context: *anyopaque, host: ?socket.Endpoint) void,
};

const LOOK_EVERY_S: f64 = 0.25;
const ROW_HIGH: f64 = 50;
const ROW_GAP: f64 = 12;
const ALIGN_CENTER: c_long = 1;
const TOUCH_UP_INSIDE: c_ulong = 1 << 6;

const Lobby = struct {
    options: Options,
    search: nearby.Search,
    window: objc.Id,
    view: objc.Id,
    timer: objc.Id,
    title: objc.Id,
    start: objc.Id,
    /// Says what the search is doing, above the games.
    status: objc.Id,
    games: [limits.MAX_NEARBY_GAMES]objc.Id,
    /// What each button joins, so that a tap joins what it says.
    shown: [limits.MAX_NEARBY_GAMES]?nearby.Found,
};

var lobby: Lobby = undefined;
var is_open: bool = false;

/// Fill the scene with it. Everything here runs on the main thread.
pub fn open(options: Options) void {
    assert(!is_open);
    assert(options.title.len > 0);
    is_open = true;
    lobby.options = options;
    lobby.search.initInPlace(options.service);
    lobby.shown = @splat(null);

    const class = uikit.subclass("FragViewController", "FragLobbyController");
    objc.addMethod(class, "viewDidLayoutSubviews", @ptrCast(&laidOut), "v@:");
    objc.addMethod(class, "startTapped:", @ptrCast(&startTapped), "v@:@");
    objc.addMethod(class, "gameTapped:", @ptrCast(&gameTapped), "v@:@");
    objc.addMethod(class, "look:", @ptrCast(&look), "v@:@");
    objc.objc_registerClassPair(class);
    const controller = objc.msg0(objc.Id, class, objc.sel("new"));
    assert(controller != null);

    lobby.window = uikit.newWindow();
    lobby.view = objc.msg0(objc.Id, controller, objc.sel("view"));
    objc.msg(void, lobby.view, objc.sel("setBackgroundColor:"), .{color(0x2d3b6b)});
    lobby.title = label(options.title, 40, 0xf6bd45);
    lobby.start = button("START A GAME", controller, "startTapped:", 0xc8371f);
    lobby.status = label("LOOKING FOR GAMES ON THIS WI-FI", 14, 0xfdeecb);
    for (&lobby.games, 0..) |*game, index| {
        game.* = button("JOIN", controller, "gameTapped:", 0x2d827a);
        objc.msg(void, game.*, objc.sel("setTag:"), .{@as(c_long, @intCast(index))});
        objc.msg(void, game.*, objc.sel("setHidden:"), .{true});
    }
    objc.msg(void, lobby.window, objc.sel("setRootViewController:"), .{controller});
    objc.msg0(void, lobby.window, objc.sel("makeKeyAndVisible"));

    const no_info: objc.Id = null;
    lobby.timer = objc.msg(objc.Id, objc.cls("NSTimer"), objc.sel("scheduledTimerWithTimeInterval:target:selector:userInfo:repeats:"), .{ LOOK_EVERY_S, controller, objc.sel("look:"), no_info, true });
    assert(lobby.timer != null);
}

fn close(host: ?socket.Endpoint) void {
    // Two buttons can be let go of at once.
    if (!is_open) return;
    is_open = false;
    objc.msg0(void, lobby.timer, objc.sel("invalidate"));
    lobby.search.deinit();
    const options = lobby.options;
    options.chosen(options.context, host);
    // Not before the game's window is there, or the screen flashes black.
    objc.msg(void, lobby.window, objc.sel("setHidden:"), .{true});
}

fn startTapped(_: objc.Id, _: objc.Sel, _: objc.Id) callconv(.c) void {
    close(null);
}

fn gameTapped(_: objc.Id, _: objc.Sel, sender: objc.Id) callconv(.c) void {
    assert(sender != null);
    const index: usize = @intCast(objc.msg0(c_long, sender, objc.sel("tag")));
    assert(index < lobby.shown.len);
    const game = lobby.shown[index] orelse return;
    // Its button says who has to update.
    if (versions.fit(versions.ours, game.version) != .plays) return;
    close(game.endpoint);
}

fn look(_: objc.Id, _: objc.Sel, _: objc.Id) callconv(.c) void {
    if (!is_open) return;
    lobby.search.look();
    for (&lobby.games, &lobby.shown, 0..) |game, *shown, index| {
        shown.* = lobby.search.found(@intCast(index));
        objc.msg(void, game, objc.sel("setHidden:"), .{shown.* == null});
        const found = shown.* orelse continue;
        var words: [96]u8 = undefined;
        // The name is at most 63 bytes.
        const text = switch (versions.fit(versions.ours, found.version)) {
            .plays => std.fmt.bufPrintSentinel(&words, "JOIN {s}", .{found.name}, 0),
            .guest_is_old => std.fmt.bufPrintSentinel(&words, "UPDATE TO JOIN {s}", .{found.name}, 0),
            .host_is_old => std.fmt.bufPrintSentinel(&words, "{s} NEEDS UPDATE", .{found.name}, 0),
        } catch unreachable;
        setTitle(game, text);
        const plays = versions.fit(versions.ours, found.version) == .plays;
        objc.msg(void, game, objc.sel("setAlpha:"), .{@as(f64, if (plays) 1 else 0.5)});
    }
    const status: [:0]const u8 = if (lobby.search.refused) "TO SEE GAMES NEARBY, ALLOW LOCAL NETWORK IN SETTINGS" else if (lobby.shown[0] == null) "LOOKING FOR GAMES ON THIS WI-FI" else "GAMES ON THIS WI-FI";
    objc.msg(void, lobby.status, objc.sel("setText:"), .{uikit.nsString(status)});
}

/// The title and the start button on the left, the games on the right.
fn laidOut(_: objc.Id, _: objc.Sel) callconv(.c) void {
    if (!is_open) return;
    const size = uikit.viewSize(lobby.view);
    const insets = uikit.safeInsets(lobby.view);
    const left = insets.left + 24;
    const wide = (size.width - insets.left - insets.right - 72) / 2;
    // UIKit may ask before the view has its size.
    if (wide < 100) return;
    const middle = size.height / 2;
    place(lobby.title, left, middle - 70, wide, 50);
    place(lobby.start, left, middle + 4, wide, 60);
    const right = left + wide + 24;
    const rows: f64 = @floatFromInt(lobby.games.len);
    const top = middle - (rows * (ROW_HIGH + ROW_GAP) + 30) / 2;
    place(lobby.status, right, top, wide, 24);
    for (lobby.games, 0..) |game, index| {
        place(game, right, top + 36 + @as(f64, @floatFromInt(index)) * (ROW_HIGH + ROW_GAP), wide, ROW_HIGH);
    }
}

fn place(view: objc.Id, x: f64, y: f64, width: f64, height: f64) void {
    assert(view != null);
    assert(width > 0);
    objc.msg(void, view, objc.sel("setFrame:"), .{metal_api.CGRect{ .origin = .{ .x = x, .y = y }, .size = .{ .width = width, .height = height } }});
}

fn label(text: [:0]const u8, size: f64, ink: u32) objc.Id {
    const made = objc.msg0(objc.Id, objc.cls("UILabel"), objc.sel("new"));
    assert(made != null);
    objc.msg(void, made, objc.sel("setText:"), .{uikit.nsString(text)});
    objc.msg(void, made, objc.sel("setTextColor:"), .{color(ink)});
    objc.msg(void, made, objc.sel("setTextAlignment:"), .{ALIGN_CENTER});
    objc.msg(void, made, objc.sel("setAdjustsFontSizeToFitWidth:"), .{true});
    objc.msg(void, made, objc.sel("setFont:"), .{bold(size)});
    objc.msg(void, lobby.view, objc.sel("addSubview:"), .{made});
    return made;
}

fn button(text: [:0]const u8, target: objc.Id, action: [:0]const u8, ink: u32) objc.Id {
    assert(target != null);
    const plain: c_long = 0;
    const made = objc.msg(objc.Id, objc.cls("UIButton"), objc.sel("buttonWithType:"), .{plain});
    assert(made != null);
    setTitle(made, text);
    objc.msg(void, made, objc.sel("setBackgroundColor:"), .{color(ink)});
    const words = objc.msg0(objc.Id, made, objc.sel("titleLabel"));
    objc.msg(void, words, objc.sel("setFont:"), .{bold(20)});
    objc.msg(void, words, objc.sel("setAdjustsFontSizeToFitWidth:"), .{true});
    const layer = objc.msg0(objc.Id, made, objc.sel("layer"));
    objc.msg(void, layer, objc.sel("setCornerRadius:"), .{@as(f64, 10)});
    objc.msg(void, made, objc.sel("addTarget:action:forControlEvents:"), .{ target, objc.sel_registerName(action.ptr), TOUCH_UP_INSIDE });
    objc.msg(void, lobby.view, objc.sel("addSubview:"), .{made});
    return made;
}

fn setTitle(made: objc.Id, text: [:0]const u8) void {
    assert(made != null);
    const normal: c_ulong = 0;
    objc.msg(void, made, objc.sel("setTitle:forState:"), .{ uikit.nsString(text), normal });
}

fn bold(size: f64) objc.Id {
    assert(size > 0);
    return objc.msg(objc.Id, objc.cls("UIFont"), objc.sel("boldSystemFontOfSize:"), .{size});
}

fn color(hex: u32) objc.Id {
    assert(hex <= 0xFFFFFF);
    const share = struct {
        fn of(value: u32) f64 {
            return @as(f64, @floatFromInt(value & 255)) / 255;
        }
    }.of;
    return objc.msg(objc.Id, objc.cls("UIColor"), objc.sel("colorWithRed:green:blue:alpha:"), .{ share(hex >> 16), share(hex >> 8), share(hex), @as(f64, 1) });
}
