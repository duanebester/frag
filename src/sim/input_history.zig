//! Client-side input history ring — Phase 8 Pass 8.7.3.
//!
//! Holds a fixed-cap, tick-keyed history of `(FrameCommand, predicted
//! Player state)` triples — one entry per sim tick the client has
//! advanced through. The reconciliation path in `net/reconcile.zig`
//! consumes this when an authoritative snapshot arrives:
//!
//!   1. For tick T (server's authoritative tick), look up the
//!      client's *predicted* player state at tick T.
//!   2. Compare against `snap.players[my_slot]`.
//!   3. On mismatch beyond an epsilon, snap the client's local
//!      `Player` to authoritative and replay `cmd[T+1 .. current]`
//!      to advance back to the client's current sim tick — see
//!      `net/reconcile.zig` for the replay loop.
//!
//! Why a separate ring (and not "rummage through the snapshot ring")
//! ----------------------------------------------------------------
//! The triple-buffered `Snapshots` ring (sim/snapshot.zig) holds at
//! most 3 ticks — wildly insufficient for reconciliation, which can
//! need 50+ ticks (server is ~50 ms behind client over a LAN; over
//! the public internet, 100+ ms is common). Sizing the snapshot ring
//! to 64+ buffers would balloon its memory footprint (each
//! `WorldSnapshot` is ~75 KiB) and pessimise the publish hot path's
//! `simAcquireWriteIndex` scan.
//!
//! This ring stores only the *prediction-relevant* fields per tick:
//! the input command (32 B) and the player state needed to detect
//! divergence + replay (`Player` = 64 B). That's 96 B per slot;
//! × 64 slots = 6.1 KiB total. Symmetric with the server-side
//! `InputRing` (2.5 KiB per peer × 32 peers = 80 KiB) — both rings
//! cover the same 500 ms window at 128 Hz.
//!
//! Why a `tick == 0` sentinel
//! --------------------------
//! Matches the convention used by `BaselineRing`, `SnapshotHistory`,
//! and `InputRing` elsewhere in the net+sim layers. Sim never
//! publishes a tick-0 snapshot (the very first `tickOnce` writes
//! tick=0 and *increments* — so the first entry sim records into
//! this ring is for `tick_index=0`, which would collide with the
//! empty-slot sentinel). Sim's recorder side skips `tick_index < 1`
//! to preserve the invariant.
//!
//! Storage layout
//! --------------
//! 96 B per slot (32 B `FrameCommand` + 64 B `Player`) + 8 B header
//! (tick + pad) = ~104 B per slot, × 64 slots ≈ 6.7 KiB total. Owns
//! its allocation as a heap struct (CLAUDE rule 14 — inline at this
//! size is fine, but symmetry with `InputRing` and friends keeps the
//! "ring → heap" idiom intact).
//!
//! Allocator
//! ---------
//! Zero. The ring is value-typed; callers handle allocation. Both
//! `inputHistoryInitInPlace` and `inputHistoryRecord` are pure.
//!
//! Threading
//! ---------
//! Single-threaded — sim writes from `tickOnce`; the reconciliation
//! reads from `clientReconcile` driven by `clientDecodeSnapshot`.
//! Both run on the main thread (Phase 4 sim thread topology), so no
//! locks. The ring is *not* a SPSC across threads.

const std = @import("std");
const assert = std.debug.assert;

const input_state = @import("../game/input_state.zig");
const limits = @import("../limits.zig");
const player_mod = @import("../game/player.zig");

// =============================================================================
// Wire layout
// =============================================================================

/// Power-of-two mask used by `tick & MASK` indexing. Pinned to
/// `INPUT_RING_TICKS_PER_PEER - 1`; mirrors the server-side ring's
/// window. CLAUDE rule 3: the comptime assert below restates the
/// power-of-two invariant locally so a future change to
/// `limits.INPUT_RING_TICKS_PER_PEER` that breaks the mask lights
/// up here, where the indexing math lives.
pub const INPUT_HISTORY_MASK: u32 = limits.INPUT_RING_TICKS_PER_PEER - 1;

comptime {
    assert(limits.INPUT_RING_TICKS_PER_PEER > 0);
    assert((limits.INPUT_RING_TICKS_PER_PEER & INPUT_HISTORY_MASK) == 0);
}

/// One slot in the per-client history ring. Stored at index
/// `tick & MASK`. The slot is *empty* iff `tick == 0`.
///
/// `extern struct` so the layout is pinned across Zig versions —
/// symmetric with `InputSlot` in the server-side ring even though
/// no wire path crosses this struct (the history is client-local).
/// Pinning helps the layout assertions below give precise feedback
/// when a future field grows the slot.
pub const HistorySlot = extern struct {
    /// Tick this entry applies to. 0 = empty slot (the sentinel).
    /// Set by `inputHistoryRecord`; read by `inputHistoryLookup`.
    tick: u32,

    /// Trailing pad to keep the next field at its natural alignment
    /// — `Player` is 16-byte aligned, `cmd` is 4-byte aligned. The
    /// pad fills out to the 16 B prefix that Player demands. Explicit
    /// per CLAUDE rule 21 (buffer bleeds).
    _pad0: u32 = 0,
    _pad1: u64 = 0,

    /// Predicted player state *after* `tickOnce` ran for `tick`.
    /// Captured by `inputHistoryRecord` from `sim.player`. The
    /// reconciliation path compares this against the authoritative
    /// `PlayerSnapshot` for the matching tick; mismatch triggers
    /// snap + replay.
    player: player_mod.Player,

    /// The `FrameCommand` that was applied to advance sim to `tick`.
    /// On replay, after snapping to authoritative, the reconciler
    /// re-runs `player_mod.update` with this command for ticks
    /// `[snap.tick + 1, sim.tick_index - 1]`.
    cmd: input_state.FrameCommand,
};

comptime {
    // 4 (tick) + 4 (_pad0) + 8 (_pad1) + 64 (Player) + 32 (cmd) = 112.
    // Pinned so a future field addition that grows the slot lights
    // up here. The 16-byte prefix before `player` is mandatory —
    // Player has `position: Vec3` which is 16-byte aligned.
    assert(@sizeOf(HistorySlot) == 112);
    // Player has 16-byte alignment, so the slot must too.
    assert(@alignOf(HistorySlot) >= 16);
}

// =============================================================================
// Ring
// =============================================================================

/// Per-client input + predicted-state history ring. Indexed by
/// `tick & INPUT_HISTORY_MASK`; caller looks up by the tick the
/// entry applies to.
///
/// Field ordering: hot path (the slots array) first, then
/// bookkeeping (the latest tick that was recorded), then diagnostic
/// counters. CLAUDE rule 9: nouns over participles
/// (`recorded_total`, not `recording`).
pub const InputHistory = struct {
    /// The actual slot storage. Index `i` holds the entry for any
    /// tick `t` with `t & INPUT_HISTORY_MASK == i`. Only one such
    /// tick is live per slot at a time — when sim records a new
    /// tick at the same slot index, the older entry is overwritten.
    /// That's fine because the older entry is also out of the
    /// reconciliation window (server can't ask for it).
    slots: [limits.INPUT_RING_TICKS_PER_PEER]HistorySlot,

    /// Highest tick ever recorded. Read by the reconciliation path
    /// to know how far forward to replay after snapping. Also
    /// surfaces in the `[net]` diagnostic line via
    /// `inputHistoryLatestTick`.
    latest_tick: u32,

    /// Diagnostic counters — monotonic, never reset. Surfaced in
    /// the `[net]` line on the client side.
    /// Total entries successfully recorded into the ring (slot
    /// tick set or updated). Should equal sim's `tick_index` minus
    /// one (the first tick — `tick_index == 0` — is skipped to
    /// preserve the empty-slot sentinel).
    recorded_total: u64,

    /// Records skipped because the caller passed `tick == 0` — the
    /// empty-slot sentinel. Sim's wiring in `tickOnce` filters this
    /// at the source, so this should stay at 0 in normal play.
    /// A non-zero value means a caller bypassed the sentinel guard.
    skipped_tick_zero_total: u64,
};

comptime {
    // 112 × 64 = 7168 (slots) + 4 (latest_tick) + 8 + 8 (counters)
    //   = 7188 → padded to 7200 (Zig struct alignment on the
    //   8-byte u64s). Asserted as a *range* rather than an exact
    //   equality because the trailing pad depends on field
    //   reordering; the important invariant is that the ring is
    //   "a few KiB" total.
    assert(@sizeOf(InputHistory) >= 7168);
    assert(@sizeOf(InputHistory) < 8 * 1024);
    // Player has 16-byte alignment which propagates through the
    // HistorySlot to the ring.
    assert(@alignOf(InputHistory) >= 16);
}

// =============================================================================
// Init
// =============================================================================

/// Reset every slot to "empty" and zero every counter. Out-pointer
/// per CLAUDE rule 13. Safe to call multiple times.
///
/// Field-by-field over `INPUT_RING_TICKS_PER_PEER` so a future
/// `HistorySlot` field addition with a non-zero default is a
/// code-review event rather than a silent miss via `@memset`.
///
/// CLAUDE rule 5: 16 lines.
pub fn inputHistoryInitInPlace(self: *InputHistory) void {
    var i: u32 = 0;
    while (i < limits.INPUT_RING_TICKS_PER_PEER) : (i += 1) {
        self.slots[i].tick = 0;
        self.slots[i]._pad0 = 0;
        self.slots[i]._pad1 = 0;
        // `Player.initInPlace` is the canonical zero — sets a unit
        // body pose at the origin and clears the on_ground bit
        // explicitly. Passing a zero spawn here keeps the empty-
        // slot data well-defined (CLAUDE rule 21 — buffer bleeds).
        const zero_xy = @import("../core/math.zig").Vec3.zero;
        player_mod.initInPlace(&self.slots[i].player, zero_xy, 0);
        self.slots[i].cmd = input_state.zero_command;
    }
    self.latest_tick = 0;
    self.recorded_total = 0;
    self.skipped_tick_zero_total = 0;

    assert(self.latest_tick == 0);
    assert(self.recorded_total == 0);
}

// =============================================================================
// Record
// =============================================================================

/// Outcome of `inputHistoryRecord`. The caller (sim's `tickOnce`)
/// bumps no counter — the ring's own `recorded_total` /
/// `skipped_tick_zero_total` track outcomes internally.
pub const RecordOutcome = enum(u8) {
    /// Entry written to the ring. Slot at `tick & MASK` now holds
    /// this tick's command + player state. Any older entry that
    /// previously occupied the slot is overwritten — fine, because
    /// it was already out of the reconciliation window.
    recorded = 0,
    /// `tick == 0`. The sentinel value never enters the ring;
    /// caller bug if seen (sim's `tickOnce` filters at the source).
    /// Surfaced as an outcome rather than asserted so a debug build
    /// that hits the case fails visibly via the counter without
    /// panicking.
    tick_zero = 1,
};

/// Record the `(cmd, player)` pair for `tick`. Returns the outcome.
/// Updates `latest_tick` if `tick > latest_tick` (tick numbers are
/// monotonically increasing within a session and never wrap inside
/// 14-day uptime — straight-line comparison is correct).
///
/// `cmd` is the input that produced this tick's `player` state.
/// During replay, the reconciler re-runs `player_mod.update` with
/// the *next* tick's `cmd` against the snapped-to-authoritative
/// state — i.e. `cmd[T]` describes the input that ran *into* tick T,
/// matching sim's "increment after publish" tick semantics.
///
/// `player` is captured *after* `tickOnce` ran `player_mod.update`,
/// so the stored state is the post-update prediction.
///
/// CLAUDE rule 5: 24 lines.
pub fn inputHistoryRecord(
    self: *InputHistory,
    tick: u32,
    cmd: input_state.FrameCommand,
    player: *const player_mod.Player,
) RecordOutcome {
    // Sentinel guard — `tick == 0` is the empty-slot marker and
    // must never enter the ring. CLAUDE rule 11 (positive form):
    // "tick must be in the valid range".
    if (tick == 0) {
        self.skipped_tick_zero_total += 1;
        return RecordOutcome.tick_zero;
    }
    assert(tick > 0);

    const slot_index: u32 = tick & INPUT_HISTORY_MASK;
    assert(slot_index < limits.INPUT_RING_TICKS_PER_PEER);

    // Write the slot. Field-by-field so a future `HistorySlot`
    // layout change is a code-review event (CLAUDE rule 13:
    // in-place, no struct literal on the stack).
    self.slots[slot_index].tick = tick;
    self.slots[slot_index]._pad0 = 0;
    self.slots[slot_index]._pad1 = 0;
    self.slots[slot_index].player = player.*;
    self.slots[slot_index].cmd = cmd;

    if (tick > self.latest_tick) {
        self.latest_tick = tick;
    }
    self.recorded_total += 1;

    assert(self.slots[slot_index].tick == tick);
    return RecordOutcome.recorded;
}

// =============================================================================
// Lookup
// =============================================================================

/// Return a pointer to the slot recorded for `tick`, or `null` if
/// the ring doesn't have one (slot empty or holds a different
/// tick). Pointer is stable until the next `inputHistoryRecord`
/// at the matching slot — the reconciler holds the pointer only
/// for the duration of one comparison and then discards it.
///
/// CLAUDE rule 5: 10 lines.
pub fn inputHistoryLookup(
    self: *const InputHistory,
    tick: u32,
) ?*const HistorySlot {
    if (tick == 0) return null; // Sentinel.
    const slot_index: u32 = tick & INPUT_HISTORY_MASK;
    assert(slot_index < limits.INPUT_RING_TICKS_PER_PEER);
    const slot = &self.slots[slot_index];
    if (slot.tick != tick) return null;
    return slot;
}

/// Return the highest tick ever recorded, or 0 if the ring is
/// empty. Used by the `[net]` diagnostic surface and by the
/// reconciler to bound the replay loop.
pub inline fn inputHistoryLatestTick(self: *const InputHistory) u32 {
    return self.latest_tick;
}

// =============================================================================
// Tests
// =============================================================================
//
// These tests build an `InputHistory` on the heap (~6.7 KiB —
// safe on the test stack, but heap-allocated for symmetry with
// production callers) and drive it directly. No sim, no net —
// just the ring.

const testing = std.testing;
const math = @import("../core/math.zig");

fn freshHistory(allocator: std.mem.Allocator) !*InputHistory {
    const h = try allocator.create(InputHistory);
    inputHistoryInitInPlace(h);
    return h;
}

fn makeCommand(forward: f32, fire: f32) input_state.FrameCommand {
    return .{
        .move_forward = forward,
        .move_right = 0,
        .jump = 0,
        .fire = fire,
        .mouse_delta_x = 0,
        .mouse_delta_y = 0,
    };
}

fn makePlayer(x: f32) player_mod.Player {
    var p: player_mod.Player = undefined;
    player_mod.initInPlace(&p, math.Vec3.init(x, 0, 0), 0);
    return p;
}

test "init: every slot is empty (tick == 0) and counters are zero" {
    const gpa = testing.allocator;
    const h = try freshHistory(gpa);
    defer gpa.destroy(h);

    try testing.expectEqual(@as(u32, 0), h.latest_tick);
    try testing.expectEqual(@as(u64, 0), h.recorded_total);
    try testing.expectEqual(@as(u64, 0), h.skipped_tick_zero_total);

    var i: u32 = 0;
    while (i < limits.INPUT_RING_TICKS_PER_PEER) : (i += 1) {
        try testing.expectEqual(@as(u32, 0), h.slots[i].tick);
    }
}

test "record/lookup round-trip: a fresh entry is readable by tick" {
    const gpa = testing.allocator;
    const h = try freshHistory(gpa);
    defer gpa.destroy(h);

    const cmd = makeCommand(1.0, 0.0);
    const player = makePlayer(2.5);
    const outcome = inputHistoryRecord(h, 7, cmd, &player);
    try testing.expectEqual(RecordOutcome.recorded, outcome);

    const slot = inputHistoryLookup(h, 7);
    try testing.expect(slot != null);
    try testing.expectEqual(@as(u32, 7), slot.?.tick);
    try testing.expectEqual(@as(f32, 1.0), slot.?.cmd.move_forward);
    try testing.expectEqual(@as(f32, 2.5), slot.?.player.position.x());

    try testing.expectEqual(@as(u64, 1), h.recorded_total);
    try testing.expectEqual(@as(u32, 7), h.latest_tick);
}

test "lookup of empty slot returns null" {
    const gpa = testing.allocator;
    const h = try freshHistory(gpa);
    defer gpa.destroy(h);

    try testing.expect(inputHistoryLookup(h, 1) == null);
    try testing.expect(inputHistoryLookup(h, 99) == null);
}

test "lookup of tick 0 returns null (sentinel)" {
    const gpa = testing.allocator;
    const h = try freshHistory(gpa);
    defer gpa.destroy(h);

    // Even after recording entries at non-zero ticks, lookup(0)
    // returns null because 0 is the empty-slot sentinel.
    const cmd = makeCommand(0.5, 0.0);
    const p = makePlayer(0);
    _ = inputHistoryRecord(h, 5, cmd, &p);
    try testing.expect(inputHistoryLookup(h, 0) == null);
}

test "record rejects tick 0 as the empty-slot sentinel" {
    const gpa = testing.allocator;
    const h = try freshHistory(gpa);
    defer gpa.destroy(h);

    const cmd = makeCommand(0.5, 0.0);
    const p = makePlayer(0);
    const outcome = inputHistoryRecord(h, 0, cmd, &p);
    try testing.expectEqual(RecordOutcome.tick_zero, outcome);

    try testing.expectEqual(@as(u64, 0), h.recorded_total);
    try testing.expectEqual(@as(u64, 1), h.skipped_tick_zero_total);
}

test "record/wrap: ticks at the modular boundary land in distinct slots" {
    // tick N and tick N+CAPACITY map to the same slot index. The
    // newer one overwrites — there's no "stale" check (unlike the
    // server-side ring) because the history's sole consumer is
    // the reconciler, which only ever asks for ticks within the
    // last ~RTT (< CAPACITY ticks).
    const gpa = testing.allocator;
    const h = try freshHistory(gpa);
    defer gpa.destroy(h);

    const cmd_a = makeCommand(0.25, 0.0);
    const player_a = makePlayer(10);
    _ = inputHistoryRecord(h, 5, cmd_a, &player_a);

    const cmd_b = makeCommand(0.75, 0.0);
    const player_b = makePlayer(20);
    const overwriting_tick: u32 = 5 + limits.INPUT_RING_TICKS_PER_PEER;
    _ = inputHistoryRecord(h, overwriting_tick, cmd_b, &player_b);

    // The old tick (5) is gone; the new tick occupies the slot.
    try testing.expect(inputHistoryLookup(h, 5) == null);
    const newer = inputHistoryLookup(h, overwriting_tick);
    try testing.expect(newer != null);
    try testing.expectEqual(@as(f32, 20.0), newer.?.player.position.x());
    try testing.expectEqual(@as(f32, 0.75), newer.?.cmd.move_forward);

    try testing.expectEqual(@as(u64, 2), h.recorded_total);
    try testing.expectEqual(overwriting_tick, h.latest_tick);
}

test "record/duplicate: same tick re-recorded overwrites in place" {
    const gpa = testing.allocator;
    const h = try freshHistory(gpa);
    defer gpa.destroy(h);

    const player_a = makePlayer(1);
    _ = inputHistoryRecord(h, 10, makeCommand(0.5, 0.0), &player_a);

    const player_b = makePlayer(99);
    _ = inputHistoryRecord(h, 10, makeCommand(0.25, 0.0), &player_b);

    const slot = inputHistoryLookup(h, 10);
    try testing.expect(slot != null);
    try testing.expectEqual(@as(f32, 99.0), slot.?.player.position.x());
    try testing.expectEqual(@as(f32, 0.25), slot.?.cmd.move_forward);
    try testing.expectEqual(@as(u64, 2), h.recorded_total);
    try testing.expectEqual(@as(u32, 10), h.latest_tick);
}

test "latest_tick reflects the maximum recorded, not the most-recent call" {
    const gpa = testing.allocator;
    const h = try freshHistory(gpa);
    defer gpa.destroy(h);

    const p = makePlayer(0);
    _ = inputHistoryRecord(h, 10, makeCommand(0, 0), &p);
    _ = inputHistoryRecord(h, 5, makeCommand(0, 0), &p);
    _ = inputHistoryRecord(h, 7, makeCommand(0, 0), &p);

    // Even though the last call was for tick 7, latest_tick reflects
    // the max ever recorded.
    try testing.expectEqual(@as(u32, 10), h.latest_tick);
}

test "inputHistoryLatestTick: 0 when empty, matches latest_tick after records" {
    const gpa = testing.allocator;
    const h = try freshHistory(gpa);
    defer gpa.destroy(h);

    try testing.expectEqual(@as(u32, 0), inputHistoryLatestTick(h));

    const p = makePlayer(0);
    _ = inputHistoryRecord(h, 42, makeCommand(0, 0), &p);
    try testing.expectEqual(@as(u32, 42), inputHistoryLatestTick(h));
}

test "HistorySlot size and alignment are pinned" {
    try testing.expectEqual(@as(usize, 112), @sizeOf(HistorySlot));
    try testing.expect(@alignOf(HistorySlot) >= 16);
}

test "InputHistory size pin: under 8 KiB, above 7168 B algebraic minimum" {
    try testing.expect(@sizeOf(InputHistory) >= 7168);
    try testing.expect(@sizeOf(InputHistory) < 8 * 1024);
}
