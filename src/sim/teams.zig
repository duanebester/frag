//! Two teams, one at each end of the map.
//!
//! Everything that treats friends and enemies differently asks this one
//! table: shots pass through teammates, everyone respawns at their own
//! end, and kills count for the whole side. Without a table (`SimState`
//! holds null) it is everyone for themselves.
//!
//! Fighters are numbered like the health table: bots and clients by slot,
//! and the player at this machine as `vitals.HOST_INDEX`.

const std = @import("std");
const assert = std.debug.assert;

const match = @import("../game/match.zig");
const math = @import("../core/math.zig");
const vitals = @import("health.zig");

/// Named for the ends of the map, whose colours the teams wear. Spawns
/// alternate between them, west first.
pub const Side = enum(u1) { west = 0, east = 1 };

pub const Spot = struct { position: math.Vec3, yaw: f32 };
/// Per side. A bigger team shares spots.
pub const MAX_SPOTS: u32 = 16;

pub const Teams = struct {
    sides: [vitals.HEALTH_TABLE_SIZE]Side,
    /// Order within the side, so that a team starts spread out.
    seats: [vitals.HEALTH_TABLE_SIZE]u32,
    spots: [2][MAX_SPOTS]Spot,
    spot_counts: [2]u32,

    /// The host and `teammates` bots in the west against `enemies` bots in
    /// the east. The enemies have the first slots. Spots come after, with
    /// `addSpot`.
    pub fn initInPlace(self: *Teams, enemies: u32, teammates: u32) void {
        assert(enemies + teammates <= vitals.HOST_INDEX);
        self.spot_counts = .{ 0, 0 };
        for (&self.sides, &self.seats, 0..) |*side, *seat, index| {
            const slot: u32 = @intCast(index);
            side.* = if (slot < enemies) .east else .west;
            // The host has the first western seat.
            seat.* = if (slot < enemies) slot else slot - enemies + 1;
        }
        self.seats[vitals.HOST_INDEX] = 0;
        assert(self.sides[vitals.HOST_INDEX] == .west);
    }

    pub fn addSpot(self: *Teams, side: Side, spot: Spot) void {
        assert(spot.position.isFinite());
        assert(std.math.isFinite(spot.yaw));
        const count = &self.spot_counts[@backingInt(side)];
        if (count.* == MAX_SPOTS) return;
        self.spots[@backingInt(side)][count.*] = spot;
        count.* += 1;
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
        var total: u32 = 0;
        for (state.frags, self.sides) |frags, its_side| {
            if (its_side == side) total += frags;
        }
        assert(total <= @as(u32, match.FRAG_TABLE_SIZE) * std.math.maxInt(u16));
        return total;
    }

    /// The best player of the side that reached the limit, or null while
    /// neither has.
    pub fn victorySlot(self: *const Teams, state: *const match.MatchState) ?u32 {
        assert(state.frag_limit > 0);
        for ([_]Side{ .west, .east }) |side| {
            if (self.score(state, side) < state.frag_limit) continue;
            var best: ?u32 = null;
            for (state.frags, self.sides, 0..) |frags, its_side, index| {
                if (its_side != side) continue;
                if (best == null or frags > state.frags[best.?]) best = @intCast(index);
            }
            assert(best != null);
            return best;
        }
        return null;
    }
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
    teams.initInPlace(4, 3);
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
}
