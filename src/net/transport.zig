//! UDP transport layer: one socket + a fixed-cap connection table.
//!
//! This is the **mechanism**: bind a socket (server or client),
//! drain incoming packets in a bounded loop, parse + validate them,
//! update per-peer ack tracking, and dispatch to a caller-supplied
//! handler. The send path wraps a payload with a header carrying the
//! current outgoing sequence + the per-peer ack pair. Connection
//! lifecycle is managed via explicit `transportCreateConnection` /
//! `transportDisconnect` calls plus the `transportTimeoutSweep`
//! helper.
//!
//! What this layer deliberately does NOT decide:
//!
//!   * **Handshake policy.** "Should an unknown source endpoint get
//!     a connection slot?" lives in `net/handshake.zig`, alongside
//!     the four-message handshake state machine. `pollOnce` hands
//!     the unknown-peer case (conn_index == null) to the caller;
//!     the caller's handler decides whether to accept.
//!
//!   * **Reliability / retransmit.** UDP is best-effort. The
//!     reliable-input + delta-snapshot reconciliation lives above
//!     in `net/snapshot_delta.zig` and `net/reconcile.zig`; this
//!     layer just ack-tracks for the encoder above.
//!
//! Engine wiring lives in `net/net.zig`'s `NetState`, which owns the
//! transport and drives `pollOnce`/`sendTo` from the per-tick
//! pipeline; `server.zig`/`client.zig` supply the packet handlers.
//!
//! Threading: a `Transport` is **not thread-safe**. It is owned by
//! the sim driver: `pollOnce` runs at the top of every sim tick and
//! `sendTo` during the tick. Cross-thread access requires external
//! coordination that we don't pay for here.
//!
//! Allocator: zero. The connection table is a fixed-cap inline array
//! (`MAX_NET_CONNECTIONS = 32`), the parse buffer is stack-allocated
//! per `pollOnce` call, the wire buffer is stack-allocated per
//! `sendTo` call. CLAUDE rule 2 (no allocations after init) is honoured.
//!
//! Stack budget per call: `pollOnce` allocates `MAX_PACKET_BYTES = 1400`
//! bytes for the recv buffer; `sendTo` allocates the same for the wire
//! buffer. Both fit in the macOS thread stack budget (8 MiB main, 512
//! KiB workers — see `CLAUDE.md`
//! rule 14).

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");
const rng = @import("../core/rng.zig");
const socket = @import("../platform/socket.zig");
const packet = @import("packet.zig");
const connection = @import("connection.zig");
const sim_network = @import("sim_network.zig");

// =============================================================================
// Caps
// =============================================================================

/// Hard cap on packets drained per `pollOnce` call. Caps tail
/// latency on the sim thread when a flood arrives — a real app
/// may legitimately have hundreds of packets queued behind a
/// stall, but we want to bound how long a single drain takes
/// (CLAUDE rule 4). With `MAX_PACKET_BYTES = 1400`, draining 256
/// packets reads ~358 KiB per poll. At 64 Hz that's ~22 MiB/s
/// sustained, well above any LAN deathmatch saturation.
///
/// If we ever hit this cap legitimately, the symptom is that the
/// kernel's recv queue keeps growing across ticks. The remedy is
/// to either bump the cap, raise the sim tick rate, or cull
/// incoming traffic at the connection layer (rate limiting).
pub const MAX_DRAIN_PER_POLL: u32 = 256;

// =============================================================================
// Synthetic packet loss
// =============================================================================

/// Configuration for synthetic packet loss on the **send** side.
///
/// Why send-side, not recv-side
/// ----------------------------
/// A real packet loss event is "bits never reach the destination".
/// Modeling that at the source — skip the `sendto` syscall — is
/// the cleanest analogue: no kernel work is wasted, the receiver
/// sees a real gap in the sequence number, and the per-peer
/// ack tracker reacts identically to a real LAN drop. Recv-side
/// loss (drop after `recvfrom` returns) would model a different
/// failure mode (NIC corruption / late-arrival discard) and is
/// not what the "5% drop" target refers to.
///
/// Two transports on loopback each configured with `fraction =
/// 0.05` produces exactly 5% loss in each direction (server
/// drops 5% of its sends to the client, client drops 5% of its
/// sends to the server). That matches what an operator means by
/// "simulate 5% packet loss".
///
/// Threshold encoding
/// ------------------
/// `send_drop_u16` is the drop probability scaled to `u16`: 0 ↔
/// no drops, 65535 ↔ drop every packet. The transport rolls a
/// `u16` from its in-tree xoshiro RNG before each send and drops
/// the packet if `roll < send_drop_u16`. Using a fixed-point
/// integer threshold (instead of a `f32` fraction) keeps the
/// hot-path comparison branch-free and deterministic across
/// micro-architectures — a load-bearing property because the
/// determinism replay harness must produce the same drop pattern
/// on every machine that runs it. CLAUDE rule 15 (explicitly-
/// sized types) reinforces the choice.
///
/// Determinism
/// -----------
/// The RNG is seeded once at `transportSetLoss` and never
/// touched after. Two transports configured with the same seed
/// and the same threshold drop the *N*-th send identically.
/// Operators who want different patterns per run pass distinct
/// seeds via CLI in the future; v1 ships with a fixed default
/// because all integration tests want bit-reproducible drops.
pub const LossConfig = extern struct {
    /// Send-drop threshold. The transport rolls a `u16` per send
    /// and skips the syscall if `roll < send_drop_u16`. `0` is
    /// the no-loss path (the roll is skipped entirely as an
    /// optimisation, so the no-loss case is genuinely zero cost).
    send_drop_u16: u16,

    /// Explicit padding so the struct's wire/in-memory layout
    /// is the same under every alignment regime. CLAUDE rule 21
    /// (buffer bleeds): the padding is zeroed at every init site.
    _pad: [6]u8,

    /// 64-bit seed handed to `rng.initInPlace`. `0` is allowed
    /// — `splitMix64` expands it to a non-trivial state.
    rng_seed: u64,
};

comptime {
    // Pin layout so a future change here lights up the call
    // sites in `cli.zig` and `net.zig` rather than silently
    // drifting.
    assert(@sizeOf(LossConfig) == 16);
    assert(@alignOf(LossConfig) == 8);
}

/// The no-loss config: all-zero. The transport's `initInPlace`
/// installs this as the default; `transportSetLoss` is a no-op
/// until the caller overrides it.
pub const NO_LOSS: LossConfig = .{
    .send_drop_u16 = 0,
    ._pad = @splat(0),
    .rng_seed = 0,
};

/// Default seed used by the CLI when `--loss FRACTION` is given
/// without `--loss-seed`. Pinned so a CI run that hits this path
/// is bit-reproducible across machines. The value is arbitrary;
/// chosen for visibility in a hex dump ("LOSSY-BABE").
pub const LOSS_DEFAULT_SEED: u64 = 0x10551B_ABE_DEC0DED;

/// Convert a probability in `[0.0, 1.0]` into a `LossConfig`.
/// Out-of-range inputs are clamped (`< 0` → `0`, `> 1` → `1`) so
/// a caller bug never produces undefined behaviour in the roll.
///
/// `1.0` rounds to `65536`, which is out of `u16` range; we
/// clamp to `65535` (drop probability 65535/65536 ≈ 99.998%).
/// The remaining 0.002% leak is acceptable for a dev-only
/// feature and keeps the threshold a plain `u16` (CLAUDE rule
/// 15). If a future test wants exact 100% drop, it can pass
/// `send_drop_u16 = 65535` directly to a struct literal and any
/// roll `< 65535` will drop — every roll except `65535` drops,
/// which is one-in-65536 leaks (matching the `1.0` clamp).
///
/// CLAUDE rule 5: 16 lines.
pub fn lossConfigFromFraction(fraction: f32, seed: u64) LossConfig {
    assert(std.math.isFinite(fraction));
    const clamped: f32 = std.math.clamp(fraction, 0.0, 1.0);
    // Multiply by 65536 then truncate. `fraction == 1.0` produces
    // 65536.0 which casts to `u32`; clamp to `u16`.
    const raw: u32 = @intFromFloat(@round(clamped * 65536.0));
    const threshold: u16 = if (raw >= 65536) 65535 else @intCast(raw);
    return .{
        .send_drop_u16 = threshold,
        ._pad = @splat(0),
        .rng_seed = seed,
    };
}

// =============================================================================
// Types
// =============================================================================

/// Server vs client. The two roles share the table type and most
/// of the API; the only meaningful difference today is who calls
/// `transportCreateConnection`. The server creates a slot when it
/// accepts a handshake (Pass 8.3); the client creates a slot for
/// the server endpoint at boot.
pub const TransportRole = enum(u8) {
    server,
    client,
};

/// Errors `transportCreateConnection` can return.
pub const CreateConnectionError = error{
    /// All `MAX_NET_CONNECTIONS` slots are in use (state ==
    /// pending or connected). Caller decides whether to drop the
    /// peer or recycle a stale one.
    TableFull,
    /// Caller asked to create a connection for an endpoint that
    /// already has an active slot. Almost always a caller bug
    /// (forgot to lookup first); surfaced as a typed error so
    /// the caller can distinguish "stale lookup" from "no room".
    AlreadyExists,
};

/// The error set the `transportInit*` functions return — it *is*
/// `socket.SocketError`, surfaced here as the declared return-error
/// set of those public fns. (No external caller writes
/// `transport.InitError`; `net.zig` declares its own `InitError`.)
pub const InitError = socket.SocketError;

/// The error set `transportSendTo` returns — `socket.SendError`,
/// surfaced as that fn's declared return-error set.
pub const SendError = socket.SendError;

/// Callback shape for `transportPollOnce`. Receives:
///
///   * `ctx`: opaque user pointer (e.g. handler state).
///   * `source`: peer endpoint extracted from `recvfrom`.
///   * `conn_index`: connection table index if `source` matched a
///     live (`pending`/`connected`) peer. `null` if `source` is
///     unknown — caller's policy decides whether to accept.
///   * `header`, `payload`: the parsed packet. `payload` slices
///     into a stack buffer in `pollOnce`; the handler must consume
///     or copy before returning.
pub const PacketHandler = *const fn (
    ctx: ?*anyopaque,
    source: socket.Endpoint,
    conn_index: ?u32,
    header: packet.Header,
    payload: []const u8,
) void;

/// The transport itself. Field ordering: hot-path data first
/// (socket fd, connection table), then bookkeeping, then
/// diagnostic counters. CLAUDE rule 9: fields-then-types-then-
/// methods, but methods live as free functions for the same
/// reason as in `connection.zig` (the `*Transport` plus extra-
/// argument shape doesn't benefit from method sugar).
pub const Transport = struct {
    /// Bound UDP/IPv4 socket. `socket.Socket.invalid_fd` while
    /// uninitialised; assigned by `transportInitServer` or
    /// `transportInitClient`.
    socket: socket.Socket,

    /// Set instead of `socket` for a deterministic simulation: datagrams
    /// go through this in-memory network from `sim_endpoint`, so every
    /// delivery comes from the network's seed (`net/sim_network.zig`).
    /// Null on the real-UDP path; exactly one backend is live.
    simulated: ?*sim_network.SimNetwork,
    sim_endpoint: socket.Endpoint,

    role: TransportRole,

    /// Connection table. Slots with `state == invalid` are unused
    /// and have never carried a peer; slots with `state ==
    /// disconnected` were used and are now reusable. Indexed by
    /// linear scan (cap = 32) for lookup; we don't hash.
    connections: [limits.MAX_NET_CONNECTIONS]connection.Connection,

    /// One-past-the-highest slot index ever brought up. Lookups
    /// scan `connections[0..connection_high_water]` so a freshly-
    /// created table costs nothing to scan. This number only
    /// grows; we never compact.
    connection_high_water: u32,

    /// Slots open to peers, from the first up to the limit. A server keeps
    /// the ones above for bots and the ones below for beasts.
    connection_first: u32,
    connection_limit: u32,

    /// Total packets the kernel handed us via `recvfrom` (after
    /// the initial `WouldBlock` filter), including ones we later
    /// dropped at the parse step.
    packets_received_total: u64,
    /// Increment for each parse-error variant. Pass 8.6's HUD will
    /// surface these counters; for now they exist so a debug
    /// session can narrow a packet flood to its cause without
    /// adding logging.
    packets_dropped_too_short: u64,
    packets_dropped_bad_protocol: u64,
    packets_dropped_bad_type: u64,
    packets_dropped_payload_size: u64,
    /// Increment when `recvfrom` itself returns an unexpected
    /// errno (anything other than `WouldBlock` / `Interrupted`).
    /// On a healthy system this stays at zero.
    recv_syscall_errors_total: u64,

    // -- Synthetic packet loss (Pass 8.8) --------------------------------

    /// Active loss configuration. `NO_LOSS` (all-zero) is the
    /// default installed by `initInPlace`; callers override via
    /// `transportSetLoss`. The hot path branches on
    /// `loss_config.send_drop_u16 != 0` so the no-loss case is
    /// genuinely zero cost (one compare, predicted-not-taken).
    loss_config: LossConfig,

    /// RNG state for synthetic-loss rolls. Seeded by
    /// `transportSetLoss` from `loss_config.rng_seed`. The state
    /// advances on every `transportSendTo` call only when
    /// `send_drop_u16 != 0`, so a transport that disables loss
    /// mid-run will not perturb a transport that doesn't.
    loss_rng: rng.Rng,

    /// Total `transportSendTo` calls that took the synthetic-
    /// drop branch. Counts the packet (not the bytes). Per CLAUDE
    /// rule 16 (always say why): this is a diagnostic surface for
    /// the "5% drop" budget — the operator can
    /// confirm the configured rate is being applied by comparing
    /// this counter against the engine's net-send counters over
    /// a known window.
    synthetic_send_drops_total: u64,
};

// =============================================================================
// Init / deinit
// =============================================================================

/// Reset every field to a known state without touching the OS.
/// Shared between `transportInitServer` and `transportInitClient`
/// so a partial init that fails halfway leaves the struct in a
/// well-defined state for `transportDeinit`.
///
/// CLAUDE rule 13 (in-place init): caller pre-allocated the
/// `*Transport`; we initialise the fields in place rather than
/// returning a `Transport` by value (the struct is ~1.6 KiB).
fn initInPlace(self: *Transport, role: TransportRole) void {
    self.socket = .{ .fd = socket.Socket.invalid_fd };
    self.simulated = null;
    self.sim_endpoint = std.mem.zeroes(socket.Endpoint);
    self.role = role;
    for (&self.connections) |*c| {
        connection.connectionReset(c);
    }
    self.connection_high_water = 0;
    self.connection_first = 0;
    self.connection_limit = limits.MAX_NET_CONNECTIONS;
    self.packets_received_total = 0;
    self.packets_dropped_too_short = 0;
    self.packets_dropped_bad_protocol = 0;
    self.packets_dropped_bad_type = 0;
    self.packets_dropped_payload_size = 0;
    self.recv_syscall_errors_total = 0;

    // Default loss config is NO_LOSS — the hot path's branch
    // (`send_drop_u16 != 0`) is predicted-not-taken and the
    // RNG state is never touched. CLAUDE rule 13 (in-place
    // init): field-by-field, no struct literal copy.
    self.loss_config = NO_LOSS;
    rng.initInPlace(&self.loss_rng, LOSS_DEFAULT_SEED);
    self.synthetic_send_drops_total = 0;

    // Post-init read-back (CLAUDE rule 3): the table starts empty
    // and the role is the one requested.
    assert(self.connection_high_water == 0);
    assert(self.role == role);
}

/// Bind a server transport to `listen`. Caller passes the listen
/// endpoint explicitly (host_port = 0 to ask for an ephemeral
/// port; usually pinned to the well-known game port for v1).
///
/// On any error, the transport is left in the "uninitialised"
/// state (`fd == invalid_fd`, all counters zeroed) — `transportDeinit`
/// is a no-op in that case.
///
/// CLAUDE rule 5: 12 lines.
pub fn transportInitServer(
    self: *Transport,
    listen: socket.Endpoint,
) InitError!void {
    initInPlace(self, .server);
    self.socket = try socket.open();
    errdefer socket.close_(&self.socket);

    try socket.bindEndpoint(&self.socket, listen);
    try socket.setNonBlocking(&self.socket);

    assert(self.socket.fd != socket.Socket.invalid_fd);
    assert(self.connection_high_water == 0);
}

/// Give a server a new socket on its old port and keep everybody connected.
/// iOS takes an app's sockets away while it is in the background. The port is
/// only free once the old socket is closed, so after an error nobody gets
/// through, and the caller may try again.
pub fn transportRenewServer(self: *Transport, listen: socket.Endpoint) InitError!void {
    assert(self.role == .server);
    assert(self.simulated == null);
    assert(listen.host_port != 0);
    const opened = try socket.open();
    socket.close_(&self.socket);
    self.socket = opened;
    // First, because it is read every frame even if the port is taken.
    try socket.setNonBlocking(&self.socket);
    try socket.bindEndpoint(&self.socket, listen);
    assert(isBound(self));
}

/// Bind a client transport to `0.0.0.0:0` (kernel picks an
/// ephemeral port). Same error semantics as the server.
///
/// CLAUDE rule 5: 11 lines.
pub fn transportInitClient(self: *Transport) InitError!void {
    initInPlace(self, .client);
    self.socket = try openClientSocket();

    assert(self.socket.fd != socket.Socket.invalid_fd);
    assert(self.connection_high_water == 0);
}

fn openClientSocket() InitError!socket.Socket {
    var opened = try socket.open();
    errdefer socket.close_(&opened);

    try socket.bindAny(&opened, 0);
    try socket.setNonBlocking(&opened);
    assert(opened.fd != socket.Socket.invalid_fd);
    return opened;
}

/// Move a client to a new socket, and so to a new port, with an empty
/// connection table. To the server it is then a stranger, and nothing
/// either side still remembers of the old connection can reach the new
/// one. Keeps the counters and the synthetic loss. On an error the old
/// socket stays, so the caller can try again.
pub fn transportReopen(self: *Transport) InitError!void {
    assert(self.role == .client);
    assert(isBound(self));
    if (self.simulated) |network| {
        self.sim_endpoint = sim_network.rebind(network, self.sim_endpoint);
    } else {
        const opened = try openClientSocket();
        socket.close_(&self.socket);
        self.socket = opened;
    }
    for (&self.connections) |*c| connection.connectionReset(c);
    self.connection_high_water = 0;
    assert(isBound(self));
}

/// Bind a transport to a simulated network instead of a UDP socket.
/// `host_port == 0` picks an ephemeral port, as the client path does.
/// Deinit is the same call: the socket stays invalid, so closing it is
/// a no-op, and the network outlives every transport bound to it.
pub fn transportInitSimulated(
    self: *Transport,
    role: TransportRole,
    network: *sim_network.SimNetwork,
    host_port: u16,
) void {
    initInPlace(self, role);
    self.simulated = network;
    self.sim_endpoint = sim_network.bind(network, host_port);
    assert(isBound(self));
    assert(self.socket.fd == socket.Socket.invalid_fd);
}

/// True once either backend is bound.
fn isBound(self: *const Transport) bool {
    return self.socket.fd != socket.Socket.invalid_fd or self.simulated != null;
}

/// Close the underlying socket. Idempotent — safe to call on a
/// never-initialised transport.
pub fn transportDeinit(self: *Transport) void {
    if (self.simulated) |network| sim_network.unbind(network, self.sim_endpoint);
    self.simulated = null;
    socket.close_(&self.socket);
    // CLAUDE rule 22 (resource grouping): the socket close pairs
    // with `socket.open()` in init; no other resources need
    // unwinding because the connection table and counters are
    // value-typed. Paired read-back: the fd is released
    // (CLAUDE rule 3).
    assert(self.socket.fd == socket.Socket.invalid_fd);
}

/// Convenience: read back the local endpoint we're bound to.
/// Server uses this to log "listening on port N"; client uses it
/// rarely (the ephemeral source port is mostly diagnostic).
pub fn transportLocalEndpoint(
    self: *const Transport,
) socket.SocketError!socket.Endpoint {
    assert(isBound(self));
    if (self.simulated != null) return self.sim_endpoint;
    return socket.localEndpoint(&self.socket);
}

// =============================================================================
// Connection table
// =============================================================================

/// Find the slot index for a live (`pending`/`connected`) peer
/// matching `source`. Returns `null` if no match.
///
/// Linear scan over `connections[0..connection_high_water]`. Cap
/// is 32, so this is a 32-cycle hot path. CLAUDE rule 20: the
/// hot loop only touches primitive array elements.
pub fn transportLookupConnection(
    self: *const Transport,
    source: socket.Endpoint,
) ?u32 {
    // The scan is bounded by the high-water mark, which never
    // exceeds the table size — the same invariant
    // `createConnection`/`timeoutSweep` assert (CLAUDE rule 4/11).
    assert(self.connection_high_water <= limits.MAX_NET_CONNECTIONS);
    var i: u32 = 0;
    while (i < self.connection_high_water) : (i += 1) {
        const c = &self.connections[i];
        if (c.state == .invalid or c.state == .disconnected) continue;
        if (connection.connectionEndpointEquals(c.endpoint, source)) {
            return i;
        }
    }
    return null;
}

/// Allocate a connection slot for `source` and bring it up as
/// `pending`. Reuses the lowest-index free slot (either
/// `invalid` or `disconnected`); if the table is full, returns
/// `TableFull`.
///
/// Returns the slot index. Caller stores it (the client stores
/// `0` as "the server"; the server stores it in a `Player ->
/// conn_index` map in Pass 8.3).
///
/// CLAUDE rule 5: 22 lines.
pub fn transportCreateConnection(
    self: *Transport,
    source: socket.Endpoint,
    now_tick: u32,
) CreateConnectionError!u32 {
    // Reject duplicate inserts loudly — caller almost certainly
    // forgot a `transportLookupConnection` ahead of this call.
    if (transportLookupConnection(self, source) != null) {
        return CreateConnectionError.AlreadyExists;
    }

    var i: u32 = self.connection_first;
    assert(self.connection_first < self.connection_limit);
    assert(self.connection_limit <= limits.MAX_NET_CONNECTIONS);
    while (i < self.connection_limit) : (i += 1) {
        const c = &self.connections[i];
        if (c.state == .invalid or c.state == .disconnected) {
            connection.connectionInit(c, source, now_tick);
            // Grow high-water mark only as needed; never shrink.
            if (i + 1 > self.connection_high_water) {
                self.connection_high_water = i + 1;
            }
            assert(self.connections[i].state == .pending);
            assert(self.connection_high_water <= limits.MAX_NET_CONNECTIONS);
            return i;
        }
    }
    return CreateConnectionError.TableFull;
}

/// Mark a connection as disconnected. The slot remains in the
/// table (state == disconnected) until a future
/// `transportCreateConnection` recycles it. Idempotent — calling
/// on an already-disconnected slot is a no-op.
pub fn transportDisconnect(self: *Transport, conn_index: u32) void {
    assert(conn_index < self.connection_high_water);
    const c = &self.connections[conn_index];
    // Pre: only live slots can be disconnected. Calling on an
    // `invalid` slot is a caller bug (the slot was never used).
    assert(c.state != .invalid);
    if (c.state == .disconnected) return;
    c.state = .disconnected;
}

// =============================================================================
// Receive
// =============================================================================

/// Drain the kernel's recv queue. For each accepted packet:
///
///   1. Look up the source endpoint in the connection table.
///   2. If known, update the peer's `AckTracker` (records that
///      we've seen `header.sequence`), absorb the (ack, ack_bits)
///      pair from the header, and bump `last_recv_tick`.
///   3. Dispatch via `handler(ctx, source, conn_index_opt, header,
///      payload)`. Caller's policy decides what to do with the
///      payload (and, for `conn_index == null`, whether to accept
///      a new peer).
///
/// Malformed packets are dropped and the appropriate error
/// counter is bumped. Returns the count of *successfully*
/// dispatched packets — drops are not counted in the return value.
///
/// The drain is bounded by `MAX_DRAIN_PER_POLL` (CLAUDE rule 4)
/// and by `WouldBlock` (the success-path signal that the kernel
/// queue is empty).
///
/// CLAUDE rule 5: 50 lines.
pub fn transportPollOnce(
    self: *Transport,
    now_tick: u32,
    ctx: ?*anyopaque,
    handler: PacketHandler,
) u32 {
    assert(isBound(self));

    var buffer: [limits.MAX_PACKET_BYTES]u8 = undefined;
    var dispatched: u32 = 0;
    var attempts: u32 = 0;

    while (attempts < MAX_DRAIN_PER_POLL) : (attempts += 1) {
        const received = if (self.simulated) |network|
            sim_network.recv(network, self.sim_endpoint, &buffer)
        else
            socket.recv(&self.socket, &buffer);
        const result = received catch |err| switch (err) {
            // Empty queue — the success path. Stop draining.
            error.WouldBlock => break,
            // Rare on macOS for non-blocking sockets, but the
            // POSIX contract allows it. Retry the same iteration
            // by continuing without bumping `attempts`.
            error.Interrupted => continue,
            // Any other error indicates engine-level corruption
            // (closed fd, invalid args). Count it and break — the
            // next tick will retry. CLAUDE rule 17: the error is
            // handled, not silently swallowed.
            else => {
                self.recv_syscall_errors_total += 1;
                break;
            },
        };

        self.packets_received_total += 1;
        const buf_slice = buffer[0..result.bytes_received];

        const parsed = packet.deserializeHeader(buf_slice) catch |err| {
            switch (err) {
                error.BufferTooShort => self.packets_dropped_too_short += 1,
                error.BadProtocolId => self.packets_dropped_bad_protocol += 1,
                error.BadPacketType => self.packets_dropped_bad_type += 1,
                error.PayloadSizeMismatch => self.packets_dropped_payload_size += 1,
            }
            continue;
        };

        const conn_index_opt = transportLookupConnection(self, result.source);

        // Update per-peer state for known peers. The `null` case
        // is intentionally left to the caller's handler — the
        // accept policy (handshake) lives in Pass 8.3.
        if (conn_index_opt) |idx| {
            const c = &self.connections[idx];
            // Lookup invariant: only live peers are returned.
            assert(c.state == .pending or c.state == .connected);
            packet.ackTrackerOnReceive(&c.ack_tracker, parsed.header.sequence);
            // Whoever still asks to be let in has received nothing, and the
            // ack in its header is only a zero. Read as a real one, it would
            // tell the server that a lost answer had arrived.
            if (packet.typeOf(parsed.header) != .handshake_request) {
                connection.connectionAbsorbAckPair(c, parsed.header.ack, parsed.header.ack_bits);
            }
            c.last_recv_tick = now_tick;
        }

        handler(ctx, result.source, conn_index_opt, parsed.header, parsed.payload);
        dispatched += 1;
    }

    assert(attempts <= MAX_DRAIN_PER_POLL);
    assert(dispatched <= attempts);
    return dispatched;
}

// =============================================================================
// Synthetic loss configuration (Pass 8.8)
// =============================================================================

/// Install a new loss configuration and re-seed the loss RNG
/// from `cfg.rng_seed`. Re-seeding on every set is intentional:
/// callers expect the same `(threshold, seed)` pair to produce
/// the same drop pattern regardless of how many sends preceded
/// the call. `NO_LOSS` is a valid argument and disables loss
/// (the next send will not roll).
///
/// Threading: as with the rest of the transport, this is single-
/// threaded. Calling from a thread other than the sim driver is
/// a caller bug.
///
/// CLAUDE rule 5: 9 lines.
pub fn transportSetLoss(self: *Transport, cfg: LossConfig) void {
    assert(isBound(self) or cfg.send_drop_u16 == 0);
    self.loss_config = cfg;
    rng.initInPlace(&self.loss_rng, cfg.rng_seed);
    // Counter is *not* reset — a CLI run that reconfigures loss
    // mid-session should preserve the running total. The diagnostic
    // line still surfaces the cumulative drop count.
}

/// Roll a `u16` from the loss RNG and return `true` if the
/// caller should drop this packet. Extracted as a leaf function
/// per CLAUDE rule 20 (primitive args, no `self`) so the
/// generated code is a 4-instruction predicate. The branch
/// outside is the only `self.synthetic_send_drops_total +=` site.
///
/// `threshold == 0` returns `false` without touching the RNG —
/// the no-loss zero-cost path.
///
/// CLAUDE rule 5: 11 lines.
fn lossRollDrop(r: *rng.Rng, threshold: u16) bool {
    if (threshold == 0) return false;
    // Use the low 16 bits of the next u64. xoshiro256**'s low
    // bits are slightly weaker than the high bits per Vigna's
    // paper, but for a Bernoulli trial they are more than
    // adequate — and using `next_u32` would burn 32 bits of
    // entropy per packet for a 16-bit decision (CLAUDE rule 8
    // batching: pay only for what you use).
    const roll: u16 = @truncate(rng.next_u64(r));
    return roll < threshold;
}

// =============================================================================
// Send
// =============================================================================

/// Wrap `payload` with a header carrying this peer's next
/// outgoing sequence + the current ack pair, and `sendto` to the
/// peer's endpoint. Increments `outgoing_sequence` on success;
/// updates `last_send_tick`.
///
/// On error (WouldBlock — kernel buffer full, MessageTooLarge —
/// caller violated the size contract, or a syscall failure), the
/// per-peer state is left unchanged and the error bubbles up.
///
/// Synthetic loss (Pass 8.8): if `loss_config.send_drop_u16 != 0`,
/// the transport rolls before the syscall. On a drop the syscall
/// is skipped, the `synthetic_send_drops_total` counter is
/// bumped, and `outgoing_sequence` / `last_send_tick` advance as
/// if the packet had been sent — matching the wire shape a real
/// LAN drop produces (the receiver sees a real gap in the
/// sequence). The function returns `void` (no error) because a
/// synthetic drop is not a failure mode the caller should react
/// to differently from "sent and got lost on the wire".
///
/// CLAUDE rule 5: 42 lines.
pub fn transportSendTo(
    self: *Transport,
    conn_index: u32,
    packet_type: packet.PacketType,
    payload: []const u8,
    sim_tick: u32,
) SendError!void {
    assert(isBound(self));
    assert(conn_index < self.connection_high_water);
    assert(payload.len <= limits.MAX_PACKET_PAYLOAD_BYTES);

    const c = &self.connections[conn_index];
    // Pre: only send to live peers. Sending to a disconnected
    // slot is a caller bug.
    assert(c.state == .pending or c.state == .connected);

    const ack_pair = packet.ackTrackerLatestAckPair(&c.ack_tracker);
    const sequence = c.outgoing_sequence;

    const header = packet.Header{
        .protocol_id = packet.PROTOCOL_ID,
        .sequence = sequence,
        .ack = ack_pair.ack,
        .ack_bits = ack_pair.ack_bits,
        .tick = sim_tick,
        .packet_type = @backingInt(packet_type),
        ._pad0 = 0,
        .payload_size = @intCast(payload.len),
    };

    var wire_buf: [limits.MAX_PACKET_BYTES]u8 = undefined;
    const wire_len = packet.serializeHeader(header, payload, &wire_buf);
    assert(wire_len <= limits.MAX_PACKET_BYTES);

    // Synthetic-loss roll. The branch is predicted-not-taken on
    // the common no-loss path (`send_drop_u16 == 0`). On a drop
    // we skip the syscall but still advance the per-peer state
    // — the receiver's ack tracker handles the resulting sequence
    // gap identically to a real drop. CLAUDE rule 17: the drop
    // branch is explicit, not a silent failure.
    const drop = lossRollDrop(&self.loss_rng, self.loss_config.send_drop_u16);
    if (drop) {
        self.synthetic_send_drops_total += 1;
    } else {
        const wire = wire_buf[0..wire_len];
        if (self.simulated) |network| {
            try sim_network.send(network, self.sim_endpoint, c.endpoint, wire);
        } else {
            try socket.send(&self.socket, wire, c.endpoint);
        }
    }

    // Wrap is intentional — `sequenceGreaterThan` handles the
    // wrap-around boundary correctly. Advance regardless of
    // drop: the wire shape we want to model is "packet went out
    // and never arrived", which means the next packet's sequence
    // is `seq+1`, not `seq`.
    c.outgoing_sequence +%= 1;
    c.last_send_tick = sim_tick;
}

/// Answer somebody who has no connection. They ask again if it gets lost, so
/// synthetic loss applies here too.
pub fn transportAnswer(self: *Transport, target: socket.Endpoint, kind: packet.PacketType, payload: []const u8) SendError!void {
    assert(isBound(self));
    assert(payload.len <= limits.MAX_PACKET_PAYLOAD_BYTES);
    var wire_buf: [limits.MAX_PACKET_BYTES]u8 = undefined;
    const wire_len = packet.serializeHeader(packet.looseHeader(kind, @intCast(payload.len)), payload, &wire_buf);
    if (lossRollDrop(&self.loss_rng, self.loss_config.send_drop_u16)) {
        self.synthetic_send_drops_total += 1;
        return;
    }
    const wire = wire_buf[0..wire_len];
    if (self.simulated) |network| return sim_network.send(network, self.sim_endpoint, target, wire);
    return socket.send(&self.socket, wire, target);
}

// =============================================================================
// Timeout
// =============================================================================

/// Mark every live peer whose `last_recv_tick` is older than
/// `now_tick - timeout_ticks` as `disconnected`. Returns the
/// count of peers transitioned.
///
/// Caller decides the timeout policy. A reasonable v1 value is
/// `SIM_HZ * 5 = 640` ticks (5 seconds of silence on a 128 Hz
/// sim) — established in Pass 8.3 alongside the heartbeat scheduler.
///
/// CLAUDE rule 5: 18 lines.
pub fn transportTimeoutSweep(
    self: *Transport,
    now_tick: u32,
    timeout_ticks: u32,
) u32 {
    assert(timeout_ticks > 0);
    assert(self.connection_high_water <= limits.MAX_NET_CONNECTIONS);

    var disconnected: u32 = 0;
    var i: u32 = 0;
    while (i < self.connection_high_water) : (i += 1) {
        const c = &self.connections[i];
        if (c.state != .pending and c.state != .connected) continue;
        // Wrap-aware difference: if `now_tick` ever wraps past
        // `last_recv_tick`, the modular subtract still gives the
        // correct elapsed-tick count. CLAUDE rule 11: positive
        // form — "tick has been silent for too long".
        const since_recv: u32 = now_tick -% c.last_recv_tick;
        if (since_recv > timeout_ticks) {
            c.state = .disconnected;
            disconnected += 1;
        }
    }
    return disconnected;
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

/// Bind a transport to a localhost loopback endpoint chosen by the
/// kernel. Used by every networked test below to avoid stepping on
/// any other listener on this machine. Returns the actual bound
/// endpoint.
fn bindLoopbackServer(t: *Transport) !socket.Endpoint {
    initInPlace(t, .server);
    t.socket = try socket.open();
    errdefer socket.close_(&t.socket);
    try socket.bindEndpoint(&t.socket, .{
        .host_addr = socket.INADDR_LOOPBACK,
        .host_port = 0,
        ._pad = 0,
    });
    try socket.setNonBlocking(&t.socket);
    return try socket.localEndpoint(&t.socket);
}

/// Same idea as bindLoopbackServer but with `client` role.
fn bindLoopbackClient(t: *Transport) !socket.Endpoint {
    initInPlace(t, .client);
    t.socket = try socket.open();
    errdefer socket.close_(&t.socket);
    try socket.bindEndpoint(&t.socket, .{
        .host_addr = socket.INADDR_LOOPBACK,
        .host_port = 0,
        ._pad = 0,
    });
    try socket.setNonBlocking(&t.socket);
    return try socket.localEndpoint(&t.socket);
}

/// Test handler state — captures every dispatched packet.
const RecordedPacket = struct {
    source: socket.Endpoint,
    conn_index: ?u32,
    header: packet.Header,
    payload_buf: [16]u8,
    payload_len: u32,
};

const HandlerCtx = struct {
    packets: [16]RecordedPacket,
    count: u32,
};

fn recordingHandler(
    ctx: ?*anyopaque,
    source: socket.Endpoint,
    conn_index: ?u32,
    header: packet.Header,
    payload: []const u8,
) void {
    const cast: *HandlerCtx = @ptrCast(@alignCast(ctx.?));
    assert(cast.count < cast.packets.len);
    assert(payload.len <= 16);
    var rec = &cast.packets[cast.count];
    rec.source = source;
    rec.conn_index = conn_index;
    rec.header = header;
    rec.payload_len = @intCast(payload.len);
    if (payload.len > 0) {
        @memcpy(rec.payload_buf[0..payload.len], payload);
    }
    cast.count += 1;
}

/// Drain the kernel's recv queue with a deadline (bounded retries
/// to absorb loopback delivery jitter — same pattern as
/// `socket.zig`'s round-trip test).
fn drainUntil(
    t: *Transport,
    now_tick: u32,
    ctx: *HandlerCtx,
    target_count: u32,
) !void {
    var attempts: u32 = 0;
    while (attempts < 10_000) : (attempts += 1) {
        _ = transportPollOnce(t, now_tick, ctx, recordingHandler);
        if (ctx.count >= target_count) return;
    }
    return error.LoopbackDeliveryTimeout;
}

// -----------------------------------------------------------------------------

test "transportInitServer binds and exposes a non-zero local port" {
    var t: Transport = undefined;
    initInPlace(&t, .server);

    try transportInitServer(&t, .{
        .host_addr = socket.INADDR_LOOPBACK,
        .host_port = 0,
        ._pad = 0,
    });
    defer transportDeinit(&t);

    const ep = try transportLocalEndpoint(&t);
    try testing.expect(ep.host_port != 0);
    try testing.expectEqual(@as(u32, socket.INADDR_LOOPBACK), ep.host_addr);
    try testing.expectEqual(TransportRole.server, t.role);
    try testing.expectEqual(@as(u32, 0), t.connection_high_water);
}

test "transportInitClient binds an ephemeral port" {
    var t: Transport = undefined;
    initInPlace(&t, .client);

    try transportInitClient(&t);
    defer transportDeinit(&t);

    const ep = try transportLocalEndpoint(&t);
    try testing.expect(ep.host_port != 0);
    try testing.expectEqual(TransportRole.client, t.role);
    try testing.expectEqual(@as(u32, 0), t.connection_high_water);
}

test "transportLookupConnection returns null on unknown peer" {
    var t: Transport = undefined;
    initInPlace(&t, .server);
    const stranger = socket.Endpoint{ .host_addr = 0x0A000099, .host_port = 9999, ._pad = 0 };
    try testing.expectEqual(@as(?u32, null), transportLookupConnection(&t, stranger));
}

test "transportCreateConnection inserts at slot 0 and lookup finds it" {
    var t: Transport = undefined;
    initInPlace(&t, .server);
    const peer = socket.Endpoint{ .host_addr = 0x0A000001, .host_port = 27015, ._pad = 0 };

    const idx = try transportCreateConnection(&t, peer, 100);
    try testing.expectEqual(@as(u32, 0), idx);
    try testing.expectEqual(@as(u32, 1), t.connection_high_water);

    const found = transportLookupConnection(&t, peer);
    try testing.expectEqual(@as(?u32, 0), found);
}

test "transportCreateConnection refuses duplicates" {
    var t: Transport = undefined;
    initInPlace(&t, .server);
    const peer = socket.Endpoint{ .host_addr = 0x0A000001, .host_port = 27015, ._pad = 0 };

    _ = try transportCreateConnection(&t, peer, 100);
    const second = transportCreateConnection(&t, peer, 200);
    try testing.expectError(CreateConnectionError.AlreadyExists, second);
}

test "transportCreateConnection recycles a disconnected slot" {
    var t: Transport = undefined;
    initInPlace(&t, .server);
    const a = socket.Endpoint{ .host_addr = 0x0A000001, .host_port = 1001, ._pad = 0 };
    const b = socket.Endpoint{ .host_addr = 0x0A000002, .host_port = 1002, ._pad = 0 };

    const idx_a = try transportCreateConnection(&t, a, 100);
    transportDisconnect(&t, idx_a);
    const idx_b = try transportCreateConnection(&t, b, 200);

    try testing.expectEqual(@as(u32, 0), idx_a);
    try testing.expectEqual(@as(u32, 0), idx_b); // recycled lowest-index slot
    try testing.expectEqual(@as(u32, 1), t.connection_high_water);
    try testing.expectEqual(@as(?u32, null), transportLookupConnection(&t, a));
    try testing.expectEqual(@as(?u32, 0), transportLookupConnection(&t, b));
}

test "transportCreateConnection returns TableFull when all slots are live" {
    var t: Transport = undefined;
    initInPlace(&t, .server);

    var i: u32 = 0;
    while (i < limits.MAX_NET_CONNECTIONS) : (i += 1) {
        const peer = socket.Endpoint{
            .host_addr = 0x0A000001,
            .host_port = @intCast(20000 + i),
            ._pad = 0,
        };
        _ = try transportCreateConnection(&t, peer, 0);
    }

    const overflow = socket.Endpoint{ .host_addr = 0x0A000001, .host_port = 30000, ._pad = 0 };
    const result = transportCreateConnection(&t, overflow, 0);
    try testing.expectError(CreateConnectionError.TableFull, result);

    // Slots kept for bots stay out of reach.
    initInPlace(&t, .server);
    t.connection_limit = 1;
    _ = try transportCreateConnection(&t, overflow, 0);
    const second = socket.Endpoint{ .host_addr = 0x0A000001, .host_port = 30001, ._pad = 0 };
    try testing.expectError(CreateConnectionError.TableFull, transportCreateConnection(&t, second, 0));
}

test "transportPollOnce on empty socket returns 0 and does not call handler" {
    var t: Transport = undefined;
    _ = try bindLoopbackServer(&t);
    defer transportDeinit(&t);

    var ctx: HandlerCtx = .{ .packets = undefined, .count = 0 };
    const dispatched = transportPollOnce(&t, 0, &ctx, recordingHandler);
    try testing.expectEqual(@as(u32, 0), dispatched);
    try testing.expectEqual(@as(u32, 0), ctx.count);
}

test "client -> server: handshake_request lands with conn_index = null" {
    // Server bound; client bound; client doesn't have a connection
    // table entry for the server, but it can still send
    // unconnected (we use sendTo via the connection table). Mirror
    // that by registering the server in the client's table first,
    // then have the client send a handshake_request. Server's
    // pollOnce sees `conn_index == null` because the client is
    // unknown to it (handshake policy is Pass 8.3's job).
    var server: Transport = undefined;
    const server_ep = try bindLoopbackServer(&server);
    defer transportDeinit(&server);

    var client: Transport = undefined;
    _ = try bindLoopbackClient(&client);
    defer transportDeinit(&client);

    const server_idx = try transportCreateConnection(&client, server_ep, 0);
    try testing.expectEqual(@as(u32, 0), server_idx);

    try transportSendTo(&client, server_idx, .handshake_request, &.{}, 42);

    var ctx: HandlerCtx = .{ .packets = undefined, .count = 0 };
    try drainUntil(&server, 100, &ctx, 1);

    try testing.expectEqual(@as(u32, 1), ctx.count);
    const rec = ctx.packets[0];
    try testing.expectEqual(@as(?u32, null), rec.conn_index);
    try testing.expectEqual(packet.PacketType.handshake_request, packet.typeOf(rec.header));
    try testing.expectEqual(@as(u32, 42), rec.header.tick);
    try testing.expectEqual(@as(u32, 0), rec.header.sequence);
    try testing.expectEqual(@as(u32, 0), rec.payload_len);

    // Server saw the packet, but its counters reflect that:
    try testing.expectEqual(@as(u64, 1), server.packets_received_total);
    try testing.expectEqual(@as(u64, 0), server.packets_dropped_bad_protocol);
}

test "server accepts client into its table; bidirectional ack tracking works" {
    var server: Transport = undefined;
    const server_ep = try bindLoopbackServer(&server);
    defer transportDeinit(&server);

    var client: Transport = undefined;
    const client_ep = try bindLoopbackClient(&client);
    defer transportDeinit(&client);

    const server_idx = try transportCreateConnection(&client, server_ep, 0);

    // Client sends two packets to the server.
    try transportSendTo(&client, server_idx, .handshake_request, &.{}, 1);
    try transportSendTo(&client, server_idx, .input, "hi", 2);

    // Server drains. First packet arrives with conn_index = null;
    // server policy (here: explicit accept) creates the connection
    // before the second packet is processed. We approximate that
    // by accepting the client up-front, then draining.
    const client_idx_on_server = try transportCreateConnection(&server, client_ep, 100);
    try testing.expectEqual(@as(u32, 0), client_idx_on_server);

    var server_ctx: HandlerCtx = .{ .packets = undefined, .count = 0 };
    try drainUntil(&server, 101, &server_ctx, 2);
    try testing.expectEqual(@as(u32, 2), server_ctx.count);

    // Both packets attributed to the same conn_index.
    try testing.expectEqual(@as(?u32, 0), server_ctx.packets[0].conn_index);
    try testing.expectEqual(@as(?u32, 0), server_ctx.packets[1].conn_index);

    // Server's per-peer ack_tracker has registered both client
    // sequences (0 and 1).
    const client_conn = &server.connections[0];
    try testing.expectEqual(true, client_conn.ack_tracker.received_anything);
    try testing.expectEqual(@as(u32, 1), client_conn.ack_tracker.latest_remote_sequence);
    // Bit 0 marks "the sequence immediately before latest" — that's seq 0.
    try testing.expectEqual(@as(u32, 1), client_conn.ack_tracker.ack_bits);
    try testing.expectEqual(@as(u32, 101), client_conn.last_recv_tick);

    // Now the server replies. Its outgoing header should carry
    // ack=1, ack_bits=1 (both client packets confirmed).
    try transportSendTo(&server, client_idx_on_server, .handshake_response, &.{}, 102);

    var client_ctx: HandlerCtx = .{ .packets = undefined, .count = 0 };
    try drainUntil(&client, 200, &client_ctx, 1);
    try testing.expectEqual(@as(u32, 1), client_ctx.count);
    const reply = client_ctx.packets[0];
    try testing.expectEqual(@as(u32, 1), reply.header.ack);
    try testing.expectEqual(@as(u32, 1), reply.header.ack_bits);

    // Client absorbed the ack pair and now knows seq 0 and seq 1
    // (its first two outgoing packets) were received.
    const server_conn = &client.connections[server_idx];
    try testing.expectEqual(true, server_conn.latest_acked_received_anything);
    try testing.expectEqual(@as(u32, 1), server_conn.latest_acked_outgoing_sequence);
    try testing.expectEqual(@as(u32, 1), server_conn.latest_acked_outgoing_bits);
}

test "transportSendTo increments outgoing_sequence and bumps last_send_tick" {
    var server: Transport = undefined;
    const server_ep = try bindLoopbackServer(&server);
    defer transportDeinit(&server);

    var client: Transport = undefined;
    _ = try bindLoopbackClient(&client);
    defer transportDeinit(&client);

    const idx = try transportCreateConnection(&client, server_ep, 0);
    const c = &client.connections[idx];
    try testing.expectEqual(@as(u32, 0), c.outgoing_sequence);

    try transportSendTo(&client, idx, .ping, &.{}, 50);
    try testing.expectEqual(@as(u32, 1), c.outgoing_sequence);
    try testing.expectEqual(@as(u32, 50), c.last_send_tick);

    try transportSendTo(&client, idx, .ping, &.{}, 51);
    try testing.expectEqual(@as(u32, 2), c.outgoing_sequence);
    try testing.expectEqual(@as(u32, 51), c.last_send_tick);
}

test "transportPollOnce drops a malformed packet and bumps the right counter" {
    // Send a raw too-short buffer (< HEADER_BYTES) directly through
    // a bare socket so the transport is forced to take the
    // BufferTooShort branch.
    var server: Transport = undefined;
    const server_ep = try bindLoopbackServer(&server);
    defer transportDeinit(&server);

    var attacker = try socket.open();
    defer socket.close_(&attacker);
    try socket.setNonBlocking(&attacker);

    const garbage = "tiny";
    try socket.send(&attacker, garbage, server_ep);

    // Drain — handler must never be invoked because the parse
    // step failed. Bound the attempts to keep the test fast.
    var ctx: HandlerCtx = .{ .packets = undefined, .count = 0 };
    var attempts: u32 = 0;
    while (attempts < 10_000) : (attempts += 1) {
        _ = transportPollOnce(&server, 0, &ctx, recordingHandler);
        if (server.packets_received_total >= 1) break;
    } else {
        return error.LoopbackDeliveryTimeout;
    }

    try testing.expectEqual(@as(u64, 1), server.packets_received_total);
    try testing.expectEqual(@as(u64, 1), server.packets_dropped_too_short);
    try testing.expectEqual(@as(u32, 0), ctx.count);
}

test "transportPollOnce drops a wrong-protocol packet" {
    var server: Transport = undefined;
    const server_ep = try bindLoopbackServer(&server);
    defer transportDeinit(&server);

    var attacker = try socket.open();
    defer socket.close_(&attacker);
    try socket.setNonBlocking(&attacker);

    // Build a 24-byte buffer with everything zeroed (protocol_id == 0).
    var buf: [24]u8 = std.mem.zeroes([24]u8);
    try socket.send(&attacker, &buf, server_ep);

    var ctx: HandlerCtx = .{ .packets = undefined, .count = 0 };
    var attempts: u32 = 0;
    while (attempts < 10_000) : (attempts += 1) {
        _ = transportPollOnce(&server, 0, &ctx, recordingHandler);
        if (server.packets_received_total >= 1) break;
    } else {
        return error.LoopbackDeliveryTimeout;
    }

    try testing.expectEqual(@as(u64, 1), server.packets_received_total);
    try testing.expectEqual(@as(u64, 1), server.packets_dropped_bad_protocol);
    try testing.expectEqual(@as(u32, 0), ctx.count);
}

test "transportTimeoutSweep marks a stale peer disconnected" {
    var t: Transport = undefined;
    initInPlace(&t, .server);
    const peer = socket.Endpoint{ .host_addr = 0x0A000001, .host_port = 27015, ._pad = 0 };

    const idx = try transportCreateConnection(&t, peer, 100);
    try testing.expectEqual(connection.ConnectionState.pending, t.connections[idx].state);

    // 4 ticks since the peer was created — not stale yet.
    var swept = transportTimeoutSweep(&t, 104, 10);
    try testing.expectEqual(@as(u32, 0), swept);
    try testing.expectEqual(connection.ConnectionState.pending, t.connections[idx].state);

    // 50 ticks elapsed — well past the 10-tick timeout.
    swept = transportTimeoutSweep(&t, 150, 10);
    try testing.expectEqual(@as(u32, 1), swept);
    try testing.expectEqual(connection.ConnectionState.disconnected, t.connections[idx].state);

    // Subsequent sweeps are idempotent — already-disconnected
    // slots are skipped.
    swept = transportTimeoutSweep(&t, 200, 10);
    try testing.expectEqual(@as(u32, 0), swept);
}

test "transportDisconnect removes the peer from lookup but keeps the slot" {
    var t: Transport = undefined;
    initInPlace(&t, .server);
    const peer = socket.Endpoint{ .host_addr = 0x0A000001, .host_port = 27015, ._pad = 0 };

    const idx = try transportCreateConnection(&t, peer, 100);
    try testing.expectEqual(@as(?u32, 0), transportLookupConnection(&t, peer));

    transportDisconnect(&t, idx);
    try testing.expectEqual(@as(?u32, null), transportLookupConnection(&t, peer));
    // Slot still occupies a high-water entry until recycled.
    try testing.expectEqual(@as(u32, 1), t.connection_high_water);
    try testing.expectEqual(connection.ConnectionState.disconnected, t.connections[idx].state);

    // Idempotent — second disconnect doesn't blow up.
    transportDisconnect(&t, idx);
    try testing.expectEqual(connection.ConnectionState.disconnected, t.connections[idx].state);
}

// =============================================================================
// Pass 8.8 — synthetic packet loss tests
// =============================================================================

test "LossConfig: NO_LOSS has all-zero fields" {
    // Sanity-pin the no-loss constant. The hot path's branch in
    // `transportSendTo` checks `send_drop_u16 != 0` exclusively;
    // if NO_LOSS ever picked up a non-zero default the no-loss
    // path would silently start rolling.
    try testing.expectEqual(@as(u16, 0), NO_LOSS.send_drop_u16);
    try testing.expectEqual(@as(u64, 0), NO_LOSS.rng_seed);
}

test "lossConfigFromFraction: 0.0 → threshold 0 (no drop)" {
    const cfg = lossConfigFromFraction(0.0, 0);
    try testing.expectEqual(@as(u16, 0), cfg.send_drop_u16);
}

test "lossConfigFromFraction: 1.0 → threshold 65535 (drop-all)" {
    // Documented clamp: 1.0 rounds to 65536 which is out of u16
    // range, so the helper clamps to 65535. With threshold ==
    // 65535, every roll except exactly 65535 drops — a 1-in-65536
    // leak that's invisible to the test counts here.
    const cfg = lossConfigFromFraction(1.0, 0);
    try testing.expectEqual(@as(u16, 65535), cfg.send_drop_u16);
}

test "lossConfigFromFraction: 0.05 → ~5% threshold" {
    const cfg = lossConfigFromFraction(0.05, 0);
    // 0.05 * 65536 = 3276.8, rounds to 3277.
    try testing.expectEqual(@as(u16, 3277), cfg.send_drop_u16);
}

test "lossConfigFromFraction: negative fraction clamps to 0" {
    const cfg = lossConfigFromFraction(-0.5, 0);
    try testing.expectEqual(@as(u16, 0), cfg.send_drop_u16);
}

test "lossConfigFromFraction: > 1.0 clamps to drop-all" {
    const cfg = lossConfigFromFraction(2.0, 0);
    try testing.expectEqual(@as(u16, 65535), cfg.send_drop_u16);
}

test "lossRollDrop: threshold 0 returns false without touching RNG" {
    var r = rng.init(0xCAFE);
    const state_before = r.s;
    const dropped = lossRollDrop(&r, 0);
    try testing.expectEqual(false, dropped);
    // RNG state must be untouched — the no-loss case is genuinely
    // zero cost (CLAUDE rule 8: pay only for what you use).
    try testing.expectEqual(state_before[0], r.s[0]);
    try testing.expectEqual(state_before[1], r.s[1]);
    try testing.expectEqual(state_before[2], r.s[2]);
    try testing.expectEqual(state_before[3], r.s[3]);
}

test "lossRollDrop: threshold 65535 drops virtually always" {
    // Threshold 65535 means "drop iff roll < 65535". Out of
    // 65536 possible rolls, exactly one (65535 itself) escapes.
    // Over 10,000 rolls with a fixed seed we expect 0 escapes
    // in practice.
    var r = rng.init(LOSS_DEFAULT_SEED);
    var dropped: u32 = 0;
    var i: u32 = 0;
    while (i < 10_000) : (i += 1) {
        if (lossRollDrop(&r, 65535)) dropped += 1;
    }
    // Allow up to two non-drops across 10k samples — a 99.97%
    // confidence band for the 1/65536 escape rate.
    try testing.expect(dropped >= 9_998);
}

test "lossRollDrop: 5% threshold lands in expected statistical band" {
    // 0.05 → 3277/65536. Over 10,000 trials the expected drop count
    // is 500. With p ≈ 0.05, the standard deviation is
    // sqrt(10000 * 0.05 * 0.95) ≈ 21.8, so ±5σ is roughly [391, 609].
    // We assert a wider [350, 650] band so a future RNG tweak
    // doesn't make the test flaky.
    var r = rng.init(0xDEADBEEF_CAFEBABE);
    var dropped: u32 = 0;
    var i: u32 = 0;
    while (i < 10_000) : (i += 1) {
        if (lossRollDrop(&r, 3277)) dropped += 1;
    }
    try testing.expect(dropped >= 350);
    try testing.expect(dropped <= 650);
}

test "lossRollDrop: same seed + threshold produces identical drop pattern" {
    // Determinism pin: bit-reproducible drops are load-bearing
    // for the replay harness and for cross-machine reproduction
    // of a packet-loss bug. CLAUDE rule 16: say why.
    var r_a = rng.init(0x123456_789ABCDE);
    var r_b = rng.init(0x123456_789ABCDE);
    var i: u32 = 0;
    while (i < 1024) : (i += 1) {
        const drop_a = lossRollDrop(&r_a, 3277);
        const drop_b = lossRollDrop(&r_b, 3277);
        try testing.expectEqual(drop_a, drop_b);
    }
}

test "transportSetLoss: installs config and re-seeds RNG" {
    var t: Transport = undefined;
    _ = try bindLoopbackServer(&t);
    defer transportDeinit(&t);

    const cfg = lossConfigFromFraction(0.5, 0xFEED_BABE);
    transportSetLoss(&t, cfg);

    try testing.expectEqual(cfg.send_drop_u16, t.loss_config.send_drop_u16);
    try testing.expectEqual(cfg.rng_seed, t.loss_config.rng_seed);
    // RNG must be in the seeded state. Verify by replaying the
    // first u64: a fresh `rng.init(seed)` from the same seed
    // must produce the same first output.
    var probe = rng.init(cfg.rng_seed);
    const expected = rng.next_u64(&probe);
    const actual = rng.next_u64(&t.loss_rng);
    try testing.expectEqual(expected, actual);
}

test "transportSendTo: 100% loss drops every packet but advances sequence" {
    // The drop-all path: configure loss with threshold 65535 and
    // seed it so the (extremely rare) escape doesn't bite this
    // test. Verify (1) the server receives zero packets, (2) the
    // client's outgoing_sequence advances anyway, (3) the
    // synthetic_send_drops_total counter matches the send count,
    // (4) the kernel `WouldBlock` path doesn't fire (no actual
    // `sendto` happened). CLAUDE rule 11: positive form.
    var server: Transport = undefined;
    const server_ep = try bindLoopbackServer(&server);
    defer transportDeinit(&server);

    var client: Transport = undefined;
    _ = try bindLoopbackClient(&client);
    defer transportDeinit(&client);

    const server_idx = try transportCreateConnection(&client, server_ep, 0);

    // Drop every packet (modulo the 1-in-65536 escape).
    transportSetLoss(&client, .{
        .send_drop_u16 = 65535,
        ._pad = @splat(0),
        .rng_seed = LOSS_DEFAULT_SEED,
    });

    const send_count: u32 = 50;
    var i: u32 = 0;
    while (i < send_count) : (i += 1) {
        try transportSendTo(&client, server_idx, .ping, &.{}, @intCast(i + 1));
    }

    // Outgoing sequence advanced once per send call.
    try testing.expectEqual(send_count, client.connections[server_idx].outgoing_sequence);
    // Counter caught every drop (with extremely high probability
    // — 1 in 65536 per send).
    try testing.expect(client.synthetic_send_drops_total >= send_count - 1);

    // Server saw nothing. Drain a few times to confirm the queue
    // really is empty (not just briefly empty).
    var ctx: HandlerCtx = .{ .packets = undefined, .count = 0 };
    var attempts: u32 = 0;
    while (attempts < 100) : (attempts += 1) {
        _ = transportPollOnce(&server, 0, &ctx, recordingHandler);
    }
    try testing.expectEqual(@as(u32, 0), ctx.count);
}

test "transportSendTo: 0% loss leaves the synthetic-drop counter at zero" {
    // Sanity: the no-loss path must not bump the counter, ever.
    // Regression pin for the predicted-not-taken branch.
    var server: Transport = undefined;
    const server_ep = try bindLoopbackServer(&server);
    defer transportDeinit(&server);

    var client: Transport = undefined;
    _ = try bindLoopbackClient(&client);
    defer transportDeinit(&client);

    const server_idx = try transportCreateConnection(&client, server_ep, 0);

    // Default is NO_LOSS; verify it explicitly.
    try testing.expectEqual(@as(u16, 0), client.loss_config.send_drop_u16);

    var i: u32 = 0;
    while (i < 20) : (i += 1) {
        try transportSendTo(&client, server_idx, .ping, &.{}, @intCast(i + 1));
    }
    try testing.expectEqual(@as(u64, 0), client.synthetic_send_drops_total);
}

test "transportSendTo: ~5% loss lands inside the expected statistical band" {
    // End-to-end statistical check: send 1000 packets with a 5%
    // loss config and verify the server receives between 900 and
    // 990 of them. The expected drop count is 50 ± ≊ 22 (±5σ),
    // i.e. expected received ∈ [905, 995]. The looser [900, 990]
    // band keeps the test from flaking on a future RNG tweak.
    var server: Transport = undefined;
    const server_ep = try bindLoopbackServer(&server);
    defer transportDeinit(&server);

    var client: Transport = undefined;
    _ = try bindLoopbackClient(&client);
    defer transportDeinit(&client);

    const server_idx = try transportCreateConnection(&client, server_ep, 0);

    // Accept the client up-front so packets are dispatched with
    // a known conn_index rather than the stranger path.
    const client_ep = try socket.localEndpoint(&client.socket);
    _ = try transportCreateConnection(&server, client_ep, 0);

    transportSetLoss(&client, lossConfigFromFraction(0.05, LOSS_DEFAULT_SEED));

    // Count dispatched packets directly via a side counter on
    // the handler. The 16-slot `HandlerCtx` used in other tests
    // is too small for the 1000-packet burst here; a counting-
    // only handler is the right shape.
    const CountCtx = struct { count: u32 };
    var cc: CountCtx = .{ .count = 0 };
    const counting = struct {
        fn h(
            ctx_in: ?*anyopaque,
            _: socket.Endpoint,
            _: ?u32,
            _: packet.Header,
            _: []const u8,
        ) void {
            const cast: *CountCtx = @ptrCast(@alignCast(ctx_in.?));
            cast.count += 1;
        }
    }.h;

    // Interleave sends with polls so the kernel's recv buffer
    // doesn't overflow at 1000 packets queued. Loopback recv
    // buffer is typically ~200 KiB; 1000 × 24-byte headers fits,
    // but pinging in batches of 50 + draining keeps margin.
    const send_count: u32 = 1000;
    const batch_size: u32 = 50;
    var sent: u32 = 0;
    while (sent < send_count) {
        const this_batch = @min(batch_size, send_count - sent);
        var j: u32 = 0;
        while (j < this_batch) : (j += 1) {
            try transportSendTo(&client, server_idx, .ping, &.{}, sent + j + 1);
        }
        sent += this_batch;
        // Drain whatever the kernel handed us so far.
        var poll_attempts: u32 = 0;
        while (poll_attempts < 1000) : (poll_attempts += 1) {
            const dispatched = transportPollOnce(&server, 0, &cc, counting);
            if (dispatched == 0) break;
        }
    }
    // Final drain to catch any in-flight packets.
    var final_attempts: u32 = 0;
    while (final_attempts < 10_000 and cc.count + client.synthetic_send_drops_total < send_count) : (final_attempts += 1) {
        _ = transportPollOnce(&server, 0, &cc, counting);
    }

    // Drop count is in the expected band.
    try testing.expect(client.synthetic_send_drops_total >= 25);
    try testing.expect(client.synthetic_send_drops_total <= 100);
    // Received count + dropped count == sent count (no other
    // path can absorb a packet on loopback).
    try testing.expectEqual(@as(u64, send_count), cc.count + client.synthetic_send_drops_total);
}

test "transportSendTo: same seed reproduces drop pattern across two transports" {
    // Determinism pin at the integration layer: two client
    // transports configured with the same `LossConfig` produce
    // identical drop counts after identical send sequences.
    var server_a: Transport = undefined;
    const server_a_ep = try bindLoopbackServer(&server_a);
    defer transportDeinit(&server_a);

    var client_a: Transport = undefined;
    _ = try bindLoopbackClient(&client_a);
    defer transportDeinit(&client_a);

    var server_b: Transport = undefined;
    const server_b_ep = try bindLoopbackServer(&server_b);
    defer transportDeinit(&server_b);

    var client_b: Transport = undefined;
    _ = try bindLoopbackClient(&client_b);
    defer transportDeinit(&client_b);

    const server_idx_a = try transportCreateConnection(&client_a, server_a_ep, 0);
    const server_idx_b = try transportCreateConnection(&client_b, server_b_ep, 0);

    const cfg = lossConfigFromFraction(0.20, 0xABCDEF_012345);
    transportSetLoss(&client_a, cfg);
    transportSetLoss(&client_b, cfg);

    var i: u32 = 0;
    while (i < 256) : (i += 1) {
        try transportSendTo(&client_a, server_idx_a, .ping, &.{}, @intCast(i + 1));
        try transportSendTo(&client_b, server_idx_b, .ping, &.{}, @intCast(i + 1));
    }

    try testing.expectEqual(
        client_a.synthetic_send_drops_total,
        client_b.synthetic_send_drops_total,
    );
}
