//! People who hunt one herd over a network: a host and its guests, each with
//! a simulation and a field of their own, over the simulated network that the
//! VOPR uses. Only the window and the drawing are missing.

const std = @import("std");
const testing = std.testing;

const farms = @import("farm.zig");
const hog_field = @import("hog_field.zig");
const newspaper = @import("news.zig");
const rounds = @import("round.zig");
const rules = @import("rules.zig");
const terrains = @import("terrain.zig");

const accel = @import("../core/bvh.zig");
const bodies = @import("../sim/systems/bodies.zig");
const commands = @import("../game/input_state.zig");
const geom = @import("../geom/comptime.zig");
const limits = @import("../limits.zig");
const map_bake = @import("../geom/bake.zig");
const maps = @import("../maps/maps.zig");
const math = @import("../core/math.zig");
const net_cli = @import("../net/cli.zig");
const network = @import("../net/net.zig");
const referee = @import("../sim/systems/match.zig");
const respawn = @import("../sim/systems/respawn.zig");
const sim_network = @import("../net/sim_network.zig");
const soak_peer = @import("../bench/soak_peer.zig");
const socket = @import("../platform/socket.zig");
const tick = @import("../sim/tick.zig");
const vitals = @import("../sim/health.zig");

/// One phone. Every phone has one active map, and a test has one for them all,
/// so each takes its turn with `hold`.
pub const Phone = struct {
    pool: map_bake.MapPool,
    bvh: accel.Bvh,
    round: rounds.Round,
    peer: soak_peer.SoakPeer,

    pub fn init(wire: *sim_network.SimNetwork, host: ?socket.Endpoint) !*Phone {
        const self = try testing.allocator.create(Phone);
        errdefer testing.allocator.destroy(self);
        self.round.initInPlace(null, &.{}, null);
        geom.buildTree(&self.bvh, try map_bake.bake(&self.pool, &self.round.level.desc));
        self.hold();
        var config = net_cli.DEFAULT_CONFIG;
        config.mode = if (host == null) .server else .client;
        config.listen_endpoint.host_port = 24816;
        if (host) |endpoint| config.connect_endpoint = endpoint else config.beast_slots = limits.MAX_HOGS;
        try soak_peer.soakPeerInitInPlaceSimulated(&self.peer, testing.allocator, &self.bvh, config, 0, 1, wire, 0);
        self.peer.sim.rules = &rules.rules;
        const ground: rounds.Ground = .{ .sim = &self.peer.sim, .peer_players = self.peer.peer_players, .pool = &self.pool, .bvh = &self.bvh };
        if (host == null) {
            self.round.start(&ground, .{ .context = self.peer.net, .lookup = network.netLookupInputForSim }, limits.MAX_HOGS);
        } else self.round.follow(&ground);
        return self;
    }

    pub fn deinit(self: *Phone) void {
        self.round.deinit();
        soak_peer.soakPeerDeinit(&self.peer);
        testing.allocator.destroy(self);
    }

    fn hold(self: *Phone) void {
        maps.active = &self.pool.map;
    }

    /// As the engine drives a host. Nobody touches the screen.
    pub fn lead(self: *Phone, seed: u64) void {
        self.hold();
        self.round.step(seed);
        network.serverNoteNews(self.peer.net, &newspaper.write(&self.round.tell()));
        network.serverNoteTerrain(self.peer.net, &terrains.write(&self.round.describe()));
        tick.tickOnce(&self.peer.sim, tick.TICK_PERIOD_S, &commands.zero_command);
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

const Party = struct {
    wire: *sim_network.SimNetwork,
    host: *Phone,
    guests: [2]?*Phone,
    ticks: u64,

    fn run(self: *Party, count: u32) void {
        for (0..count) |_| {
            self.ticks += 1;
            sim_network.advance(self.wire, self.ticks * tick.TICK_PERIOD_NS);
            self.host.lead(1000 + self.ticks);
            for (self.guests) |guest| if (guest) |phone| phone.follow(&commands.zero_command);
        }
    }

    /// The same, while nothing can kill a hunter, who only stand there.
    fn runUnharmed(self: *Party, count: u32) void {
        for (0..count) |_| {
            for (self.host.peer.sim.health.hp[limits.MAX_HOGS..]) |*hp| if (hp.* > 0) {
                hp.* = vitals.MAX_HP;
            };
            self.run(1);
        }
    }

    /// Everybody has the host's field, farm and herd.
    fn expectOneHunt(self: *const Party) !void {
        const host = &self.host.round;
        for (self.guests) |guest| if (guest) |phone| {
            try testing.expect(!phone.round.astray);
            try testing.expectEqualDeep(host.level.plan, phone.round.level.plan);
            try testing.expectEqual(host.forecast, phone.round.forecast);
            try testing.expectEqual(host.level_number, phone.round.level_number);
            try testing.expectEqual(host.has_boss, phone.round.has_boss);
            try testing.expectEqual(host.walk.stretch, phone.round.walk.stretch);
            try testing.expectEqual(host.chances, phone.round.chances);
            try testing.expectEqual(host.boss_hp, phone.round.boss_hp);
            // The same rules, so the boss is as large for whoever shoots at it
            // as it is drawn.
            try testing.expectEqual(self.host.peer.sim.rules, phone.peer.sim.rules);
            try testing.expectEqual(host.farm.left, phone.round.farm.left);
            try testing.expectEqual(host.living, phone.round.living);
            // Broken goods included, or a guest would run into some.
            try testing.expectEqual(maps.fingerprint(&self.host.pool.map), maps.fingerprint(&phone.pool.map));
        };
    }
};

test "hunt: guests share the host's field, farm, herd and victory, and one may come late" {
    const wire = try testing.allocator.create(sim_network.SimNetwork);
    defer testing.allocator.destroy(wire);
    // As bad as a crowded Wi-Fi.
    sim_network.initInPlace(wire, 7, .{ .latency_ns_min = 2 * std.time.ns_per_ms, .latency_ns_max = 25 * std.time.ns_per_ms, .drop_u16 = 1300, .duplicate_u16 = 600, .corrupt_u16 = 0 });
    const usual_map = maps.active;
    defer maps.active = usual_map;
    var party: Party = .{ .wire = wire, .host = try Phone.init(wire, null), .guests = .{ null, null }, .ticks = 0 };
    defer party.host.deinit();
    defer for (party.guests) |guest| if (guest) |phone| phone.deinit();
    const address = party.host.peer.net.transport.sim_endpoint;
    party.guests[0] = try Phone.init(wire, address);
    const first = party.guests[0].?;
    const sim = &party.host.peer.sim;

    party.run(3 * limits.SIM_HZ);
    try testing.expectEqual(limits.MAX_HOGS, first.peer.net.client_handshake.response.client_id);
    try testing.expectEqual(limits.MAX_HOGS, party.host.round.living);
    try party.expectOneHunt();
    const first_field = party.host.round.field;
    // The clock runs down from the hunt's own limit, so night falls for all.
    try testing.expectEqual(limits.HUNT_TIME_LIMIT_TICKS, first.peer.sim.match.time_limit_ticks);
    try testing.expect(first.peer.sim.match.time_left_ticks < limits.HUNT_TIME_LIMIT_TICKS);

    // One good falls, and the second guest comes when it is gone.
    while (party.host.round.farm.stands(3)) _ = party.host.round.farm.ram(3);
    party.run(limits.SIM_HZ / 2);
    party.guests[1] = try Phone.init(wire, address);
    party.run(3 * limits.SIM_HZ);
    try testing.expect(!party.guests[1].?.round.farm.stands(3));
    try party.expectOneHunt();

    // The first guest wears his suppressor out, and nobody else's.
    party.host.round.wear.left[1] = 0;
    party.run(limits.SIM_HZ / 2);
    try testing.expect(sim.peer_players.?.weapons[limits.MAX_HOGS].suppressor_worn);
    try testing.expect(first.peer.sim.weapon.suppressor_worn);
    try testing.expect(!party.guests[1].?.peer.sim.weapon.suppressor_worn);

    // A dead guest is back on the stand, and a dead hog stays dead.
    for ([_]u32{ 0, limits.MAX_HOGS }) |slot| {
        sim.health.hp[slot] = 0;
        sim.health.death_tick[slot] = @intCast(sim.tick_index);
    }
    party.run(limits.SIM_HZ);
    try testing.expectEqual(0, first.peer.sim.health.hp[vitals.HOST_INDEX]);
    party.run(vitals.RESPAWN_DELAY_TICKS);
    try testing.expectEqual(vitals.MAX_HP, first.peer.sim.health.hp[vitals.HOST_INDEX]);
    const back = first.peer.sim.player.position.sub(rules.spotFor(limits.MAX_HOGS, 1).position);
    try testing.expect(@abs(back.x()) < 0.5);
    try testing.expect(@abs(back.y()) < 0.5);
    try testing.expectEqual(limits.MAX_HOGS - 1, first.round.living);
    // With a new gun, and the same suppressor.
    try testing.expect(first.peer.sim.weapon.suppressor_worn);

    // With the last hog everybody has won, not just the host.
    for (0..limits.MAX_HOGS) |slot| {
        sim.health.hp[slot] = 0;
        sim.health.death_tick[slot] = @intCast(sim.tick_index);
    }
    party.run(limits.SIM_HZ);
    try testing.expectEqual(.over, sim.match.phase);
    for (party.guests) |guest| {
        const heard = &guest.?.peer.sim.match;
        try testing.expectEqual(.over, heard.phase);
        try testing.expectEqual(vitals.HOST_INDEX, heard.leader_slot);
    }

    // The next level is another field, whole and with a whole herd. This goes to
    // the first that is no trail.
    party.host.round.level_number = 3;
    party.run(limits.MATCH_OVER_TICKS);
    try testing.expectEqual(4, party.host.round.level_number);
    try testing.expect(party.host.round.field != first_field);
    try testing.expectEqual(limits.MAX_HOGS, party.host.round.living);
    try testing.expectEqual(.live, first.peer.sim.match.phase);
    try party.expectOneHunt();

    // When the herd wins, everybody has lost.
    for (0..farms.WRECKS_TO_WIN) |good| while (party.host.round.farm.stands(good)) {
        _ = party.host.round.farm.ram(good);
    };
    party.run(limits.SIM_HZ);
    try testing.expectEqual(.over, first.peer.sim.match.phase);
    try testing.expectEqual(0, first.peer.sim.match.leader_slot);

    // After the last level it is the first morning again, for everybody.
    party.host.round.level_number = limits.HUNT_LEVELS;
    party.host.round.wear.left[0] = 0;
    party.run(limits.MATCH_OVER_TICKS);
    try testing.expectEqual(1, party.host.round.level_number);
    try testing.expect(party.host.round.wear.left[0] > 0);
    try testing.expect(!first.peer.sim.weapon.suppressor_worn);
    try party.expectOneHunt();
}

test "hunt: the host goes to another level at once, with its guests, and the herd learns nothing from it" {
    const wire = try testing.allocator.create(sim_network.SimNetwork);
    defer testing.allocator.destroy(wire);
    sim_network.initInPlace(wire, 7, .{ .latency_ns_min = 2 * std.time.ns_per_ms, .latency_ns_max = 25 * std.time.ns_per_ms, .drop_u16 = 1300, .duplicate_u16 = 600, .corrupt_u16 = 0 });
    const usual_map = maps.active;
    defer maps.active = usual_map;
    var party: Party = .{ .wire = wire, .host = try Phone.init(wire, null), .guests = .{ null, null }, .ticks = 0 };
    defer party.host.deinit();
    defer for (party.guests) |guest| if (guest) |phone| phone.deinit();
    party.guests[0] = try Phone.init(wire, party.host.peer.net.transport.sim_endpoint);
    const round = &party.host.round;
    const sim = &party.host.peer.sim;
    party.run(3 * limits.SIM_HZ);
    try testing.expect(!round.has_boss);
    round.wear.left[0] = 0;

    // To the boss in the marsh, with a hog dead and a good gone on the way.
    sim.health.hp[2] = 0;
    sim.health.death_tick[2] = @intCast(sim.tick_index);
    while (round.farm.stands(3)) _ = round.farm.ram(3);
    party.run(limits.SIM_HZ / 2);
    party.host.hold();
    round.jumpTo(8, 99);
    party.run(limits.SIM_HZ);
    try testing.expectEqual(8, round.level_number);
    try testing.expectEqual(.marsh, round.level.plan.land);
    try testing.expectEqual(limits.MAX_HOGS, round.living);
    try testing.expectEqual(0, round.farm.wrecked());
    try testing.expect(round.wear.left[0] > 0);
    try testing.expectEqual(.live, sim.match.phase);
    try testing.expect(sim.match.time_limit_ticks - sim.match.time_left_ticks <= limits.SIM_HZ);
    try testing.expectEqual(vitals.MAX_HP, round.boss_hp);
    try testing.expectEqual(0, round.memory.levels);
    try testing.expectEqual(0, round.memory.kills);
    try party.expectOneHunt();

    // From the scoreboard to a level without a boss.
    for (0..limits.MAX_HOGS) |slot| {
        sim.health.hp[slot] = 0;
        sim.health.death_tick[slot] = @intCast(sim.tick_index);
    }
    party.run(limits.SIM_HZ);
    try testing.expectEqual(.over, sim.match.phase);
    try testing.expectEqual(0, round.boss_hp);
    party.host.hold();
    round.jumpTo(9, 100);
    party.run(limits.SIM_HZ);
    try testing.expectEqual(.live, party.guests[0].?.peer.sim.match.phase);
    try testing.expect(!round.has_boss);
    try testing.expectEqual(1, round.memory.levels);
    try party.expectOneHunt();
}

test "hunt: who has won every level meets the zombies, which die three times and win with the third dead hunter" {
    const wire = try testing.allocator.create(sim_network.SimNetwork);
    defer testing.allocator.destroy(wire);
    sim_network.initInPlace(wire, 7, .{ .latency_ns_min = 2 * std.time.ns_per_ms, .latency_ns_max = 25 * std.time.ns_per_ms, .drop_u16 = 1300, .duplicate_u16 = 600, .corrupt_u16 = 0 });
    const usual_map = maps.active;
    defer maps.active = usual_map;
    var party: Party = .{ .wire = wire, .host = try Phone.init(wire, null), .guests = .{ null, null }, .ticks = 0 };
    defer party.host.deinit();
    defer for (party.guests) |guest| if (guest) |phone| phone.deinit();
    party.guests[0] = try Phone.init(wire, party.host.peer.net.transport.sim_endpoint);
    const round = &party.host.round;
    const guest = &party.guests[0].?.round;
    const sim = &party.host.peer.sim;
    party.run(3 * limits.SIM_HZ);

    // Level 1 is the last that they missed.
    for (2..limits.HUNT_LEVELS + 1) |level| try testing.expect(!round.memory.beat(@intCast(level)));
    for (0..limits.MAX_HOGS) |slot| kill(sim, @intCast(slot));
    party.run(limits.SIM_HZ + limits.MATCH_OVER_TICKS);
    try testing.expectEqual(limits.ZOMBIE_LEVEL, round.level_number);
    try testing.expectEqual(1, round.night);
    try testing.expect(guest.undead);
    try testing.expectEqual(3, guest.chances);
    try party.expectOneHunt();

    // One gets up twice, where it fell, and not before its time.
    const lives = round.memory.levels;
    for (0..3) |death| {
        const before = sim.peer_players.?.players[4].position;
        kill(sim, 4);
        party.runUnharmed(3 * limits.SIM_HZ);
        try testing.expectEqual(0, sim.health.hp[4]);
        try testing.expectEqual(@as(u32, if (death < 2) 8 else 7), guest.living);
        party.runUnharmed(limits.SIM_HZ + 8);
        try testing.expectEqual(@as(u16, if (death < 2) vitals.MAX_HP else 0), sim.health.hp[4]);
        const moved = sim.peer_players.?.players[4].position.sub(before);
        try testing.expect(moved.length() < 1.5);
    }
    party.runUnharmed(limits.SIM_HZ);
    try testing.expectEqual(.live, sim.match.phase);

    // Two hunters die, and one of them again.
    for ([_]u32{ limits.MAX_HOGS, vitals.HOST_INDEX }, 1..) |slot, deaths| {
        die(sim, slot);
        party.runUnharmed(limits.SIM_HZ / 2);
        try testing.expectEqual(3 - deaths, guest.chances);
    }
    party.runUnharmed(vitals.RESPAWN_DELAY_TICKS);
    try testing.expectEqual(.live, sim.match.phase);
    die(sim, vitals.HOST_INDEX);
    party.run(limits.SIM_HZ / 2);
    try testing.expectEqual(.over, sim.match.phase);
    try testing.expectEqual(0, party.guests[0].?.peer.sim.match.leader_slot);
    try testing.expect(guest.undone());
    // The herd of the living learned nothing from it.
    try testing.expectEqual(lives, round.memory.levels);

    // Then it is the first morning.
    party.run(limits.MATCH_OVER_TICKS);
    try testing.expectEqual(1, round.level_number);
    try testing.expectEqual(3, guest.living);
    try party.expectOneHunt();
}

test "hunt: people walk a trail together, gate by gate, with three deaths for all of them" {
    const wire = try testing.allocator.create(sim_network.SimNetwork);
    defer testing.allocator.destroy(wire);
    sim_network.initInPlace(wire, 7, .{ .latency_ns_min = 2 * std.time.ns_per_ms, .latency_ns_max = 25 * std.time.ns_per_ms, .drop_u16 = 1300, .duplicate_u16 = 600, .corrupt_u16 = 0 });
    const usual_map = maps.active;
    defer maps.active = usual_map;
    var party: Party = .{ .wire = wire, .host = try Phone.init(wire, null), .guests = .{ null, null }, .ticks = 0 };
    defer party.host.deinit();
    defer for (party.guests) |guest| if (guest) |phone| phone.deinit();
    party.guests[0] = try Phone.init(wire, party.host.peer.net.transport.sim_endpoint);
    const round = &party.host.round;
    const guest = party.guests[0].?;
    const sim = &party.host.peer.sim;
    const friend = &party.host.peer.peer_players.players[limits.MAX_HOGS];
    party.run(3 * limits.SIM_HZ);
    party.host.hold();
    round.jumpTo(2, 98);
    party.run(limits.SIM_HZ);
    party.host.hold();
    round.jumpTo(1, 99);
    party.runUnharmed(limits.SIM_HZ);
    try testing.expectEqual(1, round.walk.stretch);
    try testing.expectEqual(3, round.living);
    try party.expectOneHunt();

    // Shooting them all does not end it, and one at the gate waits for the other.
    for (0..3) |slot| kill(sim, @intCast(slot));
    const gate = math.Vec3.init(hog_field.GATE.x, hog_field.GATE.y - 0.6, 1);
    sim.player.position = gate;
    party.runUnharmed(limits.SIM_HZ);
    try testing.expectEqual(.live, sim.match.phase);
    try testing.expectEqual(1, round.walk.stretch);
    try testing.expectEqual(1, guest.round.walk.waiting);

    // One of them died here, so the farm has a hog less. That death counts.
    die(sim, vitals.HOST_INDEX);
    party.runUnharmed(vitals.RESPAWN_DELAY_TICKS + limits.SIM_HZ);
    try testing.expectEqual(2, guest.round.chances);
    const clock = sim.match.time_left_ticks;
    const shots = sim.weapon.shots_fired;
    // Then they hurry on unhurt, which brings a hog more each time.
    for ([_]u8{ 2, 3, 4 }, [_]u32{ 5, 4, 8 }) |stretch, hogs| {
        sim.player.position = gate;
        friend.position = gate.add(math.Vec3.init(2, -1, 0));
        party.runUnharmed(limits.SIM_HZ / 2);
        try testing.expectEqual(stretch, round.walk.stretch);
        try testing.expectEqual(hogs, round.living);
        try testing.expect(sim.player.position.y() < 0);
        try testing.expect(guest.peer.sim.player.position.sub(friend.position).length() < 0.5);
        // The farm still stood, which gave the life back.
        try testing.expectEqual(@as(u2, if (stretch == 2) 2 else 3), guest.round.chances);
        try party.expectOneHunt();
    }
    // It is one level: the clock and the guns went on.
    try testing.expect(sim.match.time_left_ticks < clock);
    try testing.expectEqual(shots, sim.weapon.shots_fired);
    try testing.expectEqual(.stand, guest.round.level.plan.site);

    // The last stretch is won with its last hog, and the next level is another
    // trail. It says so from its own beginning, not from the old clock.
    for (0..8) |slot| kill(sim, @intCast(slot));
    party.run(limits.SIM_HZ);
    try testing.expectEqual(.over, sim.match.phase);
    try testing.expectEqual(vitals.HOST_INDEX, guest.peer.sim.match.leader_slot);
    party.run(limits.MATCH_OVER_TICKS);
    try testing.expectEqual(2, round.level_number);
    try testing.expectEqual(5, guest.round.living);
    try testing.expectEqual(.crossing, guest.round.level.plan.site);
    try testing.expectEqual(round.walk.here(), guest.round.walk.here());
    try testing.expectEqual(limits.HUNT_TIME_LIMIT_TICKS, guest.round.walk.entered);
    try party.expectOneHunt();

    // Three deaths end a trail wherever it is.
    party.host.hold();
    round.jumpTo(1, 100);
    party.runUnharmed(limits.SIM_HZ);
    for (0..3) |_| {
        try testing.expectEqual(.live, sim.match.phase);
        die(sim, limits.MAX_HOGS);
        party.runUnharmed(vitals.RESPAWN_DELAY_TICKS + limits.SIM_HZ);
    }
    try testing.expectEqual(.over, guest.peer.sim.match.phase);
    try testing.expectEqual(0, guest.peer.sim.match.leader_slot);
    try testing.expect(guest.round.undone());
}

fn kill(sim: *tick.SimState, slot: u32) void {
    sim.health.hp[slot] = 0;
    sim.health.death_tick[slot] = @intCast(sim.tick_index);
}

/// As a gore does, which also counts in the table.
fn die(sim: *tick.SimState, slot: u32) void {
    kill(sim, slot);
    sim.match.recordFrag(0, slot);
}
