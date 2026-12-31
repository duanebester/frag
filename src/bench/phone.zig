//! A phone in a hunt without its screen: a whole game, as a host or a guest, over
//! the simulated network. The tests of the hunt play with it
//! (`hunt/together_test.zig`, `hunt/recording_test.zig`), and so does the VOPR
//! (`hunt_match.zig`). Only the window and the drawing are missing.

const std = @import("std");

const accel = @import("../core/bvh.zig");
const bodies = @import("../sim/systems/bodies.zig");
const commands = @import("../game/input_state.zig");
const geom = @import("../geom/comptime.zig");
const limits = @import("../limits.zig");
const map_bake = @import("../geom/bake.zig");
const maps = @import("../maps/maps.zig");
const net_cli = @import("../net/cli.zig");
const network = @import("../net/net.zig");
const newspaper = @import("../hunt/news.zig");
const referee = @import("../sim/systems/match.zig");
const respawn = @import("../sim/systems/respawn.zig");
const rounds = @import("../hunt/round.zig");
const rules = @import("../hunt/rules.zig");
const sim_network = @import("../net/sim_network.zig");
const soak_peer = @import("soak_peer.zig");
const socket = @import("../platform/socket.zig");
const terrains = @import("../hunt/terrain.zig");
const tick = @import("../sim/tick.zig");
const vitals = @import("../sim/health.zig");

/// One phone. Every phone has one active map, and a process has one for them all,
/// so each takes its turn with `hold`.
pub const Phone = struct {
    pool: map_bake.MapPool,
    bvh: accel.Bvh,
    round: rounds.Round,
    peer: soak_peer.SoakPeer,

    /// Start the game on a phone: as the host, or as a guest of the one at
    /// `host`. Its clock reads `start_tick`.
    pub fn init(gpa: std.mem.Allocator, wire: *sim_network.SimNetwork, host: ?socket.Endpoint, start_tick: u32) !*Phone {
        const self = try gpa.create(Phone);
        errdefer gpa.destroy(self);
        self.round.initInPlace(null, &.{}, null);
        geom.buildTree(&self.bvh, try map_bake.bake(&self.pool, &self.round.level.desc));
        self.hold();
        var config = net_cli.DEFAULT_CONFIG;
        config.mode = if (host == null) .server else .client;
        config.listen_endpoint.host_port = 24816;
        if (host) |endpoint| config.connect_endpoint = endpoint else config.beast_slots = limits.MAX_HOGS;
        try soak_peer.soakPeerInitInPlaceSimulated(&self.peer, gpa, &self.bvh, config, 0, 1, wire, start_tick);
        self.peer.sim.rules = &rules.rules;
        const ground: rounds.Ground = .{ .sim = &self.peer.sim, .peer_players = self.peer.peer_players, .pool = &self.pool, .bvh = &self.bvh };
        if (host == null) {
            self.round.start(&ground, .{ .context = self.peer.net, .lookup = network.netLookupInputForSim }, limits.MAX_HOGS);
        } else self.round.follow(&ground);
        return self;
    }

    pub fn deinit(self: *Phone) void {
        const gpa = self.peer.gpa;
        self.round.deinit();
        soak_peer.soakPeerDeinit(&self.peer);
        gpa.destroy(self);
    }

    /// Take the turn. Whoever changes the round from outside has to do it first.
    pub fn hold(self: *Phone) void {
        maps.active = &self.pool.map;
    }

    /// As the engine drives a host, whose player does as `command` says. `seed`
    /// is as for `Round.step`.
    pub fn lead(self: *Phone, seed: u64, command: *const commands.FrameCommand) void {
        self.hold();
        self.round.step(seed);
        network.serverNoteNews(self.peer.net, &newspaper.write(&self.round.tell()));
        network.serverNoteTerrain(self.peer.net, &terrains.write(&self.round.describe()));
        tick.tickOnce(&self.peer.sim, tick.TICK_PERIOD_S, command);
        network.serverNoteFight(self.peer.net, &self.peer.sim.combat, &self.peer.sim.grenades.throws);
        network.serverNoteMatch(self.peer.net, &self.peer.sim.match, null);
        network.netTick(self.peer.net, @intCast(self.peer.sim.tick_index), soak_peer.soakPeerLatestPublished(&self.peer));
        soak_peer.reconcilePeerPlayersHarness(&self.peer);
        _ = soak_peer.soakPeerDrainAudio(&self.peer);
    }

    /// As the engine drives a guest, whose player does as `command` says.
    pub fn follow(self: *Phone, command: *const commands.FrameCommand) void {
        self.hold();
        const net = self.peer.net;
        const terrain = terrains.read(net.terrain[0..net.terrain_len]);
        if (newspaper.read(net.news[0..net.news_len])) |news| self.round.hear(&news, if (terrain) |*sent| sent else null, net.latest_decoded.?, net.client_handshake.response.client_id);
        soak_peer.soakPeerClientStep(&self.peer, command);
        const sim = &self.peer.sim;
        var room: bodies.Room = undefined;
        _ = network.netReconcileLocal(net, self.peer.input_history.?, &sim.player, sim.tick_index, &self.bvh, bodies.enemiesOf(sim, vitals.HOST_INDEX, &room));
        if (network.clientPlayer(net)) |player| respawn.adoptOwnPlayer(&self.peer.sim, player, net.counters.latest_decoded_tick);
        if (network.clientBoard(net)) |board| referee.adopt(&self.peer.sim, &self.peer.teams, &board);
        // Others are solid where they are shown.
        soak_peer.soakPeerShowOthers(&self.peer, self.peer.net.transport.simulated.?.now_ns);
        _ = soak_peer.soakPeerDrainAudio(&self.peer);
    }
};
