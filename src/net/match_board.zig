//! The match, at the end of every snapshot: who is on which side, whether
//! the round is over, and the score.
//!
//! All of it is state and none of it news, so a lost packet costs nothing:
//! the next one says it again. Only the score table is too long for that.
//! Each snapshot carries the rows of `ROWS` players, and the tick says whose,
//! so the whole table goes around every nine snapshots (70 ms).
//!
//! Layout, between the snapshot delta and the game's news, little-endian:
//!
//!   round start : u32      (tick)
//!   time left   : u32      (ticks)
//!   kill limit  : u16
//!   best player : u8       (slot, and the top bit once the round is over)
//!   sides       : u8, u32  (bit 0 says that there are sides, bit 1 is the
//!                           host's; then a bit for every other slot, 1 for
//!                           the east)
//!   kills left  : 2 x u16  (by people who are gone, west and east)
//!   rows        : 4 x (kills u16, deaths u16)

const std = @import("std");
const assert = std.debug.assert;

const hit_feed = @import("hit_feed.zig");
const limits = @import("../limits.zig");
const match = @import("../game/match.zig");
const snapshot_delta = @import("snapshot_delta.zig");
const teams = @import("../sim/teams.zig");
const vitals = @import("../sim/health.zig");

const SLOTS: u32 = vitals.HEALTH_TABLE_SIZE;
const HEAD_BYTES: u32 = 20;
const ROWS: u32 = 4;
const ROW_BYTES: u32 = 4;
pub const BOARD_BYTES: u32 = HEAD_BYTES + ROWS * ROW_BYTES;

const OVER_BIT: u8 = 1 << 7;
const SIDES_BIT: u8 = 1 << 0;
const HOST_EAST_BIT: u8 = 1 << 1;

comptime {
    assert(BOARD_BYTES == 36);
    assert(SLOTS == 33);
    assert(SLOTS <= OVER_BIT);
    // Steps of `ROWS` reach every row whatever the slot count is, since the
    // two share no factor.
    assert(std.math.gcd(ROWS * limits.SNAPSHOT_SEND_INTERVAL_TICKS, SLOTS) == 1);
    assert(snapshot_delta.MAX_DELTA_BYTES + BOARD_BYTES + limits.MAX_NEWS_BYTES + 1 + hit_feed.MAX_FEED_BYTES <= limits.MAX_PACKET_PAYLOAD_BYTES);
}

/// The slot of row `index` in the snapshot of `tick`.
fn rowSlot(tick: u32, index: u32) u32 {
    assert(tick > 0);
    assert(index < ROWS);
    return @intCast((@as(u64, tick) * ROWS + index) % SLOTS);
}

pub fn write(board: *const teams.Board, tick: u32, out: *[BOARD_BYTES]u8) void {
    assert(board.state.frag_limit > 0);
    assert(board.state.leader_slot < SLOTS);
    std.mem.writeInt(u32, out[0..4], board.state.phase_started_tick, .little);
    std.mem.writeInt(u32, out[4..8], board.state.time_left_ticks, .little);
    std.mem.writeInt(u16, out[8..10], board.state.frag_limit, .little);
    out[10] = @as(u8, @intCast(board.state.leader_slot)) | if (board.state.phase == .over) OVER_BIT else 0;
    out[11] = 0;
    var east: u32 = 0;
    if (board.sides) |sides| {
        out[11] = SIDES_BIT;
        if (sides[vitals.HOST_INDEX] == .east) out[11] |= HOST_EAST_BIT;
        for (sides[0..vitals.HOST_INDEX], 0..) |side, slot| {
            if (side == .east) east |= @as(u32, 1) << @intCast(slot);
        }
    }
    std.mem.writeInt(u32, out[12..16], east, .little);
    std.mem.writeInt(u16, out[16..18], board.kills_left[0], .little);
    std.mem.writeInt(u16, out[18..20], board.kills_left[1], .little);
    for (0..ROWS) |index| {
        const slot = rowSlot(tick, @intCast(index));
        const row = out[HEAD_BYTES + index * ROW_BYTES ..][0..ROW_BYTES];
        std.mem.writeInt(u16, row[0..2], board.state.frags[slot], .little);
        std.mem.writeInt(u16, row[2..4], board.state.deaths[slot], .little);
    }
}

pub const ReadError = error{BadBoard};

/// Bring `board`, which holds what earlier snapshots said, up to the
/// snapshot of `tick`. A refused packet leaves it as it was. The packet
/// decides every byte, so nothing in it is asserted.
pub fn read(wire: *const [BOARD_BYTES]u8, tick: u32, board: *teams.Board) ReadError!void {
    const started = std.mem.readInt(u32, wire[0..4], .little);
    const frag_limit = std.mem.readInt(u16, wire[8..10], .little);
    const leader = wire[10] & ~OVER_BIT;
    const east = std.mem.readInt(u32, wire[12..16], .little);
    if (frag_limit == 0) return ReadError.BadBoard;
    if (leader >= SLOTS) return ReadError.BadBoard;
    if (wire[11] & ~(SIDES_BIT | HOST_EAST_BIT) != 0) return ReadError.BadBoard;
    if (wire[11] & SIDES_BIT == 0 and (wire[11] != 0 or east != 0)) return ReadError.BadBoard;

    const phase: match.MatchPhase = if (wire[10] & OVER_BIT != 0) .over else .live;
    // The rows of the last round would linger until their turn comes.
    if (phase == .live and started != board.state.phase_started_tick) {
        @memset(&board.state.frags, 0);
        @memset(&board.state.deaths, 0);
    }
    board.state.phase = phase;
    board.state.phase_started_tick = started;
    board.state.time_left_ticks = std.mem.readInt(u32, wire[4..8], .little);
    board.state.frag_limit = frag_limit;
    board.state.leader_slot = leader;
    board.sides = null;
    if (wire[11] & SIDES_BIT != 0) {
        var sides: [SLOTS]teams.Side = undefined;
        for (sides[0..vitals.HOST_INDEX], 0..) |*side, slot| {
            side.* = if (east >> @intCast(slot) & 1 == 1) .east else .west;
        }
        sides[vitals.HOST_INDEX] = if (wire[11] & HOST_EAST_BIT != 0) .east else .west;
        board.sides = sides;
    }
    board.kills_left = .{ std.mem.readInt(u16, wire[16..18], .little), std.mem.readInt(u16, wire[18..20], .little) };
    for (0..ROWS) |index| {
        const slot = rowSlot(tick, @intCast(index));
        const row = wire[HEAD_BYTES + index * ROW_BYTES ..][0..ROW_BYTES];
        board.state.frags[slot] = std.mem.readInt(u16, row[0..2], .little);
        board.state.deaths[slot] = std.mem.readInt(u16, row[2..4], .little);
    }
    assert(board.state.leader_slot < SLOTS);
}

/// A match nobody has said anything about yet.
pub fn clear(board: *teams.Board) void {
    board.state.initInPlace(limits.MATCH_FRAG_LIMIT_DEFAULT, 0);
    board.sides = null;
    board.kills_left = .{ 0, 0 };
    assert(board.state.phase == .live);
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

fn sampleBoard() teams.Board {
    var board: teams.Board = undefined;
    clear(&board);
    board.state.phase_started_tick = 70_000;
    board.state.frag_limit = 25;
    board.state.time_left_ticks = 70_123;
    board.kills_left = .{ 3, 700 };
    var sides: [SLOTS]teams.Side = @splat(.west);
    // The ends of the mask, and the host apart from it.
    for ([_]u32{ 0, 5, 31, vitals.HOST_INDEX }) |slot| sides[slot] = .east;
    board.sides = sides;
    for (&board.state.frags, &board.state.deaths, 0..) |*kills, *deaths, slot| {
        kills.* = @intCast(1000 + slot);
        deaths.* = @intCast(3 * slot);
    }
    return board;
}

test "match board: a client has the whole match after nine snapshots, and drops the last round at once" {
    var sent = sampleBoard();
    var heard: teams.Board = undefined;
    clear(&heard);
    var wire: [BOARD_BYTES]u8 = undefined;
    // Across the tick where the row arithmetic would overflow 32 bits.
    const first: u32 = (1 << 30) - 4;
    for (0..9) |step| {
        const tick = first + @as(u32, @intCast(step));
        write(&sent, tick, &wire);
        try read(&wire, tick, &heard);
        // Everything but the table is there from the first one.
        try testing.expectEqualDeep(sent.sides, heard.sides);
        try testing.expectEqual(sent.kills_left, heard.kills_left);
        if (step == 0) try testing.expect(!std.mem.eql(u16, &sent.state.frags, &heard.state.frags));
    }
    try testing.expectEqualDeep(sent, heard);

    // The final score stands.
    sent.state.phase = .over;
    sent.state.phase_started_tick = 71_000;
    sent.state.leader_slot = vitals.HOST_INDEX;
    write(&sent, 80_000, &wire);
    try read(&wire, 80_000, &heard);
    try testing.expectEqualDeep(sent, heard);

    // The next round starts from nothing, without sides this time.
    clear(&sent);
    sent.state.phase_started_tick = 72_024;
    write(&sent, 80_001, &wire);
    try read(&wire, 80_001, &heard);
    try testing.expectEqualDeep(sent, heard);
}

test "match board: damaged bytes are refused, or read as a match that can be shown" {
    const sent = sampleBoard();
    var clean: [BOARD_BYTES]u8 = undefined;
    write(&sent, 9, &clean);
    var refused: u32 = 0;
    for (0..BOARD_BYTES) |index| {
        for (0..256) |value| {
            var damaged = clean;
            damaged[index] = @intCast(value);
            var heard: teams.Board = undefined;
            clear(&heard);
            const before = heard;
            read(&damaged, 9, &heard) catch {
                refused += 1;
                try testing.expectEqualDeep(before, heard);
                continue;
            };
            try testing.expect(heard.state.leader_slot < SLOTS);
            try testing.expect(heard.state.frag_limit > 0);
        }
    }
    // Slots 33 to 127, twice; all but two ways to write the sides; and a
    // limit of no kills.
    try testing.expectEqual(2 * 95 + 254 + 1, refused);
}
