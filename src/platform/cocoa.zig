//! Cocoa / AppKit glue for gooey3.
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
//! so the pump *blocks* until an event arrives. That's right for a
//! retained-mode UI that only wants to repaint on input, but wrong for
//! a 120 Hz game that wants to render every vsync regardless of input.
//!
//! gooey3 instead uses `untilDate:nil` (poll) inside an outer frame
//! loop. The Metal `setDisplaySyncEnabled:true` path blocks in
//! `nextDrawable`, which provides the cadence for free. Phase 6 will
//! swap that for a CVDisplayLink-driven render thread; Phase 1 ships
//! the polling shape because it is the simplest way to get a tight
//! frame loop without a vsync thread.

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

/// `NSDefaultRunLoopMode` is an `NSString *` exported by Foundation. We
/// take its address (the symbol is itself a pointer to the string),
/// then dereference to obtain the `id` to pass to AppKit. Same dance
/// the gooey1 sibling does in `platform/macos/platform.zig`.
extern "c" var NSDefaultRunLoopMode: ?*anyopaque;

/// `NSApplicationActivationPolicyRegular = 0` — the policy a normal
/// foreground GUI app uses. `Accessory = 1`, `Prohibited = 2` are not
/// what we want.
const NS_APPLICATION_ACTIVATION_POLICY_REGULAR: i64 = 0;

/// `NSEventMaskAny` (matches every event class). Apple defines this as
/// `NSUIntegerMax`, which on arm64 is `(u64)-1`.
const NS_EVENT_MASK_ANY: u64 = std.math.maxInt(u64);

/// `NSWindowStyleMask` bit positions. We use the four "standard window"
/// flags. PLAN.md is single-window v1, so we don't expose options.
const NS_WINDOW_STYLE_MASK_TITLED: u64 = 1 << 0;
const NS_WINDOW_STYLE_MASK_CLOSABLE: u64 = 1 << 1;
const NS_WINDOW_STYLE_MASK_MINIATURIZABLE: u64 = 1 << 2;
const NS_WINDOW_STYLE_MASK_RESIZABLE: u64 = 1 << 3;

/// `NSBackingStoreBuffered = 2`. The only modern value.
const NS_BACKING_STORE_BUFFERED: u64 = 2;

// =============================================================================
// Re-exports
// =============================================================================

/// Phase 1 reuses the metal_api `CGRect` / `CGSize` types — Foundation's
/// `NSRect` / `NSSize` have identical layout on arm64 macOS (both
/// `CGFloat = double` based). Re-exporting here keeps callers focused.
pub const NSRect = metal_api.CGRect;
pub const NSSize = metal_api.CGSize;
pub const NSPoint = metal_api.CGPoint;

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

/// Pump every queued event without blocking. Returns the number of
/// events dispatched this call. If `until_date` is `null`, this is a
/// pure poll — `nextEventMatchingMask:untilDate:` returns `nil`
/// immediately when the queue is empty. Phase 6 will optionally pass a
/// distant-future date to block, but Phase 1 always polls so the
/// outer frame loop stays in charge of cadence.
///
/// The autorelease pool is per-event so we don't accumulate event
/// objects across a frame. NSEvent has heavy retain/release traffic
/// internally and a missing pool is a slow leak.
pub fn pumpEvents(ns_app: objc.Id) u32 {
    assert(ns_app != null);

    const next_event = objc.sel("nextEventMatchingMask:untilDate:inMode:dequeue:");
    const send_event = objc.sel("sendEvent:");
    const update_windows = objc.sel("updateWindows");

    var dispatched: u32 = 0;
    var i: u32 = 0;
    while (i < limits.MAX_EVENTS_PER_PUMP) : (i += 1) {
        const inner_pool = pushAutoreleasePool();
        defer popAutoreleasePool(inner_pool);

        const event: objc.Id = objc.msg(objc.Id, ns_app, next_event, .{
            NS_EVENT_MASK_ANY,
            @as(?*anyopaque, null), // untilDate:nil → return immediately if empty
            NSDefaultRunLoopMode,
            @as(bool, true), // dequeue
        });

        if (event == null) break;

        objc.msg(void, ns_app, send_event, .{event});
        objc.msg0(void, ns_app, update_windows);
        dispatched += 1;
    }
    // If we hit the cap, we're under denial-of-service-style event
    // pressure; assert so we notice in dev. Production gameplay should
    // never come close.
    assert(i < limits.MAX_EVENTS_PER_PUMP);
    return dispatched;
}

// =============================================================================
// NSWindow
// =============================================================================

pub const WindowOptions = struct {
    title: [:0]const u8 = "gooey3",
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

/// Set the content view (e.g. our custom `GooeyInputView`).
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
///                 └─ "Quit gooey3" item (key equiv "q", action terminate:)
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
/// Phase 1 ships only the Quit item. Edit / Window / Help menus,
/// services, and the standard "Hide" / "Hide Others" / "Show All"
/// items can wait for Phase 7's UX polish pass.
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

    // Build NSStrings once so we don't repeat the dance below.
    const empty_string = makeUtf8String(ns_string_cls, string_with_utf8_sel, "");
    const quit_q_string = makeUtf8String(ns_string_cls, string_with_utf8_sel, "q");
    const quit_title = blk: {
        // "Quit <app_name>" — we build it on the stack via a fixed
        // buffer so we don't need an allocator. CLAUDE rule 4: cap.
        const PREFIX = "Quit ";
        const max_app_name = 64;
        var buf: [PREFIX.len + max_app_name + 1]u8 = undefined;
        assert(app_name.len <= max_app_name);
        @memcpy(buf[0..PREFIX.len], PREFIX);
        @memcpy(buf[PREFIX.len .. PREFIX.len + app_name.len], app_name);
        buf[PREFIX.len + app_name.len] = 0;
        const cstr: [*:0]const u8 = @ptrCast(&buf[0]);
        break :blk makeUtf8String(ns_string_cls, string_with_utf8_sel, cstr);
    };

    // 1. Root menu (the menubar itself). Title is irrelevant.
    const main_menu_alloc: objc.Id = objc.msg0(objc.Id, ns_menu_cls, alloc_sel);
    assert(main_menu_alloc != null);
    const main_menu: objc.Id = objc.msg0(objc.Id, main_menu_alloc, init_sel);
    assert(main_menu != null);

    // 2. Top-level menubar item (the App menu's host). Title is
    // ignored by AppKit for the leftmost (app) item.
    const app_item_alloc: objc.Id = objc.msg0(objc.Id, ns_menu_item_cls, alloc_sel);
    assert(app_item_alloc != null);
    const app_item: objc.Id = objc.msg(objc.Id, app_item_alloc, init_with_title_action_sel, .{
        empty_string,
        @as(?*anyopaque, null), // no action on the host item
        empty_string,
    });
    assert(app_item != null);

    // 3. App submenu — holds Quit (and, eventually, Hide / About / ...).
    const app_menu_alloc: objc.Id = objc.msg0(objc.Id, ns_menu_cls, alloc_sel);
    assert(app_menu_alloc != null);
    const app_menu: objc.Id = objc.msg0(objc.Id, app_menu_alloc, init_sel);
    assert(app_menu != null);

    // 4. Quit item. `terminate:` is the standard NSApplication action;
    // a nil target sends it up the responder chain to NSApp.
    const quit_alloc: objc.Id = objc.msg0(objc.Id, ns_menu_item_cls, alloc_sel);
    assert(quit_alloc != null);
    const terminate_sel = objc.sel("terminate:");
    const quit_item: objc.Id = objc.msg(objc.Id, quit_alloc, init_with_title_action_sel, .{
        quit_title,
        terminate_sel,
        quit_q_string,
    });
    assert(quit_item != null);

    // 5. Glue it all together: app_menu → app_item → main_menu → NSApp.
    objc.msg(void, app_menu, add_item_sel, .{quit_item});
    objc.msg(void, app_item, set_submenu_sel, .{app_menu});
    objc.msg(void, main_menu, add_item_sel, .{app_item});
    objc.msg(void, ns_app, set_main_menu_sel, .{main_menu});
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
