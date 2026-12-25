//! Sim system — match referee (Milestone 1).
//!
//! The `SimState`-aware driver for the pure `game/match.zig` leaf. It
//! is the rank-3 half of the §3 split: the leaf (rank 2) counts,
//! compares, and transitions over primitives; this referee reads the
//! tick clock and config off `SimState`, applies the chosen phase
//! transition, and runs the one side effect the leaf can't reach — the
//! round reset (re-pose every slot, zero the frag table).
//!
//! Called once per tick by `tick.tickOnce`, after damage has been
//! attributed and before the snapshot is published, so the published
//! snapshot reflects this tick's phase. Mirrors the shape of the other
//! system drivers (`damage.zig`, `respawn.zig`): a thin `SimState`
//! wrapper that delegates the real logic downward.
//!
//! Determinism: every input is a deterministic function of the tick
//! stream — `victorySlot` scans the frag table the deterministic
//! `recordFrag` built, and `nextPhase` keys off `tick_index`. Two
//! replays of the same kill/tick stream walk the same phases and reset
//! at the same tick (CLAUDE rule 11; the milestone doc §8).

const std = @import("std");
const assert = std.debug.assert;

const damage = @import("damage.zig");
const limits = @import("../../limits.zig");
const match = @import("../../game/match.zig");
const respawn = @import("respawn.zig");
const sides = @import("../teams.zig");
const tick = @import("../tick.zig");

const SimState = tick.SimState;

/// Advance the match phase clock by one tick. Pure bookkeeping on the
/// common tick (no phase change ⇒ early return, CLAUDE rule 8: keep the
/// data-plane tick cheap); the rare control-plane transition runs its
/// one entry side effect via `applyTransition`.
///
/// CLAUDE rule 5: 22 lines.
pub fn advance(self: *SimState) void {
    // `tick_index` is taken modulo 2^32; `nextPhase` uses wrapping
    // subtraction so a phase straddling the wrap still measures right
    // (the leaf's own contract). CLAUDE rule 18: the mask is the
    // explicit u64→u32 narrowing.
    const now_tick: u32 = @intCast(self.tick_index & 0xFFFF_FFFF);

    // First slot at the frag limit, or null. Computed every tick (a
    // 33-entry scan — trivial) so the value is ready to stamp into
    // `leader_slot` the moment `.live → .over` fires; `nextPhase`
    // ignores it outside `.live`.
    // With teams the limit counts a whole side's kills.
    const winner = if (self.teams) |teams| teams.victorySlot(&self.match) else self.match.victorySlot();

    const next = match.nextPhase(
        self.match.phase,
        self.match.phase_started_tick,
        now_tick,
        winner != null,
        .{
            .over_ticks = limits.MATCH_OVER_TICKS,
            .time_limit_ticks = limits.MATCH_TIME_LIMIT_TICKS,
        },
    );

    // Common case: the phase held this tick. Nothing to stamp, no side
    // effect — the cheap data-plane path.
    if (next == self.match.phase) return;
    // Only a finished clock or a winner ends a live round.
    if (next == .live) assert(self.match.phase == .over);
    applyTransition(self, next, winner, now_tick);
    assert(self.match.phase == next);
}

/// Take over what the server says about the match, with this client's own
/// player as `HOST_INDEX`. `table` holds the sides while there are any.
pub fn adopt(self: *SimState, table: *sides.Teams, board: *const sides.Board) void {
    assert(!damage.mayHurt(self));
    assert(board.state.frag_limit > 0);
    // Everyone is back at their end, and whatever was in the air is gone.
    const new_round = board.state.phase == .live and board.state.phase_started_tick != self.match.phase_started_tick;
    if (new_round) self.grenades.clear();
    self.match = board.state;
    if (board.sides) |news| {
        table.sides = news;
        table.kills_left = board.kills_left;
        self.teams = table;
    } else {
        self.teams = null;
    }
    assert(self.match.phase == board.state.phase);
}

/// Apply a phase change: run the destination phase's one entry side
/// effect, then stamp the new phase + its start tick. Split out of
/// `advance` so the hot tick stays branch-light and this rare path
/// carries the heavier asserts (CLAUDE rule 5 / rule 8).
///
/// CLAUDE rule 5: 34 lines.
fn applyTransition(self: *SimState, next: match.MatchPhase, winner: ?u32, now_tick: u32) void {
    assert(next != self.match.phase);

    // Total switch over the destination phase (CLAUDE rule 11): each
    // edge asserts the only legal source phase and runs its entry
    // effect. The phase + start-tick stamp below is common to all.
    switch (next) {
        .live => {
            // Reached only from `.over`: the scoreboard hold elapsed,
            // so start a fresh round. The reset must come before the
            // next `advance`, or the old winning score would end it.
            assert(self.match.phase == .over);
            roundReset(self);
        },
        .over => {
            // Reached only from `.live`. v1 disables the time limit
            // (`MATCH_TIME_LIMIT_TICKS == 0`), so `.live → .over` fires
            // solely on a frag-limit victory and `winner` is always
            // present. The assert pins that: when the time-limit
            // follow-up lands (doc §9) it must add a win-by-frags
            // tiebreak here for the `winner == null` clock-expiry case.
            assert(self.match.phase == .live);
            assert(limits.MATCH_TIME_LIMIT_TICKS == 0);
            self.match.leader_slot = winner orelse unreachable;
            assert(self.match.leader_slot < match.FRAG_TABLE_SIZE);
        },
    }

    self.match.phase = next;
    self.match.phase_started_tick = now_tick;
    assert(self.match.phase == next);
}

/// Round reset on the `.over → .live` edge: re-pose + re-arm every
/// slot at full HP (via the respawn machinery) and zero the frag/death
/// table so the next round starts clean.
///
/// CLAUDE rule 5: 12 lines.
fn roundReset(self: *SimState) void {
    respawn.respawnAllSlots(self);
    self.grenades.clear();
    @memset(self.match.frags[0..], 0);
    @memset(self.match.deaths[0..], 0);
    self.match.leader_slot = 0;
    if (self.teams) |teams| teams.kills_left = .{ 0, 0 };

    // Post: no stale frag/death row survives into the new round
    // (CLAUDE rule 21 — buffer bleed). Sample both ends of the table
    // (rule 3): a peer slot and the host slot's region.
    assert(self.match.frags[0] == 0);
    assert(self.match.frags[match.FRAG_TABLE_SIZE - 1] == 0);
}

// =============================================================================
// Tests
// =============================================================================
//
// Goal: prove the `SimState`-aware referee drives the full phase walk
// (live → over → live) at the right ticks, stamps the
// winner on entry to `.over`, and clears the table + restores HP on the
// round reset. We build a *minimal* `SimState` — only the fields the
// referee and `respawnAllSlots` touch (player, weapon, health, match,
// the null peer-players pointer, the tick index). The rest of the
// 100-plus-field struct stays `undefined` because no code path here
// dereferences it; a full sim rig (world + snapshots + BVH + rings)
// would be ~2.5 MiB of setup for logic that never reads any of it.
//
// The determinism test runs the identical script into two independent
// states and compares the resulting match field-by-field — the
// referee-level mirror of the snapshot replay gate (doc §8).

const testing = std.testing;
const math = @import("../../core/math.zig");
const pawn = @import("../../game/player.zig");
const vitals = @import("../health.zig");
const weapons = @import("../weapons.zig");

/// Build a `SimState` with only the referee-relevant fields live. The
/// caller owns the allocation (returned for `destroy`). `peer_players`
/// is null, so `respawnAllSlots` re-poses only the host — exactly the
/// offline host-only shape.
fn initRefereeRig(frag_limit: u16) !*SimState {
    const self = try testing.allocator.create(SimState);
    pawn.initInPlace(&self.player, math.Vec3.zero, 0);
    weapons.initInPlace(&self.weapon);
    vitals.healthInitInPlace(&self.health);
    self.match.initInPlace(frag_limit, 0);
    self.peer_players = null;
    self.teams = null;
    self.host_plays = true;
    self.tick_index = 0;
    return self;
}

/// Drive one referee scenario into `self`: live, score `winner_slot` to
/// exactly the frag limit, → over, → live (reset).
/// Returns nothing; the caller inspects `self.match` afterwards. Keeps
/// the two tests (behaviour + determinism) running the identical path.
fn runRefereeScenario(self: *SimState, winner_slot: u32) void {
    self.tick_index = 0;
    advance(self);
    assert(self.match.phase == .live);

    // Score the winner to exactly the limit while live.
    var k: u16 = 0;
    while (k < self.match.frag_limit) : (k += 1) {
        self.match.recordFrag(winner_slot, winner_slot +% 1);
    }

    // Next advance sees the victory → over.
    self.tick_index = 100;
    advance(self);
    assert(self.match.phase == .over);

    // One tick short of the scoreboard hold: the board still stands.
    self.tick_index = 100 + limits.MATCH_OVER_TICKS - 1;
    advance(self);
    assert(self.match.phase == .over);

    // Scoreboard hold elapsed → live (round reset).
    self.tick_index = 100 + limits.MATCH_OVER_TICKS;
    advance(self);
    assert(self.match.phase == .live);

    // The old winning score is gone, so the new round keeps going.
    self.tick_index += 1;
    advance(self);
    assert(self.match.phase == .live);
}

test "referee: a frag-limit victory flips live to over and stamps the leader" {
    const self = try initRefereeRig(5);
    defer testing.allocator.destroy(self);

    // Slot 7 reaches limit-1: no victory yet (positive space, rule 11).
    var k: u16 = 0;
    while (k < 4) : (k += 1) self.match.recordFrag(7, 0);
    self.tick_index = 10;
    advance(self);
    try testing.expectEqual(match.MatchPhase.live, self.match.phase);

    // The fifth frag puts slot 7 at the limit; the next advance ends it.
    self.match.recordFrag(7, 0);
    self.tick_index = 11;
    advance(self);
    try testing.expectEqual(match.MatchPhase.over, self.match.phase);
    try testing.expectEqual(@as(u32, 7), self.match.leader_slot);
    try testing.expectEqual(11, self.match.phase_started_tick);
}

test "referee: round reset goes live again, zeroes the table, and restores HP" {
    const self = try initRefereeRig(3);
    defer testing.allocator.destroy(self);

    // Kill the host's HP slot directly so the reset has something to
    // restore. We write the table by *slot* index (`HOST_INDEX`), not
    // through `applyDamage` (which keys off a wire id, where the host
    // is `PLAYER_ID_HOST`, not `HOST_INDEX`).
    self.health.hp[vitals.HOST_INDEX] = 0;
    self.health.death_tick[vitals.HOST_INDEX] = 5;
    try testing.expectEqual(@as(u16, 0), self.health.hp[vitals.HOST_INDEX]);

    runRefereeScenario(self, 2);

    // Live again with a clean table (rule 21: every row zeroed).
    try testing.expectEqual(match.MatchPhase.live, self.match.phase);
    for (self.match.frags) |f| try testing.expectEqual(@as(u16, 0), f);
    for (self.match.deaths) |d| try testing.expectEqual(@as(u16, 0), d);
    try testing.expectEqual(@as(u32, 0), self.match.leader_slot);

    // HP restored for the host (and a sampled peer slot) by the reset.
    try testing.expectEqual(vitals.MAX_HP, self.health.hp[vitals.HOST_INDEX]);
    try testing.expectEqual(vitals.MAX_HP, self.health.hp[0]);
}

test "referee: two runs of the same script produce identical match state" {
    // Determinism gate at the referee level (doc §8): the phase walk,
    // victory stamp, and reset are a pure function of the tick/kill
    // stream, so two independent states driven identically must agree
    // field-by-field. We compare the live fields rather than raw bytes
    // because inter-field padding is not initialised.
    const a = try initRefereeRig(4);
    defer testing.allocator.destroy(a);
    const b = try initRefereeRig(4);
    defer testing.allocator.destroy(b);

    runRefereeScenario(a, 9);
    runRefereeScenario(b, 9);

    try testing.expectEqual(a.match.phase, b.match.phase);
    try testing.expectEqual(a.match.phase_started_tick, b.match.phase_started_tick);
    try testing.expectEqual(a.match.leader_slot, b.match.leader_slot);
    try testing.expectEqual(a.match.frag_limit, b.match.frag_limit);
    try testing.expect(std.mem.eql(u16, a.match.frags[0..], b.match.frags[0..]));
    try testing.expect(std.mem.eql(u16, a.match.deaths[0..], b.match.deaths[0..]));
}
