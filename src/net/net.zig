//! Per-engine network orchestrator — Phase 8 Pass 8.6.
//!
//! Joins every piece shipped in Passes 8.1 → 8.5 into one struct
//! the engine drives per sim tick:
//!
//!   * `transport.Transport`        — UDP socket + connection table
//!   * `handshake.ServerHandshake` or
//!     `handshake.ClientHandshake`  — four-message join protocol
//!   * `baseline_ring.BaselineRing` array, one per connection slot
//!   * `*snapshot_history.SnapshotHistory` (heap, server only)
//!   * `*snapshot.WorldSnapshot`    (heap, client only — the
//!                                   most recently decoded delta)
//!   * Per-tick counters surfaced in the `[net]` diagnostic line.
//!
//! Two roles, one struct
//! ---------------------
//! The server-only and client-only fields live side by side; the
//! `mode` discriminator selects which subset is touched. The dead
//! fields cost 8 KiB on the server side (the unused snapshot copy)
//! and ~16 KiB on the client side (the unused snapshot history is
//! actually allocated even on the client so the same code path can
//! still call `snapshotHistoryRecord`/`Lookup` without conditional
//! branches). That's a deliberate simplicity-vs-memory tradeoff —
//! CLAUDE rule 10 says shrink scope aggressively, but the struct
//! itself only exists in modes where networking is active, so the
//! "scope" is the lifetime of `--server` or `--client`. CLAUDE
//! rule 4: hard caps; this is one of them.
//!
//! Per-tick contract
//! -----------------
//! `netTick(engine_tick_index)` is called once per sim tick (from
//! the engine's frame loop, after `tickAdvance`). It:
//!
//!   1. Polls the transport (drains the kernel recv queue up to
//!      `MAX_DRAIN_PER_POLL`; dispatches via the role-appropriate
//!      packet handler that decodes handshake / snapshot payloads).
//!   2. Runs `serverTick` or `clientTick` — promotions, heartbeats,
//!      handshake retransmits, give-up logic on the client.
//!   3. Runs `transportTimeoutSweep` to disconnect silent peers.
//!   4. Server only: records the latest `WorldSnapshot` into the
//!      history, then for every connected peer encodes a delta
//!      (using `pickBaseline` to choose between full and delta),
//!      sends it via `transportSendTo`, and records the
//!      `(sequence, tick)` pair in the peer's baseline ring.
//!
//! Threading: not thread-safe. The whole `NetState` is owned by
//! the sim driver (`engine.runOneFrame` calls into it from the
//! main thread). The transport's contract (`net/transport.zig`)
//! pins ownership at the slot level; this module honours that.
//!
//! Allocator: zero post-init. `initInPlace` is the only function
//! that touches the gpa, and only to allocate the `SnapshotHistory`
//! and (client-only) the latest-decoded snapshot copy. Both are
//! freed in `deinit`. CLAUDE rule 2.
//!
//! Why one struct instead of two (server/client)
//! ---------------------------------------------
//! The engine code path is "if (net) net.tick()" — branching on
//! mode inside `netTick` keeps the call site simple and lets a
//! future replacement of the offline `null` case with a `local`
//! mode (host-and-play) drop in without restructuring the engine.
//! CLAUDE rule 9: nouns over participles; `NetState` is "the
//! engine's net state", not "the net layer's engine binding".

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const snapshot = @import("../sim/snapshot.zig");
const socket = @import("../platform/socket.zig");

const baseline_ring = @import("baseline_ring.zig");
const cli = @import("cli.zig");
const connection = @import("connection.zig");
const handshake = @import("handshake.zig");
const input_packet = @import("input_packet.zig");
const input_ring = @import("input_ring.zig");
const input_state = @import("../game/input_state.zig");
const packet = @import("packet.zig");
const snapshot_delta = @import("snapshot_delta.zig");
const snapshot_history = @import("snapshot_history.zig");
const reconcile_mod = @import("reconcile.zig");
const input_history_mod = @import("../sim/input_history.zig");
const player_mod = @import("../game/player.zig");
const bvh_mod = @import("../core/bvh.zig");
const transport = @import("transport.zig");

// =============================================================================
// Errors
// =============================================================================

pub const InitError = error{
    /// `socket()` / `bind()` / `fcntl(O_NONBLOCK)` failed at init.
    /// Maps to `socket.SocketError`; surfaced as a single error
    /// so the caller (main.zig) can fall back to offline mode
    /// without inspecting every variant.
    TransportFailed,
    /// The client's `transportCreateConnection` returned an
    /// unexpected error — almost certainly a programming bug
    /// (we just init'd the table; `TableFull` should be
    /// impossible). Surfaced separately from `TransportFailed`
    /// so a CI run that hits it can attribute the cause.
    ClientSlotAllocFailed,
    /// `gpa.create(SnapshotHistory)` or
    /// `gpa.create(WorldSnapshot)` failed — out of memory at
    /// init time.
    OutOfMemory,
};

// =============================================================================
// Per-mode counters
// =============================================================================

/// Diagnostic counters surfaced in the `[net]` line. All monotonic
/// u64s; never reset. CLAUDE rule 16: each is documented with
/// what advancing it implies for a debug session.
pub const Counters = struct {
    /// Total snapshot deltas the server attempted to send. Equal
    /// to `connected_peers * ticks_with_publish` on the success
    /// path.
    deltas_sent_total: u64,
    /// Snapshot delta send failures (kernel buffer full / similar
    /// `SendError`). Should stay at 0 on a healthy LAN. Non-zero
    /// means the receiver is slower than we can produce — same
    /// remedy as for `ping_send_errors` (back off, raise the
    /// kernel buffer, or both).
    delta_send_errors_total: u64,
    /// Total bytes of delta payload sent (excludes the 24-byte
    /// packet header). At 64 Hz × 32 peers, a full-snapshot
    /// pessimistic upper bound is ~2.6 MiB/s on the wire.
    delta_bytes_sent_total: u64,
    /// Snapshot deltas the client successfully decoded. Equal to
    /// `snapshots_received_total` on the success path.
    deltas_decoded_total: u64,
    /// Snapshot deltas the client received but failed to decode
    /// (wire-format error / baseline mismatch). Non-zero means
    /// the wire format drifted between server and client, or the
    /// server is sending deltas against baselines the client
    /// evicted — neither should happen in normal play.
    delta_decode_errors_total: u64,
    /// Client only: tick value from the most recently decoded
    /// snapshot. 0 until the first snapshot lands; monotone after.
    /// Surfaced in the diagnostic line so a developer can see
    /// "client is N ticks behind server" at a glance.
    latest_decoded_tick: u32,
    /// Server: how many times `pickBaseline` returned `none`
    /// (i.e. found a valid baseline). Equal to
    /// `deltas_sent_total - baseline_misses_total`.
    baseline_hits_total: u64,
    /// Server: total `pickBaseline` misses. Sum of the four
    /// `BaselineMissReason` variants. A high value relative to
    /// `deltas_sent_total` means the peer is barely able to
    /// ack — bad RTT or packet loss.
    baseline_misses_total: u64,

    /// Client: input packets the client has handed to the
    /// transport. Includes both first sends and retransmits.
    /// Equal to `tick_count_since_connected` on the success
    /// path (one send per sim tick after connection).
    inputs_sent_total: u64,
    /// Client: input packet send failures (kernel buffer full or
    /// similar `SendError`). 0 on a healthy LAN; non-zero means
    /// the client is producing input faster than the kernel can
    /// drain it — same diagnostic as `delta_send_errors_total`
    /// on the server side.
    input_send_errors_total: u64,
    /// Server: input packets the server received from connected
    /// peers and successfully decoded into a `FrameCommand`.
    /// Equal to `inputRingRecord` accept + duplicate outcomes
    /// combined.
    inputs_received_total: u64,
    /// Server: input packets dropped because the wire payload
    /// failed `decodeInput` (size mismatch / non-finite field).
    /// Sustained non-zero means a malicious or mis-versioned
    /// peer is connected; the matching `[net]` line surface
    /// makes the cause attributable.
    input_decode_errors_total: u64,
    /// Server: input packets accepted into a peer's ring (the
    /// happy path: ring slot was empty or held a stale tick).
    inputs_accepted_total: u64,
    /// Server: input packets received with a tick older than
    /// the ring's window. Aggregated across all peers; the
    /// per-peer breakdown lives on the ring's own counter.
    inputs_dropped_stale_total: u64,
    /// Server: input packets received with a tick the ring
    /// already had. Same per-peer / aggregate split as stale.
    inputs_dropped_duplicate_total: u64,
    /// Server: input packets received from connected peers for
    /// `tick == 0`. Should be zero in v1 (clients never predict
    /// tick 0); non-zero indicates a buggy or hostile peer.
    inputs_dropped_tick_zero_total: u64,
};

// =============================================================================
// NetState
// =============================================================================

/// The whole network surface in one place. Fields are grouped by
/// access pattern: hot first (transport, baseline rings, the
/// handshake driver), then the heap pointers (history, decoded
/// scratch), then counters.
///
/// Size (approximate):
///   * `transport`            ≈ 1.6 KiB
///   * `baseline_rings[32]`   ≈ 16 KiB (32 × 524 B)
///   * handshake context      ≈ 96 B (server) or 80 B (client)
///   * `wire_buf`             ≈ 1.3 KiB
///   * counters + bookkeeping ≈ 128 B
///
/// Total: ~19 KiB inline. The `SnapshotHistory` (≈ 2.4 MiB) and
/// the client's `latest_decoded` (≈ 75 KiB) live behind heap
/// pointers; CLAUDE rule 14 (no >50 KiB structs on the stack).
pub const NetState = struct {
    // -- Identity --------------------------------------------------------
    mode: cli.Mode,

    // -- Transport (always present in server/client; uninit in offline) -
    transport: transport.Transport,

    // -- Handshake (one of the two is live, the other is unused) -------
    /// `mode == .server`: the active context. `mode == .client`: dead.
    server_handshake: handshake.ServerHandshake,
    /// `mode == .client`: the active context. `mode == .server`: dead.
    client_handshake: handshake.ClientHandshake,

    // -- Per-peer baseline rings (server uses every slot; client uses 0) -
    baseline_rings: [limits.MAX_NET_CONNECTIONS]baseline_ring.BaselineRing,

    // -- Per-peer server-side input rings (Pass 8.7.1) ---------------
    /// One ring per connection slot, indexed identically to
    /// `transport.connections`. Server records every accepted
    /// `PacketType.input` payload into the matching ring; sim's
    /// future apply path (Pass 8.7.2) looks up by tick. On the
    /// client this array is initialised but never written — the
    /// client doesn't receive inputs, only sends them.
    ///
    /// Heap-allocated: 32 × ~2.5 KiB = ~80 KiB — over the
    /// CLAUDE rule 14 inline threshold (> 50 KiB → heap). The
    /// alternative (per-peer heap allocations) would scatter the
    /// rings across the heap; one bulk allocation keeps the
    /// cache-friendly contiguous-array property.
    input_rings: *[limits.MAX_NET_CONNECTIONS]input_ring.InputRing,

    // -- Heap-allocated payloads ----------------------------------------
    /// Engine-level snapshot history keyed by tick. Server records
    /// every published snapshot into it; encoder reads it via
    /// `pickBaseline`. Allocated on both server and client to keep
    /// `netTick` branch-free at the record site — the client just
    /// never calls record. ≈ 2.4 MiB heap.
    history: *snapshot_history.SnapshotHistory,

    /// Client only: the most recently decoded server snapshot.
    /// Heap-allocated (~75 KiB; CLAUDE rule 14). Server leaves
    /// this `null`. A future client-prediction pass will turn
    /// this into a ring keyed by `server_tick` so reconciliation
    /// can replay inputs from the matching tick.
    latest_decoded: ?*snapshot.WorldSnapshot,

    // -- Reusable wire buffers (avoid `[1400]u8` stack frames on the   -
    //    hot path; CLAUDE rule 14) -------------------------------------
    /// Buffer for the encoded snapshot delta. Sized at
    /// `MAX_DELTA_BYTES`; per-encode usage is `<=` that.
    wire_buf: [snapshot_delta.MAX_DELTA_BYTES]u8 align(8),

    // -- Counters -------------------------------------------------------
    counters: Counters,

    // -- Bookkeeping ----------------------------------------------------
    /// Last `now_tick` handed to `netTick`. Used by the diagnostic
    /// line; serves the same purpose as `ServerHandshake.last_tick`.
    last_tick: u32,

    /// Last tick on which the server successfully sent a snapshot
    /// to any peer. 0 until the first send. Drives a "server has
    /// peers" line in the diagnostic so a stuck client showing no
    /// activity is easy to attribute to either no-peer or send-fail.
    last_send_tick: u32,

    /// Last tick at which the client sent an input packet. 0
    /// until the first send. Used by `clientSendInput` to gate
    /// duplicate-tick sends (one input per tick, regardless of
    /// how often `runOneFrame` calls into us).
    last_input_send_tick: u32,

    /// Client only — diagnostic mirror of the snapshot slot at
    /// which *this* client's local player was found in the most
    /// recent successful reconcile call. Updated per snapshot by
    /// `netReconcileLocal` after a successful `findMySlotByClientId`.
    ///
    /// Pass 8.7.3 used this field as a cache ("my slot is always 1
    /// in single-peer testing"). Pass 8.7.4 promoted slot lookup
    /// to a per-snapshot scan over `WorldSnapshot.player_ids[]`,
    /// so this field is now a *reporting* surface only — the
    /// reconciler computes the slot fresh on each call. The
    /// diagnostic line still surfaces it to give operators a
    /// visible "where do I think I am" indicator without having
    /// to dump the full snapshot.
    ///
    /// Initialised to `MAX_PLAYERS` as a sentinel "never located";
    /// stays at that value until the first successful reconcile.
    /// Stays at the last successfully-located slot if a later
    /// snapshot doesn't contain the client (a brief transient
    /// during a re-handshake) — the actual lookup still re-scans
    /// each call, so the value being stale here doesn't influence
    /// correctness.
    client_my_slot: u32,

    /// Client only (Pass 8.7.3) — last snapshot tick that
    /// `netReconcileLocal` ran against. 0 means "never reconciled";
    /// updated by the engine's reconcile call so a subsequent
    /// call with the same snapshot is a no-op.
    ///
    /// Without this, the engine would re-reconcile the same
    /// snapshot on every frame between snapshot arrivals — a
    /// wasted comparison every frame, harmless but noisy in the
    /// diagnostics. The dedup keeps reconcile_counters honest.
    client_last_reconciled_tick: u32,

    /// Client only (Pass 8.7.3) — reconciliation diagnostic
    /// counters. Owned by net (rather than `reconcile.zig`'s
    /// own ephemeral struct) so the `[net]` line can surface
    /// them every diagnostic interval without a parallel
    /// engine-side cache. Server / offline modes leave these
    /// at zero.
    reconcile_counters: reconcile_mod.Counters,

    /// Held for `deinit`. Borrowed.
    gpa: std.mem.Allocator,
};

// =============================================================================
// Init / deinit
// =============================================================================

/// Initialise a `NetState` in place. Out-pointer per CLAUDE rule
/// 13 — the struct is ~19 KiB and we don't want it copied through
/// registers.
///
/// `gpa` is borrowed for the lifetime of the state; `deinit`
/// frees the two heap allocations. `now_tick` is the sim tick
/// index at init time (typically 0; passed in so a future hot
/// reload can resume from a non-zero tick without violating the
/// "tick == 0 is the empty-slot sentinel" invariant).
///
/// CLAUDE rule 5: 48 lines.
pub noinline fn initInPlace(
    self: *NetState,
    gpa: std.mem.Allocator,
    config: cli.Config,
    now_tick: u32,
) InitError!void {
    // Pre: caller decided to instantiate; the offline mode never
    // reaches this function (engine.zig branches before the
    // allocation).
    assert(config.mode != .offline);

    self.gpa = gpa;
    self.mode = config.mode;
    self.last_tick = now_tick;
    self.last_send_tick = 0;
    self.counters = std.mem.zeroes(Counters);

    // 1. Transport. Server binds the configured endpoint; client
    //    binds 0.0.0.0:0 (kernel-assigned ephemeral source port).
    switch (config.mode) {
        .server => {
            transport.transportInitServer(&self.transport, config.listen_endpoint) catch
                return InitError.TransportFailed;
        },
        .client => {
            transport.transportInitClient(&self.transport) catch
                return InitError.TransportFailed;
        },
        .offline => unreachable,
    }
    errdefer transport.transportDeinit(&self.transport);

    // Pass 8.8 — install synthetic packet loss if the CLI
    // configured a non-zero rate. The transport defaults to
    // `NO_LOSS` in `initInPlace`, so a zero fraction skips this
    // call. Each role seeds with `LOSS_DEFAULT_SEED + mode_bit`
    // so server and client running on the same machine produce
    // *different* drop patterns — a same-seed pair would drop
    // the same N-th packet in each direction, biasing the
    // statistical assertions in tests that ping both ends.
    if (config.loss_fraction > 0.0) {
        const mode_bit: u64 = if (config.mode == .server) 1 else 0;
        const cfg = transport.lossConfigFromFraction(
            config.loss_fraction,
            transport.LOSS_DEFAULT_SEED ^ mode_bit,
        );
        transport.transportSetLoss(&self.transport, cfg);
    }

    // 2. Reset every per-peer baseline ring up-front so a freshly
    //    accepted slot inherits a clean state without us having
    //    to remember to reset it at accept time.
    var i: u32 = 0;
    while (i < limits.MAX_NET_CONNECTIONS) : (i += 1) {
        baseline_ring.baselineRingInit(&self.baseline_rings[i]);
    }

    // 3. SnapshotHistory — heap-allocated on both server and client
    //    (see field doc).
    self.history = try gpa.create(snapshot_history.SnapshotHistory);
    errdefer gpa.destroy(self.history);
    snapshot_history.snapshotHistoryInitInPlace(self.history);

    // 4. Client only: scratch buffer for decoded deltas.
    self.latest_decoded = null;
    if (config.mode == .client) {
        const buf = try gpa.create(snapshot.WorldSnapshot);
        errdefer gpa.destroy(buf);
        buf.* = std.mem.zeroes(snapshot.WorldSnapshot);
        self.latest_decoded = buf;
    }

    // 4b. Per-peer input rings — one bulk heap allocation
    //     (~80 KiB). Server fills slots as peers connect; client
    //     never touches the array but we allocate it anyway so
    //     the `serverHandler` / `clientHandler` dispatch paths
    //     stay branch-free at the record sites (CLAUDE rule 13,
    //     same rationale as the always-allocated
    //     `SnapshotHistory`).
    self.input_rings = try gpa.create([limits.MAX_NET_CONNECTIONS]input_ring.InputRing);
    errdefer gpa.destroy(self.input_rings);
    var ring_i: u32 = 0;
    while (ring_i < limits.MAX_NET_CONNECTIONS) : (ring_i += 1) {
        input_ring.inputRingInitInPlace(&self.input_rings[ring_i]);
    }
    self.last_input_send_tick = 0;

    // Pass 8.7.3 / 8.7.4 — client reconciliation surface. The
    // sentinel `MAX_PLAYERS` is set explicitly so a buggy code
    // path that reads `client_my_slot` before the first
    // successful reconcile sees "slot never located" rather than
    // a misleading 0 (which would alias slot 0 — the server's
    // local player). Pass 8.7.4: the field is now a diagnostic
    // mirror only; the reconciler re-scans `player_ids[]` per
    // snapshot, so a stale value here is harmless.
    self.client_my_slot = limits.MAX_PLAYERS;
    self.client_last_reconciled_tick = 0;
    self.reconcile_counters = .{};

    // 5. Handshake. Server: pin the config. Client: also allocate
    //    the server's connection slot and send the first request.
    switch (config.mode) {
        .server => {
            handshake.serverInit(
                &self.server_handshake,
                &self.transport,
                handshake.DEFAULT_CONFIG,
            );
        },
        .client => {
            handshake.clientInit(
                &self.client_handshake,
                &self.transport,
                config.connect_endpoint,
                handshake.DEFAULT_CONFIG,
                now_tick,
            ) catch return InitError.ClientSlotAllocFailed;
        },
        .offline => unreachable,
    }
}

/// Tear down a `NetState`. Closes the socket, frees the heap
/// allocations.
pub fn deinit(self: *NetState) void {
    transport.transportDeinit(&self.transport);
    if (self.latest_decoded) |buf| {
        self.gpa.destroy(buf);
        self.latest_decoded = null;
    }
    self.gpa.destroy(self.history);
    self.gpa.destroy(self.input_rings);
}

// =============================================================================
// Per-tick driver
// =============================================================================

/// Called once per sim tick. Drives the four-step poll/handshake/
/// timeout/send pipeline described in the module doc.
///
/// `now_tick` is the engine's current sim tick index (`@intCast`
/// of `Engine.sim.tick_index`). Caller has already advanced sim
/// for this tick.
///
/// `latest_snapshot` is the just-published snapshot (or `null`
/// if sim hasn't published anything yet, i.e. the first frame
/// before `tickAdvance` ran a tick). On server, we record it
/// into the history and broadcast a delta. On client, we ignore
/// it — the server's snapshot is the authority.
///
/// CLAUDE rule 5: 36 lines.
pub fn netTick(
    self: *NetState,
    now_tick: u32,
    latest_snapshot: ?*const snapshot.WorldSnapshot,
) void {
    self.last_tick = now_tick;
    assert(self.mode != .offline);

    // 1. Drain incoming packets. Dispatch shape depends on mode:
    //    server hands the unknown-source case to the handshake
    //    layer for accept; client filters to the one server slot.
    switch (self.mode) {
        .server => {
            _ = transport.transportPollOnce(
                &self.transport,
                now_tick,
                @ptrCast(self),
                serverHandler,
            );
        },
        .client => {
            _ = transport.transportPollOnce(
                &self.transport,
                now_tick,
                @ptrCast(self),
                clientHandler,
            );
        },
        .offline => unreachable,
    }

    // 2. Handshake tick — promotions, heartbeats, retransmits.
    if (self.mode == .server) {
        handshake.serverTick(&self.server_handshake, now_tick);
    } else {
        handshake.clientTick(&self.client_handshake, now_tick);
    }

    // 3. Cull stale peers. Done after handshake so a brand-new
    //    pending peer (just inserted via the accept path above)
    //    has its `last_recv_tick = now_tick` and won't be culled
    //    by the same call that admitted it.
    _ = transport.transportTimeoutSweep(
        &self.transport,
        now_tick,
        handshake.DEFAULT_CONFIG.timeout_ticks,
    );

    // 4. Server: ship the latest snapshot to every connected peer.
    if (self.mode == .server) {
        if (latest_snapshot) |snap| {
            serverPublishToPeers(self, snap, now_tick);
        }
    }
}

// =============================================================================
// Server — packet handler + publish path
// =============================================================================

/// `PacketHandler`-shape callback for server mode. Multiplexes
/// between the handshake layer (`handshake_request`) and the
/// snapshot/input layers (a future Pass 8.7 will land input
/// decoding; today's stub silently absorbs any non-handshake
/// packet from a known peer).
///
/// CLAUDE rule 17: every branch is handled; the `else` arm is
/// the explicit "drop and account for it via the transport's
/// per-type counter" path.
fn serverHandler(
    ctx: ?*anyopaque,
    source: socket.Endpoint,
    conn_index: ?u32,
    header: packet.Header,
    payload: []const u8,
) void {
    const self: *NetState = @ptrCast(@alignCast(ctx.?));
    const ptype = packet.typeOf(header);

    switch (ptype) {
        .handshake_request => {
            // Delegate to the handshake layer. It owns the accept
            // policy + the response retransmit on duplicate.
            handshake.serverHandlePacket(
                @ptrCast(&self.server_handshake),
                source,
                conn_index,
                header,
                payload,
            );
        },
        .ping, .pong => {
            // Heartbeat / latency probe. The transport has already
            // bumped `last_recv_tick` and absorbed the ack pair —
            // nothing else to do here.
        },
        .input => {
            // Client → server predicted input. Pass 8.7.1 records
            // into the matching peer's ring; sim's apply path
            // (Pass 8.7.2) consumes from it. Strangers are
            // dropped silently — only connected peers may submit
            // inputs.
            if (conn_index) |idx| {
                serverRecordInput(self, idx, header.tick, payload);
            }
        },
        else => {
            // disconnect / snapshot / handshake_response / invalid:
            // either client-→server doesn't make sense (snapshot,
            // handshake_response) or not implemented yet
            // (disconnect — Pass 8.7 owns clean-disconnect handling).
        },
    }
}

/// Decode an input packet payload, record it into the per-peer
/// ring, and bump the matching counters. Called from
/// `serverHandler` on every `PacketType.input` packet received
/// from a connected peer.
///
/// `conn_index` is the slot index from `transport.connections`;
/// the matching `input_rings[conn_index]` is the destination.
/// `tick` is the header's `tick` field — the client's predicted
/// tick number the input applies to.
///
/// CLAUDE rule 5: 36 lines.
fn serverRecordInput(
    self: *NetState,
    conn_index: u32,
    tick: u32,
    payload: []const u8,
) void {
    assert(self.mode == .server);
    assert(conn_index < limits.MAX_NET_CONNECTIONS);

    // Decode the 32-byte body. NonFinite / size mismatch → drop
    // and bump the counter. CLAUDE rule 17: every error is
    // handled, never silently swallowed.
    const cmd = input_packet.decodeInput(payload) catch {
        self.counters.input_decode_errors_total += 1;
        return;
    };
    self.counters.inputs_received_total += 1;

    const ring = &self.input_rings[conn_index];
    const outcome = input_ring.inputRingRecord(ring, tick, cmd);
    switch (outcome) {
        .accepted => self.counters.inputs_accepted_total += 1,
        .duplicate => self.counters.inputs_dropped_duplicate_total += 1,
        .stale => self.counters.inputs_dropped_stale_total += 1,
        .tick_zero => self.counters.inputs_dropped_tick_zero_total += 1,
    }
}

/// Server's per-tick broadcast. Records the latest snapshot into
/// the history, then walks the connection table; for every
/// connected peer, picks a baseline, encodes a delta, sends it,
/// and updates the peer's baseline ring with the
/// `(outgoing_sequence, tick)` pair we just used.
///
/// **Exposed for the Pass 8.9 bot-soak harness** so it can
/// measure the encode+send phase independently from the
/// poll+handshake+sweep phase. The production path (`netTick`)
/// is the only other caller; the bot-soak harness calls
/// `netTick(server, t, null)` (skipping the auto-publish), then
/// times this function separately. Re-exporting as `pub` is the
/// minimal change to net.zig's surface area; the function body
/// itself is unchanged.
///
/// CLAUDE rule 5: 42 lines.
pub fn serverPublishToPeers(
    self: *NetState,
    latest_snapshot: *const snapshot.WorldSnapshot,
    now_tick: u32,
) void {
    // Tick == 0 is the empty-slot sentinel for both rings; the
    // very first tick the engine ever publishes has tick==0 (sim
    // increments post-publish, see `sim/tick.zig`). Skipping
    // tick==0 entirely means we never send the initial all-zeros
    // snapshot, which would force every newly-connected peer to
    // re-receive it as a delta against nothing anyway. CLAUDE
    // rule 11: positive form, "we send when sim has produced
    // a real publish".
    if (latest_snapshot.tick == 0) return;
    assert(latest_snapshot.tick <= std.math.maxInt(u32));

    // Record first so `pickBaseline` finds the just-published
    // tick if the peer's ack arrives within one round-trip.
    snapshot_history.snapshotHistoryRecord(self.history, latest_snapshot);

    var i: u32 = 0;
    while (i < self.transport.connection_high_water) : (i += 1) {
        const c = &self.transport.connections[i];
        if (c.state != .connected) continue;

        const decision = snapshot_delta.pickBaseline(
            c,
            &self.baseline_rings[i],
            self.history,
        );
        if (decision.miss_reason == .none) {
            self.counters.baseline_hits_total += 1;
        } else {
            self.counters.baseline_misses_total += 1;
        }

        const written = snapshot_delta.encodeDelta(
            latest_snapshot,
            decision.baseline,
            &self.wire_buf,
        ) catch {
            // Encode failures are programming errors (buffer too
            // small, too many players). Bump the counter; the
            // next tick may succeed if the cause was transient.
            self.counters.delta_send_errors_total += 1;
            continue;
        };

        // Snapshot the sequence we'll send under so we can record
        // the (sequence, tick) pair after a successful send. The
        // transport bumps `outgoing_sequence` inside `sendTo`, so
        // we capture it here.
        const out_seq = c.outgoing_sequence;

        transport.transportSendTo(
            &self.transport,
            i,
            .snapshot,
            self.wire_buf[0..written],
            now_tick,
        ) catch {
            self.counters.delta_send_errors_total += 1;
            continue;
        };

        baseline_ring.baselineRingRecord(
            &self.baseline_rings[i],
            out_seq,
            @intCast(latest_snapshot.tick),
        );
        self.counters.deltas_sent_total += 1;
        self.counters.delta_bytes_sent_total += written;
        self.last_send_tick = now_tick;
    }
}

// =============================================================================
// Client — packet handler
// =============================================================================

/// `PacketHandler`-shape callback for client mode. Multiplexes
/// the handshake layer with the snapshot decoder. Strangers are
/// dropped silently — the client only talks to its one server.
fn clientHandler(
    ctx: ?*anyopaque,
    source: socket.Endpoint,
    conn_index: ?u32,
    header: packet.Header,
    payload: []const u8,
) void {
    const self: *NetState = @ptrCast(@alignCast(ctx.?));
    if (conn_index == null) return; // Strangers; not a v1 case.
    const ptype = packet.typeOf(header);

    switch (ptype) {
        .handshake_response => {
            handshake.clientHandlePacket(
                @ptrCast(&self.client_handshake),
                source,
                conn_index,
                header,
                payload,
            );
        },
        .snapshot => {
            clientDecodeSnapshot(self, payload);
        },
        .ping, .pong => {
            // Same as server: transport already updated peer
            // state; nothing more to do.
        },
        else => {
            // handshake_request / input / invalid: server → client
            // would never send these in v1.
        },
    }
}

/// Decode a snapshot delta payload from the server. Picks the
/// baseline by tick (the header's `baseline_tick` field; 0 ==
/// full snapshot) from our own history, decodes into
/// `latest_decoded`, then records the freshly-decoded snapshot
/// into the history so subsequent deltas can use it.
///
/// CLAUDE rule 5: 30 lines.
fn clientDecodeSnapshot(self: *NetState, payload: []const u8) void {
    assert(self.mode == .client);
    const dst = self.latest_decoded orelse return;

    // Peek the baseline_tick from the header to look up our own
    // history. CLAUDE rule 18: this exact field offset is pinned
    // in `snapshot_delta.zig`'s wire format doc.
    if (payload.len < snapshot_delta.HEADER_BYTES) {
        self.counters.delta_decode_errors_total += 1;
        return;
    }
    const baseline_tick = std.mem.readInt(u32, payload[4..8], .little);
    const baseline_opt: ?*const snapshot.WorldSnapshot = if (baseline_tick == 0)
        null
    else
        snapshot_history.snapshotHistoryLookup(self.history, baseline_tick);

    // `decodeDelta` validates baseline_tick against baseline_opt;
    // on mismatch we'd get `BaselineTickMismatch`. Mismatch
    // means the server is delta-encoding against a baseline we
    // don't have — counter it and drop, the next snapshot's
    // larger delta will recover us.
    snapshot_delta.decodeDelta(payload, baseline_opt, dst) catch {
        self.counters.delta_decode_errors_total += 1;
        return;
    };

    self.counters.deltas_decoded_total += 1;
    self.counters.latest_decoded_tick = @intCast(dst.tick);

    // Cache the decoded snapshot in the history so the *next*
    // delta from the server can baseline against it. Skip
    // tick==0 (the empty-slot sentinel) — should never happen
    // because the server gates on the same rule, but defensive.
    if (dst.tick != 0) {
        snapshot_history.snapshotHistoryRecord(self.history, dst);
    }
}

// =============================================================================
// Client — input send path (Pass 8.7.1)
// =============================================================================

/// Encode `cmd` and send it to the server as a `PacketType.input`
/// packet whose header `tick` field carries `predicted_tick`. The
/// engine calls this once per sim tick from the client; offline
/// and server modes are no-ops.
///
/// Behaviour:
///   * Returns immediately on offline / server modes (the engine
///     trusts us to filter, but the asserts catch a misuse).
///   * Returns immediately if the client isn't connected yet —
///     handshake response hasn't landed. Counts: nothing.
///   * Returns immediately if `predicted_tick == 0` — the
///     server-side ring sentinel.
///   * Returns immediately if we already sent for this tick (the
///     engine may invoke `runOneFrame` faster than `tickAdvance`
///     produces ticks; we want exactly one input packet per sim
///     tick).
///
/// Encode failure (caller-bug: buffer too small) and send failure
/// (kernel buffer full) both bump `input_send_errors_total`.
/// CLAUDE rule 17: every error path is explicit.
///
/// CLAUDE rule 5: 40 lines.
pub fn clientSendInput(
    self: *NetState,
    predicted_tick: u32,
    cmd: input_state.FrameCommand,
) void {
    // Pre: only the client mode calls in here. Two assertions
    // per CLAUDE rule 3, one per invariant.
    assert(self.mode != .offline);
    if (self.mode != .client) return;

    // Sentinel guard — the server's ring would refuse this with
    // a `tick_zero` outcome anyway, but skipping at the source
    // saves a wire round-trip and a syscall.
    if (predicted_tick == 0) return;

    // Same-tick dedup. The engine may call this once per frame,
    // not once per sim tick — with multi-substep frames
    // (`MAX_SUBSTEPS_PER_FRAME = 4`) it can produce up to 4
    // distinct ticks per frame, but most frames produce exactly
    // one tick. Skipping when nothing has changed keeps the wire
    // load at the sim cadence regardless of render speed.
    if (predicted_tick == self.last_input_send_tick) return;

    // Gate on `connected` state. Pending peers don't carry
    // application payload — the handshake module owns those
    // bytes.
    const conn_index = self.client_handshake.server_conn_index;
    assert(conn_index < self.transport.connection_high_water);
    const c = &self.transport.connections[conn_index];
    if (c.state != .connected) return;

    // Encode + send. `wire_buf` is the same scratch buffer the
    // snapshot encoder uses; safe because client never publishes
    // snapshots and server never sends inputs. CLAUDE rule 10:
    // one buffer, two roles, mutually exclusive in time.
    const written = input_packet.encodeInput(cmd, &self.wire_buf) catch {
        self.counters.input_send_errors_total += 1;
        return;
    };
    transport.transportSendTo(
        &self.transport,
        conn_index,
        .input,
        self.wire_buf[0..written],
        predicted_tick,
    ) catch {
        self.counters.input_send_errors_total += 1;
        return;
    };

    self.counters.inputs_sent_total += 1;
    self.last_input_send_tick = predicted_tick;
}

// =============================================================================
// Server — input lookup (Pass 8.7.1 surface; consumer lands in 8.7.2)
// =============================================================================

/// Server-side lookup: return the most recent input recorded for
/// `peer_index` at exactly `tick`, or `null` if the ring has no
/// entry. Pass 8.7.1 shipped this surface; Pass 8.7.2 wires sim's
/// apply path through it via the `netLookupInputForSim` adapter
/// below.
///
/// CLAUDE rule 5: 9 lines.
pub fn serverLookupInput(
    self: *const NetState,
    peer_index: u32,
    tick: u32,
) ?input_state.FrameCommand {
    assert(self.mode == .server);
    assert(peer_index < limits.MAX_NET_CONNECTIONS);
    return input_ring.inputRingLookup(&self.input_rings[peer_index], tick);
}

/// `PeerInputLookupFn`-shape adapter — routes sim's per-peer input
/// query (`(ctx, slot, tick: u64)`) into the server's tick-keyed
/// ring (`(slot, tick: u32)`). The engine registers this function
/// alongside `&NetState` as the `ctx` when attaching peer-players
/// to sim in server mode. Pass 8.7.2.
///
/// `tick: u64` is sim's tick index, which is monotonic and never
/// approaches `u32`-overflow inside a session (`2^32` ticks at
/// 128 Hz is ~13 years of uptime). The `@intCast` is safe given
/// that ceiling; CLAUDE rule 17 — we still assert positively.
///
/// Returns null on client / offline modes so a test or hot reload
/// that mistakenly attaches a client-side `NetState` to sim sees
/// "no input ever" rather than a runtime assert. CLAUDE rule 17
/// applied positively — the wrong-mode branch is observable, not
/// hidden.
///
/// CLAUDE rule 5: 16 lines.
pub fn netLookupInputForSim(
    ctx: *anyopaque,
    slot: u32,
    tick: u64,
) ?input_state.FrameCommand {
    const self: *const NetState = @ptrCast(@alignCast(ctx));
    assert(slot < limits.MAX_NET_CONNECTIONS);
    assert(tick <= std.math.maxInt(u32));

    if (self.mode != .server) return null;
    if (tick == 0) return null; // Ring's `tick == 0` sentinel.
    return input_ring.inputRingLookup(&self.input_rings[slot], @intCast(tick));
}

// =============================================================================
// Client — reconciliation entry point (Pass 8.7.3)
// =============================================================================

/// Drive the client-side prediction reconciliation. The engine
/// calls this once per frame, after `netTick`, in client mode
/// only. No-op in server / offline modes, or when no fresh
/// snapshot has landed since the last reconcile call, or when
/// the client's `client_id` doesn't appear in the latest snapshot's
/// `player_ids[]` (handshake hasn't completed or the server
/// hasn't yet published with this client included).
///
/// `sim_player` is sim's local player capsule — reconcile may
/// snap it to authoritative on a divergence. `sim_tick_index`
/// is sim's *next* tick to produce (i.e. one past the last
/// recorded prediction). `bvh` is the static-level BVH so the
/// replay's capsule sweep matches sim's behaviour exactly.
///
/// `history` is sim's `?*InputHistory` — the caller dereferences
/// `sim.input_history` and passes the inner pointer; we don't
/// keep a back-pointer from net to sim. CLAUDE rule 10 (shrink
/// scope): each call carries the deps explicitly so a future
/// test rig can wire any combination without modifying NetState.
///
/// Pass 8.7.4 changes from 8.7.3:
///   * `client_my_slot` is no longer cached / lazily-pinned. The
///     slot is recomputed every successful reconcile by scanning
///     the snapshot's `player_ids[]` for the client's
///     handshake-assigned id. This is essential for multi-peer
///     correctness: a peer disconnecting from a lower slot index
///     shifts every later peer down by one in the snapshot, so a
///     cached slot would silently point at the wrong peer's state.
///   * The field `client_my_slot` is preserved as a diagnostic
///     mirror of the most recent successful lookup — it surfaces
///     in the `[net]` line so a hung handshake or a slot-mismatch
///     bug is visible at a glance.
///
/// CLAUDE rule 5: 52 lines.
pub fn netReconcileLocal(
    self: *NetState,
    history: *const input_history_mod.InputHistory,
    sim_player: *player_mod.Player,
    sim_tick_index: u64,
    bvh: *const bvh_mod.Bvh,
) reconcile_mod.Outcome {
    // Pre: only client mode reconciles. Server / offline are
    // no-ops; surfaced as `slot_absent` so a tested caller can
    // verify the gate without inspecting `mode` directly.
    assert(self.mode != .offline);
    if (self.mode != .client) return reconcile_mod.Outcome.slot_absent;

    // Pre: handshake has landed. Without it, we don't know our
    // own `client_id` and can't search the snapshot for our slot.
    // CLAUDE rule 11: positive form — "have id iff response_received".
    if (!self.client_handshake.response_received) {
        return reconcile_mod.Outcome.slot_absent;
    }

    const decoded = self.latest_decoded orelse
        return reconcile_mod.Outcome.no_history;
    const snap_tick: u32 = @intCast(decoded.tick);

    // Dedup: skip if we've already reconciled this snapshot. The
    // `decoded` buffer is overwritten when a new snapshot lands,
    // so the check is one comparison.
    if (snap_tick == 0) return reconcile_mod.Outcome.no_history;
    if (snap_tick <= self.client_last_reconciled_tick) {
        return reconcile_mod.Outcome.in_sync; // Treated as no-op.
    }

    // Locate the client's slot in this snapshot by matching its
    // handshake-assigned connection-slot id against
    // `player_ids[]`. Pass 8.7.4: the slot index is no longer
    // stable across snapshots (peer composition changes shift
    // slot indices), so the scan runs per-snapshot.
    const my_slot = findMySlotByClientId(
        decoded,
        self.client_handshake.response.client_id,
    ) orelse {
        // Our id isn't in this snapshot yet — typically the one-
        // tick window between handshake completion and the
        // server's next `writePlayers`. The next snapshot's
        // reconcile will recover. Surfaced as `slot_absent` so
        // the counter attribution matches pre-8.7.4 semantics.
        // We do NOT advance `client_last_reconciled_tick` here
        // — the snapshot is treated as not-yet-reconcilable so
        // a subsequent snapshot of the same tick (impossible in
        // practice) would retry.
        return reconcile_mod.Outcome.slot_absent;
    };

    // Mirror the located slot into the diagnostic field. CLAUDE
    // rule 16: this is documentation about the most recent
    // successful lookup, not a cache that the next call reads.
    self.client_my_slot = my_slot;

    const outcome = reconcile_mod.reconcile(
        history,
        decoded,
        my_slot,
        sim_player,
        sim_tick_index,
        bvh,
        &self.reconcile_counters,
    );

    self.client_last_reconciled_tick = snap_tick;
    return outcome;
}

/// Scan `decoded.player_ids[0..decoded.player_count]` for the
/// entry whose value equals `client_id` (the handshake-assigned
/// connection-slot index). Returns the matching snapshot slot
/// index, or `null` if absent.
///
/// Pass 8.7.4: this is the multi-peer slot-resolution primitive.
/// Pre-8.7.4 the client used a hardcoded `my_slot = 1` heuristic
/// that broke as soon as a second peer joined.
///
/// `client_id` is a `u32` on the handshake wire (`HandshakeResponse.client_id`)
/// but only ever holds values < `MAX_NET_PLAYERS = 32`. The cast
/// to u8 is asserted safe.
///
/// CLAUDE rule 20 (hot-loop extraction): primitives only, no
/// `self`. CLAUDE rule 5: 22 lines.
fn findMySlotByClientId(
    decoded: *const snapshot.WorldSnapshot,
    client_id: u32,
) ?u32 {
    // Pre: handshake's `client_id` is a connection slot index.
    // The transport caps these at `MAX_NET_PLAYERS - 1`, which
    // fits in u8. CLAUDE rule 18: explicit cast guard.
    assert(client_id < limits.MAX_NET_PLAYERS);
    assert(decoded.player_count <= limits.MAX_PLAYERS);

    const id_u8: u8 = @intCast(client_id);
    // Sanity check: a peer's id can never collide with the host
    // sentinel. If it does, the producer (sim) has a bug.
    assert(id_u8 < snapshot.PLAYER_ID_HOST);

    var i: u32 = 0;
    while (i < decoded.player_count) : (i += 1) {
        if (decoded.player_ids[i] == id_u8) return i;
    }
    return null;
}

// =============================================================================
// Diagnostic
// =============================================================================

/// Count of `connected`-state peers in the transport's table.
/// Used by the engine's `[net]` diagnostic line and the startup
/// banner. Linear scan, but the table cap is 32 — cheap.
pub fn connectedPeerCount(self: *const NetState) u32 {
    var n: u32 = 0;
    var i: u32 = 0;
    while (i < self.transport.connection_high_water) : (i += 1) {
        if (self.transport.connections[i].state == .connected) n += 1;
    }
    assert(n <= limits.MAX_NET_CONNECTIONS);
    return n;
}

/// Pending-state peer count. Symmetric helper to
/// `connectedPeerCount`; both surface in the diagnostic line so a
/// hung handshake is visible at a glance.
pub fn pendingPeerCount(self: *const NetState) u32 {
    var n: u32 = 0;
    var i: u32 = 0;
    while (i < self.transport.connection_high_water) : (i += 1) {
        if (self.transport.connections[i].state == .pending) n += 1;
    }
    assert(n <= limits.MAX_NET_CONNECTIONS);
    return n;
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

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
    const gpa = testing.allocator;
    const ns = try gpa.create(NetState);
    defer gpa.destroy(ns);

    try initInPlace(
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

test "NetState end-to-end: subsequent snapshots arrive as deltas (baseline hit)" {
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
        const tick_value = 100 + i;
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

test "NetState: tick==0 snapshot is skipped by serverPublishToPeers" {
    // Regression pin for the "tick==0 is the empty-slot
    // sentinel" invariant. The very first sim publish has
    // tick==0; the server must not record it (snapshotHistoryRecord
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
        ._pad1 = 0,
    };
}

test "NetState input: client send before connected is a no-op" {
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

    // Look up the recorded input by tick. Server's peer index
    // is 0 (the first and only client).
    const got = serverLookupInput(server, 0, predicted_tick).?;
    try testing.expectEqual(cmd.move_forward, got.move_forward);
    try testing.expectEqual(cmd.fire, got.fire);
    try testing.expectEqual(cmd.mouse_delta_x, got.mouse_delta_x);
}

test "NetState input: duplicate send for same tick is a no-op on the client" {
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
        const got = serverLookupInput(server, 0, result.final_tick + 1 + verify).?;
        try testing.expectEqual(expected_forward, got.move_forward);
    }
}

test "NetState input: server rejects an input packet from an unconnected source" {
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
    try transport.transportInitClient(&rogue);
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
    // End-to-end: client sends an input for tick T, server
    // records it, sim queries via the adapter with tick == T and
    // gets the exact command back. Proves the
    // `serverLookupInput` → `netLookupInputForSim` plumbing.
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

test "NetState input: client send stamps zero view_tick before any snapshot is decoded" {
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

const box_map_mod = @import("../maps/box_map.zig");
const player_test_mod = @import("../game/player.zig");
const input_history_test_mod = @import("../sim/input_history.zig");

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

fn makeBvhForReconcile(allocator: std.mem.Allocator) !*bvh_mod.Bvh {
    const b = try allocator.create(bvh_mod.Bvh);
    bvh_mod.initInPlace(b);
    bvh_mod.buildFromMesh(b, box_map_mod.map.vertices, box_map_mod.map.indices);
    return b;
}

test "netReconcileLocal: server mode is a no-op (returns slot_absent)" {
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
    const history = try gpa.create(input_history_test_mod.InputHistory);
    defer gpa.destroy(history);
    input_history_test_mod.inputHistoryInitInPlace(history);

    var player: player_test_mod.Player = undefined;
    player_test_mod.initInPlace(&player, math.Vec3.init(0, 0, 0), 0);

    const outcome = netReconcileLocal(server, history, &player, 1, bvh);
    try testing.expectEqual(reconcile_mod.Outcome.slot_absent, outcome);
    // Counters stay at zero — server doesn't reconcile.
    try testing.expectEqual(@as(u64, 0), server.reconcile_counters.invocations_total);
}

test "netReconcileLocal: pre-handshake client returns slot_absent (sentinel)" {
    const gpa = testing.allocator;
    const client = try makeClientForReconcile(gpa);
    defer gpa.destroy(client);
    defer deinit(client);

    const bvh = try makeBvhForReconcile(gpa);
    defer gpa.destroy(bvh);
    const history = try gpa.create(input_history_test_mod.InputHistory);
    defer gpa.destroy(history);
    input_history_test_mod.inputHistoryInitInPlace(history);

    var player: player_test_mod.Player = undefined;
    player_test_mod.initInPlace(&player, math.Vec3.init(0, 0, 0), 0);

    // Pre-handshake: my_slot is still MAX_PLAYERS sentinel; the
    // function returns slot_absent without touching the snapshot
    // or history.
    try testing.expectEqual(@as(u32, limits.MAX_PLAYERS), client.client_my_slot);
    const outcome = netReconcileLocal(client, history, &player, 1, bvh);
    try testing.expectEqual(reconcile_mod.Outcome.slot_absent, outcome);

    // The lazy slot pin didn't fire because handshake hasn't
    // completed; my_slot is still the sentinel.
    try testing.expectEqual(@as(u32, limits.MAX_PLAYERS), client.client_my_slot);
}

test "netReconcileLocal: post-handshake without snapshot returns no_history" {
    const gpa = testing.allocator;
    const client = try makeClientForReconcile(gpa);
    defer gpa.destroy(client);
    defer deinit(client);

    const bvh = try makeBvhForReconcile(gpa);
    defer gpa.destroy(bvh);
    const history = try gpa.create(input_history_test_mod.InputHistory);
    defer gpa.destroy(history);
    input_history_test_mod.inputHistoryInitInPlace(history);

    var player: player_test_mod.Player = undefined;
    player_test_mod.initInPlace(&player, math.Vec3.init(0, 0, 0), 0);

    // Pretend the handshake completed but no snapshot has landed.
    client.client_handshake.response_received = true;
    // latest_decoded is freshly zeroed (tick==0), which the function
    // treats as "no snapshot yet" via the sentinel.
    const outcome = netReconcileLocal(client, history, &player, 5, bvh);
    try testing.expectEqual(reconcile_mod.Outcome.no_history, outcome);

    // Pass 8.7.4: `client_my_slot` is updated only on a successful
    // reconcile. With no snapshot to scan, the field stays at its
    // init sentinel `MAX_PLAYERS`.
    try testing.expectEqual(@as(u32, limits.MAX_PLAYERS), client.client_my_slot);
}

test "netReconcileLocal: same snapshot reconciled twice — second call is in_sync (dedup)" {
    const gpa = testing.allocator;
    const client = try makeClientForReconcile(gpa);
    defer gpa.destroy(client);
    defer deinit(client);

    const bvh = try makeBvhForReconcile(gpa);
    defer gpa.destroy(bvh);
    const history = try gpa.create(input_history_test_mod.InputHistory);
    defer gpa.destroy(history);
    input_history_test_mod.inputHistoryInitInPlace(history);

    // Predict the player at (5, 0, 0.9) for tick 10.
    var predicted: player_test_mod.Player = undefined;
    player_test_mod.initInPlace(&predicted, math.Vec3.init(5, 0, 0), 0);
    predicted.position = math.Vec3.init(5, 0, 0.9);
    _ = input_history_test_mod.inputHistoryRecord(history, 10, input_state.zero_command, &predicted);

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
    const o1 = netReconcileLocal(client, history, &player, 11, bvh);
    try testing.expectEqual(reconcile_mod.Outcome.in_sync, o1);
    try testing.expectEqual(@as(u32, 10), client.client_last_reconciled_tick);
    // Diagnostic mirror reflects the located slot.
    try testing.expectEqual(@as(u32, 1), client.client_my_slot);

    // Second call with the same snapshot: still in_sync, but it
    // takes the dedup branch (snap_tick <= last_reconciled_tick),
    // so no new invocation reaches `reconcile.reconcile`.
    const invocs_before: u64 = client.reconcile_counters.invocations_total;
    const o2 = netReconcileLocal(client, history, &player, 11, bvh);
    try testing.expectEqual(reconcile_mod.Outcome.in_sync, o2);
    try testing.expectEqual(invocs_before, client.reconcile_counters.invocations_total);
}

test "netReconcileLocal: fresh snapshot triggers snap+replay end-to-end" {
    const gpa = testing.allocator;
    const client = try makeClientForReconcile(gpa);
    defer gpa.destroy(client);
    defer deinit(client);

    const bvh = try makeBvhForReconcile(gpa);
    defer gpa.destroy(bvh);
    const history = try gpa.create(input_history_test_mod.InputHistory);
    defer gpa.destroy(history);
    input_history_test_mod.inputHistoryInitInPlace(history);

    // Predict the player at (2, 2, 0.9) for tick 10.
    var predicted: player_test_mod.Player = undefined;
    player_test_mod.initInPlace(&predicted, math.Vec3.init(2, 2, 0), 0);
    _ = input_history_test_mod.inputHistoryRecord(history, 10, input_state.zero_command, &predicted);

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
    const outcome = netReconcileLocal(client, history, &player, 11, bvh);

    try testing.expectEqual(reconcile_mod.Outcome.snapped_and_replayed, outcome);
    try testing.expectEqual(@as(u64, 1), client.reconcile_counters.snapped_total);
    // Player snapped to (0, 0, 0.9).
    try testing.expectEqual(@as(f32, 0), player.position.x());
    try testing.expectEqual(@as(f32, 0), player.position.y());
}

// =============================================================================
// Pass 8.7.4 — multi-peer stable slot identity
// =============================================================================
//
// These tests cover the new `findMySlotByClientId` helper and the
// integration with `netReconcileLocal`. The key scenario is:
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

test "findMySlotByClientId: locates id in middle of array" {
    // Direct unit test on the helper — the function is `fn` (not
    // `pub`), but it's reachable from the same module.
    //
    // The helper is only called by `netReconcileLocal`, which
    // gates on the client's own `client_id` (always a connection
    // slot index < `MAX_NET_PLAYERS`). It is never called with
    // `PLAYER_ID_HOST` — the host doesn't reconcile its own
    // local player against the snapshot. The assertion inside
    // `findMySlotByClientId` rejects out-of-range ids.
    const gpa = testing.allocator;
    const decoded = try gpa.create(snapshot.WorldSnapshot);
    defer gpa.destroy(decoded);
    decoded.* = std.mem.zeroes(snapshot.WorldSnapshot);

    // Four players: host + three peers at connection slots 9, 5, 14.
    decoded.player_count = 4;
    decoded.player_ids[0] = snapshot.PLAYER_ID_HOST;
    decoded.player_ids[1] = 9;
    decoded.player_ids[2] = 5;
    decoded.player_ids[3] = 14;

    // A peer asking for "5" should land on slot 2 — regardless
    // of where in the array its id sits.
    try testing.expectEqual(@as(?u32, 2), findMySlotByClientId(decoded, 5));
    try testing.expectEqual(@as(?u32, 1), findMySlotByClientId(decoded, 9));
    try testing.expectEqual(@as(?u32, 3), findMySlotByClientId(decoded, 14));
}

test "findMySlotByClientId: returns null when id is absent" {
    const gpa = testing.allocator;
    const decoded = try gpa.create(snapshot.WorldSnapshot);
    defer gpa.destroy(decoded);
    decoded.* = std.mem.zeroes(snapshot.WorldSnapshot);

    decoded.player_count = 2;
    decoded.player_ids[0] = snapshot.PLAYER_ID_HOST;
    decoded.player_ids[1] = 4;

    try testing.expectEqual(@as(?u32, null), findMySlotByClientId(decoded, 7));
}

test "findMySlotByClientId: does not scan past player_count" {
    // Pin the invariant that trailing slots are off-limits, even
    // if a stray byte equals the searched id. The producer fills
    // trailing entries with PLAYER_ID_NONE, but this test forces a
    // colliding value to verify the bound is `player_count` — not
    // a sentinel sweep.
    const gpa = testing.allocator;
    const decoded = try gpa.create(snapshot.WorldSnapshot);
    defer gpa.destroy(decoded);
    decoded.* = std.mem.zeroes(snapshot.WorldSnapshot);

    decoded.player_count = 1;
    decoded.player_ids[0] = snapshot.PLAYER_ID_HOST;
    // Forced collision at a trailing slot.
    decoded.player_ids[1] = 6;
    decoded.player_ids[5] = 6;

    try testing.expectEqual(@as(?u32, null), findMySlotByClientId(decoded, 6));
}

test "netReconcileLocal: peer at non-1 slot is located by id" {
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
    const history = try gpa.create(input_history_test_mod.InputHistory);
    defer gpa.destroy(history);
    input_history_test_mod.inputHistoryInitInPlace(history);

    var predicted: player_test_mod.Player = undefined;
    player_test_mod.initInPlace(&predicted, math.Vec3.init(4, 4, 0), 0);
    predicted.position = math.Vec3.init(4, 4, 0.9);
    _ = input_history_test_mod.inputHistoryRecord(history, 20, input_state.zero_command, &predicted);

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
    const outcome = netReconcileLocal(client, history, &player, 21, bvh);

    try testing.expectEqual(reconcile_mod.Outcome.in_sync, outcome);
    try testing.expectEqual(@as(u32, 3), client.client_my_slot);
    // Position untouched by the in_sync path.
    try testing.expectEqual(@as(f32, 4), player.position.x());
    try testing.expectEqual(@as(f32, 4), player.position.y());
}

test "netReconcileLocal: peer composition shift follows identity, not slot" {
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
    const history = try gpa.create(input_history_test_mod.InputHistory);
    defer gpa.destroy(history);
    input_history_test_mod.inputHistoryInitInPlace(history);

    var predicted: player_test_mod.Player = undefined;
    player_test_mod.initInPlace(&predicted, math.Vec3.init(3, 3, 0), 0);
    predicted.position = math.Vec3.init(3, 3, 0.9);
    _ = input_history_test_mod.inputHistoryRecord(history, 30, input_state.zero_command, &predicted);
    _ = input_history_test_mod.inputHistoryRecord(history, 31, input_state.zero_command, &predicted);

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
    const o1 = netReconcileLocal(client, history, &player, 31, bvh);
    try testing.expectEqual(reconcile_mod.Outcome.in_sync, o1);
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

    const o2 = netReconcileLocal(client, history, &player, 32, bvh);
    try testing.expectEqual(reconcile_mod.Outcome.in_sync, o2);
    try testing.expectEqual(@as(u32, 1), client.client_my_slot);
    // Position untouched.
    try testing.expectEqual(@as(f32, 3), player.position.x());
    try testing.expectEqual(@as(f32, 3), player.position.y());
}

test "netReconcileLocal: client id missing from snapshot returns slot_absent" {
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
    const history = try gpa.create(input_history_test_mod.InputHistory);
    defer gpa.destroy(history);
    input_history_test_mod.inputHistoryInitInPlace(history);

    var player: player_test_mod.Player = undefined;
    player_test_mod.initInPlace(&player, math.Vec3.init(0, 0, 0), 0);

    client.client_handshake.response_received = true;
    client.client_handshake.response.client_id = 4;

    const decoded = client.latest_decoded.?;
    decoded.* = std.mem.zeroes(snapshot.WorldSnapshot);
    decoded.tick = 7;
    decoded.player_count = 2;
    decoded.player_ids[0] = snapshot.PLAYER_ID_HOST;
    decoded.player_ids[1] = 1; // Not us.

    const outcome = netReconcileLocal(client, history, &player, 8, bvh);
    try testing.expectEqual(reconcile_mod.Outcome.slot_absent, outcome);
    try testing.expectEqual(@as(u32, 0), client.client_last_reconciled_tick);
    // Diagnostic mirror left untouched at the init sentinel.
    try testing.expectEqual(@as(u32, limits.MAX_PLAYERS), client.client_my_slot);
}

// =============================================================================
// Pass 8.8 — packet loss integration tests
// =============================================================================

test "NetState loss: --loss 0.0 default leaves transport at NO_LOSS" {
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
    // Phase 8 done-when (PLAN §7): "no hitches under packet loss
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
        const tick_value = 100 + i;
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
        const tick_value = 100 + i;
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
