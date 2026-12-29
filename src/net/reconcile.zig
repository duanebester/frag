//! Client-side prediction reconciliation.
//!
//! When a fresh server snapshot for tick T lands on the client (via
//! `clientDecodeSnapshot`), this module's `reconcile` function:
//!
//!   1. Looks up the client's predicted state for tick T in the
//!      input history ring (`sim/input_history.zig`).
//!   2. Compares it against the authoritative
//!      `snap.players[my_slot]`.
//!   3. On mismatch beyond an epsilon, snaps the client's local
//!      `Player` to authoritative and *replays* every buffered
//!      `FrameCommand` from T+1 through `sim.tick_index - 1`. The
//!      replay uses the same `pawn.update` the live sim uses,
//!      so the post-replay state is the same as if the client had
//!      simulated forward from the correct starting state.
//!
//! Why a separate module (and not "inline in net.zig")
//! ---------------------------------------------------
//! Three reasons:
//!
//!   * Prediction reconciliation is a self-contained pure unit
//!     (snap + replay). Keeping it in its own module holds the
//!     client send/recv path (`net/client.zig`) small and focused
//!     rather than absorbing the replay loop inline.
//!
//!   * The reconciler is the only consumer of both the input
//!     history (a sim module) AND the snapshot delta decoder (a
//!     net module). Putting it in a separate module lets us
//!     express the dependency direction cleanly:
//!     `net/reconcile.zig` imports from both, but neither
//!     `net.zig` nor `sim/tick.zig` depends on it.
//!
//!   * Testability. The reconciler is a pure function of
//!     `(history, snap, my_slot, *Player, tick_index, bvh)` — no
//!     allocators, no IO. Tests can drive it directly with
//!     hand-rolled `WorldSnapshot`s and verify the snap+replay
//!     behaviour without spinning up a server.
//!
//! What we mutate
//! --------------
//! `reconcile` mutates **only** the local player capsule (`Player`
//! pointer) and writes outcome counters into a caller-owned
//! `Counters` struct. It does NOT:
//!
//!   * Touch sim's `tick_index` (the client keeps predicting
//!     forward unconditionally; reconciliation just snaps the
//!     player state to what it *should have been*).
//!   * Re-publish snapshots (the next `tickOnce` does that).
//!   * Re-run weapons / decals / projectiles. Server is
//!     authoritative for those; client doesn't predict them in v1.
//!   * Allocate. Replay walks the existing history ring.
//!
//! What we read
//! ------------
//! `reconcile` reads:
//!
//!   * `history` — to look up predicted state at tick T and replay
//!     commands T+1..now-1.
//!   * `snap` — the authoritative WorldSnapshot just decoded.
//!   * `my_slot` — index into `snap.players[]` for *this* client.
//!     In v1's single-peer testing scenario the engine pins this
//!     at 1 (slot 0 = host server, slot 1 = the one connected
//!     peer). Multi-peer support requires a stable peer-id
//!     parallel array in the snapshot (documented seam in
//!     `peer_players.zig`'s module doc).
//!   * `bvh` — the static-level BVH; passed through to
//!     `pawn.update` during replay so the capsule sweep
//!     resolves wall penetrations identically to the live sim.

const std = @import("std");
const assert = std.debug.assert;

const accel = @import("../core/bvh.zig");
const bodies = @import("../sim/systems/bodies.zig");
const input_history = @import("../sim/input_history.zig");
const input_state = @import("../game/input_state.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const pawn = @import("../game/player.zig");
const snapshot = @import("../core/snapshot.zig");
const simtick = @import("../sim/tick.zig");

// =============================================================================
// Tuning constants
// =============================================================================

/// Position mismatch threshold (squared distance in metres²):
/// (1 cm)². Client and server run the same deterministic sim on the
/// same inputs, so an honest prediction lands on the authoritative
/// position to within the wire quantum (1/4096 m ≈ 0.25 mm); anything
/// past 1 cm is a real divergence (a lost input, a hit, a respawn) and
/// gets snapped and replayed. Replay is cheap and deterministic, so
/// snapping often costs little.
///
/// This used to be 0.05 m², which reads like "5 cm" but is ~22 cm.
/// The VOPR (`vopr.zig`) showed what that band does: divergences under
/// it were never corrected, and about one seed in four ended with a
/// client parked 10–22 cm from its server position after six idle
/// seconds on a healed network. At (1 cm)² every seed converges.
///
/// The number is squared so we compare against `lengthSquared()`
/// directly and the comparison stays plainly geometric.
///
/// Module-private: only `reconcile` reads it. A regression that
/// bumps it is a review event inside this file (CLAUDE rule 10).
const POSITION_MISMATCH_THRESHOLD_SQ_M2: f32 = 0.01 * 0.01;

comptime {
    // Above the wire quantum (with margin for float noise), so an honest
    // prediction never snaps on rounding alone.
    const quantum_m: f32 = 1.0 / 4096.0;
    assert(POSITION_MISMATCH_THRESHOLD_SQ_M2 > (4.0 * quantum_m) * (4.0 * quantum_m));
}

/// Hard cap on how many ticks the replay loop can re-run. Bounded
/// by the history ring's window (`INPUT_RING_TICKS_PER_PEER = 64`)
/// minus a safety margin. CLAUDE rule 4: every loop has a limit.
///
/// In practice the replay distance is `sim.tick_index - snap.tick`,
/// which is bounded by `RTT × SIM_HZ` (typical LAN: 5–10 ms × 128 Hz
/// = ~1 tick; pessimistic internet: 100 ms × 128 Hz = 13 ticks).
/// If a snapshot is so old that replay would exceed the cap, we
/// skip the snap+replay and treat it as if the snapshot was lost
/// in transit — the next snapshot's reconciliation will recover.
///
/// Module-private: consumed only by the replay loop and the
/// comptime/test bound below (CLAUDE rule 10).
const MAX_REPLAY_TICKS: u32 = 60;

comptime {
    // The cap must fit inside the history ring's window. Otherwise
    // a long replay would walk past the ring's wraparound and
    // resurrect an unrelated stale entry. CLAUDE rule 3: this is
    // a structural invariant, asserted at compile time.
    assert(MAX_REPLAY_TICKS < limits.INPUT_RING_TICKS_PER_PEER);
}

// =============================================================================
// Outcome / counters
// =============================================================================

/// What `reconcile` did with the snapshot. The engine maps this
/// into named counters on `NetState`; the enum exists primarily
/// so the unit tests can verify each branch was taken.
pub const Outcome = enum(u8) {
    /// No history record for the snapshot's tick — either the
    /// snapshot is for a tick we haven't predicted yet (impossible
    /// — server tick is always <= client tick) or it's older
    /// than our ring window. Drop silently; the next snapshot's
    /// reconciliation will recover.
    no_history = 0,
    /// `my_slot` is outside `snap.player_count` — the server's
    /// snapshot didn't include our slot yet (handshake just
    /// completed, server's next snapshot will). No-op.
    slot_absent = 1,
    /// Predicted state matches authoritative within the epsilon.
    /// No mutation; this is the steady-state happy path.
    in_sync = 2,
    /// Mismatch detected and replay completed successfully. Local
    /// player has been snapped to authoritative and advanced
    /// forward via the buffered commands.
    snapped_and_replayed = 3,
    /// Replay would exceed `MAX_REPLAY_TICKS` (snapshot too old,
    /// server is far behind). Skip; the next snapshot will get
    /// us closer. Tracked separately so a sustained occurrence
    /// shows up in diagnostics.
    replay_too_long = 4,
};

/// Diagnostic counters surfaced by the `[net]` line. CLAUDE rule
/// 9: nouns over participles. Monotonic, never reset.
pub const Counters = struct {
    /// Total times `reconcile` was called.
    invocations_total: u64 = 0,
    /// Times the snapshot's tick had no matching history entry.
    no_history_total: u64 = 0,
    /// Times `my_slot` was outside `snap.player_count`.
    slot_absent_total: u64 = 0,
    /// Times prediction matched authoritative within the epsilon.
    in_sync_total: u64 = 0,
    /// Times a snap+replay was performed.
    snapped_total: u64 = 0,
    /// Sum of `replay_ticks` across every `snapped_total`. Divide
    /// by `snapped_total` to get the average replay depth; useful
    /// for verifying the prediction window matches the RTT.
    replay_ticks_total: u64 = 0,
    /// Times a snapshot was too old to replay within
    /// `MAX_REPLAY_TICKS`. Should stay at 0 on a healthy LAN.
    replay_too_long_total: u64 = 0,
};

// =============================================================================
// Main entry point
// =============================================================================

/// Reconcile sim's local player against the authoritative snapshot.
/// Pure function — mutates only `*player` and `*counters`. See the
/// module doc for the full contract.
///
/// Returns the `Outcome` so the engine's diagnostic line can split
/// counters by branch.
///
/// CLAUDE rule 5: 64 lines (the snap+replay path is the meaty bit).
pub fn reconcile(
    history: *const input_history.InputHistory,
    snap: *const snapshot.WorldSnapshot,
    my_slot: u32,
    player: *pawn.Player,
    sim_tick_index: u64,
    bvh: *const accel.Bvh,
    enemies: []const bodies.Body,
    counters: *Counters,
) Outcome {
    counters.invocations_total += 1;

    // Pre: `my_slot` must be a valid index into MAX_PLAYERS. A
    // higher value would mean the engine handed us a garbage slot,
    // which is a programming bug rather than a runtime condition.
    assert(my_slot < limits.MAX_PLAYERS);
    // Pre: snap.tick fits in u32 (server's tick_index never wraps
    // inside a session). CLAUDE rule 18: explicit conversion guard.
    assert(snap.tick <= std.math.maxInt(u32));

    // Slot-absence check — the snapshot doesn't include our slot
    // yet. Happens immediately after handshake before the server's
    // next publish runs `writePlayers`; resolves within one tick.
    if (my_slot >= snap.player_count) {
        counters.slot_absent_total += 1;
        return Outcome.slot_absent;
    }

    const snap_tick: u32 = @intCast(snap.tick);
    const predicted = input_history.inputHistoryLookup(history, snap_tick) orelse {
        counters.no_history_total += 1;
        return Outcome.no_history;
    };

    const authoritative: *const snapshot.PlayerSnapshot = &snap.players[my_slot];
    const dx = authoritative.transform.position.sub(predicted.player.position);
    const dist_sq = dx.lengthSquared();

    if (dist_sq <= POSITION_MISMATCH_THRESHOLD_SQ_M2) {
        counters.in_sync_total += 1;
        return Outcome.in_sync;
    }

    // Mismatch — replay path. `sim_tick_index` is sim's *next*
    // tick to produce; the last recorded prediction is at
    // `sim_tick_index - 1`. Replay covers `(snap_tick, last_pred]`.
    const last_predicted_tick: u32 = @intCast(sim_tick_index -| 1);
    if (last_predicted_tick <= snap_tick) {
        // Server is at or ahead of client (impossible in steady
        // state but possible for the first snapshot post-handshake
        // when the client hasn't ticked past the server's start).
        // Just snap; no replay needed.
        snapPlayerFromSnapshot(player, authoritative, &predicted.player);
        counters.snapped_total += 1;
        return Outcome.snapped_and_replayed;
    }

    const replay_ticks: u32 = last_predicted_tick - snap_tick;
    if (replay_ticks > MAX_REPLAY_TICKS) {
        counters.replay_too_long_total += 1;
        return Outcome.replay_too_long;
    }

    snapPlayerFromSnapshot(player, authoritative, &predicted.player);
    replayCommands(player, history, snap_tick, last_predicted_tick, bvh, enemies);

    counters.snapped_total += 1;
    counters.replay_ticks_total += replay_ticks;
    return Outcome.snapped_and_replayed;
}

// =============================================================================
// Helpers
// =============================================================================

/// Overwrite the local player's state with the authoritative slot
/// from the server's snapshot. The two layouts differ
/// (`Player` is sim's mutable struct; `PlayerSnapshot` is wire-
/// format-stable) so the copy is field-by-field. CLAUDE rule 13:
/// in-place, no struct literal on the stack.
///
/// `look_yaw` / `look_pitch` come from the authoritative snapshot
/// — but the *client* is the source of truth for look angles
/// (mouse input is local; server just records what the client
/// last reported). So a forward pass would prefer to keep the
/// client's current `yaw` / `pitch`. v1 takes the server's values
/// regardless, which means a reconciliation can briefly snap the
/// camera by a fraction of a degree. A future pass can split the
/// "look-only" replay (no snap) from the "movement" replay (snap).
/// CLAUDE rule 16: stating the trade-off so a future debugging
/// session attributes "my camera jitters on reconcile" correctly.
///
/// CLAUDE rule 5: 14 lines.
fn snapPlayerFromSnapshot(
    player: *pawn.Player,
    src: *const snapshot.PlayerSnapshot,
    predicted: *const pawn.Player,
) void {
    // Snapshots leave the swing, the jump forgiveness and the landing out.
    // The server ran them from these same commands, so what this client had
    // at that tick is what to resume.
    player.melee_ticks = predicted.melee_ticks;
    player.jump_wait_ticks = predicted.jump_wait_ticks;
    player.ledge_ticks = predicted.ledge_ticks;
    player.land_ticks = predicted.land_ticks;
    player.land_drop_mm = predicted.land_drop_mm;
    player.position = src.transform.position;
    player.velocity = src.velocity.linear;
    player.yaw = src.look_yaw;
    player.pitch = src.look_pitch;
    player.on_ground = (src.flags & snapshot.PLAYER_FLAG_ON_GROUND) != 0;
    // Player struct's _pad* fields are zero-init at sim startup
    // and never touched again. Asserted positively per CLAUDE
    // rule 11.
    assert(std.math.isFinite(player.position.x()));
    assert(std.math.isFinite(player.yaw));
}

/// Replay buffered commands from `(snap_tick, last_predicted_tick]`
/// through `pawn.update`. The player is already snapped to
/// the authoritative state for `snap_tick`; this walks forward to
/// re-derive the predicted state for the current sim tick.
///
/// Each missing history entry is treated as `zero_command` — a
/// dropped slot in the ring would only happen if `MAX_REPLAY_TICKS`
/// was misconfigured (the comptime assert against the ring window
/// catches this), so the missing-entry branch is essentially
/// dead code. The fallback keeps the loop safe rather than
/// panicking on a programming bug.
///
/// CLAUDE rule 5: 18 lines.
fn replayCommands(
    player: *pawn.Player,
    history: *const input_history.InputHistory,
    snap_tick: u32,
    last_predicted_tick: u32,
    bvh: *const accel.Bvh,
    enemies: []const bodies.Body,
) void {
    assert(last_predicted_tick > snap_tick);
    assert(last_predicted_tick - snap_tick <= MAX_REPLAY_TICKS);

    const tick_period_s: f32 = simtick.TICK_PERIOD_S;
    var t: u32 = snap_tick + 1;
    while (t <= last_predicted_tick) : (t += 1) {
        const slot = input_history.inputHistoryLookup(history, t);
        const cmd: input_state.FrameCommand = if (slot) |s| s.cmd else input_state.zero_command;
        const before = player.position;
        pawn.update(player, &cmd, tick_period_s, bvh);
        // Against where they are shown now. Where they were at each of
        // these ticks is a few centimetres off, which the next snapshot
        // settles.
        bodies.block(player, before, enemies, bvh);
    }
}

// =============================================================================
// Tests
// =============================================================================
//
// These tests drive `reconcile` against hand-built snapshots and a
// fresh history ring. The BVH is the box-map BVH (the same one sim
// uses) so the replay's capsule sweep matches sim's behaviour.

const testing = std.testing;
const test_arena = @import("../maps/test_arena.zig");

fn makeBvh(allocator: std.mem.Allocator) !*accel.Bvh {
    const b = try allocator.create(accel.Bvh);
    accel.initInPlace(b);
    accel.buildFromMesh(b, test_arena.map.vertices, test_arena.map.indices);
    return b;
}

fn makeHistory(allocator: std.mem.Allocator) !*input_history.InputHistory {
    const h = try allocator.create(input_history.InputHistory);
    input_history.inputHistoryInitInPlace(h);
    return h;
}

fn makeSnapshot(allocator: std.mem.Allocator) !*snapshot.WorldSnapshot {
    const s = try allocator.create(snapshot.WorldSnapshot);
    s.* = std.mem.zeroes(snapshot.WorldSnapshot);
    return s;
}

fn populateSnapshotPlayer(
    snap: *snapshot.WorldSnapshot,
    tick: u32,
    slot: u32,
    position: math.Vec3,
) void {
    snap.tick = tick;
    snap.player_count = slot + 1;
    snap.players[slot].transform.position = position;
    snap.players[slot].transform.rotation = math.Quat.identity;
    snap.players[slot].velocity.linear = math.Vec3.zero;
    snap.players[slot].health = 100;
    snap.players[slot].flags = snapshot.PLAYER_FLAG_ON_GROUND;
    snap.players[slot].look_yaw = 0;
    snap.players[slot].look_pitch = 0;
    snap.players[slot].shots_fired = 0;
}

fn makePlayerAt(x: f32) pawn.Player {
    var p: pawn.Player = undefined;
    pawn.initInPlace(&p, math.Vec3.init(x, 0, 1), 0);
    return p;
}

fn zeroCmd() input_state.FrameCommand {
    return input_state.zero_command;
}

test "no_history: tick without matching history entry returns no_history" {
    const gpa = testing.allocator;
    const bvh = try makeBvh(gpa);
    defer gpa.destroy(bvh);
    const h = try makeHistory(gpa);
    defer gpa.destroy(h);
    const snap = try makeSnapshot(gpa);
    defer gpa.destroy(snap);

    populateSnapshotPlayer(snap, 5, 1, math.Vec3.init(0, 0, 0.9));

    var player = makePlayerAt(0);
    var counters = Counters{};
    const outcome = reconcile(h, snap, 1, &player, 6, bvh, &.{}, &counters);

    try testing.expectEqual(Outcome.no_history, outcome);
    try testing.expectEqual(@as(u64, 1), counters.no_history_total);
    try testing.expectEqual(@as(u64, 1), counters.invocations_total);
}

test "slot_absent: my_slot >= snap.player_count returns slot_absent" {
    const gpa = testing.allocator;
    const bvh = try makeBvh(gpa);
    defer gpa.destroy(bvh);
    const h = try makeHistory(gpa);
    defer gpa.destroy(h);
    const snap = try makeSnapshot(gpa);
    defer gpa.destroy(snap);

    // Snapshot with only slot 0 (host) — my_slot=1 is absent.
    populateSnapshotPlayer(snap, 5, 0, math.Vec3.init(0, 0, 0.9));

    var player = makePlayerAt(0);
    var counters = Counters{};
    const outcome = reconcile(h, snap, 1, &player, 6, bvh, &.{}, &counters);

    try testing.expectEqual(Outcome.slot_absent, outcome);
    try testing.expectEqual(@as(u64, 1), counters.slot_absent_total);
}

test "in_sync: predicted matches authoritative within threshold" {
    const gpa = testing.allocator;
    const bvh = try makeBvh(gpa);
    defer gpa.destroy(bvh);
    const h = try makeHistory(gpa);
    defer gpa.destroy(h);
    const snap = try makeSnapshot(gpa);
    defer gpa.destroy(snap);

    // Predicted player at (5, 0, 0.9); record it for tick 10.
    var predicted = makePlayerAt(5);
    predicted.position = math.Vec3.init(5, 0, 0.9);
    _ = input_history.inputHistoryRecord(h, 10, zeroCmd(), &predicted);

    // Authoritative differs by 1 mm — within the 1 cm threshold.
    populateSnapshotPlayer(snap, 10, 1, math.Vec3.init(5.001, 0, 0.9));

    // Local player matches the prediction (no mutation expected).
    var player = predicted;
    var counters = Counters{};
    const outcome = reconcile(h, snap, 1, &player, 11, bvh, &.{}, &counters);

    try testing.expectEqual(Outcome.in_sync, outcome);
    try testing.expectEqual(@as(u64, 1), counters.in_sync_total);
    // Player wasn't snapped.
    try testing.expectEqual(@as(f32, 5.0), player.position.x());
}

test "snapped_and_replayed: mismatch triggers snap with no replay needed" {
    // Server tick equals client's last predicted tick → replay
    // length is 0, but we still snap to authoritative.
    const gpa = testing.allocator;
    const bvh = try makeBvh(gpa);
    defer gpa.destroy(bvh);
    const h = try makeHistory(gpa);
    defer gpa.destroy(h);
    const snap = try makeSnapshot(gpa);
    defer gpa.destroy(snap);

    // Predicted player at (5, 0, 0.9) for tick 10.
    var predicted = makePlayerAt(5);
    predicted.position = math.Vec3.init(5, 0, 0.9);
    _ = input_history.inputHistoryRecord(h, 10, zeroCmd(), &predicted);

    // Authoritative diverges by 2 m — well over threshold.
    populateSnapshotPlayer(snap, 10, 1, math.Vec3.init(3, 0, 0.9));

    var player = predicted;
    var counters = Counters{};
    // sim_tick_index = 11 means last_predicted = 10 = snap.tick.
    // No replay ticks needed.
    const outcome = reconcile(h, snap, 1, &player, 11, bvh, &.{}, &counters);

    try testing.expectEqual(Outcome.snapped_and_replayed, outcome);
    try testing.expectEqual(@as(u64, 1), counters.snapped_total);
    try testing.expectEqual(@as(u64, 0), counters.replay_ticks_total);
    // Player snapped to authoritative.
    try testing.expectEqual(@as(f32, 3), player.position.x());
}

test "snapped_and_replayed: replay walks predicted commands forward" {
    // Force a real replay: the client predicted itself at (2, 2,
    // 0.9) for ticks 10..13 (e.g. it thought a wall didn't stop
    // it), but the server says at tick 10 the player was at (0, 0,
    // 0.9). Replay 3 ticks of zero_command from (0, 0, 0.9); the
    // grounded player stays put.
    const gpa = testing.allocator;
    const bvh = try makeBvh(gpa);
    defer gpa.destroy(bvh);
    const h = try makeHistory(gpa);
    defer gpa.destroy(h);
    const snap = try makeSnapshot(gpa);
    defer gpa.destroy(snap);

    // Record predictions for ticks 10..13 at (2, 2, 0.9) — the
    // client thought it was here. zero_command for the replay
    // inputs so the replay's only motion source is gravity
    // (countered by the floor sweep).
    var p_pred: pawn.Player = undefined;
    pawn.initInPlace(&p_pred, math.Vec3.init(2, 2, 1), 0);
    _ = input_history.inputHistoryRecord(h, 10, zeroCmd(), &p_pred);
    _ = input_history.inputHistoryRecord(h, 11, zeroCmd(), &p_pred);
    _ = input_history.inputHistoryRecord(h, 12, zeroCmd(), &p_pred);
    _ = input_history.inputHistoryRecord(h, 13, zeroCmd(), &p_pred);

    // Authoritative says (0, 0, 0.9) at tick 10 — mismatch of
    // ~2.83 m from the predicted (2, 2, 0.9). Well over threshold.
    populateSnapshotPlayer(snap, 10, 1, math.Vec3.init(0, 0, 0.9));

    // Local player matches the (wrong) prediction (the live sim
    // walked forward from the wrong starting point).
    var player = p_pred;

    var counters = Counters{};
    // sim_tick_index = 14 → last_predicted = 13. Replay 11..13 = 3 ticks.
    const outcome = reconcile(h, snap, 1, &player, 14, bvh, &.{}, &counters);

    try testing.expectEqual(Outcome.snapped_and_replayed, outcome);
    try testing.expectEqual(@as(u64, 1), counters.snapped_total);
    try testing.expectEqual(@as(u64, 3), counters.replay_ticks_total);
    // After 3 ticks of zero-command + grounded, the player rests
    // at z = HEIGHT/2 = 0.9 with horizontal motion zero. The
    // post-snap starting point was (0, 0, 0.9) — zero input means
    // it stays there.
    try testing.expect(@abs(player.position.x()) < 0.01);
    try testing.expect(@abs(player.position.y()) < 0.01);
    try testing.expect(@abs(player.position.z() - 0.9) < 0.01);
    try testing.expect(player.on_ground);
}

test "replay_too_long: snapshot older than MAX_REPLAY_TICKS is skipped" {
    const gpa = testing.allocator;
    const bvh = try makeBvh(gpa);
    defer gpa.destroy(bvh);
    const h = try makeHistory(gpa);
    defer gpa.destroy(h);
    const snap = try makeSnapshot(gpa);
    defer gpa.destroy(snap);

    var p_pred: pawn.Player = undefined;
    pawn.initInPlace(&p_pred, math.Vec3.init(5, 0, 1), 0);
    _ = input_history.inputHistoryRecord(h, 1, zeroCmd(), &p_pred);

    // Authoritative diverges, but the snapshot is for tick 1 and
    // sim_tick_index is way ahead. Replay distance > cap.
    populateSnapshotPlayer(snap, 1, 1, math.Vec3.init(0, 0, 0.9));

    var player = makePlayerAt(99);
    var counters = Counters{};
    // sim_tick_index = MAX_REPLAY_TICKS + 5 → replay distance =
    // MAX_REPLAY_TICKS + 3 (> cap).
    const sim_tick: u64 = MAX_REPLAY_TICKS + 5;
    const outcome = reconcile(h, snap, 1, &player, sim_tick, bvh, &.{}, &counters);

    try testing.expectEqual(Outcome.replay_too_long, outcome);
    try testing.expectEqual(@as(u64, 1), counters.replay_too_long_total);
    try testing.expectEqual(@as(u64, 0), counters.snapped_total);
    // Player was NOT snapped; original position preserved.
    try testing.expectEqual(@as(f32, 99), player.position.x());
}

test "counters: invocations_total counts every call regardless of outcome" {
    const gpa = testing.allocator;
    const bvh = try makeBvh(gpa);
    defer gpa.destroy(bvh);
    const h = try makeHistory(gpa);
    defer gpa.destroy(h);
    const snap = try makeSnapshot(gpa);
    defer gpa.destroy(snap);

    populateSnapshotPlayer(snap, 5, 1, math.Vec3.init(0, 0, 0.9));

    var player = makePlayerAt(0);
    var counters = Counters{};
    _ = reconcile(h, snap, 1, &player, 6, bvh, &.{}, &counters);
    _ = reconcile(h, snap, 1, &player, 6, bvh, &.{}, &counters);
    _ = reconcile(h, snap, 1, &player, 6, bvh, &.{}, &counters);

    try testing.expectEqual(@as(u64, 3), counters.invocations_total);
}

test "MAX_REPLAY_TICKS is bounded by the history ring window" {
    // CLAUDE rule 4 sanity. Re-asserted at test time to catch
    // a future limits.zig change that breaks the bound.
    try testing.expect(MAX_REPLAY_TICKS < limits.INPUT_RING_TICKS_PER_PEER);
}

test "Outcome enum size is u8 — fits the diagnostic counter shape" {
    try testing.expectEqual(@as(usize, 1), @sizeOf(Outcome));
}

test "a correction in the middle of a swing plays out the rest of the swing" {
    // The server and the client run the same commands, but the client
    // starts 0.5 m off. After the correction it must be where the server
    // is. Replaying with the timer the client has by now, instead of the one
    // it had back then, plays the wrong part of the swing.
    const gpa = testing.allocator;
    const bvh = try makeBvh(gpa);
    defer gpa.destroy(bvh);
    const h = try makeHistory(gpa);
    defer gpa.destroy(h);
    const snap = try makeSnapshot(gpa);
    defer gpa.destroy(snap);

    var server = makePlayerAt(0);
    var client = makePlayerAt(0.5);
    var cmd = zeroCmd();
    cmd.melee = 1;
    const corrected_at: u32 = 6;
    const last: u32 = 25;
    for (1..last + 1) |t| {
        pawn.update(&server, &cmd, simtick.TICK_PERIOD_S, bvh);
        pawn.update(&client, &cmd, simtick.TICK_PERIOD_S, bvh);
        _ = input_history.inputHistoryRecord(h, @intCast(t), cmd, &client);
        if (t != corrected_at) continue;
        populateSnapshotPlayer(snap, corrected_at, 1, server.position);
        snap.players[1].velocity.linear = server.velocity;
    }
    var counters = Counters{};
    try testing.expectEqual(Outcome.snapped_and_replayed, reconcile(h, snap, 1, &client, last + 1, bvh, &.{}, &counters));
    try testing.expectApproxEqAbs(server.position.x(), client.position.x(), 1e-3);
    try testing.expectEqual(server.melee_ticks, client.melee_ticks);
}

test "a replay stops at an enemy, as the live tick does" {
    // The client ran into somebody standing 2 m ahead. A replay without them
    // would end inside, and the picture would jump with every snapshot.
    const gpa = testing.allocator;
    const bvh = try makeBvh(gpa);
    defer gpa.destroy(bvh);
    const h = try makeHistory(gpa);
    defer gpa.destroy(h);
    const snap = try makeSnapshot(gpa);
    defer gpa.destroy(snap);
    var player = makePlayerAt(0);
    var cmd = zeroCmd();
    cmd.move_forward = 1;
    const last: u32 = 50;
    for (1..last + 1) |t| _ = input_history.inputHistoryRecord(h, @intCast(t), cmd, &player);
    populateSnapshotPlayer(snap, 1, 1, player.position.add(math.Vec3.init(0.05, 0, 0)));
    var counters: Counters = .{};
    const enemy = player.position.add(math.Vec3.init(2, 0, 0));
    try testing.expectEqual(Outcome.snapped_and_replayed, reconcile(h, snap, 1, &player, last + 1, bvh, &.{.{ .position = enemy }}, &counters));
    try testing.expectApproxEqAbs(bodies.TOUCH_M, enemy.sub(player.position).length(), 0.01);
}
