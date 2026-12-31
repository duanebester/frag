//! VOPR: the deterministic simulation tester. This is its command line;
//! `bench/vopr.zig` plays and judges the matches.
//!
//! Unit tests check the cases someone thought of. The VOPR checks the
//! ones nobody did. It explores the map with the real movement code, then
//! plays whole seeded matches on it over a bad simulated network, running
//! each seed twice: the two runs must end with the same fingerprint. A
//! mismatch means something outside the seed (an uninitialised byte, an
//! address, a clock read) leaked into the simulation, which would also
//! break client/server agreement. A failing seed replays exactly.
//!
//! Usage
//! -----
//!   zig build vopr                            16 random seeds on Skyline
//!   zig build vopr -- --map skyline_shifting  another built-in map
//!   zig build vopr -- --map my_map.zon        a map file (frag/maps/file.zig)
//!   zig build vopr -- --map 1234              a generated map, by its seed
//!   zig build vopr -- --scenario duel.zon     a scenario (bench/scenario.zig)
//!   zig build vopr -- --seeds 200             200 random seeds
//!   zig build vopr -- --seed 0x1234           replay one seed
//!   zig build vopr -- --ticks 4096            longer fights (default 2048)
//!   zig build vopr -- --base-seed 0x7         a fixed batch (perf-gate uses one)
//!   zig build vopr -- --connections messy     people join late, crash, drop out
//!                                             and return (bench/crowd.zig)
//!   zig build vopr -- --match teams           bots, director and moving map
//!                                             (bench/team_match.zig)
//!   zig build vopr -- --match hunt            the hog hunt, on all its levels
//!                                             (bench/hunt_match.zig)

const std = @import("std");
const assert = std.debug.assert;

const additions = @import("geom/addition.zig");
const clock = @import("platform/clock.zig");
const crowds = @import("bench/crowd.zig");
const drafts = @import("frag/ai/drafts.zig");
const hunt_match = @import("bench/hunt_match.zig");
const limits = @import("limits.zig");
const map_bake = @import("geom/bake.zig");
const math = @import("core/math.zig");
const plays = @import("frag/ai/plays.zig");
const map_file = @import("frag/maps/file.zig");
const catalog = @import("frag/maps/catalog.zig");
const pathing = @import("frag/ai/routes.zig");
const rng = @import("core/rng.zig");
const script = @import("bench/scenario.zig");
const team_match = @import("bench/team_match.zig");
const vopr = @import("bench/vopr.zig");

/// Default fight length: 16 s of sim time at 128 Hz.
const DEFAULT_TICKS: u32 = 2048;
/// Messy matches run longer: a lost connection takes 5 s to notice.
const DEFAULT_MESSY_TICKS: u32 = 40 * limits.SIM_HZ;
/// Team matches run longer, to reach a win and the round after it.
const DEFAULT_TEAM_TICKS: u32 = 120 * limits.SIM_HZ;
/// Long enough to walk a trail or lose a farm.
const DEFAULT_HUNT_TICKS: u32 = 100 * limits.SIM_HZ;
/// The game's own map for them.
const DEFAULT_TEAM_MAP = "skyline_shifting";
/// Default random seeds per invocation.
const DEFAULT_SEED_COUNT: u32 = 16;
/// Hard caps (CLAUDE rule 4).
const MAX_TICKS: u32 = 1 << 18;
const MAX_SEED_COUNT: u32 = 1 << 20;
const MAX_FILE_BYTES: u32 = 1 << 20;
/// Smallest batch that must cover every zone when the scenario names
/// none. A handful of short matches may miss one by chance.
const COVERAGE_SEED_COUNT: u32 = DEFAULT_SEED_COUNT;
/// The same for hunts. Few of them get to the end of a trail.
const HUNT_COVERAGE_SEED_COUNT: u32 = 32;

const Options = struct {
    seed: ?u64 = null,
    /// Base the batch's seeds derive from. Null draws one from the clock;
    /// a fixed value makes the batch reproducible, as a gate needs.
    base_seed: ?u64 = null,
    seed_count: u32 = DEFAULT_SEED_COUNT,
    /// Length of the default fight. A scenario sets its own.
    ticks: ?u32 = null,
    map: ?[]const u8 = null,
    scenario: ?[]const u8 = null,
    match: Match = .online,
    messy: bool = false,
};

/// `online` is players over a bad network. `teams`
/// is the offline game: two sides of bots, the director and a moving map. `hunt`
/// is the other game, whose fields come from the seed.
const Match = enum { online, teams, hunt };

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const options = parseOptions(args) catch |err| {
        std.debug.print(
            "vopr: {s}\nusage: vopr [--match online|teams|hunt] [--connections steady|messy] [--map NAME|FILE] [--scenario FILE] [--seed N] [--base-seed N] [--seeds COUNT] [--ticks N]\n",
            .{@errorName(err)},
        );
        std.process.exit(2);
    };
    clock.init();
    if (options.match == .hunt) {
        if (!try runHunts(gpa, options)) std.process.exit(1);
        return;
    }

    const fight = [_]script.Step{.{ .fight = .{
        .seconds = @as(f32, @floatFromInt(options.ticks orelse if (options.messy) DEFAULT_MESSY_TICKS else DEFAULT_TICKS)) / limits.SIM_HZ,
    } }};
    var scenario: script.Scenario = .{ .steps = &fight };
    if (options.messy) {
        scenario.connections = .messy;
        scenario.clients.max = script.MAX_CLIENTS;
    }
    if (options.scenario) |path| scenario = try loadScenario(init.io, gpa, arena, path);
    if (options.map != null and scenario.map != null) fail("the scenario already names its map", .{});
    const map_name = options.map orelse scenario.map orelse switch (options.match) {
        .online => catalog.named[0].name,
        .teams => DEFAULT_TEAM_MAP,
        .hunt => unreachable, // Handled above.
    };

    const desc = catalog.find(map_name) orelse if (try drafts.fromName(arena, map_name)) |draft|
        &draft.desc
    else
        try loadMap(init.io, gpa, arena, map_name);
    // Nothing frees the course: it lives as long as the process.
    var course = vopr.Course.init(arena, desc) catch |err| fail("map {s}: {s}", .{ map_name, @errorName(err) });
    scenario.validate(course.map) catch |err| fail("scenario on {s}: {s}", .{ map_name, @errorName(err) });
    if (!reportMap(&course, map_name)) std.process.exit(1);

    if (options.match == .teams) {
        var yard = team_match.Yard.init(arena, &course, desc) catch |err| fail("bots on {s}: {s}", .{ map_name, @errorName(err) });
        if (!try runTeams(gpa, &yard, options)) std.process.exit(1);
        return;
    }
    var people: crowds.Tally = .{};
    const passed = if (options.seed) |seed|
        try runAndCheck(gpa, &course, &scenario, seed, options, &people)
    else
        try runBatch(gpa, &course, &scenario, options);
    if (!passed) std.process.exit(1);
}

fn fail(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print("vopr: " ++ format ++ "\n", args);
    std.process.exit(2);
}

fn readText(io: std.Io, arena: std.mem.Allocator, path: []const u8) [:0]const u8 {
    assert(path.len > 0);
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(MAX_FILE_BYTES)) catch |err| {
        fail("{s}: {s}", .{ path, @errorName(err) });
    };
    assert(bytes.len <= MAX_FILE_BYTES);
    return arena.dupeSentinel(u8, bytes, 0) catch fail("out of memory", .{});
}

fn loadScenario(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, path: []const u8) !script.Scenario {
    assert(path.len > 0);
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return script.parse(gpa, arena, readText(io, arena, path), &diagnostics) catch |err| {
        if (err == error.ParseZon) diagnostics.log(path);
        fail("{s}: {s}", .{ path, @errorName(err) });
    };
}

fn loadMap(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, path: []const u8) !*const map_bake.MapDesc {
    assert(path.len > 0);
    if (!std.mem.endsWith(u8, path, ".zon")) fail("no map named {s}", .{path});
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const desc = try arena.create(map_bake.MapDesc);
    desc.* = map_file.parse(gpa, arena, readText(io, arena, path), &diagnostics) catch |err| {
        if (err == error.ParseZon) diagnostics.log(path);
        fail("{s}: {s}", .{ path, @errorName(err) });
    };
    return desc;
}

fn parseOptions(args: []const []const u8) !Options {
    var options: Options = .{};
    var index: usize = 1;
    while (index < args.len) : (index += 2) {
        const flag = args[index];
        if (index + 1 >= args.len) return error.MissingArgument;
        const value = args[index + 1];
        if (std.mem.eql(u8, flag, "--seed")) {
            options.seed = try std.fmt.parseInt(u64, value, 0);
        } else if (std.mem.eql(u8, flag, "--base-seed")) {
            options.base_seed = try std.fmt.parseInt(u64, value, 0);
        } else if (std.mem.eql(u8, flag, "--seeds")) {
            options.seed_count = try std.fmt.parseInt(u32, value, 0);
        } else if (std.mem.eql(u8, flag, "--ticks")) {
            options.ticks = try std.fmt.parseInt(u32, value, 0);
        } else if (std.mem.eql(u8, flag, "--map")) {
            if (value.len == 0) return error.MissingArgument;
            options.map = value;
        } else if (std.mem.eql(u8, flag, "--match")) {
            options.match = std.meta.stringToEnum(Match, value) orelse return error.UnknownMatch;
        } else if (std.mem.eql(u8, flag, "--connections")) {
            if (std.mem.eql(u8, value, "messy")) {
                options.messy = true;
            } else if (!std.mem.eql(u8, value, "steady")) return error.UnknownConnections;
        } else if (std.mem.eql(u8, flag, "--scenario")) {
            if (value.len == 0) return error.MissingArgument;
            options.scenario = value;
        } else {
            return error.UnknownFlag;
        }
    }
    if (options.ticks) |ticks| {
        if (ticks == 0 or ticks > MAX_TICKS) return error.BadTickCount;
        if (options.scenario != null) return error.ScenarioSetsItsOwnLength;
    }
    if (options.match == .teams and options.scenario != null) return error.TeamsPlayNoScenario;
    if (options.match == .hunt) {
        if (options.map != null or options.scenario != null) return error.HuntsMakeTheirOwnFields;
        if (options.messy) return error.HuntsAreAlwaysMessy;
    }
    if (options.messy and options.scenario != null) return error.ScenarioSetsItsOwnConnections;
    if (options.messy and options.match == .teams) return error.TeamsPlayOffline;
    if (options.seed_count == 0 or options.seed_count > MAX_SEED_COUNT) return error.BadSeedCount;
    return options;
}

/// Print what the explorer found. Returns false, naming the first
/// problem, when the map itself is broken: no match can fix that.
fn reportMap(course: *const vopr.Course, name: []const u8) bool {
    assert(name.len > 0);
    assert(course.routes.count > 0);
    const report = &course.routes.report;
    std.debug.print("map {s}: {d} places to stand, {d} zones", .{ name, course.routes.count, course.map.zones.len });
    if (report.sound(course.map)) {
        std.debug.print(", sound\n", .{});
        return true;
    }
    std.debug.print(", BROKEN\n", .{});
    if (report.first_escape) |escape| std.debug.print(
        "  {d} moves leave the map; the first goes from ({d:.2}, {d:.2}, {d:.2}) out at ({d:.2}, {d:.2}, {d:.2})\n",
        .{ report.escapes, escape.from.x(), escape.from.y(), escape.from.z(), escape.out.x(), escape.out.y(), escape.out.z() },
    );
    if (report.sealed_spawns > 0) std.debug.print("  {d} spawns are blocked or cut off from another spawn\n", .{report.sealed_spawns});
    if (report.first_trap) |trap| std.debug.print(
        "  {d} places have no way back to a spawn; the first is ({d:.2}, {d:.2}, {d:.2})\n",
        .{ report.traps, trap.x(), trap.y(), trap.z() },
    );
    for (course.map.zones, 0..) |zone, index| {
        if ((report.zones_reached >> @intCast(index)) & 1 == 0) std.debug.print("  nobody can reach zone {s}\n", .{zone.name});
    }
    return false;
}

fn runBatch(gpa: std.mem.Allocator, course: *vopr.Course, scenario: *const script.Scenario, options: Options) !bool {
    assert(options.seed_count > 0);
    assert(options.seed == null);
    // Seeds derive from one printed base so a whole batch can be
    // regenerated; each failing seed also prints its own replay line.
    var state: u64 = options.base_seed orelse clock.nowNanoseconds();
    std.debug.print("vopr: {d} seeds from base 0x{X}\n", .{ options.seed_count, state });
    var crowd: crowds.Tally = .{};
    var index: u32 = 0;
    while (index < options.seed_count) : (index += 1) {
        if (!try runAndCheck(gpa, course, scenario, rng.splitMix64(&state), options, &crowd)) return false;
    }
    if (!reportCoverage(course, scenario, options.seed_count)) return false;
    if (options.messy and !reportCrowdCoverage(&crowd, options.seed_count)) return false;
    std.debug.print("vopr: all {d} seeds passed\n", .{options.seed_count});
    return true;
}

/// How much of the map the batch used. Fails when it missed a zone it had
/// to visit, because the checks above say nothing about that zone.
fn reportCoverage(course: *const vopr.Course, scenario: *const script.Scenario, seed_count: u32) bool {
    assert(seed_count > 0);
    assert(course.visited.len == course.routes.count);
    const visited = course.visitedCount();
    std.debug.print("coverage: {d} of {d} places ({d:.0}%)\n", .{
        visited,
        course.routes.count,
        100 * @as(f64, @floatFromInt(visited)) / @as(f64, @floatFromInt(course.routes.count)),
    });
    var covered = true;
    for (course.map.zones, 0..) |zone, index| {
        const required = if (scenario.must_visit) |names| named(names, zone.name) else seed_count >= COVERAGE_SEED_COUNT;
        const share = course.zoneShare(@intCast(index));
        std.debug.print("  {s}: {d:.0}%\n", .{ zone.name, 100 * share });
        if (!required or share > 0) continue;
        std.debug.print("  FAIL: no player entered {s}\n", .{zone.name});
        covered = false;
    }
    return covered;
}

/// Fails a large enough batch in which nobody crashed, had an outage, lost
/// the server, met forged packets or was there before the server.
fn reportCrowdCoverage(crowd: *const crowds.Tally, seed_count: u32) bool {
    assert(seed_count > 0);
    assert(crowd.losses_unexplained == 0);
    std.debug.print("people: {d} joins, {d} of them before the server, {d} crashes, {d} outages, {d} lost connections, {d} forged packets\n", .{
        crowd.joins, crowd.early, crowd.crashes, crowd.outages, crowd.losses, crowd.forged,
    });
    if (seed_count < COVERAGE_SEED_COUNT) return true;
    if (crowd.early > 0 and crowd.crashes > 0 and crowd.outages > 0 and crowd.losses > 0 and crowd.forged > 0) return true;
    std.debug.print("  FAIL: the batch never saw one of these\n", .{});
    return false;
}

fn named(names: []const []const u8, name: []const u8) bool {
    assert(name.len > 0);
    for (names) |candidate| {
        if (std.mem.eql(u8, candidate, name)) return true;
    }
    return false;
}

/// Run `seed` twice, compare fingerprints, check invariants, and print
/// one line. Returns false on any failure, after printing the replay
/// command.
fn runAndCheck(gpa: std.mem.Allocator, course: *vopr.Course, scenario: *const script.Scenario, seed: u64, options: Options, people: *crowds.Tally) !bool {
    const conditions = vopr.conditionsFrom(scenario, seed);
    assert(conditions.client_count > 0);
    // Printed before running, so an assert that kills the process still
    // leaves the seed on screen.
    std.debug.print("seed 0x{X:0>16}  clients={d} latency={d}-{d}ms drop={d:.1}% dup={d:.1}%  ", .{
        seed,
        conditions.client_count,
        conditions.faults.latency_ns_min / std.time.ns_per_ms,
        conditions.faults.latency_ns_max / std.time.ns_per_ms,
        @as(f64, @floatFromInt(conditions.faults.drop_u16)) / 655.36,
        @as(f64, @floatFromInt(conditions.faults.duplicate_u16)) / 655.36,
    });

    const first = try vopr.run(gpa, course, scenario, seed);
    const second = try vopr.run(gpa, course, scenario, seed);
    const failure: ?[]const u8 = if (first.fingerprint != second.fingerprint)
        "the same seed produced two different fingerprints"
    else
        vopr.violation(&first, &conditions);

    if (failure) |reason| {
        std.debug.print("FAIL\n  {s}\n", .{reason});
        if (first.places.first orelse first.bodies.first) |at| std.debug.print("  first at ({d:.2}, {d:.2}, {d:.2})\n", .{ at.x(), at.y(), at.z() });
        std.debug.print("  {any}\n", .{first});
        printReplay(seed, options);
        return false;
    }
    if (first.hits.falls > 0) std.debug.print("falls={d} alone={d}  ", .{ first.hits.falls, first.hits.falls_alone });
    std.debug.print(
        "ok  delivered={d} dropped={d} hits={d} swings={d} touches={d}/{d} squeezed={d} blasts={d} deaths={d} rounds={d} moves={d} refusals={d} prediction_error={d:.4}m\n",
        .{ first.delivered, first.dropped, first.hits.checked, first.hits.swings, first.bodies.touches, first.bodies.shown_touches, first.bodies.squeezed, first.hits.blasts, first.deaths_total, first.rounds_won, first.sides.moves, first.sides.refusals, first.prediction_error_m_max },
    );
    if (conditions.messy) printCrowd(&first);
    people.joins += first.crowd.joins;
    people.early += first.crowd.early;
    people.crashes += first.crowd.crashes;
    people.outages += first.crowd.outages;
    people.losses += first.crowd.losses;
    people.forged += first.crowd.forged;
    return true;
}

fn printCrowd(outcome: *const vopr.Outcome) void {
    const crowd = &outcome.crowd;
    assert(crowd.joins > 0);
    std.debug.print("    joins={d} early={d} crashes={d} outages={d} lost={d} damaged={d} forged={d} refused_inputs={d}\n", .{
        crowd.joins, crowd.early, crowd.crashes, crowd.outages, crowd.losses, outcome.corrupted, crowd.forged, outcome.refused_inputs,
    });
}

/// Play one team match, or a batch of them. A batch also has to have seen
/// everything the checks are about.
fn runTeams(gpa: std.mem.Allocator, yard: *team_match.Yard, options: Options) !bool {
    assert(options.match == .teams);
    assert(options.seed_count > 0);
    // Matches without a commander, and with one.
    var totals: [2]team_match.Outcome = .{ .{}, .{} };
    if (options.seed) |seed| return runTeamSeed(gpa, yard, seed, options, &totals);
    var state: u64 = options.base_seed orelse clock.nowNanoseconds();
    std.debug.print("vopr: {d} team matches from base 0x{X}\n", .{ options.seed_count, state });
    for (0..options.seed_count) |_| {
        if (!try runTeamSeed(gpa, yard, rng.splitMix64(&state), options, &totals)) return false;
    }
    if (!reportTeamCoverage(yard, &totals, options.seed_count)) return false;
    std.debug.print("vopr: all {d} team matches passed\n", .{options.seed_count});
    return true;
}

fn runTeamSeed(gpa: std.mem.Allocator, yard: *team_match.Yard, seed: u64, options: Options, totals: *[2]team_match.Outcome) !bool {
    const conditions = team_match.conditionsFrom(yard, seed);
    const ticks = options.ticks orelse DEFAULT_TEAM_TICKS;
    assert(ticks > 0);
    std.debug.print("seed 0x{X:0>16}  {d}v{d} to {d}  {s}{s}{s}{s}{s}  ", .{
        seed,
        conditions.teammates + 1,
        conditions.enemies,
        conditions.frag_limit,
        @tagName(conditions.person),
        if (conditions.commander) ", commander" else "",
        if (conditions.late_percent > 50) ", slow director" else "",
        if (conditions.builder) ", builder" else "",
        if (conditions.mason) ", mason" else "",
    });
    const first = try team_match.run(gpa, yard, seed, ticks);
    const second = try team_match.run(gpa, yard, seed, ticks);
    const failure: ?[]const u8 = if (first.fingerprint != second.fingerprint)
        "the same seed produced two different fingerprints"
    else
        team_match.violation(&first);
    if (failure) |reason| {
        std.debug.print("FAIL\n  {s}\n", .{reason});
        const at: ?math.Vec3 = first.places.first orelse first.bodies.first orelse first.stranded_at orelse first.phantom_at orelse first.stuck_at;
        if (at) |point| std.debug.print("  near ({d:.2}, {d:.2}, {d:.2})\n", .{ point.x(), point.y(), point.z() });
        std.debug.print("  {any}\n", .{first});
        printReplay(seed, options);
        return false;
    }
    const sum = &totals[@intFromBool(conditions.commander)];
    sum.rounds += first.rounds;
    sum.timed_out += first.timed_out;
    sum.overtimes += first.overtimes;
    for (&sum.calls, first.calls) |*total, calls| total.* += calls;
    sum.moves += first.moves;
    sum.refused += first.refused;
    for (&sum.states, first.states) |*seen, states| seen.* |= states;
    sum.added += first.added;
    sum.removed += first.removed;
    sum.committed += first.committed;
    sum.standing_max = @max(sum.standing_max, first.standing_max);
    for (&sum.edits_refused, first.edits_refused) |*total, refused| total.* += refused;
    if (first.hits.falls > 0) std.debug.print("falls={d} alone={d}  ", .{ first.hits.falls, first.hits.falls_alone });
    std.debug.print("ok  hits={d} swings={d} touches={d} squeezed={d} blasts={d} deaths={d} rounds={d} moves={d}/{d} orders={d}/{d} stuck={d:.1}s blocked={d:.1}s built={d}-{d}\n", .{
        first.hits.checked, first.hits.swings,                                          first.bodies.touches,                                         first.bodies.squeezed,       first.hits.blasts,
        first.deaths,       first.rounds,                                               first.moves,                                                  first.moves + first.refused, first.orders - first.orders_refused,
        first.orders,       @as(f64, @floatFromInt(first.stuck_ticks)) / limits.SIM_HZ, @as(f64, @floatFromInt(first.blocked_ticks)) / limits.SIM_HZ, first.added,                 first.removed,
    });
    return true;
}

/// Fails a large enough batch in which no round was won on kills or on time, part of the map
/// never took one of its states, or a play was never called. The director
/// has to call each on its own: a commander's order would hide that it no
/// longer does. Only a commander ever calls for a hold.
fn reportTeamCoverage(yard: *const team_match.Yard, totals: *const [2]team_match.Outcome, seed_count: u32) bool {
    assert(seed_count > 0);
    const alone = &totals[0];
    const led = &totals[1];
    const rounds = alone.rounds + led.rounds;
    const timed_out = alone.timed_out + led.timed_out;
    var covered = rounds > timed_out and timed_out > 0;
    std.debug.print("coverage: {d} rounds finished, {d} on time, {d} went to overtime, map moved {d} times and refused {d} layouts\n", .{ rounds, timed_out, alone.overtimes + led.overtimes, alone.moves + led.moves, alone.refused + led.refused });
    for (yard.parts, alone.states[0..yard.parts.len], led.states[0..yard.parts.len]) |*part, own, ordered| {
        const every = (@as(u32, 1) << @intCast(part.states.len)) - 1;
        if ((own | ordered) & every == every) continue;
        covered = false;
        std.debug.print("  {s} was never seen in all of its states\n", .{part.name});
    }
    std.debug.print("plays by the director alone, and with a commander:", .{});
    for (alone.calls, led.calls, 0..) |own, ordered, index| {
        const kind: plays.Kind = @fromBackingInt(@intCast(index));
        covered = covered and (if (kind == .hold) ordered else own) > 0;
        std.debug.print(" {s} {d}/{d}", .{ @tagName(kind), own, ordered });
    }
    std.debug.print("\n", .{});
    covered = reportBuilding(yard, totals) and covered;
    if (covered or seed_count < COVERAGE_SEED_COUNT) return true;
    std.debug.print("  FAIL: the batch never saw one of these\n", .{});
    return false;
}

/// What builders and masons did. False when nothing was added, taken away or
/// built with tools on a map that allows it.
fn reportBuilding(yard: *const team_match.Yard, totals: *const [2]team_match.Outcome) bool {
    if (yard.course.map.slots().len == 0) return true;
    const added = totals[0].added + totals[1].added;
    const removed = totals[0].removed + totals[1].removed;
    assert(removed <= added);
    const committed = totals[0].committed + totals[1].committed;
    std.debug.print("pieces: {d} added, {d} taken away, {d} of these with tools, up to {d} at once; refused:", .{ added, removed, committed, @max(totals[0].standing_max, totals[1].standing_max) });
    for (std.enums.values(additions.Refusal), totals[0].edits_refused, totals[1].edits_refused) |why, own, ordered| std.debug.print(" {s} {d}", .{ @tagName(why), own + ordered });
    std.debug.print("\n", .{});
    return added > 0 and removed > 0 and committed > 0;
}

/// Play one hunt, or a batch of them, which also has to have seen everything
/// that the checks are about.
fn runHunts(gpa: std.mem.Allocator, options: Options) !bool {
    assert(options.match == .hunt);
    assert(options.seed_count > 0);
    var total: hunt_match.Outcome = .{ .fingerprint = 0 };
    if (options.seed) |seed| return runHuntSeed(gpa, seed, options, &total);
    var state: u64 = options.base_seed orelse clock.nowNanoseconds();
    std.debug.print("vopr: {d} hunts from base 0x{X}\n", .{ options.seed_count, state });
    for (0..options.seed_count) |_| {
        if (!try runHuntSeed(gpa, rng.splitMix64(&state), options, &total)) return false;
    }
    if (!reportHuntCoverage(&total, options.seed_count)) return false;
    std.debug.print("vopr: all {d} hunts passed\n", .{options.seed_count});
    return true;
}

fn runHuntSeed(gpa: std.mem.Allocator, seed: u64, options: Options, total: *hunt_match.Outcome) !bool {
    const conditions = hunt_match.conditionsFrom(seed);
    const ticks = options.ticks orelse DEFAULT_HUNT_TICKS;
    assert(ticks > 0);
    std.debug.print("seed 0x{X:0>16}  guests={d} level={d}{s} latency={d}-{d}ms drop={d:.1}%  ", .{
        seed,                                                  conditions.guests,                                     conditions.level,                                             if (conditions.skips) "+" else "",
        conditions.faults.latency_ns_min / std.time.ns_per_ms, conditions.faults.latency_ns_max / std.time.ns_per_ms, @as(f64, @floatFromInt(conditions.faults.drop_u16)) / 655.36,
    });
    const first = try hunt_match.run(gpa, seed, ticks);
    const second = try hunt_match.run(gpa, seed, ticks);
    const failure: ?[]const u8 = if (first.fingerprint != second.fingerprint)
        "the same seed produced two different fingerprints"
    else
        hunt_match.violation(&first);
    if (failure) |reason| {
        std.debug.print("FAIL\n  {s}\n", .{reason});
        if (first.apart) |what| std.debug.print("  it has {s} wrong\n", .{what});
        if (first.stale) |line| std.debug.print("  \"{s}\"\n", .{line});
        if (first.places.first orelse first.stuck_at) |at| std.debug.print("  first at ({d:.2}, {d:.2}, {d:.2})\n", .{ at.x(), at.y(), at.z() });
        std.debug.print("  {any}\n", .{first});
        printReplay(seed, options);
        return false;
    }
    std.debug.print("ok  levels={d} fields={d} skips={d} restarts={d} rounds={d} kills={d} deaths={d} crashes={d} outages={d} lost={d} waits={d} timely={d}\n", .{
        @popCount(first.levels), first.fields, first.skips, first.restarts, first.rounds, first.kills, first.deaths, first.crashes, first.outages, first.losses, first.waits, first.timely,
    });
    total.add(&first);
    return true;
}

/// Fails a large enough batch that never saw a kind of level, a stretch of a
/// trail, or one of the things that go wrong for people.
fn reportHuntCoverage(total: *const hunt_match.Outcome, seed_count: u32) bool {
    assert(seed_count > 0);
    assert(total.fields >= seed_count);
    std.debug.print("coverage: {d} of {d} levels on {d} fields, {d} of {d} stretches, {d} levels ended, {d} skipped; {d} host restarts, {d} crashes and {d} outages, {d} of them just when something changed, {d} connections lost, {d} waits at a gate\n", .{
        @popCount(total.levels), limits.ZOMBIE_LEVEL, total.fields, @popCount(total.stretches), hunt_match.STRETCHES, total.rounds, total.skips, total.restarts, total.crashes, total.outages, total.timely, total.losses, total.waits,
    });
    var covered = @popCount(total.stretches) == hunt_match.STRETCHES;
    // A trail, the farm with the boss, the marsh, the snow and the dead.
    for ([_][2]u5{ .{ 1, 3 }, .{ 4, 4 }, .{ 5, 8 }, .{ 9, 12 }, .{ 13, 13 } }) |span| {
        var seen = false;
        for (span[0]..@as(u32, span[1]) + 1) |level| seen = seen or total.levels >> @intCast(level) & 1 == 1;
        covered = covered and seen;
    }
    for ([_]u64{ total.skips, total.restarts, total.rounds, total.kills, total.deaths, total.crashes, total.outages, total.losses, total.waits, total.timely }) |count| covered = covered and count > 0;
    if (covered or seed_count < HUNT_COVERAGE_SEED_COUNT) return true;
    std.debug.print("  FAIL: the batch never saw one of these\n", .{});
    return false;
}

/// A seed only replays with the map, scenario and length it failed on.
fn printReplay(seed: u64, options: Options) void {
    assert(options.scenario == null or options.ticks == null);
    std.debug.print("  replay: zig build vopr -- --seed 0x{X}", .{seed});
    if (options.map) |name| std.debug.print(" --map {s}", .{name});
    if (options.scenario) |path| std.debug.print(" --scenario {s}", .{path});
    if (options.match != .online) std.debug.print(" --match {s}", .{@tagName(options.match)});
    if (options.messy) std.debug.print(" --connections messy", .{});
    if (options.ticks) |ticks| std.debug.print(" --ticks {d}", .{ticks});
    std.debug.print("\n", .{});
}

test {
    _ = @import("frag/ai/routes.zig");
    _ = @import("frag/ai/drafts.zig");
    _ = @import("bench/scenario.zig");
    _ = @import("bench/hunt_match.zig");
    _ = @import("bench/vopr.zig");
    _ = @import("frag/maps/file.zig");
}

test "vopr: parseOptions reads every flag and rejects bad input" {
    const testing = std.testing;
    const options = try parseOptions(&.{ "vopr", "--map", "skyline", "--seed", "0x10", "--ticks", "64" });
    try testing.expectEqualStrings("skyline", options.map.?);
    try testing.expectEqual(@as(?u64, 16), options.seed);
    try testing.expectEqual(@as(?u32, 64), options.ticks);
    const batch = try parseOptions(&.{ "vopr", "--base-seed", "7", "--seeds", "3", "--scenario", "a.zon" });
    try testing.expectEqual(@as(?u64, 7), batch.base_seed);
    try testing.expectEqualStrings("a.zon", batch.scenario.?);
    try testing.expectEqual(@as(u32, 3), batch.seed_count);
    try testing.expectEqual(Match.teams, (try parseOptions(&.{ "vopr", "--match", "teams" })).match);
    try testing.expectEqual(Match.hunt, (try parseOptions(&.{ "vopr", "--match", "hunt", "--seed", "3" })).match);
    try testing.expectError(error.HuntsMakeTheirOwnFields, parseOptions(&.{ "vopr", "--match", "hunt", "--map", "skyline" }));
    try testing.expectError(error.HuntsAreAlwaysMessy, parseOptions(&.{ "vopr", "--match", "hunt", "--connections", "messy" }));
    try testing.expectError(error.UnknownMatch, parseOptions(&.{ "vopr", "--match", "solo" }));
    try testing.expect((try parseOptions(&.{ "vopr", "--connections", "messy" })).messy);
    try testing.expectError(error.UnknownConnections, parseOptions(&.{ "vopr", "--connections", "bad" }));
    try testing.expectError(error.TeamsPlayOffline, parseOptions(&.{ "vopr", "--match", "teams", "--connections", "messy" }));
    try testing.expectError(error.TeamsPlayNoScenario, parseOptions(&.{ "vopr", "--match", "teams", "--scenario", "a.zon" }));
    try testing.expectError(error.UnknownFlag, parseOptions(&.{ "vopr", "--sed", "1" }));
    try testing.expectError(error.MissingArgument, parseOptions(&.{ "vopr", "--seed" }));
    try testing.expectError(error.BadTickCount, parseOptions(&.{ "vopr", "--ticks", "0" }));
    try testing.expectError(error.ScenarioSetsItsOwnLength, parseOptions(&.{ "vopr", "--ticks", "9", "--scenario", "a.zon" }));
}
