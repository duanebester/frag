//! How a hog hunt differs from a fight between people (`sim/rules.zig`).
//! The first slots are hogs, and everybody else hunts them.

const std = @import("std");
const assert = std.debug.assert;

const anatomy = @import("hog.zig");
const limits = @import("../limits.zig");
const maps = @import("../maps/maps.zig");
const math = @import("../core/math.zig");
const pawn = @import("../game/player.zig");
const peers = @import("../sim/peer_players.zig");
const rulebook = @import("../sim/rules.zig");
const snapshot = @import("../core/snapshot.zig");
const teams = @import("../sim/teams.zig");
const vitals = @import("../sim/health.zig");
const weapons = @import("../sim/weapons.zig");

/// Rounds into the body that kill a hog of any size, from any gun. The first
/// wounds it, and from then on it limps (`herd.zig`). One to the head is enough.
const ROUNDS_TO_KILL: u16 = 2;
const WOUND: u16 = std.math.divCeil(u16, vitals.MAX_HP, ROUNDS_TO_KILL) catch unreachable; // it is not 0
/// Eight gores kill the hunter. With a player's numbers it would be two, and a
/// charge was over before he could turn around.
const DAMAGE_PER_GORE: u16 = 15;
/// What gets through the boss's hide, so little that shooting at its body is
/// nearly a waste: 115 rounds from the rifle, 58 from the pistol or 15 from the
/// sniper. Its head takes three times as much, which makes 39, 20 or 5, so
/// that nobody does it with one magazine.
const BOSS_HIDE = std.enums.EnumArray(snapshot.WeaponKind, u16).init(.{ .rifle = 1, .pistol = 2, .sniper = 8 });
const BOSS_HEAD: u16 = 3;
/// Four gores of the boss are enough.
const BOSS_GORE: u16 = 2 * DAMAGE_PER_GORE;
/// What a round does to a zombie's body: six from the rifle, four from the
/// pistol or two from the sniper bring it down, once. Rotten flesh feels
/// nothing, and with a hog's two rounds a burst was enough for a herd. One to
/// the head is still all it takes.
const ZOMBIE_FLESH = std.enums.EnumArray(snapshot.WeaponKind, u16).init(.{ .rifle = 20, .pistol = 30, .sniper = 60 });
/// Four gores of a zombie are enough.
const ZOMBIE_GORE: u16 = 29;
/// Nine swings for the boss. A player's way would be two, whatever the hide.
const BOSS_SWING: u16 = 14;

comptime {
    assert(4 * @as(u32, ZOMBIE_GORE) >= vitals.MAX_HP);
    assert(WOUND < vitals.MAX_HP);
    assert(ROUNDS_TO_KILL * WOUND >= vitals.MAX_HP);
    assert(7 * @as(u32, DAMAGE_PER_GORE) < vitals.MAX_HP);
    assert(8 * @as(u32, DAMAGE_PER_GORE) >= vitals.MAX_HP);
    // Every hog, and every hunter but the one who fires.
    assert(limits.MAX_HOGS * anatomy.VOLUME_COUNT + limits.MAX_HUNTERS * 2 <= limits.MAX_HIT_CAPSULES);
}

pub const rules = rulesWith(.usual);
/// On a level where the first hog is the boss.
pub const boss_rules = rulesWith(.boss);
/// On the level where they come back. Each death of one is like a hog's.
pub const undead_rules = rulesWith(.undead);

fn rulesWith(comptime kind: enum { usual, boss, undead }) rulebook.Rules {
    const has_boss = kind == .boss;
    const Herd = struct {
        fn harm(target: u32, blow: rulebook.Blow, usual: u16) u16 {
            assert(target < vitals.HEALTH_TABLE_SIZE);
            // Another hunter takes what the gun does to anybody.
            if (target >= limits.MAX_HOGS) return usual;
            if (kind == .undead) return harmToZombie(blow, usual);
            return if (has_boss and target == anatomy.BOSS) harmToBoss(blow) else harmToHog(blow, usual);
        }

        fn goreOf(slot: u32) u16 {
            assert(slot < limits.MAX_HOGS);
            if (kind == .undead) return ZOMBIE_GORE;
            return if (has_boss and slot == anatomy.BOSS) BOSS_GORE else DAMAGE_PER_GORE;
        }

        fn sizeOf(slot: u32) f32 {
            return if (has_boss and slot == anatomy.BOSS) anatomy.BOSS_SIZE else anatomy.sizeOf(slot);
        }

        fn append(out: *[limits.MAX_HIT_CAPSULES]weapons.CapsuleTarget, count: *u32, hog: *const rulebook.Stance, id: u32) void {
            appendVolumes(out, count, hog, id, sizeOf(id));
        }
    };
    return .{
        .harm = Herd.harm,
        .full_auto = true,
        .two_guns = true,
        .suppressors = true,
        .grenades = false,
        .beasts = limits.MAX_HOGS,
        .friendly_fire = true,
        .goreOf = Herd.goreOf,
        .beast_touch_m = anatomy.TOUCH_M,
        .spotFor = spotFor,
        .sizeOf = Herd.sizeOf,
        .undead = kind == .undead,
        .appendVolumes = Herd.append,
    };
}

/// Hunters always return to the map's first spawn, side by side. That is the
/// stand, or the south gate of a trail's stretch.
/// Hogs take turns at the others, however near a hunter is: a hunt is no duel.
pub fn spotFor(who: u32, turn: u32) teams.Spot {
    assert(who < vitals.HEALTH_TABLE_SIZE);
    const herd: u32 = @intCast(maps.active.spawns.len - 1);
    assert(herd > 0);
    if (rules.isBeast(who)) return peers.peerSpawnForSlot(1 + (who +% turn) % herd);
    var spot = peers.peerSpawnForSlot(0);
    if (who == vitals.HOST_INDEX) return spot;
    const place = places[(who - limits.MAX_HOGS) % places.len];
    spot.position = spot.position.add(math.Vec3.init(place[0], place[1], 0));
    assert(spot.position.isFinite());
    return spot;
}

/// Where the guests stand, from the middle of the stand or the gate, in metres.
/// The host has the middle. Any two are farther apart than two people who touch.
const places = [limits.MAX_HUNTERS][2]f32{ .{ -0.9, 0 }, .{ 0.9, 0 }, .{ -1.8, 0 }, .{ 1.8, 0 }, .{ -0.9, -0.9 }, .{ 0.9, -0.9 }, .{ -1.8, -0.9 }, .{ 1.8, -0.9 } };

comptime {
    @setEvalBranchQuota(20_000);
    for (places, 0..) |place, index| {
        assert(@abs(place[0]) > 2 * pawn.PLAYER_RADIUS);
        for (places[0..index]) |other| assert(std.math.hypot(place[0] - other[0], place[1] - other[1]) > 2 * pawn.PLAYER_RADIUS);
    }
}

/// Hogs wear no shield, so any gun kills with one round to the head. A strong
/// gun does more than the least to the body, which is still too little to kill
/// at once.
fn harmToHog(blow: rulebook.Blow, usual: u16) u16 {
    assert(usual > 0);
    return switch (blow) {
        .head => vitals.MAX_HP,
        .body => @max(usual, WOUND),
        .melee => usual,
    };
}

fn harmToZombie(blow: rulebook.Blow, usual: u16) u16 {
    assert(usual > 0);
    return switch (blow) {
        .head => vitals.MAX_HP,
        .body => |gun| ZOMBIE_FLESH.get(gun),
        .melee => usual,
    };
}

fn harmToBoss(blow: rulebook.Blow) u16 {
    const harm = switch (blow) {
        .head => |gun| BOSS_HEAD * BOSS_HIDE.get(gun),
        .body => |gun| BOSS_HIDE.get(gun),
        .melee => BOSS_SWING,
    };
    assert(harm > 0);
    assert(harm < vitals.MAX_HP);
    return harm;
}

/// A hog's volumes lie in a row along its body, so unlike a person's they
/// turn with it.
fn appendVolumes(out: *[limits.MAX_HIT_CAPSULES]weapons.CapsuleTarget, count: *u32, hog: *const rulebook.Stance, id: u32, size: f32) void {
    assert(count.* + anatomy.VOLUME_COUNT <= out.len);
    assert(id < snapshot.PLAYER_ID_HOST);
    const ground = hog.position.z() + anatomy.GROUND_Z;
    for (anatomy.volumes(anatomy.dipOf(hog.pitch), size)) |volume| {
        out[count.*] = .{
            .centre = math.Vec3.init(
                hog.position.x() + volume.x * @cos(hog.yaw),
                hog.position.y() + volume.x * @sin(hog.yaw),
                ground + (volume.low + volume.high) * 0.5,
            ),
            .height = volume.high - volume.low,
            .radius = volume.radius,
            .id = id,
            .region = if (volume.head) .head else .body,
            .shape = .cylinder,
        };
        count.* += 1;
    }
}

// The hunt runs on the shared simulation, so its tests borrow that suite's rig.
const testing = std.testing;
const driver = @import("../sim/tick.zig");
const input_state = @import("../game/input_state.zig");
const stand = @import("../sim/tick_test.zig");

test "hunt: the host hits a hog along its whole length, whichever way it faces, and nothing beside it" {
    // Eight metres ahead, broadside or end on. Both sides of each end count:
    // a volume that did not turn with the hog would pass half of these.
    const Region = @TypeOf(@as(driver.SimState, undefined).host_last_hit_region);
    const right = std.math.pi / 2.0;
    const Case = struct { yaw: f32, aside: f32, height: f32, wanted: ?Region };
    for ([_]Case{
        .{ .yaw = right, .aside = 0.80, .height = 0.60, .wanted = .head },
        .{ .yaw = right, .aside = -0.80, .height = 0.60, .wanted = .body },
        .{ .yaw = -right, .aside = -0.80, .height = 0.60, .wanted = .head },
        .{ .yaw = -right, .aside = 0.80, .height = 0.60, .wanted = .body },
        .{ .yaw = right, .aside = 1.15, .height = 0.60, .wanted = null },
        .{ .yaw = right, .aside = -1.15, .height = 0.60, .wanted = null },
        .{ .yaw = right, .aside = 0, .height = 1.30, .wanted = null },
        .{ .yaw = std.math.pi, .aside = 0, .height = 0.60, .wanted = .head },
        .{ .yaw = std.math.pi, .aside = 0.5, .height = 0.60, .wanted = null },
        .{ .yaw = 0, .aside = 0, .height = 0.60, .wanted = .body },
    }) |case| {
        var rig = try stand.TestRig.init(testing.allocator);
        defer rig.deinit(testing.allocator);
        const pp = try stand.allocPeerPlayers(testing.allocator);
        defer testing.allocator.destroy(pp);
        var stub: stand.FireWithViewTickStub = .{ .target_slot = 999, .view_tick = 0, .fire_value = 0, .calls_total = 0 };
        driver.simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stand.fireWithViewTickLookupFn);
        rig.sim.rules = &rules;
        peers.peerActivate(pp, 0, math.Vec3.init(8, 0, 1), case.yaw);
        var cmd = input_state.zero_command;
        cmd.weapon = .sniper;
        for (0..32) |_| driver.tickOnce(&rig.sim, driver.TICK_PERIOD_S, &cmd);

        stand.aimLookAt(&rig.sim.player, math.Vec3.init(8, case.aside, case.height));
        cmd.fire = 1;
        driver.tickOnce(&rig.sim, driver.TICK_PERIOD_S, &cmd);
        try testing.expectEqual(1, rig.sim.weapon.shots_fired);
        try testing.expectEqual(@intFromBool(case.wanted != null), rig.sim.host_capsule_hits_landed);
        if (case.wanted) |region| try testing.expectEqual(region, rig.sim.host_last_hit_region);
        const left: u16 = if (case.wanted) |region| (if (region == .head) 0 else 35) else vitals.MAX_HP;
        try testing.expectEqual(left, rig.sim.health.hp[0]);
        if (left != 35) continue;
        // Its wound stays, long after a player's would have healed.
        cmd.fire = 0;
        for (0..2 * vitals.REGEN_DELAY_TICKS) |_| driver.tickOnce(&rig.sim, driver.TICK_PERIOD_S, &cmd);
        try testing.expectEqual(35, rig.sim.health.hp[0]);
    }
}

test "hunt: with aim help a near miss hits the hog and the tracer shows it, and nothing else changes" {
    // A hog broadside at 8 m, whose snout ends 0.99 m to the side. The help is
    // 0.02 radians, so it reaches 16 cm there.
    const Case = struct { aside: f32, help: f32, hits: u32 };
    for ([_]Case{
        .{ .aside = 1.07, .help = 0, .hits = 0 },
        .{ .aside = 1.07, .help = 0.02, .hits = 1 },
        .{ .aside = -1.05, .help = 0.02, .hits = 1 },
        .{ .aside = 1.25, .help = 0.02, .hits = 0 },
        .{ .aside = 0.80, .help = 0.02, .hits = 1 },
    }) |case| {
        var rig = try stand.TestRig.init(testing.allocator);
        defer rig.deinit(testing.allocator);
        const pp = try stand.allocPeerPlayers(testing.allocator);
        defer testing.allocator.destroy(pp);
        var stub: stand.FireWithViewTickStub = .{ .target_slot = 999, .view_tick = 0, .fire_value = 0, .calls_total = 0 };
        driver.simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stand.fireWithViewTickLookupFn);
        rig.sim.rules = &rules;
        rig.sim.host_aim_help_rad = case.help;
        peers.peerActivate(pp, 0, math.Vec3.init(8, 0, 1), std.math.pi / 2.0);
        var cmd = input_state.zero_command;
        for (0..32) |_| driver.tickOnce(&rig.sim, driver.TICK_PERIOD_S, &cmd);
        stand.aimLookAt(&rig.sim.player, math.Vec3.init(8, case.aside, 0.60));
        const yaw = rig.sim.player.yaw;
        cmd.fire = 1;
        driver.tickOnce(&rig.sim, driver.TICK_PERIOD_S, &cmd);
        try testing.expectEqual(1, rig.sim.weapon.shots_fired);
        try testing.expectEqual(case.hits, rig.sim.host_capsule_hits_landed);
        // The view stays where the player looks. Only the shot bends.
        try testing.expectEqual(yaw, rig.sim.player.yaw);
        const end = rig.tracer_ring.tracers[0].end;
        if (case.hits == 1) try testing.expect(@abs(end.y()) < 1.0 and end.x() < 9);
        // Straight on, to the wall behind it.
        if (case.hits == 0) try testing.expect(end.x() > 9);
        // A shot that hits anyway goes where it was aimed.
        if (case.aside == 0.80) try testing.expectApproxEqAbs(@tan(yaw), end.y() / end.x(), 1e-3);
    }
}

test "hunt: a hog of any size dies of one round to the head or two to the body, whatever the gun and however it moves" {
    // Broadside, eight metres ahead, so the head is on one side of the middle
    // and the rump on the other. Against a player the head shot would not kill
    // and the body would take fifteen.
    const Case = struct { gun: snapshot.WeaponKind = .rifle, slot: u32 = 0, pitch: f32 = 0, aside: f32, rounds: u32 };
    for ([_]Case{
        .{ .aside = 0.80, .rounds = 1 },
        .{ .aside = -0.80, .rounds = 2 },
        .{ .gun = .pistol, .aside = 0.80, .rounds = 1 },
        .{ .gun = .pistol, .aside = -0.80, .rounds = 2 },
        .{ .gun = .sniper, .aside = 0.80, .rounds = 1 },
        .{ .gun = .sniper, .aside = -0.80, .rounds = 2 },
        // The smallest and the largest.
        .{ .slot = 1, .aside = -0.60, .rounds = 2 },
        .{ .slot = 7, .aside = -0.80, .rounds = 2 },
        // About to charge, with its head down.
        .{ .pitch = anatomy.BRACED_PITCH, .aside = 0.70, .rounds = 1 },
    }) |case| {
        var rig = try stand.TestRig.init(testing.allocator);
        defer rig.deinit(testing.allocator);
        const pp = try stand.allocPeerPlayers(testing.allocator);
        defer testing.allocator.destroy(pp);
        var stub: stand.FireWithViewTickStub = .{ .target_slot = 999, .view_tick = 0, .fire_value = 0, .calls_total = 0 };
        driver.simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stand.fireWithViewTickLookupFn);
        rig.sim.rules = &rules;
        peers.peerActivate(pp, case.slot, math.Vec3.init(8, 0, 1), std.math.pi / 2.0);
        pp.players[case.slot].pitch = case.pitch;
        var cmd = input_state.zero_command;
        cmd.weapon = case.gun;
        for (0..32) |_| driver.tickOnce(&rig.sim, driver.TICK_PERIOD_S, &cmd);

        for (0..3 * limits.SIM_HZ) |index| {
            // Eight taps a second.
            cmd.fire = if (index % 16 < 8) 1 else 0;
            if (rig.sim.health.hp[case.slot] == 0) break;
            stand.aimLookAt(&rig.sim.player, math.Vec3.init(8, case.aside, 0.60));
            driver.tickOnce(&rig.sim, driver.TICK_PERIOD_S, &cmd);
        }
        try testing.expectEqual(0, rig.sim.health.hp[case.slot]);
        try testing.expectEqual(case.rounds, rig.sim.host_capsule_hits_landed);
    }
}

test "hunt: the boss takes many rounds, far fewer to the head, the hogs beside it are as weak as ever, and a zombie wants its head shot" {
    const Case = struct { gun: snapshot.WeaponKind, slot: u32 = anatomy.BOSS, aside: f32, height: f32 = 0.95, rounds: u32, rules: *const rulebook.Rules = &boss_rules };
    for ([_]Case{
        .{ .gun = .sniper, .aside = 1.17, .rounds = 5 },
        .{ .gun = .sniper, .aside = -0.80, .rounds = 15 },
        .{ .gun = .pistol, .aside = 1.17, .rounds = 20 },
        .{ .gun = .rifle, .aside = 1.17, .rounds = 39 },
        .{ .gun = .rifle, .aside = -0.80, .rounds = 115 },
        .{ .gun = .rifle, .slot = 7, .aside = -0.80, .height = 0.60, .rounds = 2 },
        .{ .gun = .rifle, .slot = 7, .aside = -0.80, .height = 0.60, .rounds = 6, .rules = &undead_rules },
        .{ .gun = .pistol, .slot = 7, .aside = -0.80, .height = 0.60, .rounds = 4, .rules = &undead_rules },
        .{ .gun = .sniper, .slot = 7, .aside = -0.80, .height = 0.60, .rounds = 2, .rules = &undead_rules },
        .{ .gun = .rifle, .slot = 6, .aside = 0.75, .height = 0.60, .rounds = 1, .rules = &undead_rules },
    }) |case| {
        var rig = try stand.TestRig.init(testing.allocator);
        defer rig.deinit(testing.allocator);
        const pp = try stand.allocPeerPlayers(testing.allocator);
        defer testing.allocator.destroy(pp);
        var stub: stand.FireWithViewTickStub = .{ .target_slot = 999, .view_tick = 0, .fire_value = 0, .calls_total = 0 };
        driver.simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stand.fireWithViewTickLookupFn);
        rig.sim.rules = case.rules;
        peers.peerActivate(pp, case.slot, math.Vec3.init(8, 0, 1), std.math.pi / 2.0);
        var cmd = input_state.zero_command;
        cmd.weapon = case.gun;
        for (0..32) |_| driver.tickOnce(&rig.sim, driver.TICK_PERIOD_S, &cmd);
        cmd.fire = 1;
        for (0..40 * limits.SIM_HZ) |_| {
            if (rig.sim.health.hp[case.slot] == 0) break;
            stand.aimLookAt(&rig.sim.player, math.Vec3.init(8, case.aside, case.height));
            driver.tickOnce(&rig.sim, driver.TICK_PERIOD_S, &cmd);
        }
        try testing.expectEqual(0, rig.sim.health.hp[case.slot]);
        try testing.expectEqual(case.rounds, rig.sim.host_capsule_hits_landed);
    }
}

test "hunt: a hog can be hit as far as it reaches, whatever its size" {
    // The usual hog reaches 0.99 m forward and 1.10 m up. The others are
    // measured against that, with their feet on the same ground.
    const Case = struct { slot: u32, size: f32, rules: *const rulebook.Rules = &rules };
    for ([_]Case{ .{ .slot = 1, .size = 0.75 }, .{ .slot = 0, .size = 1 }, .{ .slot = 7, .size = 1.25 }, .{ .slot = 0, .size = 1.6, .rules = &boss_rules }, .{ .slot = 7, .size = 1.25, .rules = &boss_rules } }) |hog| {
        const stance: rulebook.Stance = .{ .position = math.Vec3.init(8, 0, -anatomy.GROUND_Z), .velocity = math.Vec3.zero, .yaw = std.math.pi / 2.0, .pitch = 0 };
        var volumes: [limits.MAX_HIT_CAPSULES]weapons.CapsuleTarget = undefined;
        var count: u32 = 0;
        hog.rules.appendVolumes.?(&volumes, &count, &stance, hog.slot);
        try testing.expectEqual(hog.size, hog.rules.sizeOf.?(hog.slot));
        var front: f32 = 0;
        var top: f32 = 0;
        for (volumes[0..count]) |*volume| {
            front = @max(front, volume.centre.y() + volume.radius);
            top = @max(top, volume.centre.z() + volume.height / 2);
            // Nothing sinks into the ground or floats when it grows.
            try testing.expect(volume.centre.z() - volume.height / 2 >= -1e-4);
        }
        try testing.expectApproxEqAbs(0.99 * hog.size, front, 0.02);
        try testing.expectApproxEqAbs(1.10 * hog.size, top, 0.02);
    }
}

test "hunt: each gun keeps its rounds while the other is out, and a change takes a moment" {
    var rig = try stand.TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    rig.sim.rules = &rules;
    var cmd = input_state.zero_command;
    for (0..32) |_| driver.tickOnce(&rig.sim, driver.TICK_PERIOD_S, &cmd);
    // One shot, let go, then change with the trigger down again.
    cmd.fire = 1;
    for (0..4) |_| driver.tickOnce(&rig.sim, driver.TICK_PERIOD_S, &cmd);
    cmd.fire = 0;
    for (0..64) |_| driver.tickOnce(&rig.sim, driver.TICK_PERIOD_S, &cmd);
    try testing.expectEqual(35, rig.sim.weapon.rounds);
    cmd.weapon = .sniper;
    cmd.fire = 1;
    for (0..24) |_| driver.tickOnce(&rig.sim, driver.TICK_PERIOD_S, &cmd);
    try testing.expectEqual(4, rig.sim.weapon.rounds);
    for (0..16) |_| driver.tickOnce(&rig.sim, driver.TICK_PERIOD_S, &cmd);
    try testing.expectEqual(3, rig.sim.weapon.rounds);
    cmd.fire = 0;
    cmd.weapon = .rifle;
    driver.tickOnce(&rig.sim, driver.TICK_PERIOD_S, &cmd);
    try testing.expectEqual(35, rig.sim.weapon.rounds);
    cmd.weapon = .sniper;
    driver.tickOnce(&rig.sim, driver.TICK_PERIOD_S, &cmd);
    try testing.expectEqual(3, rig.sim.weapon.rounds);
    // A third gun, chosen in the settings, mixes up neither of the others.
    for ([_]snapshot.WeaponKind{ .pistol, .rifle, .sniper }, [_]u8{ 12, 35, 3 }) |kind, rounds| {
        cmd.weapon = kind;
        driver.tickOnce(&rig.sim, driver.TICK_PERIOD_S, &cmd);
        try testing.expectEqual(rounds, rig.sim.weapon.rounds);
    }
}

test "hunt: the rifle fires for as long as the trigger is held, a tap fires once, and the sniper is no faster" {
    // A second at 10 ticks a round is 13 rounds, the first of them at once. A
    // rifle that fires bursts would get through 9. After its 36 rounds it falls
    // silent for the 192 ticks of a reload, and then goes on by itself.
    const Pull = struct { gun: snapshot.WeaponKind = .rifle, down: u32, up: u32 = 8, times: u32 = 1, shots: u32 };
    for ([_]Pull{
        .{ .down = 1, .shots = 1 },
        .{ .down = 4, .up = 12, .times = 8, .shots = 8 },
        .{ .down = limits.SIM_HZ, .shots = 13 },
        .{ .down = 36 * 10 + 150, .shots = 36 },
        .{ .down = 36 * 10 + 250, .shots = 43 },
        .{ .gun = .sniper, .down = limits.SIM_HZ, .shots = 1 },
        // 22 ticks a round, so 6 in a second, and 12 to a magazine.
        .{ .gun = .pistol, .down = 1, .shots = 1 },
        .{ .gun = .pistol, .down = limits.SIM_HZ, .shots = 6 },
        .{ .gun = .pistol, .down = 12 * 22 + 150, .shots = 12 },
    }) |pull| {
        var rig = try stand.TestRig.init(testing.allocator);
        defer rig.deinit(testing.allocator);
        rig.sim.rules = &rules;
        var cmd = input_state.zero_command;
        cmd.weapon = pull.gun;
        for (0..32) |_| driver.tickOnce(&rig.sim, driver.TICK_PERIOD_S, &cmd);
        for (0..pull.times) |_| {
            cmd.fire = 1;
            for (0..pull.down) |_| driver.tickOnce(&rig.sim, driver.TICK_PERIOD_S, &cmd);
            cmd.fire = 0;
            for (0..pull.up) |_| driver.tickOnce(&rig.sim, driver.TICK_PERIOD_S, &cmd);
        }
        try testing.expectEqual(pull.shots, rig.sim.weapon.shots_fired);
    }
}

test "hunt: the grenade key throws nothing" {
    var rig = try stand.TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    rig.sim.rules = &rules;
    var cmd = input_state.zero_command;
    for (0..32) |_| driver.tickOnce(&rig.sim, driver.TICK_PERIOD_S, &cmd);
    cmd.grenade = 1;
    for (0..32) |_| driver.tickOnce(&rig.sim, driver.TICK_PERIOD_S, &cmd);
    try testing.expectEqual(0, rig.sim.grenades.throws.total);
    // The same key in a match between people, so the rig can throw at all.
    rig.sim.rules = &.{};
    for (0..32) |_| driver.tickOnce(&rig.sim, driver.TICK_PERIOD_S, &cmd);
    try testing.expect(rig.sim.grenades.throws.total > 0);
}

/// Every peer holds the melee button.
fn alwaysSwing(_: *anyopaque, _: u32, _: u64) ?input_state.FrameCommand {
    var cmd = input_state.zero_command;
    cmd.melee = 1;
    return cmd;
}

test "hunt: hunters can shoot one another, which costs a kill, but aim help never bends a shot onto a friend" {
    // A guest stands 6 m ahead, where a hog would die of one round to the head
    // and two to the body. His shield takes it instead, like a player's. The
    // near miss is one that aim help turns into a hit on a hog.
    const Case = struct { aside: f32 = 0, height: f32, help: f32 = 0, shots: u32 = 1, left: u16, deaths: u16 = 0 };
    const one = vitals.MAX_HP - vitals.DAMAGE_PER_HIT;
    for ([_]Case{
        .{ .height = 1.0, .left = one },
        .{ .height = 1.65, .left = one },
        .{ .height = 1.0, .shots = 15, .left = 0, .deaths = 1 },
        .{ .aside = pawn.BODY_RADIUS_M + 0.02, .height = 1.0, .help = 0.02, .left = vitals.MAX_HP },
        .{ .height = 1.0, .help = 0.02, .left = one },
    }) |case| {
        var rig = try stand.TestRig.init(testing.allocator);
        defer rig.deinit(testing.allocator);
        const pp = try stand.allocPeerPlayers(testing.allocator);
        defer testing.allocator.destroy(pp);
        var stub: stand.FireWithViewTickStub = .{ .target_slot = 999, .view_tick = 0, .fire_value = 0, .calls_total = 0 };
        driver.simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stand.fireWithViewTickLookupFn);
        rig.sim.rules = &rules;
        rig.sim.host_aim_help_rad = case.help;
        rig.sim.match.frags[vitals.HOST_INDEX] = 3;
        const guest = limits.MAX_HOGS;
        peers.peerActivate(pp, guest, math.Vec3.init(6, 0, 1), 0);
        var cmd = input_state.zero_command;
        for (0..32) |_| driver.tickOnce(&rig.sim, driver.TICK_PERIOD_S, &cmd);
        stand.aimLookAt(&rig.sim.player, math.Vec3.init(6, case.aside, case.height));
        cmd.fire = 1;
        while (rig.sim.weapon.shots_fired < case.shots) driver.tickOnce(&rig.sim, driver.TICK_PERIOD_S, &cmd);
        try testing.expectEqual(case.left, rig.sim.health.hp[guest]);
        try testing.expectEqual(case.deaths, rig.sim.match.deaths[guest]);
        try testing.expectEqual(3 - case.deaths, rig.sim.match.frags[vitals.HOST_INDEX]);
    }
}

test "hunt: hogs that charge side by side gore the hunter and not one another" {
    // One hog right in front of the other, both facing the hunter. In a match
    // the rear one would hit the one ahead of it.
    var rig = try stand.TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    const pp = try stand.allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);
    driver.simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&rig.sim), alwaysSwing);
    rig.sim.rules = &rules;
    const host = rig.sim.player.position;
    peers.peerActivate(pp, 0, host.add(math.Vec3.init(1.2, 0, 0)), std.math.pi);
    peers.peerActivate(pp, 1, host.add(math.Vec3.init(2.4, 0, 0)), std.math.pi);
    const cmd = input_state.zero_command;
    // One bite each leaves him most of his health, and a few seconds do not.
    for (0..limits.SIM_HZ / 2) |_| driver.tickOnce(&rig.sim, driver.TICK_PERIOD_S, &cmd);
    try testing.expect(rig.sim.health.hp[vitals.HOST_INDEX] < vitals.MAX_HP);
    try testing.expect(rig.sim.health.hp[vitals.HOST_INDEX] >= vitals.MAX_HP - 2 * DAMAGE_PER_GORE);
    for (0..7 * limits.SIM_HZ) |_| {
        if (rig.sim.health.hp[vitals.HOST_INDEX] == 0) break;
        driver.tickOnce(&rig.sim, driver.TICK_PERIOD_S, &cmd);
    }
    try testing.expectEqual(0, rig.sim.health.hp[vitals.HOST_INDEX]);
    try testing.expectEqual(vitals.MAX_HP, rig.sim.health.hp[0]);
    try testing.expectEqual(vitals.MAX_HP, rig.sim.health.hp[1]);
}

test "hunt: a hog stops at another hog's length, and comes right up to the hunter" {
    // Both runs start 4 m short of whoever is in the way.
    const Runner = struct {
        fn lookup(context: *anyopaque, slot: u32, _: u64) ?input_state.FrameCommand {
            const runner: *const u32 = @ptrCast(@alignCast(context));
            var command = input_state.zero_command;
            if (slot == runner.*) command.move_forward = 1;
            return command;
        }
    };
    for ([_]bool{ true, false }) |hog_ahead| {
        var rig = try stand.TestRig.init(testing.allocator);
        defer rig.deinit(testing.allocator);
        const pp = try stand.allocPeerPlayers(testing.allocator);
        defer testing.allocator.destroy(pp);
        var runner: u32 = 0;
        driver.simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&runner), Runner.lookup);
        rig.sim.rules = &rules;
        const ahead = if (hog_ahead) math.Vec3.init(8, 0, 1) else rig.sim.player.position;
        peers.peerActivate(pp, 0, ahead.add(math.Vec3.init(4, 0, 0)), std.math.pi);
        if (hog_ahead) peers.peerActivate(pp, 1, ahead, 0);
        for (0..2 * limits.SIM_HZ) |_| driver.tickOnce(&rig.sim, driver.TICK_PERIOD_S, &input_state.zero_command);
        const other = if (hog_ahead) pp.players[1].position else rig.sim.player.position;
        const gap = pp.players[0].position.sub(other);
        try testing.expectApproxEqAbs(if (hog_ahead) anatomy.TOUCH_M else 2 * pawn.PLAYER_RADIUS, @sqrt(gap.x() * gap.x() + gap.y() * gap.y()), 0.02);
    }
}
