//! How good a map is for a fair fight, judged by many duels on it.
//!
//! Every pairing of styles plays the same number of duels with each style
//! on each side, so a strong style cannot look like a strong side. Four
//! scores run from 0 (broken) to 1 (ideal):
//!
//!   * fairness: does either side win more when both play their best plans?
//!   * lanes: is any lane much better or worse to choose, or is one so far
//!     from the action that choosing it is wasted time?
//!   * styles: does one way of playing beat the others?
//!   * pacing: do players meet soon after spawning, but not at once, and can
//!     a hurt one get away to heal?
//!
//! Fairness needs the "best plans" part. Bots pick lanes and styles evenly,
//! so an unfair spot that people would use every time decides only a few of
//! their fights, and plain kill counts hide it. The first duels show which
//! plans work. Fresh duels between the best mixes then decide: judging by
//! the first ones would reward whichever plan had been lucky.
//!
//! Known limits, from the test in `broken_maps.zig`: mirrored maps with
//! steep climbs can read up to about 5 points unfair, because explored
//! places are not exact mirror images, and bots gain little from a perch, so
//! high ground that people may find too strong goes unnoticed. Use a low
//! score to reject a map, never a high one to pick it.
//!
//! A map is as good as its worst score. An average would let three good
//! scores hide a fault that decides every match.

const std = @import("std");
const assert = std.debug.assert;

const duel = @import("duel.zig");
const limits = @import("../limits.zig");
const rng = @import("../core/rng.zig");
const tactics = @import("../frag/ai/tactics.zig");

const PAIRINGS: u32 = tactics.STYLE_COUNT * tactics.STYLE_COUNT;
pub const MAX_ROUNDS: u32 = 1024;
const RESAMPLES: u32 = 400;
/// Even fights mixed into every pair of plans, so that a pair seen only a
/// few times cannot look decisive.
const PRIOR_KILLS: f32 = 10;
const SETTLE_ROUNDS: u32 = 1000;

// Where each score reaches zero. All four use a scale of "how close is this
// to unplayable", because the lowest one speaks for the map and raw numbers
// of different kinds cannot be compared. Chosen on the arena and its broken
// variants, except the healing limits, which came after Skyline's.

/// One side winning 60:40. Players already call 55:45 unfair.
const SIDE_LIMIT: f32 = 0.60;
/// Winning 65:35 just by choosing a lane.
const LANE_LIMIT: f32 = 0.65;
/// A lane with half the average action.
const LANE_ACTION_LIMIT: f32 = 0.5;
/// Loose, since the bots' own strengths differ even on a good map.
const STYLE_LIMIT: f32 = 0.75;
/// A quarter of lives over before the player had a say, or spent walking.
const WASTED_LIMIT: f32 = 0.25;
/// Hurt players who live to heal. At half, being hit first is as likely to
/// be the end as not, so there is no cover worth running to. Players push
/// each other even on a good map, so three in four is already ideal.
const HEALED_LIMIT: f32 = 0.5;
const HEALED_IDEAL: f32 = 0.75;

pub const Fault = enum(u2) { fairness = 0, lanes = 1, styles = 2, pacing = 3 };
pub const FAULT_COUNT: u32 = 4;

pub const Scores = struct {
    each: [FAULT_COUNT]f32,

    pub fn worst(self: *const Scores) Fault {
        var lowest: u32 = 0;
        for (self.each, 0..) |score, index| {
            assert(score >= 0);
            assert(score <= 1);
            if (score < self.each[lowest]) lowest = @intCast(index);
        }
        return @fromBackingInt(@intCast(lowest));
    }

    pub fn overall(self: *const Scores) f32 {
        return self.each[@backingInt(self.worst())];
    }
};

/// Sums over many duels.
pub const Tally = struct {
    side_kills: [2]u64 = .{ 0, 0 },
    clashes: [duel.MAX_PLANS][duel.MAX_PLANS][2]u32 = @splat(@splat(.{ 0, 0 })),
    lanes: [limits.MAX_LANES]duel.Lane = @splat(.{}),
    /// Kills of each style against the other two, and deaths to them.
    /// Mirror pairings say nothing about which style is stronger.
    style_kills: [tactics.STYLE_COUNT]u64 = @splat(0),
    style_deaths: [tactics.STYLE_COUNT]u64 = @splat(0),
    met: u64 = 0,
    met_late: u64 = 0,
    quick_deaths: u64 = 0,
    hurt: u64 = 0,
    recovered: u64 = 0,

    fn add(self: *Tally, outcome: *const duel.Outcome, styles: [2]tactics.Style) void {
        assert(outcome.lanes.len == self.lanes.len);
        assert(styles.len == 2);
        for (&self.side_kills, outcome.kills) |*total, kills| total.* += kills;
        for (&self.clashes, &outcome.clashes) |*totals, *plans| {
            for (totals, plans) |*total, kills| {
                total[0] += kills[0];
                total[1] += kills[1];
            }
        }
        for (&self.lanes, &outcome.lanes) |*total, *lane| {
            total.ticks += lane.ticks;
            total.kills += lane.kills;
            total.deaths += lane.deaths;
        }
        self.met += outcome.met;
        self.met_late += outcome.met_late;
        self.quick_deaths += outcome.quick_deaths;
        self.hurt += outcome.hurt;
        self.recovered += outcome.recovered;
        if (styles[0] == styles[1]) return;
        for (styles, 0..) |style, side| {
            self.style_kills[@backingInt(style)] += outcome.kills[side];
            self.style_deaths[@backingInt(style)] += outcome.kills[1 - side];
        }
    }

    /// `final` holds side 0's and side 1's kills at best play.
    pub fn scores(self: *const Tally, final: [2]u64, lane_count: u32) Scores {
        assert(lane_count > 0);
        assert(lane_count <= limits.MAX_LANES);
        var styles: f32 = 1;
        for (self.style_kills, self.style_deaths) |won, lost| styles = @min(styles, evenness(won, lost, STYLE_LIMIT));
        const deaths = self.side_kills[0] + self.side_kills[1];
        return .{ .each = .{
            evenness(final[0], final[1], SIDE_LIMIT),
            self.laneScore(lane_count),
            styles,
            if (deaths == 0) 0 else self.pacingScore(deaths),
        } };
    }

    fn pacingScore(self: *const Tally, deaths: u64) f32 {
        assert(deaths > 0);
        assert(self.recovered <= self.hurt);
        const wasted = ratio(self.quick_deaths, deaths) + ratio(self.met_late, self.met);
        const healed = if (self.hurt == 0) 0 else ratio(self.recovered, self.hurt);
        const escape = std.math.clamp((healed - HEALED_LIMIT) / (HEALED_IDEAL - HEALED_LIMIT), 0, 1);
        return @min(escape, @max(0, 1 - wasted / WASTED_LIMIT));
    }

    /// The mix of plans each side settles on when both keep improving: each
    /// in turn answers what the other has done so far (fictitious play).
    pub fn bestMixes(self: *const Tally, lane_count: u32) [2]duel.Mix {
        assert(lane_count > 0);
        assert(lane_count <= limits.MAX_LANES);
        const plans = lane_count * tactics.STYLE_COUNT;
        var share: [duel.MAX_PLANS][duel.MAX_PLANS]f32 = undefined;
        for (share[0..plans], self.clashes[0..plans]) |*row, *clash| {
            for (row[0..plans], clash[0..plans]) |*cell, kills| {
                const won: f32 = @floatFromInt(kills[0]);
                const lost: f32 = @floatFromInt(kills[1]);
                cell.* = (won + PRIOR_KILLS / 2) / (won + lost + PRIOR_KILLS);
            }
        }
        // What each plan would have earned against the other side so far.
        var gains: duel.Mix = @splat(0);
        var losses: duel.Mix = @splat(0);
        var mixes: [2]duel.Mix = @splat(@splat(0));
        for (0..SETTLE_ROUNDS) |_| {
            const attack = std.mem.indexOfMax(f32, gains[0..plans]);
            mixes[0][attack] += 1;
            for (losses[0..plans], share[attack][0..plans]) |*loss, cell| loss.* += cell;
            const answer = std.mem.indexOfMin(f32, losses[0..plans]);
            mixes[1][answer] += 1;
            for (gains[0..plans], share[0..plans]) |*gain, *row| gain.* += row[answer];
        }
        return mixes;
    }

    /// The worst lane decides: by how lopsided its fights are, or by how
    /// little action choosing it brings compared with the average lane.
    fn laneScore(self: *const Tally, lane_count: u32) f32 {
        var action: u64 = 0;
        var ticks: u64 = 0;
        for (self.lanes[0..lane_count]) |*lane| {
            action += lane.kills + lane.deaths;
            ticks += lane.ticks;
        }
        if (action == 0) return 0;
        const average = ratio(action, ticks);
        var score: f32 = 1;
        for (self.lanes[0..lane_count]) |*lane| {
            if (lane.ticks == 0) return 0;
            const share = ratio(lane.kills + lane.deaths, lane.ticks) / average;
            const action_score = std.math.clamp((share - LANE_ACTION_LIMIT) / (1 - LANE_ACTION_LIMIT), 0, 1);
            score = @min(score, @min(action_score, evenness(lane.kills, lane.deaths, LANE_LIMIT)));
        }
        assert(score >= 0);
        assert(std.math.isFinite(score));
        return score;
    }
};

/// 1 when the two counts match, 0 when either has `limit` of the total.
fn evenness(a: u64, b: u64, limit: f32) f32 {
    assert(limit > 0.5);
    assert(limit <= 1);
    if (a + b == 0) return 0;
    return closeness(ratio(a, a + b), limit);
}

fn closeness(share: f32, limit: f32) f32 {
    assert(share >= 0);
    assert(share <= 1);
    return @max(0, 1 - @abs(share - 0.5) / (limit - 0.5));
}

fn ratio(part: u64, whole: u64) f32 {
    assert(whole > 0);
    return @floatCast(@as(f64, @floatFromInt(part)) / @as(f64, @floatFromInt(whole)));
}

pub const Verdict = struct {
    tally: Tally,
    /// Kills by side at best play.
    final: [2]u64,
    scores: Scores,
    /// Overall score that 5% and 95% of resampled batches fall below.
    low: f32,
    high: f32,
};

/// Play `rounds` duels of every pairing and score them. Threads only decide
/// who plays which duel; the result depends on `seed` alone.
pub fn judge(gpa: std.mem.Allocator, ground: *const duel.Ground, rounds: u32, seed: u64) !Verdict {
    assert(rounds > 0);
    assert(rounds <= MAX_ROUNDS);
    const outcomes = try gpa.alloc(duel.Outcome, rounds * PAIRINGS * 2);
    defer gpa.free(outcomes);
    const spaces = try gpa.alloc(duel.Workspace, limits.SCORE_WORKERS);
    defer gpa.free(spaces);

    const first = outcomes[0 .. rounds * PAIRINGS];
    try playAll(.{ .ground = ground, .outcomes = first, .seed = seed, .mixes = null, .next = .init(0) }, spaces);
    var tally: Tally = .{};
    for (first, 0..) |*outcome, index| tally.add(outcome, stylesOf(index));
    const mixes = tally.bestMixes(ground.known.lane_count);
    const final = outcomes[first.len..];
    try playAll(.{ .ground = ground, .outcomes = final, .seed = seed ^ 0xF1_4A1, .mixes = &mixes, .next = .init(0) }, spaces);
    return summarize(&tally, first, final, ground.known.lane_count, seed);
}

fn playAll(plan: Job, spaces: []duel.Workspace) !void {
    assert(spaces.len == limits.SCORE_WORKERS);
    assert(plan.outcomes.len > 0);
    var job = plan;
    var threads: [limits.SCORE_WORKERS - 1]std.Thread = undefined;
    var started: u32 = 0;
    defer for (threads[0..started]) |thread| thread.join();
    for (&threads, spaces[1..]) |*thread, *space| {
        thread.* = try std.Thread.spawn(.{}, Job.run, .{ &job, space });
        started += 1;
    }
    job.run(&spaces[0]);
}

const Job = struct {
    ground: *const duel.Ground,
    outcomes: []duel.Outcome,
    seed: u64,
    /// Null plays every pairing of styles in turn.
    mixes: ?*const [2]duel.Mix,
    next: std.atomic.Value(u32),

    fn run(self: *Job, space: *duel.Workspace) void {
        assert(self.outcomes.len % PAIRINGS == 0);
        assert(self.outcomes.len <= MAX_ROUNDS * PAIRINGS);
        for (0..self.outcomes.len) |_| {
            const index = self.next.fetchAdd(1, .monotonic);
            if (index >= self.outcomes.len) return;
            var state = self.seed +% index;
            const lanes = self.ground.known.lane_count;
            const styles = stylesOf(index);
            const pairing: [2]duel.Mix = .{ duel.styleMix(styles[0], lanes), duel.styleMix(styles[1], lanes) };
            self.outcomes[index] = duel.run(space, self.ground, self.mixes orelse &pairing, rng.splitMix64(&state));
        }
    }
};

fn stylesOf(index: usize) [2]tactics.Style {
    const pairing: u32 = @intCast(index % PAIRINGS);
    assert(pairing < PAIRINGS);
    return .{ @fromBackingInt(@intCast(pairing / tactics.STYLE_COUNT)), @fromBackingInt(@intCast(pairing % tactics.STYLE_COUNT)) };
}

/// Score the batch, then many batches drawn from it with repeats. How much
/// those differ shows how far the score can be trusted.
fn summarize(tally: *const Tally, first: []const duel.Outcome, final: []const duel.Outcome, lane_count: u32, seed: u64) Verdict {
    assert(first.len % PAIRINGS == 0);
    assert(final.len > 0);
    var kills: [2]u64 = .{ 0, 0 };
    for (final) |*outcome| for (&kills, outcome.kills) |*total, count| {
        total.* += count;
    };
    var random = rng.init(seed ^ 0xB007_57A9);
    var spread: [RESAMPLES]f32 = undefined;
    const rounds: u32 = @intCast(first.len / PAIRINGS);
    for (&spread) |*overall| {
        var sample: Tally = .{};
        for (0..first.len) |index| {
            // Keep the pairing, so every sample is as balanced as the batch.
            const pick = rng.next_u32_below(&random, rounds) * PAIRINGS + index % PAIRINGS;
            sample.add(&first[pick], stylesOf(index));
        }
        var sample_kills: [2]u64 = .{ 0, 0 };
        for (0..final.len) |_| {
            const pick = &final[rng.next_u32_below(&random, @intCast(final.len))];
            for (&sample_kills, pick.kills) |*total, count| total.* += count;
        }
        overall.* = sample.scores(sample_kills, lane_count).overall();
    }
    std.mem.sort(f32, &spread, {}, std.sort.asc(f32));
    return .{
        .tally = tally.*,
        .final = kills,
        .scores = tally.scores(kills, lane_count),
        .low = spread[RESAMPLES / 20],
        .high = spread[RESAMPLES - RESAMPLES / 20 - 1],
    };
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "score: best play finds the plan that even kill counts hide" {
    // Side 0 has one plan that beats everything, side 1 one plan that loses
    // least to it. Elsewhere side 1 is a little ahead, so total kills favour
    // the wrong side. Different plan numbers catch swapped sides.
    var tally: Tally = .{};
    for (tally.clashes[0..6], 0..) |*row, mine| for (row[0..6], 0..) |*kills, theirs| {
        kills.* = if (mine != 4) .{ 45, 55 } else if (theirs == 1) .{ 60, 40 } else .{ 90, 10 };
    };
    const mixes = tally.bestMixes(2);
    try testing.expectEqual(4, std.mem.indexOfMax(f32, &mixes[0]));
    try testing.expectEqual(1, std.mem.indexOfMax(f32, &mixes[1]));
    try testing.expect(mixes[0][4] > 0.95 * @as(f32, SETTLE_ROUNDS));
}

test "score: each fault lowers its own score and no other" {
    const even: Tally = .{
        .lanes = @splat(.{ .ticks = 1000, .kills = 50, .deaths = 50 }),
        .side_kills = .{ 100, 100 },
        .style_kills = @splat(100),
        .style_deaths = @splat(100),
        .met = 200,
        .hurt = 800,
        .recovered = 600,
    };
    const ideal = even.scores(.{ 500, 500 }, 2);
    for (ideal.each) |value| try testing.expectEqual(1, value);

    try testing.expectApproxEqAbs(0.5, even.scores(.{ 450, 550 }, 2).each[@backingInt(Fault.fairness)], 1e-4);
    var lopsided = even;
    lopsided.lanes[1] = .{ .ticks = 1000, .kills = 70, .deaths = 30 };
    try testing.expectEqual(Fault.lanes, lopsided.scores(.{ 500, 500 }, 2).worst());
    // As even as before, but three times as long to find a fight.
    var remote = even;
    remote.lanes[1].ticks = 3000;
    try testing.expectEqual(Fault.lanes, remote.scores(.{ 500, 500 }, 2).worst());
    var quick = even;
    quick.quick_deaths = 25;
    try testing.expectApproxEqAbs(0.5, quick.scores(.{ 500, 500 }, 2).each[@backingInt(Fault.pacing)], 1e-4);
    // Nowhere to hide: 440 of 800 is 55%, a fifth of the way from 50% to 75%.
    var open = even;
    open.recovered = 440;
    try testing.expectApproxEqAbs(0.2, open.scores(.{ 500, 500 }, 2).each[@backingInt(Fault.pacing)], 1e-4);
}

test "score: a duel replays exactly and the verdict ignores thread timing" {
    const catalog = @import("../frag/maps/catalog.zig");
    var ground = try duel.Ground.init(testing.allocator, catalog.default_desc);
    defer ground.deinit(testing.allocator);
    const first = try judge(testing.allocator, &ground, 2, 7);
    const second = try judge(testing.allocator, &ground, 2, 7);
    try testing.expectEqual(first, second);
    // Both sides of a mirrored map fight and win.
    try testing.expect(first.tally.side_kills[0] > 20);
    try testing.expect(first.tally.side_kills[1] > 20);
}
