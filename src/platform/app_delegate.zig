//! Cmd+Q / close-button → clean-exit plumbing.
//!
//! Two delegate callbacks — one on NSApp, one on NSWindow — are each
//! invited to *cancel* the system-driven exit. We do exactly that, flip
//! a shared `running` flag, and let our own run loop unwind through
//! `Engine.run`, which gives the frame loop a seam to drain in-flight
//! Metal command buffers before the device tears down.
//!
//! Why one class for two delegate roles
//! ------------------------------------
//! `NSApplicationDelegate` and `NSWindowDelegate` are *informal*
//! protocols on AppKit — no inheritance constraint and no selector
//! overlap between `applicationShouldTerminate:` (NSApp) and
//! `windowShouldClose:` (NSWindow). One class responding to both is
//! idiomatic and saves a second ivar bag.
//!
//! Why we don't override `terminate:`
//! ----------------------------------
//! Replacing `-[NSApplication terminate:]` would fight the system —
//! AppKit calls it from menu items, the Dock, logout, and `launchctl`.
//! Returning `NSTerminateCancel` from `applicationShouldTerminate:` is
//! the documented way to veto the OS exit path while staying polite to
//! every caller.
//!
//! Threading: AppKit fires both callbacks on thread 0 (the event-pump
//! thread), so the write to `engine.running` is single-threaded — no
//! atomic needed.

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

const objc = @import("objc.zig");

comptime {
    assert(builtin.target.os.tag.isDarwin());
}

// `NSApplicationTerminateReply` is an `NSUInteger` (`c_ulong` on arm64).
// Values from `<AppKit/NSApplication.h>`.
const NS_TERMINATE_CANCEL: c_ulong = 0;
const NS_TERMINATE_NOW: c_ulong = 1;

// =============================================================================
// Owner — what the delegate writes back through
// =============================================================================

/// Per-delegate state. The delegate's `_owner` ivar holds a `*Owner`,
/// and the owner holds a non-owning pointer to the engine's
/// `running: bool` field. This keeps the delegate decoupled from the
/// `Engine` type and avoids an `engine.zig` ↔ `app_delegate.zig`
/// import cycle.
pub const Owner = struct {
    /// Pointed at `Engine.running`. Set to `false` by either
    /// `applicationShouldTerminate:` or `windowShouldClose:`.
    running: *bool,

    /// Optional hook fired from `windowDidEnterFullScreen:`. Native
    /// fullscreen reparents the content view onto its own Space, breaking
    /// the tracking area / first responder and the drawable size; the
    /// engine wires this to re-establish all three after the transition
    /// completes. Null until the engine sets it, and only ever invoked on
    /// thread 0 (AppKit delegate callbacks fire there), so the `context`
    /// deref needs no synchronisation.
    entered_fullscreen_fn: ?*const fn (context: *anyopaque) void = null,

    /// Opaque pointer forwarded to `entered_fullscreen_fn` — the
    /// `*Engine` in practice. Decoupled to avoid an `engine.zig` import
    /// cycle, the same pattern as `display_link.Owner`.
    entered_fullscreen_context: ?*anyopaque = null,
};

// =============================================================================
// Class registration
// =============================================================================

var delegate_class: objc.Class = null;

const IVAR_OWNER_NAME: [*:0]const u8 = "_owner";

/// Register `FragAppDelegate` with the runtime. Idempotent.
pub fn registerDelegateClass() void {
    if (delegate_class != null) return;

    const ns_object = objc.cls("NSObject");
    const cls = objc.objc_allocateClassPair(ns_object, "FragAppDelegate", 0);
    assert(cls != null);

    // Pointer-sized ivar for `*Owner`. Alignment 3 = 1 << 3 = 8 bytes;
    // type encoding "^v" = pointer to void.
    const ok_ivar = objc.class_addIvar(cls, IVAR_OWNER_NAME, @sizeOf(*Owner), 3, "^v");
    assert(ok_ivar == objc.YES);

    // NSApplicationDelegate: returns `NSUInteger`, encoding "L@:@"
    // (unsigned long, self, _cmd, sender).
    objc.addMethod(cls, "applicationShouldTerminate:", @ptrCast(&applicationShouldTerminate), "L@:@");

    // NSWindowDelegate: returns BOOL, encoding "B@:@".
    objc.addMethod(cls, "windowShouldClose:", @ptrCast(&windowShouldClose), "B@:@");

    // NSWindowDelegate fullscreen notification: void return, lone
    // `NSNotification *` argument, encoding "v@:@".
    objc.addMethod(cls, "windowDidEnterFullScreen:", @ptrCast(&windowDidEnterFullScreen), "v@:@");

    objc.objc_registerClassPair(cls);
    delegate_class = cls;
}

/// Allocate, init, and bind a `FragAppDelegate` to `owner`. Caller
/// retains `owner`; the delegate stores a non-owning pointer.
pub fn createDelegate(owner: *Owner) objc.Id {
    assert(delegate_class != null);

    const alloc_sel = objc.sel("alloc");
    const init_sel = objc.sel("init");

    const allocated: objc.Id = objc.msg0(objc.Id, delegate_class, alloc_sel);
    assert(allocated != null);
    const delegate: objc.Id = objc.msg0(objc.Id, allocated, init_sel);
    assert(delegate != null);

    setOwnerIvar(delegate, owner);
    return delegate;
}

// =============================================================================
// Ivar helpers
// =============================================================================

fn setOwnerIvar(delegate: objc.Id, owner: *Owner) void {
    objc.setIvar(delegate, IVAR_OWNER_NAME, @ptrCast(owner));
}

inline fn getOwner(delegate: objc.Id) ?*Owner {
    const raw = objc.getIvar(delegate, IVAR_OWNER_NAME) orelse return null;
    return @ptrCast(@alignCast(raw));
}

// =============================================================================
// Delegate methods (called from the Objective-C runtime)
// =============================================================================

/// Cmd+Q, the Dock "Quit" item, the menu bar "Quit" item, and
/// `launchctl kill SIGTERM` all funnel into `[NSApp terminate:]`,
/// which calls this method first. Returning `NSTerminateCancel`
/// tells AppKit *not* to call `exit(0)` for us — we'll exit through
/// our own run loop instead, which gives the shutdown path a place to
/// wait on the last command buffer before releasing the Metal device.
fn applicationShouldTerminate(
    self: objc.Id,
    _: objc.Sel,
    _: objc.Id,
) callconv(.c) c_ulong {
    const owner = getOwner(self) orelse return NS_TERMINATE_NOW;
    owner.running.* = false;
    return NS_TERMINATE_CANCEL;
}

/// Red close button + Cmd+W route here. Same flag, but we return
/// `false` so AppKit leaves the window in place — our run loop's
/// next iteration will see `running == false`, fall out of
/// `Engine.run`, and the cleanup path tears the window down in the
/// right order (drain + release the Metal pipeline, then destroy the
/// engine).
fn windowShouldClose(
    self: objc.Id,
    _: objc.Sel,
    _: objc.Id,
) callconv(.c) bool {
    const owner = getOwner(self) orelse return true;
    owner.running.* = false;
    return false;
}

/// `windowDidEnterFullScreen:` — AppKit fires this once the native
/// fullscreen transition (and its Space-switch animation) has fully
/// settled. The transition reparents the content view,
/// which silently breaks the `FragInputView` tracking area + first
/// responder (so mouse-look stops) and leaves the Metal drawable at the
/// old windowed size. We forward to the engine's hook so it can
/// re-establish all three; doing it here — *after* the transition, not
/// mid-`initInPlace` — is what makes the second attempt correct.
///
/// The notification argument is ignored: it only carries the window we
/// already reach through the owner's engine context.
fn windowDidEnterFullScreen(
    self: objc.Id,
    _: objc.Sel,
    _: objc.Id,
) callconv(.c) void {
    const owner = getOwner(self) orelse return;
    const callback = owner.entered_fullscreen_fn orelse return;
    const context = owner.entered_fullscreen_context orelse return;
    callback(context);
}
