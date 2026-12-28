//! `frag-server` — a headless dedicated server.
//!
//! The windowed `frag --server` is a listen server: it renders, so its
//! frame loop runs at the display's pace, and it plays the host slot
//! from the local mouse. A competitive server should do neither. This
//! binary runs the same sim and net code with no window, no Metal, and
//! no audio device, paced by the clock at exactly `SIM_HZ`: each tick
//! it simulates, polls, publishes a snapshot, and admits or retires
//! peers, in the order the VOPR and bot soak already test.
//!
//! It reuses the bot soak's headless peer (`bench/soak_peer.zig`) over
//! a real UDP socket. The simulation always has a local player, which sits
//! out the match here (`respawn.benchHost`).
//!
//! Usage:
//!   frag-server [PORT] [--map NAME] [--loss FRACTION]
//!
//! Ctrl+C stops it; the OS reclaims the socket and memory.

const std = @import("std");
const assert = std.debug.assert;

const accel = @import("core/bvh.zig");
const arena = @import("core/arena.zig");
const choice = @import("map_choice.zig");
const input_state = @import("game/input_state.zig");
const geom = @import("geom/comptime.zig");
const limits = @import("limits.zig");
const log = @import("core/log.zig");
const map_bake = @import("geom/bake.zig");
const maps = @import("maps/maps.zig");
const net_cli = @import("net/cli.zig");
const network = @import("net/net.zig");
const clock = @import("platform/clock.zig");
const respawn = @import("sim/systems/respawn.zig");
const soak_peer = @import("bench/soak_peer.zig");
const tick = @import("sim/tick.zig");

/// Ticks between status lines: one a second.
const STATUS_INTERVAL_TICKS: u32 = limits.SIM_HZ;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var config = parseServerArgs(init.arena.allocator(), args) catch |err| {
        std.debug.print("frag-server: {s}\nusage: frag-server [PORT] [--map NAME] [--loss FRACTION]\n", .{@errorName(err)});
        std.process.exit(2);
    };
    assert(config.mode == .server);
    const map = choice.choose(init.gpa, init.arena.allocator(), config.map) catch |err| switch (err) {
        error.UnknownMap => std.process.exit(2), // It printed the names.
        else => return err,
    };
    if (map.desc.parts.len > 0) {
        std.debug.print("frag-server: {s} moves during a match, which only works offline so far\n", .{map.name});
        std.process.exit(2);
    }
    config.has_teams = maps.hasTwoEnds(map.desc);
    clock.init();

    // Same rule as the game: allocate at init, then prove nothing does
    // afterwards.
    var sentinel: arena.Sentinel = undefined;
    sentinel.initInPlace(init.gpa);
    const gpa = sentinel.allocator();

    const pool = try gpa.create(map_bake.MapPool);
    maps.activate(try map_bake.bake(pool, map.desc));
    config.map_card = .{ .id = maps.fingerprint(maps.active) };
    config.map_card.setName(map.name);

    const bvh = try gpa.create(accel.Bvh);
    geom.buildTree(bvh, maps.active);

    const server = try gpa.create(soak_peer.SoakPeer);
    try soak_peer.soakPeerInitInPlace(server, gpa, bvh, config, 0, 0x5E2_7E2);
    respawn.benchHost(&server.sim);
    std.debug.print(
        "frag-server: listening on UDP port {d}, {d} Hz, map {s}\n",
        .{ config.listen_endpoint.host_port, limits.SIM_HZ, map.name },
    );

    sentinel.arm();
    runForever(server);
}

/// Accept the game's server flags without making the user type
/// `--server`: `frag-server 31337 --loss 0.05` parses as
/// `frag --server 31337 --loss 0.05`.
fn parseServerArgs(scratch: std.mem.Allocator, args: []const []const u8) !net_cli.Config {
    assert(args.len >= 1);
    if (args.len > 16) return error.TooManyArguments;
    const forwarded = try scratch.alloc([]const u8, args.len + 1);
    forwarded[0] = args[0];
    forwarded[1] = "--server";
    @memcpy(forwarded[2..], args[1..]);
    const config = try net_cli.parseArgs(forwarded);
    if (config.mode != .server) return error.NotAServerConfig;
    return config;
}

/// Tick at `SIM_HZ` until killed. Unbounded by design, the same
/// sanctioned exception to rule 4 as the job workers' loop: the
/// process lifetime is the bound. Each tick has a deadline on an
/// absolute schedule, so a late wakeup doesn't accumulate drift; a
/// stall longer than the substep cap drops the backlog instead of
/// bursting through it, as `tick.tickFinish` does for the game.
fn runForever(server: *soak_peer.SoakPeer) noreturn {
    assert(server.is_host);
    assert(server.net.mode == .server);
    var deadline_ns = clock.nowNanoseconds();
    var t: u32 = 1;
    while (true) : (t += 1) {
        deadline_ns += tick.TICK_PERIOD_NS;
        sleepUntil(deadline_ns);
        const now_ns = clock.nowNanoseconds();
        const backlog_cap_ns = @as(u64, limits.MAX_SUBSTEPS_PER_FRAME) * tick.TICK_PERIOD_NS;
        if (now_ns > deadline_ns + backlog_cap_ns) deadline_ns = now_ns;
        serverStep(server, t);
        if (t % STATUS_INTERVAL_TICKS == 0) printStatus(server);
    }
}

fn sleepUntil(deadline_ns: u64) void {
    const now_ns = clock.nowNanoseconds();
    if (now_ns >= deadline_ns) return;
    const wait_ns = deadline_ns - now_ns;
    assert(wait_ns <= tick.TICK_PERIOD_NS * 2);
    var request: std.c.timespec = .{
        .sec = @intCast(wait_ns / std.time.ns_per_s),
        .nsec = @intCast(wait_ns % std.time.ns_per_s),
    };
    // EINTR just wakes us early; the next deadline check absorbs it.
    _ = std.c.nanosleep(&request, &request);
}

/// One server tick, in the order the engine, the bot soak, and the
/// VOPR share: simulate, poll and handshake, publish, then admit or
/// retire peers. The host slot runs an idle command.
fn serverStep(server: *soak_peer.SoakPeer, t: u32) void {
    assert(server.is_host);
    assert(t > 0);
    tick.tickOnce(&server.sim, tick.TICK_PERIOD_S, &input_state.zero_command);
    const now_tick: u32 = @intCast(server.sim.tick_index);
    network.netTick(server.net, now_tick, null);
    network.serverNoteFight(server.net, &server.sim.combat, &server.sim.grenades.throws);
    network.serverNoteMatch(server.net, &server.sim.match, server.sim.teams);
    if (soak_peer.soakPeerLatestPublished(server)) |latest| {
        network.serverPublishToPeers(server.net, latest, now_tick);
    }
    soak_peer.reconcilePeerPlayersHarness(server);
    _ = soak_peer.soakPeerDrainAudio(server);
}

fn printStatus(server: *const soak_peer.SoakPeer) void {
    const c = &server.net.counters;
    assert(server.net.mode == .server);
    log.note(
        "[server] tick={d} peers={d} snapshots_sent={d} input_on_time={d} input_late_or_lost={d} dec_err={d} damage={d} deaths={d}\n",
        .{
            server.sim.tick_index,
            network.connectedPeerCount(server.net),
            c.deltas_sent_total,
            c.input_lookups_hit_total,
            c.input_lookups_missed_total,
            c.input_decode_errors_total,
            server.sim.health.damage_applied_total,
            server.sim.health.deaths_total,
        },
    );
}

test "parseServerArgs reads a bare port and forwards --loss" {
    var buffer: [1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    const config = try parseServerArgs(fixed.allocator(), &.{ "frag-server", "31337", "--loss", "0.05" });
    try std.testing.expectEqual(net_cli.Mode.server, config.mode);
    try std.testing.expectEqual(@as(u16, 31337), config.listen_endpoint.host_port);
    const default_port = try parseServerArgs(fixed.allocator(), &.{"frag-server"});
    try std.testing.expectEqual(net_cli.DEFAULT_PORT, default_port.listen_endpoint.host_port);
    // `--client` conflicts with the forwarded `--server`.
    if (parseServerArgs(fixed.allocator(), &.{ "frag-server", "--client", "1.2.3.4:5" })) |_| {
        return error.TestUnexpectedResult;
    } else |_| {}
}
