//! Chase–Lev work-stealing deque, single-owner / multi-thief
//! (PLAN.md §7 Phase 3, file `jobs/deque.zig`).
//!
//! One deque per worker. The worker that owns the deque pushes and
//! pops at the *bottom* (LIFO, cache-hot tail). Every *other* worker
//! is a thief: thieves steal from the *top* (FIFO, oldest work). This
//! is the shape every modern AAA engine ships — Naughty Dog GDC 2015
//! (PLAN reference 1), id Tech 7, Halo Infinite — and is the
//! algorithmic core of any 120 Hz scheduler.
//!
//! Algorithm: Lê et al. 2013 "Correct and Efficient Work-Stealing for
//! Weak Memory Models" ([fzn.fr/readings/ppopp13.pdf][lele]). We use
//! their algorithm with `seq_cst` on the index accesses in `pop` and
//! `steal`, in place of the paper's explicit fences. Why `seq_cst`:
//!
//!   * The algorithm needs Store→Load ordering in `pop`. On arm64 an
//!     `STLR` followed by an `LDAR` provides it (RCsc). But
//!     `.acquire` does not guarantee `LDAR`: Apple Silicon has
//!     FEAT_LRCPC, so LLVM lowers acquire loads to `LDAPR`, which may
//!     pass an earlier `STLR`. That reordering double-claimed jobs
//!     and hung `waitForCounter` (the race test below catches it).
//!   * `seq_cst` loads and stores lower to plain `LDAR`/`STLR` on
//!     arm64, with no `DMB`, so this costs nothing over the
//!     acquire/release shape PLAN.md §7 Phase 3 tuning 2 asked for.
//!
//! Memory model walk-through
//! -------------------------
//!   push  (owner): write buffer slot, then `bottom.store(.release)`.
//!                  A thief that observes the new `bottom` value via
//!                  its `bottom.load(.acquire)` is guaranteed to see
//!                  the buffer write — this is the standard publish
//!                  pattern.
//!   pop   (owner): `b = bottom - 1; bottom.store(b, .seq_cst);
//!                   t = top.load(.seq_cst);`
//!                  STLR then LDAR is sequentially consistent
//!                  between this thread and any thief — the thief
//!                  cannot have CAS'd `top` past the old `bottom`
//!                  value while still observing the *old* `bottom`.
//!   steal (thief): `t = top.load(.seq_cst);
//!                   b = bottom.load(.seq_cst); ... CAS top.`
//!                  The load of `bottom` synchronises with the
//!                  owner's release-store of `bottom` in `push`.
//!
//! Index width: `i64`
//! ------------------
//! Top and bottom grow monotonically across the lifetime of the
//! deque. We use `i64` so:
//!   1. `pop` can decrement `bottom` to "below `top`" when the deque
//!      is empty without underflow — the canonical algorithm
//!      transiently violates `bottom >= top` in this case.
//!   2. Wrap is millions of years out (2^63 / (4096 * 120 Hz) =
//!      ~5e15 seconds). Effectively never.
//! `i64` is an explicitly-sized type per CLAUDE rule 15.
//!
//! Capacity: comptime
//! ------------------
//! `N` is a comptime power-of-two cap. Buffer storage is inline; no
//! growable backing array. CLAUDE rule 4 (cap everything) — if a
//! worker pushes past `N` jobs at once, the assertion fires loud.
//! Bumping `N` is a code-review event, not a runtime resize.
//!
//! What this module does NOT do
//! ----------------------------
//! * No growable backing buffer. The original Chase–Lev paper
//!   (PPoPP 2005) has a circular array that grows; we use the
//!   fixed-cap variant that all real-world AAA engines ship.
//! * No fairness scheme between thieves. Workers pick a random
//!   victim per steal attempt (`workers.pickVictim`) — that's
//!   policy, not deque.
//! * No allocation. Storage is inline; the owner's caller is
//!   responsible for placement.
//!
//! [lele]: https://fzn.fr/readings/ppopp13.pdf

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

const counter = @import("counter.zig");

comptime {
    // Same arm64 dependency as `counter.zig`: STLR/LDAR semantics
    // are load-bearing for the memory model used here.
    assert(builtin.target.cpu.arch == .aarch64);
}

const CACHE_LINE_BYTES: u32 = counter.CACHE_LINE_BYTES;

/// Result of a `pop` or `steal`. We use a tagged result rather than
/// `?T` because the caller of `steal` typically wants to distinguish
/// "empty" from "lost the CAS race; try a different victim." Both
/// today look the same to the caller, but Phase 3 workers may want
/// to count abort vs empty separately for tuning.
pub fn DequeResult(comptime T: type) type {
    return union(enum) {
        empty,
        item: T,
        /// Steal-only: the deque was non-empty but the CAS for `top`
        /// lost to a concurrent thief (or to the owner's last-element
        /// pop). The caller should typically try a different victim
        /// rather than retry immediately on the same one.
        abort,
    };
}

/// Chase–Lev work-stealing deque. `T` must be trivially copyable —
/// every push / pop / steal copies the value through the buffer.
/// `N` is the capacity, a comptime power of two.
pub fn WorkStealingDeque(comptime T: type, comptime N: u32) type {
    comptime {
        assert(N > 0);
        assert((N & (N - 1)) == 0);
        // Buffer slot copy must be cheap. If we ever want to push
        // larger payloads we should put them behind a pointer
        // (which is what Phase 3's `Job` already does).
        assert(@sizeOf(T) <= 64);
    }

    return struct {
        const Self = @This();
        pub const CAPACITY: u32 = N;
        pub const Result = DequeResult(T);
        const MASK: i64 = @intCast(N - 1);

        /// Storage. Owner-writes only via `push`; thieves read via
        /// `steal`. Aligned to a cache line so the buffer doesn't
        /// share a line with the metadata.
        buffer: [N]T align(CACHE_LINE_BYTES),

        /// Owner reads + writes; thieves read. Owner-write is hot
        /// per push/pop; on its own line so a thief's
        /// `bottom.load(.acquire)` doesn't false-share with `top`.
        bottom: std.atomic.Value(i64) align(CACHE_LINE_BYTES),

        /// Thieves CAS-write; owner reads only on the last-element
        /// race in `pop`. On its own line — multiple thieves on
        /// different cores hammer this atomically.
        top: std.atomic.Value(i64) align(CACHE_LINE_BYTES),

        pub fn initInPlace(self: *Self) void {
            self.bottom = .init(0);
            self.top = .init(0);
            // `buffer` left undefined: only slots in the live range
            // [top, bottom) are read, and the algorithm never reads
            // a slot before it has been written by `push`.
        }

        /// Owner-only. Push an item to the bottom of the deque.
        /// Asserts the deque has room — caller is expected to size
        /// `N` against the workload (CLAUDE rule 4).
        pub fn push(self: *Self, item: T) void {
            const b = self.bottom.load(.monotonic);
            const t = self.top.load(.acquire);
            // Capacity assertion. `b - t` is the live size; ≥ 0 by
            // the algorithm's invariant outside of `pop`.
            assert(b - t >= 0);
            assert(b - t < @as(i64, N));

            const idx: usize = @intCast(@as(u64, @bitCast(b)) & @as(u64, @bitCast(MASK)));
            self.buffer[idx] = item;

            // Release-store of bottom publishes the buffer write to
            // any thief that observes the new bottom via acquire.
            self.bottom.store(b + 1, .release);
        }

        /// Owner-only. Pop the most-recently-pushed item (LIFO).
        /// Returns `.empty` if the deque has no items, `.item` if
        /// the owner won, or `.abort` if a thief stole the last
        /// element from under us.
        pub fn pop(self: *Self) Result {
            const b = self.bottom.load(.monotonic) - 1;
            // Store→Load ordering: the load of `top` must not move
            // ahead of the store to `bottom`, or the owner can read a
            // stale `top`, take the item without a CAS, and race a
            // thief that still sees the old `bottom`. Both double-
            // claim it. `.seq_cst` lowers to STLR then LDAR, which
            // arm64 keeps in order. `.release`/`.acquire` does not:
            // on Apple Silicon LLVM emits LDAPR for an acquire load,
            // and LDAPR may pass an earlier STLR.
            self.bottom.store(b, .seq_cst);
            const t = self.top.load(.seq_cst);

            if (t > b) {
                // Empty. Restore bottom = top so the next push
                // starts at the canonical position.
                self.bottom.store(t, .monotonic);
                return .empty;
            }

            // b >= t here, so the index is in the populated range.
            // The comment was load-bearing — make it an assert (rule
            // 3). Pairs with the `t > b` empty case handled just above.
            assert(t <= b);
            const idx: usize = @intCast(@as(u64, @bitCast(b)) & @as(u64, @bitCast(MASK)));
            // The masked index must land inside the buffer before we
            // read the slot (rule 11), paired with `push`'s write to
            // the same masked range.
            assert(idx < @as(usize, N));
            const item = self.buffer[idx];

            if (t < b) {
                // More than one element; no race possible.
                return .{ .item = item };
            }

            // Last element race. CAS `top` to claim it; either way,
            // restore bottom = old_bottom = b + 1 (because b is the
            // old bottom minus one).
            const cas = self.top.cmpxchgStrong(t, t + 1, .seq_cst, .seq_cst);
            self.bottom.store(b + 1, .monotonic);
            if (cas == null) {
                // We won the CAS — the item is ours.
                return .{ .item = item };
            }
            // Lost — a thief got it first.
            return .abort;
        }

        /// Thief-side. Steal the oldest-pushed item (FIFO). May be
        /// called from any thread except the owner.
        pub fn steal(self: *Self) Result {
            // `.seq_cst` on both loads joins them to `pop`'s store and
            // load in one total order, the fence Lê et al. place here.
            // It also acquires `push`'s release of `bottom`, so we
            // observe the buffer write.
            const t = self.top.load(.seq_cst);
            const b = self.bottom.load(.seq_cst);
            if (t >= b) return .empty;

            // Past the empty check at least one element is live, so
            // `top` sits strictly below `bottom` (rule 11) and the
            // masked `top` index is inside the buffer (rule 3) before
            // we read the slot.
            assert(t < b);
            const idx: usize = @intCast(@as(u64, @bitCast(t)) & @as(u64, @bitCast(MASK)));
            assert(idx < @as(usize, N));
            const item = self.buffer[idx];

            // CAS `top` to claim. If we lose, another thief or the
            // owner's last-element pop got there first.
            const cas = self.top.cmpxchgStrong(t, t + 1, .seq_cst, .seq_cst);
            if (cas == null) return .{ .item = item };
            return .abort;
        }

        /// Owner-only. Approximate count of live items. Thieves
        /// must NOT call this — they would need a fence pair we
        /// don't currently provide. Used for diagnostics; the count
        /// is racy with concurrent steals (always >= true count).
        pub fn ownerSize(self: *const Self) u32 {
            const b = self.bottom.load(.monotonic);
            const t = self.top.load(.acquire);
            const size = b - t;
            assert(size >= 0);
            assert(size <= @as(i64, N));
            return @intCast(size);
        }
    };
}

// =============================================================================
// Tests
// =============================================================================
//
// Scheduler-level contention tests live in `workers.zig` (real pthread
// spawning + QoS attachment). This module covers every single-thread
// state transition: empty/non-empty, first/last/middle pop,
// steal-on-empty, steal-on-last-element race.
// Race testing on a single thread is necessarily synthetic — we
// drive the CAS branches by direct deque calls.

const TestDeque = WorkStealingDeque(u64, 16);

test "WorkStealingDeque: empty pop returns .empty" {
    var d: TestDeque = undefined;
    d.initInPlace();
    try std.testing.expectEqual(TestDeque.Result.empty, d.pop());
    // Pop on empty must leave bottom == top, not bottom == -1.
    try std.testing.expectEqual(@as(i64, 0), d.bottom.load(.monotonic));
    try std.testing.expectEqual(@as(i64, 0), d.top.load(.monotonic));
}

test "WorkStealingDeque: empty steal returns .empty" {
    var d: TestDeque = undefined;
    d.initInPlace();
    try std.testing.expectEqual(TestDeque.Result.empty, d.steal());
}

test "WorkStealingDeque: push+pop is LIFO" {
    var d: TestDeque = undefined;
    d.initInPlace();
    d.push(1);
    d.push(2);
    d.push(3);
    try std.testing.expectEqual(@as(u32, 3), d.ownerSize());

    // Pops come back in reverse push order.
    try std.testing.expectEqual(TestDeque.Result{ .item = 3 }, d.pop());
    try std.testing.expectEqual(TestDeque.Result{ .item = 2 }, d.pop());
    try std.testing.expectEqual(TestDeque.Result{ .item = 1 }, d.pop());
    try std.testing.expectEqual(TestDeque.Result.empty, d.pop());
}

test "WorkStealingDeque: push+steal is FIFO" {
    var d: TestDeque = undefined;
    d.initInPlace();
    d.push(10);
    d.push(20);
    d.push(30);

    // Steals come back in push order (FIFO, oldest first).
    try std.testing.expectEqual(TestDeque.Result{ .item = 10 }, d.steal());
    try std.testing.expectEqual(TestDeque.Result{ .item = 20 }, d.steal());
    try std.testing.expectEqual(TestDeque.Result{ .item = 30 }, d.steal());
    try std.testing.expectEqual(TestDeque.Result.empty, d.steal());
}

test "WorkStealingDeque: pop wins last-element race when no thieves are present" {
    // Push one item; pop is the only consumer; pop must win the
    // CAS. This exercises the t == b branch in pop where the CAS
    // is the deciding step.
    var d: TestDeque = undefined;
    d.initInPlace();
    d.push(42);
    try std.testing.expectEqual(TestDeque.Result{ .item = 42 }, d.pop());
    try std.testing.expectEqual(TestDeque.Result.empty, d.pop());
}

test "WorkStealingDeque: steal sees buffer write through acquire-load of bottom" {
    // Single-thread analogue of the pub→steal happens-before chain.
    // Push commits via release-store of bottom; steal observes
    // through acquire-load. We verify the value comes back intact
    // — if memory ordering were wrong, the buffer slot might be
    // garbage, but on a single thread that's not observable. This
    // test is therefore a regression / structural check rather than
    // a memory-model proof; the proof lives in Lê et al. 2013.
    var d: TestDeque = undefined;
    d.initInPlace();

    var i: u64 = 0;
    while (i < 5) : (i += 1) d.push(i * 100);

    // Interleave pop (owner) and steal (thief). Single-thread, so
    // there's no contention; the point is that both paths return
    // the right values without corrupting state.
    try std.testing.expectEqual(TestDeque.Result{ .item = 0 }, d.steal()); // FIFO
    try std.testing.expectEqual(TestDeque.Result{ .item = 400 }, d.pop()); // LIFO
    try std.testing.expectEqual(TestDeque.Result{ .item = 100 }, d.steal());
    try std.testing.expectEqual(TestDeque.Result{ .item = 300 }, d.pop());
    try std.testing.expectEqual(TestDeque.Result{ .item = 200 }, d.pop());
    try std.testing.expectEqual(TestDeque.Result.empty, d.pop());
    try std.testing.expectEqual(TestDeque.Result.empty, d.steal());
}

test "WorkStealingDeque: fills to capacity and drains" {
    var d: TestDeque = undefined;
    d.initInPlace();

    // Fill exactly to capacity — must not assert.
    var i: u64 = 0;
    while (i < TestDeque.CAPACITY) : (i += 1) d.push(i);
    try std.testing.expectEqual(@as(u32, TestDeque.CAPACITY), d.ownerSize());

    // Drain via pop (LIFO).
    var expected: u64 = TestDeque.CAPACITY - 1;
    while (true) {
        const r = d.pop();
        switch (r) {
            .empty => break,
            .item => |v| {
                try std.testing.expectEqual(expected, v);
                if (expected == 0) break;
                expected -= 1;
            },
            .abort => unreachable,
        }
    }
    try std.testing.expectEqual(@as(u32, 0), d.ownerSize());
}

test "WorkStealingDeque: indices wrap correctly across many push/pop cycles" {
    // Run many more push/pop cycles than the buffer holds. With
    // power-of-two masking the indices keep advancing and wrap
    // through the buffer — this is the case where an off-by-one
    // in MASK arithmetic would trigger.
    var d: TestDeque = undefined;
    d.initInPlace();

    var cycle: u64 = 0;
    while (cycle < 1000) : (cycle += 1) {
        d.push(cycle);
        const r = d.pop();
        try std.testing.expectEqual(TestDeque.Result{ .item = cycle }, r);
    }
    try std.testing.expectEqual(@as(u32, 0), d.ownerSize());
}

test "WorkStealingDeque: steal then pop drains in mixed order" {
    var d: TestDeque = undefined;
    d.initInPlace();

    d.push(1);
    d.push(2);
    d.push(3);
    d.push(4);

    try std.testing.expectEqual(TestDeque.Result{ .item = 1 }, d.steal()); // top=1
    try std.testing.expectEqual(TestDeque.Result{ .item = 4 }, d.pop()); //  bottom=3
    try std.testing.expectEqual(TestDeque.Result{ .item = 2 }, d.steal()); // top=2
    try std.testing.expectEqual(TestDeque.Result{ .item = 3 }, d.pop()); //  bottom=2
    try std.testing.expectEqual(TestDeque.Result.empty, d.pop());
    try std.testing.expectEqual(TestDeque.Result.empty, d.steal());
}

test "WorkStealingDeque: layout has buffer/bottom/top on separate cache lines" {
    // Compile-time assertion would be cleaner but we can't take
    // `&self.bottom - &self.buffer` at comptime. Run-time check
    // suffices — the layout is fixed by `align(CACHE_LINE_BYTES)`.
    var d: TestDeque = undefined;
    d.initInPlace();

    const buffer_addr = @intFromPtr(&d.buffer);
    const bottom_addr = @intFromPtr(&d.bottom);
    const top_addr = @intFromPtr(&d.top);

    // Buffer end <= bottom start (buffer fits in its own region,
    // bottom is on a separate cache line).
    try std.testing.expect(bottom_addr >= buffer_addr + @sizeOf(@TypeOf(d.buffer)));
    // bottom and top are on different cache lines.
    try std.testing.expect(top_addr - bottom_addr >= CACHE_LINE_BYTES);
    // Both bottom and top are aligned.
    try std.testing.expectEqual(@as(usize, 0), bottom_addr % CACHE_LINE_BYTES);
    try std.testing.expectEqual(@as(usize, 0), top_addr % CACHE_LINE_BYTES);
}

// Goal: catch the owner and a thief both claiming the deque's last
// item, the race the StoreLoad ordering in `pop` exists to prevent.
// Method: each round the owner pushes two items and pops until empty
// while three thieves hammer `steal`. Two items, because the double
// claim needs one thief to take the first while the owner, reading a
// stale `top`, takes the second without a CAS and a second thief that
// still sees the old `bottom` steals it too. Every item must be claimed
// exactly once.
// Real threads, because no single-threaded schedule can reorder a load
// ahead of a store.
const RACE_ROUNDS: u32 = 100_000;
const RACE_ITEMS: u32 = RACE_ROUNDS * 2;
const RACE_THIEVES: u32 = 3;

const RaceState = struct {
    deque: TestDeque,
    claims: [RACE_ITEMS]std.atomic.Value(u8),
    done: std.atomic.Value(bool),
};

fn raceThief(state: *RaceState) void {
    assert(TestDeque.CAPACITY >= 2); // A round's two items fit.
    while (!state.done.load(.acquire)) {
        switch (state.deque.steal()) {
            .item => |item| _ = state.claims[@intCast(item)].fetchAdd(1, .monotonic),
            .empty, .abort => std.atomic.spinLoopHint(),
        }
    }
}

test "WorkStealingDeque: owner and thieves never both claim one item" {
    const state = try std.testing.allocator.create(RaceState);
    defer std.testing.allocator.destroy(state);

    state.deque.initInPlace();
    for (&state.claims) |*claim| claim.* = .init(0);
    state.done = .init(false);

    var thieves: [RACE_THIEVES]std.Thread = undefined;
    for (&thieves) |*thief| thief.* = try std.Thread.spawn(.{}, raceThief, .{state});

    var round: u32 = 0;
    while (round < RACE_ROUNDS) : (round += 1) {
        state.deque.push(round * 2);
        state.deque.push(round * 2 + 1);
        var pops: u32 = 0;
        while (pops < 2) : (pops += 1) {
            switch (state.deque.pop()) {
                .item => |item| _ = state.claims[@intCast(item)].fetchAdd(1, .monotonic),
                .empty, .abort => break,
            }
        }
    }
    state.done.store(true, .release);
    for (thieves) |thief| thief.join();

    var double_claims: u32 = 0;
    var lost_items: u32 = 0;
    for (&state.claims) |*claim| {
        const count = claim.load(.monotonic);
        if (count > 1) double_claims += 1;
        if (count == 0) lost_items += 1;
    }
    try std.testing.expectEqual(@as(u32, 0), double_claims);
    try std.testing.expectEqual(@as(u32, 0), lost_items);
}
