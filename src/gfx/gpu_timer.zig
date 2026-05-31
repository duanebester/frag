//! Whole-frame GPU timer — attaches an `addCompletedHandler:` block to
//! each frame's `MTLCommandBuffer` and feeds `GPUEndTime - GPUStartTime`
//! into a `telemetry/gpu_stats.zig` ring. PERF.md Tier 1a.
//!
//! The hand-rolled Objective-C block
//! ---------------------------------
//! `addCompletedHandler:` takes an Objective-C block (`void (^)(id)`).
//! We have no block runtime and CLAUDE rule 12 forbids importing one,
//! so we hand-build the block per the documented clang Block ABI
//! (libclosure `Block_private.h`): an `isa` pointing at
//! `_NSConcreteGlobalBlock`, a flags word, an `invoke` function
//! pointer, and a descriptor carrying the literal's size.
//!
//! Why a **global** block (and not a capturing one)
//! ------------------------------------------------
//! A capturing block would have to be `Block_copy`'d to the heap every
//! time it's handed to `addCompletedHandler:` — an allocation per
//! frame, which CLAUDE rule 2 forbids. A *global* block
//! (`BLOCK_IS_GLOBAL`) is never copied (`Block_copy` returns it
//! unchanged, `Block_release` is a no-op), so the same static literal
//! is reused every frame with zero allocation. The price is that the
//! block can't capture the target ring — so the ring pointer lives in
//! a module global, set once by `bind()`. This is sound because the
//! engine has exactly one renderer (`limits.MAX_WINDOWS == 1`): there
//! is only ever one `GpuStats` to point at.
//!
//! Threading
//! ---------
//! `invoke` runs on a **Metal-owned thread** when the command buffer
//! completes. It only ever: (1) loads the ring pointer atomically,
//! (2) sends two cached selectors to read the timestamps, (3) pushes
//! one sample onto the SPSC ring. The selectors are resolved on the
//! main thread in `bind()` and never re-resolved off-thread —
//! `objc.sel`'s cache is not thread-safe, so the completion handler
//! must never call it (it uses the cached `Sel` globals instead).

const std = @import("std");
const assert = std.debug.assert;

const objc = @import("../platform/objc.zig");
const gpu_stats = @import("../telemetry/gpu_stats.zig");

// =============================================================================
// Objective-C Block ABI (clang libclosure)
// =============================================================================

/// `BLOCK_IS_GLOBAL` — marks a block as a process-global literal that
/// the runtime never heap-copies or frees. See `Block_private.h`.
const BLOCK_IS_GLOBAL: c_int = 1 << 28;

/// `_NSConcreteGlobalBlock` — the class (`isa`) every global block
/// points at. Exported by libSystem's libclosure. We only ever take
/// its address; its contents are opaque to us.
extern var _NSConcreteGlobalBlock: anyopaque;

/// `Block_descriptor_1` for a block with no copy/dispose helpers and
/// no signature — just the reserved word and the literal size.
const BlockDescriptor = extern struct {
    reserved: c_ulong,
    size: c_ulong,
};

/// `Block_layout` for our zero-capture completion handler. Field order
/// and types are load-bearing — they must match the ABI exactly or the
/// runtime will read `invoke` from the wrong offset and jump into
/// garbage.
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

/// The target ring. Written on the main thread by `bind`/`unbind`,
/// read on the Metal completion thread by `invoke`. Atomic so the
/// cross-thread handoff is a defined race-free publish, and so
/// `unbind()` during teardown is observed promptly by any in-flight
/// completion handler (which then no-ops on the null load).
var ring: std.atomic.Value(?*gpu_stats.GpuStats) = .init(null);

/// Selectors resolved once on the main thread in `bind()`. The
/// completion handler reads these read-only — it must not call
/// `objc.sel` itself (that cache is not thread-safe).
var sel_gpu_start: objc.Sel = null;
var sel_gpu_end: objc.Sel = null;
var sel_add_completed: objc.Sel = null;

var descriptor: BlockDescriptor = .{ .reserved = 0, .size = @sizeOf(BlockLayout) };

/// The one global block literal, reused every frame. `isa` is filled
/// in by `bind()` because the address of `_NSConcreteGlobalBlock` is a
/// load-time relocation, not a comptime constant.
var completion_block: BlockLayout = .{
    .isa = null,
    .flags = BLOCK_IS_GLOBAL,
    .reserved = 0,
    .invoke = onCompleted,
    .descriptor = &descriptor,
};

// =============================================================================
// API
// =============================================================================

/// Wire the timer to a `GpuStats` ring and resolve the selectors used
/// off-thread. Call once at engine init, on the main thread, after
/// `objc` is usable. Idempotent.
pub fn bind(stats: *gpu_stats.GpuStats) void {
    // Resolve every selector the completion handler needs *here*, on
    // the main thread, so `invoke` never touches the non-thread-safe
    // selector cache.
    sel_gpu_start = objc.sel("GPUStartTime");
    sel_gpu_end = objc.sel("GPUEndTime");
    sel_add_completed = objc.sel("addCompletedHandler:");
    assert(sel_gpu_start != null);
    assert(sel_gpu_end != null);
    assert(sel_add_completed != null);

    // The block's class pointer is a load-time symbol address.
    completion_block.isa = @ptrCast(&_NSConcreteGlobalBlock);

    ring.store(stats, .release);
}

/// Detach the timer. Call during teardown *before* the `GpuStats`
/// ring's backing memory goes away, so a completion handler that fires
/// for an in-flight command buffer reads null and no-ops instead of
/// touching freed memory.
pub fn unbind() void {
    ring.store(null, .release);
}

/// Attach the completion handler to `command_buffer`. Call just before
/// `commit` in `encodeAndPresent`. No-op-safe: if `bind` was never called
/// (e.g. a headless path), the selector is null and we skip.
pub fn attach(command_buffer: objc.Id) void {
    assert(command_buffer != null);
    if (sel_add_completed == null) return;
    objc.msg(
        void,
        command_buffer,
        sel_add_completed,
        .{@as(objc.Id, @ptrCast(&completion_block))},
    );
}

// =============================================================================
// Completion handler (Metal-owned thread)
// =============================================================================

/// The block's `invoke`. Runs off-thread when the command buffer
/// completes. `GPUStartTime`/`GPUEndTime` are valid (non-zero) only
/// here, after completion — that's the whole reason this is a callback
/// and not an inline read at commit time.
fn onCompleted(block: ?*anyopaque, command_buffer: objc.Id) callconv(.c) void {
    _ = block; // Global block captures nothing.
    const stats = ring.load(.acquire) orelse return;
    assert(command_buffer != null);

    const gpu_start: f64 = objc.msg0(f64, command_buffer, sel_gpu_start);
    const gpu_end: f64 = objc.msg0(f64, command_buffer, sel_gpu_end);

    // Only record a positive interval. A driver that didn't populate
    // the timestamps yields 0/0; clock skew could in principle give
    // end < start. Either way we drop it rather than push a bogus or
    // saturating-underflow sample (CLAUDE rule 11: handle the negative
    // space).
    if (gpu_end > gpu_start) {
        const seconds: f64 = gpu_end - gpu_start;
        const ns: u64 = @intFromFloat(seconds * 1_000_000_000.0);
        _ = gpu_stats.pushSampleNs(stats, ns);
    }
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
    var stats: gpu_stats.GpuStats = undefined;
    gpu_stats.initInPlace(&stats);

    bind(&stats);
    try std.testing.expect(ring.load(.acquire) != null);
    try std.testing.expect(completion_block.isa != null);

    unbind();
    try std.testing.expect(ring.load(.acquire) == null);
}

test "onCompleted no-ops safely when unbound" {
    // With the ring detached, the handler must return without
    // dereferencing the (here null) command buffer.
    unbind();
    onCompleted(null, null);
}
