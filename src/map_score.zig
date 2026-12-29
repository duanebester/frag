//! Scores maps by playing duels on them. `bench/score.zig` explains the
//! numbers.
//!
//!   zig build map-score -Doptimize=ReleaseFast            test the scoring
//!   zig build map-score -Doptimize=ReleaseFast -- skyline my_map.zon
//!   ... -- 1234 1235                          generated maps, by their seeds
//!   ... -- --rounds 60 --seed 0x7
//!
//! Without a map it runs the scoring test: every deliberately broken map
//! must rank below every built-in one, overall and for its own fault, and
//! harmless changes must not. It exits with 1 when the scoring fails.

const std = @import("std");
const assert = std.debug.assert;

const broken_maps = @import("bench/broken_maps.zig");
const clock = @import("platform/clock.zig");
const drafts = @import("frag/ai/drafts.zig");
const duel = @import("bench/duel.zig");
const limits = @import("limits.zig");
const map_bake = @import("geom/bake.zig");
const map_file = @import("frag/maps/file.zig");
const catalog = @import("frag/maps/catalog.zig");
const score = @import("bench/score.zig");
const tactics = @import("frag/ai/tactics.zig");

const DEFAULT_ROUNDS: u32 = 100;
const MAX_FILE_BYTES: u32 = 1 << 20;
/// How far below the sound maps a harmless change may score. Wider
/// than the spread between most batches of the default size.
const HARMLESS_DROP: f32 = 0.15;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    clock.init();
    var rounds: u32 = DEFAULT_ROUNDS;
    var seed: u64 = 0xF4A6;
    var names: std.ArrayList([]const u8) = .empty;
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const wants_value = std.mem.eql(u8, args[index], "--rounds") or std.mem.eql(u8, args[index], "--seed");
        if (!wants_value) {
            if (std.mem.startsWith(u8, args[index], "--")) fail("unknown flag {s}", .{args[index]});
            try names.append(arena, args[index]);
            continue;
        }
        if (index + 1 == args.len) fail("{s} needs a number", .{args[index]});
        const value = std.fmt.parseInt(u64, args[index + 1], 0) catch fail("{s} is not a number", .{args[index + 1]});
        if (std.mem.eql(u8, args[index], "--seed")) {
            seed = value;
        } else {
            if (value == 0 or value > score.MAX_ROUNDS) fail("--rounds takes 1 to {d}", .{score.MAX_ROUNDS});
            rounds = @intCast(value);
        }
        index += 1;
    }
    printHeader();
    if (names.items.len == 0) {
        if (!try testScoring(gpa, rounds, seed)) std.process.exit(1);
        return;
    }
    for (names.items) |name| {
        const desc = catalog.find(name) orelse if (try drafts.fromName(arena, name)) |draft|
            &draft.desc
        else
            loadMap(init.io, gpa, arena, name);
        _ = try scoreMap(gpa, name, desc, rounds, seed);
    }
}

fn fail(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print("map-score: " ++ format ++ "\n", args);
    std.process.exit(2);
}

fn loadMap(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, path: []const u8) *const map_bake.MapDesc {
    assert(path.len > 0);
    if (!std.mem.endsWith(u8, path, ".zon")) fail("no map named {s}", .{path});
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(MAX_FILE_BYTES)) catch |err| fail("{s}: {s}", .{ path, @errorName(err) });
    const text = arena.dupeSentinel(u8, bytes, 0) catch fail("out of memory", .{});
    const desc = arena.create(map_bake.MapDesc) catch fail("out of memory", .{});
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    desc.* = map_file.parse(gpa, arena, text, &diagnostics) catch |err| {
        if (err == error.ParseZon) diagnostics.log(path);
        fail("{s}: {s}", .{ path, @errorName(err) });
    };
    assert(desc.brushes.len > 0);
    return desc;
}

fn printHeader() void {
    std.debug.print("{s:<15} {s:>7} {s:>13}  {s:>8} {s:>6} {s:>6} {s:>6}  {s}\n", .{ "map", "overall", "90% range", "fairness", "lanes", "styles", "pacing", "worst" });
}

fn scoreMap(gpa: std.mem.Allocator, name: []const u8, desc: *const map_bake.MapDesc, rounds: u32, seed: u64) !score.Verdict {
    assert(name.len > 0);
    assert(rounds > 0);
    const started = clock.nowNanoseconds();
    var ground = duel.Ground.init(gpa, desc) catch |err| fail("map {s}: {s}", .{ name, @errorName(err) });
    defer ground.deinit(gpa);
    const verdict = try score.judge(gpa, &ground, rounds, seed);
    const each = verdict.scores.each;
    std.debug.print("{s:<15} {d:>7.2} {d:>6.2} - {d:.2}  {d:>8.2} {d:>6.2} {d:>6.2} {d:>6.2}  {s}\n", .{
        name, verdict.scores.overall(), verdict.low, verdict.high, each[0], each[1], each[2], each[3], @tagName(verdict.scores.worst()),
    });
    printDetail(&ground, &verdict, started);
    return verdict;
}

fn printDetail(ground: *const duel.Ground, verdict: *const score.Verdict, started: u64) void {
    const tally = &verdict.tally;
    assert(ground.known.lane_count <= limits.MAX_LANES);
    std.debug.print("    kills by side {d} : {d}, at best play {d} : {d}   died within 5 s {d}   met after 20 s {d} of {d}   {d:.1} s\n", .{
        tally.side_kills[0], tally.side_kills[1], verdict.final[0],                                                              verdict.final[1], tally.quick_deaths,
        tally.met_late,      tally.met,           @as(f64, @floatFromInt(clock.nowNanoseconds() - started)) / std.time.ns_per_s,
    });
    std.debug.print("    hurt {d}, healed in cover or away {d}\n", .{ tally.hurt, tally.recovered });
    for (0..tactics.STYLE_COUNT) |style| {
        std.debug.print("    {s:<8} {d} : {d}\n", .{ @tagName(@as(tactics.Style, @fromBackingInt(@intCast(style)))), tally.style_kills[style], tally.style_deaths[style] });
    }
    for (ground.known.lanes[0..ground.known.lane_count], tally.lanes[0..ground.known.lane_count]) |zone, *lane| {
        const minutes = @as(f64, @floatFromInt(lane.ticks)) / (60 * limits.SIM_HZ);
        assert(zone < ground.known.map.zones.len);
        std.debug.print("    via {s:<12} {d} : {d}   {d:.1} fights a minute\n", .{
            ground.known.map.zones[zone].name, lane.kills, lane.deaths, @as(f64, @floatFromInt(lane.kills + lane.deaths)) / @max(minutes, 0.01),
        });
    }
}

/// Every broken map must score below every sound one, both overall and
/// for its own fault. It may have other faults too: spawn camping is unfair
/// and quick at once. Harmless changes must score about as well as the
/// sound maps.
fn testScoring(gpa: std.mem.Allocator, rounds: u32, seed: u64) !bool {
    assert(rounds > 0);
    assert(broken_maps.all.len > 0);
    assert(broken_maps.harmless.len > 0);
    var worst_sound: score.Scores = .{ .each = @splat(1) };
    var lowest_overall: f32 = 1;
    for (broken_maps.sound) |entry| {
        assert(entry.desc.parts.len == 0); // Duels are played on maps that stay still.
        const verdict = try scoreMap(gpa, entry.name, entry.desc, rounds, seed);
        lowest_overall = @min(lowest_overall, verdict.scores.overall());
        for (&worst_sound.each, verdict.scores.each) |*lowest, value| lowest.* = @min(lowest.*, value);
    }
    var passed = true;
    for (broken_maps.all ++ broken_maps.unseen) |entry| {
        const verdict = try scoreMap(gpa, entry.name, entry.desc, rounds, seed);
        if (verdict.scores.overall() >= lowest_overall) {
            std.debug.print("  FAIL: {s} is broken but does not rank below every sound map\n", .{entry.name});
            passed = false;
        }
        const fault = @backingInt(entry.fault);
        if (verdict.scores.each[fault] >= worst_sound.each[fault]) {
            std.debug.print("  FAIL: {s} should score below every sound map for {s}\n", .{ entry.name, @tagName(entry.fault) });
            passed = false;
        }
    }
    for (broken_maps.harmless) |entry| {
        const verdict = try scoreMap(gpa, entry.name, entry.desc, rounds, seed);
        if (verdict.scores.overall() >= lowest_overall - HARMLESS_DROP) continue;
        std.debug.print("  FAIL: {s} is sound but scores far below the sound maps\n", .{entry.name});
        passed = false;
    }
    std.debug.print("scoring test: {s}\n", .{if (passed) "passed" else "FAILED"});
    return passed;
}

test {
    _ = @import("bench/score.zig");
}
