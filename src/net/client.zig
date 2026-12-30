//! Client-side network orchestration — split out of `net.zig`.
//!
//! Holds the client half of the per-tick pipeline: the inbound
//! `PacketHandler` (`clientHandler`), the snapshot decoder
//! (`clientDecodeSnapshot`), the predicted-input sender
//! (`clientSendInput`), and the prediction-reconciliation entry
//! point (`netReconcileLocal`) plus its file-private slot-resolution
//! helper (`findMySlotByClientId`).
//!
//! Why a separate file
//! -------------------
//! `net.zig` used to carry both server and client orchestration in
//! one ~1220-line module. The two roles share only the `NetState`
//! struct and a `mode` discriminator; their bodies never call each
//! other. Splitting along the role boundary keeps each file under
//! the CLAUDE rule 24 production-line threshold and makes the
//! layering legible. `net.zig` remains the owner — it defines
//! `NetState`, drives `netTick`, and re-exports the public entry
//! points here so external call sites (`engine`, the bot-soak
//! harness) keep importing a single `net` module.
//!
//! All functions take `*NetState` (or `*const`) explicitly; there
//! is no back-pointer from `NetState` into this module. CLAUDE
//! rule 10: each call carries its dependencies, so a test rig can
//! drive any subset without instantiating the whole engine.

const std = @import("std");
const assert = std.debug.assert;

const bodies = @import("../sim/systems/bodies.zig");
const limits = @import("../limits.zig");
const snapshot = @import("../core/snapshot.zig");
const socket = @import("../platform/socket.zig");

const combat_log = @import("../sim/combat_log.zig");
const handshake = @import("handshake.zig");
const grenade = @import("../sim/systems/grenade.zig");
const hit_feed = @import("hit_feed.zig");
const input_packet = @import("input_packet.zig");
const input_state = @import("../game/input_state.zig");
const match_board = @import("match_board.zig");
const packet = @import("packet.zig");
const sections = @import("sections.zig");
const snapshot_delta = @import("snapshot_delta.zig");
const snapshot_history = @import("snapshot_history.zig");
const teams = @import("../sim/teams.zig");
const transport = @import("transport.zig");

const reconcile = @import("reconcile.zig");
const input_log = @import("../sim/input_history.zig");
const pawn = @import("../game/player.zig");
const math = @import("../core/math.zig");
const vitals = @import("../sim/health.zig");
const accel = @import("../core/bvh.zig");

const net = @import("net.zig");
const NetState = net.NetState;

// =============================================================================
// Client — packet handler
// =============================================================================

/// `PacketHandler`-shape callback for client mode. Multiplexes
/// the handshake layer with the snapshot decoder. Strangers are
/// dropped silently — the client only talks to its one server.
pub fn clientHandler(
    ctx: ?*anyopaque,
    source: socket.Endpoint,
    conn_index: ?u32,
    header: packet.Header,
    payload: []const u8,
) void {
    const self: *NetState = @ptrCast(@alignCast(ctx.?));
    // This handler is only ever registered for a client-mode
    // `NetState` (CLAUDE rule 3: pair the dispatch precondition).
    assert(self.mode == .client);
    if (conn_index == null) return; // Strangers; not a v1 case.
    const ptype = packet.typeOf(header);

    switch (ptype) {
        .handshake_response => {
            const waiting = !self.client_handshake.response_received;
            handshake.clientHandlePacket(
                @ptrCast(&self.client_handshake),
                source,
                conn_index,
                header,
                payload,
            );
            if (waiting and self.client_handshake.response_received) planRewind(self);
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

// =============================================================================
// Client — losing the server and joining again
// =============================================================================

pub const Link = enum {
    /// Asking for the first time.
    joining,
    playing,
    /// Asking again, after the server went silent.
    rejoining,
    /// Turned away for good, see `handshake.Refusal`.
    wrong_map,
    guest_is_old,
    host_is_old,
};

/// Where this client stands with its server.
pub fn clientLink(self: *const NetState) Link {
    assert(self.mode == .client);
    const c = &self.transport.connections[self.client_handshake.server_conn_index];
    if (c.state == .connected) return .playing;
    if (self.client_handshake.refusal) |refusal| return switch (refusal) {
        inline else => |why| @field(Link, @tagName(why)),
    };
    return if (self.counters.reconnects_total == 0) .joining else .rejoining;
}

/// When the timeout has given the server up, ask it for a place again, as
/// a new player. The old connection cannot be picked up where it broke
/// off: the server may have dropped it, or may itself be a new process.
/// If it still holds the old place, that times out there.
pub fn clientRejoinIfLost(self: *NetState, now_tick: u32) void {
    assert(self.mode == .client);
    const c = &self.transport.connections[self.client_handshake.server_conn_index];
    if (c.state != .disconnected) return;
    const server_endpoint = c.endpoint;
    transport.transportReopen(&self.transport) catch {
        self.counters.reopen_errors_total += 1;
        return;
    };
    forgetConnection(self);
    self.counters.reconnects_total += 1;
    const config = self.client_handshake.config;
    // The table was emptied just now, so it has room and no duplicate.
    handshake.clientInit(&self.client_handshake, &self.transport, server_endpoint, config, now_tick) catch unreachable;
    assert(self.transport.connections[self.client_handshake.server_conn_index].state == .pending);
}

/// Start with nothing learned from a server. The next one may count its
/// ticks from zero, and would then look older than all we remember.
pub fn forgetConnection(self: *NetState) void {
    snapshot_history.initInPlace(self.history);
    if (self.latest_decoded) |decoded| decoded.* = std.mem.zeroes(snapshot.WorldSnapshot);
    self.counters.latest_decoded_tick = 0;
    self.last_input_send_tick = 0;
    self.hit_next = 0;
    match_board.clear(&self.board);
    self.board_tick = 0;
    self.news_len = 0;
    self.terrain_len = 0;
    // They name slots of the old connection.
    self.hits_taken = self.hits_heard.total;
    self.throws_taken = self.throws_heard.total;
    self.input_timing = std.mem.zeroes(net.InputTiming);
    self.input_timing.slack_min_ticks = std.math.maxInt(i32);

    // `MAX_PLAYERS` means "slot never located"; 0 would name the server's
    // own player. Diagnostics only: the reconciler rescans every snapshot.
    self.client_my_slot = limits.MAX_PLAYERS;
    self.client_last_reconciled_tick = 0;
    assert(self.input_timing.pending_rewind_tick == 0);
    assert(self.client_my_slot == limits.MAX_PLAYERS);
}

/// The server just let us in. Stalls and jumps close any gap but this one:
/// a clock so far ahead that the server refuses our inputs as too early.
fn planRewind(self: *NetState) void {
    assert(self.client_handshake.response_received);
    assert(self.input_timing.pending_rewind_tick == 0);
    const server_tick = self.client_handshake.response.server_start_tick;
    if (self.last_tick <= server_tick +| limits.INPUT_RING_TICKS_PER_PEER) return;
    // Tick 0 marks empty slots everywhere.
    self.input_timing.pending_rewind_tick = @max(server_tick, 1);
}

/// Decode a snapshot delta payload from the server. Picks the
/// baseline by tick (the header's `baseline_tick` field; 0 ==
/// full snapshot) from our own history, decodes into
/// `decode_scratch`, and on success swaps it into `latest_decoded`
/// and records it into the history so subsequent deltas can use it.
/// A malformed payload leaves `latest_decoded` exactly as it was.
fn clientDecodeSnapshot(self: *NetState, payload: []const u8) void {
    assert(self.mode == .client);
    const dst = self.decode_scratch orelse return;
    assert(self.latest_decoded != null);

    const parts = sections.read(payload) catch {
        self.counters.delta_decode_errors_total += 1;
        return;
    };
    const delta = parts.get(.players);
    // Peek the baseline_tick from the header to look up our own
    // history. CLAUDE rule 18: this exact field offset is pinned
    // in `snapshot_delta.zig`'s wire format doc.
    if (delta.len < snapshot_delta.HEADER_BYTES) {
        self.counters.delta_decode_errors_total += 1;
        return;
    }
    // Drop a delta that is not newer than the last one decoded. Jitter
    // reorders packets, and decoding a late one would move
    // `latest_decoded` (and the `view_tick` lag-comp rewinds to) back in
    // time, and record an old tick into the history. Its baseline may
    // also have aged out of our history by then (32 slots at the time): the VOPR found
    // exactly that as a `BaselineMissing` decode error (seed
    // 0xB1ED52617467A76B, 37-90 ms latency). Duplicates take this path
    // too, so they no longer use up history slots.
    const delta_tick = std.mem.readInt(u32, delta[0..4], .little);
    if (delta_tick <= self.counters.latest_decoded_tick) {
        self.counters.deltas_dropped_stale_total += 1;
        return;
    }
    assert(delta_tick != 0);
    var feed: hit_feed.Received = undefined;
    hit_feed.read(parts.get(.hits), delta_tick, &feed) catch {
        self.counters.delta_decode_errors_total += 1;
        return;
    };
    // From a newer server they may be longer than anything we could read.
    const news = parts.get(.news)[0..@min(parts.get(.news).len, limits.MAX_NEWS_BYTES)];
    const terrain = parts.get(.terrain)[0..@min(parts.get(.terrain).len, limits.MAX_TERRAIN_BYTES)];
    // Before the delta, which may fail for want of its baseline: the
    // server takes this packet as proof that its hits and terrain arrived.
    hearHits(self, &feed);
    if (terrain.len > 0) {
        @memcpy(self.terrain[0..terrain.len], terrain);
        self.terrain_len = @intCast(terrain.len);
    }
    const baseline_tick = std.mem.readInt(u32, delta[4..8], .little);
    const baseline_opt: ?*const snapshot.WorldSnapshot = if (baseline_tick == 0)
        null
    else
        snapshot_history.lookup(self.history, baseline_tick);

    // `decodeDelta` validates baseline_tick against baseline_opt;
    // on mismatch we'd get `BaselineTickMismatch`. Mismatch
    // means the server is delta-encoding against a baseline we
    // don't have — counter it and drop, the next snapshot's
    // larger delta will recover us.
    snapshot_delta.decodeDelta(delta, baseline_opt, dst) catch {
        self.counters.delta_decode_errors_total += 1;
        return;
    };
    match_board.read(parts.get(.match), delta_tick, &self.board) catch {
        self.counters.delta_decode_errors_total += 1;
        return;
    };
    self.board_tick = delta_tick;
    @memcpy(self.news[0..news.len], news);
    self.news_len = @intCast(news.len);

    // Fully decoded: publish it. The old snapshot becomes the next
    // decode's scratch, so this is a pointer swap, not a 75 KiB copy.
    self.decode_scratch = self.latest_decoded;
    self.latest_decoded = dst;
    assert(self.decode_scratch != self.latest_decoded);
    self.counters.deltas_decoded_total += 1;
    self.counters.latest_decoded_tick = @intCast(dst.tick);
    sampleInputSlack(self, self.counters.latest_decoded_tick);

    // Cache the decoded snapshot in the history so the *next*
    // delta from the server can baseline against it. Skip
    // tick==0 (the empty-slot sentinel) — should never happen
    // because the server gates on the same rule, but defensive.
    if (dst.tick != 0) {
        snapshot_history.record(self.history, dst);
    }
}

/// Keep the events of a feed that have not arrived before.
fn hearHits(self: *NetState, feed: *const hit_feed.Received) void {
    assert(self.mode == .client);
    assert(feed.count <= feed.events.len);
    for (feed.events[0..feed.count], feed.first..) |event, number| {
        if (number < self.hit_next) continue;
        self.hit_next = @intCast(number + 1);
        switch (event) {
            .hit => |hit| self.hits_heard.push(hit),
            .throw => |throw| self.throws_heard.push(throw),
            .unknown => {},
        }
    }
}

/// In every simulation the player at the machine is `HOST_INDEX`, and on
/// the wire that is the server's own player. So the two trade slots, as
/// they do where `playback.zig` shows them.
fn ownView(slot: u8, own_id: u8) u8 {
    assert(slot < vitals.HEALTH_TABLE_SIZE);
    assert(own_id < vitals.HOST_INDEX);
    if (slot == own_id) return vitals.HOST_INDEX;
    return if (slot == vitals.HOST_INDEX) own_id else slot;
}

/// The next hit from the server that the simulation has not heard of, with
/// this client's player in `HOST_INDEX`. A snapshot can overtake the answer
/// that says which slot is ours, so the hits wait for that.
pub fn clientNextHit(self: *NetState) ?combat_log.Hit {
    assert(self.mode == .client);
    assert(self.hits_taken <= self.hits_heard.total);
    if (!self.client_handshake.response_received) return null;
    var hit = self.hits_heard.next(&self.hits_taken) orelse return null;
    const own_id: u8 = @intCast(self.client_handshake.response.client_id);
    hit.attacker = ownView(hit.attacker, own_id);
    hit.victim = ownView(hit.victim, own_id);
    return hit;
}

/// The match, with this client's player in `HOST_INDEX`. Null until the
/// server has said something about it.
pub fn clientBoard(self: *const NetState) ?teams.Board {
    assert(self.mode == .client);
    if (self.board_tick == 0) return null;
    if (!self.client_handshake.response_received) return null;
    const own_id: u8 = @intCast(self.client_handshake.response.client_id);
    var board = self.board;
    const own = vitals.HOST_INDEX;
    std.mem.swap(u16, &board.state.frags[own], &board.state.frags[own_id]);
    std.mem.swap(u16, &board.state.deaths[own], &board.state.deaths[own_id]);
    if (board.sides) |*sides| std.mem.swap(teams.Side, &sides[own], &sides[own_id]);
    board.state.leader_slot = ownView(@intCast(board.state.leader_slot), own_id);
    assert(board.state.leader_slot < vitals.HEALTH_TABLE_SIZE);
    return board;
}

/// The next throw that the client has not shown yet, once the moment it
/// shows, `view_tick`, has come to it. A grenade then leaves the hand of the
/// thrower as they are drawn. Slots are as in `clientNextHit`.
pub fn clientNextThrow(self: *NetState, view_tick: u32) ?grenade.Throw {
    assert(self.mode == .client);
    assert(self.throws_taken <= self.throws_heard.total);
    if (!self.client_handshake.response_received) return null;
    var taken = self.throws_taken;
    var throw = self.throws_heard.next(&taken) orelse return null;
    if (throw.tick > view_tick) return null;
    self.throws_taken = taken;
    throw.owner = ownView(throw.owner, @intCast(self.client_handshake.response.client_id));
    return throw;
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
    self.wire_buf[written] = input_packet.encodeWish(self.side_wish);
    // The transport assigns this sequence inside `transportSendTo`.
    // Logged so the server's ack can be mapped back to this tick.
    const sequence = c.outgoing_sequence;
    transport.transportSendTo(
        &self.transport,
        conn_index,
        .input,
        self.wire_buf[0 .. written + 1],
        predicted_tick,
    ) catch {
        self.counters.input_send_errors_total += 1;
        return;
    };

    self.counters.inputs_sent_total += 1;
    self.last_input_send_tick = predicted_tick;
    const log_mask: u32 = limits.INPUT_SEND_LOG_ENTRIES - 1;
    self.input_timing.sends[sequence & log_mask] = .{ .sequence = sequence, .tick = predicted_tick };
}

/// Send the command of every tick simulated since the last send, each
/// labelled with the tick it ran on, from sim's input history. The
/// server simulates tick T with the input labelled T, and reconcile
/// compares the prediction recorded at T with the server's snapshot T,
/// so the label must be the tick the command drove. A frame that ran
/// several ticks sends several inputs. `sim_tick_index` is sim's next
/// tick, so the newest simulated tick is one below it. `view_tick` is the
/// server tick the player was looking at, where the server checks shots.
pub fn clientSendRecentInputs(
    self: *NetState,
    history: *const input_log.InputHistory,
    sim_tick_index: u64,
    view_tick: u32,
) void {
    assert(self.mode != .offline);
    if (self.mode != .client) return;
    // What was shown may be from before the connection was forgotten.
    const seen_tick = @min(view_tick, self.counters.latest_decoded_tick);
    if (self.input_timing.pending_rewind_tick > 0) return; // Numbered for no server.
    if (sim_tick_index < 2) return; // Tick 0 is never recorded.
    assert(sim_tick_index - 1 <= std.math.maxInt(u32));

    const newest: u32 = @intCast(sim_tick_index - 1);
    const window_oldest = newest -| (limits.MAX_INPUT_SENDS_PER_STEP - 1);
    var tick_label = @max(self.last_input_send_tick + 1, window_oldest);
    while (tick_label <= newest) : (tick_label += 1) {
        // Ticks skipped by a jump were never simulated: no entry.
        const slot = input_log.inputHistoryLookup(history, tick_label) orelse continue;
        var cmd = slot.cmd;
        cmd.view_tick = seen_tick;
        clientSendInput(self, tick_label, cmd);
    }
}

/// Take this step's tick correction. `can_stall` is false when the
/// caller would not simulate a tick this step anyway; a stall then
/// waits for a step that would. Server and offline: always `.none`.
pub fn clientTakeTickCorrection(self: *NetState, can_stall: bool) net.TickCorrection {
    if (self.mode != .client) return .none;
    const timing = &self.input_timing;
    assert(timing.samples <= limits.INPUT_SLACK_WINDOW_SAMPLES);
    if (timing.pending_rewind_tick > 0) {
        const tick = timing.pending_rewind_tick;
        timing.pending_rewind_tick = 0;
        assert(tick < self.last_tick);
        self.last_tick = tick;
        // As below, the timestamps move with the clock they were read from.
        const c = &self.transport.connections[self.client_handshake.server_conn_index];
        c.last_recv_tick = tick;
        c.last_send_tick = tick;
        return .{ .rewind = tick };
    }
    if (timing.pending_jump_ticks > 0) {
        const jump_ticks = timing.pending_jump_ticks;
        timing.pending_jump_ticks = 0;
        self.counters.tick_jumps_total += 1;
        // The connection's timestamps are on the client's tick clock,
        // which this jump renumbers. Shift them with it, or the jump
        // reads as `jump_ticks` of silence and times the server out.
        const c = &self.transport.connections[self.client_handshake.server_conn_index];
        c.last_recv_tick +%= jump_ticks;
        c.last_send_tick +%= jump_ticks;
        timing.jump_sequence = c.outgoing_sequence;
        return .{ .jump = jump_ticks };
    }
    if (timing.pending_ticks > 0) {
        timing.pending_ticks -= 1;
        self.counters.tick_corrections_total += 1;
        return .run_extra;
    }
    if (timing.pending_ticks < 0 and can_stall) {
        timing.pending_ticks += 1;
        self.counters.tick_corrections_total += 1;
        return .stall;
    }
    return .none;
}

/// Measure input slack from the snapshot just decoded. The server
/// polls after simulating `snapshot_tick` and before publishing it, so
/// the newest input it acked by then, labelled N, was early by
/// N - snapshot_tick - 1 ticks for the next tick it simulates. The ack
/// rides on the header of the packet that carried this snapshot, the
/// newest one, so the two belong together. No wire change: the ack
/// was already there for baseline selection.
fn sampleInputSlack(self: *NetState, snapshot_tick: u32) void {
    assert(self.mode == .client);
    assert(snapshot_tick > 0);
    const conn_index = self.client_handshake.server_conn_index;
    const c = &self.transport.connections[conn_index];
    if (!c.latest_acked_received_anything) return;
    const acked = c.latest_acked_outgoing_sequence;
    const entry = self.input_timing.sends[acked & (limits.INPUT_SEND_LOG_ENTRIES - 1)];
    // The ack may name a non-input packet (the handshake request).
    if (entry.tick == 0) return;
    if (entry.sequence != acked) return;
    // Until an input sent after the jump arrives, the ack names an older
    // one. Taken at face value it asks for the same jump again: a client
    // whose line failed just after it joined ended 36 s ahead of the server.
    if (packet.sequenceGreaterThan(self.input_timing.jump_sequence, acked)) {
        self.input_timing.samples_to_skip -|= 1;
        return;
    }
    const slack: i64 = @as(i64, entry.tick) - @as(i64, snapshot_tick) - 1;
    const slack_ticks: i32 = @intCast(std.math.clamp(slack, -(1 << 20), 1 << 20));
    observeInputSlack(&self.input_timing, slack_ticks);
}

/// Fold one slack sample into the window and, when the window closes
/// (or the sample is far behind), queue the correction that brings
/// slack back to target. After a correction the next
/// `INPUT_SLACK_SKIP_SAMPLES` samples are skipped, because those
/// snapshots left the server before the correction could reach it.
fn observeInputSlack(timing: *net.InputTiming, slack_ticks: i32) void {
    assert(timing.samples < limits.INPUT_SLACK_WINDOW_SAMPLES);
    const target = limits.INPUT_SLACK_TARGET_TICKS;
    if (timing.samples_to_skip > 0) {
        timing.samples_to_skip -= 1;
        return;
    }
    if (slack_ticks < target - limits.INPUT_SLACK_JUMP_TICKS) {
        timing.pending_jump_ticks = @intCast(target - slack_ticks);
        timing.pending_ticks = 0;
        restartSlackWindow(timing);
        return;
    }
    timing.slack_min_ticks = @min(timing.slack_min_ticks, slack_ticks);
    timing.samples += 1;
    if (timing.samples < limits.INPUT_SLACK_WINDOW_SAMPLES) return;

    const slack_min = timing.slack_min_ticks;
    timing.samples = 0;
    timing.slack_min_ticks = std.math.maxInt(i32);
    if (slack_min < target) {
        timing.pending_ticks = target - slack_min;
        restartSlackWindow(timing);
    } else {
        if (slack_min > target + limits.INPUT_SLACK_HYSTERESIS_TICKS) {
            timing.pending_ticks = -@min(slack_min - target, limits.INPUT_SLACK_JUMP_TICKS);
            restartSlackWindow(timing);
        }
    }
    assert(timing.samples == 0);
}

fn restartSlackWindow(timing: *net.InputTiming) void {
    timing.samples = 0;
    timing.slack_min_ticks = std.math.maxInt(i32);
    timing.samples_to_skip = limits.INPUT_SLACK_SKIP_SAMPLES;
    assert(timing.pending_jump_ticks > 0 or timing.pending_ticks != 0);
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
    history: *const input_log.InputHistory,
    sim_player: *pawn.Player,
    sim_tick_index: u64,
    bvh: *const accel.Bvh,
    enemies: []const bodies.Body,
) reconcile.Outcome {
    // Pre: only client mode reconciles. Server / offline are
    // no-ops; surfaced as `slot_absent` so a tested caller can
    // verify the gate without inspecting `mode` directly.
    assert(self.mode != .offline);
    if (self.mode != .client) return reconcile.Outcome.slot_absent;

    // Pre: handshake has landed. Without it, we don't know our
    // own `client_id` and can't search the snapshot for our slot.
    // CLAUDE rule 11: positive form — "have id iff response_received".
    if (!self.client_handshake.response_received) {
        return reconcile.Outcome.slot_absent;
    }

    const decoded = self.latest_decoded orelse
        return reconcile.Outcome.no_history;
    const snap_tick: u32 = @intCast(decoded.tick);

    // Dedup: skip if we've already reconciled this snapshot. The
    // `decoded` buffer is overwritten when a new snapshot lands,
    // so the check is one comparison.
    if (snap_tick == 0) return reconcile.Outcome.no_history;
    if (snap_tick <= self.client_last_reconciled_tick) {
        return reconcile.Outcome.in_sync; // Treated as no-op.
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
        // Normal for a tick between the handshake and the server's next
        // snapshot. `client_last_reconciled_tick` stays, so nothing is skipped.
        return reconcile.Outcome.slot_absent;
    };

    // Mirror the located slot into the diagnostic field. CLAUDE
    // rule 16: this is documentation about the most recent
    // successful lookup, not a cache that the next call reads.
    self.client_my_slot = my_slot;

    const outcome = reconcile.reconcile(
        history,
        decoded,
        my_slot,
        sim_player,
        sim_tick_index,
        bvh,
        enemies,
        &self.reconcile_counters,
    );

    self.client_last_reconciled_tick = snap_tick;
    return outcome;
}

/// The local player as the newest decoded server snapshot has them.
pub fn clientPlayer(self: *const NetState) ?*const snapshot.PlayerSnapshot {
    assert(self.mode == .client);
    if (!self.client_handshake.response_received) return null;
    const decoded = self.latest_decoded orelse return null;
    assert(decoded.player_count <= limits.MAX_PLAYERS);
    const slot = findMySlotByClientId(decoded, self.client_handshake.response.client_id) orelse return null;
    return &decoded.players[slot];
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
/// Reconciliation and the HUD both resolve against the current snapshot
/// because joining or leaving can shift the player's slot.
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
