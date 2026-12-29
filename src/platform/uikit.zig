//! The iPhone's side of the platform: what `cocoa.zig`, `input.zig` and
//! `app_delegate.zig` do on a Mac.
//!
//! UIKit turns the start of a program around. `UIApplicationMain` never
//! returns, and there is no window until UIKit connects a scene. So `main`
//! reads its settings, calls `launch`, and builds the engine in `start`. Its
//! stack stays alive underneath for as long as the app does.
//!
//! The classes are made at runtime, as on the Mac, so the app needs neither a
//! storyboard nor an Xcode project. UIKit calls everything here on the main
//! thread, which also draws the frames, so nothing needs a lock.

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

const limits = @import("../limits.zig");
const metal_api = @import("metal_api.zig");
const objc = @import("objc.zig");

comptime {
    assert(builtin.target.os.tag == .ios);
}

pub const Launch = struct {
    context: *anyopaque,
    /// Called once, when there is a scene to put a window in.
    start: *const fn (context: *anyopaque) void,
};

pub const TouchPhase = enum { began, moved, ended };

pub const Touch = struct {
    /// The same for as long as the finger stays down. Never 0.
    id: usize,
    phase: TouchPhase,
    /// In points from the top left corner of the view.
    x: f32,
    y: f32,
    timestamp_ns: u64,
};

/// What the engine hears once it runs.
pub const Events = struct {
    context: *anyopaque,
    touch: *const fn (context: *anyopaque, touch: Touch) void,
    /// The size of the view or its safe area may have changed.
    layout: *const fn (context: *anyopaque) void,
    /// The app is covered, or in front again. iOS ends an app that keeps
    /// using the GPU from the background.
    pause: *const fn (context: *anyopaque, paused: bool) void,
};

/// Which way the phone lies, named after the side its bottom is on.
pub const Side = enum { bottom_left, bottom_right };

/// Points at each edge that the camera, the corners or the home bar cover.
pub const Insets = extern struct { top: f64, left: f64, bottom: f64, right: f64 };

pub const Screen = struct {
    window: objc.Id,
    view: objc.Id,
    size: metal_api.CGSize,
    scale: f64,
};

const ORIENTATIONS_LANDSCAPE: c_ulong = (1 << 3) | (1 << 4);
const ORIENTATION_BOTTOM_LEFT: c_long = 4;
const EDGES_ALL: c_ulong = 15;

extern "c" fn UIApplicationMain(argc: c_int, argv: [*]?[*:0]u8, principal: objc.Id, delegate: objc.Id) c_int;
extern "c" fn object_getClass(object: objc.Id) objc.Class;
extern "c" fn objc_getProtocol(name: [*:0]const u8) ?*anyopaque;
extern "c" fn class_addProtocol(class: objc.Class, protocol: *anyopaque) bool;

var launch_info: ?Launch = null;
var window_scene: objc.Id = null;
var listener: ?Events = null;

/// Hand the main thread to UIKit for good.
pub fn launch(info: Launch) noreturn {
    assert(launch_info == null);
    launch_info = info;
    registerClasses();
    var argv = [1]?[*:0]u8{null};
    _ = UIApplicationMain(0, &argv, null, nsString("FragAppDelegate"));
    unreachable;
}

/// Start hearing about touches. Call it when the engine is ready for them.
pub fn listen(events: Events) void {
    assert(listener == null);
    assert(window_scene != null);
    listener = events;
}

pub fn newWindow() objc.Id {
    assert(window_scene != null);
    const blank = objc.msg0(objc.Id, objc.cls("UIWindow"), objc.sel("alloc"));
    const window = objc.msg(objc.Id, blank, objc.sel("initWithWindowScene:"), .{window_scene});
    assert(window != null);
    return window;
}

/// Fill the scene with a window whose view draws through a Metal layer.
pub fn openScreen() Screen {
    assert(window_scene != null);
    const alloc = objc.sel("alloc");
    const window = newWindow();
    const bounds = objc.msg0(metal_api.CGRect, window, objc.sel("bounds"));
    const view = objc.msg(objc.Id, objc.msg0(objc.Id, objc.cls("FragTouchView"), alloc), objc.sel("initWithFrame:"), .{bounds});
    assert(view != null);

    const screen = objc.msg0(objc.Id, window_scene, objc.sel("screen"));
    const scale = objc.msg0(f64, screen, objc.sel("nativeScale"));
    assert(scale >= 1);
    objc.msg(void, view, objc.sel("setContentScaleFactor:"), .{scale});
    objc.msg(void, view, objc.sel("setMultipleTouchEnabled:"), .{@as(bool, true)});

    const controller = objc.msg0(objc.Id, objc.cls("FragViewController"), objc.sel("new"));
    objc.msg(void, controller, objc.sel("setView:"), .{view});
    objc.msg(void, window, objc.sel("setRootViewController:"), .{controller});
    objc.msg0(void, window, objc.sel("makeKeyAndVisible"));
    // Nobody touches the screen while they watch from cover.
    const app = objc.msg0(objc.Id, objc.cls("UIApplication"), objc.sel("sharedApplication"));
    objc.msg(void, app, objc.sel("setIdleTimerDisabled:"), .{@as(bool, true)});

    // It takes the shape of the screen when the window shows it.
    const size = objc.msg0(metal_api.CGRect, view, objc.sel("bounds")).size;
    assert(size.width > 0);
    assert(size.height > 0);
    return .{ .window = window, .view = view, .size = size, .scale = scale };
}

pub fn viewSize(view: objc.Id) metal_api.CGSize {
    assert(view != null);
    return objc.msg0(metal_api.CGRect, view, objc.sel("bounds")).size;
}

pub fn safeInsets(view: objc.Id) Insets {
    assert(view != null);
    const insets = objc.msg0(Insets, view, objc.sel("safeAreaInsets"));
    assert(insets.left >= 0);
    assert(insets.right >= 0);
    return insets;
}

/// iOS turns the picture over with the phone, without a new layout.
pub fn side() Side {
    assert(window_scene != null);
    const geometry = objc.msg0(objc.Id, window_scene, objc.sel("effectiveGeometry"));
    assert(geometry != null);
    const orientation = objc.msg0(c_long, geometry, objc.sel("interfaceOrientation"));
    return if (orientation == ORIENTATION_BOTTOM_LEFT) .bottom_left else .bottom_right;
}

/// A switch from the app's page in the iPhone's settings. It is on until the
/// player turns it off.
pub fn isSwitchedOn(key: [:0]const u8) bool {
    assert(key.len > 0);
    const defaults = objc.msg0(objc.Id, objc.cls("NSUserDefaults"), objc.sel("standardUserDefaults"));
    assert(defaults != null);
    const chosen = objc.msg(objc.Id, defaults, objc.sel("objectForKey:"), .{nsString(key)});
    return chosen == null or objc.msg0(bool, chosen, objc.sel("boolValue"));
}

pub fn nsString(text: [:0]const u8) objc.Id {
    assert(text.len > 0);
    return objc.msg(objc.Id, objc.cls("NSString"), objc.sel("stringWithUTF8String:"), .{@as([*:0]const u8, text.ptr)});
}

// =============================================================================
// Classes
// =============================================================================

fn registerClasses() void {
    const app = subclass("UIResponder", "FragAppDelegate");
    objc.addMethod(app, "application:didFinishLaunchingWithOptions:", @ptrCast(&didFinishLaunching), "B@:@@");
    objc.addMethod(app, "application:configurationForConnectingSceneSession:options:", @ptrCast(&sceneConfiguration), "@@:@@@");
    objc.objc_registerClassPair(app);

    const scene = subclass("UIResponder", "FragSceneDelegate");
    objc.addMethod(scene, "scene:willConnectToSession:options:", @ptrCast(&sceneConnected), "v@:@@@");
    objc.addMethod(scene, "sceneWillResignActive:", @ptrCast(&sceneCovered), "v@:@");
    objc.addMethod(scene, "sceneDidBecomeActive:", @ptrCast(&sceneInFront), "v@:@");
    conform(scene, "UIWindowSceneDelegate");
    objc.objc_registerClassPair(scene);

    const controller = subclass("UIViewController", "FragViewController");
    objc.addMethod(controller, "prefersStatusBarHidden", @ptrCast(&answerYes), "B@:");
    objc.addMethod(controller, "prefersHomeIndicatorAutoHidden", @ptrCast(&answerYes), "B@:");
    // Otherwise a thumb that starts at the edge leaves the game.
    objc.addMethod(controller, "preferredScreenEdgesDeferringSystemGestures", @ptrCast(&allEdges), "Q@:");
    objc.addMethod(controller, "supportedInterfaceOrientations", @ptrCast(&landscapeOnly), "Q@:");
    objc.objc_registerClassPair(controller);

    const view = subclass("UIView", "FragTouchView");
    // A class method lives on the class of the class.
    objc.addMethod(object_getClass(view), "layerClass", @ptrCast(&metalLayerClass), "#@:");
    objc.addMethod(view, "touchesBegan:withEvent:", @ptrCast(&touchesBegan), "v@:@@");
    objc.addMethod(view, "touchesMoved:withEvent:", @ptrCast(&touchesMoved), "v@:@@");
    objc.addMethod(view, "touchesEnded:withEvent:", @ptrCast(&touchesEnded), "v@:@@");
    objc.addMethod(view, "touchesCancelled:withEvent:", @ptrCast(&touchesEnded), "v@:@@");
    objc.addMethod(view, "layoutSubviews", @ptrCast(&laidOut), "v@:");
    objc.addMethod(view, "safeAreaInsetsDidChange", @ptrCast(&laidOut), "v@:");
    objc.objc_registerClassPair(view);
}

pub fn subclass(parent: [*:0]const u8, name: [*:0]const u8) objc.Class {
    const made = objc.objc_allocateClassPair(objc.cls(parent), name, 0);
    assert(made != null);
    return made;
}

/// UIKit throws when the class of a scene's delegate does not say that it is one.
fn conform(class: objc.Class, name: [*:0]const u8) void {
    assert(class != null);
    const protocol = objc_getProtocol(name) orelse @panic("UIKit has no such protocol");
    const added = class_addProtocol(class, protocol);
    assert(added);
}

fn didFinishLaunching(_: objc.Id, _: objc.Sel, _: objc.Id, _: objc.Id) callconv(.c) bool {
    assert(launch_info != null);
    return true;
}

fn sceneConfiguration(_: objc.Id, _: objc.Sel, _: objc.Id, session: objc.Id, _: objc.Id) callconv(.c) objc.Id {
    assert(session != null);
    const role = objc.msg0(objc.Id, session, objc.sel("role"));
    const configuration = objc.msg(objc.Id, objc.cls("UISceneConfiguration"), objc.sel("configurationWithName:sessionRole:"), .{ nsString("Default"), role });
    assert(configuration != null);
    objc.msg(void, configuration, objc.sel("setDelegateClass:"), .{objc.cls("FragSceneDelegate")});
    return configuration;
}

fn sceneConnected(_: objc.Id, _: objc.Sel, scene: objc.Id, _: objc.Id, _: objc.Id) callconv(.c) void {
    assert(scene != null);
    // Info.plist allows one scene, for as long as the app lives.
    assert(window_scene == null);
    window_scene = scene;
    const info = launch_info.?;
    info.start(info.context);
}

fn sceneCovered(_: objc.Id, _: objc.Sel, _: objc.Id) callconv(.c) void {
    const events = listener orelse return;
    events.pause(events.context, true);
}

fn sceneInFront(_: objc.Id, _: objc.Sel, _: objc.Id) callconv(.c) void {
    const events = listener orelse return;
    events.pause(events.context, false);
}

fn answerYes(_: objc.Id, _: objc.Sel) callconv(.c) bool {
    return true;
}

fn allEdges(_: objc.Id, _: objc.Sel) callconv(.c) c_ulong {
    return EDGES_ALL;
}

fn landscapeOnly(_: objc.Id, _: objc.Sel) callconv(.c) c_ulong {
    return ORIENTATIONS_LANDSCAPE;
}

fn metalLayerClass(_: objc.Id, _: objc.Sel) callconv(.c) objc.Class {
    return objc.cls("CAMetalLayer");
}

fn laidOut(_: objc.Id, _: objc.Sel) callconv(.c) void {
    const events = listener orelse return;
    events.layout(events.context);
}

fn touchesBegan(view: objc.Id, _: objc.Sel, touches: objc.Id, _: objc.Id) callconv(.c) void {
    deliver(view, touches, .began);
}

fn touchesMoved(view: objc.Id, _: objc.Sel, touches: objc.Id, _: objc.Id) callconv(.c) void {
    deliver(view, touches, .moved);
}

fn touchesEnded(view: objc.Id, _: objc.Sel, touches: objc.Id, _: objc.Id) callconv(.c) void {
    deliver(view, touches, .ended);
}

fn deliver(view: objc.Id, touches: objc.Id, phase: TouchPhase) void {
    assert(view != null);
    assert(touches != null);
    const events = listener orelse return;
    const all = objc.msg0(objc.Id, touches, objc.sel("allObjects"));
    const count = objc.msg0(c_ulong, all, objc.sel("count"));
    for (0..@min(count, limits.MAX_TOUCHES)) |index| {
        const touch = objc.msg(objc.Id, all, objc.sel("objectAtIndex:"), .{@as(c_ulong, index)});
        const at = objc.msg(metal_api.CGPoint, touch, objc.sel("locationInView:"), .{view});
        const seconds = objc.msg0(f64, touch, objc.sel("timestamp"));
        events.touch(events.context, .{
            .id = @intFromPtr(touch.?),
            .phase = phase,
            .x = @floatCast(at.x),
            .y = @floatCast(at.y),
            // On the clock of `clock.zig`, like an NSEvent's.
            .timestamp_ns = @intFromFloat(@max(seconds, 0) * std.time.ns_per_s),
        });
    }
}
