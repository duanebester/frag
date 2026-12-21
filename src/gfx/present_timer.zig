//! Click-to-photon present timer — attaches an `addPresentedHandler:`
//! block to each frame's `MTLDrawable` and feeds its `presentedTime`
//! into a `telemetry/latency_stats.zig` ring. perf tier 2 (photon
//! side).
//!
//! What this measures
//! ------------------
//! `id<MTLDrawable>` exposes `presentedTime` (CFTimeInterval, mach
//! timebase) — the wall-clock instant the drawable actually scanned
//! out, valid only *after* it has been presented. `addPresentedHandler:`
//! fires a block on a Metal-owned thread at that instant; the block
//! reads `presentedTime` and pushes it onto the photon ring. The engine
//! pairs it with the input timestamp the frame carried to get
//! click-to-photon latency (see `latency_stats.zig`).
//!
//! Why this mirrors `gpu_timer.zig` exactly
//! -----------------------------------------
//! Same constraints, same solution: no block runtime (CLAUDE rule 12),
//! so we hand-build a **global** zero-capture block per the clang Block
//! ABI (a capturing block would be `Block_copy`'d to the heap every
//! frame — CLAUDE rule 2 forbids that). The target ring lives in a
//! module global set once by `bind()`, sound because the engine has
//! exactly one renderer (`limits.MAX_WINDOWS == 1`). The selectors used
//! off-thread are resolved on the main thread in `bind()`; the handler
//! never calls `objc.sel` (its cache is not thread-safe). See
//! `gpu_timer.zig`'s header for the full rationale — this is the same
//! pattern pointed at a drawable instead of a command buffer.
//!
//! The 1:1 invariant (why `attach` also enqueues the pending input)
//! ----------------------------------------------------------------
//! `latency_stats` pairs photon samples with pending input timestamps
//! FIFO, so there must be **exactly one** pending-input enqueue per
//! present. `attach` does both together — enqueue the frame's input
//! timestamp *and* register the present handler — on the single present
//! path, so the two can never desync (a dropped `nextDrawable` calls
//! neither). The enqueue is a main-thread-only FIFO write; the handler's
//! push is the cross-thread atomic. See `latency_stats.zig`'s header.

const std = @import("std");
const assert = std.debug.assert;

const objc = @import("../platform/objc.zig");
const latency_stats = @import("../telemetry/latency_stats.zig");

// =============================================================================
// Objective-C Block ABI (clang libclosure) — identical to gpu_timer.zig
// =============================================================================

/// `BLOCK_IS_GLOBAL` — marks a block as a process-global literal that
/// the runtime never heap-copies or frees. See `Block_private.h`.
const BLOCK_IS_GLOBAL: c_int = 1 << 28;

/// `_NSConcreteGlobalBlock` — the class (`isa`) every global block
/// points at. Exported by libSystem's libclosure. We only take its
/// address; its contents are opaque to us.
extern var _NSConcreteGlobalBlock: anyopaque;

/// `Block_descriptor_1` for a block with no copy/dispose helpers and no
/// signature — just the reserved word and the literal size.
const BlockDescriptor = extern struct {
    reserved: c_ulong,
    size: c_ulong,
};

/// `Block_layout` for our zero-capture present handler. Field order and
/// types are load-bearing — they must match the ABI exactly or the
/// runtime reads `invoke` from the wrong offset and jumps into garbage.
const BlockLayout = extern struct {
    isa: ?*anyopaque,
    flags: c_int,
    reserved: c_int,
    invoke: *const fn (?*anyopaque, objc.Id) callconv(.c) void,
    descriptor: *const BlockDescriptor,
};

// =============================================================================
// Module state (single renderer — see file header)
// =============================================================================

/// The target ring. Written on the main thread by `bind`/`unbind`, read
/// on the Metal present-handler thread by `invoke`. Atomic so the
/// cross-thread handoff is a defined race-free publish, and so
/// `unbind()` during teardown is observed promptly by any in-flight
/// handler (which then no-ops on the null load).
var ring: std.atomic.Value(?*latency_stats.LatencyStats) = .init(null);

/// Selectors resolved once on the main thread in `bind()`. The handler
/// reads these read-only — it must not call `objc.sel` itself.
var sel_presented_time: objc.Sel = null;
var sel_add_presented: objc.Sel = null;

var descriptor: BlockDescriptor = .{ .reserved = 0, .size = @sizeOf(BlockLayout) };

/// The one global block literal, reused every frame. `isa` is filled in
/// by `bind()` because the address of `_NSConcreteGlobalBlock` is a
/// load-time relocation, not a comptime constant.
var present_block: BlockLayout = .{
    .isa = null,
    .flags = BLOCK_IS_GLOBAL,
    .reserved = 0,
    .invoke = onPresented,
    .descriptor = &descriptor,
};

// =============================================================================
// API
// =============================================================================

/// Wire the timer to a `LatencyStats` ring and resolve the selectors
/// used off-thread. Call once at engine init, on the main thread, after
/// `objc` is usable. Idempotent.
pub fn bind(stats: *latency_stats.LatencyStats) void {
    // Resolve every selector the handler needs *here*, on the main
    // thread, so `invoke` never touches the non-thread-safe selector
    // cache.
    sel_presented_time = objc.sel("presentedTime");
    sel_add_presented = objc.sel("addPresentedHandler:");
    assert(sel_presented_time != null);
    assert(sel_add_presented != null);

    // The block's class pointer is a load-time symbol address.
    present_block.isa = @ptrCast(&_NSConcreteGlobalBlock);

    ring.store(stats, .release);
}

/// Detach the timer. Call during teardown *before* the `LatencyStats`
/// ring's backing memory goes away, so a handler that fires for an
/// in-flight drawable reads null and no-ops instead of touching freed
/// memory.
pub fn unbind() void {
    ring.store(null, .release);
}

/// Enqueue the frame's pending input timestamp and attach the present
/// handler to `drawable`. Call once per presented frame, on the main
/// thread, just before `presentDrawable:` in `encodeAndPresent`. Together these
/// two steps preserve the 1:1 photon↔input pairing (see the file
/// header). `input_ns` is the newest (freshest) fresh fire/look input
/// timestamp the frame acted on, or `0` when the frame carried no fresh
/// input — the freshest because that's the input the frame's render
/// reflects (lever 1).
///
/// No-op-safe: if `bind` was never called (e.g. the headless stress
/// bench, which never presents), the selector is null and we skip — the
/// pending FIFO is never touched, so no orphan accumulates.
pub fn attach(drawable: objc.Id, input_ns: u64) void {
    assert(drawable != null);
    const stats = ring.load(.acquire) orelse return;
    if (sel_add_presented == null) return;

    // Enqueue the pending input *first*, then register the handler, both
    // on this (main) thread. Order within the pair is immaterial — the
    // handler can't fire until the drawable scans out (a vsync away) and
    // the consumer doesn't drain until next frame — but pairing them in
    // one call is what guarantees they stay 1:1.
    latency_stats.pushPendingInputNs(stats, input_ns);
    objc.msg(
        void,
        drawable,
        sel_add_presented,
        .{@as(objc.Id, @ptrCast(&present_block))},
    );
}

// =============================================================================
// Present handler (Metal-owned thread)
// =============================================================================

/// The block's `invoke`. Runs off-thread when the drawable is presented.
/// `presentedTime` is valid (non-zero) only here, after scanout — that's
/// the whole reason this is a callback and not an inline read at commit.
fn onPresented(block: ?*anyopaque, drawable: objc.Id) callconv(.c) void {
    _ = block; // Global block captures nothing.
    const stats = ring.load(.acquire) orelse return;
    assert(drawable != null);

    // CFTimeInterval seconds, mach timebase. Multiplying by 1e9 yields
    // the same ns scale `platform/clock.zig` and the NSEvent input
    // timestamps use (the timebase ratio is already folded into the
    // seconds value). A drawable that never reached the screen reports 0.
    // Forward it: `attach` queued an input for this frame, and only this
    // push takes it off the queue. Skipping it shifts every later pair.
    const presented_seconds: f64 = objc.msg0(f64, drawable, sel_presented_time);
    const ns: u64 = if (presented_seconds > 0.0) @intFromFloat(presented_seconds * 1_000_000_000.0) else 0;
    _ = latency_stats.pushPresentedNs(stats, ns);
}

// =============================================================================
// Tests
// =============================================================================

test "BlockLayout matches the documented Block ABI size/shape" {
    // isa + flags + reserved + invoke + descriptor. On arm64:
    // 8 (isa) + 4 (flags) + 4 (reserved) + 8 (invoke) + 8 (descriptor)
    // = 32 bytes. Pin it so an accidental field reorder/insert that
    // would desync `invoke`'s offset from the ABI is a build failure.
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(BlockLayout));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(BlockLayout, "isa"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(BlockLayout, "invoke"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(BlockLayout, "descriptor"));
}

test "bind then unbind leaves the ring detached" {
    const clock = @import("../platform/clock.zig");
    clock.init();
    var stats: latency_stats.LatencyStats = undefined;
    latency_stats.initInPlace(&stats);

    bind(&stats);
    try std.testing.expect(ring.load(.acquire) != null);
    try std.testing.expect(present_block.isa != null);

    unbind();
    try std.testing.expect(ring.load(.acquire) == null);
}

test "onPresented no-ops safely when unbound" {
    // With the ring detached, the handler must return without
    // dereferencing the (here null) drawable.
    unbind();
    onPresented(null, null);
}

test "attach is a no-op (no pending enqueued) when unbound" {
    const clock = @import("../platform/clock.zig");
    clock.init();
    var stats: latency_stats.LatencyStats = undefined;
    latency_stats.initInPlace(&stats);

    // Detached: attach must not touch the pending FIFO. We can't hand it
    // a real drawable headless, but the early `ring` null-check returns
    // before the selector send, so a non-null sentinel pointer is safe
    // to pass — the function never dereferences it on this path.
    unbind();
    const sentinel: objc.Id = @ptrFromInt(0x1000);
    attach(sentinel, 5_000_000);
    try std.testing.expectEqual(@as(u64, 0), stats.pending_write);
}
