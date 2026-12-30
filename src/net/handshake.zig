//! Handshake protocol + heartbeat scheduler.
//!
//! This module is the **policy** layer that sits on top of
//! `net/transport.zig`'s mechanism. It owns:
//!
//!   * The four-message handshake state machine that drives a
//!     connection from `pending` → `connected`.
//!   * The retransmit scheduler that resends a `handshake_request`
//!     when a pending client hasn't heard back yet.
//!   * The heartbeat scheduler that emits a `ping` when a connected
//!     peer is about to fall outside the timeout window because sim
//!     hasn't otherwise sent it anything recently.
//!   * Wire encoding for the `handshake_response` payload (20 bytes:
//!     `client_id` u32 + `server_start_tick` u32 + `map_id` u64 +
//!     `version` 2 × u16).
//!   * Telling a client on another map than the server's, or of a build that
//!     cannot play with the server's, to stay out.
//!
//! What this module does NOT decide:
//!
//!   * Engine wiring. `net/net.zig`'s `NetState` owns the transport
//!     and drives the per-tick poll; this module only supplies the
//!     handshake handlers and the tick schedulers that pipeline
//!     calls.
//!   * RTT measurement / `pong` reply. Pings are keep-alive only —
//!     receivers do not echo. Round-trip ping/pong (RTT measurement
//!     for lag compensation) is future work.
//!   * Reliable retransmit of arbitrary payloads. The handshake
//!     module schedules `handshake_request` retransmits because the
//!     handshake is the one thing that *must* arrive; everything
//!     else after `connected` is best-effort UDP per CS/Quake-style
//!     netcode.
//!
//! State machine, server side
//! --------------------------
//!
//! ```
//! unknown source
//!   |
//!   v
//! handshake_request received from unknown source
//!   |  (serverHandlePacket → transportCreateConnection)
//!   v
//! pending  -- send handshake_response with payload (client_id, server_tick)
//!   |
//!   |  (any subsequent packet from the peer carries an ack pair;
//!   |   transport.transportPollOnce calls connectionAbsorbAckPair
//!   |   which flips latest_acked_received_anything to true)
//!   v
//! connected  -- serverTick promotes pending → connected once the
//!               peer has acked at least one of our sends. After
//!               that, sim's outbound payloads carry the ack; if
//!               sim has no payload, the heartbeat scheduler emits
//!               a ping.
//!   |
//!   |  (timeoutSweep declares disconnected after timeout_ticks
//!   |   without recv)
//!   v
//! disconnected
//! ```
//!
//! State machine, client side
//! --------------------------
//!
//! ```
//! clientInit (caller knows the server endpoint a priori)
//!   |  (transportCreateConnection for the server slot,
//!   |   then send handshake_request)
//!   v
//! pending
//!   |  (clientTick retransmits handshake_request when stale)
//!   |  (clientHandlePacket transitions to connected when
//!   |   handshake_response arrives and parses cleanly)
//!   v
//! connected
//!   |  (clientTick emits a ping when last_send_tick is stale)
//!   |  (sim's input/snapshot path, in later passes, replaces
//!   |   the heartbeat with real payload)
//!   v
//! disconnected (timeoutSweep, same as server)
//! ```
//!
//! Why "promotion on first ack from peer" and not "store the
//! handshake_response sequence and check it against the ack bitmask"
//! --------------------------------------------------------------
//! During the pending phase, the server has only sent
//! `handshake_response` (and possibly retransmits of it). Any ack
//! pair the peer sends back necessarily references one of those.
//! The one exception is `handshake_request`: its sender has received
//! nothing, so the transport reads no ack from it. Without that, a retry
//! would promote a peer whose answer got lost, and it would be sent
//! snapshots before it knows which player it is. Storing the specific
//! sequence + checking it against the peer's ack bitmask would buy
//! us nothing here and would cost an extra field on `Connection`.
//!
//! The argument breaks down once sim starts sending in addition to
//! the handshake — that's why the `connected` transition gates the
//! sim send path. Until the transition fires, the only outbound is
//! `handshake_response`, so any ack means it landed.
//!
//! Allocator
//! ---------
//! Zero. Both context structs (`ServerHandshake`, `ClientHandshake`)
//! are value-typed with no pointers to heap data. Caller allocates
//! them inline (typically on `Engine`).
//!
//! Threading
//! ---------
//! Same as `net/transport.zig`: not thread-safe. One context per
//! transport, both owned by the sim driver.
//!
//! References
//! ----------
//! * Glenn Fiedler, "Networking for Game Programmers" (2008–2014)
//!   chapters 9–10 — the canonical reliability + connection setup
//!   patterns for UDP game protocols.
//! * Quake 3's `netchan_t.lastReceived` — the same heartbeat-vs-
//!   sweep idea, written 25 years ago in C.

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");
const sim_network = @import("sim_network.zig");
const socket = @import("../platform/socket.zig");
const map_card = @import("map_card.zig");
const packet = @import("packet.zig");
const connection = @import("connection.zig");
const versions = @import("../core/version.zig");
const transport = @import("transport.zig");

// =============================================================================
// Config
// =============================================================================

/// Tunables for the handshake + heartbeat scheduler. Defaults are
/// sized for a 128 Hz sim tick (`SIM_HZ` from `limits.zig`); a
/// future caller may tune them per server load.
///
/// Why all four are explicit, not derived from one knob: the four
/// numbers serve different goals and only loosely correlate. The
/// retransmit interval needs to be a few RTTs (LAN: ~10 ms,
/// internet: ~100 ms) so a lost handshake_request doesn't wedge a
/// client; the heartbeat interval is half the timeout so a peer
/// goes silent for at most one heartbeat-width before being culled;
/// the timeout is the user-visible "how long does a stalled peer
/// linger" knob. A single derived knob would conflate them.
pub const HandshakeConfig = struct {
    /// Pending clients retransmit `handshake_request` every N
    /// ticks until the response arrives. Default ≈ 250 ms at 128 Hz.
    /// Sized larger than the worst plausible LAN RTT (~10 ms) so a
    /// single jittered ack doesn't trigger a duplicate request.
    handshake_resend_interval_ticks: u32,

    /// Connected peers send a `ping` every N ticks if sim hasn't
    /// otherwise sent them a packet. Default ≈ 2 s at 128 Hz.
    /// Sized to half the timeout so two missed heartbeats trip
    /// the disconnect; a single drop is recoverable.
    heartbeat_interval_ticks: u32,

    /// `transportTimeoutSweep` declares a peer disconnected after
    /// this many ticks of no recv. Default ≈ 5 s at 128 Hz —
    /// generous enough that a few seconds of network instability
    /// don't kill an active session, tight enough that a crashed
    /// peer doesn't squat on a slot for minutes.
    timeout_ticks: u32,

    /// The map this machine plays. A server shows it to whoever asks, and a
    /// client only joins a server with the same one.
    map: map_card.MapCard = .{},
};

pub const DEFAULT_CONFIG: HandshakeConfig = .{
    .handshake_resend_interval_ticks = limits.SIM_HZ / 4, // ~250 ms
    .heartbeat_interval_ticks = limits.SIM_HZ * 2, //        ~2 s
    .timeout_ticks = limits.SIM_HZ * 5, //                   ~5 s
};

comptime {
    // Heartbeat must fire at least twice inside the timeout window,
    // otherwise the receiver of our heartbeat may sweep us before
    // the second one arrives. CLAUDE rule 11: positive form, "at
    // least one heartbeat per half-window".
    assert(DEFAULT_CONFIG.heartbeat_interval_ticks * 2 <= DEFAULT_CONFIG.timeout_ticks);
    // Retransmit interval must be smaller than the heartbeat
    // interval; otherwise a pending client would heartbeat (which
    // is undefined for pending peers) before retrying.
    assert(DEFAULT_CONFIG.handshake_resend_interval_ticks <= DEFAULT_CONFIG.heartbeat_interval_ticks);
    // Caps must be strictly positive — zero would degenerate to
    // "fire every tick" which is a different (broken) protocol.
    assert(DEFAULT_CONFIG.handshake_resend_interval_ticks > 0);
    assert(DEFAULT_CONFIG.heartbeat_interval_ticks > 0);
    assert(DEFAULT_CONFIG.timeout_ticks > 0);
}

// =============================================================================
// handshake_response payload
// =============================================================================

/// Payload of a `handshake_response` packet — 20 bytes, and more may follow
/// from a newer server.
///
/// Wire format: native little-endian (same as `Header`). The first two
/// fields are u32 because the lifetime caps for client_id (32
/// players) and tick (overflow at ~14 days @ 128 Hz) easily fit.
///
/// We don't use an `extern struct` here because the buffer is
/// small enough to encode field-by-field with explicit byte
/// offsets, which makes the wire layout obvious without needing a
/// `comptime { assert(@offsetOf(...)) }` block. CLAUDE rule 16:
/// say why — explicit byte writes are easier to audit at the wire
/// boundary than implicit struct layout.
pub const HANDSHAKE_RESPONSE_BYTES: u32 = PLAIN_RESPONSE_BYTES + versions.BYTES;
/// The same from before there were versions. Those builds take no other size.
const PLAIN_RESPONSE_BYTES: u32 = 16;

/// Decoded form of a `handshake_response` payload.
pub const HandshakeResponse = struct {
    /// Server-assigned id for this client. v1 maps it directly to
    /// the connection slot index on the server, so the client can
    /// later assert `client_id < MAX_NET_PLAYERS`. Stable for the
    /// lifetime of the connection.
    client_id: u32,
    /// Server's `now_tick` at the moment of accept. Pass 8.4 will
    /// use this to align client prediction with server time.
    server_start_tick: u32,
    /// `map_card.MapCard.id` of the map the server plays.
    map_id: u64,
    /// Which builds the server plays with.
    version: versions.Version,
};

/// Write `response` into `out` (must be ≥ 20 bytes). Returns the
/// number of bytes written.
///
/// CLAUDE rule 5: 8 lines.
pub fn encodeHandshakeResponse(response: HandshakeResponse, out: []u8) u32 {
    assert(out.len >= HANDSHAKE_RESPONSE_BYTES);
    std.mem.writeInt(u32, out[0..4], response.client_id, .little);
    std.mem.writeInt(u32, out[4..8], response.server_start_tick, .little);
    std.mem.writeInt(u64, out[8..16], response.map_id, .little);
    versions.write(response.version, out[PLAIN_RESPONSE_BYTES..HANDSHAKE_RESPONSE_BYTES]);
    return HANDSHAKE_RESPONSE_BYTES;
}

pub const DecodeHandshakeError = error{
    PayloadSizeMismatch,
    /// No server has that many slots. The id indexes tables everywhere.
    ClientIdOutOfRange,
};

/// Parse a `handshake_response` payload. Caller has already
/// validated the packet header — this just does the little-endian decode.
pub fn decodeHandshakeResponse(payload: []const u8) DecodeHandshakeError!HandshakeResponse {
    if (payload.len < PLAIN_RESPONSE_BYTES) {
        return DecodeHandshakeError.PayloadSizeMismatch;
    }
    // Paired read-back of the size guard above (CLAUDE rule 3/11) —
    // the three fixed-offset reads below depend on it.
    assert(payload.len >= PLAIN_RESPONSE_BYTES);
    const client_id = std.mem.readInt(u32, payload[0..4], .little);
    if (client_id >= limits.MAX_NET_PLAYERS) return DecodeHandshakeError.ClientIdOutOfRange;
    return .{
        .client_id = client_id,
        .server_start_tick = std.mem.readInt(u32, payload[4..8], .little),
        .map_id = std.mem.readInt(u64, payload[8..16], .little),
        .version = versions.read(payload[PLAIN_RESPONSE_BYTES..]),
    };
}

// =============================================================================
// Server side
// =============================================================================

/// Per-server state for the handshake module. Owns nothing the
/// transport doesn't already own; the handshake counters live
/// here so a future debug HUD can read them without scanning the
/// transport's parse-error counters (those are about garbled wire
/// packets, these are about handshake mechanics).
///
/// Field ordering: hot-path (transport pointer + config) first,
/// then diagnostic counters.
pub const ServerHandshake = struct {
    transport: *transport.Transport,
    config: HandshakeConfig,
    /// `now_tick` value handed to `serverTick` most recently. Stored
    /// so test fixtures and a future debug HUD can reason about how
    /// fresh the handshake state is without keeping a parallel clock.
    last_tick: u32,

    // Diagnostic counters — monotonic, never reset.

    /// Total `handshake_request` packets accepted (includes
    /// retransmits we collapse into "no-op, peer already pending").
    handshake_requests_received_total: u64,
    /// `handshake_request` packets dropped because every connection
    /// slot was live. Should stay at 0 in normal play (server caps
    /// at `MAX_NET_PLAYERS`); a non-zero value means a future op
    /// needs to look at admission control.
    handshake_requests_table_full_total: u64,
    /// Times somebody was told that our builds cannot play together.
    handshake_requests_unfit_total: u64,
    /// `handshake_response` packets serialised and handed to
    /// `transportSendTo`. Includes retransmits prompted by a
    /// duplicate `handshake_request`.
    handshake_responses_sent_total: u64,
    /// Count of `pending → connected` transitions detected by
    /// `serverTick`. Should equal the number of clients that
    /// successfully completed the handshake.
    promotions_total: u64,
    /// `ping` heartbeats emitted from `serverTick` because sim
    /// hadn't otherwise sent the peer anything recently.
    pings_sent_total: u64,
    /// `handshake_response` send failures (kernel buffer full or
    /// similar `SendError`). On a healthy LAN this stays at 0.
    response_send_errors_total: u64,
    /// Times somebody was told the map.
    map_answers_sent_total: u64,
    /// `ping` send failures. Same rationale as above.
    ping_send_errors_total: u64,
};

/// Initialise a server handshake context. Caller has already
/// initialised the transport (`transportInitServer`) — this just
/// pins the config and zeroes counters.
///
/// CLAUDE rule 13: in-place init, never returns by value.
pub fn serverInit(
    self: *ServerHandshake,
    t: *transport.Transport,
    config: HandshakeConfig,
) void {
    assert(t.role == .server);
    assert(config.handshake_resend_interval_ticks > 0);

    self.transport = t;
    self.config = config;
    self.last_tick = 0;
    self.handshake_requests_received_total = 0;
    self.handshake_requests_table_full_total = 0;
    self.handshake_requests_unfit_total = 0;
    self.handshake_responses_sent_total = 0;
    self.promotions_total = 0;
    self.pings_sent_total = 0;
    self.response_send_errors_total = 0;
    self.map_answers_sent_total = 0;
    self.ping_send_errors_total = 0;
}

/// Send a `handshake_response` to the peer at `conn_index`. Used
/// both for the initial response (`serverHandlePacket` on
/// successful accept) and retransmits triggered by a duplicate
/// request.
///
/// On `SendError`, the response counter still increments (we did
/// the work) but `response_send_errors_total` also increments.
/// CLAUDE rule 17: errors are surfaced, not swallowed.
///
/// CLAUDE rule 5: 22 lines.
fn sendHandshakeResponseTo(
    self: *ServerHandshake,
    conn_index: u32,
    now_tick: u32,
) void {
    assert(conn_index < self.transport.connection_high_water);

    var payload_buf: [HANDSHAKE_RESPONSE_BYTES]u8 = undefined;
    const written = encodeHandshakeResponse(.{
        .client_id = conn_index,
        .server_start_tick = now_tick,
        .map_id = self.config.map.id,
        .version = versions.ours,
    }, &payload_buf);
    assert(written == HANDSHAKE_RESPONSE_BYTES);

    transport.transportSendTo(
        self.transport,
        conn_index,
        .handshake_response,
        payload_buf[0..written],
        now_tick,
    ) catch |err| switch (err) {
        // Send errors don't disqualify the handshake — the peer's
        // own retransmit will give us another chance next tick.
        // We just record the failure for later debugging. The
        // `else => ...` shape (CLAUDE rule 17) handles every
        // variant of `SendError` uniformly because none of them
        // is recoverable here — a future debug session that wants
        // per-variant counters can split the switch.
        else => {
            self.response_send_errors_total += 1;
            return;
        },
    };

    self.handshake_responses_sent_total += 1;
}

/// Tell `source`, whose build cannot play with this one, to stay out. It gets
/// no place in the match for asking.
fn turnAway(self: *ServerHandshake, source: socket.Endpoint, guest: versions.Version) void {
    assert(self.transport.role == .server);
    assert(versions.fit(guest, versions.ours) != .plays);
    var payload: [HANDSHAKE_RESPONSE_BYTES]u8 = undefined;
    // A build from before there were versions only understands that the map
    // is another one, so that is what everybody hears.
    const written = encodeHandshakeResponse(.{ .client_id = 0, .server_start_tick = self.last_tick, .map_id = ~self.config.map.id, .version = versions.ours }, &payload);
    const length = if (guest.speaks == versions.none.speaks) PLAIN_RESPONSE_BYTES else written;
    self.handshake_requests_unfit_total += 1;
    // They ask again if it gets lost.
    transport.transportAnswer(self.transport, source, .handshake_response, payload[0..length]) catch {
        self.response_send_errors_total += 1;
    };
}

/// Tell `source` which map this server plays. Strangers may ask, and get no
/// place in the match for it.
pub fn serverAnswerMap(self: *ServerHandshake, source: socket.Endpoint, payload: []const u8) void {
    assert(self.transport.role == .server);
    // Never answer with more than was sent: see `map_card.CARD_BYTES`.
    if (payload.len < map_card.CARD_BYTES) return;
    // Harnesses that run both ends themselves do not name their map.
    if (self.config.map.text().len == 0) return;
    var card: [map_card.CARD_BYTES]u8 = undefined;
    map_card.encode(&self.config.map, &card);
    transport.transportAnswer(self.transport, source, .map_response, &card) catch {
        // They ask again.
        self.response_send_errors_total += 1;
        return;
    };
    self.map_answers_sent_total += 1;
}

/// `PacketHandler`-shape callback. `ctx` must be a `*ServerHandshake`.
///
/// **Caller contract**: invoke `serverTick(self, now_tick)` before
/// the surrounding `transportPollOnce` call so that `self.last_tick`
/// reflects the tick we're processing. `serverHandlePacket` reads
/// `last_tick` to seed `connectionInit.now_tick` and to stamp the
/// `server_start_tick` field of the outgoing `handshake_response`.
/// Skipping `serverTick` is not unsafe — we just attribute the new
/// connection to whatever tick was last set, which is the wrong
/// value but doesn't corrupt state.
///
/// Branches:
///   * `handshake_request` from unknown source → create a new
///     pending slot and reply with `handshake_response`. On
///     `TableFull`, drop and bump the diagnostic counter. A build that
///     cannot play with this one is turned away instead.
///   * `handshake_request` from a known peer (already pending) →
///     resend the response. The peer is retransmitting; their
///     first response was lost.
///   * Any other packet from a known peer → no-op here. The
///     transport already updated the peer's ack tracker via
///     `connectionAbsorbAckPair`; `serverTick` will see
///     `latest_acked_received_anything == true` next tick and
///     promote.
///   * Any packet from an unknown source that isn't a
///     handshake_request → drop silently. Counters live on the
///     transport (`packets_dropped_*`).
///
/// CLAUDE rule 5: 32 lines.
pub fn serverHandlePacket(
    ctx: ?*anyopaque,
    source: socket.Endpoint,
    conn_index: ?u32,
    header: packet.Header,
    payload: []const u8,
) void {
    const self: *ServerHandshake = @ptrCast(@alignCast(ctx.?));

    const ptype = packet.typeOf(header);

    if (ptype == .handshake_request) {
        self.handshake_requests_received_total += 1;
        const now_tick = self.last_tick;

        if (conn_index) |idx| {
            // Known peer retransmitting because their first
            // response was lost. Resend to the same slot.
            assert(idx < self.transport.connection_high_water);
            sendHandshakeResponseTo(self, idx, now_tick);
            return;
        }

        const guest = versions.read(payload);
        if (versions.fit(guest, versions.ours) != .plays) return turnAway(self, source, guest);

        // Unknown peer — try to allocate a slot.
        const new_idx = transport.transportCreateConnection(
            self.transport,
            source,
            now_tick,
        ) catch |err| {
            switch (err) {
                error.TableFull => self.handshake_requests_table_full_total += 1,
                // `AlreadyExists` is impossible here: we asked
                // the transport to look up `source` itself before
                // dispatching, and got `null`. CLAUDE rule 11:
                // assert the impossible to catch a future
                // refactor that breaks the precondition.
                error.AlreadyExists => unreachable,
            }
            return;
        };
        sendHandshakeResponseTo(self, new_idx, now_tick);
        return;
    }

    // Other packet types from known peers are absorbed by the
    // transport (ack tracking, last_recv_tick). `serverTick`
    // handles the pending → connected transition.
}

/// Called once per sim tick. Walks the connection table and:
///   * promotes pending peers that have acked our handshake_response.
///   * sends `ping` heartbeats to connected peers gone quiet.
///
/// `transportTimeoutSweep` is a separate caller-side concern —
/// invoke it from the same tick loop, after this function.
///
/// CLAUDE rule 5: 32 lines.
pub fn serverTick(self: *ServerHandshake, now_tick: u32) void {
    self.last_tick = now_tick;
    assert(self.transport.connection_high_water <= limits.MAX_NET_CONNECTIONS);

    var i: u32 = 0;
    while (i < self.transport.connection_high_water) : (i += 1) {
        const c = &self.transport.connections[i];

        if (c.state == .pending) {
            // Promote when the peer has acked at least one of our
            // sends. During pending we've only sent
            // handshake_response, so any ack means it landed.
            if (c.latest_acked_received_anything) {
                c.state = .connected;
                self.promotions_total += 1;
            }
            continue;
        }

        if (c.state == .connected) {
            // Heartbeat: emit a ping if we haven't sent anything
            // for at least heartbeat_interval_ticks. Wrap-aware
            // (CLAUDE rule 18, same idiom as transportTimeoutSweep).
            const since_send: u32 = now_tick -% c.last_send_tick;
            if (since_send >= self.config.heartbeat_interval_ticks) {
                transport.transportSendTo(
                    self.transport,
                    i,
                    .ping,
                    &.{},
                    now_tick,
                ) catch |err| switch (err) {
                    else => {
                        self.ping_send_errors_total += 1;
                        continue;
                    },
                };
                self.pings_sent_total += 1;
            }
            continue;
        }

        // The only states left are the skipped ones — asserted as a
        // blatantly-true negative-space invariant (CLAUDE rule 11)
        // so a future state added to `ConnectionState` lights up here
        // instead of being silently ignored.
        assert(c.state == .invalid or c.state == .disconnected);
    }
}

// =============================================================================
// Client side
// =============================================================================

/// Per-client state. v1 has exactly one server peer, so the
/// context tracks that one slot's index plus the response payload
/// once it arrives.
///
/// Field ordering: hot-path first, then state, then counters.
pub const ClientHandshake = struct {
    transport: *transport.Transport,
    config: HandshakeConfig,
    /// Slot index for the server in the client's connection table.
    /// Always 0 in v1 (one peer); kept as a field so a future
    /// reconfiguration that pre-populates other slots doesn't
    /// silently break this code.
    server_conn_index: u32,
    /// `handshake_response` payload once received. `received` is
    /// the gate — until it flips, `client_id` and `server_start_tick`
    /// are zero placeholders.
    response: HandshakeResponse,
    response_received: bool,
    /// Why this client cannot play with the server that answered, or null.
    /// Nothing about it changes while the process runs, so it stops asking and
    /// waits to be closed.
    refusal: ?Refusal,
    /// `now_tick` value handed to `clientTick` most recently.
    /// Mirror of `ServerHandshake.last_tick` for the same reason.
    last_tick: u32,
    /// Tick on which we last sent a `handshake_request`. Drives the
    /// retransmit interval. Initialised to the tick of the first
    /// send by `clientInit`.
    last_handshake_request_tick: u32,
    /// Count of `handshake_request` packets we've actually sent
    /// (initial + retransmits) since the last `clientInit`.
    handshake_requests_sent_total: u32,

    // Diagnostic counters.

    /// `handshake_response` packets received from the server.
    /// Stays at 1 in normal play (a duplicate would mean the
    /// server lost our ack and retransmitted; counter helps
    /// surface that case).
    handshake_responses_received_total: u64,
    /// Responses dropped because their payload did not decode.
    handshake_responses_malformed_total: u64,
    /// `ping` heartbeats emitted from `clientTick`.
    pings_sent_total: u64,
    /// `handshake_request` send failures (kernel buffer full).
    request_send_errors_total: u64,
    /// `ping` send failures.
    ping_send_errors_total: u64,
};

pub const Refusal = enum {
    /// The server plays another map than this process.
    wrong_map,
    /// One of the two builds is too old for the other.
    guest_is_old,
    host_is_old,
};

/// Send a `handshake_request` to the server and bump the bookkeeping.
/// Used both by `clientInit` (first attempt) and `clientTick`
/// (retransmits).
///
/// CLAUDE rule 5: 16 lines.
fn sendHandshakeRequest(self: *ClientHandshake, now_tick: u32) void {
    assert(self.server_conn_index < self.transport.connection_high_water);

    var payload: [versions.BYTES]u8 = undefined;
    versions.write(versions.ours, &payload);
    transport.transportSendTo(
        self.transport,
        self.server_conn_index,
        .handshake_request,
        &payload,
        now_tick,
    ) catch |err| switch (err) {
        else => {
            self.request_send_errors_total += 1;
            return;
        },
    };

    self.last_handshake_request_tick = now_tick;
    self.handshake_requests_sent_total += 1;
}

/// Initialise a client handshake context. Allocates the server's
/// connection slot in the transport, sends the first
/// `handshake_request`, and seeds the retransmit clock.
///
/// `server_endpoint` must carry a non-zero port. The transport's
/// `transportCreateConnection` asserts the same; we re-assert here
/// because the asymmetry (server's endpoint comes from a config
/// file, client's comes from `recvfrom`) makes a zero port more
/// plausible at this call site.
///
/// CLAUDE rule 5: 18 lines.
pub fn clientInit(
    self: *ClientHandshake,
    t: *transport.Transport,
    server_endpoint: socket.Endpoint,
    config: HandshakeConfig,
    now_tick: u32,
) transport.CreateConnectionError!void {
    assert(t.role == .client);
    assert(server_endpoint.host_port != 0);

    self.transport = t;
    self.config = config;
    self.response = .{ .client_id = 0, .server_start_tick = 0, .map_id = 0, .version = versions.none };
    self.response_received = false;
    self.refusal = null;
    self.last_tick = now_tick;
    self.last_handshake_request_tick = 0;
    self.handshake_requests_sent_total = 0;
    self.handshake_responses_received_total = 0;
    self.handshake_responses_malformed_total = 0;
    self.pings_sent_total = 0;
    self.request_send_errors_total = 0;
    self.ping_send_errors_total = 0;

    self.server_conn_index = try transport.transportCreateConnection(
        t,
        server_endpoint,
        now_tick,
    );
    sendHandshakeRequest(self, now_tick);
}

/// `PacketHandler`-shape callback. `ctx` must be a `*ClientHandshake`.
///
/// Branches:
///   * `handshake_response` from the server slot → parse payload,
///     promote to connected, store the response. Subsequent
///     responses are absorbed silently (the server may have
///     retransmitted because our ack was lost; the second response
///     is identical to the first).
///   * Any other packet from the server slot → no-op here.
///   * Any packet from an unknown source → drop. The client only
///     talks to one server in v1, so anyone else is a stray.
///
/// CLAUDE rule 5: 24 lines.
pub fn clientHandlePacket(
    ctx: ?*anyopaque,
    source: socket.Endpoint,
    conn_index: ?u32,
    header: packet.Header,
    payload: []const u8,
) void {
    const self: *ClientHandshake = @ptrCast(@alignCast(ctx.?));
    _ = source; // identified via conn_index, not source

    if (conn_index == null) return;
    const idx = conn_index.?;
    if (idx != self.server_conn_index) return;

    if (packet.typeOf(header) != .handshake_response) return;

    self.handshake_responses_received_total += 1;

    // A malformed payload is counted and dropped. The server retransmits,
    // and a valid second response will reach this branch.
    const decoded = decodeHandshakeResponse(payload) catch {
        self.handshake_responses_malformed_total += 1;
        return;
    };

    // Playing on would mean misreading the server, or walking through its
    // walls. If it gave us a slot, that runs out by itself, because we fall
    // silent. The builds come first: another one may count its maps otherwise.
    if (!self.response_received) {
        self.refusal = switch (versions.fit(versions.ours, decoded.version)) {
            .guest_is_old => .guest_is_old,
            .host_is_old => .host_is_old,
            .plays => if (decoded.map_id != self.config.map.id) .wrong_map else null,
        };
        if (self.refusal != null) return;
    }

    // First response: store it, promote to connected.
    if (!self.response_received) {
        self.response = decoded;
        self.response_received = true;
        const c = &self.transport.connections[self.server_conn_index];
        // Pre: clientInit put us in pending; transport hasn't
        // disconnected us (the recvfrom that just delivered this
        // packet implies a live socket and a known peer).
        assert(c.state == .pending);
        c.state = .connected;
    }
    // Duplicate responses are no-ops; the response payload is
    // idempotent in v1 (client_id is stable).
}

/// Called once per sim tick. Drives the retransmit + heartbeat
/// scheduler.
pub fn clientTick(self: *ClientHandshake, now_tick: u32) void {
    self.last_tick = now_tick;
    assert(self.server_conn_index < self.transport.connection_high_water);

    const c = &self.transport.connections[self.server_conn_index];

    if (c.state == .pending) {
        // Ask for as long as it takes: the server may be full, restarting
        // or not started yet. Always from the same port, because each new
        // one would take another slot on a server that hears us and that
        // we cannot hear. So the timeout sweep must not count this silence.
        c.last_recv_tick = now_tick;
        if (self.refusal != null) return;

        // Retransmit when the most recent send is stale. Wrap-aware
        // subtract for the same reason as transportTimeoutSweep.
        const since_send: u32 = now_tick -% self.last_handshake_request_tick;
        if (since_send >= self.config.handshake_resend_interval_ticks) {
            sendHandshakeRequest(self, now_tick);
        }
        return;
    }

    if (c.state == .connected) {
        // Heartbeat — same logic as serverTick.
        const since_send: u32 = now_tick -% c.last_send_tick;
        if (since_send >= self.config.heartbeat_interval_ticks) {
            transport.transportSendTo(
                self.transport,
                self.server_conn_index,
                .ping,
                &.{},
                now_tick,
            ) catch |err| switch (err) {
                else => {
                    self.ping_send_errors_total += 1;
                    return;
                },
            };
            self.pings_sent_total += 1;
        }
        return;
    }

    // Disconnected: `client.clientRejoin` starts over.
    assert(c.state == .disconnected);
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

// -----------------------------------------------------------------------------
// Shared test harness — two transports talking over a seeded simulated
// network (`net/sim_network.zig`), not loopback UDP, so a test delivers
// the same datagrams on every run instead of whenever the kernel gets
// to them. Each test resets the network first. We still bound every
// "drain until X" loop with a retry cap (CLAUDE rule 4).
// -----------------------------------------------------------------------------

const STEP_RETRY_CAP: u32 = 10_000;

/// Static (~5.8 MiB in .bss) so the tests allocate nothing for it.
/// Tests run one at a time on one thread, so sharing it is safe once
/// each test resets it.
var test_network: sim_network.SimNetwork = undefined;

/// Fixed seed with perfect delivery: these tests check protocol logic,
/// not fault handling, and must not change between runs.
const TEST_NETWORK_SEED: u64 = 0x6861_6E64_7368_616B;

fn resetNetwork() void {
    sim_network.initInPlace(&test_network, TEST_NETWORK_SEED, sim_network.FAULTS_NONE);
    assert(test_network.endpoint_count == 0);
    assert(sim_network.inFlightCount(&test_network) == 0);
}

fn bindSimulatedServer(t: *transport.Transport) !socket.Endpoint {
    assert(test_network.endpoint_count < limits.SIM_NETWORK_MAX_ENDPOINTS);
    transport.transportInitSimulated(t, .server, &test_network, 0);
    return try transport.transportLocalEndpoint(t);
}

fn bindSimulatedClient(t: *transport.Transport) void {
    assert(test_network.endpoint_count < limits.SIM_NETWORK_MAX_ENDPOINTS);
    transport.transportInitSimulated(t, .client, &test_network, 0);
}

/// Drain both transports until each side has dispatched at least
/// its own target count, OR the retry cap is exhausted. Targets
/// are independent because some test steps have one-way traffic
/// (e.g. a heartbeat ping that doesn't elicit a reply).
///
/// Returns the count of attempts (mostly for diagnostic asserts
/// in tests).
fn drainPair(
    server: *ServerHandshake,
    client: *ClientHandshake,
    server_dispatched: *u32,
    client_dispatched: *u32,
    server_target: u32,
    client_target: u32,
    now_tick: u32,
) !u32 {
    var attempts: u32 = 0;
    while (attempts < STEP_RETRY_CAP) : (attempts += 1) {
        server_dispatched.* += transport.transportPollOnce(
            server.transport,
            now_tick,
            server,
            serverHandlePacket,
        );
        client_dispatched.* += transport.transportPollOnce(
            client.transport,
            now_tick,
            client,
            clientHandlePacket,
        );
        if (server_dispatched.* >= server_target and
            client_dispatched.* >= client_target)
        {
            return attempts;
        }
    }
    return error.DeliveryTimeout;
}

// -----------------------------------------------------------------------------
// Encode / decode
// -----------------------------------------------------------------------------

test "encode/decode handshake_response round-trips" {
    resetNetwork();
    const original: HandshakeResponse = .{
        .client_id = 7,
        .server_start_tick = 123_456,
        .map_id = 0xFEDC_BA98_7654_3210,
        .version = .{ .speaks = 700, .oldest = 3 },
    };
    var buf: [HANDSHAKE_RESPONSE_BYTES]u8 = undefined;
    const written = encodeHandshakeResponse(original, &buf);
    try testing.expectEqual(HANDSHAKE_RESPONSE_BYTES, written);

    const parsed = try decodeHandshakeResponse(buf[0..written]);
    try testing.expectEqual(original.client_id, parsed.client_id);
    try testing.expectEqual(original.server_start_tick, parsed.server_start_tick);
    try testing.expectEqual(original.map_id, parsed.map_id);
    try testing.expectEqual(original.version, parsed.version);

    // A newer server may say more, and an older one said less.
    var longer: [HANDSHAKE_RESPONSE_BYTES + 3]u8 = @splat(0xAA);
    @memcpy(longer[0..written], &buf);
    try testing.expectEqual(original, try decodeHandshakeResponse(&longer));
    try testing.expectEqual(versions.none, (try decodeHandshakeResponse(buf[0..PLAIN_RESPONSE_BYTES])).version);
}

test "decode handshake_response rejects a payload that is too short" {
    resetNetwork();
    const too_short: [4]u8 = .{ 1, 2, 3, 4 };
    try testing.expectError(
        DecodeHandshakeError.PayloadSizeMismatch,
        decodeHandshakeResponse(&too_short),
    );

    const almost: [PLAIN_RESPONSE_BYTES - 1]u8 = @splat(0);
    try testing.expectError(
        DecodeHandshakeError.PayloadSizeMismatch,
        decodeHandshakeResponse(&almost),
    );
}

test "decode handshake_response rejects a client id no server gives out" {
    resetNetwork();
    var buf: [HANDSHAKE_RESPONSE_BYTES]u8 = undefined;
    _ = encodeHandshakeResponse(.{ .client_id = limits.MAX_NET_PLAYERS - 1, .server_start_tick = 1, .map_id = 0, .version = versions.ours }, &buf);
    _ = try decodeHandshakeResponse(&buf);
    _ = encodeHandshakeResponse(.{ .client_id = limits.MAX_NET_PLAYERS, .server_start_tick = 1, .map_id = 0, .version = versions.ours }, &buf);
    try testing.expectError(DecodeHandshakeError.ClientIdOutOfRange, decodeHandshakeResponse(&buf));
}

test "DEFAULT_CONFIG values are positive and the heartbeat fits the timeout" {
    resetNetwork();
    try testing.expect(DEFAULT_CONFIG.handshake_resend_interval_ticks > 0);
    try testing.expect(DEFAULT_CONFIG.heartbeat_interval_ticks > 0);
    try testing.expect(DEFAULT_CONFIG.timeout_ticks > 0);
    // Two heartbeats fit in one timeout window.
    try testing.expect(DEFAULT_CONFIG.heartbeat_interval_ticks * 2 <= DEFAULT_CONFIG.timeout_ticks);
}

// -----------------------------------------------------------------------------
// serverInit / clientInit
// -----------------------------------------------------------------------------

test "serverInit zeroes counters and pins the transport role" {
    resetNetwork();
    var server: transport.Transport = undefined;
    _ = try bindSimulatedServer(&server);
    defer transport.transportDeinit(&server);

    var sh: ServerHandshake = undefined;
    serverInit(&sh, &server, DEFAULT_CONFIG);

    try testing.expectEqual(@as(u64, 0), sh.handshake_requests_received_total);
    try testing.expectEqual(@as(u64, 0), sh.handshake_responses_sent_total);
    try testing.expectEqual(@as(u64, 0), sh.promotions_total);
    try testing.expectEqual(@as(u64, 0), sh.pings_sent_total);
    try testing.expectEqual(@as(u32, 0), sh.last_tick);
    try testing.expectEqual(transport.TransportRole.server, sh.transport.role);
}

test "clientInit allocates server slot, sends first handshake_request" {
    resetNetwork();
    var server: transport.Transport = undefined;
    const server_ep = try bindSimulatedServer(&server);
    defer transport.transportDeinit(&server);

    var client: transport.Transport = undefined;
    bindSimulatedClient(&client);
    defer transport.transportDeinit(&client);

    var ch: ClientHandshake = undefined;
    try clientInit(&ch, &client, server_ep, DEFAULT_CONFIG, 100);

    try testing.expectEqual(@as(u32, 0), ch.server_conn_index);
    try testing.expectEqual(@as(u32, 1), ch.handshake_requests_sent_total);
    try testing.expectEqual(@as(u32, 100), ch.last_handshake_request_tick);
    try testing.expectEqual(false, ch.response_received);

    // The client's connection slot for the server is in pending.
    const c = &client.connections[ch.server_conn_index];
    try testing.expectEqual(connection.ConnectionState.pending, c.state);
    // outgoing_sequence advanced past the first send.
    try testing.expectEqual(@as(u32, 1), c.outgoing_sequence);
}

// -----------------------------------------------------------------------------
// Which map
// -----------------------------------------------------------------------------

test "a client on another map stays out and stops asking" {
    // Joining would let it walk through the server's walls. Asking on would
    // take one of the server's slots again each time the last ran out.
    resetNetwork();
    var server: transport.Transport = undefined;
    const server_ep = try bindSimulatedServer(&server);
    defer transport.transportDeinit(&server);

    var client: transport.Transport = undefined;
    bindSimulatedClient(&client);
    defer transport.transportDeinit(&client);

    var theirs = DEFAULT_CONFIG;
    theirs.map.id = 1;
    var ours = DEFAULT_CONFIG;
    ours.map.id = 2;
    var sh: ServerHandshake = undefined;
    serverInit(&sh, &server, theirs);
    var ch: ClientHandshake = undefined;
    try clientInit(&ch, &client, server_ep, ours, 1);
    var tick: u32 = 1;
    while (tick < 3 * DEFAULT_CONFIG.timeout_ticks) : (tick += 1) {
        serverTick(&sh, tick);
        _ = transport.transportPollOnce(&server, tick, &sh, serverHandlePacket);
        _ = transport.transportTimeoutSweep(&server, tick, DEFAULT_CONFIG.timeout_ticks);
        clientTick(&ch, tick);
        _ = transport.transportPollOnce(&client, tick, &ch, clientHandlePacket);
    }
    try testing.expectEqual(.wrong_map, ch.refusal);
    try testing.expect(!ch.response_received);
    try testing.expectEqual(@as(u32, 1), ch.handshake_requests_sent_total);
    try testing.expectEqual(connection.ConnectionState.disconnected, server.connections[0].state);
}

test "a build from before there were versions is turned away in the only words it knows" {
    // It says nothing about itself, and takes only an answer of 16 bytes. It
    // leaves when that names another map than its own.
    resetNetwork();
    var server: transport.Transport = undefined;
    const server_ep = try bindSimulatedServer(&server);
    defer transport.transportDeinit(&server);

    var client: transport.Transport = undefined;
    bindSimulatedClient(&client);
    defer transport.transportDeinit(&client);

    var sh: ServerHandshake = undefined;
    serverInit(&sh, &server, DEFAULT_CONFIG);
    const slot = try transport.transportCreateConnection(&client, server_ep, 1);
    try transport.transportSendTo(&client, slot, .handshake_request, &.{}, 1);
    _ = transport.transportPollOnce(&server, 1, &sh, serverHandlePacket);
    try testing.expectEqual(@as(u32, 0), server.connection_high_water);
    try testing.expectEqual(@as(u64, 1), sh.handshake_requests_unfit_total);

    const Heard = struct {
        bytes: usize = 0,
        map_id: u64 = 0,

        fn hear(ctx: ?*anyopaque, _: socket.Endpoint, conn_index: ?u32, header: packet.Header, payload: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (conn_index == null or packet.typeOf(header) != .handshake_response) return;
            self.bytes = payload.len;
            self.map_id = std.mem.readInt(u64, payload[8..16], .little);
        }
    };
    var heard: Heard = .{};
    _ = transport.transportPollOnce(&client, 1, &heard, Heard.hear);
    try testing.expectEqual(16, heard.bytes);
    try testing.expect(heard.map_id != DEFAULT_CONFIG.map.id);
}

test "a client stays out of a server that is too old for it, or it for the server" {
    resetNetwork();
    var server: transport.Transport = undefined;
    const server_ep = try bindSimulatedServer(&server);
    defer transport.transportDeinit(&server);

    const Case = struct { version: versions.Version, wanted: ?Refusal };
    const next = versions.SPEAKS + 1;
    for ([_]Case{
        .{ .version = .{ .speaks = next, .oldest = next }, .wanted = .guest_is_old },
        .{ .version = .{ .speaks = next, .oldest = versions.OLDEST }, .wanted = null },
        .{ .version = .{ .speaks = versions.OLDEST - 1, .oldest = 0 }, .wanted = .host_is_old },
    }) |case| {
        var client: transport.Transport = undefined;
        bindSimulatedClient(&client);
        defer transport.transportDeinit(&client);

        var ch: ClientHandshake = undefined;
        try clientInit(&ch, &client, server_ep, DEFAULT_CONFIG, 0);
        // On another map as well, which must not be what the player is told.
        const map_id: u64 = if (case.wanted == null) 0 else 9;
        var payload: [HANDSHAKE_RESPONSE_BYTES]u8 = undefined;
        _ = encodeHandshakeResponse(.{ .client_id = 5, .server_start_tick = 99, .map_id = map_id, .version = versions.ours }, &payload);
        std.mem.writeInt(u16, payload[16..18], case.version.speaks, .little);
        std.mem.writeInt(u16, payload[18..20], case.version.oldest, .little);
        var header = packet.looseHeader(.handshake_response, HANDSHAKE_RESPONSE_BYTES);
        header.sequence = 1;
        clientHandlePacket(&ch, server_ep, ch.server_conn_index, header, &payload);
        try testing.expectEqual(case.wanted, ch.refusal);
        try testing.expectEqual(case.wanted == null, ch.response_received);
    }
}

const HeardCard = struct {
    card: ?map_card.MapCard = null,

    fn hear(ctx: ?*anyopaque, _: socket.Endpoint, _: ?u32, header: packet.Header, payload: []const u8) void {
        const self: *HeardCard = @ptrCast(@alignCast(ctx.?));
        if (packet.typeOf(header) == .map_response) self.card = map_card.decode(payload);
    }
};

test "asking for the map takes no slot, and a short question gets no answer" {
    // An answer longer than its question could be aimed at a third party.
    resetNetwork();
    var server: transport.Transport = undefined;
    _ = try bindSimulatedServer(&server);
    defer transport.transportDeinit(&server);

    var stranger: transport.Transport = undefined;
    bindSimulatedClient(&stranger);
    defer transport.transportDeinit(&stranger);

    var config = DEFAULT_CONFIG;
    config.map.id = 77;
    config.map.setName("aerie");
    var sh: ServerHandshake = undefined;
    serverInit(&sh, &server, config);
    const from = try transport.transportLocalEndpoint(&stranger);
    const question: [map_card.CARD_BYTES]u8 = @splat(0);

    var heard: HeardCard = .{};
    serverAnswerMap(&sh, from, question[0 .. question.len - 1]);
    _ = transport.transportPollOnce(&stranger, 1, &heard, HeardCard.hear);
    try testing.expectEqual(null, heard.card);

    serverAnswerMap(&sh, from, &question);
    _ = transport.transportPollOnce(&stranger, 2, &heard, HeardCard.hear);
    try testing.expectEqualStrings("aerie", heard.card.?.text());
    try testing.expectEqual(@as(u64, 77), heard.card.?.id);
    try testing.expectEqual(@as(u32, 0), server.connection_high_water);
}

// -----------------------------------------------------------------------------
// Full end-to-end handshake on localhost
// -----------------------------------------------------------------------------

test "end-to-end handshake: client and server both reach connected" {
    resetNetwork();
    var server: transport.Transport = undefined;
    const server_ep = try bindSimulatedServer(&server);
    defer transport.transportDeinit(&server);

    var client: transport.Transport = undefined;
    bindSimulatedClient(&client);
    defer transport.transportDeinit(&client);

    var sh: ServerHandshake = undefined;
    serverInit(&sh, &server, DEFAULT_CONFIG);

    var ch: ClientHandshake = undefined;
    try clientInit(&ch, &client, server_ep, DEFAULT_CONFIG, 1);
    // After clientInit: client sent handshake_request (seq 0).

    // Step 1: server drains the handshake_request, creates a slot,
    // sends handshake_response. Client drains the response,
    // promotes to connected. The `serverTick(.., 2)` call seeds
    // `sh.last_tick = 2` so the server attributes the new
    // connection (and the `server_start_tick` payload field) to
    // tick 2. See the caller-contract note on `serverHandlePacket`.
    serverTick(&sh, 2);
    {
        var s_disp: u32 = 0;
        var c_disp: u32 = 0;
        _ = try drainPair(&sh, &ch, &s_disp, &c_disp, 1, 1, 2);
        try testing.expectEqual(@as(u32, 1), s_disp);
        try testing.expectEqual(@as(u32, 1), c_disp);
    }

    // Server has a pending peer for the client; it has seen the
    // request but hasn't yet been promoted (waiting for the
    // client's ack of our handshake_response). Client is connected.
    try testing.expect(server.connection_high_water >= 1);
    const client_on_server_idx: u32 = 0;
    try testing.expectEqual(
        connection.ConnectionState.pending,
        server.connections[client_on_server_idx].state,
    );
    try testing.expectEqual(true, ch.response_received);
    try testing.expectEqual(@as(u32, 0), ch.response.client_id);
    try testing.expectEqual(@as(u32, 2), ch.response.server_start_tick);
    try testing.expectEqual(
        connection.ConnectionState.connected,
        client.connections[ch.server_conn_index].state,
    );

    // Step 2: client now needs to send something so that the server
    // sees its ack of the handshake_response. We drive `clientTick`
    // far enough into the future that a heartbeat fires. (Real sim
    // would send an input packet here in Pass 8.4.)
    const heartbeat_tick: u32 = 2 + DEFAULT_CONFIG.heartbeat_interval_ticks + 1;
    clientTick(&ch, heartbeat_tick);
    try testing.expect(ch.pings_sent_total >= 1);

    // Step 3: server drains the heartbeat, then `serverTick`
    // promotes the pending peer to connected. We do NOT call
    // serverTick before this drain because we want to observe
    // the pending→connected transition happening on the
    // *post-drain* serverTick — calling it before would do the
    // same work but split across two function calls and obscure
    // the test intent.
    {
        var s_disp: u32 = 0;
        var c_disp: u32 = 0;
        // Server expects 1 dispatch (the client's ping); client
        // expects 0 (the server doesn't echo pings in v1).
        _ = try drainPair(&sh, &ch, &s_disp, &c_disp, 1, 0, heartbeat_tick);
        try testing.expectEqual(@as(u32, 1), s_disp);
        try testing.expectEqual(@as(u32, 0), c_disp);
    }
    serverTick(&sh, heartbeat_tick);
    try testing.expectEqual(@as(u64, 1), sh.promotions_total);
    try testing.expectEqual(
        connection.ConnectionState.connected,
        server.connections[client_on_server_idx].state,
    );
}

// -----------------------------------------------------------------------------
// Server retransmit-collapse case
// -----------------------------------------------------------------------------

test "duplicate handshake_request from a known peer triggers a resend" {
    resetNetwork();
    var server: transport.Transport = undefined;
    const server_ep = try bindSimulatedServer(&server);
    defer transport.transportDeinit(&server);

    var client: transport.Transport = undefined;
    bindSimulatedClient(&client);
    defer transport.transportDeinit(&client);

    var sh: ServerHandshake = undefined;
    serverInit(&sh, &server, DEFAULT_CONFIG);

    var ch: ClientHandshake = undefined;
    try clientInit(&ch, &client, server_ep, DEFAULT_CONFIG, 1);

    // Drain first request → server sends first response. Same
    // serverTick-before-pollOnce contract as the end-to-end test.
    serverTick(&sh, 2);
    {
        var s_disp: u32 = 0;
        var c_disp: u32 = 0;
        _ = try drainPair(&sh, &ch, &s_disp, &c_disp, 1, 1, 2);
    }
    try testing.expectEqual(@as(u64, 1), sh.handshake_responses_sent_total);

    // Force a client retransmit by advancing the tick past the
    // resend interval and *before* the client has actually been
    // promoted to connected on the server side (it has been
    // promoted on the client side from the first response).
    // We have to simulate the case where the client thinks it's
    // still pending — fake it by reverting the slot to pending.
    const slot = &client.connections[ch.server_conn_index];
    slot.state = .pending;
    ch.response_received = false;

    const retry_tick: u32 = 1 + DEFAULT_CONFIG.handshake_resend_interval_ticks + 1;
    clientTick(&ch, retry_tick);
    try testing.expectEqual(@as(u32, 2), ch.handshake_requests_sent_total);

    // Drain the duplicate request on the server side; serverHandlePacket
    // should resend the response (counter goes from 1 to 2).
    serverTick(&sh, retry_tick);
    var dummy_ctx_s: u32 = 0;
    var dummy_ctx_c: u32 = 0;
    _ = try drainPair(&sh, &ch, &dummy_ctx_s, &dummy_ctx_c, 1, 1, retry_tick);
    try testing.expectEqual(@as(u64, 2), sh.handshake_requests_received_total);
    try testing.expectEqual(@as(u64, 2), sh.handshake_responses_sent_total);

    // Asking twice proves that the answer has not arrived, so the server
    // must not take this client for connected.
    serverTick(&sh, retry_tick + 1);
    try testing.expectEqual(connection.ConnectionState.pending, server.connections[0].state);
    try testing.expectEqual(@as(u64, 0), sh.promotions_total);
}

// -----------------------------------------------------------------------------
// Heartbeat scheduling on the server side
// -----------------------------------------------------------------------------

test "serverTick emits a ping when last_send_tick is stale on a connected peer" {
    resetNetwork();
    var server: transport.Transport = undefined;
    _ = try bindSimulatedServer(&server);
    defer transport.transportDeinit(&server);

    var sh: ServerHandshake = undefined;
    serverInit(&sh, &server, DEFAULT_CONFIG);

    // Synthetic peer in connected state with stale last_send_tick.
    // Manually populate the connection slot rather than going
    // through the full handshake — this isolates the heartbeat
    // logic from the protocol logic.
    const fake_peer: socket.Endpoint = .{
        .host_addr = socket.INADDR_LOOPBACK,
        .host_port = 30001,
        ._pad = 0,
    };
    const idx = try transport.transportCreateConnection(&server, fake_peer, 0);
    server.connections[idx].state = .connected;
    server.connections[idx].last_send_tick = 0;

    const stale_tick: u32 = DEFAULT_CONFIG.heartbeat_interval_ticks + 1;
    serverTick(&sh, stale_tick);

    // Exactly one heartbeat, and it refreshed last_send_tick. The fake
    // peer is not bound, so the network loses the datagram quietly, as
    // UDP to a closed port does; the send itself succeeds.
    try testing.expectEqual(@as(u64, 1), sh.pings_sent_total);
    try testing.expectEqual(@as(u64, 0), sh.ping_send_errors_total);
    try testing.expectEqual(stale_tick, server.connections[idx].last_send_tick);
}

test "serverTick does not emit a ping when last_send_tick is fresh" {
    resetNetwork();
    var server: transport.Transport = undefined;
    _ = try bindSimulatedServer(&server);
    defer transport.transportDeinit(&server);

    var sh: ServerHandshake = undefined;
    serverInit(&sh, &server, DEFAULT_CONFIG);

    const fake_peer: socket.Endpoint = .{
        .host_addr = socket.INADDR_LOOPBACK,
        .host_port = 30002,
        ._pad = 0,
    };
    const idx = try transport.transportCreateConnection(&server, fake_peer, 100);
    server.connections[idx].state = .connected;
    server.connections[idx].last_send_tick = 100;

    serverTick(&sh, 100 + DEFAULT_CONFIG.heartbeat_interval_ticks - 1);
    try testing.expectEqual(@as(u64, 0), sh.pings_sent_total);
}

// -----------------------------------------------------------------------------
// Client retransmit, for as long as it takes
// -----------------------------------------------------------------------------

test "clientTick retransmits handshake_request when the resend interval elapses" {
    resetNetwork();
    var server: transport.Transport = undefined;
    const server_ep = try bindSimulatedServer(&server);
    defer transport.transportDeinit(&server);

    var client: transport.Transport = undefined;
    bindSimulatedClient(&client);
    defer transport.transportDeinit(&client);

    var ch: ClientHandshake = undefined;
    try clientInit(&ch, &client, server_ep, DEFAULT_CONFIG, 0);
    try testing.expectEqual(@as(u32, 1), ch.handshake_requests_sent_total);

    // No drain → server never sends a response. clientTick at
    // resend interval should resend.
    clientTick(&ch, DEFAULT_CONFIG.handshake_resend_interval_ticks);
    try testing.expectEqual(@as(u32, 2), ch.handshake_requests_sent_total);

    // One tick before the next interval: no resend.
    clientTick(&ch, DEFAULT_CONFIG.handshake_resend_interval_ticks * 2 - 1);
    try testing.expectEqual(@as(u32, 2), ch.handshake_requests_sent_total);

    // At the next interval: another resend.
    clientTick(&ch, DEFAULT_CONFIG.handshake_resend_interval_ticks * 2 + 1);
    try testing.expectEqual(@as(u32, 3), ch.handshake_requests_sent_total);
}

test "clientTick keeps asking an absent server, past the timeout and from one port" {
    resetNetwork();
    var server: transport.Transport = undefined;
    const server_ep = try bindSimulatedServer(&server);
    defer transport.transportDeinit(&server);

    var client: transport.Transport = undefined;
    bindSimulatedClient(&client);
    defer transport.transportDeinit(&client);
    const port = client.sim_endpoint.host_port;

    var ch: ClientHandshake = undefined;
    try clientInit(&ch, &client, server_ep, DEFAULT_CONFIG, 0);
    const wait = DEFAULT_CONFIG.timeout_ticks * 3;
    for (1..wait + 1) |now_tick| {
        clientTick(&ch, @intCast(now_tick));
        try testing.expectEqual(0, transport.transportTimeoutSweep(&client, @intCast(now_tick), DEFAULT_CONFIG.timeout_ticks));
    }
    try testing.expectEqual(1 + wait / DEFAULT_CONFIG.handshake_resend_interval_ticks, ch.handshake_requests_sent_total);
    try testing.expectEqual(connection.ConnectionState.pending, client.connections[ch.server_conn_index].state);
    try testing.expectEqual(port, client.sim_endpoint.host_port);
}

test "clientTick emits a ping when connected and last_send_tick is stale" {
    resetNetwork();
    var server: transport.Transport = undefined;
    const server_ep = try bindSimulatedServer(&server);
    defer transport.transportDeinit(&server);

    var client: transport.Transport = undefined;
    bindSimulatedClient(&client);
    defer transport.transportDeinit(&client);

    var ch: ClientHandshake = undefined;
    try clientInit(&ch, &client, server_ep, DEFAULT_CONFIG, 0);

    // Force the slot to connected to isolate the heartbeat logic.
    const c = &client.connections[ch.server_conn_index];
    c.state = .connected;
    c.last_send_tick = 0;

    const stale_tick: u32 = DEFAULT_CONFIG.heartbeat_interval_ticks + 1;
    clientTick(&ch, stale_tick);
    try testing.expectEqual(@as(u64, 1), ch.pings_sent_total);
    try testing.expectEqual(@as(u64, 0), ch.ping_send_errors_total);
}

// -----------------------------------------------------------------------------
// TableFull rejection on the server
// -----------------------------------------------------------------------------

test "serverHandlePacket bumps the table-full counter when no slots are free" {
    resetNetwork();
    var server: transport.Transport = undefined;
    _ = try bindSimulatedServer(&server);
    defer transport.transportDeinit(&server);

    var sh: ServerHandshake = undefined;
    serverInit(&sh, &server, DEFAULT_CONFIG);

    // Saturate the connection table.
    var i: u32 = 0;
    while (i < limits.MAX_NET_CONNECTIONS) : (i += 1) {
        const peer: socket.Endpoint = .{
            .host_addr = socket.INADDR_LOOPBACK,
            .host_port = @intCast(40000 + i),
            ._pad = 0,
        };
        _ = try transport.transportCreateConnection(&server, peer, 0);
    }

    // Synthesise a handshake_request from yet another peer.
    const overflow_peer: socket.Endpoint = .{
        .host_addr = socket.INADDR_LOOPBACK,
        .host_port = 50000,
        ._pad = 0,
    };
    const fake_header: packet.Header = .{
        .protocol_id = packet.PROTOCOL_ID,
        .sequence = 0,
        .ack = 0,
        .ack_bits = 0,
        .tick = 0,
        .packet_type = @backingInt(packet.PacketType.handshake_request),
        ._pad0 = 0,
        .payload_size = versions.BYTES,
    };

    var payload: [versions.BYTES]u8 = undefined;
    versions.write(versions.ours, &payload);
    serverHandlePacket(&sh, overflow_peer, null, fake_header, &payload);
    try testing.expectEqual(@as(u64, 1), sh.handshake_requests_received_total);
    try testing.expectEqual(@as(u64, 1), sh.handshake_requests_table_full_total);
    try testing.expectEqual(@as(u64, 0), sh.handshake_responses_sent_total);
}

// -----------------------------------------------------------------------------
// Foreign-source filtering on the client
// -----------------------------------------------------------------------------

test "clientHandlePacket ignores packets from sources other than the server slot" {
    resetNetwork();
    var server: transport.Transport = undefined;
    const server_ep = try bindSimulatedServer(&server);
    defer transport.transportDeinit(&server);

    var client: transport.Transport = undefined;
    bindSimulatedClient(&client);
    defer transport.transportDeinit(&client);

    var ch: ClientHandshake = undefined;
    try clientInit(&ch, &client, server_ep, DEFAULT_CONFIG, 0);

    // Synthesise an unknown-source response.
    const stranger: socket.Endpoint = .{
        .host_addr = socket.INADDR_LOOPBACK,
        .host_port = 60000,
        ._pad = 0,
    };
    const payload: [HANDSHAKE_RESPONSE_BYTES]u8 = .{ 1, 0, 0, 0, 5, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 1, 0 };
    const fake_header: packet.Header = .{
        .protocol_id = packet.PROTOCOL_ID,
        .sequence = 0,
        .ack = 0,
        .ack_bits = 0,
        .tick = 0,
        .packet_type = @backingInt(packet.PacketType.handshake_response),
        ._pad0 = 0,
        .payload_size = HANDSHAKE_RESPONSE_BYTES,
    };

    clientHandlePacket(&ch, stranger, null, fake_header, &payload);
    try testing.expectEqual(false, ch.response_received);
    try testing.expectEqual(@as(u64, 0), ch.handshake_responses_received_total);
}

test "clientHandlePacket ignores non-response packets from the server slot" {
    resetNetwork();
    var server: transport.Transport = undefined;
    const server_ep = try bindSimulatedServer(&server);
    defer transport.transportDeinit(&server);

    var client: transport.Transport = undefined;
    bindSimulatedClient(&client);
    defer transport.transportDeinit(&client);

    var ch: ClientHandshake = undefined;
    try clientInit(&ch, &client, server_ep, DEFAULT_CONFIG, 0);

    const fake_header: packet.Header = .{
        .protocol_id = packet.PROTOCOL_ID,
        .sequence = 0,
        .ack = 0,
        .ack_bits = 0,
        .tick = 0,
        .packet_type = @backingInt(packet.PacketType.ping),
        ._pad0 = 0,
        .payload_size = 0,
    };
    clientHandlePacket(&ch, server_ep, ch.server_conn_index, fake_header, &.{});
    try testing.expectEqual(false, ch.response_received);
    try testing.expectEqual(@as(u64, 0), ch.handshake_responses_received_total);
}

// -----------------------------------------------------------------------------
// Idempotent duplicate-response handling
// -----------------------------------------------------------------------------

test "duplicate handshake_response is absorbed silently after the first" {
    resetNetwork();
    var server: transport.Transport = undefined;
    const server_ep = try bindSimulatedServer(&server);
    defer transport.transportDeinit(&server);

    var client: transport.Transport = undefined;
    bindSimulatedClient(&client);
    defer transport.transportDeinit(&client);

    var ch: ClientHandshake = undefined;
    try clientInit(&ch, &client, server_ep, DEFAULT_CONFIG, 0);

    // First response.
    var payload: [HANDSHAKE_RESPONSE_BYTES]u8 = undefined;
    _ = encodeHandshakeResponse(.{ .client_id = 5, .server_start_tick = 99, .map_id = 0, .version = versions.ours }, &payload);

    const fake_header: packet.Header = .{
        .protocol_id = packet.PROTOCOL_ID,
        .sequence = 0,
        .ack = 0,
        .ack_bits = 0,
        .tick = 0,
        .packet_type = @backingInt(packet.PacketType.handshake_response),
        ._pad0 = 0,
        .payload_size = HANDSHAKE_RESPONSE_BYTES,
    };
    clientHandlePacket(&ch, server_ep, ch.server_conn_index, fake_header, &payload);
    try testing.expectEqual(true, ch.response_received);
    try testing.expectEqual(@as(u32, 5), ch.response.client_id);

    // Duplicate response — first wins, counter still bumps.
    var payload2: [HANDSHAKE_RESPONSE_BYTES]u8 = undefined;
    _ = encodeHandshakeResponse(.{ .client_id = 999, .server_start_tick = 999, .map_id = 0, .version = versions.ours }, &payload2);
    clientHandlePacket(&ch, server_ep, ch.server_conn_index, fake_header, &payload2);
    try testing.expectEqual(@as(u64, 2), ch.handshake_responses_received_total);
    // Stored response unchanged.
    try testing.expectEqual(@as(u32, 5), ch.response.client_id);
    try testing.expectEqual(@as(u32, 99), ch.response.server_start_tick);
}

test "malformed handshake_response is dropped silently and does not promote" {
    resetNetwork();
    var server: transport.Transport = undefined;
    const server_ep = try bindSimulatedServer(&server);
    defer transport.transportDeinit(&server);

    var client: transport.Transport = undefined;
    bindSimulatedClient(&client);
    defer transport.transportDeinit(&client);

    var ch: ClientHandshake = undefined;
    try clientInit(&ch, &client, server_ep, DEFAULT_CONFIG, 0);

    // 4-byte payload (should be 8). Mark the header as carrying a
    // 4-byte payload so transport-level deserialise wouldn't reject
    // it; the size check at this module's layer is what catches it.
    const malformed: [4]u8 = .{ 0xDE, 0xAD, 0xBE, 0xEF };
    const fake_header: packet.Header = .{
        .protocol_id = packet.PROTOCOL_ID,
        .sequence = 0,
        .ack = 0,
        .ack_bits = 0,
        .tick = 0,
        .packet_type = @backingInt(packet.PacketType.handshake_response),
        ._pad0 = 0,
        .payload_size = 4,
    };
    clientHandlePacket(&ch, server_ep, ch.server_conn_index, fake_header, &malformed);
    try testing.expectEqual(false, ch.response_received);
    // Counter still bumps — we received *a* response, just couldn't
    // decode it. This makes "received vs. accepted" distinguishable
    // in diagnostics.
    try testing.expectEqual(@as(u64, 1), ch.handshake_responses_received_total);
    try testing.expectEqual(@as(u64, 1), ch.handshake_responses_malformed_total);
}
