//! Two teams, one at each end of the map.
//!
//! Everything that treats friends and enemies differently asks this one
//! table: shots pass through teammates, everyone respawns at their own
//! end, and kills count for the whole side. Without a table (`SimState`
//! holds null) it is everyone for themselves.
//!
//! Fighters are numbered like the health table: bots and clients by slot,
//! and the player at this machine as `vitals.HOST_INDEX`.
//!
//! On a server people come and go. Whoever joins gets the side they wish
//! for, or else the smaller one, and the kills of whoever leaves stay with
//! theirs. A wish may come later too; `systems/respawn.zig` decides when it
//! is granted.

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");

const match = @import("../game/match.zig");
const math = @import("../core/math.zig");
const vitals = @import("health.zig");

/// Named for the ends of the map, whose colours the teams wear. Spawns
/// alternate between them, west first.
pub const Side = enum(u1) {
    west = 0,
    east = 1,

    pub fn other(self: Side) Side {
        return if (self == .west) .east else .west;
    }
};

/// Who is in the match, by slot.
pub const Playing = [vitals.HEALTH_TABLE_SIZE]bool;

/// Where to start a life. The position is like a map's spawn:
/// `pawn.SPAWN_ABOVE_FLOOR_M` above the floor.
pub const Spot = struct { position: math.Vec3, yaw: f32 };

pub const Teams = struct {
    sides: [vitals.HEALTH_TABLE_SIZE]Side,
    /// Order within the side, so that a team starts spread out.
    seats: [vitals.HEALTH_TABLE_SIZE]u32,
    spots: [2][limits.MAX_TEAM_SPOTS]Spot,
    spot_counts: [2]u32,
    /// Kills this round by people who have left, by side.
    kills_left: [2]u16,
    /// The side each person asked for, null if they do not mind. It stands
    /// until they ask for something else.
    wishes: [vitals.HEALTH_TABLE_SIZE]?Side,

    pub const Bots = struct { first_slot: u32, enemies: u32, teammates: u32 };

    /// The host and the `teammates` bots in the west against the `enemies`
    /// bots in the east. The enemies come first among the bots' slots. The
    /// slots before those are for people, who get a side when they `join`.
    /// Spots come after, with `addSpot`.
    pub fn initInPlace(self: *Teams, bots: Bots) void {
        assert(bots.first_slot + bots.enemies + bots.teammates <= vitals.HOST_INDEX);
        self.spot_counts = .{ 0, 0 };
        self.kills_left = .{ 0, 0 };
        self.wishes = @splat(null);
        const first_teammate = bots.first_slot + bots.enemies;
        for (&self.sides, &self.seats, 0..) |*side, *seat, index| {
            const slot: u32 = @intCast(index);
            const enemy = slot >= bots.first_slot and slot < first_teammate;
            side.* = if (enemy) .east else .west;
            // The host has the first western seat.
            seat.* = if (enemy) slot - bots.first_slot else if (slot >= first_teammate) slot - first_teammate + 1 else 0;
        }
        self.seats[vitals.HOST_INDEX] = 0;
        assert(self.sides[vitals.HOST_INDEX] == .west);
    }

    pub fn addSpot(self: *Teams, side: Side, spot: Spot) void {
        assert(spot.position.isFinite());
        assert(std.math.isFinite(spot.yaw));
        const count = &self.spot_counts[@backingInt(side)];
        if (count.* == limits.MAX_TEAM_SPOTS) return;
        self.spots[@backingInt(side)][count.*] = spot;
        count.* += 1;
    }

    /// Put a new player on the side they wish for, or on the smaller one if
    /// they have no wish or it has no room. Even sides give the west one
    /// more. `playing` tells who is in the match without them.
    pub fn join(self: *Teams, slot: u32, playing: *const Playing) void {
        assert(slot < vitals.HOST_INDEX);
        assert(!playing[slot]);
        const counts = self.countOthers(slot, playing);
        const smaller: Side = if (counts[@backingInt(Side.east)] < counts[@backingInt(Side.west)]) .east else .west;
        const wish = self.wishes[slot] orelse smaller;
        self.sit(slot, if (hasRoom(counts, wish)) wish else smaller, playing);
    }

    /// Whether `slot` could be on `side` without making it too large.
    pub fn roomFor(self: *const Teams, slot: u32, side: Side, playing: *const Playing) bool {
        assert(slot < vitals.HEALTH_TABLE_SIZE);
        return hasRoom(self.countOthers(slot, playing), side);
    }

    /// The players of each side, `slot` left out.
    pub fn countOthers(self: *const Teams, slot: u32, playing: *const Playing) [2]u32 {
        assert(slot < vitals.HEALTH_TABLE_SIZE);
        var counts: [2]u32 = .{ 0, 0 };
        for (self.sides, playing, 0..) |side, here, index| {
            if (here and index != slot) counts[@backingInt(side)] += 1;
        }
        assert(counts[0] + counts[1] < vitals.HEALTH_TABLE_SIZE);
        return counts;
    }

    fn hasRoom(counts: [2]u32, side: Side) bool {
        assert(counts[0] + counts[1] < vitals.HEALTH_TABLE_SIZE);
        return counts[@backingInt(side)] + 1 <= counts[@backingInt(side.other())] + limits.MAX_TEAM_LEAD;
    }

    /// Give `slot` the first seat on `side` that nobody there has.
    pub fn sit(self: *Teams, slot: u32, side: Side, playing: *const Playing) void {
        assert(slot < vitals.HEALTH_TABLE_SIZE);
        var taken: u64 = 0;
        for (self.sides, self.seats, playing, 0..) |its_side, seat, here, index| {
            if (here and index != slot and its_side == side) taken |= @as(u64, 1) << @intCast(seat);
        }
        self.sides[slot] = side;
        self.seats[slot] = @ctz(~taken);
        assert(self.seats[slot] < vitals.HEALTH_TABLE_SIZE);
    }

    /// Where `who` starts its life number `life`, counting from 0.
    pub fn spotFor(self: *const Teams, who: u32, life: u32) Spot {
        assert(who < self.sides.len);
        const side = @backingInt(self.sides[who]);
        assert(self.spot_counts[side] > 0);
        return self.spots[side][(self.seats[who] +% life) % self.spot_counts[side]];
    }

    pub fn score(self: *const Teams, state: *const match.MatchState, side: Side) u32 {
        comptime assert(match.FRAG_TABLE_SIZE == vitals.HEALTH_TABLE_SIZE);
        var total: u32 = self.kills_left[@backingInt(side)];
        for (state.frags, self.sides) |frags, its_side| {
            if (its_side == side) total += frags;
        }
        assert(total <= @as(u32, match.FRAG_TABLE_SIZE + 1) * std.math.maxInt(u16));
        return total;
    }

    /// The best player of the side that has reached the limit and leads, or
    /// null while there is none. Both can get there in the same tick, by
    /// trading kills, and then the round goes on until one is ahead.
    pub fn victorySlot(self: *const Teams, state: *const match.MatchState) ?u32 {
        assert(state.frag_limit > 0);
        if (@max(self.score(state, .west), self.score(state, .east)) < state.frag_limit) return null;
        return self.leaderSlot(state);
    }

    /// The best player of the side that leads, or null while they are level.
    pub fn leaderSlot(self: *const Teams, state: *const match.MatchState) ?u32 {
        const west = self.score(state, .west);
        const east = self.score(state, .east);
        if (west == east) return null;
        const side: Side = if (west > east) .west else .east;
        var best: ?u32 = null;
        for (state.frags, self.sides, 0..) |frags, its_side, index| {
            if (its_side != side) continue;
            if (best == null or frags > state.frags[best.?]) best = @intCast(index);
        }
        // Every kill may be by someone who has left, and their slot may have
        // been the side's last.
        assert(best == null or self.sides[best.?] == side);
        return best;
    }
};

/// The match as a server tells it, by the server's slots.
pub const Board = struct {
    state: match.MatchState,
    /// Null while everyone fights for themselves.
    sides: ?[vitals.HEALTH_TABLE_SIZE]Side,
    /// See `Teams.kills_left`.
    kills_left: [2]u16,
};

/// Whether two different fighters are on the same side. Nobody is without
/// teams.
pub fn allied(teams: ?*const Teams, a: u32, b: u32) bool {
    assert(a < vitals.HEALTH_TABLE_SIZE);
    assert(b < vitals.HEALTH_TABLE_SIZE);
    const table = teams orelse return false;
    return a != b and table.sides[a] == table.sides[b];
}

const testing = std.testing;

test "teams: a side wins together, and everyone keeps to their own end" {
    var teams: Teams = undefined;
    teams.initInPlace(.{ .first_slot = 0, .enemies = 4, .teammates = 3 });
    const west: Spot = .{ .position = math.Vec3.init(-25, 0, 1), .yaw = 0 };
    const east: Spot = .{ .position = math.Vec3.init(25, 0, 1), .yaw = 0 };
    for (0..3) |_| teams.addSpot(.west, west);
    for (0..2) |_| teams.addSpot(.east, east);
    try testing.expect(allied(&teams, vitals.HOST_INDEX, 4));
    try testing.expect(allied(&teams, 0, 3));
    try testing.expect(!allied(&teams, 3, 4));
    try testing.expect(!allied(null, 0, 3));
    for (0..9) |life| {
        for (0..4) |slot| try testing.expectEqual(east, teams.spotFor(@intCast(slot), @intCast(life)));
        for ([_]u32{ 4, 5, 6, vitals.HOST_INDEX }) |who| try testing.expectEqual(west, teams.spotFor(who, @intCast(life)));
    }

    // Nobody has ten kills alone, but the west does together.
    var state: match.MatchState = undefined;
    state.initInPlace(10, 0);
    state.frags[vitals.HOST_INDEX] = 3;
    state.frags[5] = 6;
    state.frags[0] = 9;
    try testing.expectEqual(null, teams.victorySlot(&state));
    state.frags[4] = 1;
    try testing.expectEqual(5, teams.victorySlot(&state));

    // Level at the limit, or past it, nobody has won. The next kill decides.
    state.frags[0] = 10;
    try testing.expectEqual(null, teams.victorySlot(&state));
    state.frags[0] = 11;
    try testing.expectEqual(0, teams.victorySlot(&state));
    state.frags[4] = 2;
    try testing.expectEqual(null, teams.victorySlot(&state));
    state.frags[4] = 3;
    try testing.expectEqual(5, teams.victorySlot(&state));
}

test "teams: whoever joins evens the sides out, and never takes a seat that is in use" {
    var teams: Teams = undefined;
    // Three enemy bots and a friendly one in the last slots.
    teams.initInPlace(.{ .first_slot = 27, .enemies = 3, .teammates = 1 });
    var playing: [vitals.HEALTH_TABLE_SIZE]bool = @splat(false);
    for ([_]u32{ 27, 28, 29, 30, vitals.HOST_INDEX }) |slot| playing[slot] = true;
    try testing.expectEqual(.east, teams.sides[29]);
    try testing.expectEqual(.west, teams.sides[30]);
    // The west has two against three. Then it is even, and the west goes first.
    for ([_]Side{ .west, .west, .east, .west }, 0..) |side, slot| {
        teams.join(@intCast(slot), &playing);
        playing[slot] = true;
        try testing.expectEqual(side, teams.sides[slot]);
    }
    for (0..vitals.HEALTH_TABLE_SIZE) |a| {
        for (0..a) |b| {
            if (!playing[a] or !playing[b] or teams.sides[a] != teams.sides[b]) continue;
            try testing.expect(teams.seats[a] != teams.seats[b]);
        }
    }
    // The first two leave. Their side is short of two, and their seats are free.
    playing[0] = false;
    playing[1] = false;
    teams.join(1, &playing);
    try testing.expectEqual(.west, teams.sides[1]);
    try testing.expectEqual(2, teams.seats[1]);
}

test "teams: a wish is granted until the side would be too large" {
    var teams: Teams = undefined;
    teams.initInPlace(.{ .first_slot = 31, .enemies = 0, .teammates = 0 });
    var playing: Playing = @splat(false);
    // Everybody wants the east. The third would be three against nobody.
    for ([_]Side{ .east, .east, .west, .east, .west }, 0..) |side, index| {
        const slot: u32 = @intCast(index);
        teams.wishes[slot] = .east;
        teams.join(slot, &playing);
        playing[slot] = true;
        try testing.expectEqual(side, teams.sides[slot]);
    }
    // Three against two. One more would make it four against one.
    try testing.expect(!teams.roomFor(2, .east, &playing));
    try testing.expect(teams.roomFor(0, .west, &playing));
    // Even sides let one go.
    playing[0] = false;
    try testing.expect(teams.roomFor(2, .east, &playing));
    teams.sit(2, .east, &playing);
    // The seat that slot 0 left.
    try testing.expectEqual(0, teams.seats[2]);
    try testing.expect(!teams.roomFor(4, .east, &playing));
}
