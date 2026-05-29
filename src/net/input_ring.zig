//! Per-peer server-side input ring — Phase 8 Pass 8.7.1.
//!
//! Holds a fixed-cap, tick-keyed history of `FrameCommand`s
//! received from one client. Sim later applies the input for tick
//! N from `inputRingLookup(ring, N)` (Pass 8.7.2 will wire that
//! side; Pass 8.7.1 ships only the ring itself + the recv path
//! that fills it).
//!
//! Why a tick-keyed ring (not a FIFO queue)
//! ----------------------------------------
//! The ring uses `tick & MASK` as its slot index. That gives:
//!
//!   * O(1) insert by tick, regardless of arrival order. A late
//!     packet whose tick is still inside the window lands in the
//!     right slot.
//!   * O(1) lookup by tick — exactly what sim needs ("give me the
//!     input for tick N").
//!   * Automatic eviction of older inputs as newer ones arrive,
//!     bounded by `INPUT_RING_TICKS_PER_PEER`. A peer that goes
//!     dark for >500 ms (the ring's window at 128 Hz) and then
//!     resumes sends inputs that immediately occupy fresh slots;
//!     the stale ones are overwritten on the next-cycle wrap, and
//!     sim sees "the most recent valid input for tick N" via
//!     lookup, never a stale one.
//!
//! A FIFO queue would force sim to scan the queue (or maintain a
//! parallel index) to find a specific tick — wasted work and
//! lookup-time non-determinism.
//!
//! Why a `tick == 0` sentinel
//! --------------------------
//! Matches the convention used by `BaselineRing` and
//! `SnapshotHistory` elsewhere in the net layer. Sim never
//! publishes a tick-0 snapshot (the very first `tickOnce` writes
//! tick=0 and increments; the publish-side gate in
//! `serverPublishToPeers` skips it). Clients similarly never
//! predict tick 0. So `tick == 0` reliably means "empty slot"
//! and a real input for tick N=0 would be a programming bug
//! either way.
//!
//! Storage layout
//! --------------
//! 40 bytes per slot (8 B header + 32 B `FrameCommand`), × 64
//! slots = 2.5 KiB per peer. × 32 peers = 80 KiB total. Holders
//! of this struct (today only `net/net.zig`'s `NetState`)
//! heap-allocate it (CLAUDE rule 14: > 50 KiB → heap).
//!
//! Allocator
//! ---------
//! Zero. The ring is value-typed; callers handle allocation. Both
//! `inputRingInitInPlace` and `inputRingRecord` are pure.
//!
//! Threading
//! ---------
//! Same as the rest of `net/`: not thread-safe. One ring per
//! peer; the sim driver owns both the recv side (in
//! `serverHandler`) and the apply side (sim tick loop). External
//! coordination is the caller's responsibility.

const std = @import("std");
const assert = std.debug.assert;

const input_state = @import("../game/input_state.zig");
const limits = @import("../limits.zig");

// =============================================================================
// Wire layout
// =============================================================================

/// Power-of-two mask used by `tick & MASK` indexing. Pinned to
/// `INPUT_RING_TICKS_PER_PEER - 1`; the `INPUT_RING_TICKS_PER_PEER`
/// power-of-two invariant is enforced by a comptime assertion in
/// `limits.zig`.
pub const INPUT_RING_MASK: u32 = limits.INPUT_RING_TICKS_PER_PEER - 1;

comptime {
    // Same invariant restated locally so a future change to
    // `limits.zig` that breaks the mask lights up here, where
    // the indexing math lives. CLAUDE rule 3: redundant assertions
    // at the consumer of the invariant are good defensive practice.
    assert(limits.INPUT_RING_TICKS_PER_PEER > 0);
    assert((limits.INPUT_RING_TICKS_PER_PEER & INPUT_RING_MASK) == 0);
}

/// One slot in the per-peer ring. Stored at index `tick & MASK`.
///
/// `extern struct` so the layout is pinned across Zig versions;
/// the ring is not yet wire-visible, but symmetry with `Connection`
/// and `BaselineSlot` keeps everything pinned for any future
/// debug-dump tool.
pub const InputSlot = extern struct {
    /// Tick this input applies to. 0 = empty slot (the sentinel
    /// described in the module doc). Set by `inputRingRecord`;
    /// read by `inputRingLookup`.
    tick: u32,

    /// Trailing pad to keep `cmd` at offset 8 (its natural 4-B
    /// alignment, plus 4 B of slack so a future field bump to a
    /// `u64 tick_received_us` doesn't shift `cmd`). CLAUDE rule 21:
    /// explicit padding documents the zero-fill expectation.
    _pad0: u32 = 0,

    /// The decoded input command. `extern struct`, 32 B, locked
    /// layout (see `game/input_state.zig`'s `FrameCommand` doc).
    cmd: input_state.FrameCommand,
};

comptime {
    // 4 (tick) + 4 (_pad0) + 32 (cmd) = 40. Asserted so a future
    // field addition that grows the slot lights up here.
    assert(@sizeOf(InputSlot) == 40);
    // FrameCommand needs 4-byte alignment; the slot's natural
    // alignment is 4 because every field is u32 / f32. Asserted
    // positively (CLAUDE rule 11).
    assert(@alignOf(InputSlot) == 4);
}

// =============================================================================
// Ring
// =============================================================================

/// Per-peer input ring. Indexed by `tick & INPUT_RING_MASK`;
/// caller looks up by the tick the input applies to.
///
/// Field ordering: hot path (the slots array) first, then
/// bookkeeping (the latest tick that was recorded), then diagnostic
/// counters. CLAUDE rule 9: nouns over participles
/// (`accepted_total`, not `accepting`).
pub const InputRing = struct {
    /// The actual slot storage. Index `i` holds the input for
    /// any tick `t` with `t & INPUT_RING_MASK == i`; per peer,
    /// only one such tick can be live at a time.
    slots: [limits.INPUT_RING_TICKS_PER_PEER]InputSlot,

    /// Highest tick ever recorded. Read by `inputRingLatestTick`
    /// for the diagnostic surface; sim will use it in Pass 8.7.2
    /// to know how far ahead the client is of the server's
    /// current tick.
    latest_tick: u32,

    /// Diagnostic counters. Monotonic, never reset. Surfaced in
    /// the `[net]` line on the server side.
    /// Total inputs accepted into the ring (slot tick set or
    /// updated). Does NOT include the same-tick re-record case
    /// — that's a no-op (see `inputRingRecord`'s doc).
    accepted_total: u64,

    /// Inputs dropped because the tick was older than the ring's
    /// window. Non-zero is fine when a client briefly stalls and
    /// catches up; sustained non-zero means the client is
    /// chronically lagging by more than `INPUT_RING_TICKS_PER_PEER`
    /// ticks (~500 ms at 128 Hz) — unrecoverable for this peer.
    dropped_stale_total: u64,

    /// Inputs received for a tick we already had. Common when the
    /// client retransmits an unacknowledged input (Pass 8.7.2
    /// adds the explicit retransmit; today the client sends one
    /// input per frame, so duplicates arrive only on multi-frame
    /// stalls). Bumping the counter helps a debug session
    /// attribute the cause of "ring full but sim sees few new
    /// inputs".
    duplicate_total: u64,
};

comptime {
    // 40 × 64 = 2560 (slots) + 4 (latest_tick) + 8 + 8 + 8
    //   (counters) = 2588 → padded to 2592 (Zig struct alignment
    //   on the 8-byte u64s). Asserted as a *range* rather than
    //   an exact equality because the trailing pad depends on
    //   field reordering; the important invariant is that the
    //   ring is "a few KiB" per peer.
    assert(@sizeOf(InputRing) >= 2560);
    assert(@sizeOf(InputRing) < 4096);
}

// =============================================================================
// Init
// =============================================================================

/// Reset every slot to "empty" and zero every counter. Out-
/// pointer per CLAUDE rule 13. Safe to call multiple times.
///
/// `@memset` on the slot array is one write per slot; we deliberately
/// loop here so a future "InputSlot has a non-zero default" never
/// silently degrades the empty-slot invariant.
///
/// CLAUDE rule 5: 14 lines.
pub fn inputRingInitInPlace(self: *InputRing) void {
    var i: u32 = 0;
    while (i < limits.INPUT_RING_TICKS_PER_PEER) : (i += 1) {
        self.slots[i].tick = 0;
        self.slots[i]._pad0 = 0;
        self.slots[i].cmd = input_state.zero_command;
    }
    self.latest_tick = 0;
    self.accepted_total = 0;
    self.dropped_stale_total = 0;
    self.duplicate_total = 0;

    assert(self.latest_tick == 0);
    assert(self.accepted_total == 0);
}

// =============================================================================
// Record
// =============================================================================

/// Outcome of `inputRingRecord`. The caller (server's input
/// handler) bumps the corresponding diagnostic counter.
pub const RecordOutcome = enum(u8) {
    /// Slot was empty (or held a stale tick that fell out of the
    /// window) — input written.
    accepted = 0,
    /// Slot already held the same tick. No-op; sim has already
    /// seen this input. The packet is most likely a duplicate
    /// from a client retransmit, harmless to drop.
    duplicate = 1,
    /// `tick == 0`. The sentinel value never enters the ring;
    /// caller bug if seen (clients don't predict tick 0).
    /// Surfaced as an outcome rather than asserted so the
    /// production server never panics on a hostile peer.
    tick_zero = 2,
    /// `tick` is older than `latest_tick - INPUT_RING_TICKS_PER_PEER`.
    /// The slot at `tick & MASK` now holds a strictly newer input;
    /// overwriting it would lose newer information for older.
    /// Drop.
    stale = 3,
};

/// Record `cmd` at `tick` in the ring. Returns the outcome.
/// Updates `latest_tick` if `tick > latest_tick` (wrap-aware
/// `sequenceGreaterThan` is not appropriate here because tick
/// numbers are monotonically increasing within a session and
/// never wrap inside a 14-day uptime — the comparison is
/// straight-line).
///
/// Diagnostic counters are bumped here so a `[net]` line that
/// shows "inputs received=N but accepted=0" attributes the cause
/// without needing to instrument the caller.
///
/// CLAUDE rule 5: 38 lines.
pub fn inputRingRecord(
    self: *InputRing,
    tick: u32,
    cmd: input_state.FrameCommand,
) RecordOutcome {
    // Sentinel guard — `tick == 0` is the empty-slot marker and
    // must never enter the ring. CLAUDE rule 11: positive form,
    // "tick must be in the valid range".
    if (tick == 0) {
        return RecordOutcome.tick_zero;
    }
    assert(tick > 0);

    // Stale check: if we've seen a tick that's more than a
    // ring's-width newer, the slot at `tick & MASK` holds that
    // newer input and we must not overwrite it. The window is
    // (latest_tick - INPUT_RING_TICKS_PER_PEER, latest_tick].
    if (self.latest_tick > 0 and
        self.latest_tick >= tick + limits.INPUT_RING_TICKS_PER_PEER)
    {
        self.dropped_stale_total += 1;
        return RecordOutcome.stale;
    }

    const slot_index: u32 = tick & INPUT_RING_MASK;
    assert(slot_index < limits.INPUT_RING_TICKS_PER_PEER);

    // Duplicate check: same tick already present. Counter bump
    // distinguishes "client retransmitted" from "client stalled".
    if (self.slots[slot_index].tick == tick) {
        self.duplicate_total += 1;
        return RecordOutcome.duplicate;
    }

    // Write the slot. Field-by-field so a future `InputSlot`
    // layout change is a code-review event (CLAUDE rule 13:
    // in-place init, no struct literal on the stack).
    self.slots[slot_index].tick = tick;
    self.slots[slot_index]._pad0 = 0;
    self.slots[slot_index].cmd = cmd;

    if (tick > self.latest_tick) {
        self.latest_tick = tick;
    }
    self.accepted_total += 1;

    assert(self.slots[slot_index].tick == tick);
    return RecordOutcome.accepted;
}

// =============================================================================
// Lookup
// =============================================================================

/// Return the input recorded for `tick`, or `null` if the ring
/// doesn't have one (slot empty or holds a different tick).
///
/// Sim's apply path in Pass 8.7.2 will look up tick N and fall
/// back to "repeat the most recent valid input" when this returns
/// null. That fallback policy is sim's, not this ring's — it
/// reports what it has, nothing more.
///
/// CLAUDE rule 5: 12 lines.
pub fn inputRingLookup(
    self: *const InputRing,
    tick: u32,
) ?input_state.FrameCommand {
    if (tick == 0) return null; // Sentinel.
    const slot_index: u32 = tick & INPUT_RING_MASK;
    assert(slot_index < limits.INPUT_RING_TICKS_PER_PEER);
    const slot = &self.slots[slot_index];
    if (slot.tick != tick) return null;
    return slot.cmd;
}

/// Return the highest tick ever recorded, or 0 if the ring is
/// empty. Used by the `[net]` diagnostic surface and (later) by
/// sim's "how far ahead is this peer" math.
pub inline fn inputRingLatestTick(self: *const InputRing) u32 {
    return self.latest_tick;
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

fn makeCommand(forward: f32, fire: f32) input_state.FrameCommand {
    return .{
        .move_forward = forward,
        .move_right = 0,
        .jump = 0,
        .fire = fire,
        .mouse_delta_x = 0,
        .mouse_delta_y = 0,
        .view_tick = 0,
        ._pad1 = 0,
    };
}

test "init: every slot is empty (tick == 0) and counters are zero" {
    var ring: InputRing = undefined;
    inputRingInitInPlace(&ring);
    var i: u32 = 0;
    while (i < limits.INPUT_RING_TICKS_PER_PEER) : (i += 1) {
        try testing.expectEqual(@as(u32, 0), ring.slots[i].tick);
    }
    try testing.expectEqual(@as(u32, 0), ring.latest_tick);
    try testing.expectEqual(@as(u64, 0), ring.accepted_total);
    try testing.expectEqual(@as(u64, 0), ring.dropped_stale_total);
    try testing.expectEqual(@as(u64, 0), ring.duplicate_total);
}

test "record/lookup round-trip: a fresh input is readable by tick" {
    // The happy path. Record one input for a non-zero tick;
    // lookup of the same tick returns the exact command.
    var ring: InputRing = undefined;
    inputRingInitInPlace(&ring);

    const cmd = makeCommand(1.0, 1.0);
    const outcome = inputRingRecord(&ring, 42, cmd);
    try testing.expectEqual(RecordOutcome.accepted, outcome);
    try testing.expectEqual(@as(u32, 42), ring.latest_tick);
    try testing.expectEqual(@as(u64, 1), ring.accepted_total);

    const got = inputRingLookup(&ring, 42).?;
    try testing.expectEqual(cmd.move_forward, got.move_forward);
    try testing.expectEqual(cmd.fire, got.fire);
}

test "lookup of empty slot returns null" {
    var ring: InputRing = undefined;
    inputRingInitInPlace(&ring);
    try testing.expectEqual(@as(?input_state.FrameCommand, null), inputRingLookup(&ring, 7));
}

test "lookup of tick 0 returns null (sentinel)" {
    // The sentinel value is reserved for empty slots; the lookup
    // path must reject it unconditionally so a recorded slot
    // that coincidentally has `tick==0` never escapes (it can't
    // — record refuses tick 0 — but the lookup side asserts the
    // invariant from the other end).
    var ring: InputRing = undefined;
    inputRingInitInPlace(&ring);
    _ = inputRingRecord(&ring, 1, makeCommand(0.5, 0));
    try testing.expectEqual(@as(?input_state.FrameCommand, null), inputRingLookup(&ring, 0));
}

test "record rejects tick 0 as the empty-slot sentinel" {
    var ring: InputRing = undefined;
    inputRingInitInPlace(&ring);
    const outcome = inputRingRecord(&ring, 0, makeCommand(1, 0));
    try testing.expectEqual(RecordOutcome.tick_zero, outcome);
    try testing.expectEqual(@as(u64, 0), ring.accepted_total);
    try testing.expectEqual(@as(u32, 0), ring.latest_tick);
}

test "record/duplicate: same tick re-recorded returns duplicate, doesn't bump accepted" {
    // Client retransmits its previous input occasionally; the
    // ring should treat it as a no-op rather than a count.
    var ring: InputRing = undefined;
    inputRingInitInPlace(&ring);

    _ = inputRingRecord(&ring, 100, makeCommand(1, 0));
    const second = inputRingRecord(&ring, 100, makeCommand(1, 0));
    try testing.expectEqual(RecordOutcome.duplicate, second);
    try testing.expectEqual(@as(u64, 1), ring.accepted_total);
    try testing.expectEqual(@as(u64, 1), ring.duplicate_total);
}

test "record/out-of-order: a late tick still lands in its slot" {
    // Late packets are common on the wire; the ring's tick-
    // keyed indexing must place them correctly regardless of
    // arrival order.
    var ring: InputRing = undefined;
    inputRingInitInPlace(&ring);

    _ = inputRingRecord(&ring, 10, makeCommand(0.5, 0));
    _ = inputRingRecord(&ring, 12, makeCommand(0.75, 0));
    // Tick 11 arrives last but should still be placed.
    const out = inputRingRecord(&ring, 11, makeCommand(0.25, 0));
    try testing.expectEqual(RecordOutcome.accepted, out);

    // All three are individually addressable.
    try testing.expectEqual(@as(f32, 0.5), inputRingLookup(&ring, 10).?.move_forward);
    try testing.expectEqual(@as(f32, 0.25), inputRingLookup(&ring, 11).?.move_forward);
    try testing.expectEqual(@as(f32, 0.75), inputRingLookup(&ring, 12).?.move_forward);
    // latest_tick reflects the maximum seen so far, not the
    // most-recently-recorded one.
    try testing.expectEqual(@as(u32, 12), ring.latest_tick);
}

test "record/stale: tick more than a ring-width behind latest_tick is dropped" {
    // The ring's window is (latest - WIDTH, latest]; a tick at
    // or below `latest - WIDTH` belongs to an older cycle and
    // must not overwrite the newer slot.
    var ring: InputRing = undefined;
    inputRingInitInPlace(&ring);

    const newest_tick: u32 = limits.INPUT_RING_TICKS_PER_PEER + 10;
    _ = inputRingRecord(&ring, newest_tick, makeCommand(1, 1));
    try testing.expectEqual(newest_tick, ring.latest_tick);

    // tick = 10 → exactly one full ring behind; same slot as
    // newest_tick. Must be rejected.
    const stale_tick: u32 = newest_tick - limits.INPUT_RING_TICKS_PER_PEER;
    const out = inputRingRecord(&ring, stale_tick, makeCommand(0, 0));
    try testing.expectEqual(RecordOutcome.stale, out);
    try testing.expectEqual(@as(u64, 1), ring.dropped_stale_total);

    // The newer slot at this index still holds newest_tick's data.
    const got = inputRingLookup(&ring, newest_tick).?;
    try testing.expectEqual(@as(f32, 1), got.fire);
    // The stale tick is *not* present (lookup must miss it).
    try testing.expectEqual(@as(?input_state.FrameCommand, null), inputRingLookup(&ring, stale_tick));
}

test "record/wrap: ticks at the modular boundary land in distinct slots" {
    // Cover the case where tick indices wrap around the mask.
    // The ring's window math is straight-line (not modular), so
    // a sequence of ticks `1, 2, 3, ..., 2 * WIDTH + 1` evicts
    // the early entries cleanly as the new ones overwrite them.
    var ring: InputRing = undefined;
    inputRingInitInPlace(&ring);

    var t: u32 = 1;
    while (t <= 2 * limits.INPUT_RING_TICKS_PER_PEER + 1) : (t += 1) {
        const out = inputRingRecord(&ring, t, makeCommand(@as(f32, @floatFromInt(t)) * 0.01, 0));
        try testing.expectEqual(RecordOutcome.accepted, out);
    }
    // The last `WIDTH` ticks are present; everything older has
    // been overwritten by its new owner.
    const window_lo: u32 = (2 * limits.INPUT_RING_TICKS_PER_PEER + 1) - limits.INPUT_RING_TICKS_PER_PEER + 1;
    var v: u32 = window_lo;
    while (v <= 2 * limits.INPUT_RING_TICKS_PER_PEER + 1) : (v += 1) {
        const got = inputRingLookup(&ring, v);
        try testing.expect(got != null);
    }
    // The very first tick should be gone (its slot now holds a
    // newer tick whose `tick != 1`).
    try testing.expectEqual(@as(?input_state.FrameCommand, null), inputRingLookup(&ring, 1));
}

test "latest_tick reflects the maximum recorded, not the most-recent call" {
    // Verify the bookkeeping invariant the diagnostic surface
    // depends on: latest_tick is monotone, even when out-of-order
    // arrivals interleave.
    var ring: InputRing = undefined;
    inputRingInitInPlace(&ring);

    _ = inputRingRecord(&ring, 100, makeCommand(0, 0));
    try testing.expectEqual(@as(u32, 100), ring.latest_tick);

    _ = inputRingRecord(&ring, 50, makeCommand(0, 0));
    try testing.expectEqual(@as(u32, 100), ring.latest_tick);

    _ = inputRingRecord(&ring, 200, makeCommand(0, 0));
    try testing.expectEqual(@as(u32, 200), ring.latest_tick);
}

test "inputRingLatestTick: 0 when empty, matches latest_tick after records" {
    var ring: InputRing = undefined;
    inputRingInitInPlace(&ring);
    try testing.expectEqual(@as(u32, 0), inputRingLatestTick(&ring));
    _ = inputRingRecord(&ring, 42, makeCommand(0, 0));
    try testing.expectEqual(@as(u32, 42), inputRingLatestTick(&ring));
}

test "InputSlot size and alignment are pinned" {
    // CLAUDE rule 3: redundant runtime check of the comptime
    // invariant. Surfaced in the test summary so a future field
    // bump is visible.
    try testing.expectEqual(@as(usize, 40), @sizeOf(InputSlot));
    try testing.expectEqual(@as(usize, 4), @alignOf(InputSlot));
}
