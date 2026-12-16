//! Per-thread lock-free log ring, optionally drained by an I/O thread.
//!
//! Goal
//! ----
//! Replace `std.debug.print` on hot paths. Hot paths cannot block on
//! stderr: `write(2)` to a tty acquires an internal mutex, and
//! formatting allocates. Both are forbidden inside the sim worker, the
//! render encoder, and the CoreAudio callback (CLAUDE rule 2 / 8).
//!
//! Design
//! ------
//! Each producer thread owns a fixed-cap `RingBuffer` of pre-formatted
//! `Entry` records. Producers `push()` from any context (no
//! allocation, no syscall, drop-on-overflow). A single drainer thread
//! periodically walks every registered ring and writes to stderr.
//!
//! Phase 2 ships:
//!   * the ring + entry types
//!   * a thread-local registration helper
//!   * a single global `drain()` that walks every registered ring
//!     and prints to stderr — meant to be called by the engine's
//!     thread-0 frame loop (Phase 6 may move it to its own thread)
//!
//! Phase 6 will swap thread-0 drain for a dedicated I/O thread; the
//! ring API is identical so callers don't change.
//!
//! What we do NOT do here
//! ----------------------
//! * `std.fmt.format` — it allocates. Producers pre-format into a
//!   fixed-size message buffer. Convenience helpers do the formatting
//!   on the caller's stack.
//! * Lock the registration table mid-frame. Registrations happen
//!   during init (one per worker); the drainer scans the array
//!   afterwards without locks.

const std = @import("std");
const assert = std.debug.assert;

const pool = @import("pool.zig");

// =============================================================================
// Configuration
// =============================================================================

/// Per-entry message capacity. Picked so a single entry fits in 256
/// bytes including header (4 bytes level + 4 bytes len + 8 bytes
/// timestamp + 240 bytes msg). Most log lines fit in 80 chars; 240
/// gives debug strings plenty of room.
pub const MAX_MESSAGE_BYTES: u32 = 240;

/// Per-thread ring depth in entries. 1024 × 256 B = 256 KiB per
/// thread, comfortably below any thread's stack budget when stored on
/// the heap (we don't put rings on the stack — see `Ring.create`).
pub const RING_CAPACITY: u32 = 1024;

/// Hard cap on registered rings. One per worker thread plus thread 0
/// is plenty; CLAUDE rule 4: cap everything.
pub const MAX_RINGS: u32 = 16;

// =============================================================================
// Entry / Ring types
// =============================================================================

pub const Level = enum(u8) {
    debug = 0,
    info = 1,
    warn = 2,
    err = 3,
};

pub const Entry = extern struct {
    timestamp_ns: u64,
    level: Level,
    /// Number of bytes in `message` that are valid (`len <= MAX_MESSAGE_BYTES`).
    msg_len: u16,
    _pad0: u8 = 0,
    message: [MAX_MESSAGE_BYTES]u8,
};

comptime {
    // Pin the layout so a future field reorder doesn't silently grow
    // the per-entry footprint without us noticing (CLAUDE rule 21).
    assert(@sizeOf(Entry) == 256);
    assert(@alignOf(Entry) == 8);
}

/// Drop-on-overflow SPSC ring. One owner per producer thread.
pub const Ring = pool.RingBuffer(Entry, RING_CAPACITY);

// =============================================================================
// Registration
// =============================================================================
//
// We keep a fixed-cap table of `*Ring` pointers populated at thread
// startup. The drainer iterates this table; producers don't touch it
// after registration. This is the "publish at init, immutable
// thereafter" pattern from CLAUDE rule 8 (control plane vs data plane).

const Registration = struct {
    ring: *Ring,
    /// Producer thread name, for log prefixing. Must outlive the
    /// process — typically a string literal.
    name: [*:0]const u8,
};

var registry: [MAX_RINGS]Registration = undefined;
var registry_len: std.atomic.Value(u32) = .init(0);

/// Register a ring. Returns the slot index assigned. Asserts the
/// registry isn't full. Must be called from the producer thread before
/// the first `push` so the drainer sees the entry.
pub fn register(ring: *Ring, name: [*:0]const u8) u32 {
    // Reserve a slot atomically. The drainer reads `registry_len` with
    // `acquire` ordering; we publish with `release`. Single-shot per
    // thread so the allocation never races with another producer.
    const idx = registry_len.fetchAdd(1, .monotonic);
    assert(idx < MAX_RINGS);

    registry[idx] = .{ .ring = ring, .name = name };
    // Re-publish the length with release semantics. (The fetchAdd
    // returns *old* value; we need to make sure the drainer that sees
    // `idx + 1` also sees our write to `registry[idx]`.)
    _ = registry_len.fetchAdd(0, .release);
    // CLAUDE rule 3: a blatantly-true assert documents that the slot
    // is now published — the release fetchAdd above is the only thing
    // making this read safe for the drainer, so spell the invariant
    // out rather than leaving the ordering intent implicit.
    assert(registry[idx].ring == ring);
    return idx;
}

/// Number of registered rings. Drainer-side use only.
pub fn registeredCount() u32 {
    return registry_len.load(.acquire);
}

// =============================================================================
// Producer-side: push
// =============================================================================

/// Push a pre-formatted message into a ring. Never blocks; never
/// allocates. Returns true if stored, false if the ring was full and
/// the entry was dropped.
pub fn push(ring: *Ring, level: Level, timestamp_ns: u64, msg: []const u8) bool {
    var entry: Entry = undefined;
    entry.timestamp_ns = timestamp_ns;
    entry.level = level;

    const copy_len: u32 = @intCast(@min(msg.len, MAX_MESSAGE_BYTES));
    entry.msg_len = @intCast(copy_len);
    entry._pad0 = 0;
    @memcpy(entry.message[0..copy_len], msg[0..copy_len]);

    // Zero the unused tail. Without this, a long entry followed by a
    // shorter one leaves stale bytes in the buffer slot and the
    // drainer's `message[0..msg_len]` slice is correct — but if a
    // future bug ever reads past `msg_len` it would see ghost text
    // from a prior frame. CLAUDE rule 21 (buffer bleeds): zero the
    // padding now so the bug can't exist.
    if (copy_len < MAX_MESSAGE_BYTES) {
        @memset(entry.message[copy_len..], 0);
    }

    return ring.push(entry);
}

// =============================================================================
// Drainer: walk every registered ring and print to stderr
// =============================================================================

/// Drain all registered rings. Call from one thread (Phase 1: thread
/// 0; Phase 6: the I/O thread). `stderr` writes are not lock-free, so
/// this is the only place we pay that cost.
pub fn drain() void {
    const count = registeredCount();
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        drainRing(&registry[i]);
    }
}

fn drainRing(reg: *Registration) void {
    const dropped = reg.ring.takeDropped();
    if (dropped > 0) {
        std.debug.print(
            "[log:{s}] dropped={d} entries\n",
            .{ reg.name, dropped },
        );
    }

    var n: u32 = 0;
    while (n < RING_CAPACITY) : (n += 1) {
        const entry = reg.ring.pop() orelse break;
        printEntry(reg.name, &entry);
    }
    // If we hit the cap, the producer is faster than the drainer can
    // print. Bump RING_CAPACITY or speed up the drainer (Phase 6: own
    // thread + buffered writer).
    assert(n < RING_CAPACITY);
}

fn printEntry(producer_name: [*:0]const u8, entry: *const Entry) void {
    // Slice off only the populated portion — `msg_len` is the
    // authoritative count, never `MAX_MESSAGE_BYTES`.
    const slice = entry.message[0..entry.msg_len];
    std.debug.print(
        "[log:{s}:{s}] {s}\n",
        .{ producer_name, levelName(entry.level), slice },
    );
}

fn levelName(l: Level) []const u8 {
    return switch (l) {
        .debug => "debug",
        .info => "info",
        .warn => "warn",
        .err => "err",
    };
}

// =============================================================================
// Tests
// =============================================================================

test "push/pop round-trip preserves message content" {
    var ring: Ring = undefined;
    ring.initInPlace();

    try std.testing.expect(push(&ring, .info, 12345, "hello"));
    const entry = ring.pop().?;
    try std.testing.expectEqual(@as(u64, 12345), entry.timestamp_ns);
    try std.testing.expectEqual(Level.info, entry.level);
    try std.testing.expectEqual(@as(u16, 5), entry.msg_len);
    try std.testing.expectEqualStrings("hello", entry.message[0..entry.msg_len]);
}

test "push truncates oversized messages" {
    var ring: Ring = undefined;
    ring.initInPlace();

    var big_buf: [MAX_MESSAGE_BYTES + 100]u8 = undefined;
    @memset(&big_buf, 'A');

    try std.testing.expect(push(&ring, .err, 1, &big_buf));
    const entry = ring.pop().?;
    try std.testing.expectEqual(@as(u16, MAX_MESSAGE_BYTES), entry.msg_len);
    // Tail bytes never written into are zero.
    var i: u32 = 0;
    while (i < entry.msg_len) : (i += 1) try std.testing.expectEqual(@as(u8, 'A'), entry.message[i]);
}

test "push: padding tail is zeroed (no buffer bleed)" {
    var ring: Ring = undefined;
    ring.initInPlace();

    // First, push a long message to leave non-zero bytes in the slot.
    var long_buf: [MAX_MESSAGE_BYTES]u8 = undefined;
    @memset(&long_buf, 'X');
    _ = push(&ring, .debug, 1, &long_buf);
    _ = ring.pop().?;

    // The slot's underlying memory still contains the long message
    // bytes. Push a *short* message into the same slot; the tail must
    // be zero.
    _ = push(&ring, .debug, 2, "hi");
    const e = ring.pop().?;
    try std.testing.expectEqualStrings("hi", e.message[0..e.msg_len]);
    var i: u32 = 2;
    while (i < MAX_MESSAGE_BYTES) : (i += 1) {
        try std.testing.expectEqual(@as(u8, 0), e.message[i]);
    }
}
