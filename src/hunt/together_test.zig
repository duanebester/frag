//! People who hunt one herd over a network: a host and its guests, each with
//! a simulation and a field of their own, over the simulated network that the
//! VOPR uses. Only the window and the drawing are missing.

const std = @import("std");
const testing = std.testing;

const farms = @import("farm.zig");
const hog_field = @import("hog_field.zig");
const rules = @import("rules.zig");

const commands = @import("../game/input_state.zig");
const limits = @import("../limits.zig");
const maps = @import("../maps/maps.zig");
const math = @import("../core/math.zig");
const Phone = @import("../bench/phone.zig").Phone;
const sim_network = @import("../net/sim_network.zig");
const tick = @import("../sim/tick.zig");
const vitals = @import("../sim/health.zig");

const Party = struct {
    wire: *sim_network.SimNetwork,
    host: *Phone,
    guests: [2]?*Phone,
    ticks: u64,

    fn run(self: *Party, count: u32) void {
        for (0..count) |_| {
            self.ticks += 1;
            sim_network.advance(self.wire, self.ticks * tick.TICK_PERIOD_NS);
            self.host.lead(1000 + self.ticks, &commands.zero_command);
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
    var party: Party = .{ .wire = wire, .host = try Phone.init(testing.allocator, wire, null, 0), .guests = .{ null, null }, .ticks = 0 };
    defer party.host.deinit();
    defer for (party.guests) |guest| if (guest) |phone| phone.deinit();
    const address = party.host.peer.net.transport.sim_endpoint;
    party.guests[0] = try Phone.init(testing.allocator, wire, address, 0);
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
    party.guests[1] = try Phone.init(testing.allocator, wire, address, 0);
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
    var party: Party = .{ .wire = wire, .host = try Phone.init(testing.allocator, wire, null, 0), .guests = .{ null, null }, .ticks = 0 };
    defer party.host.deinit();
    defer for (party.guests) |guest| if (guest) |phone| phone.deinit();
    party.guests[0] = try Phone.init(testing.allocator, wire, party.host.peer.net.transport.sim_endpoint, 0);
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
    var party: Party = .{ .wire = wire, .host = try Phone.init(testing.allocator, wire, null, 0), .guests = .{ null, null }, .ticks = 0 };
    defer party.host.deinit();
    defer for (party.guests) |guest| if (guest) |phone| phone.deinit();
    party.guests[0] = try Phone.init(testing.allocator, wire, party.host.peer.net.transport.sim_endpoint, 0);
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
    var party: Party = .{ .wire = wire, .host = try Phone.init(testing.allocator, wire, null, 0), .guests = .{ null, null }, .ticks = 0 };
    defer party.host.deinit();
    defer for (party.guests) |guest| if (guest) |phone| phone.deinit();
    party.guests[0] = try Phone.init(testing.allocator, wire, party.host.peer.net.transport.sim_endpoint, 0);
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

test "hunt: a death still counts when whoever died has left" {
    // The farm gives back the life that the guest lost, and then the guest's
    // game ends. Their row in the match is empty after that, which must not make
    // a fourth life of three.
    const wire = try testing.allocator.create(sim_network.SimNetwork);
    defer testing.allocator.destroy(wire);
    sim_network.initInPlace(wire, 8, sim_network.FAULTS_NONE);
    const usual_map = maps.active;
    defer maps.active = usual_map;
    var party: Party = .{ .wire = wire, .host = try Phone.init(testing.allocator, wire, null, 0), .guests = .{ null, null }, .ticks = 0 };
    defer party.host.deinit();
    defer for (party.guests) |guest| if (guest) |phone| phone.deinit();
    party.guests[0] = try Phone.init(testing.allocator, wire, party.host.peer.net.transport.sim_endpoint, 0);
    const round = &party.host.round;
    const sim = &party.host.peer.sim;
    party.run(2 * limits.SIM_HZ);
    party.host.hold();
    round.jumpTo(2, 98);
    party.runUnharmed(limits.SIM_HZ);
    try testing.expectEqual(3, round.chances);

    die(sim, limits.MAX_HOGS);
    party.runUnharmed(vitals.RESPAWN_DELAY_TICKS + limits.SIM_HZ);
    const gate = math.Vec3.init(hog_field.GATE.x, hog_field.GATE.y - 0.6, 1);
    for ([_]u8{ 2, 3 }, [_]u2{ 2, 3 }) |stretch, chances| {
        sim.player.position = gate;
        party.host.peer.peer_players.players[limits.MAX_HOGS].position = gate.add(math.Vec3.init(2, -1, 0));
        party.runUnharmed(limits.SIM_HZ / 2);
        try testing.expectEqual(stretch, round.walk.stretch);
        try testing.expectEqual(chances, round.chances);
    }

    party.guests[0].?.deinit();
    party.guests[0] = null;
    party.runUnharmed(6 * limits.SIM_HZ);
    try testing.expect(party.host.peer.peer_players.state[limits.MAX_HOGS] != .active);
    try testing.expectEqual(3, round.chances);
    // Nor does the death count twice.
    die(sim, vitals.HOST_INDEX);
    party.runUnharmed(limits.SIM_HZ);
    try testing.expectEqual(2, round.chances);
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
