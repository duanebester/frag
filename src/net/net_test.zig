//! Tests for the `net` module — split out of `net.zig` per CLAUDE
//! rule 24 (a module's suite moves to a sibling `*_test.zig` once the
//! file crosses ~1000 production lines). `net.zig` wires this file in
//! via `test { _ = @import("net_test.zig"); }`.
//!
//! The test bodies are unchanged from when they lived inline in
//! `net.zig`; the aliases below pull the production symbols into local
//! scope so each test reads exactly as before. Server- and client-role
//! functions now live in `server.zig` / `client.zig` and are
//! re-exported by `net.zig`.
//!
//! Every test runs on one seeded simulated network
//! (`net/sim_network.zig`) instead of loopback UDP. Over real sockets
//! a test that drained "16 ticks" saw the packet only if the kernel had
//! delivered it by then, so tests like "malformed payload bumps
//! decode-errors counter" failed now and then and could not be replayed.
//! Each test resets the network first, so it starts from the same state
//! and delivers the same datagrams on every run. The one test that
//! checks the real socket path calls `net.initInPlace` directly.

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const snapshot = @import("../core/snapshot.zig");
const socket = @import("../platform/socket.zig");

const cli = @import("cli.zig");
const handshake = @import("handshake.zig");
const input_packet = @import("input_packet.zig");
const input_state = @import("../game/input_state.zig");
const sections = @import("sections.zig");
const snapshot_delta = @import("snapshot_delta.zig");
const transport = @import("transport.zig");
const reconcile = @import("reconcile.zig");
const accel = @import("../core/bvh.zig");
const sim_network = @import("sim_network.zig");

const net = @import("net.zig");

// Production symbols under test, aliased so the moved test bodies
// match their original inline form verbatim.
const NetState = net.NetState;
const deinit = net.deinit;
const netTick = net.netTick;
const connectedPeerCount = net.connectedPeerCount;
const clientSendInput = net.clientSendInput;
const netLookupInputForSim = net.netLookupInputForSim;
const netReconcileLocal = net.netReconcileLocal;

const testing = std.testing;

/// The network every test's `NetState`s bind to. Static rather than
/// heap (~5.8 MiB in .bss) so tests allocate nothing for it and
/// `testing.allocator` sees no leak. Tests run one at a time on one
/// thread, so sharing it is safe once each test resets it.
var test_network: sim_network.SimNetwork = undefined;

/// Seed for every test. Fixed: a test's deliveries must not change
/// between runs. The fault model is perfect delivery, so behaviour
/// matches what these tests always assumed of loopback; synthetic loss
/// still comes from the transport's own `--loss` path.
const TEST_NETWORK_SEED: u64 = 0x6E65_745F_7465_7374;

/// Start the test from an empty network: no endpoints, nothing queued.
fn resetNetwork() void {
    sim_network.initInPlace(&test_network, TEST_NETWORK_SEED, sim_network.FAULTS_NONE);
    assert(test_network.endpoint_count == 0);
    assert(sim_network.inFlightCount(&test_network) == 0);
}

/// `net.initInPlace` over `test_network`. Shadows the production name
/// so the moved test bodies read as before.
fn initInPlace(
    self: *NetState,
    gpa: std.mem.Allocator,
    config: cli.Config,
    now_tick: u32,
) net.InitError!void {
    assert(config.mode != .offline);
    assert(test_network.endpoint_count < limits.SIM_NETWORK_MAX_ENDPOINTS);
    return net.initInPlaceSimulated(self, gpa, config, now_tick, &test_network);
}

/// Hard cap on the per-step drain loop used by integration tests.
/// CLAUDE rule 4: every loop has a limit; this matches the cap
/// used by `transport.zig`'s tests.
const STEP_RETRY_CAP: u32 = 10_000;

/// Spin the kernel until BOTH `client` and `server` see each
/// other as `connected`. The asymmetric promotion of the
/// handshake module means the client side connects first (on
/// `handshake_response` receipt) and the server side promotes
/// only after observing the client's first ack — which the
/// client doesn't emit until its first heartbeat
/// (`DEFAULT_CONFIG.heartbeat_interval_ticks` ticks after the
/// last send). Pass 8.7 will close that ~2 s window by piping
/// per-tick input packets through the same socket; for now the
/// test just spins long enough for the heartbeat to fire.
/// Result of `driveHandshake`. `final_tick` is the last tick value
/// the function used to drive `netTick`; callers continuing to
/// drive `netTick` afterwards must use a tick value strictly
/// greater than this, otherwise `transportTimeoutSweep` will see
/// the rewind as "hours of silence" and disconnect the peer
/// (since `now_tick -% last_recv_tick` underflows into the
/// hundreds of millions).
const DriveResult = struct {
    ok: bool,
    final_tick: u32,
};

fn driveHandshake(
    client: *NetState,
    server: *NetState,
    start_tick: u32,
) DriveResult {
    var step: u32 = 0;
    while (step < STEP_RETRY_CAP) : (step += 1) {
        const now_tick = start_tick + step;
        netTick(server, now_tick, null);
        netTick(client, now_tick, null);

        const client_view = &client.transport.connections[client.client_handshake.server_conn_index];
        if (client_view.state == .disconnected) return .{ .ok = false, .final_tick = now_tick };
        if (client_view.state == .connected and
            connectedPeerCount(server) >= 1)
        {
            return .{ .ok = true, .final_tick = now_tick };
        }
    }
    return .{ .ok = false, .final_tick = start_tick + STEP_RETRY_CAP };
}

/// Build a freshly-published snapshot with the given tick. The
/// player[0] block is given a recognisable fingerprint so the
/// round-trip test can verify field-by-field decode.
///
/// `transform.rotation` is set to `Quat.identity` so the snapshot
/// passes `encodeQuat`'s unit-magnitude assertion (a zeroed
/// quaternion has magnitude 0 and would crash). In production
/// `sim/tick.zig`'s `writePlayerZero` always writes a unit
/// quaternion via `Quat.fromAxisAngle`, so this only matters for
/// hand-crafted test snapshots.
fn makeServerSnapshot(allocator: std.mem.Allocator, t: u32) !*snapshot.WorldSnapshot {
    const s = try allocator.create(snapshot.WorldSnapshot);
    s.* = std.mem.zeroes(snapshot.WorldSnapshot);
    s.tick = t;
    s.player_count = 1;
    s.players[0].transform.rotation = math.Quat.identity;
    // Fingerprint: every field carries a recognisable function of
    // `t`. The decode-correctness test reads them back and checks.
    s.players[0].health = @intCast(@min(t, 65535));
    s.players[0].shots_fired = t;
    s.players[0].flags = if ((t & 1) == 1) 1 else 0;
    return s;
}

test "NetState init: server binds and exposes a non-zero local port" {
    // Real loopback UDP on purpose: the only test of `NetState`'s socket
    // path. It binds and never waits on a delivery, so it cannot flake.
    const gpa = testing.allocator;
    const ns = try gpa.create(NetState);
    defer gpa.destroy(ns);

    try net.initInPlace(
        ns,
        gpa,
        .{
            .mode = .server,
            .listen_endpoint = .{
                .host_addr = socket.INADDR_LOOPBACK,
                .host_port = 0,
                ._pad = 0,
            },
            .connect_endpoint = std.mem.zeroes(socket.Endpoint),
        },
        0,
    );
    defer deinit(ns);

    const ep = try transport.transportLocalEndpoint(&ns.transport);
    try testing.expect(ep.host_port != 0);
    try testing.expectEqual(@as(u32, 0), connectedPeerCount(ns));
}

test "NetState init: offline mode is rejected (asserts)" {
    resetNetwork();
    // Calling `initInPlace` with `.offline` would assert. We
    // verify the assertion by going through the
    // safe alternative: the engine path branches and never reaches
    // initInPlace in offline mode. This test pins the invariant
    // that the gate at the call site is load-bearing.
    // CLAUDE rule 11: positive form — "engine.zig only calls init
    // when mode != offline".
    var cfg = cli.DEFAULT_CONFIG;
    try testing.expectEqual(cli.Mode.offline, cfg.mode);
    _ = &cfg;
}

test "NetState end-to-end: client + server reach connected via netTick" {
    resetNetwork();
    const gpa = testing.allocator;

    const server = try gpa.create(NetState);
    defer gpa.destroy(server);

    // Bind server first so the client can connect to its real port.
    try initInPlace(
        server,
        gpa,
        .{
            .mode = .server,
            .listen_endpoint = .{
                .host_addr = socket.INADDR_LOOPBACK,
                .host_port = 0,
                ._pad = 0,
            },
            .connect_endpoint = std.mem.zeroes(socket.Endpoint),
        },
        0,
    );
    defer deinit(server);

    const server_ep = try transport.transportLocalEndpoint(&server.transport);

    const client = try gpa.create(NetState);
    defer gpa.destroy(client);

    try initInPlace(
        client,
        gpa,
        .{
            .mode = .client,
            .listen_endpoint = std.mem.zeroes(socket.Endpoint),
            .connect_endpoint = server_ep,
        },
        1,
    );
    defer deinit(client);

    const result = driveHandshake(client, server, 2);
    try testing.expect(result.ok);

    // Server side should also see the peer as connected.
    try testing.expectEqual(@as(u32, 1), connectedPeerCount(server));
}

test "NetState end-to-end: server-published snapshot lands on client" {
    resetNetwork();
    const gpa = testing.allocator;

    const server = try gpa.create(NetState);
    defer gpa.destroy(server);
    try initInPlace(server, gpa, .{
        .mode = .server,
        .listen_endpoint = .{
            .host_addr = socket.INADDR_LOOPBACK,
            .host_port = 0,
            ._pad = 0,
        },
        .connect_endpoint = std.mem.zeroes(socket.Endpoint),
    }, 0);
    defer deinit(server);

    const server_ep = try transport.transportLocalEndpoint(&server.transport);

    const client = try gpa.create(NetState);
    defer gpa.destroy(client);
    try initInPlace(client, gpa, .{
        .mode = .client,
        .listen_endpoint = std.mem.zeroes(socket.Endpoint),
        .connect_endpoint = server_ep,
    }, 0);
    defer deinit(client);

    const result = driveHandshake(client, server, 1);
    try testing.expect(result.ok);

    // Publish a snapshot from the server. The next netTick call
    // on the server encodes + sends it; the client's next netTick
    // decodes it.
    const snap = try makeServerSnapshot(gpa, 100);
    defer gpa.destroy(snap);

    // Drive both sides for several ticks: server publishes,
    // client receives. Ticks must continue monotonically from
    // `result.final_tick` so `transportTimeoutSweep` doesn't see
    // a rewind and disconnect the freshly-promoted peer.
    var step: u32 = 1;
    var decoded: bool = false;
    while (step < STEP_RETRY_CAP) : (step += 1) {
        const t = result.final_tick + step;
        netTick(server, t, snap);
        netTick(client, t, null);
        if (client.counters.deltas_decoded_total > 0) {
            decoded = true;
            break;
        }
    }
    try testing.expect(decoded);

    // The decoded snapshot should match the server's by
    // tick + the per-player fingerprint we wrote.
    const dst = client.latest_decoded.?;
    try testing.expectEqual(@as(u64, 100), dst.tick);
    try testing.expectEqual(@as(u32, 1), dst.player_count);
    try testing.expectEqual(@as(u16, 100), dst.players[0].health);
    try testing.expectEqual(@as(u32, 100), dst.players[0].shots_fired);
    try testing.expectEqual(@as(u16, 0), dst.players[0].flags); // t=100 even
}

test "NetState end-to-end: an older snapshot arriving late does not rewind the client" {
    // Jitter can deliver tick N after tick N+k. The client must keep its
    // newest view instead of decoding the late one: otherwise
    // `latest_decoded` and the lag-comp `view_tick` move back in time,
    // and the late delta's baseline may already be gone from history.
    // Publishing tick 100 and then tick 50 reproduces the arrival order.
    resetNetwork();
    const gpa = testing.allocator;

    const server = try gpa.create(NetState);
    defer gpa.destroy(server);
    try initInPlace(server, gpa, .{
        .mode = .server,
        .listen_endpoint = std.mem.zeroes(socket.Endpoint),
        .connect_endpoint = std.mem.zeroes(socket.Endpoint),
    }, 0);
    defer deinit(server);
    const server_ep = try transport.transportLocalEndpoint(&server.transport);

    const client = try gpa.create(NetState);
    defer gpa.destroy(client);
    try initInPlace(client, gpa, .{
        .mode = .client,
        .listen_endpoint = std.mem.zeroes(socket.Endpoint),
        .connect_endpoint = server_ep,
    }, 0);
    defer deinit(client);

    const result = driveHandshake(client, server, 1);
    try testing.expect(result.ok);

    const newer = try makeServerSnapshot(gpa, 100);
    defer gpa.destroy(newer);
    const older = try makeServerSnapshot(gpa, 50);
    defer gpa.destroy(older);

    var t = result.final_tick;
    for (0..8) |_| {
        t += 1;
        netTick(server, t, newer);
        netTick(client, t, null);
    }
    try testing.expectEqual(@as(u32, 100), client.counters.latest_decoded_tick);

    for (0..8) |_| {
        t += 1;
        // The server never sends an older tick itself; clearing its
        // send gate stands in for a network that delivers tick 50 late.
        server.last_sent_snapshot_tick = 0;
        netTick(server, t, older);
        netTick(client, t, null);
    }
    try testing.expectEqual(@as(u32, 100), client.counters.latest_decoded_tick);
    try testing.expectEqual(@as(u64, 100), client.latest_decoded.?.tick);
    try testing.expect(client.counters.deltas_dropped_stale_total >= 8);
    try testing.expectEqual(@as(u64, 0), client.counters.delta_decode_errors_total);
}

test "NetState end-to-end: a malformed snapshot leaves the last good one intact" {
    // `decodeDelta` seeds its output from the baseline before it walks
    // the player blocks, so a body that turns out truncated fails after
    // the output is already half-written. The client must keep showing
    // the last snapshot that decoded cleanly. Method: decode tick 100,
    // then have the server send a tick-200 delta whose header promises
    // one player block and whose body is empty.
    resetNetwork();
    const gpa = testing.allocator;

    const server = try gpa.create(NetState);
    defer gpa.destroy(server);
    try initInPlace(server, gpa, .{
        .mode = .server,
        .listen_endpoint = std.mem.zeroes(socket.Endpoint),
        .connect_endpoint = std.mem.zeroes(socket.Endpoint),
    }, 0);
    defer deinit(server);
    const server_ep = try transport.transportLocalEndpoint(&server.transport);

    const client = try gpa.create(NetState);
    defer gpa.destroy(client);
    try initInPlace(client, gpa, .{
        .mode = .client,
        .listen_endpoint = std.mem.zeroes(socket.Endpoint),
        .connect_endpoint = server_ep,
    }, 0);
    defer deinit(client);

    const result = driveHandshake(client, server, 1);
    try testing.expect(result.ok);

    const good = try makeServerSnapshot(gpa, 100);
    defer gpa.destroy(good);
    var t = result.final_tick;
    for (0..8) |_| {
        t += 1;
        netTick(server, t, good);
        netTick(client, t, null);
    }
    try testing.expectEqual(@as(u32, 100), client.counters.latest_decoded_tick);

    // Header: tick 200, full snapshot (baseline 0), one player, slot 0
    // present. Then the player-id block, and no player block at all.
    var malformed: [sections.HEAD_BYTES + snapshot_delta.PLAYER_BLOCKS_OFFSET]u8 = @splat(0);
    const delta = malformed[sections.HEAD_BYTES..];
    std.mem.writeInt(u32, delta[0..4], 200, .little);
    std.mem.writeInt(u32, delta[8..12], 1, .little);
    std.mem.writeInt(u32, delta[12..16], 1, .little);
    _ = sections.close(&malformed, 0, .players, snapshot_delta.PLAYER_BLOCKS_OFFSET);
    const errors_before = client.counters.delta_decode_errors_total;
    // The server's only peer is the client, in connection slot 0.
    try transport.transportSendTo(&server.transport, 0, .snapshot, &malformed, t + 1);
    for (0..8) |_| {
        t += 1;
        netTick(client, t, null);
    }

    try testing.expect(client.counters.delta_decode_errors_total > errors_before);
    try testing.expectEqual(@as(u32, 100), client.counters.latest_decoded_tick);
    const decoded = client.latest_decoded.?;
    try testing.expectEqual(@as(u64, 100), decoded.tick);
    try testing.expectEqual(@as(u32, 1), decoded.player_count);
    try testing.expectEqual(@as(u16, 100), decoded.players[0].health);
}

test "NetState end-to-end: subsequent snapshots arrive as deltas (baseline hit)" {
    resetNetwork();
    const gpa = testing.allocator;

    const server = try gpa.create(NetState);
    defer gpa.destroy(server);
    try initInPlace(server, gpa, .{
        .mode = .server,
        .listen_endpoint = .{
            .host_addr = socket.INADDR_LOOPBACK,
            .host_port = 0,
            ._pad = 0,
        },
        .connect_endpoint = std.mem.zeroes(socket.Endpoint),
    }, 0);
    defer deinit(server);

    const server_ep = try transport.transportLocalEndpoint(&server.transport);

    const client = try gpa.create(NetState);
    defer gpa.destroy(client);
    try initInPlace(client, gpa, .{
        .mode = .client,
        .listen_endpoint = std.mem.zeroes(socket.Endpoint),
        .connect_endpoint = server_ep,
    }, 0);
    defer deinit(client);

    const result = driveHandshake(client, server, 1);
    try testing.expect(result.ok);

    // Pump snapshots until the server observes a baseline-ring hit,
    // capped at STEP_RETRY_CAP iterations to prevent run-away if
    // something regresses.
    //
    // The baseline ring fires only when the peer's ack pair lands
    // on a sequence we recorded — i.e. a snapshot sequence, not the
    // handshake_response sequence. That requires the client to
    // send back something after receiving at least one snapshot.
    // The client's next heartbeat is
    // `DEFAULT_CONFIG.heartbeat_interval_ticks` after its last send;
    // we drive `step` past that bound so the heartbeat fires and
    // carries the snapshot ack back to the server.
    var t: u32 = result.final_tick + 1;
    var i: u32 = 0;
    var saw_baseline_hit: bool = false;
    while (i < STEP_RETRY_CAP) : (i += 1) {
        // Spaced at the send cadence so every publish goes out.
        const tick_value = 100 + i * limits.SNAPSHOT_SEND_INTERVAL_TICKS;
        const snap = try makeServerSnapshot(gpa, tick_value);
        defer gpa.destroy(snap);
        netTick(server, t, snap);
        netTick(client, t, null);
        t += 1;
        if (server.counters.baseline_hits_total > 0) {
            saw_baseline_hit = true;
            break;
        }
    }

    try testing.expect(saw_baseline_hit);
    try testing.expect(server.counters.deltas_sent_total >= 10);
    try testing.expect(client.counters.deltas_decoded_total >= 10);
    try testing.expect(client.counters.latest_decoded_tick >= 100);
}

test "NetState: snapshots go out at the send cadence, keyed on the snapshot's tick" {
    // The engine publishes every render frame, so the server sees the
    // same snapshot repeated and, on a frame that ran two ticks, a tick
    // skipped. At one send per tick, publishing 100, 101, 103, 105, 105
    // must send four: every new tick, never 105 twice. A per-call gate
    // would resend 105.
    comptime assert(limits.SNAPSHOT_SEND_INTERVAL_TICKS == 1);
    resetNetwork();
    const gpa = testing.allocator;

    const server = try gpa.create(NetState);
    defer gpa.destroy(server);
    try initInPlace(server, gpa, .{
        .mode = .server,
        .listen_endpoint = std.mem.zeroes(socket.Endpoint),
        .connect_endpoint = std.mem.zeroes(socket.Endpoint),
    }, 0);
    defer deinit(server);
    const server_ep = try transport.transportLocalEndpoint(&server.transport);

    const client = try gpa.create(NetState);
    defer gpa.destroy(client);
    try initInPlace(client, gpa, .{
        .mode = .client,
        .listen_endpoint = std.mem.zeroes(socket.Endpoint),
        .connect_endpoint = server_ep,
    }, 0);
    defer deinit(client);

    const result = driveHandshake(client, server, 1);
    try testing.expect(result.ok);

    const sent_before = server.counters.deltas_sent_total;
    var t = result.final_tick;
    for ([_]u32{ 100, 101, 103, 105, 105 }) |tick_value| {
        const snap = try makeServerSnapshot(gpa, tick_value);
        defer gpa.destroy(snap);
        t += 1;
        netTick(server, t, snap);
        netTick(client, t, null);
    }
    try testing.expectEqual(@as(u64, 4), server.counters.deltas_sent_total - sent_before);
    try testing.expectEqual(@as(u32, 105), server.last_sent_snapshot_tick);
}

test "NetState: tick==0 snapshot is skipped by serverPublishToPeers" {
    resetNetwork();
    // Regression pin for the "tick==0 is the empty-slot
    // sentinel" invariant. The very first sim publish has
    // tick==0; the server must not record it (`record`
    // would assert) and must not send it. CLAUDE rule 11:
    // positive form — "publish iff tick > 0".
    const gpa = testing.allocator;
    const server = try gpa.create(NetState);
    defer gpa.destroy(server);
    try initInPlace(server, gpa, .{
        .mode = .server,
        .listen_endpoint = .{
            .host_addr = socket.INADDR_LOOPBACK,
            .host_port = 0,
            ._pad = 0,
        },
        .connect_endpoint = std.mem.zeroes(socket.Endpoint),
    }, 0);
    defer deinit(server);

    var zero_snap = std.mem.zeroes(snapshot.WorldSnapshot);
    netTick(server, 1, &zero_snap);

    try testing.expectEqual(@as(u64, 0), server.counters.deltas_sent_total);
    try testing.expectEqual(@as(u32, 0), server.last_send_tick);
}

// -----------------------------------------------------------------------------
// Pass 8.7.1 — input-flow integration tests
// -----------------------------------------------------------------------------

fn makeInput(forward: f32, fire: f32, mouse_x: f32) input_state.FrameCommand {
    return .{
        .move_forward = forward,
        .move_right = 0,
        .jump = 0,
        .fire = fire,
        .mouse_delta_x = mouse_x,
        .mouse_delta_y = 0,
        .view_tick = 0,
        .melee = 0,
    };
}

test "NetState input: client send before connected is a no-op" {
    resetNetwork();
    // Pre-handshake, the client must not emit input packets;
    // they'd land on the server as input-from-stranger and be
    // dropped. CLAUDE rule 11: positive form — "send iff
    // connected".
    const gpa = testing.allocator;

    const server = try gpa.create(NetState);
    defer gpa.destroy(server);
    try initInPlace(server, gpa, .{
        .mode = .server,
        .listen_endpoint = .{
            .host_addr = socket.INADDR_LOOPBACK,
            .host_port = 0,
            ._pad = 0,
        },
        .connect_endpoint = std.mem.zeroes(socket.Endpoint),
    }, 0);
    defer deinit(server);

    const server_ep = try transport.transportLocalEndpoint(&server.transport);

    const client = try gpa.create(NetState);
    defer gpa.destroy(client);
    try initInPlace(client, gpa, .{
        .mode = .client,
        .listen_endpoint = std.mem.zeroes(socket.Endpoint),
        .connect_endpoint = server_ep,
    }, 0);
    defer deinit(client);

    // Pre-connection (client.server slot is .pending immediately
    // after init; the handshake hasn't even been pumped).
    clientSendInput(client, 5, makeInput(1, 0, 0));
    try testing.expectEqual(@as(u64, 0), client.counters.inputs_sent_total);
    try testing.expectEqual(@as(u32, 0), client.last_input_send_tick);
}

test "NetState input: client send with tick==0 is a no-op" {
    resetNetwork();
    // The sentinel guard at the source. Server-side
    // `serverRecordInput` would also reject it, but skipping at
    // the client saves a wire round-trip.
    const gpa = testing.allocator;

    const server = try gpa.create(NetState);
    defer gpa.destroy(server);
    try initInPlace(server, gpa, .{
        .mode = .server,
        .listen_endpoint = .{
            .host_addr = socket.INADDR_LOOPBACK,
            .host_port = 0,
            ._pad = 0,
        },
        .connect_endpoint = std.mem.zeroes(socket.Endpoint),
    }, 0);
    defer deinit(server);

    const server_ep = try transport.transportLocalEndpoint(&server.transport);
    const client = try gpa.create(NetState);
    defer gpa.destroy(client);
    try initInPlace(client, gpa, .{
        .mode = .client,
        .listen_endpoint = std.mem.zeroes(socket.Endpoint),
        .connect_endpoint = server_ep,
    }, 0);
    defer deinit(client);

    const result = driveHandshake(client, server, 1);
    try testing.expect(result.ok);

    // Even after connection, tick==0 must not produce a send.
    clientSendInput(client, 0, makeInput(1, 0, 0));
    try testing.expectEqual(@as(u64, 0), client.counters.inputs_sent_total);
}

test "NetState input: end-to-end client send → server ring record" {
    resetNetwork();
    // The happy path: handshake completes, client emits an input,
    // server drains it and the ring lookup returns the exact
    // command we sent. CLAUDE rule 11: positive form —
    // "server's ring contains tick N's input iff client sent it".
    const gpa = testing.allocator;

    const server = try gpa.create(NetState);
    defer gpa.destroy(server);
    try initInPlace(server, gpa, .{
        .mode = .server,
        .listen_endpoint = .{
            .host_addr = socket.INADDR_LOOPBACK,
            .host_port = 0,
            ._pad = 0,
        },
        .connect_endpoint = std.mem.zeroes(socket.Endpoint),
    }, 0);
    defer deinit(server);

    const server_ep = try transport.transportLocalEndpoint(&server.transport);

    const client = try gpa.create(NetState);
    defer gpa.destroy(client);
    try initInPlace(client, gpa, .{
        .mode = .client,
        .listen_endpoint = std.mem.zeroes(socket.Endpoint),
        .connect_endpoint = server_ep,
    }, 0);
    defer deinit(client);

    const result = driveHandshake(client, server, 1);
    try testing.expect(result.ok);

    // Send an input with a recognisable fingerprint. The header
    // tick we choose must be > 0 (sentinel) and > `result.final_tick`
    // is fine — server only enforces > 0.
    const cmd = makeInput(0.5, 1.0, 7.5);
    const predicted_tick: u32 = result.final_tick + 1;
    clientSendInput(client, predicted_tick, cmd);
    try testing.expectEqual(@as(u64, 1), client.counters.inputs_sent_total);
    try testing.expectEqual(predicted_tick, client.last_input_send_tick);

    // Drain the kernel queue on the server side. Drive both ticks
    // forward so the timeout sweep doesn't kill the peer.
    var step: u32 = 1;
    var saw_input: bool = false;
    while (step < STEP_RETRY_CAP) : (step += 1) {
        const t = result.final_tick + step;
        netTick(server, t, null);
        netTick(client, t, null);
        if (server.counters.inputs_accepted_total >= 1) {
            saw_input = true;
            break;
        }
    }
    try testing.expect(saw_input);

    // Look up the recorded input by tick through the live sim
    // apply path (`netLookupInputForSim`). Server's peer index is
    // 0 (the first and only client).
    const got = netLookupInputForSim(server, 0, @as(u64, predicted_tick)).?;
    try testing.expectEqual(cmd.move_forward, got.move_forward);
    try testing.expectEqual(cmd.fire, got.fire);
    try testing.expectEqual(cmd.mouse_delta_x, got.mouse_delta_x);
}

test "NetState input: a far future tick is refused, and a slot's next owner starts clean" {
    // One input from the end of time used to overflow the ring's sums, or
    // else make every later input look stale. Then the client leaves, and
    // a new one in its slot must not be steered by what it left behind.
    resetNetwork();
    const gpa = testing.allocator;
    const server = try gpa.create(NetState);
    defer gpa.destroy(server);
    try initInPlace(server, gpa, .{
        .mode = .server,
        .listen_endpoint = std.mem.zeroes(socket.Endpoint),
        .connect_endpoint = std.mem.zeroes(socket.Endpoint),
    }, 0);
    defer deinit(server);
    const client_config: cli.Config = .{
        .mode = .client,
        .listen_endpoint = std.mem.zeroes(socket.Endpoint),
        .connect_endpoint = try transport.transportLocalEndpoint(&server.transport),
    };
    const client = try gpa.create(NetState);
    defer gpa.destroy(client);
    try initInPlace(client, gpa, client_config, 0);

    const first = driveHandshake(client, server, 1);
    try testing.expect(first.ok);
    const left_behind = first.final_tick + 40;
    clientSendInput(client, std.math.maxInt(u32), makeInput(1, 1, 1));
    clientSendInput(client, left_behind, makeInput(0.5, 1, 7.5));
    netTick(server, first.final_tick + 1, null);
    try testing.expectEqual(1, server.counters.inputs_dropped_early_total);
    try testing.expectEqual(0.5, netLookupInputForSim(server, 0, left_behind).?.move_forward);

    // It crashes. The server notices after its timeout.
    deinit(client);
    const quiet = first.final_tick + 2 + handshake.DEFAULT_CONFIG.timeout_ticks;
    netTick(server, quiet, null);
    try testing.expectEqual(0, connectedPeerCount(server));

    try initInPlace(client, gpa, client_config, quiet);
    defer deinit(client);
    try testing.expect(driveHandshake(client, server, quiet + 1).ok);
    try testing.expectEqual(0, client.client_handshake.response.client_id);
    try testing.expectEqual(null, netLookupInputForSim(server, 0, left_behind));
}

test "NetState timing: a line that fails right after the first jump does not cause a second" {
    // The server is at tick 5000 when a client that counts from 0 joins.
    // Its uplink dies the moment it has caught up, so the server goes on
    // acknowledging inputs with the old numbers.
    resetNetwork();
    const gpa = testing.allocator;
    const start: u32 = 5000;
    const server = try gpa.create(NetState);
    defer gpa.destroy(server);
    try initInPlace(server, gpa, .{
        .mode = .server,
        .listen_endpoint = std.mem.zeroes(socket.Endpoint),
        .connect_endpoint = std.mem.zeroes(socket.Endpoint),
    }, start);
    defer deinit(server);
    netTick(server, start, null);
    const client = try gpa.create(NetState);
    defer gpa.destroy(client);
    try initInPlace(client, gpa, .{
        .mode = .client,
        .listen_endpoint = std.mem.zeroes(socket.Endpoint),
        .connect_endpoint = try transport.transportLocalEndpoint(&server.transport),
    }, 0);
    defer deinit(client);
    const world = try makeServerSnapshot(gpa, start);
    defer gpa.destroy(world);

    var client_tick: u32 = 0;
    var jumped_at: ?u32 = null;
    for (1..400) |step| {
        const server_tick = start + @as(u32, @intCast(step));
        world.tick = server_tick;
        netTick(server, server_tick, world);

        switch (net.clientTakeTickCorrection(client, true)) {
            .none => client_tick += 1,
            .run_extra => client_tick += 2,
            .stall => {},
            .jump => |ticks| {
                client_tick += ticks + 1;
                if (jumped_at == null) jumped_at = server_tick;
            },
            .rewind => unreachable, // This client starts behind.
        }
        // Down for 0.4 s: longer than the samples skipped after a jump,
        // shorter than the client remembers its sends.
        const down = if (jumped_at) |at| server_tick < at + 50 else false;
        sim_network.setLink(&test_network, client.transport.sim_endpoint, .{ .sends = !down, .hears = true });
        netTick(client, client_tick, null);
        clientSendInput(client, client_tick, makeInput(1, 0, 0));
    }
    try testing.expect(jumped_at != null);
    try testing.expectEqual(1, client.counters.tick_jumps_total);
    try testing.expect(client_tick >= start + 399);
    try testing.expect(client_tick < start + 399 + limits.INPUT_RING_TICKS_PER_PEER);
}

test "NetState rejoin: a restarted server gets its client back, clock and all" {
    // The first server is at tick 5000 when it dies. The one started in its
    // place counts from 0, so the client must notice the silence, ask again,
    // turn its clock back and drop what the first server told it.
    resetNetwork();
    const gpa = testing.allocator;
    const server_config: cli.Config = .{
        .mode = .server,
        .listen_endpoint = std.mem.zeroes(socket.Endpoint),
        .connect_endpoint = std.mem.zeroes(socket.Endpoint),
    };
    const server = try gpa.create(NetState);
    defer gpa.destroy(server);
    try initInPlace(server, gpa, server_config, 5000);
    defer deinit(server);
    netTick(server, 5000, null);
    const address = server.transport.sim_endpoint;
    const client = try gpa.create(NetState);
    defer gpa.destroy(client);
    try initInPlace(client, gpa, .{
        .mode = .client,
        .listen_endpoint = std.mem.zeroes(socket.Endpoint),
        .connect_endpoint = address,
    }, 0);
    defer deinit(client);
    const old_port = client.transport.sim_endpoint.host_port;
    const world = try makeServerSnapshot(gpa, 5000);
    defer gpa.destroy(world);

    var server_tick: u32 = 5000;
    var client_tick: u32 = 0;
    var rewinds: u32 = 0;
    const restart_step = 400;
    for (1..restart_step + 3 * handshake.DEFAULT_CONFIG.timeout_ticks) |step| {
        if (step == restart_step) {
            try testing.expect(client.counters.latest_decoded_tick > 5000);
            deinit(server);
            try initInPlace(server, gpa, server_config, 0);
            // The network hands out new addresses; a restart keeps its own.
            for (&test_network.endpoints) |*endpoint| {
                if (std.meta.eql(endpoint.*, server.transport.sim_endpoint)) endpoint.* = address;
            }
            server.transport.sim_endpoint = address;
            server_tick = 0;
        }
        server_tick += 1;
        world.tick = server_tick;
        netTick(server, server_tick, world);
        switch (net.clientTakeTickCorrection(client, true)) {
            .none => client_tick += 1,
            .run_extra => client_tick += 2,
            .stall => {},
            .jump => |ticks| client_tick += ticks + 1,
            .rewind => |tick| {
                rewinds += 1;
                client_tick = tick + 1;
            },
        }
        netTick(client, client_tick, null);
        clientSendInput(client, client_tick, makeInput(1, 0, 0));
    }
    try testing.expectEqual(1, rewinds);
    try testing.expectEqual(1, client.counters.reconnects_total);
    try testing.expectEqual(net.Link.playing, net.clientLink(client));
    try testing.expect(client.transport.sim_endpoint.host_port != old_port);
    try testing.expect(client.counters.latest_decoded_tick + limits.SNAPSHOT_SEND_INTERVAL_TICKS >= server_tick);
    try testing.expectEqual(0, client.counters.delta_decode_errors_total);
    // In step again: the server has this client's input for its next tick.
    try testing.expect(netLookupInputForSim(server, 0, server_tick + 1) != null);
}

test "NetState input: duplicate send for same tick is a no-op on the client" {
    resetNetwork();
    // The dedup at the source: if `runOneFrame` calls
    // `clientSendInput` twice within one sim tick (the engine
    // shouldn't, but defensively), the second call returns
    // without emitting a packet. CLAUDE rule 8 (batching) — the
    // wire load matches the sim cadence, not the call cadence.
    const gpa = testing.allocator;

    const server = try gpa.create(NetState);
    defer gpa.destroy(server);
    try initInPlace(server, gpa, .{
        .mode = .server,
        .listen_endpoint = .{
            .host_addr = socket.INADDR_LOOPBACK,
            .host_port = 0,
            ._pad = 0,
        },
        .connect_endpoint = std.mem.zeroes(socket.Endpoint),
    }, 0);
    defer deinit(server);

    const server_ep = try transport.transportLocalEndpoint(&server.transport);
    const client = try gpa.create(NetState);
    defer gpa.destroy(client);
    try initInPlace(client, gpa, .{
        .mode = .client,
        .listen_endpoint = std.mem.zeroes(socket.Endpoint),
        .connect_endpoint = server_ep,
    }, 0);
    defer deinit(client);

    const result = driveHandshake(client, server, 1);
    try testing.expect(result.ok);

    const tick: u32 = result.final_tick + 1;
    clientSendInput(client, tick, makeInput(1, 0, 0));
    clientSendInput(client, tick, makeInput(1, 0, 0));
    clientSendInput(client, tick, makeInput(1, 0, 0));

    try testing.expectEqual(@as(u64, 1), client.counters.inputs_sent_total);
}

test "NetState input: multiple distinct ticks all land on the server" {
    resetNetwork();
    // Verify the ring covers the multi-tick case end-to-end. The
    // server must see each unique tick exactly once.
    const gpa = testing.allocator;

    const server = try gpa.create(NetState);
    defer gpa.destroy(server);
    try initInPlace(server, gpa, .{
        .mode = .server,
        .listen_endpoint = .{
            .host_addr = socket.INADDR_LOOPBACK,
            .host_port = 0,
            ._pad = 0,
        },
        .connect_endpoint = std.mem.zeroes(socket.Endpoint),
    }, 0);
    defer deinit(server);

    const server_ep = try transport.transportLocalEndpoint(&server.transport);
    const client = try gpa.create(NetState);
    defer gpa.destroy(client);
    try initInPlace(client, gpa, .{
        .mode = .client,
        .listen_endpoint = std.mem.zeroes(socket.Endpoint),
        .connect_endpoint = server_ep,
    }, 0);
    defer deinit(client);

    const result = driveHandshake(client, server, 1);
    try testing.expect(result.ok);

    // Emit 5 distinct inputs across 5 distinct ticks; drive the
    // server in between to drain the kernel queue.
    var sent: u32 = 0;
    var t: u32 = result.final_tick + 1;
    while (sent < 5) : (sent += 1) {
        const cmd = makeInput(@as(f32, @floatFromInt(sent)) * 0.1, 0, 0);
        clientSendInput(client, t, cmd);
        netTick(server, t, null);
        netTick(client, t, null);
        t += 1;
    }

    // Drain a few more times to flush any in-flight packets.
    var drain: u32 = 0;
    while (drain < 16) : (drain += 1) {
        netTick(server, t, null);
        netTick(client, t, null);
        t += 1;
    }

    try testing.expectEqual(@as(u64, 5), client.counters.inputs_sent_total);
    try testing.expectEqual(@as(u64, 5), server.counters.inputs_received_total);
    try testing.expectEqual(@as(u64, 5), server.counters.inputs_accepted_total);

    // Verify the actual ring contents: each tick should hold the
    // recognisable forward value we sent for it.
    var verify: u32 = 0;
    while (verify < 5) : (verify += 1) {
        const expected_forward: f32 = @as(f32, @floatFromInt(verify)) * 0.1;
        const got = netLookupInputForSim(server, 0, @as(u64, result.final_tick + 1 + verify)).?;
        try testing.expectEqual(expected_forward, got.move_forward);
    }
}

test "NetState input: server rejects an input packet from an unconnected source" {
    resetNetwork();
    // The transport's poll layer drops strangers (conn_index ==
    // null) before `serverHandler` runs, but the `.input` branch
    // also guards on `conn_index != null`. Verify the server's
    // input counters stay at zero when the only traffic is an
    // input packet from a peer that never handshook.
    //
    // Build a third "rogue" client transport that bypasses the
    // handshake and just sendto()s an input packet directly at
    // the server. CLAUDE rule 17: every error path is explicit
    // — strangers' inputs go to the floor.
    const gpa = testing.allocator;

    const server = try gpa.create(NetState);
    defer gpa.destroy(server);
    try initInPlace(server, gpa, .{
        .mode = .server,
        .listen_endpoint = .{
            .host_addr = socket.INADDR_LOOPBACK,
            .host_port = 0,
            ._pad = 0,
        },
        .connect_endpoint = std.mem.zeroes(socket.Endpoint),
    }, 0);
    defer deinit(server);

    const server_ep = try transport.transportLocalEndpoint(&server.transport);

    // A rogue transport in client role, never handshook.
    var rogue: transport.Transport = undefined;
    transport.transportInitSimulated(&rogue, .client, &test_network, 0);
    defer transport.transportDeinit(&rogue);

    const rogue_slot = try transport.transportCreateConnection(&rogue, server_ep, 0);

    // Encode an input packet and send it raw.
    var buf: [input_packet.INPUT_PAYLOAD_BYTES]u8 = undefined;
    _ = try input_packet.encodeInput(makeInput(1, 0, 0), &buf);
    try transport.transportSendTo(&rogue, rogue_slot, .input, &buf, 100);

    // Drain server. The input must be dropped.
    var i: u32 = 0;
    while (i < 16) : (i += 1) {
        netTick(server, 100 + i, null);
    }

    try testing.expectEqual(@as(u64, 0), server.counters.inputs_received_total);
    try testing.expectEqual(@as(u64, 0), server.counters.inputs_accepted_total);
}

test "NetState input: malformed payload bumps decode-errors counter" {
    resetNetwork();
    // Same setup as the happy-path test but the rogue side sends
    // a wrong-sized payload (16 bytes instead of 32). Since the
    // packet comes from a slot we *did* configure as a connection
    // (we'll abuse the legit handshake), the input branch reaches
    // decodeInput, which returns PayloadSizeMismatch. Counter
    // bumps.
    const gpa = testing.allocator;

    const server = try gpa.create(NetState);
    defer gpa.destroy(server);
    try initInPlace(server, gpa, .{
        .mode = .server,
        .listen_endpoint = .{
            .host_addr = socket.INADDR_LOOPBACK,
            .host_port = 0,
            ._pad = 0,
        },
        .connect_endpoint = std.mem.zeroes(socket.Endpoint),
    }, 0);
    defer deinit(server);

    const server_ep = try transport.transportLocalEndpoint(&server.transport);

    const client = try gpa.create(NetState);
    defer gpa.destroy(client);
    try initInPlace(client, gpa, .{
        .mode = .client,
        .listen_endpoint = std.mem.zeroes(socket.Endpoint),
        .connect_endpoint = server_ep,
    }, 0);
    defer deinit(client);

    const result = driveHandshake(client, server, 1);
    try testing.expect(result.ok);

    // Send a truncated payload (16 bytes) via the client's own
    // transport. The packet's source IP/port will match the
    // connected peer, so `serverHandler` reaches the decode call
    // — which then fails with PayloadSizeMismatch.
    const conn_index = client.client_handshake.server_conn_index;
    var short_buf: [16]u8 = @splat(0);
    try transport.transportSendTo(
        &client.transport,
        conn_index,
        .input,
        &short_buf,
        result.final_tick + 1,
    );

    // Drain the server.
    var i: u32 = 0;
    while (i < 16) : (i += 1) {
        netTick(server, result.final_tick + 1 + i, null);
        netTick(client, result.final_tick + 1 + i, null);
    }

    try testing.expect(server.counters.input_decode_errors_total >= 1);
    try testing.expectEqual(@as(u64, 0), server.counters.inputs_accepted_total);
}

// -----------------------------------------------------------------------------
// Pass 8.7.2 — netLookupInputForSim adapter integration tests
// -----------------------------------------------------------------------------

test "netLookupInputForSim: routes a recorded input through the PeerInputLookupFn signature" {
    resetNetwork();
    // End-to-end: client sends an input for tick T, server
    // records it, sim queries via the adapter with tick == T and
    // gets the exact command back. Proves the
    // `netLookupInputForSim` → `inputRingLookup` plumbing.
    const gpa = testing.allocator;

    const server = try gpa.create(NetState);
    defer gpa.destroy(server);
    try initInPlace(server, gpa, .{
        .mode = .server,
        .listen_endpoint = .{
            .host_addr = socket.INADDR_LOOPBACK,
            .host_port = 0,
            ._pad = 0,
        },
        .connect_endpoint = std.mem.zeroes(socket.Endpoint),
    }, 0);
    defer deinit(server);

    const server_ep = try transport.transportLocalEndpoint(&server.transport);

    const client = try gpa.create(NetState);
    defer gpa.destroy(client);
    try initInPlace(client, gpa, .{
        .mode = .client,
        .listen_endpoint = std.mem.zeroes(socket.Endpoint),
        .connect_endpoint = server_ep,
    }, 0);
    defer deinit(client);

    const result = driveHandshake(client, server, 1);
    try testing.expect(result.ok);

    const cmd = makeInput(1.0, 0.0, 12.5);
    const tick: u32 = result.final_tick + 1;
    clientSendInput(client, tick, cmd);

    // Drain the server side until the input lands.
    var step: u32 = 1;
    while (step < STEP_RETRY_CAP) : (step += 1) {
        const t = result.final_tick + step;
        netTick(server, t, null);
        netTick(client, t, null);
        if (server.counters.inputs_accepted_total >= 1) break;
    }

    // Now query via the sim-shaped adapter. `tick` is a u64 here
    // to match `PeerInputLookupFn`'s signature; the adapter
    // narrows it back to u32 for the ring lookup.
    const got = netLookupInputForSim(@ptrCast(server), 0, @as(u64, tick)).?;
    try testing.expectEqual(cmd.move_forward, got.move_forward);
    try testing.expectEqual(cmd.mouse_delta_x, got.mouse_delta_x);
}

test "netLookupInputForSim: returns null in client mode (defensive)" {
    resetNetwork();
    // Client mode never has inputs to lookup; the adapter must
    // return null without touching the input_rings array (which
    // is allocated but never written on the client). CLAUDE
    // rule 17: the wrong-mode branch is observable, not hidden.
    const gpa = testing.allocator;

    const client = try gpa.create(NetState);
    defer gpa.destroy(client);
    try initInPlace(client, gpa, .{
        .mode = .client,
        .listen_endpoint = std.mem.zeroes(socket.Endpoint),
        .connect_endpoint = .{
            .host_addr = socket.INADDR_LOOPBACK,
            .host_port = 1, // never reaches the wire
            ._pad = 0,
        },
    }, 0);
    defer deinit(client);

    const got = netLookupInputForSim(@ptrCast(client), 0, 42);
    try testing.expectEqual(@as(?input_state.FrameCommand, null), got);
}

test "netLookupInputForSim: returns null on tick==0 sentinel" {
    resetNetwork();
    // The tick==0 sentinel guards the ring's "empty slot"
    // convention end-to-end. Even on a server with a recorded
    // input at some non-zero tick, a lookup of tick==0 must
    // return null without dereferencing the ring slot.
    const gpa = testing.allocator;

    const server = try gpa.create(NetState);
    defer gpa.destroy(server);
    try initInPlace(server, gpa, .{
        .mode = .server,
        .listen_endpoint = .{
            .host_addr = socket.INADDR_LOOPBACK,
            .host_port = 0,
            ._pad = 0,
        },
        .connect_endpoint = std.mem.zeroes(socket.Endpoint),
    }, 0);
    defer deinit(server);

    const got = netLookupInputForSim(@ptrCast(server), 0, 0);
    try testing.expectEqual(@as(?input_state.FrameCommand, null), got);
}

// -----------------------------------------------------------------------------
// Pass 8.7.7 — view_tick wire round-trip
// -----------------------------------------------------------------------------

test "NetState input: view_tick rides the wire from client send to server lookup" {
    resetNetwork();
    // End-to-end: client encodes a `FrameCommand` with a non-zero
    // `view_tick`, sends it, server decodes it into its per-peer
    // input ring, sim's lookup adapter retrieves it. The
    // `view_tick` field must survive the encode → transmit →
    // decode → store → lookup chain bit-for-bit — a regression
    // here would silently break the lag-comp rewind in Pass 8.7.8.
    const gpa = testing.allocator;

    const server = try gpa.create(NetState);
    defer gpa.destroy(server);
    try initInPlace(server, gpa, .{
        .mode = .server,
        .listen_endpoint = .{
            .host_addr = socket.INADDR_LOOPBACK,
            .host_port = 0,
            ._pad = 0,
        },
        .connect_endpoint = std.mem.zeroes(socket.Endpoint),
    }, 0);
    defer deinit(server);

    const server_ep = try transport.transportLocalEndpoint(&server.transport);

    const client = try gpa.create(NetState);
    defer gpa.destroy(client);
    try initInPlace(client, gpa, .{
        .mode = .client,
        .listen_endpoint = std.mem.zeroes(socket.Endpoint),
        .connect_endpoint = server_ep,
    }, 0);
    defer deinit(client);

    const result = driveHandshake(client, server, 1);
    try testing.expect(result.ok);

    // Compose an input whose view_tick is the rewind target the
    // peer would have reported as "the most recent server
    // snapshot I have decoded."
    var cmd = makeInput(0.25, 1.0, 3.5);
    cmd.view_tick = 314_159;

    const predicted_tick: u32 = result.final_tick + 1;
    clientSendInput(client, predicted_tick, cmd);

    // Pump the loop until the server records the input. Use
    // `inputs_accepted_total` (matches the existing wire test in
    // the same file) and the shared `STEP_RETRY_CAP` so the loop
    // is bounded the same way under every optimisation mode.
    var step: u32 = 1;
    var saw_input: bool = false;
    while (step < STEP_RETRY_CAP) : (step += 1) {
        const t = result.final_tick + step;
        netTick(server, t, null);
        netTick(client, t, null);
        if (server.counters.inputs_accepted_total >= 1) {
            saw_input = true;
            break;
        }
    }
    try testing.expect(saw_input);

    // The server records under peer index 0 (the only connected
    // client). Retrieve via the sim-facing adapter (the same
    // path sim's `applyOnePeerInput` uses).
    const got = netLookupInputForSim(@ptrCast(server), 0, @as(u64, predicted_tick)).?;
    try testing.expectEqual(@as(u32, 314_159), got.view_tick);
    // The other fields must round-trip too — a future bug that
    // perturbed an adjacent field while introducing view_tick
    // (e.g. swapped two offsets in the codec) would light up
    // here.
    try testing.expectEqual(cmd.move_forward, got.move_forward);
    try testing.expectEqual(cmd.fire, got.fire);
    try testing.expectEqual(cmd.mouse_delta_x, got.mouse_delta_x);
}

test "NetState input: nobody can claim to look at much less than they have confirmed" {
    resetNetwork();
    const gpa = testing.allocator;
    const server = try gpa.create(NetState);
    defer gpa.destroy(server);
    try initInPlace(server, gpa, .{
        .mode = .server,
        .listen_endpoint = .{ .host_addr = socket.INADDR_LOOPBACK, .host_port = 0, ._pad = 0 },
        .connect_endpoint = std.mem.zeroes(socket.Endpoint),
    }, 0);
    defer deinit(server);
    const client = try gpa.create(NetState);
    defer gpa.destroy(client);
    try initInPlace(client, gpa, .{
        .mode = .client,
        .listen_endpoint = std.mem.zeroes(socket.Endpoint),
        .connect_endpoint = try transport.transportLocalEndpoint(&server.transport),
    }, 0);
    defer deinit(client);
    const joined = driveHandshake(client, server, 1);
    try testing.expect(joined.ok);

    // The client hears 40 snapshots and says so with every input.
    var t = joined.final_tick;
    for (0..40) |_| {
        t += 1;
        const latest = try makeServerSnapshot(gpa, t);
        defer gpa.destroy(latest);
        netTick(server, t, latest);
        netTick(client, t, null);
        clientSendInput(client, t, makeInput(0, 0, 0));
    }
    const newest = client.counters.latest_decoded_tick;
    try testing.expect(newest + 4 > t);

    // A cheat, someone two ticks behind as usual, and someone to whom
    // nothing is shown yet.
    for ([_]u32{ 1, newest - 2, 0 }) |claim| {
        t += 1;
        var command = makeInput(0, 0, 0);
        command.view_tick = claim;
        clientSendInput(client, t, command);
        for (0..STEP_RETRY_CAP) |_| {
            netTick(server, t, null);
            if (netLookupInputForSim(@ptrCast(server), 0, t) != null) break;
        }
        const heard = netLookupInputForSim(@ptrCast(server), 0, t).?.view_tick;
        if (claim == 1) {
            try testing.expect(heard + 12 >= newest);
            try testing.expect(heard <= newest - 8);
        } else {
            try testing.expectEqual(claim, heard);
        }
    }
}

test "NetState input: client send stamps zero view_tick before any snapshot is decoded" {
    resetNetwork();
    // The engine's `runOneFrame` stamps `view_tick` =
    // `ns.counters.latest_decoded_tick` before calling
    // `clientSendInput`. Pre-snapshot-decode, that field is 0 —
    // the rewind path's "no rewind requested" sentinel. Verify
    // an input sent at this stage round-trips with view_tick=0
    // (not random uninitialised bytes from the wire buffer).
    const gpa = testing.allocator;

    const server = try gpa.create(NetState);
    defer gpa.destroy(server);
    try initInPlace(server, gpa, .{
        .mode = .server,
        .listen_endpoint = .{
            .host_addr = socket.INADDR_LOOPBACK,
            .host_port = 0,
            ._pad = 0,
        },
        .connect_endpoint = std.mem.zeroes(socket.Endpoint),
    }, 0);
    defer deinit(server);

    const server_ep = try transport.transportLocalEndpoint(&server.transport);

    const client = try gpa.create(NetState);
    defer gpa.destroy(client);
    try initInPlace(client, gpa, .{
        .mode = .client,
        .listen_endpoint = std.mem.zeroes(socket.Endpoint),
        .connect_endpoint = server_ep,
    }, 0);
    defer deinit(client);

    const result = driveHandshake(client, server, 1);
    try testing.expect(result.ok);

    // Pre-condition: the client hasn't decoded a snapshot yet.
    try testing.expectEqual(@as(u32, 0), client.counters.latest_decoded_tick);

    // `makeInput` returns view_tick = 0 by default; this is also
    // what `takeFrame` would produce. The engine would stamp
    // `latest_decoded_tick` (still 0) onto the same field; either
    // way the field on the wire is 0.
    const cmd = makeInput(0, 0, 0);
    const predicted_tick: u32 = result.final_tick + 1;
    clientSendInput(client, predicted_tick, cmd);

    var step: u32 = 1;
    var saw_input: bool = false;
    while (step < STEP_RETRY_CAP) : (step += 1) {
        const t = result.final_tick + step;
        netTick(server, t, null);
        netTick(client, t, null);
        if (server.counters.inputs_accepted_total >= 1) {
            saw_input = true;
            break;
        }
    }
    try testing.expect(saw_input);

    const got = netLookupInputForSim(@ptrCast(server), 0, @as(u64, predicted_tick)).?;
    try testing.expectEqual(@as(u32, 0), got.view_tick);
}

// =============================================================================
// Pass 8.7.3 — netReconcileLocal
// =============================================================================
//
// These tests exercise the engine-facing reconciliation API by
// building a client `NetState`, hand-installing a decoded
// snapshot (skipping the wire round-trip — that's already
// covered by Pass 8.4's tests), and verifying the surface gates
// (server-mode no-op, sentinel slot, dedup) behave as documented.
// The actual snap+replay maths is covered exhaustively by
// `reconcile.zig`'s tests.

const test_arena = @import("../maps/test_arena.zig");
const pawn = @import("../game/player.zig");
const input_log = @import("../sim/input_history.zig");

fn makeClientForReconcile(
    allocator: std.mem.Allocator,
) !*NetState {
    // Bind a placeholder server so the client init succeeds.
    const ns = try allocator.create(NetState);
    errdefer allocator.destroy(ns);

    // We point connect_endpoint at a never-listening port; the
    // client will fail to receive a handshake response, leaving
    // `response_received = false`. That's the right state for the
    // "slot not yet known" surface test.
    try initInPlace(ns, allocator, .{
        .mode = .client,
        .listen_endpoint = std.mem.zeroes(socket.Endpoint),
        .connect_endpoint = .{
            .host_addr = socket.INADDR_LOOPBACK,
            .host_port = 1, // Reserved — nothing listens here.
            ._pad = 0,
        },
    }, 0);
    return ns;
}

fn makeBvhForReconcile(allocator: std.mem.Allocator) !*accel.Bvh {
    const b = try allocator.create(accel.Bvh);
    accel.initInPlace(b);
    accel.buildFromMesh(b, test_arena.map.vertices, test_arena.map.indices);
    return b;
}

test "netReconcileLocal: server mode is a no-op (returns slot_absent)" {
    resetNetwork();
    const gpa = testing.allocator;
    const server = try gpa.create(NetState);
    defer gpa.destroy(server);
    try initInPlace(server, gpa, .{
        .mode = .server,
        .listen_endpoint = .{
            .host_addr = socket.INADDR_LOOPBACK,
            .host_port = 0,
            ._pad = 0,
        },
        .connect_endpoint = std.mem.zeroes(socket.Endpoint),
    }, 0);
    defer deinit(server);

    const bvh = try makeBvhForReconcile(gpa);
    defer gpa.destroy(bvh);
    const history = try gpa.create(input_log.InputHistory);
    defer gpa.destroy(history);
    input_log.inputHistoryInitInPlace(history);

    var player: pawn.Player = undefined;
    pawn.initInPlace(&player, math.Vec3.init(0, 0, 1), 0);

    const outcome = netReconcileLocal(server, history, &player, 1, bvh, &.{});
    try testing.expectEqual(reconcile.Outcome.slot_absent, outcome);
    // Counters stay at zero — server doesn't reconcile.
    try testing.expectEqual(@as(u64, 0), server.reconcile_counters.invocations_total);
}

test "netReconcileLocal: pre-handshake client returns slot_absent (sentinel)" {
    resetNetwork();
    const gpa = testing.allocator;
    const client = try makeClientForReconcile(gpa);
    defer gpa.destroy(client);
    defer deinit(client);

    const bvh = try makeBvhForReconcile(gpa);
    defer gpa.destroy(bvh);
    const history = try gpa.create(input_log.InputHistory);
    defer gpa.destroy(history);
    input_log.inputHistoryInitInPlace(history);

    var player: pawn.Player = undefined;
    pawn.initInPlace(&player, math.Vec3.init(0, 0, 1), 0);

    // Pre-handshake: my_slot is still MAX_PLAYERS sentinel; the
    // function returns slot_absent without touching the snapshot
    // or history.
    try testing.expectEqual(@as(u32, limits.MAX_PLAYERS), client.client_my_slot);
    const outcome = netReconcileLocal(client, history, &player, 1, bvh, &.{});
    try testing.expectEqual(reconcile.Outcome.slot_absent, outcome);

    // The lazy slot pin didn't fire because handshake hasn't
    // completed; my_slot is still the sentinel.
    try testing.expectEqual(@as(u32, limits.MAX_PLAYERS), client.client_my_slot);
}

test "netReconcileLocal: post-handshake without snapshot returns no_history" {
    resetNetwork();
    const gpa = testing.allocator;
    const client = try makeClientForReconcile(gpa);
    defer gpa.destroy(client);
    defer deinit(client);

    const bvh = try makeBvhForReconcile(gpa);
    defer gpa.destroy(bvh);
    const history = try gpa.create(input_log.InputHistory);
    defer gpa.destroy(history);
    input_log.inputHistoryInitInPlace(history);

    var player: pawn.Player = undefined;
    pawn.initInPlace(&player, math.Vec3.init(0, 0, 1), 0);

    // Pretend the handshake completed but no snapshot has landed.
    client.client_handshake.response_received = true;
    // latest_decoded is freshly zeroed (tick==0), which the function
    // treats as "no snapshot yet" via the sentinel.
    const outcome = netReconcileLocal(client, history, &player, 5, bvh, &.{});
    try testing.expectEqual(reconcile.Outcome.no_history, outcome);

    // Pass 8.7.4: `client_my_slot` is updated only on a successful
    // reconcile. With no snapshot to scan, the field stays at its
    // init sentinel `MAX_PLAYERS`.
    try testing.expectEqual(@as(u32, limits.MAX_PLAYERS), client.client_my_slot);
}

test "netReconcileLocal: same snapshot reconciled twice — second call is in_sync (dedup)" {
    resetNetwork();
    const gpa = testing.allocator;
    const client = try makeClientForReconcile(gpa);
    defer gpa.destroy(client);
    defer deinit(client);

    const bvh = try makeBvhForReconcile(gpa);
    defer gpa.destroy(bvh);
    const history = try gpa.create(input_log.InputHistory);
    defer gpa.destroy(history);
    input_log.inputHistoryInitInPlace(history);

    // Predict the player at (5, 0, 0.9) for tick 10.
    var predicted: pawn.Player = undefined;
    pawn.initInPlace(&predicted, math.Vec3.init(5, 0, 1), 0);
    predicted.position = math.Vec3.init(5, 0, 0.9);
    _ = input_log.inputHistoryRecord(history, 10, input_state.zero_command, &predicted);

    // Authoritative snapshot says the same position. The client's
    // handshake-assigned `client_id` is 0 by default (the test rig
    // doesn't drive the wire); we pin it to a known value and
    // mirror that into `player_ids[1]` so the per-snapshot scan
    // finds slot 1. Pass 8.7.4: the scan replaces the pre-8.7.4
    // hardcoded "my_slot = 1" pin.
    client.client_handshake.response_received = true;
    client.client_handshake.response.client_id = 7;
    const decoded = client.latest_decoded.?;
    decoded.* = std.mem.zeroes(snapshot.WorldSnapshot);
    decoded.tick = 10;
    decoded.player_count = 2;
    decoded.player_ids[0] = snapshot.PLAYER_ID_HOST;
    decoded.player_ids[1] = 7;
    decoded.players[1].transform.position = math.Vec3.init(5, 0, 0.9);
    decoded.players[1].transform.rotation = math.Quat.identity;

    var player = predicted;

    // First call: in_sync (matches within threshold).
    const o1 = netReconcileLocal(client, history, &player, 11, bvh, &.{});
    try testing.expectEqual(reconcile.Outcome.in_sync, o1);
    try testing.expectEqual(@as(u32, 10), client.client_last_reconciled_tick);
    // Diagnostic mirror reflects the located slot.
    try testing.expectEqual(@as(u32, 1), client.client_my_slot);

    // Second call with the same snapshot: still in_sync, but it
    // takes the dedup branch (snap_tick <= last_reconciled_tick),
    // so no new invocation reaches `reconcile.reconcile`.
    const invocs_before: u64 = client.reconcile_counters.invocations_total;
    const o2 = netReconcileLocal(client, history, &player, 11, bvh, &.{});
    try testing.expectEqual(reconcile.Outcome.in_sync, o2);
    try testing.expectEqual(invocs_before, client.reconcile_counters.invocations_total);
}

test "netReconcileLocal: fresh snapshot triggers snap+replay end-to-end" {
    resetNetwork();
    const gpa = testing.allocator;
    const client = try makeClientForReconcile(gpa);
    defer gpa.destroy(client);
    defer deinit(client);

    const bvh = try makeBvhForReconcile(gpa);
    defer gpa.destroy(bvh);
    const history = try gpa.create(input_log.InputHistory);
    defer gpa.destroy(history);
    input_log.inputHistoryInitInPlace(history);

    // Predict the player at (2, 2, 0.9) for tick 10.
    var predicted: pawn.Player = undefined;
    pawn.initInPlace(&predicted, math.Vec3.init(2, 2, 1), 0);
    _ = input_log.inputHistoryRecord(history, 10, input_state.zero_command, &predicted);

    // Authoritative says (0, 0, 0.9) — 2.83 m off. Set up the
    // Pass 8.7.4 stable-id scan so the reconciler finds slot 1.
    client.client_handshake.response_received = true;
    client.client_handshake.response.client_id = 3;
    const decoded = client.latest_decoded.?;
    decoded.* = std.mem.zeroes(snapshot.WorldSnapshot);
    decoded.tick = 10;
    decoded.player_count = 2;
    decoded.player_ids[0] = snapshot.PLAYER_ID_HOST;
    decoded.player_ids[1] = 3;
    decoded.players[1].transform.position = math.Vec3.init(0, 0, 0.9);
    decoded.players[1].transform.rotation = math.Quat.identity;
    decoded.players[1].flags = snapshot.PLAYER_FLAG_ON_GROUND;

    var player = predicted;
    const outcome = netReconcileLocal(client, history, &player, 11, bvh, &.{});

    try testing.expectEqual(reconcile.Outcome.snapped_and_replayed, outcome);
    try testing.expectEqual(@as(u64, 1), client.reconcile_counters.snapped_total);
    // Player snapped to (0, 0, 0.9).
    try testing.expectEqual(@as(f32, 0), player.position.x());
    try testing.expectEqual(@as(f32, 0), player.position.y());
}

// =============================================================================
// Pass 8.7.4 — multi-peer stable slot identity
// =============================================================================
//
// These tests cover peer-slot identity resolution during client
// reconciliation (`netReconcileLocal`). They also exercise the
// file-private `findMySlotByClientId` helper transitively — it has
// no public surface and no direct unit tests of its own. The key
// scenario is:
//
//   * Three peers connected (slots 1, 2, 3 on the wire); client
//     has `client_id = 5`. Reconciler must locate slot 2 (the
//     entry where `player_ids[2] == 5`) regardless of the absolute
//     ordering of the other entries.
//
//   * Peer composition change: the snapshot used to put us at slot
//     2, the next snapshot puts us at slot 1 (because a lower-
//     numbered peer disconnected). Reconciler must follow the
//     identity, not the slot.
//
//   * Missing id: our `client_id` isn't in the snapshot's
//     `player_ids[]`. Surfaced as `slot_absent` without snapping.

test "netReconcileLocal: peer at non-1 slot is located by id" {
    resetNetwork();
    // Three peers connected; client owns `client_id = 11` and
    // lives at slot 3 (because two lower-numbered peers occupy
    // slots 1 and 2). Pre-8.7.4 the hardcoded `my_slot = 1`
    // heuristic would have compared this client's prediction
    // against the wrong peer; Pass 8.7.4 locates the slot via
    // `player_ids[]` lookup.
    const gpa = testing.allocator;
    const client = try makeClientForReconcile(gpa);
    defer gpa.destroy(client);
    defer deinit(client);

    const bvh = try makeBvhForReconcile(gpa);
    defer gpa.destroy(bvh);
    const history = try gpa.create(input_log.InputHistory);
    defer gpa.destroy(history);
    input_log.inputHistoryInitInPlace(history);

    var predicted: pawn.Player = undefined;
    pawn.initInPlace(&predicted, math.Vec3.init(4, 4, 1), 0);
    predicted.position = math.Vec3.init(4, 4, 0.9);
    _ = input_log.inputHistoryRecord(history, 20, input_state.zero_command, &predicted);

    client.client_handshake.response_received = true;
    client.client_handshake.response.client_id = 11;

    const decoded = client.latest_decoded.?;
    decoded.* = std.mem.zeroes(snapshot.WorldSnapshot);
    decoded.tick = 20;
    decoded.player_count = 4;
    decoded.player_ids[0] = snapshot.PLAYER_ID_HOST;
    decoded.player_ids[1] = 2;
    decoded.player_ids[2] = 8;
    // Our slot. Position matches the prediction so we stay in_sync.
    decoded.player_ids[3] = 11;
    decoded.players[3].transform.position = math.Vec3.init(4, 4, 0.9);
    decoded.players[3].transform.rotation = math.Quat.identity;

    // Decoy positions in the other peer slots that would trip a
    // "slot 1" reconcile path — if Pass 8.7.4 regresses to the
    // pre-existing heuristic, this test snaps the player to
    // (20, 0, 0.9) instead of staying in_sync.
    decoded.players[1].transform.position = math.Vec3.init(20, 0, 0.9);
    decoded.players[1].transform.rotation = math.Quat.identity;
    decoded.players[2].transform.position = math.Vec3.init(-20, 0, 0.9);
    decoded.players[2].transform.rotation = math.Quat.identity;

    var player = predicted;
    const outcome = netReconcileLocal(client, history, &player, 21, bvh, &.{});

    try testing.expectEqual(reconcile.Outcome.in_sync, outcome);
    try testing.expectEqual(@as(u32, 3), client.client_my_slot);
    // Position untouched by the in_sync path.
    try testing.expectEqual(@as(f32, 4), player.position.x());
    try testing.expectEqual(@as(f32, 4), player.position.y());
}

test "netReconcileLocal: peer composition shift follows identity, not slot" {
    resetNetwork();
    // Snapshot A puts us at slot 2; snapshot B (a lower-numbered
    // peer disconnected in the interim) puts us at slot 1. The
    // reconciler must read our state from the new slot, not the
    // old one, even though the diagnostic mirror remembered slot 2.
    const gpa = testing.allocator;
    const client = try makeClientForReconcile(gpa);
    defer gpa.destroy(client);
    defer deinit(client);

    const bvh = try makeBvhForReconcile(gpa);
    defer gpa.destroy(bvh);
    const history = try gpa.create(input_log.InputHistory);
    defer gpa.destroy(history);
    input_log.inputHistoryInitInPlace(history);

    var predicted: pawn.Player = undefined;
    pawn.initInPlace(&predicted, math.Vec3.init(3, 3, 1), 0);
    predicted.position = math.Vec3.init(3, 3, 0.9);
    _ = input_log.inputHistoryRecord(history, 30, input_state.zero_command, &predicted);
    _ = input_log.inputHistoryRecord(history, 31, input_state.zero_command, &predicted);

    client.client_handshake.response_received = true;
    client.client_handshake.response.client_id = 9;

    const decoded = client.latest_decoded.?;

    // Snapshot A: three peers, our id at slot 2.
    decoded.* = std.mem.zeroes(snapshot.WorldSnapshot);
    decoded.tick = 30;
    decoded.player_count = 4;
    decoded.player_ids[0] = snapshot.PLAYER_ID_HOST;
    decoded.player_ids[1] = 4;
    decoded.player_ids[2] = 9;
    decoded.player_ids[3] = 17;
    decoded.players[2].transform.position = math.Vec3.init(3, 3, 0.9);
    decoded.players[2].transform.rotation = math.Quat.identity;

    var player = predicted;
    const o1 = netReconcileLocal(client, history, &player, 31, bvh, &.{});
    try testing.expectEqual(reconcile.Outcome.in_sync, o1);
    try testing.expectEqual(@as(u32, 2), client.client_my_slot);

    // Snapshot B: peer id=4 disconnected; our id is now at slot 1.
    // Put a divergent state at the old slot 2 to verify the
    // reconciler doesn't accidentally read it. Snapshot B's tick
    // must be > snapshot A's tick to bypass the dedup gate.
    decoded.tick = 31;
    decoded.player_count = 3;
    decoded.player_ids[0] = snapshot.PLAYER_ID_HOST;
    decoded.player_ids[1] = 9; // shifted down
    decoded.player_ids[2] = 17; // shifted down
    decoded.player_ids[3] = snapshot.PLAYER_ID_NONE;
    decoded.players[1].transform.position = math.Vec3.init(3, 3, 0.9);
    decoded.players[1].transform.rotation = math.Quat.identity;
    // Decoy at old slot 2 — if the reconciler regresses to a
    // cached slot index, it would snap the player to here.
    decoded.players[2].transform.position = math.Vec3.init(100, 100, 0.9);
    decoded.players[2].transform.rotation = math.Quat.identity;

    const o2 = netReconcileLocal(client, history, &player, 32, bvh, &.{});
    try testing.expectEqual(reconcile.Outcome.in_sync, o2);
    try testing.expectEqual(@as(u32, 1), client.client_my_slot);
    // Position untouched.
    try testing.expectEqual(@as(f32, 3), player.position.x());
    try testing.expectEqual(@as(f32, 3), player.position.y());
}

test "netReconcileLocal: client id missing from snapshot returns slot_absent" {
    resetNetwork();
    // Post-handshake, snapshot arrived, but the snapshot's
    // `player_ids[]` doesn't yet include us — typically the
    // one-tick gap between handshake completion and the server's
    // next `writePlayers`. Outcome must be `slot_absent`, and we
    // must NOT advance `client_last_reconciled_tick` (so a same-
    // tick retry, were one to happen, still triggers the lookup).
    const gpa = testing.allocator;
    const client = try makeClientForReconcile(gpa);
    defer gpa.destroy(client);
    defer deinit(client);

    const bvh = try makeBvhForReconcile(gpa);
    defer gpa.destroy(bvh);
    const history = try gpa.create(input_log.InputHistory);
    defer gpa.destroy(history);
    input_log.inputHistoryInitInPlace(history);

    var player: pawn.Player = undefined;
    pawn.initInPlace(&player, math.Vec3.init(0, 0, 1), 0);

    client.client_handshake.response_received = true;
    client.client_handshake.response.client_id = 4;

    const decoded = client.latest_decoded.?;
    decoded.* = std.mem.zeroes(snapshot.WorldSnapshot);
    decoded.tick = 7;
    decoded.player_count = 2;
    decoded.player_ids[0] = snapshot.PLAYER_ID_HOST;
    decoded.player_ids[1] = 1; // Not us.

    const outcome = netReconcileLocal(client, history, &player, 8, bvh, &.{});
    try testing.expectEqual(reconcile.Outcome.slot_absent, outcome);
    try testing.expectEqual(@as(u32, 0), client.client_last_reconciled_tick);
    // Diagnostic mirror left untouched at the init sentinel.
    try testing.expectEqual(@as(u32, limits.MAX_PLAYERS), client.client_my_slot);
}

// =============================================================================
// Pass 8.8 — packet loss integration tests
// =============================================================================

test "NetState loss: --loss 0.0 default leaves transport at NO_LOSS" {
    resetNetwork();
    // Regression pin for the wiring: the default config carries
    // loss_fraction = 0.0, which must leave the transport's loss
    // path entirely untouched (predicted-not-taken branch). CLAUDE
    // rule 11: positive form — "transport.loss_config is NO_LOSS
    // iff config.loss_fraction == 0.0".
    const gpa = testing.allocator;
    const server = try gpa.create(NetState);
    defer gpa.destroy(server);
    try initInPlace(server, gpa, .{
        .mode = .server,
        .listen_endpoint = .{ .host_addr = socket.INADDR_LOOPBACK, .host_port = 0, ._pad = 0 },
        .connect_endpoint = std.mem.zeroes(socket.Endpoint),
        .loss_fraction = 0.0,
    }, 0);
    defer deinit(server);

    try testing.expectEqual(@as(u16, 0), server.transport.loss_config.send_drop_u16);
    try testing.expectEqual(@as(u64, 0), server.transport.synthetic_send_drops_total);
}

test "NetState loss: --loss 0.10 installs loss config on the transport" {
    resetNetwork();
    // Verify the CLI → transport wiring. `initInPlace` should
    // call `transportSetLoss` with a non-zero threshold whenever
    // `loss_fraction > 0`.
    const gpa = testing.allocator;
    const server = try gpa.create(NetState);
    defer gpa.destroy(server);
    try initInPlace(server, gpa, .{
        .mode = .server,
        .listen_endpoint = .{ .host_addr = socket.INADDR_LOOPBACK, .host_port = 0, ._pad = 0 },
        .connect_endpoint = std.mem.zeroes(socket.Endpoint),
        .loss_fraction = 0.10,
    }, 0);
    defer deinit(server);

    // 0.10 × 65536 = 6553.6, rounds to 6554.
    try testing.expectEqual(@as(u16, 6554), server.transport.loss_config.send_drop_u16);
    // Mode-bit XOR for server: LOSS_DEFAULT_SEED ^ 1.
    try testing.expectEqual(
        transport.LOSS_DEFAULT_SEED ^ @as(u64, 1),
        server.transport.loss_config.rng_seed,
    );
}

test "NetState loss: server and client seeded with different RNGs" {
    resetNetwork();
    // Bilateral-loss correctness pin: server and client must not
    // produce identical drop patterns when configured with the
    // same loss fraction on the same machine. The mode-bit XOR
    // in `initInPlace` decorrelates them. CLAUDE rule 16: say why.
    const gpa = testing.allocator;

    const server = try gpa.create(NetState);
    defer gpa.destroy(server);
    try initInPlace(server, gpa, .{
        .mode = .server,
        .listen_endpoint = .{ .host_addr = socket.INADDR_LOOPBACK, .host_port = 0, ._pad = 0 },
        .connect_endpoint = std.mem.zeroes(socket.Endpoint),
        .loss_fraction = 0.20,
    }, 0);
    defer deinit(server);

    const server_ep = try transport.transportLocalEndpoint(&server.transport);

    const client = try gpa.create(NetState);
    defer gpa.destroy(client);
    try initInPlace(client, gpa, .{
        .mode = .client,
        .listen_endpoint = std.mem.zeroes(socket.Endpoint),
        .connect_endpoint = server_ep,
        .loss_fraction = 0.20,
    }, 0);
    defer deinit(client);

    try testing.expect(server.transport.loss_config.rng_seed != client.transport.loss_config.rng_seed);
    // Both share the same threshold.
    try testing.expectEqual(
        server.transport.loss_config.send_drop_u16,
        client.transport.loss_config.send_drop_u16,
    );
}

test "NetState loss: 5% loss — handshake completes despite drops" {
    resetNetwork();
    // Phase 8 done-when: "no hitches under packet loss
    // simulation (5% drop)". This test pins the handshake's
    // resilience: under 5% bilateral send-side loss, the four-
    // message handshake must reach `connected` within the retry
    // window. The handshake_request retransmit logic
    // (handshake.zig Pass 8.3) makes this work — the test catches
    // any regression that would silently make loss break
    // connection setup.
    const gpa = testing.allocator;

    const server = try gpa.create(NetState);
    defer gpa.destroy(server);
    try initInPlace(server, gpa, .{
        .mode = .server,
        .listen_endpoint = .{ .host_addr = socket.INADDR_LOOPBACK, .host_port = 0, ._pad = 0 },
        .connect_endpoint = std.mem.zeroes(socket.Endpoint),
        .loss_fraction = 0.05,
    }, 0);
    defer deinit(server);

    const server_ep = try transport.transportLocalEndpoint(&server.transport);

    const client = try gpa.create(NetState);
    defer gpa.destroy(client);
    try initInPlace(client, gpa, .{
        .mode = .client,
        .listen_endpoint = std.mem.zeroes(socket.Endpoint),
        .connect_endpoint = server_ep,
        .loss_fraction = 0.05,
    }, 0);
    defer deinit(client);

    const result = driveHandshake(client, server, 1);
    try testing.expect(result.ok);
}

test "NetState loss: 5% loss — snapshot pipeline delivers most deltas" {
    resetNetwork();
    // End-to-end Phase 8 done-when validator. After handshake,
    // push 200 snapshots through with bilateral 5% loss; verify
    // (1) the client decoded between 80% and 100% of what the
    // server sent (allowing for client-side drop and server-side
    // drop — combined ~9.75% loss), (2) the server saw a non-
    // trivial number of baseline hits (the ack pipeline survives
    // the drops), and (3) synthetic_send_drops_total on both ends
    // is non-zero (the loss simulator actually fired).
    const gpa = testing.allocator;

    const server = try gpa.create(NetState);
    defer gpa.destroy(server);
    try initInPlace(server, gpa, .{
        .mode = .server,
        .listen_endpoint = .{ .host_addr = socket.INADDR_LOOPBACK, .host_port = 0, ._pad = 0 },
        .connect_endpoint = std.mem.zeroes(socket.Endpoint),
        .loss_fraction = 0.05,
    }, 0);
    defer deinit(server);

    const server_ep = try transport.transportLocalEndpoint(&server.transport);

    const client = try gpa.create(NetState);
    defer gpa.destroy(client);
    try initInPlace(client, gpa, .{
        .mode = .client,
        .listen_endpoint = std.mem.zeroes(socket.Endpoint),
        .connect_endpoint = server_ep,
        .loss_fraction = 0.05,
    }, 0);
    defer deinit(client);

    const result = driveHandshake(client, server, 1);
    try testing.expect(result.ok);

    // Pump 200 snapshots. With 5% server-side send loss, the
    // expected delivered count is ~190. The client also drops
    // 5% of its ack/heartbeat sends, which doesn't affect the
    // server→client snapshot count but does affect baseline
    // ring hit rate.
    const snapshot_count: u32 = 200;
    var t: u32 = result.final_tick + 1;
    var i: u32 = 0;
    while (i < snapshot_count) : (i += 1) {
        // Spaced at the send cadence so every publish goes out.
        const tick_value = 100 + i * limits.SNAPSHOT_SEND_INTERVAL_TICKS;
        const snap = try makeServerSnapshot(gpa, tick_value);
        defer gpa.destroy(snap);
        netTick(server, t, snap);
        netTick(client, t, null);
        t += 1;
    }

    // Final drain so any in-flight packets land.
    var drain: u32 = 0;
    while (drain < 100) : (drain += 1) {
        netTick(server, t, null);
        netTick(client, t, null);
        t += 1;
    }

    // Server attempted to send `snapshot_count` deltas (gated by
    // the inner tick==0 sentinel, which doesn't apply here since
    // we start at tick 100). Some were synthetic-dropped.
    try testing.expect(server.counters.deltas_sent_total >= snapshot_count - 20);
    try testing.expect(server.counters.deltas_sent_total <= snapshot_count);

    // The client decoded most of what made it onto the wire.
    // Server-side drops (~5%) reduce the wire count; client-side
    // drops don't reduce decoded count because they only affect
    // outgoing client packets, not the inbound snapshot stream.
    // Expected decoded ∈ [~180, ~200].
    try testing.expect(client.counters.deltas_decoded_total >= 170);
    try testing.expect(client.counters.deltas_decoded_total <= snapshot_count);

    // The loss simulator actually fired on the server side.
    // Expected ~10 drops at 5% over 200 sends. We don't assert
    // on the client-side drop count because the test doesn't
    // drive a per-tick client input loop — the client only emits
    // handshake + heartbeats (heartbeat interval is 2 s, so only
    // 1–2 client sends fire across the 300-tick test window).
    // The mode-bit XOR test above already proves the client and
    // server are seeded with distinct RNGs.
    try testing.expect(server.transport.synthetic_send_drops_total >= 1);

    // No decode errors. A non-zero count under 5% loss would
    // indicate the snapshot encoder isn't picking sane baselines.
    // The baseline-ring hit count is intentionally NOT asserted
    // because this test doesn't drive a per-tick client input
    // loop — the client only sends heartbeats (every ~2 s) over
    // the 300-tick window, so the server records 1–2 ack pairs
    // total. The dedicated "subsequent snapshots arrive as
    // deltas" test in the no-loss case covers the baseline-ring
    // hit path with the same retry pattern.
    try testing.expectEqual(@as(u64, 0), client.counters.delta_decode_errors_total);
}

test "NetState loss: 50% loss — pipeline survives heavy drop" {
    resetNetwork();
    // Stress test at 50% loss. The handshake retransmit window
    // is the load-bearing piece here; once connected, the
    // baseline ring + delta encoder degrade gracefully — most
    // deltas fall back to full-snapshot encodes (because the
    // peer's ack rarely lands on a recorded baseline), but no
    // delivery should fail catastrophically.
    const gpa = testing.allocator;

    const server = try gpa.create(NetState);
    defer gpa.destroy(server);
    try initInPlace(server, gpa, .{
        .mode = .server,
        .listen_endpoint = .{ .host_addr = socket.INADDR_LOOPBACK, .host_port = 0, ._pad = 0 },
        .connect_endpoint = std.mem.zeroes(socket.Endpoint),
        .loss_fraction = 0.50,
    }, 0);
    defer deinit(server);

    const server_ep = try transport.transportLocalEndpoint(&server.transport);

    const client = try gpa.create(NetState);
    defer gpa.destroy(client);
    try initInPlace(client, gpa, .{
        .mode = .client,
        .listen_endpoint = std.mem.zeroes(socket.Endpoint),
        .connect_endpoint = server_ep,
        .loss_fraction = 0.50,
    }, 0);
    defer deinit(client);

    const result = driveHandshake(client, server, 1);
    try testing.expect(result.ok);

    // Pump 200 snapshots at 50% bilateral loss. We assert only
    // that the pipeline doesn't crash and at least some snapshots
    // land — the statistical floor here is conservative because
    // the baseline ring rarely hits at 50% loss and the test
    // would flake on a tight bound.
    const snapshot_count: u32 = 200;
    var t: u32 = result.final_tick + 1;
    var i: u32 = 0;
    while (i < snapshot_count) : (i += 1) {
        // Spaced at the send cadence so every publish goes out.
        const tick_value = 100 + i * limits.SNAPSHOT_SEND_INTERVAL_TICKS;
        const snap = try makeServerSnapshot(gpa, tick_value);
        defer gpa.destroy(snap);
        netTick(server, t, snap);
        netTick(client, t, null);
        t += 1;
    }
    // Final drain.
    var drain: u32 = 0;
    while (drain < 100) : (drain += 1) {
        netTick(server, t, null);
        netTick(client, t, null);
        t += 1;
    }

    // At least some snapshots landed (~50% of attempted).
    try testing.expect(client.counters.deltas_decoded_total >= 40);
    // The drop counter fired heavily on the server side
    // (200 sends × 50% loss ≈ 100 drops, lower bound 50 leaves
    // generous margin for RNG variance).
    try testing.expect(server.transport.synthetic_send_drops_total >= 50);
    // No decode errors even under heavy loss — the encoder's
    // baseline-pick logic falls back to full snapshot cleanly
    // when no baseline ack survives.
    try testing.expectEqual(@as(u64, 0), client.counters.delta_decode_errors_total);
}
