//! CADisplayLink-driven frame pacing for gooey3 (PERF.md lever 2 / §9).
//!
//! Lever 2 replaces the hand-rolled poll loop (`while (runOneFrame) {}`
//! plus `cocoa.pumpEvents`) with the compositor-native pacing signal.
//! A `CADisplayLink` created from the content view fires a `step:`
//! callback on the main run loop once per vsync; we run one whole frame
//! per fire. `[NSApp run]` (see `cocoa.runMainLoop`) pumps AppKit events
//! natively around those fires, so input lands in the ring before the
//! drain and the present lands right on the compositor's pacing tick.
//!
//! Why CADisplayLink, not CVDisplayLink
//! ------------------------------------
//! CVDisplayLink is the older API, deprecated as of macOS 15. Apple's
//! documented replacement is `-[NSView displayLinkWithTarget:selector:]`,
//! which returns a `CADisplayLink` (macOS 14+) wired into WindowServer's
//! frame scheduler. gooey3 renders on the main thread, so CVDisplayLink's
//! one advantage (a dedicated render thread) doesn't apply — it would
//! leave us with a deprecated primitive and a cross-thread bounce for no
//! gain. See PERF_FINDINGS §9 for the full decision record.
//!
//! Minimum OS
//! ----------
//! `-[NSView displayLinkWithTarget:selector:]` is macOS 14+. This is the
//! engine's first hard OS-floor constraint; PLAN pins none below it.
//! Running on macOS < 14 raises an unrecognised-selector exception at
//! `createForView` (the `assert(link != null)` would not even be reached).
//!
//! Threading
//! ---------
//! The link is added to the *main* run loop, so `step:` always fires on
//! thread 0 — the same thread that owns AppKit, the input ring drain, and
//! `Engine.running`. No atomics, no thread hop. The decoupled `Owner`
//! (a callback + context, not a `*Engine`) keeps this module free of an
//! `engine.zig` import cycle, the same pattern as `app_delegate.zig`.

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

const objc = @import("objc.zig");
const cocoa = @import("cocoa.zig");

comptime {
    assert(builtin.target.os.tag == .macos);
}

// =============================================================================
// Foundation constants
// =============================================================================

/// `NSRunLoopCommonModes` is an `NSString *` exported by Foundation.
/// Reading this `extern var` yields the string `id` (the C symbol is the
/// pointer variable itself), the same dance `cocoa.zig` uses for run-loop
/// mode constants. We add the link to *common* modes (not default) so it
/// keeps firing during AppKit tracking loops — e.g. a live window resize,
/// which the engine handles via `ensureDepthTexture` rather than stalling.
extern "c" var NSRunLoopCommonModes: ?*anyopaque;

// =============================================================================
// Owner — what the display-link target calls back through
// =============================================================================

/// Per-target state. The target's `_owner` ivar holds a `*Owner`, which
/// carries an opaque step callback (so this module never imports
/// `engine.zig`) plus the `NSApp` to stop when the callback asks to quit.
pub const Owner = struct {
    /// Run one frame. Returns `true` to keep going, `false` to stop the
    /// run loop. Invoked once per vsync from `step:`.
    step_fn: *const fn (context: *anyopaque) bool,

    /// Opaque pointer forwarded to `step_fn` — the `*Engine` in practice.
    context: *anyopaque,

    /// The shared `NSApp`, stopped via `cocoa.stopMainLoop` when `step_fn`
    /// returns `false`.
    ns_app: objc.Id,

    /// Set once on the first stop so a `step:` that races the run loop's
    /// unwind (one more vsync tick can fire before `[NSApp run]` returns)
    /// is an idempotent no-op rather than a second stop + wake event.
    stopped: bool = false,
};

// =============================================================================
// Class registration
// =============================================================================

var target_class: objc.Class = null;

const IVAR_OWNER_NAME: [*:0]const u8 = "_owner";

/// Register `GooeyDisplayLinkTarget` with the runtime. Idempotent.
pub fn registerTargetClass() void {
    if (target_class != null) return;

    const ns_object = objc.cls("NSObject");
    const cls = objc.objc_allocateClassPair(ns_object, "GooeyDisplayLinkTarget", 0);
    assert(cls != null);

    // Pointer-sized ivar for `*Owner`. Alignment 3 = 1 << 3 = 8 bytes
    // (arm64 pointer); type encoding "^v" = pointer to void.
    const ok_ivar = objc.class_addIvar(cls, IVAR_OWNER_NAME, @sizeOf(*Owner), 3, "^v");
    assert(ok_ivar == objc.YES);

    // `step:` receives the CADisplayLink as its argument — encoding
    // "v@:@" (void return; self, _cmd, id sender).
    addMethod(cls, "step:", @ptrCast(&step), "v@:@");

    objc.objc_registerClassPair(cls);
    target_class = cls;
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

/// Allocate, init, and bind a `GooeyDisplayLinkTarget` to `owner`. Caller
/// retains `owner`; the target stores a non-owning pointer. The returned
/// target is retained by the CADisplayLink once `createForView` links it.
pub fn createTarget(owner: *Owner) objc.Id {
    assert(target_class != null);

    const alloc_sel = objc.sel("alloc");
    const init_sel = objc.sel("init");

    const allocated: objc.Id = objc.msg0(objc.Id, target_class, alloc_sel);
    assert(allocated != null);
    const target: objc.Id = objc.msg0(objc.Id, allocated, init_sel);
    assert(target != null);

    setOwnerIvar(target, owner);
    return target;
}

// =============================================================================
// CADisplayLink lifecycle
// =============================================================================

/// Create a `CADisplayLink` from the content view, targeting `target`'s
/// `step:` selector. macOS 14+ only (see module header). The returned
/// link is autoreleased; `addToMainRunLoop` retains it.
pub fn createForView(ns_view: objc.Id, target: objc.Id) objc.Id {
    assert(ns_view != null);
    assert(target != null);

    const make = objc.sel("displayLinkWithTarget:selector:");
    const step_sel = objc.sel("step:");
    const link: objc.Id = objc.msg(objc.Id, ns_view, make, .{ target, step_sel });
    assert(link != null);
    return link;
}

/// Add `link` to the current (main) run loop in common modes. The run
/// loop retains the link, so it survives once the caller's autorelease
/// pool drains.
pub fn addToMainRunLoop(link: objc.Id) void {
    assert(link != null);

    const ns_run_loop = objc.cls("NSRunLoop");
    const current = objc.sel("currentRunLoop");
    const run_loop: objc.Id = objc.msg0(objc.Id, ns_run_loop, current);
    assert(run_loop != null);

    const add = objc.sel("addToRunLoop:forMode:");
    objc.msg(void, link, add, .{ run_loop, NSRunLoopCommonModes });
}

/// Stop the link from firing and remove it from every run loop. Safe to
/// call once `[NSApp run]` has returned — no callback can be in flight.
pub fn invalidate(link: objc.Id) void {
    assert(link != null);
    objc.msg0(void, link, objc.sel("invalidate"));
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

fn setOwnerIvar(target: objc.Id, owner: *Owner) void {
    assert(target != null);
    _ = object_setInstanceVariable(target, IVAR_OWNER_NAME, @ptrCast(owner));
}

inline fn getOwner(target: objc.Id) ?*Owner {
    var raw: ?*anyopaque = null;
    _ = object_getInstanceVariable(target, IVAR_OWNER_NAME, &raw);
    if (raw == null) return null;
    return @ptrCast(@alignCast(raw));
}

// =============================================================================
// Display-link callback (called from the Objective-C runtime each vsync)
// =============================================================================

/// `step:` — fires once per vsync on the main run loop. Runs one frame
/// through the owner's callback; if it asks to stop (the quit path flipped
/// `running` false), tears the run loop down exactly once.
///
/// The `sender` (the CADisplayLink) is ignored today. Its `targetTimestamp`
/// is the scanout deadline lever 2 could present against in a later pass;
/// for now the render path's existing vsync coupling carries the cadence.
fn step(
    self: objc.Id,
    _: objc.Sel,
    _: objc.Id,
) callconv(.c) void {
    const owner = getOwner(self) orelse return;

    // A vsync tick can still fire between the stop request and `[NSApp
    // run]` actually unwinding; collapse that to a no-op.
    if (owner.stopped) return;

    const keep_running = owner.step_fn(owner.context);
    if (keep_running) return;

    owner.stopped = true;
    cocoa.stopMainLoop(owner.ns_app);
}
