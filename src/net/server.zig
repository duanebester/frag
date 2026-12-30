//! Server-side network orchestration — split out of `net.zig`.
//!
//! Holds the server half of the per-tick pipeline: the inbound
//! `PacketHandler` (`serverHandler`), the per-peer input recorder
//! (`serverRecordInput`), the snapshot broadcast path
//! (`serverPublishToPeers`), and the input-lookup surface sim
//! drives in server mode (`netLookupInputForSim`).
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

const limits = @import("../limits.zig");
const snapshot = @import("../core/snapshot.zig");
const socket = @import("../platform/socket.zig");

const baseline_ring = @import("baseline_ring.zig");
const combat_log = @import("../sim/combat_log.zig");
const handshake = @import("handshake.zig");
const grenade = @import("../sim/systems/grenade.zig");
const hit_feed = @import("hit_feed.zig");
const input_packet = @import("input_packet.zig");
const input_ring = @import("input_ring.zig");
const input_state = @import("../game/input_state.zig");
const match = @import("../game/match.zig");
const match_board = @import("match_board.zig");
const packet = @import("packet.zig");
const sections = @import("sections.zig");
const snapshot_delta = @import("snapshot_delta.zig");
const snapshot_history = @import("snapshot_history.zig");
const teams = @import("../sim/teams.zig");
const transport = @import("transport.zig");
const vitals = @import("../sim/health.zig");

const net = @import("net.zig");
const NetState = net.NetState;

// =============================================================================
// Server — packet handler + publish path
// =============================================================================

/// `PacketHandler`-shape callback for server mode. Multiplexes
/// between the handshake layer (`handshake_request`) and the input
/// layer: `input` packets are decoded and recorded into the
/// sender's per-peer ring via `serverRecordInput`.
///
/// CLAUDE rule 17: every branch is handled; the `else` arm is
/// the explicit "drop and account for it via the transport's
/// per-type counter" path.
pub fn serverHandler(
    ctx: ?*anyopaque,
    source: socket.Endpoint,
    conn_index: ?u32,
    header: packet.Header,
    payload: []const u8,
) void {
    const self: *NetState = @ptrCast(@alignCast(ctx.?));
    // This handler is only ever registered for a server-mode
    // `NetState` (CLAUDE rule 3: pair the dispatch precondition).
    assert(self.mode == .server);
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
            // A stranger who got a slot starts with empty rings. The last
            // one there may have left inputs or acks that match its own.
            if (conn_index == null) {
                if (transport.transportLookupConnection(&self.transport, source)) |slot| {
                    baseline_ring.init(&self.baseline_rings[slot]);
                    input_ring.inputRingInitInPlace(&self.input_rings[slot]);
                    self.hit_feeds[slot].init();
                    self.terrain_told[slot] = .{};
                    self.peer_wishes[slot] = .{ .side = null, .tick = 0 };
                    self.peer_seen_ticks[slot] = 0;
                }
            }
        },
        .map_request => handshake.serverAnswerMap(&self.server_handshake, source, payload),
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

    // Decode the command and the wish after it. NonFinite / size mismatch → drop
    // and bump the counter. CLAUDE rule 17: every error is
    // handled, never silently swallowed.
    // A newer client may say more behind it.
    if (payload.len < input_packet.PACKET_PAYLOAD_BYTES) {
        self.counters.input_decode_errors_total += 1;
        return;
    }
    var cmd = input_packet.decodeInput(payload[0..input_packet.INPUT_PAYLOAD_BYTES]) catch {
        self.counters.input_decode_errors_total += 1;
        return;
    };
    self.counters.inputs_received_total += 1;

    // An input further ahead than the ring is long would overwrite one
    // still waiting for its turn, and make every honest input after it
    // look stale. No client that follows the server's clock sends one.
    if (tick > self.last_tick +| limits.INPUT_RING_TICKS_PER_PEER) {
        self.counters.inputs_dropped_early_total += 1;
        return;
    }

    // Even an input too late to be played says what its player wants.
    const wish = &self.peer_wishes[conn_index];
    if (tick > wish.tick) wish.* = .{ .side = input_packet.decodeWish(payload[input_packet.INPUT_PAYLOAD_BYTES]), .tick = tick };

    // Whoever has confirmed a snapshot is not still looking at a much older
    // one. 0 means that nothing is shown yet, and stays.
    if (cmd.view_tick > 0) cmd.view_tick = @max(cmd.view_tick, self.peer_seen_ticks[conn_index] -| limits.MAX_VIEW_LAG_TICKS);

    const ring = &self.input_rings[conn_index];
    const outcome = input_ring.inputRingRecord(ring, tick, cmd);
    switch (outcome) {
        .accepted => self.counters.inputs_accepted_total += 1,
        .duplicate => self.counters.inputs_dropped_duplicate_total += 1,
        .stale => self.counters.inputs_dropped_stale_total += 1,
        .tick_zero => self.counters.inputs_dropped_tick_zero_total += 1,
    }
}

/// Queue the simulation's newest hits and throws for the peers they matter
/// to. Call before publishing the tick they happened in.
pub fn serverNoteFight(self: *NetState, fight: *const combat_log.CombatLog, throws: *const grenade.ThrowLog) void {
    assert(self.mode == .server);
    assert(self.transport.connection_high_water <= limits.MAX_NET_CONNECTIONS);
    while (fight.next(&self.fight_seen)) |hit| {
        for (self.transport.connections[0..self.transport.connection_high_water], 0..) |*peer, slot| {
            if (peer.state != .connected) continue;
            if (hit.attacker == slot or hit.victim == slot or hit.killed) self.hit_feeds[slot].push(&.{ .hit = hit });
        }
    }
    while (throws.next(&self.throws_seen)) |throw| {
        for (self.transport.connections[0..self.transport.connection_high_water], 0..) |*peer, slot| {
            // Whoever threw it shows it already.
            if (peer.state == .connected and throw.owner != slot) self.hit_feeds[slot].push(&.{ .throw = throw });
        }
    }
}

/// Tell the simulation which side everybody wishes for. Call before letting
/// new peers into the match, so that they start on their side.
pub fn serverPassWishes(self: *const NetState, table: *teams.Teams) void {
    assert(self.mode == .server);
    assert(self.transport.connection_high_water <= limits.MAX_NET_CONNECTIONS);
    // Bots have the slots past the high water mark, and no wishes.
    for (table.wishes[0..self.transport.connection_high_water], self.peer_wishes[0..self.transport.connection_high_water]) |*wish, peer| {
        wish.* = peer.side;
    }
    table.wishes[vitals.HOST_INDEX] = self.side_wish;
}

/// Keep the match for the next snapshot. Call before publishing the tick it
/// belongs to.
pub fn serverNoteMatch(self: *NetState, state: *const match.MatchState, table: ?*const teams.Teams) void {
    assert(self.mode == .server);
    assert(state.frag_limit > 0);
    self.board = .{
        .state = state.*,
        .sides = if (table) |sides| sides.sides else null,
        .kills_left = if (table) |sides| sides.kills_left else .{ 0, 0 },
    };
}

/// Keep what the game has to say for the next snapshot, like the match.
pub fn serverNoteNews(self: *NetState, news: []const u8) void {
    assert(self.mode == .server);
    assert(news.len <= limits.MAX_NEWS_BYTES);
    @memcpy(self.news[0..news.len], news);
    self.news_len = @intCast(news.len);
}

/// Keep what the game is played on for whoever does not have it yet. Call it
/// as often as `serverNoteNews`: only a change is sent.
pub fn serverNoteTerrain(self: *NetState, terrain: []const u8) void {
    assert(self.mode == .server);
    assert(terrain.len > 0);
    assert(terrain.len <= limits.MAX_TERRAIN_BYTES);
    if (std.mem.eql(u8, terrain, self.terrain[0..self.terrain_len])) return;
    @memcpy(self.terrain[0..terrain.len], terrain);
    self.terrain_len = @intCast(terrain.len);
    self.terrain_told = @splat(.{});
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
    // Send cadence (`limits.SNAPSHOT_SEND_INTERVAL_TICKS`). The first
    // snapshot always goes: `last_sent_snapshot_tick` starts at 0.
    const snapshot_tick: u32 = @intCast(latest_snapshot.tick);
    if (self.last_sent_snapshot_tick > 0) {
        if (snapshot_tick < self.last_sent_snapshot_tick + limits.SNAPSHOT_SEND_INTERVAL_TICKS) return;
    }
    self.last_sent_snapshot_tick = snapshot_tick;
    // The connection scan below is bounded by the high-water mark,
    // which never exceeds the table size (CLAUDE rule 4/11).
    assert(self.transport.connection_high_water <= limits.MAX_NET_CONNECTIONS);

    // Record first so `pickBaseline` finds the just-published
    // tick if the peer's ack arrives within one round-trip.
    snapshot_history.record(self.history, latest_snapshot);

    var i: u32 = 0;
    while (i < self.transport.connection_high_water) : (i += 1) {
        if (self.transport.connections[i].state == .connected) publishToPeer(self, latest_snapshot, i, now_tick);
    }
}

/// Send one peer the change since the last snapshot it confirmed. A failed
/// send is counted and left to the next snapshot.
fn publishToPeer(
    self: *NetState,
    latest_snapshot: *const snapshot.WorldSnapshot,
    peer: u32,
    now_tick: u32,
) void {
    const c = &self.transport.connections[peer];
    assert(c.state == .connected);
    assert(latest_snapshot.tick > 0);

    const decision = snapshot_delta.pickBaseline(
        c,
        &self.baseline_rings[peer],
        self.history,
    );
    if (decision.miss_reason == .none) {
        self.counters.baseline_hits_total += 1;
    } else {
        self.counters.baseline_misses_total += 1;
    }

    const delta_bytes = snapshot_delta.encodeDelta(
        latest_snapshot,
        decision.baseline,
        self.wire_buf[sections.HEAD_BYTES..],
    ) catch {
        // Encode failures are programming errors (buffer too
        // small, too many players). Bump the counter; the
        // next tick may succeed if the cause was transient.
        self.counters.delta_send_errors_total += 1;
        return;
    };
    // Paired read-back: the encoder never overruns the wire
    // budget (CLAUDE rule 3/21), mirroring its own internal
    // `write_at <= MAX_DELTA_BYTES` post-check.
    assert(delta_bytes <= snapshot_delta.MAX_DELTA_BYTES);
    const players_end = sections.close(&self.wire_buf, 0, .players, delta_bytes);
    const written = appendSections(self, peer, players_end, @intCast(latest_snapshot.tick));
    // By the sums in `net.zig`.
    assert(written <= limits.MAX_PACKET_PAYLOAD_BYTES);

    // Snapshot the sequence we'll send under so we can record
    // the (sequence, tick) pair after a successful send. The
    // transport bumps `outgoing_sequence` inside `sendTo`, so
    // we capture it here.
    const out_seq = c.outgoing_sequence;

    transport.transportSendTo(
        &self.transport,
        peer,
        .snapshot,
        self.wire_buf[0..written],
        now_tick,
    ) catch {
        self.counters.delta_send_errors_total += 1;
        return;
    };

    baseline_ring.record(
        &self.baseline_rings[peer],
        out_seq,
        @intCast(latest_snapshot.tick),
    );
    self.counters.deltas_sent_total += 1;
    self.counters.delta_bytes_sent_total += written;
    self.last_send_tick = now_tick;
}

/// Write what follows the players in the snapshot of `tick` for one peer, from
/// `start` on. Returns where it ends.
fn appendSections(self: *NetState, peer: u32, start: u32, tick: u32) u32 {
    assert(tick > 0);
    assert(peer < limits.MAX_NET_CONNECTIONS);
    const out: []u8 = &self.wire_buf;
    const feed = &self.hit_feeds[peer];
    const told = &self.terrain_told[peer];
    const c = &self.transport.connections[peer];
    if (c.latest_acked_received_anything) {
        if (baseline_ring.lookup(&self.baseline_rings[peer], c.latest_acked_outgoing_sequence)) |seen| {
            feed.confirm(seen);
            self.peer_seen_ticks[peer] = @max(self.peer_seen_ticks[peer], seen);
            if (told.sent_tick > 0 and seen >= told.sent_tick) told.known = true;
        }
    }

    match_board.write(&self.board, tick, out[start + sections.HEAD_BYTES ..][0..match_board.BOARD_BYTES]);
    var end = sections.close(out, start, .match, match_board.BOARD_BYTES);
    const feed_bytes = feed.write(tick, out[end + sections.HEAD_BYTES ..]);
    if (feed_bytes > 0) end = sections.close(out, end, .hits, feed_bytes);
    if (self.news_len > 0) end = sections.append(out, end, .news, self.news[0..self.news_len]);
    if (self.terrain_len > 0 and !told.known) {
        if (told.sent_tick == 0) told.sent_tick = tick;
        end = sections.append(out, end, .terrain, self.terrain[0..self.terrain_len]);
    }
    return end;
}

// =============================================================================
// Server — input lookup (sim's per-peer apply path)
// =============================================================================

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
    const self: *NetState = @ptrCast(@alignCast(ctx));
    assert(slot < limits.MAX_NET_CONNECTIONS);
    assert(tick <= std.math.maxInt(u32));

    if (self.mode != .server) return null;
    if (tick == 0) return null; // Ring's `tick == 0` sentinel.
    const found = input_ring.inputRingLookup(&self.input_rings[slot], @intCast(tick));
    if (found == null) {
        self.counters.input_lookups_missed_total += 1;
    } else {
        self.counters.input_lookups_hit_total += 1;
    }
    return found;
}
