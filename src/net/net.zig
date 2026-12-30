//! Per-engine network orchestrator.
//!
//! Joins the transport, handshake, and snapshot-delta pieces into
//! one struct the engine drives per sim tick:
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
//! still call `record`/`lookup` without conditional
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
//!      handshake retransmits.
//!   3. Runs `transportTimeoutSweep` to disconnect silent peers. A
//!      client whose server went silent joins again from a new socket.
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

const limits = @import("../limits.zig");
const snapshot = @import("../core/snapshot.zig");

const baseline_ring = @import("baseline_ring.zig");
const cli = @import("cli.zig");
const combat_log = @import("../sim/combat_log.zig");
const handshake = @import("handshake.zig");
const grenade = @import("../sim/systems/grenade.zig");
const hit_feed = @import("hit_feed.zig");
const match_board = @import("match_board.zig");
const teams = @import("../sim/teams.zig");
const input_ring = @import("input_ring.zig");
const snapshot_delta = @import("snapshot_delta.zig");
const snapshot_history = @import("snapshot_history.zig");
const reconcile = @import("reconcile.zig");
const transport = @import("transport.zig");
const sections = @import("sections.zig");
const sim_network = @import("sim_network.zig");

// Role-specific orchestration lives in sibling files; `net.zig`
// owns `NetState` and dispatches into them from `netTick`. The
// public entry points are re-exported at the bottom of this file
// so external callers keep importing a single `net` module.
const server = @import("server.zig");
const client = @import("client.zig");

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
    /// Client: snapshot deltas dropped because their tick was not newer
    /// than `latest_decoded_tick`: duplicates, and deltas the network
    /// reordered behind a newer one. Expected under jitter; not errors.
    deltas_dropped_stale_total: u64,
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
    /// Inputs labelled further ahead of the server than the ring is long.
    inputs_dropped_early_total: u64,
    /// Server: input packets received with a tick the ring
    /// already had. Same per-peer / aggregate split as stale.
    inputs_dropped_duplicate_total: u64,
    /// Server: input packets received from connected peers for
    /// `tick == 0`. Should be zero in v1 (clients never predict
    /// tick 0); non-zero indicates a buggy or hostile peer.
    inputs_dropped_tick_zero_total: u64,
    /// Server: peer-ticks simulated with that tick's own input.
    input_lookups_hit_total: u64,
    /// Server: peer-ticks with no input for the tick, which carry the
    /// peer's last command forward. Lost packets land here, and so
    /// does every input that arrives after its tick was simulated.
    input_lookups_missed_total: u64,
    /// Client: one-tick timing corrections taken (extra or stall),
    /// and forward jumps. A steady link settles to a few of each.
    tick_corrections_total: u64,
    tick_jumps_total: u64,
    /// Client: times the server went silent and we set out to rejoin.
    reconnects_total: u64,
    /// Client: a rejoin found no socket to use. Tried again next tick.
    reopen_errors_total: u64,
};

/// One sent input: the transport sequence it went out under and the
/// tick it was labelled with. Tick 0 marks an empty entry.
pub const InputSend = struct {
    sequence: u32,
    tick: u32,
};

/// What the client's sim owner should do to its tick count this step,
/// from `clientTakeTickCorrection`.
pub const TickCorrection = union(enum) {
    none,
    /// Simulate one more tick than the clock says.
    run_extra,
    /// Simulate one fewer tick than the clock says.
    stall,
    /// Renumber: add this many to the tick index without simulating.
    jump: u32,
    /// Renumber: go back to this tick (`tick.simRewind`). The server's
    /// clock is far behind, because it started after this client did.
    rewind: u32,
};

/// Client input-timing state (see `limits.INPUT_SLACK_*`).
pub const InputTiming = struct {
    /// Ring of recent input sends, indexed by `sequence & mask`.
    sends: [limits.INPUT_SEND_LOG_ENTRIES]InputSend,
    /// Smallest slack seen in the current window, in ticks.
    slack_min_ticks: i32,
    samples: u32,
    /// Samples to ignore after a correction: those snapshots were
    /// already in flight and still measure the old lead.
    samples_to_skip: u32,
    /// Corrections still to hand out: > 0 extra ticks, < 0 stalls.
    pending_ticks: i32,
    pending_jump_ticks: u32,
    /// Tick to go back to, or 0. No input is sent until that is done.
    pending_rewind_tick: u32,
    /// First packet sent after the last jump. Inputs before it carry the
    /// old numbering, so they say nothing about the new lead.
    jump_sequence: u32,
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
///   * `hit_feeds[32]`        ≈ 41 KiB, `hits_heard` ≈ 8 KiB
///   * `throws_heard`         ≈ 3 KiB
///   * counters + bookkeeping ≈ 128 B
///
/// Total: ~71 KiB inline, so it lives on the heap itself. The `SnapshotHistory` (≈ 4.8 MiB) and
/// the client's `latest_decoded` (≈ 75 KiB) live behind heap
/// pointers; CLAUDE rule 14 (no >50 KiB structs on the stack).
pub const PeerWish = struct { side: ?teams.Side, tick: u32 };

const HEADS_BYTES: u32 = sections.HEAD_BYTES * std.enums.values(sections.Kind).len;
const WIRE_BYTES: u32 = snapshot_delta.MAX_DELTA_BYTES + match_board.BOARD_BYTES + hit_feed.MAX_FEED_BYTES + limits.MAX_NEWS_BYTES + limits.MAX_TERRAIN_BYTES + HEADS_BYTES;

comptime {
    // A full server has no room for what a game adds. A game that adds
    // something has fewer players: all the hogs, their host and the guests.
    const spare = limits.MAX_PACKET_PAYLOAD_BYTES - match_board.BOARD_BYTES - hit_feed.MAX_FEED_BYTES - HEADS_BYTES;
    assert(snapshot_delta.MAX_DELTA_BYTES <= spare);
    assert(snapshot_delta.deltaBytesMax(limits.MAX_HOGS + 1 + limits.MAX_HUNTERS) + limits.MAX_NEWS_BYTES + limits.MAX_TERRAIN_BYTES <= spare);
}

/// How far a peer is with something that is sent until it has arrived.
/// `sent_tick` is the snapshot that first carried it, 0 before that. Every
/// later one carries it too, so confirming any of them will do.
pub const Told = struct {
    sent_tick: u32 = 0,
    known: bool = false,
};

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

    // -- Hits ------------------------------------------------------------
    /// Server: what each peer has yet to confirm, by connection slot, and
    /// how far into the simulation's combat log they reach.
    hit_feeds: [limits.MAX_NET_CONNECTIONS]hit_feed.HitFeed,
    fight_seen: u64,
    throws_seen: u64,
    /// Client: the hits received, by the server's slots, and how many of
    /// them the simulation has taken in.
    hits_heard: combat_log.CombatLog,
    hits_taken: u64,
    /// Client: the same for everybody else's grenades.
    throws_heard: grenade.ThrowLog,
    throws_taken: u64,
    /// Client: the number of the first event not received yet.
    hit_next: u32,

    // -- Match -----------------------------------------------------------
    /// Server: the match as of the last tick, for the next snapshot.
    /// Client: the match as the server told it, by the server's slots.
    board: teams.Board,
    /// Client: the snapshot `board` is from, 0 before the first.
    board_tick: u32,
    /// What the game itself has to say, which only the game can read. Server:
    /// as of the last tick. Client: as of the newest snapshot, empty before
    /// the first. A game without news leaves it empty.
    news: [limits.MAX_NEWS_BYTES]u8,
    news_len: u8,
    /// What the game is played on, for a game that changes that. It is too
    /// long to say again and again. Server: as of the last tick. Client: the
    /// newest received, which may be a little ahead of the news.
    terrain: [limits.MAX_TERRAIN_BYTES]u8,
    terrain_len: u16,
    /// Server: how far each peer is with it, by connection slot.
    terrain_told: [limits.MAX_NET_CONNECTIONS]Told,

    /// The side the player at this machine wishes for, on a client or a
    /// server. It outlives a lost connection.
    side_wish: ?teams.Side,
    /// Server: the same for each peer, by connection slot, and the tick of
    /// the input that said so. An older one that arrives late does not count.
    peer_wishes: [limits.MAX_NET_CONNECTIONS]PeerWish,
    /// Server only: the newest snapshot tick each peer has confirmed. Bounds
    /// the moment its shots may claim, see `limits.MAX_VIEW_LAG_TICKS`.
    peer_seen_ticks: [limits.MAX_NET_CONNECTIONS]u32,

    // -- Heap-allocated payloads ----------------------------------------
    /// Engine-level snapshot history keyed by tick. Server records
    /// every published snapshot into it; encoder reads it via
    /// `pickBaseline`. Allocated on both server and client to keep
    /// `netTick` branch-free at the record site — the client just
    /// never calls record. ≈ 4.8 MiB heap.
    history: *snapshot_history.SnapshotHistory,

    /// Client only: the most recently decoded server snapshot.
    /// Heap-allocated (~75 KiB; CLAUDE rule 14). Server leaves
    /// this `null`. A future client-prediction pass will turn
    /// this into a ring keyed by `server_tick` so reconciliation
    /// can replay inputs from the matching tick.
    latest_decoded: ?*snapshot.WorldSnapshot,
    /// Client only: where the next snapshot decodes. `decodeDelta`
    /// writes its output before it has validated the whole body, so
    /// decoding straight into `latest_decoded` could leave it
    /// half-written on a malformed packet. On success the two
    /// pointers swap. Heap-allocated (~75 KiB) beside it; server: null.
    decode_scratch: ?*snapshot.WorldSnapshot,

    // -- Reusable wire buffers (avoid `[1400]u8` stack frames on the   -
    //    hot path; CLAUDE rule 14) -------------------------------------
    /// Buffer for a snapshot's sections. It would hold all of them at their
    /// largest, which no packet does (see the `comptime` block above).
    wire_buf: [WIRE_BYTES]u8 align(8),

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

    /// Server: tick of the last snapshot sent to peers. Sends wait
    /// until the published snapshot is `SNAPSHOT_SEND_INTERVAL_TICKS`
    /// newer, keyed on the snapshot's tick rather than the call, so a
    /// caller that publishes every render frame neither resends a
    /// snapshot nor skips one when a frame ran two ticks.
    last_sent_snapshot_tick: u32,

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
    /// This is a *reporting* surface only: the reconciler computes
    /// the slot fresh on each call by scanning
    /// `WorldSnapshot.player_ids[]`, so a stale value here never
    /// influences correctness. The diagnostic line surfaces it to
    /// give operators a visible "where do I think I am" indicator
    /// without dumping the full snapshot.
    ///
    /// Initialised to `MAX_PLAYERS` as a sentinel "never located";
    /// stays at that value until the first successful reconcile, and
    /// at the last located slot if a later snapshot doesn't contain
    /// the client (a brief transient during a re-handshake).
    client_my_slot: u32,

    /// Client only — last snapshot tick that `netReconcileLocal`
    /// ran against. 0 means "never reconciled";
    /// updated by the engine's reconcile call so a subsequent
    /// call with the same snapshot is a no-op.
    ///
    /// Without this, the engine would re-reconcile the same
    /// snapshot on every frame between snapshot arrivals — a
    /// wasted comparison every frame, harmless but noisy in the
    /// diagnostics. The dedup keeps reconcile_counters honest.
    client_last_reconciled_tick: u32,

    /// Client only — reconciliation diagnostic
    /// counters. Owned by net (rather than `reconcile.zig`'s
    /// own ephemeral struct) so the `[net]` line can surface
    /// them every diagnostic interval without a parallel
    /// engine-side cache. Server / offline modes leave these
    /// at zero.
    reconcile_counters: reconcile.Counters,

    /// Client only — how far ahead of the server to run.
    input_timing: InputTiming,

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
/// CLAUDE rule 5: the role-specific transport and handshake setup
/// are extracted into `initTransport` / `initHandshake` leaves so
/// this stays a flat sequence of allocation steps (rule 5/20).
pub fn initInPlace(
    self: *NetState,
    gpa: std.mem.Allocator,
    config: cli.Config,
    now_tick: u32,
) InitError!void {
    assert(config.mode != .offline);
    return initInPlaceOn(self, gpa, config, now_tick, null);
}

/// `initInPlace` over a deterministic simulated network instead of a
/// UDP socket (`net/sim_network.zig`), for the VOPR and for net tests
/// that must replay exactly. `config.listen_endpoint.host_port` still
/// picks the server's port; the host address comes from the network.
pub fn initInPlaceSimulated(
    self: *NetState,
    gpa: std.mem.Allocator,
    config: cli.Config,
    now_tick: u32,
    network: *sim_network.SimNetwork,
) InitError!void {
    assert(config.mode != .offline);
    return initInPlaceOn(self, gpa, config, now_tick, network);
}

noinline fn initInPlaceOn(
    self: *NetState,
    gpa: std.mem.Allocator,
    config: cli.Config,
    now_tick: u32,
    network: ?*sim_network.SimNetwork,
) InitError!void {
    // The engine never opens a network for offline play.
    assert(config.mode != .offline);

    self.gpa = gpa;
    self.mode = config.mode;
    self.last_tick = now_tick;
    self.last_send_tick = 0;
    self.last_sent_snapshot_tick = 0;
    self.counters = std.mem.zeroes(Counters);

    // 1. Transport: bind the socket for the role and install any
    //    synthetic packet loss.
    try initTransport(self, config, network);
    errdefer transport.transportDeinit(&self.transport);

    // 2. Reset every per-peer baseline ring, so a new slot starts clean.
    var i: u32 = 0;
    while (i < limits.MAX_NET_CONNECTIONS) : (i += 1) {
        baseline_ring.init(&self.baseline_rings[i]);
        self.hit_feeds[i].init();
    }
    self.terrain_told = @splat(.{});
    self.fight_seen = 0;
    self.throws_seen = 0;
    self.hits_heard.initInPlace();
    self.hits_taken = 0;
    self.throws_heard.initInPlace();
    self.throws_taken = 0;
    self.side_wish = config.side;

    // 3. SnapshotHistory — heap-allocated on both server and client
    //    (see field doc).
    self.history = try gpa.create(snapshot_history.SnapshotHistory);
    errdefer gpa.destroy(self.history); // `forgetConnection` empties it below.

    // 4. Client only: the decoded snapshot and its decode scratch.
    self.latest_decoded = null;
    self.decode_scratch = null;
    if (config.mode == .client) try initDecodeBuffers(self, gpa);
    errdefer if (config.mode == .client) {
        gpa.destroy(self.latest_decoded.?);
        gpa.destroy(self.decode_scratch.?);
    };

    // 4b. Per-peer input rings. Only a server fills them, but both sides
    //     allocate them so the receive paths need no branch.
    self.input_rings = try gpa.create([limits.MAX_NET_CONNECTIONS]input_ring.InputRing);
    errdefer gpa.destroy(self.input_rings);
    var ring_i: u32 = 0;
    while (ring_i < limits.MAX_NET_CONNECTIONS) : (ring_i += 1) {
        input_ring.inputRingInitInPlace(&self.input_rings[ring_i]);
    }
    client.forgetConnection(self);
    self.reconcile_counters = .{};

    // 5. Handshake: pin the server config, or allocate the server
    //    slot and send the client's first request.
    try initHandshake(self, config, now_tick);

    // Post-init read-back (CLAUDE rule 3): networking is active and
    // the reconciliation sentinel is at "slot never located".
    assert(self.mode != .offline);
    assert(self.client_my_slot == limits.MAX_PLAYERS);
}

fn initDecodeBuffers(self: *NetState, gpa: std.mem.Allocator) InitError!void {
    assert(self.mode == .client);
    assert(self.latest_decoded == null);
    // Two allocations, not one `[2]`: the pointers swap on every
    // decode, so `deinit` frees each through its current owner.
    const decoded = try gpa.create(snapshot.WorldSnapshot);
    errdefer gpa.destroy(decoded);
    decoded.* = std.mem.zeroes(snapshot.WorldSnapshot);
    const scratch = try gpa.create(snapshot.WorldSnapshot);
    errdefer gpa.destroy(scratch);
    scratch.* = std.mem.zeroes(snapshot.WorldSnapshot);
    self.latest_decoded = decoded;
    self.decode_scratch = scratch;
}

/// Bind the transport for the configured role and install synthetic
/// packet loss if the CLI requested it. Leaf extracted from
/// `initInPlace` (CLAUDE rule 5/20) so the parent stays a flat list
/// of steps and the `.offline => unreachable` arm lives in one place.
fn initTransport(
    self: *NetState,
    config: cli.Config,
    network: ?*sim_network.SimNetwork,
) InitError!void {
    assert(config.mode != .offline);
    // Server binds the configured endpoint; client binds 0.0.0.0:0
    // (kernel-assigned ephemeral source port). A simulated network
    // stands in for the socket with the same ports.
    if (network) |simulated| {
        switch (config.mode) {
            .server => transport.transportInitSimulated(&self.transport, .server, simulated, config.listen_endpoint.host_port),
            .client => transport.transportInitSimulated(&self.transport, .client, simulated, 0),
            .offline => unreachable,
        }
    } else switch (config.mode) {
        .server => transport.transportInitServer(&self.transport, config.listen_endpoint) catch
            return InitError.TransportFailed,
        .client => transport.transportInitClient(&self.transport) catch
            return InitError.TransportFailed,
        .offline => unreachable,
    }

    if (config.mode == .server) {
        self.transport.connection_first = config.beast_slots;
        self.transport.connection_limit = if (config.beast_slots > 0) config.beast_slots + limits.MAX_HUNTERS else cli.firstBotSlot(&config);
    }

    // Install synthetic packet loss if the CLI configured a non-zero
    // rate. The transport defaults to `NO_LOSS`, so a zero fraction
    // skips this. Each role seeds with `LOSS_DEFAULT_SEED ^ mode_bit`
    // so server and client on the same machine produce *different*
    // drop patterns — a same-seed pair would drop the same N-th
    // packet in each direction, biasing tests that ping both ends.
    if (config.loss_fraction > 0.0) {
        const mode_bit: u64 = if (config.mode == .server) 1 else 0;
        const cfg = transport.lossConfigFromFraction(
            config.loss_fraction,
            transport.LOSS_DEFAULT_SEED ^ mode_bit,
        );
        transport.transportSetLoss(&self.transport, cfg);
    }
}

/// Initialise the role-specific handshake context. Leaf extracted
/// from `initInPlace` (CLAUDE rule 5/20). Server pins the config;
/// client also allocates the server's connection slot and queues
/// the first `handshake_request`.
fn initHandshake(self: *NetState, config: cli.Config, now_tick: u32) InitError!void {
    self.peer_wishes = @splat(.{ .side = null, .tick = 0 });
    self.peer_seen_ticks = @splat(0);
    assert(config.mode != .offline);
    var terms = handshake.DEFAULT_CONFIG;
    terms.map = config.map_card;
    switch (config.mode) {
        .server => handshake.serverInit(
            &self.server_handshake,
            &self.transport,
            terms,
        ),
        .client => handshake.clientInit(
            &self.client_handshake,
            &self.transport,
            config.connect_endpoint,
            terms,
            now_tick,
        ) catch return InitError.ClientSlotAllocFailed,
        .offline => unreachable,
    }
}

/// Tear down a `NetState`. Closes the socket, frees the heap
/// allocations.
pub fn deinit(self: *NetState) void {
    // `deinit` only runs on an instantiated (non-offline) state —
    // the offline path never allocates a `NetState` (CLAUDE rule 3).
    assert(self.mode != .offline);
    transport.transportDeinit(&self.transport);
    if (self.latest_decoded) |buf| {
        self.gpa.destroy(buf);
        self.latest_decoded = null;
    }
    if (self.decode_scratch) |buf| {
        self.gpa.destroy(buf);
        self.decode_scratch = null;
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
                server.serverHandler,
            );
        },
        .client => {
            _ = transport.transportPollOnce(
                &self.transport,
                now_tick,
                @ptrCast(self),
                client.clientHandler,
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
    if (self.mode == .client) client.clientRejoinIfLost(self, now_tick);

    // 4. Server: ship the latest snapshot to every connected peer.
    if (self.mode == .server) {
        if (latest_snapshot) |snap| {
            server.serverPublishToPeers(self, snap, now_tick);
        }
    }
}

// =============================================================================
// Public API re-exports
// =============================================================================
//
// The server- and client-role orchestration moved to `server.zig`
// and `client.zig`. Re-export the public entry points here so the
// module's surface is unchanged for external callers (`engine`, the
// bot-soak harness) and the test suite — they keep importing a single
// `net` module and calling `net.<fn>`.

pub const serverNoteFight = server.serverNoteFight;
pub const serverNoteMatch = server.serverNoteMatch;
pub const serverNoteNews = server.serverNoteNews;
pub const serverNoteTerrain = server.serverNoteTerrain;
pub const serverPassWishes = server.serverPassWishes;
pub const serverPublishToPeers = server.serverPublishToPeers;
pub const netLookupInputForSim = server.netLookupInputForSim;

pub const clientSendInput = client.clientSendInput;
pub const clientSendRecentInputs = client.clientSendRecentInputs;
pub const clientTakeTickCorrection = client.clientTakeTickCorrection;
pub const clientPlayer = client.clientPlayer;
pub const clientNextHit = client.clientNextHit;
pub const clientNextThrow = client.clientNextThrow;
pub const clientBoard = client.clientBoard;
pub const Link = client.Link;
pub const clientLink = client.clientLink;
pub const netReconcileLocal = client.netReconcileLocal;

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
//
// The test suite lives in a sibling `net_test.zig` (CLAUDE rule 24:
// split a module's suite out once it crosses ~1000 production lines).
// Wire it in so `zig build test` still runs it alongside this module.

test {
    _ = @import("net_test.zig");
}
