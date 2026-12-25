//! Watches who is on which side of an online VOPR match.
//!
//! The people in it keep asking for a side (`crowd.zig`). This keeps its own
//! list from tick to tick and holds every move, every refusal and every
//! arrival against the rules, written here a second time:
//!
//!   * Nobody is moved who did not ask for it.
//!   * A move happens on coming back to life, at the start of a round, or
//!     while nobody is on the other side.
//!   * It never makes a side more than two players larger than the other.
//!   * Whoever could have been given their wish then, was.
//!   * A side loses a kill only when one of its own is killed by their own
//!     grenade.

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");
const match = @import("../game/match.zig");
const teams = @import("../sim/teams.zig");
const tick = @import("../sim/tick.zig");
const vitals = @import("../sim/health.zig");

const SLOTS = vitals.HEALTH_TABLE_SIZE;
const LEAD_MAX = 2;

pub const Tally = struct {
    moves: u64 = 0,
    /// People who came back to life and had to stay where they were.
    refusals: u64 = 0,
    wrong_moves: u64 = 0,
    wrong_refusals: u64 = 0,
    wrong_arrivals: u64 = 0,
    kills_lost: u64 = 0,
    /// Clients whose wish the server has not heard by the end.
    unheard: u64 = 0,

    pub fn wrong(self: *const Tally) u64 {
        assert(self.wrong_moves <= self.moves);
        assert(self.wrong_refusals <= self.refusals);
        return self.wrong_moves + self.wrong_refusals + self.wrong_arrivals + self.kills_lost + self.unheard;
    }
};

/// The match after one tick.
const Moment = struct {
    here: [SLOTS]bool,
    alive: [SLOTS]bool,
    west: [SLOTS]bool,
    phase: match.MatchPhase,
    round_tick: u32,
    kills: [2]u32,
};

pub const SideCheck = struct {
    before: ?Moment = null,
    /// Place in the simulation's combat log.
    seen: u64 = 0,
    tally: Tally = .{},

    /// Call right after the server's tick, before the network changes any
    /// wish or lets anybody in.
    pub fn look(self: *SideCheck, sim: *const tick.SimState) void {
        const table = sim.teams orelse return;
        const now = momentOf(sim, table);
        var blunders: [2]u32 = .{ 0, 0 };
        while (sim.combat.next(&self.seen)) |hit| {
            if (hit.killed and hit.attacker == hit.victim) blunders[if (now.west[hit.victim]) 0 else 1] += 1;
        }
        defer self.before = now;
        const before = self.before orelse return;
        const new_round = now.phase == .live and now.round_tick != before.round_tick;
        if (now.phase == .live and !new_round) {
            for (now.kills, blunders, before.kills) |kills, own, had| self.tally.kills_lost += @intFromBool(kills + own < had);
        }
        // When several things happen in one tick, the order decides who got
        // the last place. Then only the moves themselves are judged.
        var events: u32 = 0;
        for (0..SLOTS) |slot| {
            events += @intFromBool(now.here[slot] != before.here[slot]);
            events += @intFromBool(now.here[slot] and before.here[slot] and now.west[slot] != before.west[slot]);
        }
        // People come and go between two ticks, so this is how the tick began.
        var start = now;
        for (&start.west, before.west, before.here) |*west, was_west, was_here| {
            if (was_here) west.* = was_west;
        }
        for (0..SLOTS) |slot| {
            if (!now.here[slot]) continue;
            const wish: ?bool = if (table.wishes[slot]) |side| side == .west else null;
            if (!before.here[slot]) {
                if (events == 1) self.arrive(&now, slot, wish);
                continue;
            }
            const returned = !before.alive[slot] and now.alive[slot];
            if (now.west[slot] != before.west[slot]) {
                // Or after it, if the last one there moved in this very tick.
                const target = now.west[slot];
                const alone = others(&start, slot, target) == 0 or others(&now, slot, target) == 0;
                const timely = new_round or alone or (returned and now.phase == .live);
                const asked = wish != null and wish.? == now.west[slot];
                self.tally.moves += 1;
                self.tally.wrong_moves += @intFromBool(!timely or !asked or !fits(&now, slot, now.west[slot]));
            } else if (new_round or (returned and now.phase == .live)) {
                if (wish == null or wish.? == now.west[slot]) continue;
                self.tally.refusals += 1;
                self.tally.wrong_refusals += @intFromBool(events == 0 and fits(&now, slot, wish.?));
            }
        }
        assert(self.tally.wrong_moves <= self.tally.moves);
    }

    /// Somebody new is on the side of their wish if it had room, and on a
    /// side that is no larger if not.
    fn arrive(self: *SideCheck, now: *const Moment, slot: usize, wish: ?bool) void {
        assert(now.here[slot]);
        assert(slot != vitals.HOST_INDEX);
        const west = now.west[slot];
        const granted = wish != null and fits(now, slot, wish.?);
        const right = if (granted) west == wish.? else others(now, slot, west) <= others(now, slot, !west);
        self.tally.wrong_arrivals += @intFromBool(!right);
    }
};

fn momentOf(sim: *const tick.SimState, table: *const teams.Teams) Moment {
    assert(sim.teams == table);
    var now: Moment = undefined;
    now.phase = sim.match.phase;
    now.round_tick = sim.match.phase_started_tick;
    now.kills = .{ table.kills_left[0], table.kills_left[1] };
    for (0..SLOTS) |slot| {
        now.here[slot] = if (slot == vitals.HOST_INDEX) sim.host_plays else sim.peer_players.?.state[slot] == .active;
        now.alive[slot] = sim.health.hp[slot] > 0;
        now.west[slot] = table.sides[slot] == .west;
        now.kills[if (now.west[slot]) 0 else 1] += sim.match.frags[slot];
    }
    assert(now.round_tick <= sim.tick_index);
    return now;
}

fn others(moment: *const Moment, slot: usize, west: bool) u32 {
    assert(slot < SLOTS);
    var count: u32 = 0;
    for (moment.here, moment.west, 0..) |here, side, index| count += @intFromBool(here and side == west and index != slot);
    assert(count < SLOTS);
    return count;
}

fn fits(moment: *const Moment, slot: usize, west: bool) bool {
    comptime assert(LEAD_MAX == limits.MAX_TEAM_LEAD);
    assert(moment.here[slot]);
    return others(moment, slot, west) + 1 <= others(moment, slot, !west) + LEAD_MAX;
}
