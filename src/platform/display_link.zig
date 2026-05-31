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

const clock = @import("clock.zig");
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
    /// run loop. Invoked once per vsync from `step:`. `target_timestamp_s`
    /// is the scanout deadline of the frame this tick renders (lever 5a,
    /// §11): a `CACurrentMediaTime()`-timebase instant the frame loop
    /// threads down to `presentDrawable:atTime:`. The callback signature
    /// (rather than an `Owner` field) keeps the value flowing through the
    /// same opaque indirection that breaks the `engine.zig` import cycle.
    step_fn: *const fn (context: *anyopaque, target_timestamp_s: f64) bool,

    /// Opaque pointer forwarded to `step_fn` — the `*Engine` in practice.
    context: *anyopaque,

    /// The shared `NSApp`, stopped via `cocoa.stopMainLoop` when `step_fn`
    /// returns `false`.
    ns_app: objc.Id,

    /// Set once on the first stop so a `step:` that races the run loop's
    /// unwind (one more vsync tick can fire before `[NSApp run]` returns)
    /// is an idempotent no-op rather than a second stop + wake event.
    stopped: bool = false,

    /// Newest scanout deadline forwarded so far (lever 5a). Seeds the
    /// monotonic assertion in `dispatch`: `CACurrentMediaTime()` never
    /// rewinds and a lever-3 link rebuild keeps the same timebase, so the
    /// deadline only ever advances. Starts at 0 — below any real
    /// boot-relative timestamp — so the first tick passes by construction.
    last_target_timestamp_s: f64 = 0,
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

/// `step:` — fires once per vsync on the main run loop. Reads the frame's
/// scanout deadline off the `sender` and runs one frame through the
/// owner's callback (via `dispatch`); if it asks to stop (the quit path
/// flipped `running` false), tears the run loop down exactly once.
///
/// Lever 5a (§11): `sender.targetTimestamp` is the time the frame we render
/// in this callback is scheduled to scan out, in the `CACurrentMediaTime()`
/// timebase — the same mach-derived clock `clock.nowSeconds()` reads, so
/// the two are directly comparable. We forward it down to
/// `presentDrawable:atTime:` so the compositor schedules scanout against
/// the deadline rather than "next vsync after commit." A null `sender`
/// (defensive — the runtime always passes the live link) yields 0, which
/// `presentDrawable:atTime:` treats as "present ASAP," exactly the
/// pre-lever-5a behaviour.
///
/// The ObjC `targetTimestamp` read is the only part of this seam that
/// cannot run in a unit test (it needs a live CADisplayLink); everything
/// after it lives in `dispatch`, which the tests drive directly.
fn step(
    self: objc.Id,
    _: objc.Sel,
    sender: objc.Id,
) callconv(.c) void {
    // The runtime only dispatches an instance method on a live object;
    // `getOwner` still guards the ivar read, but state the invariant.
    assert(self != null);
    const owner = getOwner(self) orelse return;

    const target_timestamp_s: f64 = if (sender != null)
        objc.msg0(f64, sender, objc.sel("targetTimestamp"))
    else
        0;

    // The deadline is the *next* frame's display time, so it sits ahead
    // of now per Apple's CADisplayLink contract. Debug-only (device runs
    // ReleaseFast, where `assert` is a no-op), so a late OS delivery can
    // never crash a shipping session — it only catches a broken timebase
    // assumption during development.
    if (sender != null) assert(target_timestamp_s >= clock.nowSeconds());

    dispatch(owner, target_timestamp_s);
}

/// The testable half of `step:` — everything after the ObjC
/// `targetTimestamp` read. Forwards one tick (with its scanout deadline)
/// through the owner's opaque callback and handles the one-shot stop.
/// Split out so a unit test can drive the value path with synthetic
/// deadlines without synthesizing a CADisplayLink (lever 5a, step 3).
fn dispatch(owner: *Owner, target_timestamp_s: f64) void {
    // A vsync tick can still fire between the stop request and `[NSApp
    // run]` actually unwinding; collapse that to a no-op.
    if (owner.stopped) return;

    // Monotonic by construction (see `last_target_timestamp_s`); a
    // regression here means the timebase assumption that lets us present
    // against the deadline has broken.
    assert(target_timestamp_s >= owner.last_target_timestamp_s);
    owner.last_target_timestamp_s = target_timestamp_s;

    const keep_running = owner.step_fn(owner.context, target_timestamp_s);
    if (keep_running) return;

    // Stop path: reached only when the frame asked to quit, and the run
    // loop we tear down is the one carried on the owner.
    assert(owner.ns_app != null);
    owner.stopped = true;
    cocoa.stopMainLoop(owner.ns_app);
}

// =============================================================================
// Tests
// =============================================================================

/// Records the deadline each `step_fn` call receives, so a test can assert
/// the value forwarded by `dispatch` matches what was fed in.
const DeadlineRecorder = struct {
    last_seen_s: f64,
    calls: u32,
};

/// A `step_fn` that stashes the forwarded deadline and keeps the loop
/// running (return `true`), so `dispatch` never reaches the stop path —
/// the test's `ns_app` is `null` and must not be dereferenced.
fn recordDeadline(context: *anyopaque, target_timestamp_s: f64) bool {
    const rec: *DeadlineRecorder = @ptrCast(@alignCast(context));
    rec.last_seen_s = target_timestamp_s;
    rec.calls += 1;
    return true;
}

test "dispatch forwards the scanout deadline through the owner thunk" {
    // Goal: the `targetTimestamp` the ObjC `step:` shim reads off the
    // CADisplayLink must survive the `Owner.step_fn` indirection
    // unmodified, and two successive ticks must forward two distinct,
    // increasing deadlines (the monotonic contract `dispatch` asserts).
    //
    // Methodology: synthesizing a CADisplayLink that answers
    // `targetTimestamp` is not worth the runtime gymnastics, so we drive
    // `dispatch` directly — the exact value path `step:` hands it after
    // its one `objc.msg0` read — with two synthetic deadlines.
    var rec: DeadlineRecorder = .{ .last_seen_s = -1, .calls = 0 };
    var owner: Owner = .{
        .step_fn = &recordDeadline,
        .context = &rec,
        // Never dereferenced: `recordDeadline` returns `true`, so the
        // stop path (the only `ns_app` consumer) is unreachable here.
        .ns_app = null,
    };

    dispatch(&owner, 100.0);
    try std.testing.expectEqual(@as(u32, 1), rec.calls);
    try std.testing.expectEqual(@as(f64, 100.0), rec.last_seen_s);
    try std.testing.expectEqual(@as(f64, 100.0), owner.last_target_timestamp_s);

    dispatch(&owner, 200.0);
    try std.testing.expectEqual(@as(u32, 2), rec.calls);
    try std.testing.expectEqual(@as(f64, 200.0), rec.last_seen_s);
    try std.testing.expectEqual(@as(f64, 200.0), owner.last_target_timestamp_s);
}

test "dispatch is an idempotent no-op once stopped" {
    // Goal: a vsync tick that lands after the run loop began unwinding
    // (the `stopped` race the field documents) must not re-enter the
    // callback or re-stop. Methodology: pre-set `stopped`, dispatch a
    // tick, and confirm the recorder never fired.
    var rec: DeadlineRecorder = .{ .last_seen_s = -1, .calls = 0 };
    var owner: Owner = .{
        .step_fn = &recordDeadline,
        .context = &rec,
        .ns_app = null,
        .stopped = true,
    };

    dispatch(&owner, 100.0);
    try std.testing.expectEqual(@as(u32, 0), rec.calls);
}
