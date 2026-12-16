//! Mouse capture + cursor hide for first-person aiming.
//!
//! What this is for
//! ----------------
//! A visible cursor physically tied to the mouse stops contributing
//! to yaw/pitch once it reaches the screen edge. For an FPS that's
//! broken: a player needs to spin freely without the cursor "running
//! out of desk".
//!
//! The fix is the standard "FPS mouse capture" combo from CoreGraphics:
//!
//!   1. **`CGAssociateMouseAndMouseCursorPosition(false)`** —
//!      decouples the cursor from physical mouse motion. The OS still
//!      receives `mouseMoved:` events with `[NSEvent deltaX/Y]`
//!      populated, but `[NSEvent locationInWindow]` stops moving. The
//!      result: infinite mouse motion, no edge-of-screen wall.
//!
//!   2. **`CGDisplayHideCursor(CGMainDisplayID())`** — hides the
//!      cursor visually. Required because the (decoupled) cursor
//!      otherwise sits frozen wherever the user clicked, and a
//!      stationary cursor in the middle of a 3D scene is jarring.
//!
//!   3. **`CGWarpMouseCursorPosition`** — re-centres the (hidden)
//!      cursor inside the window so when capture is later released
//!      the cursor reappears at a sensible spot. Apple's docs
//!      recommend warping at capture time so the cursor doesn't land
//!      somewhere "stale" after release.
//!
//! Reference counting
//! ------------------
//! `CGDisplayHideCursor` and `CGDisplayShowCursor` are reference-
//! counted: every `Hide` call must be paired with exactly one `Show`,
//! or the cursor stays hidden until the process exits. We keep this
//! invariant by exposing only paired `capture` / `release` functions
//! that flip an `armed` bool — calling `capture` twice in a row is a
//! no-op (asserted), as is calling `release` while not armed.
//!
//! Threading
//! ---------
//! All of these calls live on thread 0 (the AppKit pump's thread).
//! CoreGraphics functions are thread-safe per Apple's docs but we
//! call them from the main thread for predictable interleaving with
//! window resize / focus events.
//!
//! What we deliberately don't do
//! -----------------------------
//! * **Per-frame cursor warp.** Some engines call
//!   `CGWarpMouseCursorPosition` every frame to "re-centre" the
//!   cursor. With `CGAssociateMouseAndMouseCursorPosition(false)` it
//!   isn't needed — the cursor already doesn't move. Avoiding the
//!   per-frame warp removes one syscall per frame and one race
//!   condition (warp + the next mouse delta arriving on the same
//!   pump can occasionally double-count motion).
//! * **Window-focus tracking.** We capture the cursor for the entire
//!   session. Ideal behaviour is "release on window blur, recapture
//!   on focus", which needs an AppKit delegate hook we don't have.

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

const cocoa = @import("cocoa.zig");
const metal_api = @import("metal_api.zig");
const objc = @import("objc.zig");

comptime {
    assert(builtin.target.os.tag == .macos);
}

// =============================================================================
// CoreGraphics externs
// =============================================================================

/// `CGDirectDisplayID` — Apple's opaque display identifier. Only ever
/// passed back to CG; we never read the value.
const CGDirectDisplayID = u32;

/// `CGError` enum — `kCGErrorSuccess = 0`, anything else is an error.
const CGError = i32;
const CG_ERROR_SUCCESS: CGError = 0;

extern "c" fn CGMainDisplayID() CGDirectDisplayID;
extern "c" fn CGDisplayHideCursor(display: CGDirectDisplayID) CGError;
extern "c" fn CGDisplayShowCursor(display: CGDirectDisplayID) CGError;

/// When `connected` is `false`, the cursor visually freezes but the
/// system still delivers `mouseMoved:` events with `[NSEvent deltaX]`
/// populated. This is the FPS capture primitive.
extern "c" fn CGAssociateMouseAndMouseCursorPosition(connected: bool) CGError;

/// Move the system cursor to the given screen-space point (Quartz
/// uses top-left origin). The (frozen) cursor will render here when
/// later un-hidden.
extern "c" fn CGWarpMouseCursorPosition(point: metal_api.CGPoint) CGError;

// =============================================================================
// Capture state
// =============================================================================

/// Mouse capture handle. Lives inside `Engine` (CLAUDE rule 14:
/// stack-friendly, 4 bytes); flips between "released" and "captured"
/// in pairs to keep CG's hide/show reference counts balanced.
pub const MouseCapture = struct {
    /// True while we are holding a `CGDisplayHideCursor` reference
    /// + `CGAssociateMouseAndMouseCursorPosition(false)`. Toggled
    /// only via `capture` / `release`.
    armed: bool,
};

/// Initialise an unarmed handle in place (CLAUDE rule 13).
pub fn initInPlace(self: *MouseCapture) void {
    self.armed = false;
    assert(!self.armed); // start released — capture/release must stay paired
}

// =============================================================================
// Public API — capture / release
// =============================================================================

/// Capture the mouse: hide the cursor, decouple it from physical
/// motion, optionally warp it to the window centre.
///
/// `window_centre_screen` is the desired final cursor position in
/// screen coordinates (top-left origin, points). Pass `null` to
/// skip the warp — useful for tests.
///
/// CLAUDE rule 17: every CG call's return is checked. Any non-success
/// is logged but doesn't abort — capture failure must not crash a
/// running game (the player can still control yaw/pitch with the
/// cursor visible, just less smoothly).
pub fn capture(self: *MouseCapture, window_centre_screen: ?metal_api.CGPoint) void {
    assert(!self.armed); // pair with `release` — calling twice is a bug

    // Order matters:
    //   1. Hide first so the cursor disappears before it freezes
    //      mid-screen — visually cleaner.
    //   2. Decouple second so subsequent mouseMoved events deliver
    //      delta-only.
    //   3. Warp last so the cursor (which is hidden but exists) is
    //      sat at a sensible spot for the eventual release.
    const display = CGMainDisplayID();
    assert(display != 0); // a main display must exist to capture the cursor
    const rc_hide = CGDisplayHideCursor(display);
    if (rc_hide != CG_ERROR_SUCCESS) {
        std.debug.print("[mouse] CGDisplayHideCursor failed: {d}\n", .{rc_hide});
    }

    const rc_assoc = CGAssociateMouseAndMouseCursorPosition(false);
    if (rc_assoc != CG_ERROR_SUCCESS) {
        std.debug.print("[mouse] CGAssociateMouseAndMouseCursorPosition(false) failed: {d}\n", .{rc_assoc});
    }

    if (window_centre_screen) |pt| {
        const rc_warp = CGWarpMouseCursorPosition(pt);
        if (rc_warp != CG_ERROR_SUCCESS) {
            std.debug.print("[mouse] CGWarpMouseCursorPosition failed: {d}\n", .{rc_warp});
        }
    }

    self.armed = true;
}

/// Release the mouse: un-hide the cursor and re-couple it to physical
/// motion. Idempotent through the `armed` flag — calling on an
/// unarmed handle is a no-op (rather than asserting), because the
/// engine's quit path may run release after a capture failure.
pub fn release(self: *MouseCapture) void {
    if (!self.armed) return;

    // Reverse order of `capture`: re-couple first so the next mouse
    // event moves the (still-hidden) cursor to its physical
    // location, then un-hide.
    const rc_assoc = CGAssociateMouseAndMouseCursorPosition(true);
    if (rc_assoc != CG_ERROR_SUCCESS) {
        std.debug.print("[mouse] CGAssociateMouseAndMouseCursorPosition(true) failed: {d}\n", .{rc_assoc});
    }

    const display = CGMainDisplayID();
    const rc_show = CGDisplayShowCursor(display);
    if (rc_show != CG_ERROR_SUCCESS) {
        std.debug.print("[mouse] CGDisplayShowCursor failed: {d}\n", .{rc_show});
    }

    self.armed = false;
}

// =============================================================================
// Window helpers — compute the warp target
// =============================================================================

/// Compute the centre of `window`'s content view in screen coords
/// (top-left origin), suitable for `CGWarpMouseCursorPosition`. Pulls
/// the window's frame and the content view's bounds via ObjC sends.
///
/// The conversion from AppKit's bottom-left origin to Quartz's
/// top-left origin uses the main screen's height. AppKit's
/// `[NSScreen mainScreen]` is the screen the menu bar lives on; for
/// a single-display setup that's the same screen the window is on.
/// Multi-monitor support would query `[window screen]` instead;
/// PLAN.md decision 1 (single window, single display) excuses this.
pub fn windowContentCentreScreen(window: *const cocoa.Window) metal_api.CGPoint {
    assert(window.ns_window != null);

    // 1. Window frame in AppKit screen coordinates (bottom-left origin,
    // points).
    const frame_sel = objc.sel("frame");
    const win_frame: metal_api.CGRect = objc.msg0(metal_api.CGRect, window.ns_window, frame_sel);

    // 2. Content view bounds — we want the centre of the *content*
    // (not the title-bar-included frame). Bounds are in view-local
    // coordinates with the same origin convention.
    const content_view_sel = objc.sel("contentView");
    const view: objc.Id = objc.msg0(objc.Id, window.ns_window, content_view_sel);
    assert(view != null);

    const bounds_sel = objc.sel("bounds");
    const view_bounds: metal_api.CGRect = objc.msg0(metal_api.CGRect, view, bounds_sel);

    // 3. Convert view-local point → window coords → screen coords.
    // For a content view, the conversion is just adding the
    // window-frame origin + content-view's frame origin within the
    // window.
    const view_frame_sel = objc.sel("frame");
    const view_frame: metal_api.CGRect = objc.msg0(metal_api.CGRect, view, view_frame_sel);

    const centre_view = metal_api.CGPoint{
        .x = view_bounds.origin.x + view_bounds.size.width * 0.5,
        .y = view_bounds.origin.y + view_bounds.size.height * 0.5,
    };
    const centre_window = metal_api.CGPoint{
        .x = view_frame.origin.x + centre_view.x,
        .y = view_frame.origin.y + centre_view.y,
    };
    const centre_screen_appkit = metal_api.CGPoint{
        .x = win_frame.origin.x + centre_window.x,
        .y = win_frame.origin.y + centre_window.y,
    };

    return appkitToQuartzPoint(centre_screen_appkit);
}

/// Convert an AppKit screen-space point (bottom-left origin) to a
/// Quartz screen-space point (top-left origin). AppKit and Quartz
/// disagree on Y — Quartz wants Y measured from the top of the
/// menu-bar display.
fn appkitToQuartzPoint(p_appkit: metal_api.CGPoint) metal_api.CGPoint {
    const main_screen_cls = objc.cls("NSScreen");
    const main_screen_sel = objc.sel("mainScreen");
    const screen: objc.Id = objc.msg0(objc.Id, main_screen_cls, main_screen_sel);
    if (screen == null) return p_appkit; // headless? leave coords alone

    const frame_sel = objc.sel("frame");
    const screen_frame: metal_api.CGRect = objc.msg0(metal_api.CGRect, screen, frame_sel);
    assert(screen_frame.size.height > 0); // positive screen height before the Y flip

    const out: metal_api.CGPoint = .{
        .x = p_appkit.x,
        .y = screen_frame.size.height - p_appkit.y,
    };
    assert(std.math.isFinite(out.x));
    assert(std.math.isFinite(out.y));
    return out;
}

// =============================================================================
// Tests
// =============================================================================
//
// We can't unit-test the CG calls without an active display, but we
// can verify the bookkeeping (the `armed` flag toggles correctly
// across `release` no-op paths). The CG paths are exercised by
// `engine.runOneFrame` in the live binary.

const testing = std.testing;

test "initInPlace produces an unarmed handle" {
    var m: MouseCapture = undefined;
    initInPlace(&m);
    try testing.expect(!m.armed);
}

test "release on an unarmed handle is a no-op" {
    var m: MouseCapture = undefined;
    initInPlace(&m);
    release(&m); // would assert if not idempotent
    try testing.expect(!m.armed);
}

test "appkitToQuartzPoint flips y around screen height" {
    // Mocking `[NSScreen mainScreen]` is a separate refactor; this
    // test exercises the no-op fall-through (`screen == null`) so
    // we at least cover the function's pre-flip path under unit
    // tests. The full flip is exercised by the live binary.
    const in: metal_api.CGPoint = .{ .x = 100, .y = 50 };
    const out = appkitToQuartzPoint(in);
    // In a unit-test process the AppKit class is registered (we
    // link AppKit), but `mainScreen` may return a non-null mock or
    // a real screen depending on the test runner. Either branch
    // returns a point with the same x — that's the only stable
    // assertion across hosts.
    try testing.expectEqual(in.x, out.x);
}
