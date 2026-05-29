//! Allocator scaffolding for gooey3.
//!
//! Three roles, distinguished by name and lifetime per CLAUDE rule 9:
//!
//!   * `gpa`          — process-wide general allocator. Used **only**
//!                      during init (heap-allocating the `Engine`,
//!                      one-shot scratch). Wrapped in `Sentinel` after
//!                      init so post-init misuse aborts.
//!   * `level_arena`  — long-lived arena scoped to a map. Phase 5 will
//!                      populate it (BVH nodes, AO data, geometry
//!                      pools). Reset on map change; never per frame.
//!   * `frame_arena`  — two arenas reset on alternating frames. Used
//!                      for transient per-frame scratch (debug
//!                      strings, command-list staging) when the cost
//!                      of keeping a permanent fixed-cap pool isn't
//!                      worth it. Phase 6 / 7 will exercise this.
//!
//! The Phase 2 deliverable is the `Sentinel` allocator: PLAN's "done
//! when" gate for Phase 1 was "zero allocations after init verified by
//! sentinel allocator." Phase 1 met it structurally (no allocator was
//! touched after `Engine.initInPlace` returned); this module provides
//! the runtime-asserting wrapper that proves it.
//!
//! Why a wrapping allocator and not just an assertion in `gpa`'s
//! `alloc` callback?
//! ----------------
//! `std.heap.GeneralPurposeAllocator` is a concrete type; its callback
//! is private. We wrap it in a `std.mem.Allocator` vtable that fails
//! every operation when "armed". `arm()` flips the bit at the end of
//! init; from then on any alloc/resize/free fires `@panic`. Free is
//! *also* trapped because a use-after-init free is a sign that someone
//! is still managing heap memory at the wrong time — the engine should
//! not be reaching for the GPA at all.

const std = @import("std");
const assert = std.debug.assert;

// =============================================================================
// Sentinel allocator
// =============================================================================

/// Wraps a backing allocator. While `armed = false`, calls pass
/// through. When `arm()` is called the wrapper traps every subsequent
/// alloc/resize/remap/free with a panic that names the operation.
///
/// Threading: arming flips a single `bool` once at the end of init,
/// before any worker threads are spawned. After that it is read-only;
/// no atomic ordering is required because every worker observes the
/// post-arm state via the happens-before of `pthread_create`.
pub const Sentinel = struct {
    backing: std.mem.Allocator,
    armed: bool,

    /// Used only by tests that want to confirm `arm()` actually fires
    /// the trap. Real arming hits `@panic`.
    panic_on_trap: bool,

    /// Per-call counters for diagnostics. `bytes_allocated` minus
    /// `bytes_freed` should be zero whenever the sentinel is armed
    /// without trips. We don't enforce that — it's a hint.
    bytes_allocated: u64,
    bytes_freed: u64,
    trap_count: u64,

    /// Initialise in place. The wrapper does not own `backing`; the
    /// caller (typically `main`) keeps it alive for the process.
    pub fn initInPlace(self: *Sentinel, backing: std.mem.Allocator) void {
        self.backing = backing;
        self.armed = false;
        self.panic_on_trap = true;
        self.bytes_allocated = 0;
        self.bytes_freed = 0;
        self.trap_count = 0;
    }

    /// After this returns, every subsequent alloc/free panics. Idempotent.
    pub fn arm(self: *Sentinel) void {
        self.armed = true;
    }

    /// Returns the wrapped `std.mem.Allocator`. `*self` must outlive
    /// the returned allocator — typical pattern is to store the
    /// `Sentinel` inside the `Engine` struct.
    pub fn allocator(self: *Sentinel) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = vt_alloc,
        .resize = vt_resize,
        .remap = vt_remap,
        .free = vt_free,
    };

    fn vt_alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Sentinel = @ptrCast(@alignCast(ctx));
        if (self.armed) {
            self.trap_count += 1;
            if (self.panic_on_trap) trap("alloc");
            return null;
        }
        const result = self.backing.rawAlloc(len, alignment, ret_addr);
        if (result != null) self.bytes_allocated += len;
        return result;
    }

    fn vt_resize(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *Sentinel = @ptrCast(@alignCast(ctx));
        if (self.armed) {
            self.trap_count += 1;
            if (self.panic_on_trap) trap("resize");
            return false;
        }
        return self.backing.rawResize(mem, alignment, new_len, ret_addr);
    }

    fn vt_remap(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *Sentinel = @ptrCast(@alignCast(ctx));
        if (self.armed) {
            self.trap_count += 1;
            if (self.panic_on_trap) trap("remap");
            return null;
        }
        return self.backing.rawRemap(mem, alignment, new_len, ret_addr);
    }

    fn vt_free(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *Sentinel = @ptrCast(@alignCast(ctx));
        if (self.armed) {
            self.trap_count += 1;
            if (self.panic_on_trap) trap("free");
            return;
        }
        self.bytes_freed += mem.len;
        self.backing.rawFree(mem, alignment, ret_addr);
    }

    fn trap(op: []const u8) noreturn {
        // CLAUDE rule 4: hitting a hard cap (here: zero allocations
        // post-init) is a fail-fast event. Print enough context that
        // the dev can find the call site without a debugger session.
        std.debug.print(
            "[sentinel] post-init {s}: gooey3 forbids dynamic memory after Engine.initInPlace returns. " ++
                "Pre-allocate a fixed-cap pool in core/pool.zig instead.\n",
            .{op},
        );
        @panic("post-init allocation");
    }
};

// =============================================================================
// FrameArena pair (Phase 6+ stub)
// =============================================================================

/// Capacity of each frame arena. Sized for typical per-frame transient
/// data: ~64 KiB scratch is plenty for debug strings, command-list
/// staging, and short-lived sort/scratch buffers. Bumping this is a
/// PR review event (CLAUDE rule 4).
pub const FRAME_ARENA_CAPACITY: u32 = 64 * 1024;

/// Two-buffer toggling arena. Phase 1/2 do not exercise it; the type
/// exists so Phase 6's render-graph staging can call `frame_arena[i]
/// .reset()` without a forward-decl scramble. The buffers are inline
/// `[FRAME_ARENA_CAPACITY]u8` so no allocation happens at construction.
pub const FrameArenaPair = struct {
    buffers: [2][FRAME_ARENA_CAPACITY]u8 align(16),
    fbas: [2]std.heap.FixedBufferAllocator,
    current: u32,

    /// Initialise both buffers. Out-pointer per CLAUDE rule 13.
    pub fn initInPlace(self: *FrameArenaPair) void {
        self.fbas[0] = std.heap.FixedBufferAllocator.init(self.buffers[0][0..]);
        self.fbas[1] = std.heap.FixedBufferAllocator.init(self.buffers[1][0..]);
        self.current = 0;
    }

    /// Allocator for the current frame. Resets at the start of each
    /// frame via `flip()`.
    pub fn allocator(self: *FrameArenaPair) std.mem.Allocator {
        assert(self.current < 2);
        return self.fbas[self.current].allocator();
    }

    /// Toggle to the *other* buffer and reset it. The buffer we just
    /// left keeps its data so the GPU/render pipeline can still reach
    /// into it during the next frame's submission.
    pub fn flip(self: *FrameArenaPair) void {
        self.current = (self.current + 1) & 1;
        self.fbas[self.current].reset();
    }
};

comptime {
    // Inline buffers means the struct is large. We're careful to size
    // it deliberately and not let it creep — assert the math here.
    assert(@sizeOf(FrameArenaPair) >= 2 * FRAME_ARENA_CAPACITY);
}

// =============================================================================
// Tests
// =============================================================================

test "Sentinel: pre-arm allocations pass through" {
    var s: Sentinel = undefined;
    s.initInPlace(std.testing.allocator);

    const a = s.allocator();
    const buf = try a.alloc(u8, 64);
    defer a.free(buf);

    try std.testing.expect(s.bytes_allocated >= 64);
    try std.testing.expectEqual(@as(u64, 0), s.trap_count);
}

test "Sentinel: arm() makes alloc trap (without panicking in tests)" {
    // We can't hit `@panic` in a unit test, so flip `panic_on_trap`
    // off and verify the trap *path* is taken via `trap_count`.
    var s: Sentinel = undefined;
    s.initInPlace(std.testing.allocator);
    s.panic_on_trap = false;

    s.arm();
    const a = s.allocator();
    try std.testing.expectEqual(@as(?[]u8, null), a.alloc(u8, 32) catch null);
    try std.testing.expectEqual(@as(u64, 1), s.trap_count);
}

test "Sentinel: free after arm is also trapped" {
    var s: Sentinel = undefined;
    s.initInPlace(std.testing.allocator);
    s.panic_on_trap = false;

    const a = s.allocator();
    const buf = try a.alloc(u8, 16);
    s.arm();
    a.free(buf);
    try std.testing.expectEqual(@as(u64, 1), s.trap_count);

    // Cleanup: disarm and free for the test allocator's bookkeeping.
    s.armed = false;
    // The backing allocator hasn't seen the free, so we route it
    // through directly. Mirror what `vt_free` would have done.
    s.backing.free(buf);
}

test "FrameArenaPair: alternating flips reset only the active buffer" {
    var pair: FrameArenaPair = undefined;
    pair.initInPlace();

    const a0 = pair.allocator();
    const buf0 = try a0.alloc(u8, 32);
    @memset(buf0, 0xAA);

    pair.flip();

    // Now on buffer 1 — buffer 0 still holds its data.
    try std.testing.expectEqual(@as(u8, 0xAA), pair.buffers[0][0]);

    const a1 = pair.allocator();
    const buf1 = try a1.alloc(u8, 32);
    @memset(buf1, 0xBB);

    pair.flip();

    // Reset of buffer 0 was triggered by the flip; we should be able
    // to allocate up to capacity from it again.
    const a0_again = pair.allocator();
    const buf2 = try a0_again.alloc(u8, FRAME_ARENA_CAPACITY / 2);
    try std.testing.expect(buf2.len == FRAME_ARENA_CAPACITY / 2);
}
