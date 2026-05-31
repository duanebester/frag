//! NSView subclass that catches mouse + keyboard events and routes
//! them to a fixed-cap event ring.
//!
//! Phase 1 keeps the input pipeline deliberately simple:
//!
//!   - We do NOT use `IOHIDManager` (raw HID) yet — PLAN.md §10 lists
//!     it as a deferred optimisation.
//!   - We do NOT implement `NSTextInputClient` IME — gooey1's input
//!     view does, but for an FPS we don't need IME or marked text.
//!   - Mouse motion is reported as `delta` (relative) using
//!     `[NSEvent deltaX]` / `[NSEvent deltaY]`, which is what FPS
//!     camera code wants.
//!
//! Why we install an `NSTrackingArea`
//! ----------------------------------
//! By default AppKit only delivers `mouseDragged:` events (a button is
//! held). `mouseMoved:` requires either `setAcceptsMouseMovedEvents:YES`
//! on the window *plus* the view being first responder, or an
//! `NSTrackingArea` whose options include `NSTrackingMouseMoved`. We
//! choose the tracking area because:
//!
//!   1. It keeps the responsibility on the view, not the window. The
//!      window doesn't have to know that the view wants motion events.
//!   2. With `NSTrackingInVisibleRect`, AppKit re-derives the tracking
//!      rect on every layout pass — we never have to remove and re-add
//!      one when the window resizes.
//!
//! See `NSTrackingArea` documentation; `gooey/src/platform/macos/window.zig`
//! does the same dance via `zig-objc`.
//!
//! Threading: every callback below runs on thread 0 via the AppKit
//! event pump in `cocoa.zig`. We push events into a ring buffer that
//! the engine drains once per frame; the ring is single-producer
//! single-consumer because workers don't exist yet (Phase 3+).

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
// Event types
// =============================================================================

pub const EventTag = enum(u8) {
    key_down,
    key_up,
    mouse_move,
    mouse_button_down,
    mouse_button_up,
    scroll,
};

pub const KeyEvent = extern struct {
    /// Apple's `[NSEvent keyCode]` — a hardware-layout-keyed value
    /// roughly corresponding to USB HID usage page 0x07. We do not
    /// remap to a portable enum in Phase 1; that's Phase 7 input
    /// abstraction work.
    key_code: u16,
    is_repeat: bool,
    /// Modifier-flag bits (NSEventModifierFlags). Cmd+Q is detected
    /// as `key_code == kVK_ANSI_Q (0x0C)` AND `command` bit set.
    modifiers: u32,
};

pub const MouseMoveEvent = extern struct {
    /// Cursor in view-local *points* (origin top-left because we set
    /// `isFlipped` = true on the view).
    x: f64,
    y: f64,
    /// Relative motion in points since last event. FPS cameras read
    /// these and ignore (x, y).
    delta_x: f64,
    delta_y: f64,
};

pub const MouseButton = enum(u8) {
    left = 0,
    right = 1,
    middle = 2,
    other = 3,
};

pub const MouseButtonEvent = extern struct {
    button: MouseButton,
    x: f64,
    y: f64,
    click_count: u32,
};

pub const ScrollEvent = extern struct {
    delta_x: f64,
    delta_y: f64,
};

pub const Event = struct {
    tag: EventTag,
    data: extern union {
        key: KeyEvent,
        mouse_move: MouseMoveEvent,
        mouse_button: MouseButtonEvent,
        scroll: ScrollEvent,
    },
    /// `NSEvent.timestamp` converted to nanoseconds (mach scale), stamped
    /// when the event enters the ring. This is the *input side* of the
    /// PERF.md Tier 2 click-to-photon measurement: the engine threads the
    /// oldest fresh fire/look timestamp drained in a frame down to the
    /// present, where `telemetry/latency_stats.zig` subtracts it from the
    /// drawable's `presentedTime`. Defaults to 0 so the input_state test
    /// helpers (which synthesise events without a real NSEvent) keep
    /// compiling — 0 also reads as "no real timestamp" downstream.
    timestamp_ns: u64 = 0,
};

// =============================================================================
// Event ring
// =============================================================================

/// Fixed-capacity ring of input events. Single producer (the event
/// pump on thread 0) → single consumer (the engine frame loop, also
/// thread 0 in Phase 1). When workers exist (Phase 3+), the ring is
/// drained on thread 0 before sim runs and stays SPSC.
///
/// Sized by `limits.INPUT_RING_CAPACITY`, which is asserted
/// power-of-two at comptime so we can use `& MASK` for the wrap
/// instead of `%` (CLAUDE rule 20: avoid redundant computation in
/// hot paths — input push/pop runs on every event).
pub const EventRing = struct {
    buffer: [limits.INPUT_RING_CAPACITY]Event = undefined,
    write_index: u32 = 0,
    read_index: u32 = 0,
    /// We track dropped events separately so we can assert / log if a
    /// frame ever sees the cap. Real FPS gameplay will not.
    dropped_count: u32 = 0,

    /// Bitmask form of `INPUT_RING_CAPACITY - 1`. Power-of-two
    /// invariant lives in `limits.zig`; computed locally so the
    /// constant is alongside its use.
    const MASK: u32 = limits.INPUT_RING_CAPACITY - 1;

    pub fn push(self: *EventRing, event: Event) void {
        const next = (self.write_index + 1) & MASK;
        if (next == self.read_index) {
            // Full — drop. Asserted-on-empty in dev so we notice.
            self.dropped_count += 1;
            return;
        }
        self.buffer[self.write_index] = event;
        self.write_index = next;
    }

    pub fn pop(self: *EventRing) ?Event {
        if (self.read_index == self.write_index) return null;
        const event = self.buffer[self.read_index];
        self.read_index = (self.read_index + 1) & MASK;
        return event;
    }
};

// =============================================================================
// View class registration
// =============================================================================
//
// We register a single `GooeyInputView` class at startup. Each
// instance carries an ivar pointing at a `*Owner` defined here.
// The instance method implementations are plain C functions cast
// to `Imp`.

/// Per-view "owner" state. The view's `_owner` ivar stores a `*Owner`,
/// not an `id`; this lets us avoid bouncing through ObjC for state
/// access on the hot path of mouse-moved events.
pub const Owner = struct {
    ring: *EventRing,
    /// Cached so `mouseMoved:` doesn't have to query AppKit for the
    /// view's flipped flag on every event.
    is_flipped: bool = true,
    /// Reserved for future use — set true on Cmd+Q before we forward
    /// to NSApp `terminate:`. Phase 1 lets AppKit handle Cmd+Q.
    requested_close: bool = false,
};

var view_class: objc.Class = null;

const IVAR_OWNER_NAME: [*:0]const u8 = "_owner";

/// Register `GooeyInputView` with the runtime. Idempotent.
pub fn registerInputViewClass() void {
    if (view_class != null) return;

    const ns_view = objc.cls("NSView");
    const cls = objc.objc_allocateClassPair(ns_view, "GooeyInputView", 0);
    assert(cls != null);

    // Pointer-sized ivar holding the `*Owner`. Alignment 3 = 1 << 3 =
    // 8 bytes (arm64 pointer size). The type encoding "^v" = pointer
    // to void.
    const ok_ivar = objc.class_addIvar(cls, IVAR_OWNER_NAME, @sizeOf(*Owner), 3, "^v");
    assert(ok_ivar == objc.YES);

    addMethod(cls, "acceptsFirstResponder", @ptrCast(&acceptsFirstResponder), "B@:");
    addMethod(cls, "isFlipped", @ptrCast(&isFlipped), "B@:");

    addMethod(cls, "keyDown:", @ptrCast(&keyDown), "v@:@");
    addMethod(cls, "keyUp:", @ptrCast(&keyUp), "v@:@");

    addMethod(cls, "mouseMoved:", @ptrCast(&mouseMoved), "v@:@");
    addMethod(cls, "mouseDragged:", @ptrCast(&mouseMoved), "v@:@");
    addMethod(cls, "rightMouseDragged:", @ptrCast(&mouseMoved), "v@:@");
    addMethod(cls, "otherMouseDragged:", @ptrCast(&mouseMoved), "v@:@");

    addMethod(cls, "mouseDown:", @ptrCast(&mouseDown), "v@:@");
    addMethod(cls, "mouseUp:", @ptrCast(&mouseUp), "v@:@");
    addMethod(cls, "rightMouseDown:", @ptrCast(&mouseDown), "v@:@");
    addMethod(cls, "rightMouseUp:", @ptrCast(&mouseUp), "v@:@");
    addMethod(cls, "otherMouseDown:", @ptrCast(&mouseDown), "v@:@");
    addMethod(cls, "otherMouseUp:", @ptrCast(&mouseUp), "v@:@");

    addMethod(cls, "scrollWheel:", @ptrCast(&scrollWheel), "v@:@");

    objc.objc_registerClassPair(cls);
    view_class = cls;
}

// =============================================================================
// NSTrackingArea
// =============================================================================
//
// `NSTrackingAreaOptions` is a `NSUInteger` bitmask. Values copied
// verbatim from `<AppKit/NSTrackingArea.h>`.

const NS_TRACKING_MOUSE_ENTERED_AND_EXITED: u64 = 0x01;
const NS_TRACKING_MOUSE_MOVED: u64 = 0x02;
const NS_TRACKING_ACTIVE_IN_KEY_WINDOW: u64 = 0x20;
const NS_TRACKING_IN_VISIBLE_RECT: u64 = 0x200;

/// Install an `NSTrackingArea` on `view` so AppKit delivers
/// `mouseMoved:` regardless of button state. The area's rect is the
/// view's `bounds` at install time, but `NSTrackingInVisibleRect`
/// makes AppKit auto-resize it on every layout pass, so we never have
/// to remove and re-add it on window resize.
pub fn installTrackingArea(view: objc.Id) void {
    assert(view != null);

    const tracking_cls = objc.cls("NSTrackingArea");
    const alloc_sel = objc.sel("alloc");
    const init_sel = objc.sel("initWithRect:options:owner:userInfo:");
    const add_sel = objc.sel("addTrackingArea:");
    const bounds_sel = objc.sel("bounds");

    // The rect is ignored when `NSTrackingInVisibleRect` is set, but
    // AppKit asserts on a non-zero rect being passed in, so we forward
    // the view's current bounds.
    const bounds: metal_api.CGRect = objc.msg0(metal_api.CGRect, view, bounds_sel);

    const options: u64 =
        NS_TRACKING_MOUSE_MOVED |
        NS_TRACKING_MOUSE_ENTERED_AND_EXITED |
        NS_TRACKING_ACTIVE_IN_KEY_WINDOW |
        NS_TRACKING_IN_VISIBLE_RECT;

    const allocated: objc.Id = objc.msg0(objc.Id, tracking_cls, alloc_sel);
    assert(allocated != null);

    const tracking_area: objc.Id = objc.msg(objc.Id, allocated, init_sel, .{
        bounds,
        options,
        view, // owner — receives mouseEntered:/mouseMoved:/mouseExited:
        @as(?*anyopaque, null), // userInfo
    });
    assert(tracking_area != null);

    objc.msg(void, view, add_sel, .{tracking_area});
}

inline fn addMethod(
    cls: objc.Class,
    name: [*:0]const u8,
    imp: *const fn () callconv(.c) void,
    types: [*:0]const u8,
) void {
    const sel = objc.sel(name);
    const ok = objc.class_addMethod(cls, sel, @ptrCast(imp), types);
    assert(ok == objc.YES);
}

/// Instantiate the input view and bind it to `owner`. Caller retains
/// `owner` ownership; the view holds a non-owning pointer. The view
/// comes pre-wired with an `NSTrackingArea` so `mouseMoved:` fires
/// without requiring a button to be held — see the module docs.
pub fn createInputView(owner: *Owner, frame: metal_api.CGRect) objc.Id {
    assert(view_class != null);
    const alloc_sel = objc.sel("alloc");
    const init_with_frame_sel = objc.sel("initWithFrame:");

    const allocated: objc.Id = objc.msg0(objc.Id, view_class, alloc_sel);
    assert(allocated != null);

    const view: objc.Id = objc.msg(objc.Id, allocated, init_with_frame_sel, .{frame});
    assert(view != null);

    setOwnerIvar(view, owner);
    installTrackingArea(view);
    return view;
}

// =============================================================================
// Ivar helpers
// =============================================================================

extern "c" fn object_setInstanceVariable(
    obj: objc.Id,
    name: [*:0]const u8,
    value: ?*anyopaque,
) ?*anyopaque;

extern "c" fn object_getInstanceVariable(
    obj: objc.Id,
    name: [*:0]const u8,
    out_value: *?*anyopaque,
) ?*anyopaque;

fn setOwnerIvar(view: objc.Id, owner: *Owner) void {
    assert(view != null);
    _ = object_setInstanceVariable(view, IVAR_OWNER_NAME, @ptrCast(owner));
}

inline fn getOwner(view: objc.Id) ?*Owner {
    var raw: ?*anyopaque = null;
    _ = object_getInstanceVariable(view, IVAR_OWNER_NAME, &raw);
    if (raw == null) return null;
    return @ptrCast(@alignCast(raw));
}

// =============================================================================
// Method implementations (called from Objective-C runtime)
// =============================================================================
//
// The C-ABI signature for an Obj-C method is `(self, _cmd, ...)`. We
// take both as opaque `objc.Id` / `objc.Sel` and read the args we need
// off the NSEvent.

fn acceptsFirstResponder(_: objc.Id, _: objc.Sel) callconv(.c) bool {
    return true;
}

fn isFlipped(_: objc.Id, _: objc.Sel) callconv(.c) bool {
    // Origin in the top-left, matching screen coordinates and most
    // game/UI math. Without this, AppKit's bottom-left origin makes
    // the y-axis confusing.
    return true;
}

/// Convert `[NSEvent timestamp]` (seconds since boot, mach timebase) to
/// nanoseconds on the same scale `platform/clock.zig` produces. The
/// timebase ratio is already folded into the seconds value, so a bare
/// `* 1e9` is the correct conversion (see `clock.zig`'s header). Returns
/// 0 for the rare event that reports a non-positive timestamp, which the
/// latency correlator treats as "no real timestamp". PERF.md Tier 2.
fn eventTimestampNs(event: objc.Id) u64 {
    assert(event != null);
    const seconds: f64 = objc.msg0(f64, event, objc.sel("timestamp"));
    if (seconds > 0.0) return @intFromFloat(seconds * 1_000_000_000.0);
    return 0;
}

fn keyDown(self: objc.Id, _: objc.Sel, event: objc.Id) callconv(.c) void {
    pushKeyEvent(self, event, .key_down);
}

fn keyUp(self: objc.Id, _: objc.Sel, event: objc.Id) callconv(.c) void {
    pushKeyEvent(self, event, .key_up);
}

fn pushKeyEvent(self: objc.Id, event: objc.Id, tag: EventTag) void {
    const owner = getOwner(self) orelse return;
    if (event == null) return;

    const key_code_sel = objc.sel("keyCode");
    const modifiers_sel = objc.sel("modifierFlags");
    const is_repeat_sel = objc.sel("isARepeat");

    const key_code: u16 = objc.msg0(u16, event, key_code_sel);
    const modifiers: c_ulong = objc.msg0(c_ulong, event, modifiers_sel);
    const is_repeat: bool = objc.msg0(bool, event, is_repeat_sel);

    owner.ring.push(.{
        .tag = tag,
        .data = .{ .key = .{
            .key_code = key_code,
            .is_repeat = is_repeat,
            .modifiers = @truncate(modifiers),
        } },
        .timestamp_ns = eventTimestampNs(event),
    });
}

fn mouseMoved(self: objc.Id, _: objc.Sel, event: objc.Id) callconv(.c) void {
    const owner = getOwner(self) orelse return;
    if (event == null) return;

    const window_loc_sel = objc.sel("locationInWindow");
    const convert_sel = objc.sel("convertPoint:fromView:");
    const delta_x_sel = objc.sel("deltaX");
    const delta_y_sel = objc.sel("deltaY");

    const window_loc: metal_api.CGPoint = objc.msg0(metal_api.CGPoint, event, window_loc_sel);
    const view_loc: metal_api.CGPoint = objc.msg(metal_api.CGPoint, self, convert_sel, .{
        window_loc,
        @as(?*anyopaque, null),
    });
    const dx: f64 = objc.msg0(f64, event, delta_x_sel);
    const dy: f64 = objc.msg0(f64, event, delta_y_sel);

    owner.ring.push(.{
        .tag = .mouse_move,
        .data = .{ .mouse_move = .{
            .x = view_loc.x,
            .y = view_loc.y,
            .delta_x = dx,
            .delta_y = dy,
        } },
        .timestamp_ns = eventTimestampNs(event),
    });
}

fn mouseDown(self: objc.Id, _: objc.Sel, event: objc.Id) callconv(.c) void {
    pushMouseButton(self, event, .mouse_button_down);
}

fn mouseUp(self: objc.Id, _: objc.Sel, event: objc.Id) callconv(.c) void {
    pushMouseButton(self, event, .mouse_button_up);
}

fn pushMouseButton(self: objc.Id, event: objc.Id, tag: EventTag) void {
    const owner = getOwner(self) orelse return;
    if (event == null) return;

    const button_number_sel = objc.sel("buttonNumber");
    const click_count_sel = objc.sel("clickCount");
    const window_loc_sel = objc.sel("locationInWindow");
    const convert_sel = objc.sel("convertPoint:fromView:");

    const button_number: c_long = objc.msg0(c_long, event, button_number_sel);
    const click_count: c_long = objc.msg0(c_long, event, click_count_sel);
    const window_loc: metal_api.CGPoint = objc.msg0(metal_api.CGPoint, event, window_loc_sel);
    const view_loc: metal_api.CGPoint = objc.msg(metal_api.CGPoint, self, convert_sel, .{
        window_loc,
        @as(?*anyopaque, null),
    });

    const button: MouseButton = switch (button_number) {
        0 => .left,
        1 => .right,
        2 => .middle,
        else => .other,
    };

    owner.ring.push(.{
        .tag = tag,
        .data = .{ .mouse_button = .{
            .button = button,
            .x = view_loc.x,
            .y = view_loc.y,
            .click_count = @intCast(@max(0, click_count)),
        } },
        .timestamp_ns = eventTimestampNs(event),
    });
}

fn scrollWheel(self: objc.Id, _: objc.Sel, event: objc.Id) callconv(.c) void {
    const owner = getOwner(self) orelse return;
    if (event == null) return;

    const dx_sel = objc.sel("scrollingDeltaX");
    const dy_sel = objc.sel("scrollingDeltaY");
    const dx: f64 = objc.msg0(f64, event, dx_sel);
    const dy: f64 = objc.msg0(f64, event, dy_sel);

    owner.ring.push(.{
        .tag = .scroll,
        .data = .{ .scroll = .{ .delta_x = dx, .delta_y = dy } },
        .timestamp_ns = eventTimestampNs(event),
    });
}
