//! Monotonic clock for frag, sourced from `mach_absolute_time`.
//!
//! Why mach time and not `clock_gettime(CLOCK_MONOTONIC)`?
//! ----------------------------------------------------------
//! Both are available on macOS, but `mach_absolute_time` is what
//! `CVDisplayLink`'s `CVTimeStamp.host_time` reports — see
//! the CoreVideo headers. Using the same clock as the
//! display link means we can subtract a vsync-delivered host_time from
//! `mach_absolute_time()` to measure render latency without an offset
//! correction. `display_link.zig` and `latency_stats.zig` consume this
//! clock for exactly that measurement.
//!
//! `mach_absolute_time` returns a tick count in an arbitrary unit. The
//! conversion factor to nanoseconds lives in a `mach_timebase_info`
//! struct, queried once at init. On Apple Silicon today the ratio is
//! 125/3 (= 24 MHz timebase × ratio = 1 ns), but we never hard-code it —
//! we read what the kernel reports and trust it.

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

comptime {
    assert(builtin.target.os.tag.isDarwin());
}

// =============================================================================
// extern declarations
// =============================================================================

/// `<mach/mach_time.h>`.
const MachTimebaseInfo = extern struct {
    numer: u32,
    denom: u32,
};

extern "c" fn mach_absolute_time() u64;
extern "c" fn mach_timebase_info(info: *MachTimebaseInfo) c_int;

// =============================================================================
// State
// =============================================================================

var timebase: MachTimebaseInfo = .{ .numer = 0, .denom = 0 };
var initialized: bool = false;

/// Initialise the clock. Must be called once at engine startup, before
/// any call to `nowNanoseconds` / `nowSeconds`. Idempotent.
pub fn init() void {
    if (initialized) return;
    const rc = mach_timebase_info(&timebase);
    assert(rc == 0);
    assert(timebase.numer != 0);
    assert(timebase.denom != 0);
    initialized = true;
}

// =============================================================================
// Queries
// =============================================================================

/// Current monotonic time in nanoseconds since an arbitrary boot-relative
/// origin. Always increases, never goes backwards.
pub fn nowNanoseconds() u64 {
    assert(initialized);
    const ticks = mach_absolute_time();
    // Conversion: ns = ticks * numer / denom. Order matters — multiply
    // first to preserve precision, but be aware of overflow. On Apple
    // Silicon, ticks is already nanoseconds (numer=denom=1 in practice
    // post-init), but we honour what the kernel reports.
    //
    // u64 max / numer is the largest tick count we can multiply without
    // overflow. For Apple Silicon's 1:1 ratio that's u64 max — i.e. 584
    // years. We assert just in case the ratio changes on a future SoC.
    const numer: u64 = timebase.numer;
    const denom: u64 = timebase.denom;
    assert(ticks <= std.math.maxInt(u64) / numer);
    return ticks * numer / denom;
}

/// Current monotonic time in seconds (f64). Convenience for human-readable
/// logging and frame-time arithmetic; not for nanosecond-accurate
/// scheduling.
pub fn nowSeconds() f64 {
    const ns: f64 = @floatFromInt(nowNanoseconds());
    return ns / 1_000_000_000.0;
}

/// Sleep until `deadline_ns` on this clock, or return at once if it has
/// passed. May wake a little early or late.
pub fn sleepUntil(deadline_ns: u64) void {
    const now_ns = nowNanoseconds();
    if (now_ns >= deadline_ns) return;
    const wait_ns = deadline_ns - now_ns;
    // The callers wait for a tick or a refresh. Longer is a wrong clock.
    assert(wait_ns <= std.time.ns_per_s);
    var request: std.c.timespec = .{
        .sec = @intCast(wait_ns / std.time.ns_per_s),
        .nsec = @intCast(wait_ns % std.time.ns_per_s),
    };
    // EINTR just wakes us early.
    _ = std.c.nanosleep(&request, &request);
}

// =============================================================================
// Tests
// =============================================================================

test "clock is monotonic" {
    init();
    const a = nowNanoseconds();
    const b = nowNanoseconds();
    try std.testing.expect(b >= a);
}

test "sleepUntil waits for the deadline and ignores one that has passed" {
    init();
    const start = nowNanoseconds();
    sleepUntil(start + 2 * std.time.ns_per_ms);
    const woke = nowNanoseconds();
    try std.testing.expect(woke >= start + 1 * std.time.ns_per_ms);
    sleepUntil(start);
}

test "clock advances over a small busy loop" {
    init();
    const start = nowNanoseconds();
    var spin: u32 = 0;
    while (spin < 10_000) : (spin += 1) {
        std.mem.doNotOptimizeAway(spin);
    }
    const end = nowNanoseconds();
    try std.testing.expect(end > start);
}
