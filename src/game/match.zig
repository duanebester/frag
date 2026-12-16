//! Frag-limit deathmatch match state — Milestone 1.
//!
//! A pure leaf (rank 2): no `sim/` import. Keyed by health-slot index
//! so the `id -> slot` mapping stays in `sim/health.zig`. The sim
//! driver (`sim/systems/match.zig`) owns the `SimState` wiring and
//! feeds kill events in; this module only counts, compares, and
//! transitions. Deterministic: every function is pure in its args, so
//! two replays of the same kill/tick stream produce identical match
//! state (rule 11, rule 8 control-plane).
//!
//! Why slot-indexed, not id-indexed: the host is `HOST_INDEX =
//! MAX_NET_PLAYERS` in the health table while peers are
//! `0..MAX_NET_PLAYERS`. The driver resolves the wire id to a slot
//! once (`vitals.healthIndexForId`) and passes the slot in, so a frag
//! row always aligns with the matching health row and the id math
//! stays out of this leaf.

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");

/// One score row per health slot (peers + host), matching
/// `vitals.HEALTH_TABLE_SIZE = MAX_NET_PLAYERS + 1`. Pinned to the same
/// derivation so a frag row never indexes off the end of the health
/// table (asserted at the bottom of this file).
pub const FRAG_TABLE_SIZE: u32 = limits.MAX_NET_PLAYERS + 1;

pub const MatchPhase = enum(u8) {
    warmup = 0, // pre-match countdown; input live, scoring frozen
    live = 1, // frags count; victory check armed
    over = 2, // winner decided; scoreboard frozen, then round reset
};

/// Fixed-cap, fully inline. No allocation, ever (rule 2).
pub const MatchState = struct {
    // Fields first (rule 9), important things near the top.
    phase: MatchPhase,
    phase_started_tick: u32,
    frags: [FRAG_TABLE_SIZE]u16,
    deaths: [FRAG_TABLE_SIZE]u16,
    leader_slot: u32, // valid iff phase == .over
    frag_limit: u16,

    /// Out-pointer init (rule 13). Starts in `.warmup` with a zeroed
    /// frag/death table — no uninitialised rows (rule 21).
    pub fn initInPlace(self: *MatchState, frag_limit: u16, now_tick: u32) void {
        assert(frag_limit > 0); // a 0 limit would "win" before any kill.
        assert(FRAG_TABLE_SIZE > 0);
        self.phase = .warmup;
        self.phase_started_tick = now_tick;
        @memset(self.frags[0..], 0);
        @memset(self.deaths[0..], 0);
        self.leader_slot = 0;
        self.frag_limit = frag_limit;
        assert(self.phase == .warmup); // positive-form post-condition (rule 11).
    }

    /// Record one kill. Called only on a `.killed` DamageOutcome, with
    /// slot indices already resolved by the caller. The victim always
    /// takes a death. A self-hit / world death (`firer_slot ==
    /// victim_slot`) costs the victim one frag (saturating at 0) the
    /// classic-deathmatch way; a kill by anyone else credits the firer
    /// one frag. Negative space handled explicitly (rule 11).
    pub fn recordFrag(self: *MatchState, firer_slot: u32, victim_slot: u32) void {
        assert(firer_slot < FRAG_TABLE_SIZE);
        assert(victim_slot < FRAG_TABLE_SIZE);
        self.deaths[victim_slot] +|= 1; // saturating: never wrap a u16 row.
        if (firer_slot == victim_slot) {
            // Suicide / fell-in-lava: -1, floored at 0. The negative
            // space of "credit a frag" is "dock a frag", not a no-op,
            // so a player can't farm their own death toward a win.
            self.frags[victim_slot] -|= 1;
        } else {
            self.frags[firer_slot] +|= 1;
        }
    }

    /// Pure query: has anyone reached the limit? Returns the first
    /// winning slot or null. A simpler `bool` would lose the slot the
    /// scoreboard needs (rule 10 tradeoff): the caller stamps it into
    /// `leader_slot` on the `.over` transition.
    pub fn victorySlot(self: *const MatchState) ?u32 {
        assert(self.frag_limit > 0);
        assert(FRAG_TABLE_SIZE > 0);
        var slot: u32 = 0;
        while (slot < FRAG_TABLE_SIZE) : (slot += 1) {
            if (self.frags[slot] >= self.frag_limit) return slot;
        }
        return null;
    }
};

/// Hot leaf, primitive args (rule 20): given the current phase, its
/// start tick, and the now-tick, return the phase that should be in
/// effect this tick. Pure — the driver compares the result to the live
/// phase, and on a change re-stamps `phase_started_tick` and runs any
/// side effect (round reset). Splitting the side effect out keeps this
/// trivially testable and the leaf free of any `sim/` reach.
pub fn nextPhase(
    phase: MatchPhase,
    phase_started_tick: u32,
    now_tick: u32,
    victory_reached: bool,
    options: PhaseDurations,
) MatchPhase {
    assert(options.warmup_ticks > 0);
    assert(options.over_ticks > 0);
    // Wrapping subtraction: `tick_index` is taken modulo 2^32 at the
    // call site, so a phase that straddles the wrap still measures the
    // right elapsed span.
    const elapsed_ticks = now_tick -% phase_started_tick;
    switch (phase) {
        .warmup => {
            if (elapsed_ticks >= options.warmup_ticks) return .live;
            return .warmup;
        },
        .live => {
            if (victory_reached) return .over;
            const time_limited = options.time_limit_ticks > 0;
            if (time_limited and elapsed_ticks >= options.time_limit_ticks) return .over;
            return .live;
        },
        .over => {
            if (elapsed_ticks >= options.over_ticks) return .warmup;
            return .over;
        },
    }
}

pub const PhaseDurations = struct { // named args (rule 9): three u32s, easy to swap
    warmup_ticks: u32,
    over_ticks: u32,
    time_limit_ticks: u32, // 0 = no time limit
};

comptime {
    // The frag table must cover every health slot or a resolved
    // victim_slot could index past the end (rule 18 off-by-one).
    assert(FRAG_TABLE_SIZE == limits.MAX_NET_PLAYERS + 1);
    // Pin the wire-irrelevant but cache-relevant size: two u16 rows
    // plus two u32s and a u16. If this trips, re-check the budget
    // before bumping (rule 4).
    assert(@sizeOf(MatchPhase) == 1);
}

// =============================================================================
// Tests
// =============================================================================
//
// Goal: prove the pure state machine in isolation, with zero sim setup
// (the whole point of the rank-2 leaf split, §3). We cover the phase
// walk (warmup → live → over → reset), the frag-limit edge exactly at
// limit-1 vs limit, the suicide/self-hit negative space, and the table
// size pin. Each test names a slot literally rather than going through
// the id→slot map, since that map lives a layer up.

const testing = std.testing;

const test_durations: PhaseDurations = .{
    .warmup_ticks = 10,
    .over_ticks = 20,
    .time_limit_ticks = 0,
};

test "initInPlace starts in warmup with a zeroed table" {
    var match: MatchState = undefined;
    match.initInPlace(30, 1000);
    try testing.expectEqual(MatchPhase.warmup, match.phase);
    try testing.expectEqual(@as(u32, 1000), match.phase_started_tick);
    try testing.expectEqual(@as(u16, 30), match.frag_limit);
    for (match.frags) |f| try testing.expectEqual(@as(u16, 0), f);
    for (match.deaths) |d| try testing.expectEqual(@as(u16, 0), d);
}

test "recordFrag credits the firer and debits the victim's death row" {
    var match: MatchState = undefined;
    match.initInPlace(30, 0);
    match.recordFrag(3, 7); // slot 3 kills slot 7
    try testing.expectEqual(@as(u16, 1), match.frags[3]);
    try testing.expectEqual(@as(u16, 0), match.frags[7]);
    try testing.expectEqual(@as(u16, 1), match.deaths[7]);
    try testing.expectEqual(@as(u16, 0), match.deaths[3]);
}

test "recordFrag self-hit docks a frag (floored at 0) and counts the death" {
    var match: MatchState = undefined;
    match.initInPlace(30, 0);
    // Self-kill at zero frags: frag row floors at 0, death still counts.
    match.recordFrag(5, 5);
    try testing.expectEqual(@as(u16, 0), match.frags[5]);
    try testing.expectEqual(@as(u16, 1), match.deaths[5]);
    // Earn two, then suicide once: net one frag, two deaths.
    match.recordFrag(5, 9);
    match.recordFrag(5, 9);
    try testing.expectEqual(@as(u16, 2), match.frags[5]);
    match.recordFrag(5, 5);
    try testing.expectEqual(@as(u16, 1), match.frags[5]);
    try testing.expectEqual(@as(u16, 2), match.deaths[5]);
}

test "victorySlot is null at limit-1 and the slot exactly at limit" {
    var match: MatchState = undefined;
    match.initInPlace(3, 0);
    // Slot 2 reaches limit-1: no winner yet (positive space, rule 11).
    match.recordFrag(2, 0);
    match.recordFrag(2, 1);
    try testing.expectEqual(@as(?u32, null), match.victorySlot());
    // One more puts slot 2 exactly at the limit: it wins.
    match.recordFrag(2, 0);
    try testing.expectEqual(@as(?u32, 2), match.victorySlot());
}

test "nextPhase walks warmup -> live -> over -> warmup" {
    // Warmup holds until its duration elapses, then flips to live.
    try testing.expectEqual(MatchPhase.warmup, nextPhase(.warmup, 100, 105, false, test_durations));
    try testing.expectEqual(MatchPhase.live, nextPhase(.warmup, 100, 110, false, test_durations));

    // Live stays live without a victory and (time limit disabled) never
    // times out; a victory flips it to over immediately.
    try testing.expectEqual(MatchPhase.live, nextPhase(.live, 200, 999_999, false, test_durations));
    try testing.expectEqual(MatchPhase.over, nextPhase(.live, 200, 201, true, test_durations));

    // Over holds for the scoreboard, then resets to warmup.
    try testing.expectEqual(MatchPhase.over, nextPhase(.over, 300, 315, false, test_durations));
    try testing.expectEqual(MatchPhase.warmup, nextPhase(.over, 300, 320, false, test_durations));
}

test "nextPhase honours a non-zero time limit in live" {
    const timed: PhaseDurations = .{ .warmup_ticks = 10, .over_ticks = 20, .time_limit_ticks = 50 };
    try testing.expectEqual(MatchPhase.live, nextPhase(.live, 0, 49, false, timed));
    try testing.expectEqual(MatchPhase.over, nextPhase(.live, 0, 50, false, timed));
}

test "nextPhase measures elapsed across a tick-index wrap" {
    // Phase started near u32 max; now-tick has wrapped past 0. Wrapping
    // subtraction must still see the warmup duration as elapsed.
    const near_max: u32 = 0xFFFF_FFFF - 3;
    const after_wrap: u32 = 8; // 4 ticks before the wrap + 8 after = 12 elapsed
    try testing.expectEqual(MatchPhase.live, nextPhase(.warmup, near_max, after_wrap, false, test_durations));
}

test "frag table covers every health slot (size pin)" {
    try testing.expectEqual(limits.MAX_NET_PLAYERS + 1, FRAG_TABLE_SIZE);
    var match: MatchState = undefined;
    match.initInPlace(30, 0);
    // The last valid slot must be addressable without tripping the
    // bounds assert in recordFrag.
    match.recordFrag(FRAG_TABLE_SIZE - 1, 0);
    try testing.expectEqual(@as(u16, 1), match.frags[FRAG_TABLE_SIZE - 1]);
}
