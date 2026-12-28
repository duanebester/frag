//! Cocoa / AppKit glue for frag.
//!
//! This module wraps just enough of `NSApplication` + `NSWindow` to open
//! a single window and pump events on thread 0. It is deliberately
//! minimal — we don't model menus, dock interactions, or services here;
//! those are not Phase 1 concerns (PLAN.md §10).
//!
//! Threading
//! ---------
//! AppKit is single-threaded by contract: every `NS*` method must be
//! called from the main thread. The Engine guarantees this by keeping
//! the Cocoa pump on thread 0 (PLAN architecture diagram §3) and
//! spawning sim/render workers separately in Phase 3+. Phase 1 has no
//! workers, so the entire frame happens on thread 0.
//!
//! Event pump shape
//! ----------------
//! gooey1 (`gooey/src/platform/macos/platform.zig`) calls
//! `nextEventMatchingMask:untilDate:inMode:dequeue:` with `distantFuture`
//! so the pump *blocks* until an event arrives. frag once ran the
//! opposite — a hand-rolled `untilDate:nil` poll inside its own frame
//! loop — but perf lever 2 replaced that with `[NSApp run]`:
//! `runMainLoop` hands control to AppKit's own event loop, and a
//! `CADisplayLink` (see `platform/display_link.zig`) fires one frame per
//! vsync from inside it. AppKit pumps and dispatches events natively, so
//! the engine no longer owns a `nextEvent`/`sendEvent` loop. The render
//! path's `setDisplaySyncEnabled:true` still gates the present on vsync;
//! the display link adds the compositor-native pacing edge on top.
//! `stopMainLoop` unwinds `runMainLoop` when the quit path fires.

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

const objc = @import("objc.zig");
const limits = @import("../limits.zig");
const metal_api = @import("metal_api.zig");

comptime {
    assert(builtin.target.os.tag == .macos);
}

// =============================================================================
// Foundation / AppKit constants
// =============================================================================

/// `NSApplicationActivationPolicyRegular = 0` — the policy a normal
/// foreground GUI app uses. `Accessory = 1`, `Prohibited = 2` are not
/// what we want.
const NS_APPLICATION_ACTIVATION_POLICY_REGULAR: i64 = 0;

/// `NSEventTypeApplicationDefined = 15`. The harmless event class we
/// post in `stopMainLoop` to wake `[NSApp run]` so its `stop:` flag is
/// checked promptly rather than on the next real input.
const NS_EVENT_TYPE_APPLICATION_DEFINED: u64 = 15;

/// `NSEventMaskAny = NSUIntegerMax` — every event type. Passed to
/// `nextEventMatchingMask:` by the lever-5b late-latch pump so it
/// dequeues whatever input AppKit has already queued (mouse, key,
/// button) without filtering by class.
const NS_EVENT_MASK_ANY: u64 = 0xFFFF_FFFF_FFFF_FFFF;

/// `NSDefaultRunLoopMode` is an `NSString *` Foundation exports. The
/// late-latch pump dequeues in the default mode (matching the manual
/// pump gooey1 used); events that arrive during an AppKit tracking loop
/// — e.g. a live resize, which is not gameplay — are simply latched on a
/// later frame instead. Reading this `extern var` yields the string `id`,
/// the same dance `display_link.zig` uses for `NSRunLoopCommonModes`.
extern "c" var NSDefaultRunLoopMode: ?*anyopaque;

/// `NSWindowStyleMask` bit positions. We use the four "standard window"
/// flags. PLAN.md is single-window v1, so we don't expose options.
const NS_WINDOW_STYLE_MASK_TITLED: u64 = 1 << 0;
const NS_WINDOW_STYLE_MASK_CLOSABLE: u64 = 1 << 1;
const NS_WINDOW_STYLE_MASK_MINIATURIZABLE: u64 = 1 << 2;
const NS_WINDOW_STYLE_MASK_RESIZABLE: u64 = 1 << 3;

/// `NSBackingStoreBuffered = 2`. The only modern value.
const NS_BACKING_STORE_BUFFERED: u64 = 2;

/// `NSWindowCollectionBehaviorFullScreenPrimary = 1 << 7`. Marks the
/// window as the app's primary fullscreen window so `-toggleFullScreen:`
/// gives it its own Space with direct-to-display scanout (perf lever
/// 3). Set at creation so the green title-bar button also offers
/// fullscreen; the engine drives the programmatic toggle separately.
const NS_WINDOW_COLLECTION_BEHAVIOR_FULLSCREEN_PRIMARY: u64 = 1 << 7;

// =============================================================================
// Re-exports
// =============================================================================

// Foundation's `NSRect` / `NSSize` / `NSPoint` share their layout with the
// metal_api `CGRect` / `CGSize` / `CGPoint` types on arm64 macOS (both
// `CGFloat = double` based), so we reuse them rather than redeclare. Only
// `NSSize` is public — it is `getContentSize`'s return type; `NSRect` and
// `NSPoint` are used solely inside this module.
const NSRect = metal_api.CGRect;
pub const NSSize = metal_api.CGSize;
const NSPoint = metal_api.CGPoint;

// =============================================================================
// Autorelease pool RAII
// =============================================================================

/// Push a fresh autorelease pool. Pair every call with `popAutoreleasePool`.
/// AppKit creates and releases lots of NSObjects during event dispatch;
/// without an enclosing pool we leak them on every iteration.
pub inline fn pushAutoreleasePool() ?*anyopaque {
    return objc.objc_autoreleasePoolPush();
}

pub inline fn popAutoreleasePool(pool: ?*anyopaque) void {
    objc.objc_autoreleasePoolPop(pool);
}

// =============================================================================
// NSApplication
// =============================================================================

/// Boot `NSApplication` on the current thread (which must be thread 0 —
/// see CLAUDE rule 3 / PLAN architecture diagram). Returns the shared
/// `NSApp` `id`. Idempotent; calling this twice is harmless because
/// `+sharedApplication` is itself idempotent.
pub fn initApplication() objc.Id {
    const ns_application = objc.cls("NSApplication");
    const shared = objc.sel("sharedApplication");
    const ns_app: objc.Id = objc.msg0(objc.Id, ns_application, shared);
    assert(ns_app != null);

    // Foreground app — shows a Dock icon, has a menu bar, can be
    // "activated". Anything else is wrong for a game.
    const set_policy = objc.sel("setActivationPolicy:");
    const ok: bool = objc.msg(bool, ns_app, set_policy, .{NS_APPLICATION_ACTIVATION_POLICY_REGULAR});
    assert(ok);

    return ns_app;
}

/// Activate the app and run `+finishLaunching`. Must be called once,
/// after windows are created, before the first event pump iteration.
pub fn activateApplication(ns_app: objc.Id) void {
    assert(ns_app != null);

    const activate = objc.sel("activateIgnoringOtherApps:");
    objc.msg(void, ns_app, activate, .{@as(bool, true)});

    const finish = objc.sel("finishLaunching");
    objc.msg0(void, ns_app, finish);
}

/// Hand control to AppKit's main run loop via `-[NSApplication run]`.
/// Blocks for the whole run: AppKit pumps and dispatches every NSEvent
/// natively (the `nextEvent`/`sendEvent`/`updateWindows` loop the engine
/// used to hand-roll lives inside `run`), and the `CADisplayLink`
/// installed by `platform/display_link.zig` fires one frame per vsync
/// from inside it. Returns only after `stopMainLoop` runs — see perf
/// lever 2. Must be called on thread 0, after the window is shown.
pub fn runMainLoop(ns_app: objc.Id) void {
    assert(ns_app != null);
    objc.msg0(void, ns_app, objc.sel("run"));
}

/// Ask `runMainLoop` to return. `-[NSApplication stop:]` only sets a flag
/// that `run` checks *after* it finishes dispatching the current event,
/// so on its own it would leave `run` blocked until the next real input.
/// We post a no-op application-defined event at the front of the queue to
/// wake the loop immediately, making shutdown prompt and deterministic
/// (the display link may already be invalidated, so we can't rely on the
/// next vsync tick to carry the flag check). Thread 0 only.
pub fn stopMainLoop(ns_app: objc.Id) void {
    assert(ns_app != null);
    objc.msg(void, ns_app, objc.sel("stop:"), .{@as(objc.Id, null)});
    postWakeEvent(ns_app);
}

/// Post a single `NSEventTypeApplicationDefined` event at the front of
/// `ns_app`'s queue. Carries no payload — its only job is to give
/// `[NSApp run]` an event to dequeue so it notices a pending `stop:`.
fn postWakeEvent(ns_app: objc.Id) void {
    assert(ns_app != null);

    const ns_event = objc.cls("NSEvent");
    const make = objc.sel("otherEventWithType:location:modifierFlags:timestamp:windowNumber:context:subtype:data1:data2:");
    const origin = NSPoint{ .x = 0, .y = 0 };
    const event: objc.Id = objc.msg(objc.Id, ns_event, make, .{
        NS_EVENT_TYPE_APPLICATION_DEFINED, // type: NSUInteger
        origin, // location: NSPoint
        @as(u64, 0), // modifierFlags: NSUInteger
        @as(f64, 0), // timestamp: NSTimeInterval
        @as(i64, 0), // windowNumber: NSInteger
        @as(objc.Id, null), // context: id (deprecated; nil)
        @as(i16, 0), // subtype: short
        @as(i64, 0), // data1: NSInteger
        @as(i64, 0), // data2: NSInteger
    });
    assert(event != null);

    const post = objc.sel("postEvent:atStart:");
    objc.msg(void, ns_app, post, .{ event, @as(bool, true) });
}

/// Late-latch event pump (lever 5b). Dequeue and
/// dispatch up to `max_events` already-queued `NSEvent`s *without
/// blocking*, returning how many were dispatched.
///
/// Why this exists. Lever 2 deleted the engine's hand-rolled
/// `nextEvent`/`sendEvent` loop and handed pacing to `[NSApp run]` +
/// `CADisplayLink`. But `nextDrawable` blocks the main thread *inside*
/// the `step:` callback, and while it blocks the run loop is not pumping
/// — so input that arrives during the vsync wait does not reach the ring
/// until the next frame. Lever 5b relocates a *bounded* pump to the
/// just-in-time slot: after the drawable is acquired, we drain the events
/// AppKit queued during the wait so the sim runs against the freshest
/// hardware input. Each dispatched event flows through `[NSApp sendEvent:]`
/// to the input view's handlers (`mouseMoved:`, `keyDown:`, …), which push
/// onto the same `EventRing` AppKit's native dispatch fills — so the drain
/// downstream is identical; only the timing of when the events land moves.
///
/// Non-blocking + bounded by contract (CLAUDE rule 4):
///   - `untilDate:` is `[NSDate distantPast]`, so `nextEventMatchingMask:`
///     returns `nil` immediately once the queue is empty — never waits.
///   - the loop is capped at `max_events`; a `max_events == 0` caller
///     skips the pump entirely (the lever-5b A/B escape hatch).
///
/// No `step:` re-entrancy: `sendEvent:` dispatches *input* events to view
/// handlers, which only push to the ring. The `CADisplayLink` tick is a
/// run-loop source, not an `NSEvent`, so it cannot be dequeued here.
/// Thread 0 only; the caller's autorelease pool covers the dispatched
/// events' autoreleased intermediates.
pub fn pumpPendingEvents(ns_app: objc.Id, max_events: u32) u32 {
    assert(ns_app != null);
    if (max_events == 0) return 0;

    const ns_date = objc.cls("NSDate");
    const distant_past: objc.Id = objc.msg0(objc.Id, ns_date, objc.sel("distantPast"));
    assert(distant_past != null);

    const next_sel = objc.sel("nextEventMatchingMask:untilDate:inMode:dequeue:");
    const send_sel = objc.sel("sendEvent:");

    var dispatched: u32 = 0;
    while (dispatched < max_events) : (dispatched += 1) {
        const event: objc.Id = objc.msg(objc.Id, ns_app, next_sel, .{
            NS_EVENT_MASK_ANY, // mask: NSEventMask (NSUInteger)
            distant_past, // untilDate: nil-equivalent — poll, don't block
            NSDefaultRunLoopMode, // inMode: NSString *
            @as(bool, true), // dequeue: remove from the queue
        });
        // Empty queue — stop before the counter ticks so the return value
        // is the true dispatched count, not the cap.
        if (event == null) break;
        objc.msg(void, ns_app, send_sel, .{event});
    }

    assert(dispatched <= max_events);
    return dispatched;
}

// =============================================================================
// NSWindow
// =============================================================================

pub const WindowOptions = struct {
    title: [:0]const u8 = "frag",
    width: f64 = @floatFromInt(limits.DEFAULT_WINDOW_WIDTH),
    height: f64 = @floatFromInt(limits.DEFAULT_WINDOW_HEIGHT),
    centered: bool = true,
};

/// Create + show an `NSWindow`. Returns an out-pointer-style struct so
/// the caller can hold the window, the content view (which is set by
/// `metal.zig` later), and the backing scale factor without a separate
/// follow-up query (CLAUDE rule 10).
pub const Window = struct {
    ns_window: objc.Id,
    /// Initial backing scale at creation time. Resize handling will
    /// re-query in Phase 6; Phase 1 hardcodes the initial value into
    /// the Metal drawable size and never resamples.
    scale_factor: f64,
};

pub fn createWindow(options: WindowOptions) Window {
    assert(options.width > 0);
    assert(options.height > 0);

    const ns_window_cls = objc.cls("NSWindow");
    const alloc_sel = objc.sel("alloc");
    const init_sel = objc.sel("initWithContentRect:styleMask:backing:defer:");

    const style_mask: u64 = NS_WINDOW_STYLE_MASK_TITLED |
        NS_WINDOW_STYLE_MASK_CLOSABLE |
        NS_WINDOW_STYLE_MASK_MINIATURIZABLE |
        NS_WINDOW_STYLE_MASK_RESIZABLE;

    const content_rect = NSRect{
        .origin = .{ .x = 0, .y = 0 },
        .size = .{ .width = options.width, .height = options.height },
    };

    const allocated: objc.Id = objc.msg0(objc.Id, ns_window_cls, alloc_sel);
    assert(allocated != null);

    const ns_window: objc.Id = objc.msg(objc.Id, allocated, init_sel, .{
        content_rect,
        style_mask,
        NS_BACKING_STORE_BUFFERED,
        @as(bool, false),
    });
    assert(ns_window != null);

    // Title — `setTitle:` takes an NSString. We construct it from a
    // C string via `+[NSString stringWithUTF8String:]`.
    const ns_string_cls = objc.cls("NSString");
    const ns_string_with_utf8 = objc.sel("stringWithUTF8String:");
    const title_obj: objc.Id = objc.msg(objc.Id, ns_string_cls, ns_string_with_utf8, .{
        @as([*:0]const u8, options.title.ptr),
    });
    assert(title_obj != null);

    const set_title_sel = objc.sel("setTitle:");
    objc.msg(void, ns_window, set_title_sel, .{title_obj});

    if (options.centered) {
        const center_sel = objc.sel("center");
        objc.msg0(void, ns_window, center_sel);
    }

    // Mark the window fullscreen-capable (perf lever 3). This only
    // *enables* native fullscreen — the green button and the engine's
    // programmatic `enterFullScreen` toggle both depend on it. It does
    // not enter fullscreen; doing that here (mid-init, before `[NSApp
    // run]` pumps) is exactly the launch "lockup" the first attempt hit.
    const set_collection_behavior = objc.sel("setCollectionBehavior:");
    objc.msg(void, ns_window, set_collection_behavior, .{
        NS_WINDOW_COLLECTION_BEHAVIOR_FULLSCREEN_PRIMARY,
    });

    // `backingScaleFactor` returns CGFloat = f64 on arm64. Retina is
    // 2.0, non-Retina is 1.0; ProMotion external displays may report
    // other values (rare; we trust whatever the panel reports).
    const backing_scale_sel = objc.sel("backingScaleFactor");
    const scale: f64 = objc.msg0(f64, ns_window, backing_scale_sel);
    assert(scale > 0);

    return .{
        .ns_window = ns_window,
        .scale_factor = scale,
    };
}

/// Centre the window on screen `number`, counted from 1, and shrink it if it
/// is larger: macOS opens it fullscreen on whichever screen holds most of it.
/// Returns false, and lists the screens, if there is no such screen.
pub fn placeOnScreen(window: *Window, number: u32) bool {
    assert(window.ns_window != null);
    assert(number >= 1);
    const screens = objc.msg0(objc.Id, objc.cls("NSScreen"), objc.sel("screens"));
    const count = objc.msg0(c_ulong, screens, objc.sel("count"));
    if (number > count) {
        listScreens(screens, @min(count, limits.MAX_SCREENS));
        return false;
    }
    const screen = objc.msg(objc.Id, screens, objc.sel("objectAtIndex:"), .{@as(c_ulong, number - 1)});
    assert(screen != null);

    const room = objc.msg0(NSRect, screen, objc.sel("visibleFrame"));
    var frame = objc.msg0(NSRect, window.ns_window, objc.sel("frame"));
    assert(room.size.width > 0);
    assert(room.size.height > 0);
    frame.size.width = @min(frame.size.width, room.size.width);
    frame.size.height = @min(frame.size.height, room.size.height);
    frame.origin.x = room.origin.x + (room.size.width - frame.size.width) / 2;
    frame.origin.y = room.origin.y + (room.size.height - frame.size.height) / 2;
    objc.msg(void, window.ns_window, objc.sel("setFrame:display:"), .{ frame, @as(bool, false) });

    // Screens can differ in pixels per point.
    window.scale_factor = objc.msg0(f64, screen, objc.sel("backingScaleFactor"));
    assert(window.scale_factor > 0);
    return true;
}

fn listScreens(screens: objc.Id, count: c_ulong) void {
    assert(screens != null);
    assert(count <= limits.MAX_SCREENS);
    std.debug.print("warning: no such screen. These are connected:\n", .{});
    for (0..count) |index| {
        const screen = objc.msg(objc.Id, screens, objc.sel("objectAtIndex:"), .{@as(c_ulong, index)});
        const name = objc.msg0(objc.Id, screen, objc.sel("localizedName"));
        const text = objc.msg0([*:0]const u8, name, objc.sel("UTF8String"));
        std.debug.print("  --screen {d}  {s}, {d} Hz\n", .{ index + 1, text, objc.msg0(i64, screen, objc.sel("maximumFramesPerSecond")) });
    }
}

/// Order the window front and make it the key window. Usually called
/// after `metal.attachLayer` so the first paint shows the cleared
/// drawable rather than the AppKit default grey.
pub fn showWindow(window: *const Window) void {
    assert(window.ns_window != null);
    const make_key_and_order_front = objc.sel("makeKeyAndOrderFront:");
    objc.msg(void, window.ns_window, make_key_and_order_front, .{
        @as(?*anyopaque, null),
    });
}

/// Set the content view (e.g. our custom `FragInputView`).
pub fn setContentView(window: *const Window, ns_view: objc.Id) void {
    assert(window.ns_window != null);
    assert(ns_view != null);
    const set_cv_sel = objc.sel("setContentView:");
    objc.msg(void, window.ns_window, set_cv_sel, .{ns_view});
}

/// Make `ns_view` the window's first responder. Required for `keyDown:`
/// to route to our subclass instead of being beeped at by
/// `NSResponder.noResponderFor:`. Returns `true` if AppKit accepted the
/// change — it can refuse if `acceptsFirstResponder` is `NO` or the
/// outgoing responder vetoes via `resignFirstResponder`.
pub fn makeFirstResponder(window: *const Window, ns_view: objc.Id) bool {
    assert(window.ns_window != null);
    assert(ns_view != null);
    const sel_make = objc.sel("makeFirstResponder:");
    return objc.msg(bool, window.ns_window, sel_make, .{ns_view});
}

/// Return the window's current content view. After a native-fullscreen
/// transition AppKit may reparent the content view into its own
/// full-screen host window, so the engine re-queries this in
/// `windowDidEnterFullScreen:` rather than trusting a cached pointer
/// (perf lever 3).
pub fn windowContentView(window: *const Window) objc.Id {
    assert(window.ns_window != null);
    const view: objc.Id = objc.msg0(objc.Id, window.ns_window, objc.sel("contentView"));
    assert(view != null);
    return view;
}

/// Enter native fullscreen via `-toggleFullScreen:` (perf lever 3).
///
/// Must be called *after* `[NSApp run]` is pumping — the engine fires it
/// from the first `CADisplayLink` tick, never from `initInPlace`. Sending
/// it mid-init kicks off the Space-switch animation before the run loop
/// can service it, which is the launch "lockup" the first attempt hit.
/// The window must already be fullscreen-capable
/// (`createWindow` sets `FullScreenPrimary`); this only requests the
/// transition. AppKit completes it asynchronously and fires the window
/// delegate's `windowDidEnterFullScreen:` when done — that is where the
/// engine re-establishes input routing and the drawable size.
pub fn enterFullScreen(window: *const Window) void {
    assert(window.ns_window != null);
    const toggle_sel = objc.sel("toggleFullScreen:");
    objc.msg(void, window.ns_window, toggle_sel, .{@as(objc.Id, null)});
}

/// Install a minimal main menu so AppKit can dispatch standard
/// keyboard equivalents (Cmd+Q in particular). Without this, AppKit
/// has nowhere to route Cmd+Q and the keystroke falls through to the
/// view's `keyDown:` instead of `[NSApp terminate:]`.
///
/// macOS menu bar layout in a nutshell
/// -----------------------------------
/// Apple's `NSApplication.mainMenu` is a tree of `NSMenu` /
/// `NSMenuItem` nodes:
///
///     mainMenu (NSMenu)
///       └─ menubar item (NSMenuItem, no key equivalent)
///            └─ app menu (NSMenu)
///                 └─ "Quit frag" item (key equiv "q", action terminate:)
///
/// The top-level item's title is *ignored* on the App menu by
/// convention; AppKit always renders the executable's name there.
/// The submenu's items are what the user actually sees.
///
/// We pass `null` as the target on `setAction:`, which means "send
/// `terminate:` up the responder chain". `NSApp` is on that chain
/// and is the natural responder for `terminate:`, so it gets the
/// message — which then asks our delegate via
/// `applicationShouldTerminate:`.
///
/// Phase 1 ships only the Quit item; Edit / Window / Help menus and the
/// standard Hide / Show All items wait for Phase 7's UX polish pass.
pub fn installMinimalMainMenu(ns_app: objc.Id, app_name: [:0]const u8) void {
    assert(ns_app != null);

    const ns_menu_cls = objc.cls("NSMenu");
    const ns_menu_item_cls = objc.cls("NSMenuItem");
    const ns_string_cls = objc.cls("NSString");

    const alloc_sel = objc.sel("alloc");
    const init_sel = objc.sel("init");
    const init_with_title_action_sel = objc.sel("initWithTitle:action:keyEquivalent:");
    const string_with_utf8_sel = objc.sel("stringWithUTF8String:");
    const set_submenu_sel = objc.sel("setSubmenu:");
    const add_item_sel = objc.sel("addItem:");
    const set_main_menu_sel = objc.sel("setMainMenu:");

    const empty_string = makeUtf8String(ns_string_cls, string_with_utf8_sel, "");
    const quit_q_string = makeUtf8String(ns_string_cls, string_with_utf8_sel, "q");
    const quit_title = blk: {
        // Build "Quit <app_name>" in a fixed stack buffer so we stay
        // allocation-free (rule 2); an over-long name trips the assertion.
        const PREFIX = "Quit ";
        var buf: [PREFIX.len + limits.MAX_APP_NAME_BYTES + 1]u8 = undefined;
        assert(app_name.len <= limits.MAX_APP_NAME_BYTES);
        @memcpy(buf[0..PREFIX.len], PREFIX);
        @memcpy(buf[PREFIX.len .. PREFIX.len + app_name.len], app_name);
        buf[PREFIX.len + app_name.len] = 0;
        const cstr: [*:0]const u8 = @ptrCast(&buf[0]);
        break :blk makeUtf8String(ns_string_cls, string_with_utf8_sel, cstr);
    };

    // Root menu (the menubar itself); its title is irrelevant.
    const main_menu_alloc: objc.Id = objc.msg0(objc.Id, ns_menu_cls, alloc_sel);
    assert(main_menu_alloc != null);
    const main_menu: objc.Id = objc.msg0(objc.Id, main_menu_alloc, init_sel);
    assert(main_menu != null);

    // App submenu — holds Quit (and, eventually, Hide / About / ...).
    const app_menu_alloc: objc.Id = objc.msg0(objc.Id, ns_menu_cls, alloc_sel);
    assert(app_menu_alloc != null);
    const app_menu: objc.Id = objc.msg0(objc.Id, app_menu_alloc, init_sel);
    assert(app_menu != null);

    // Top-level menubar item hosts the App menu; AppKit ignores its title,
    // so it carries no action of its own.
    const app_item = makeMenuItem(
        ns_menu_item_cls,
        alloc_sel,
        init_with_title_action_sel,
        empty_string,
        null,
        empty_string,
    );

    // Quit item: a nil target sends `terminate:` up the responder chain to NSApp.
    const quit_item = makeMenuItem(
        ns_menu_item_cls,
        alloc_sel,
        init_with_title_action_sel,
        quit_title,
        objc.sel("terminate:"),
        quit_q_string,
    );

    // Glue it together: app_menu → app_item → main_menu → NSApp.
    objc.msg(void, app_menu, add_item_sel, .{quit_item});
    objc.msg(void, app_item, set_submenu_sel, .{app_menu});
    objc.msg(void, main_menu, add_item_sel, .{app_item});
    objc.msg(void, ns_app, set_main_menu_sel, .{main_menu});
}

/// Allocate and initialize one `NSMenuItem` via the
/// `initWithTitle:action:keyEquivalent:` dance. A `null` action leaves the
/// item inert (used for the App-menu host item); a real selector with a nil
/// target routes up the responder chain. Extracted from
/// `installMinimalMainMenu` to keep that function under the 70-line cap.
fn makeMenuItem(
    ns_menu_item_cls: objc.Class,
    alloc_sel: objc.Sel,
    init_with_title_action_sel: objc.Sel,
    title: objc.Id,
    action: objc.Sel,
    key_equivalent: objc.Id,
) objc.Id {
    const allocated: objc.Id = objc.msg0(objc.Id, ns_menu_item_cls, alloc_sel);
    assert(allocated != null);
    const item: objc.Id = objc.msg(objc.Id, allocated, init_with_title_action_sel, .{
        title,
        action,
        key_equivalent,
    });
    assert(item != null);
    return item;
}

inline fn makeUtf8String(
    ns_string_cls: objc.Class,
    string_with_utf8_sel: objc.Sel,
    cstr: [*:0]const u8,
) objc.Id {
    const str: objc.Id = objc.msg(objc.Id, ns_string_cls, string_with_utf8_sel, .{cstr});
    assert(str != null);
    return str;
}

/// Hand `delegate` to `[NSApp setDelegate:]`. The delegate is a
/// non-owning reference: AppKit doesn't retain it, so the caller
/// must keep it alive at least until `[NSApp terminate:]` would
/// have called `exit(0)`. We satisfy this in `engine.zig` by
/// storing the delegate inside `Engine`, which outlives the run
/// loop.
pub fn setApplicationDelegate(ns_app: objc.Id, delegate: objc.Id) void {
    assert(ns_app != null);
    assert(delegate != null);
    const set_delegate_sel = objc.sel("setDelegate:");
    objc.msg(void, ns_app, set_delegate_sel, .{delegate});
}

/// Hand `delegate` to `[ns_window setDelegate:]`. Same lifetime
/// contract as `setApplicationDelegate` — AppKit holds a weak
/// reference, so the caller owns the delegate.
pub fn setWindowDelegate(window: *const Window, delegate: objc.Id) void {
    assert(window.ns_window != null);
    assert(delegate != null);
    const set_delegate_sel = objc.sel("setDelegate:");
    objc.msg(void, window.ns_window, set_delegate_sel, .{delegate});
}

/// Get the current content rect's size in points (logical units;
/// multiply by `scale_factor` for pixels).
pub fn getContentSize(window: *const Window) NSSize {
    assert(window.ns_window != null);
    const content_view_sel = objc.sel("contentView");
    const view: objc.Id = objc.msg0(objc.Id, window.ns_window, content_view_sel);
    assert(view != null);
    const bounds_sel = objc.sel("bounds");
    const bounds: NSRect = objc.msg0(NSRect, view, bounds_sel);
    return bounds.size;
}
