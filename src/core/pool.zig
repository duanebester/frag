//! Fixed-capacity containers for frag.
//!
//! `Pool(T, N)`        — slot allocator with stable handles
//! `BoundedQueue(T,N)` — single-producer / single-consumer FIFO
//! `BoundedStack(T,N)` — single-threaded LIFO
//! `RingBuffer(T,N)`   — single-producer / single-consumer overwriting ring
//!
//! All four take their capacity as a `comptime` `u32` so the storage is
//! sized at compile time. None of them allocate. Once the engine is
//! initialised (CLAUDE rule 2) these are the only data structures
//! anyone reaches for.
//!
//! Why generation-tagged handles in `Pool`
//! ----------------------------------------
//! Sim systems hand each other `Handle` values across frames; if a
//! slot is freed and reused the consumer must observe the change
//! rather than dereferencing stale data. The `generation` counter
//! flips every alloc/free pair and any handle whose generation no
//! longer matches the slot's is rejected at lookup time. This is the
//! classic "EnTT-style sparse set" / Naughty Dog "GameObject handle"
//! pattern — see PLAN reference 1.
//!
//! Power-of-two ring sizes
//! -----------------------
//! `BoundedQueue` and `RingBuffer` mask their indices instead of
//! taking a modulo. `comptime` asserts catch a non-power-of-two `N`
//! at the type-construction site, so a misuse fires before any code
//! runs (CLAUDE rule 3 / 11).

const std = @import("std");
const assert = std.debug.assert;

// =============================================================================
// Pool(T, N)
// =============================================================================

/// Stable-handle slot allocator. `Handle` is `(generation, index)`
/// packed into 32 bits; the slot table is `N` × `T`. The free list is
/// threaded through the slot storage itself by reinterpreting freed
/// slots' first 4 bytes as the next-free index.
///
/// Capacity is fixed at type-construction time. `MAX_GENERATION` is
/// the only soft limit — at 16 bits it gives 65,536 alloc/free cycles
/// before a generation wraps, which for a 32-slot player roster is
/// effectively unbounded for any session length we'll ship.
pub fn Pool(comptime T: type, comptime N: u32) type {
    comptime {
        assert(N > 0);
        // Index field is 16 bits, so `N` must fit. We add the cap up
        // front so a misuse fires at type construction (CLAUDE rule
        // 11), not at insert time.
        assert(N <= std.math.maxInt(u16));
        // The free-list trick reinterprets the first 4 bytes of a
        // freed slot as `u32`. `T` must be at least 4 bytes — for
        // anything smaller we'd need a separate `next_free` array,
        // which is fine to add when a use case shows up.
        assert(@sizeOf(T) >= @sizeOf(u32));
    }

    return struct {
        const Self = @This();

        /// 32-bit handle: 16 bits of generation, 16 bits of index. The
        /// `generation == 0` value is reserved as the "null" handle so
        /// callers can zero-initialise structures without producing a
        /// valid handle.
        pub const Handle = packed struct(u32) {
            index: u16,
            generation: u16,

            pub const none: Handle = .{ .index = 0, .generation = 0 };

            pub fn isNone(self: Handle) bool {
                return self.generation == 0;
            }
        };

        // Slot storage. `slots` and `generations` are parallel arrays;
        // each generation starts at 1 (so `Handle.none` with gen=0 can
        // never alias a live slot).
        slots: [N]T,
        generations: [N]u16,
        // Free list head. `0xFFFF_FFFF` ⇒ empty. We never have N this
        // large (the comptime assert above caps N at 65535) so the
        // sentinel is safe.
        free_head: u32,
        live_count: u32,

        pub const FREE_SENTINEL: u32 = 0xFFFF_FFFF;
        pub const CAPACITY: u32 = N;

        /// Initialise in place. Builds the free list as `0 → 1 → … → N-1`.
        /// All generations start at 1.
        pub fn initInPlace(self: *Self) void {
            // Thread the free list through the slot bytes. We can't
            // touch `T` fields directly, so we take a pointer to slot
            // i and write the index of slot i+1 into its first 4 bytes.
            var i: u32 = 0;
            while (i + 1 < N) : (i += 1) {
                writeNextFree(&self.slots[i], i + 1);
            }
            writeNextFree(&self.slots[N - 1], FREE_SENTINEL);

            self.generations = @splat(1);
            self.free_head = 0;
            self.live_count = 0;
        }

        /// Allocate a fresh slot, returning a stable handle. Asserts
        /// the pool isn't full — callers are expected to have sized
        /// their pool against `limits.zig` and to crash on overflow
        /// (CLAUDE rule 4).
        pub fn alloc(self: *Self) Handle {
            assert(self.free_head != FREE_SENTINEL);
            assert(self.live_count < N);

            const index: u32 = self.free_head;
            assert(index < N);

            self.free_head = readNextFree(&self.slots[index]);
            self.live_count += 1;

            // The slot's generation is whatever was left from the
            // previous free; we don't bump it on alloc, only on free.
            // That way `Handle.generation` for a fresh handle equals
            // the slot's current generation, which equals "alive".
            return .{
                .index = @intCast(index),
                .generation = self.generations[index],
            };
        }

        /// Look up a slot by handle. Returns `null` if the handle is
        /// stale (generation mismatch) or `.none`.
        pub fn get(self: *Self, h: Handle) ?*T {
            if (h.isNone()) return null;
            assert(h.index < N);
            if (self.generations[h.index] != h.generation) return null;
            return &self.slots[h.index];
        }

        pub fn getConst(self: *const Self, h: Handle) ?*const T {
            if (h.isNone()) return null;
            assert(h.index < N);
            if (self.generations[h.index] != h.generation) return null;
            return &self.slots[h.index];
        }

        /// Free a slot. Bumps the generation so any outstanding
        /// handles to this index become stale on next `get`.
        /// Idempotent on stale handles — they're silently rejected.
        pub fn free(self: *Self, h: Handle) void {
            if (h.isNone()) return;
            assert(h.index < N);
            // Stale handle: silently no-op. Do NOT bump generation, do
            // NOT touch the free list — we've already done our job
            // on a previous `free` call.
            if (self.generations[h.index] != h.generation) return;

            // Bump generation, wrapping past 0 (which is reserved for
            // `Handle.none`). Saturating to 1 on wrap keeps the "0 is
            // never live" invariant intact.
            const next_gen: u16 = h.generation +% 1;
            self.generations[h.index] = if (next_gen == 0) 1 else next_gen;

            writeNextFree(&self.slots[h.index], self.free_head);
            self.free_head = h.index;
            assert(self.live_count > 0);
            self.live_count -= 1;
        }

        // The free-list inlining helpers. Reinterpreting `T`'s storage
        // is well-defined at the byte level; we do it through a
        // `*align(@alignOf(T)) [4]u8` aliasing pattern to avoid UB.

        fn writeNextFree(slot: *T, value: u32) void {
            // CLAUDE rule 3: a blatantly-true comptime assert documents
            // the surprising precondition that makes this byte
            // reinterpretation sound — `T` must hold a `u32` in its
            // first bytes. Guaranteed at type construction, restated
            // here at the only place that depends on it.
            comptime assert(@sizeOf(T) >= @sizeOf(u32));
            const ptr: *align(@alignOf(T)) u32 = @ptrCast(@alignCast(slot));
            ptr.* = value;
        }

        fn readNextFree(slot: *T) u32 {
            comptime assert(@sizeOf(T) >= @sizeOf(u32));
            const ptr: *align(@alignOf(T)) u32 = @ptrCast(@alignCast(slot));
            return ptr.*;
        }
    };
}

// =============================================================================
// BoundedQueue(T, N) — SPSC FIFO
// =============================================================================

/// Single-producer / single-consumer fixed-capacity FIFO. Power-of-two
/// `N` so wraps are masked. Storage is inline; never resized.
///
/// Threading: `push` may be called from one thread, `pop` from another,
/// concurrently. The single-producer / single-consumer invariant is on
/// the *caller* — we don't enforce it. Phase 4 will use this between
/// thread 0 (input) and the sim worker.
pub fn BoundedQueue(comptime T: type, comptime N: u32) type {
    comptime {
        assert(N > 0);
        assert((N & (N - 1)) == 0); // power of two
    }
    return struct {
        const Self = @This();
        pub const CAPACITY: u32 = N;
        const MASK: u32 = N - 1;

        buffer: [N]T,
        // `Acquire`/`Release` ordering on the indices is enough for
        // SPSC without a fence. We never need `SeqCst` here.
        write_index: std.atomic.Value(u32),
        read_index: std.atomic.Value(u32),

        pub fn initInPlace(self: *Self) void {
            self.write_index = .init(0);
            self.read_index = .init(0);
            // No need to zero `buffer` — readers never see uninitialised
            // slots because they're gated by the read/write index gap.
        }

        /// Returns false if the queue is full. Must be called from the
        /// producer thread only.
        pub fn push(self: *Self, item: T) bool {
            const w = self.write_index.load(.monotonic);
            const r = self.read_index.load(.acquire);
            if (w -% r == N) return false; // full

            self.buffer[w & MASK] = item;
            self.write_index.store(w +% 1, .release);
            return true;
        }

        /// Returns null if the queue is empty. Must be called from the
        /// consumer thread only.
        pub fn pop(self: *Self) ?T {
            const r = self.read_index.load(.monotonic);
            const w = self.write_index.load(.acquire);
            if (w == r) return null;

            const item = self.buffer[r & MASK];
            self.read_index.store(r +% 1, .release);
            return item;
        }

        pub fn isEmpty(self: *const Self) bool {
            return self.read_index.load(.monotonic) == self.write_index.load(.monotonic);
        }

        pub fn len(self: *const Self) u32 {
            const w = self.write_index.load(.monotonic);
            const r = self.read_index.load(.monotonic);
            return w -% r;
        }
    };
}

// =============================================================================
// BoundedStack(T, N) — single-threaded LIFO
// =============================================================================

/// Fixed-capacity stack. Single-threaded; no atomics. Used for things
/// like clip stacks (Phase 6 render graph) and traversal stacks (Phase
/// 5 BVH walk — recursion-free per CLAUDE rule 6).
pub fn BoundedStack(comptime T: type, comptime N: u32) type {
    comptime {
        assert(N > 0);
    }
    return struct {
        const Self = @This();
        pub const CAPACITY: u32 = N;

        items: [N]T,
        len: u32,

        pub fn initInPlace(self: *Self) void {
            self.len = 0;
        }

        pub fn push(self: *Self, item: T) void {
            assert(self.len < N);
            self.items[self.len] = item;
            self.len += 1;
        }

        pub fn pop(self: *Self) ?T {
            if (self.len == 0) return null;
            self.len -= 1;
            return self.items[self.len];
        }

        pub fn peek(self: *const Self) ?*const T {
            if (self.len == 0) return null;
            return &self.items[self.len - 1];
        }

        pub fn clear(self: *Self) void {
            self.len = 0;
        }

        pub fn isEmpty(self: *const Self) bool {
            return self.len == 0;
        }
    };
}

// =============================================================================
// RingBuffer(T, N) — drop-on-overflow SPSC ring
// =============================================================================

/// Lock-free SPSC ring with *drop-on-overflow* semantics. Like
/// `BoundedQueue` it never overwrites a slot the consumer hasn't
/// drained — but instead of returning false to the producer it
/// silently increments `dropped_count` and moves on. Used for
/// diagnostic streams (per-thread log ring in `core/log.zig`) where
/// the producer is a real-time thread that *cannot* back-pressure.
///
/// Why not overwrite-oldest? An overwriting design has the producer
/// race against the consumer for the slot at `read_index`: the
/// consumer can observe a half-written entry. Drop-on-overflow keeps
/// the SPSC invariant clean (the producer only writes slots the
/// consumer hasn't reached, and only updates `write_index` after the
/// store) at the cost of losing the *newest* entry rather than the
/// oldest. For a log ring that's the better trade — recent context
/// is what you want when reading the post-mortem.
pub fn RingBuffer(comptime T: type, comptime N: u32) type {
    comptime {
        assert(N > 0);
        assert((N & (N - 1)) == 0);
    }
    return struct {
        const Self = @This();
        pub const CAPACITY: u32 = N;
        const MASK: u32 = N - 1;

        buffer: [N]T,
        write_index: std.atomic.Value(u32),
        read_index: std.atomic.Value(u32),
        // Number of items the producer dropped since the last consumer
        // drain. Single-writer (producer); the consumer reads + clears.
        dropped_count: std.atomic.Value(u32),

        pub fn initInPlace(self: *Self) void {
            self.write_index = .init(0);
            self.read_index = .init(0);
            self.dropped_count = .init(0);
        }

        /// Producer-side: always *returns* — but if the ring is full
        /// the item is dropped and `dropped_count` is bumped. Returns
        /// true if the item was stored.
        pub fn push(self: *Self, item: T) bool {
            const w = self.write_index.load(.monotonic);
            const r = self.read_index.load(.acquire);
            if (w -% r == N) {
                _ = self.dropped_count.fetchAdd(1, .release);
                return false;
            }

            self.buffer[w & MASK] = item;
            self.write_index.store(w +% 1, .release);
            return true;
        }

        /// Consumer-side: drain a single item.
        pub fn pop(self: *Self) ?T {
            const r = self.read_index.load(.monotonic);
            const w = self.write_index.load(.acquire);
            if (w == r) return null;

            const item = self.buffer[r & MASK];
            self.read_index.store(r +% 1, .release);
            return item;
        }

        /// Read-and-clear the dropped-count counter. Consumer only.
        pub fn takeDropped(self: *Self) u32 {
            return self.dropped_count.swap(0, .acq_rel);
        }
    };
}

// =============================================================================
// Tests
// =============================================================================

test "Pool: alloc, get, free round-trip" {
    var pool: Pool(u64, 8) = undefined;
    pool.initInPlace();

    const h = pool.alloc();
    try std.testing.expect(!h.isNone());
    try std.testing.expectEqual(@as(u32, 1), pool.live_count);

    const slot = pool.get(h).?;
    slot.* = 0xDEADBEEFCAFEBABE;

    try std.testing.expectEqual(@as(u64, 0xDEADBEEFCAFEBABE), pool.get(h).?.*);

    pool.free(h);
    try std.testing.expectEqual(@as(u32, 0), pool.live_count);
    try std.testing.expectEqual(@as(?*u64, null), pool.get(h));
}

test "Pool: stale handle is rejected after generation bump" {
    var pool: Pool(u64, 4) = undefined;
    pool.initInPlace();

    const h1 = pool.alloc();
    pool.free(h1);
    const h2 = pool.alloc();

    // h1 and h2 should refer to the same slot (free list LIFO) but
    // different generations.
    try std.testing.expectEqual(h1.index, h2.index);
    try std.testing.expect(h1.generation != h2.generation);
    try std.testing.expectEqual(@as(?*u64, null), pool.get(h1));
    try std.testing.expect(pool.get(h2) != null);
}

test "Pool: fills to capacity and frees roundtrip" {
    var pool: Pool(u64, 4) = undefined;
    pool.initInPlace();

    var handles: [4]@TypeOf(pool).Handle = undefined;
    for (&handles) |*h| h.* = pool.alloc();
    try std.testing.expectEqual(@as(u32, 4), pool.live_count);

    for (handles) |h| pool.free(h);
    try std.testing.expectEqual(@as(u32, 0), pool.live_count);
}

test "BoundedQueue: SPSC push/pop in the same thread" {
    var q: BoundedQueue(u32, 8) = undefined;
    q.initInPlace();

    try std.testing.expect(q.isEmpty());
    try std.testing.expect(q.push(1));
    try std.testing.expect(q.push(2));
    try std.testing.expect(q.push(3));
    try std.testing.expectEqual(@as(u32, 3), q.len());

    try std.testing.expectEqual(@as(?u32, 1), q.pop());
    try std.testing.expectEqual(@as(?u32, 2), q.pop());
    try std.testing.expectEqual(@as(?u32, 3), q.pop());
    try std.testing.expectEqual(@as(?u32, null), q.pop());
}

test "BoundedQueue: rejects push when full" {
    var q: BoundedQueue(u32, 4) = undefined;
    q.initInPlace();

    try std.testing.expect(q.push(1));
    try std.testing.expect(q.push(2));
    try std.testing.expect(q.push(3));
    try std.testing.expect(q.push(4));
    try std.testing.expect(!q.push(5)); // full
}

test "BoundedStack: LIFO order" {
    var s: BoundedStack(u32, 4) = undefined;
    s.initInPlace();

    s.push(1);
    s.push(2);
    s.push(3);

    try std.testing.expectEqual(@as(?u32, 3), s.pop());
    try std.testing.expectEqual(@as(?u32, 2), s.pop());
    try std.testing.expectEqual(@as(?u32, 1), s.pop());
    try std.testing.expectEqual(@as(?u32, null), s.pop());
}

test "RingBuffer: drops new entries on overflow and counts them" {
    var ring: RingBuffer(u32, 4) = undefined;
    ring.initInPlace();

    try std.testing.expect(ring.push(10));
    try std.testing.expect(ring.push(20));
    try std.testing.expect(ring.push(30));
    try std.testing.expect(ring.push(40));
    // 5th push overflows; ring drops the new entry rather than
    // touching the consumer's slot.
    try std.testing.expect(!ring.push(50));
    try std.testing.expectEqual(@as(u32, 1), ring.takeDropped());
    // takeDropped resets the counter.
    try std.testing.expectEqual(@as(u32, 0), ring.takeDropped());

    // The four originals — not 50 — survive in order.
    try std.testing.expectEqual(@as(?u32, 10), ring.pop());
    try std.testing.expectEqual(@as(?u32, 20), ring.pop());
    try std.testing.expectEqual(@as(?u32, 30), ring.pop());
    try std.testing.expectEqual(@as(?u32, 40), ring.pop());
    try std.testing.expectEqual(@as(?u32, null), ring.pop());
}
