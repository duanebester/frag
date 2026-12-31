//! What the screen says about a hunt, by the host and its guests alike. It only
//! reads a round and its clock, so that the VOPR can check the words too
//! (`bench/hunt_match.zig`).

const std = @import("std");
const assert = std.debug.assert;

const farms = @import("farm.zig");
const limits = @import("../limits.zig");
const match = @import("../game/match.zig");
const rounds = @import("round.zig");
const trails = @import("trail.zig");
const wears = @import("wear.zig");

/// How long the screen says at the start of a level, or of a stretch, what is
/// special about it.
pub const NOTICE_TICKS: u32 = 6 * limits.SIM_HZ;
pub const SCORE_BYTES: u32 = 80;

/// What the hunter has to know now, or null.
pub fn notice(round: *const rounds.Round, state: *const match.MatchState) ?[]const u8 {
    assert(round.level_number > 0);
    if (round.astray) return "THE HOST HAS ANOTHER VERSION OF THE GAME";
    if (state.phase == .over) return null;
    const walk = &round.walk;
    if (walk.waiting > 0) return waiting_words[walk.waiting - 1];
    const began = if (walk.walks()) walk.entered else state.time_limit_ticks;
    // On a client the news may be a moment ahead of the clock.
    if (began -| state.time_left_ticks >= NOTICE_TICKS) return null;
    if (walk.walks()) return walk.here().words;
    if (round.undead) return "THE DEAD ARE BACK, AND THEY WANT YOU";
    if (round.boss_hp == 0) return null;
    return if (round.level.plan.land == .farm) "THE BOSS HOG IS COMING FOR THE FARM" else "THE BOSS HOG IS COMING FOR THE CAMP";
}

/// Written out ahead, because the words have to outlast the call.
const waiting_words = words: {
    var words: [limits.MAX_HUNTERS - 1][]const u8 = undefined;
    for (&words, 1..) |*line, count| line.* = std.fmt.comptimePrint("WAITING FOR {d} HUNTER{s} AT THE GATE", .{ count, if (count == 1) "" else "S" });
    break :words words;
};

/// Which level this is, or null while that is between two.
pub fn progress(round: *const rounds.Round) ?[]const u8 {
    assert(round.level_number > 0);
    // It is the next level's number already, a moment before the result goes.
    if (round.ready) return null;
    // A newer host may have more levels.
    if (round.level_number > limits.ZOMBIE_LEVEL) return null;
    if (round.level_number == limits.ZOMBIE_LEVEL) return std.fmt.comptimePrint("LEVEL {d}", .{limits.ZOMBIE_LEVEL});
    return level_words[round.level_number - 1];
}

/// Written out ahead, because the words have to outlast the call.
const level_words = words: {
    var words: [limits.HUNT_LEVELS][]const u8 = undefined;
    for (&words, 1..) |*line, number| line.* = std.fmt.comptimePrint("LEVEL {d} OF {d}", .{ number, limits.HUNT_LEVELS });
    break :words words;
};

/// Why the level that just ended was won or lost. `victory` says more about a
/// farm that was saved, or is null for a guest, who does not know what the host
/// has won.
pub fn verdict(round: *const rounds.Round, victory: ?[]const u8) ?[]const u8 {
    assert(round.level_number > 0);
    // The next farm is whole again, a moment before the result goes.
    if (round.ready) return null;
    if (round.undead) {
        if (round.undone()) return "THE DEAD GOT YOU";
        return successOf(round);
    }
    const camp = round.level.plan.land != .farm;
    if (round.walk.hasGate() or (round.walk.walks() and round.chances == 0)) return "THE HERD STOPPED YOU ON THE TRAIL";
    if (round.farm.lost()) return if (camp) "THE HERD WRECKED THE CAMP" else "THE HERD WRECKED THE FARM";
    return victory orelse successOf(round);
}

/// Why the hunters have won, if they have.
pub fn successOf(round: *const rounds.Round) []const u8 {
    assert(round.living <= limits.MAX_HOGS);
    if (round.undead) return if (round.living == 0) "NOW THEY ARE DEAD FOR GOOD" else "YOU LIVED THROUGH THE NIGHT";
    if (round.walk.walks()) return "YOU MADE IT DOWN THE TRAIL";
    if (round.living == 0) return "YOU SHOT THE WHOLE HERD";
    return if (round.level.plan.land != .farm) "THE CAMP STILL STANDS" else "THE FARM STILL STANDS";
}

/// How the farm and the herd are doing, and the player's own suppressor if they
/// wear one.
pub fn score(buffer: *[SCORE_BYTES]u8, round: *const rounds.Round, suppressed: bool) []const u8 {
    const counts = round.undead or round.walk.walks();
    return writeScore(buffer, &.{
        .wrecks = round.farm.wrecked(),
        .chances = if (counts) round.chances else null,
        .stretch = round.walk.stretch,
        .hogs = round.living,
        .quiet = if (suppressed) round.wear.left[0] else null,
    });
}

/// `quiet` is what the suppressor still muffles, or null for a hunter without.
/// `chances` is how often the hunters may still die, or null if it does not
/// matter, and `stretch` how far along a trail they are, or 0.
const Score = struct { wrecks: u32, chances: ?u2, stretch: u8 = 0, hogs: u32, quiet: ?u8 };

fn writeScore(buffer: *[SCORE_BYTES]u8, counts: *const Score) []const u8 {
    assert(counts.hogs <= limits.MAX_HOGS);
    var writer: std.Io.Writer = .fixed(buffer);
    // The longest line has 67 letters.
    const more = if (counts.hogs == 1) "" else "S";
    if (counts.chances) |chances| {
        if (counts.stretch > 0) writer.print("TRAIL {d} OF {d}     ", .{ counts.stretch, trails.LAST }) catch unreachable;
        if (counts.stretch > 0 and counts.stretch < trails.LAST and counts.hogs == 0) {
            writer.writeAll("GO TO THE GATE") catch unreachable;
        } else writer.print("{d} {s}{s} LEFT", .{ counts.hogs, if (counts.stretch > 0) "HOG" else "ZOMBIE", more }) catch unreachable;
        writer.print("     {d} {s}", .{ chances, if (chances == 1) "LIFE" else "LIVES" }) catch unreachable;
    } else writer.print("WRECKED {d} OF {d}     {d} HOG{s} LEFT", .{ @min(counts.wrecks, farms.WRECKS_TO_WIN), farms.WRECKS_TO_WIN, counts.hogs, more }) catch unreachable;
    if (counts.quiet) |left| {
        assert(left <= wears.SHOTS);
        if (left == 0) writer.writeAll("     SUPPRESSOR WORN OUT") catch unreachable else writer.print("     {d} QUIET SHOT{s}", .{ left, if (left == 1) "" else "S" }) catch unreachable;
    }
    return writer.buffered();
}

const testing = std.testing;

test "hunt: the line on the farm and the herd names the suppressor only for who wears one" {
    var buffer: [SCORE_BYTES]u8 = undefined;
    try testing.expectEqualStrings("8 ZOMBIES LEFT     1 LIFE     43 QUIET SHOTS", writeScore(&buffer, &.{ .wrecks = 0, .chances = 1, .hogs = 8, .quiet = 43 }));
    try testing.expectEqualStrings("TRAIL 3 OF 4     8 HOGS LEFT     3 LIVES     SUPPRESSOR WORN OUT", writeScore(&buffer, &.{ .wrecks = 0, .chances = 3, .stretch = 3, .hogs = 8, .quiet = 0 }));
    try testing.expectEqualStrings("TRAIL 3 OF 4     GO TO THE GATE     1 LIFE", writeScore(&buffer, &.{ .wrecks = 0, .chances = 1, .stretch = 3, .hogs = 0, .quiet = null }));
    try testing.expectEqualStrings("TRAIL 4 OF 4     0 HOGS LEFT     1 LIFE", writeScore(&buffer, &.{ .wrecks = 0, .chances = 1, .stretch = 4, .hogs = 0, .quiet = null }));
    try testing.expectEqualStrings("WRECKED 0 OF 5     1 HOG LEFT", writeScore(&buffer, &.{ .wrecks = 0, .chances = null, .hogs = 1, .quiet = null }));
    try testing.expectEqualStrings("WRECKED 2 OF 5     8 HOGS LEFT     43 QUIET SHOTS", writeScore(&buffer, &.{ .wrecks = 2, .chances = null, .hogs = 8, .quiet = 43 }));
    try testing.expectEqualStrings("WRECKED 5 OF 5     8 HOGS LEFT     SUPPRESSOR WORN OUT", writeScore(&buffer, &.{ .wrecks = 7, .chances = null, .hogs = 8, .quiet = 0 }));
}
