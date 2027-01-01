//! What the herd does on a field, moved by the real player code. The herd's own
//! file is long enough without this.

const std = @import("std");

const farms = @import("farm.zig");
const herds = @import("herd.zig");
const anatomy = @import("hog.zig");
const hog_field = @import("hog_field.zig");
const memories = @import("memory.zig");
const plans = @import("plan.zig");

const accel = @import("../core/bvh.zig");
const math = @import("../core/math.zig");
const match = @import("../game/match.zig");
const pawn = @import("../game/player.zig");
const map_bake = @import("../geom/bake.zig");
const geom = @import("../geom/comptime.zig");
const limits = @import("../limits.zig");
const vitals = @import("../sim/health.zig");
const peers = @import("../sim/peer_players.zig");
const bodies = @import("../sim/systems/bodies.zig");
const melee = @import("../sim/systems/melee.zig");
const weapons = @import("../sim/weapons.zig");

const HZ = limits.SIM_HZ;
const testing = std.testing;
const DUSK: f32 = 0;

/// The field, a hunter on the stand, and hogs moved by the real player code.
const Meadow = struct {
    level: hog_field.Level,
    pool: map_bake.MapPool,
    bvh: accel.Bvh,
    peer_players: peers.PeerPlayers,
    health: vitals.HealthState,
    hunter: pawn.Player,
    weapon: weapons.Weapon,
    match: match.MatchState,
    farm: farms.Farm,
    memory: memories.Memory,
    herd: herds.Herd,
    has_boss: bool,
    undead: bool,
    tick: u32,

    fn init(count: u32, seed: u64) !*Meadow {
        return initOn(&plans.harvest(), count, seed);
    }

    fn initOn(plan: *const plans.Plan, count: u32, seed: u64) !*Meadow {
        const self = try testing.allocator.create(Meadow);
        errdefer testing.allocator.destroy(self);
        self.level.initInPlace(plan);
        const map = try map_bake.bake(&self.pool, &self.level.desc);
        geom.buildTree(&self.bvh, map);
        peers.peerPlayersInitInPlace(&self.peer_players);
        vitals.healthInitInPlace(&self.health);
        weapons.initInPlace(&self.weapon);
        pawn.initInPlace(&self.hunter, map.spawns[0], std.math.pi / 2.0);
        for (0..count) |slot| peers.peerActivate(&self.peer_players, @intCast(slot), map.spawns[1 + slot % (map.spawns.len - 1)], 0);
        self.match.initInPlace(match.NO_FRAG_LIMIT, 0);
        self.farm.initInPlace();
        self.memory = .{};
        self.has_boss = false;
        self.undead = false;
        self.herd.initInPlace(&.{ .match = &self.match, .farm = &self.farm, .memory = &self.memory, .night = &DUSK, .has_boss = &self.has_boss, .undead = &self.undead, .counsel = null, .peer_players = &self.peer_players, .health = &self.health, .host = .{ .player = &self.hunter, .weapon = &self.weapon }, .bvh = &self.bvh, .plan = &self.level.plan, .count = count, .seed = seed });
        self.tick = 0;
        return self;
    }

    fn step(self: *Meadow) void {
        for (0..self.herd.options.count) |slot| {
            const command = herds.lookup(&self.herd, @intCast(slot), self.tick).?;
            const hog = &self.peer_players.players[slot];
            const before = hog.position;
            pawn.update(hog, &command, 1.0 / @as(f32, HZ), &self.bvh);
            // As in a match, nobody walks through anybody.
            var others: [limits.MAX_HOGS + 1]bodies.Body = undefined;
            others[0] = .{ .position = self.hunter.position };
            var count: u32 = 1;
            if (self.peer_players.state[FRIEND] == .active) {
                others[1] = .{ .position = self.peer_players.players[FRIEND].position };
                count = 2;
            }
            for (self.peer_players.players[0..self.herd.options.count], 0..) |*other, index| {
                if (index == slot) continue;
                others[count] = .{ .position = other.position, .touch_m = anatomy.TOUCH_M };
                count += 1;
            }
            bodies.block(hog, before, others[0..count], &self.bvh);
        }
        self.tick += 1;
    }

    /// The first slot that a server gives to a person.
    const FRIEND = limits.MAX_HOGS;

    /// Let a second hunter join at `position`.
    fn join(self: *Meadow, position: math.Vec3) *pawn.Player {
        peers.peerActivate(&self.peer_players, FRIEND, position, std.math.pi / 2.0);
        return &self.peer_players.players[FRIEND];
    }
};

test "hog: of two hunters it turns on the one who walks up to it, and runs from the shots of either" {
    // One stays on the stand, and the other is on foot near the first hog.
    const meadow = try Meadow.init(1, 5);
    defer testing.allocator.destroy(meadow);
    const herd = &meadow.herd;
    const hog = &herd.hogs[0];
    const player = &meadow.peer_players.players[0];
    const friend = meadow.join(hog_field.STAND.add(math.Vec3.init(1, 0, 0)));
    for (0..HZ) |_| meadow.step();
    try testing.expectEqual(.graze, hog.mood);

    // A shot past it by the one who joined.
    const way = player.position.add(math.Vec3.init(2, 0, 0)).sub(pawn.eyePosition(friend));
    friend.yaw = std.math.atan2(way.y(), way.x());
    friend.pitch = std.math.atan2(way.z(), @sqrt(way.x() * way.x() + way.y() * way.y()));
    meadow.peer_players.weapons[Meadow.FRIEND].shots_fired += 1;
    meadow.step();
    try testing.expectEqual(.bolt, hog.mood);

    herds.settle(hog, player.position, herd.tick);
    friend.position = player.position.add(math.Vec3.init(herds.FIGHT_M - 1, 0, 0));
    for (0..herds.WARN_TICKS) |_| meadow.step();
    try testing.expectEqual(.fight, hog.mood);
    try testing.expect(@abs(std.math.wrap(herds.headingTo(player.position, friend.position) - player.yaw, std.math.pi)) < 0.1);
    for (0..8 * HZ) |_| {
        meadow.step();
        if (melee.reaches(player, friend, &meadow.bvh) != null) break;
    } else return error.TestUnexpectedResult;

    // With that one down it leaves the other, who is out of its reach, alone.
    meadow.health.hp[Meadow.FRIEND] = 0;
    meadow.step();
    try testing.expect(hog.mood != .fight);
}

test "hog: a wound from a quiet gun far off does not turn it on the hunter, a loud one does" {
    for ([_]bool{ true, false }) |quiet| {
        const meadow = try Meadow.init(1, 5);
        defer testing.allocator.destroy(meadow);
        const hog = &meadow.herd.hogs[0];
        const player = &meadow.peer_players.players[0];
        meadow.weapon.suppressed = quiet;
        for (0..HZ) |_| meadow.step();
        // On foot, too far off to be noticed and near enough for revenge.
        meadow.hunter.position = player.position.add(math.Vec3.init(0, -0.5 * (herds.FIGHT_M + herds.FIGHT_JOIN_M), 0));
        meadow.step();
        try testing.expectEqual(.graze, hog.mood);
        meadow.health.hp[0] -= 60;
        meadow.health.last_attacker[0] = vitals.HOST_INDEX;
        meadow.step();
        try testing.expectEqual(@as(herds.Mood, if (quiet) .bolt else .fight), hog.mood);
    }
}

test "hog: loud shots drive hogs to the quiet hunter, from whichever side they come" {
    // Both hunters are equally far from the hogs, one to the west and one to
    // the east. Whoever shoots loud has them run to the other.
    for ([_]f32{ -1, 1 }) |side| {
        var toward: u32 = 0;
        for (0..12) |seed| {
            const meadow = try Meadow.init(1, seed);
            defer testing.allocator.destroy(meadow);
            const player = &meadow.peer_players.players[0];
            player.position = math.Vec3.init(0, 40, player.position.z());
            const loud = meadow.join(player.position.add(math.Vec3.init(25 * side, 0, 0)));
            meadow.hunter.position = player.position.add(math.Vec3.init(-25 * side, 0, 0));
            meadow.weapon.suppressed = true;
            for (0..4) |_| meadow.step();
            try testing.expectEqual(1, meadow.herd.hogs[0].prey);
            const way = player.position.add(math.Vec3.init(0, 2, 0)).sub(pawn.eyePosition(loud));
            loud.yaw = std.math.atan2(way.y(), way.x());
            loud.pitch = std.math.atan2(way.z(), herds.flatDistance(way, math.Vec3.zero));
            meadow.peer_players.weapons[Meadow.FRIEND].shots_fired += 1;
            const from = player.position.x();
            meadow.step();
            try testing.expectEqual(.bolt, meadow.herd.hogs[0].mood);
            for (0..2 * HZ) |_| meadow.step();
            toward += @intFromBool((player.position.x() - from) * side < 0);
        }
        try testing.expect(toward >= 11);
    }
}

test "hog: a charge splits up between two hunters, and goes on to the other when one is down" {
    const meadow = try Meadow.init(5, 11);
    defer testing.allocator.destroy(meadow);
    const herd = &meadow.herd;
    meadow.hunter.position = hog_field.STAND.add(math.Vec3.init(-0.5, 0, 0));
    const friend = meadow.join(hog_field.STAND.add(math.Vec3.init(0.5, 0, 0)));
    for (0..HZ) |_| meadow.step();
    meadow.hunter.pitch = 1.2;
    meadow.weapon.shots_fired += 1;
    meadow.memory.levels = 3;
    herd.leader.last = .raid;
    for (0..90 * HZ) |_| {
        meadow.step();
        if (herd.leader.order.kind == .charge) break;
    } else return error.TestUnexpectedResult;
    var sent: [2]u32 = @splat(0);
    for (herd.hogs[0..5]) |*hog| {
        if (hog.mood == .charge) sent[hog.prey] += 1;
    }
    try testing.expect(sent[0] > 0);
    try testing.expect(sent[1] > 0);

    meadow.health.hp[vitals.HOST_INDEX] = 0;
    var gored = false;
    for (0..25 * HZ) |_| {
        meadow.step();
        // One who still guards the farm keeps the herd from plundering it.
        if (herd.leader.order.kind != .charge) break;
        for (herd.hogs[0..5], meadow.peer_players.players[0..5]) |*hog, *player| {
            if (hog.mood != .charge) continue;
            try testing.expectEqual(1, hog.prey);
            gored = gored or melee.reaches(player, friend, &meadow.bvh) != null;
        }
    }
    try testing.expect(gored);
}

test "hog: left alone it grazes and wanders, on the field and never stuck" {
    // Three minutes of a full herd. Each must do both, stay on the ground
    // inside the hedge, and cover ground, or the hunter sees statues.
    const meadow = try Meadow.init(limits.MAX_HOGS, 7);
    defer testing.allocator.destroy(meadow);
    var grazed: [limits.MAX_HOGS]u32 = @splat(0);
    var walked: [limits.MAX_HOGS]f32 = @splat(0);
    for (0..180 * HZ) |_| {
        var before: [limits.MAX_HOGS]math.Vec3 = undefined;
        for (&before, meadow.peer_players.players[0..limits.MAX_HOGS]) |*place, *player| place.* = player.position;
        meadow.step();
        for (meadow.peer_players.players[0..limits.MAX_HOGS], &before, &grazed, &walked) |*player, place, *eating, *way| {
            eating.* += @intFromBool(anatomy.dipOf(player.pitch) > 0.9 * anatomy.DIP_MAX);
            way.* += herds.flatDistance(place, player.position);
            try testing.expect(@abs(player.position.x()) < 48.4);
            try testing.expect(player.position.y() > -12.4 and player.position.y() < 72.4);
            // Neither on a bale nor under the ground.
            try testing.expect(player.position.z() < 1.3 and player.position.z() > 0.5);
        }
    }
    for (grazed, walked) |eating, way| {
        try testing.expect(eating > 30 * HZ);
        try testing.expect(way > 25);
    }
}

test "hog: an ambush lies in the wheat until the hunter comes by, then goes for him" {
    for (0..12) |seed| {
        const meadow = try Meadow.initOn(&plans.forSite(.farm, .ambush, seed), 3, seed);
        defer testing.allocator.destroy(meadow);
        // However long he takes to set out.
        for (0..60 * HZ) |_| meadow.step();
        for (meadow.herd.hogs[0..3], 0..) |*hog, index| {
            const lair = meadow.level.plan.entry(index);
            try testing.expect(herds.flatDistance(hog.position, math.Vec3.init(lair.x, lair.y, 0)) < 1);
            try testing.expect(@abs(hog.position.x() - plans.trackX(hog.position.y())) < 8);
        }
        const first = &meadow.herd.hogs[0];
        meadow.hunter.position = math.Vec3.init(plans.trackX(first.position.y() - 8), first.position.y() - 8, first.position.z());
        for (0..HZ) |_| meadow.step();
        try testing.expectEqual(.fight, first.mood);
    }
}

test "hog: a shot close by or a wound makes it bolt, a shot far off does not" {
    const meadow = try Meadow.init(1, 3);
    defer testing.allocator.destroy(meadow);
    const hog = &meadow.herd.hogs[0];
    const player = &meadow.peer_players.players[0];
    for (0..HZ) |_| meadow.step();
    try testing.expectEqual(.graze, hog.mood);

    // Due west along the south hedge, a lane away from the hog.
    meadow.hunter.yaw = std.math.pi;
    meadow.weapon.shots_fired += 1;
    meadow.step();
    try testing.expectEqual(.graze, hog.mood);

    const start = player.position;
    const way = start.add(math.Vec3.init(2, 0, 0)).sub(pawn.eyePosition(&meadow.hunter));
    meadow.hunter.yaw = std.math.atan2(way.y(), way.x());
    meadow.hunter.pitch = std.math.atan2(way.z(), @sqrt(way.x() * way.x() + way.y() * way.y()));
    // Two metres off, it does not hear a gun with a suppressor, nor does the
    // herd.
    const heard = meadow.herd.shot_at;
    meadow.weapon.suppressed = true;
    meadow.weapon.shots_fired += 1;
    meadow.step();
    try testing.expectEqual(.graze, hog.mood);
    try testing.expectEqual(heard, meadow.herd.shot_at);
    meadow.weapon.suppressed = false;
    meadow.weapon.shots_fired += 1;
    meadow.step();
    try testing.expectEqual(.bolt, hog.mood);
    try testing.expect(meadow.herd.shot_at.? > heard.?);
    for (0..2 * HZ) |_| meadow.step();
    // At a player's run, less the turn it had to make first.
    try testing.expect(herds.flatDistance(start, player.position) > 7);

    herds.settle(hog, player.position, meadow.herd.tick);
    meadow.health.hp[0] -= 10;
    meadow.step();
    try testing.expectEqual(.bolt, hog.mood);
    // Half as fast as before, once it has turned.
    for (0..HZ) |_| meadow.step();
    const limps = player.position;
    for (0..HZ) |_| meadow.step();
    try testing.expectApproxEqAbs(0.5 * pawn.WALK_SPEED_M_S, herds.flatDistance(limps, player.position), 0.3);
}

test "hog: one that the hunter walks up to turns on him, wounded or not, and never more than three do" {
    const meadow = try Meadow.init(limits.MAX_HOGS, 5);
    defer testing.allocator.destroy(meadow);
    for (0..HZ) |_| meadow.step();
    const herd = &meadow.herd;
    const players = meadow.peer_players.players[0..limits.MAX_HOGS];
    // On the stand, as near as the closest hog may be, he is left alone.
    for (&herd.hogs) |*hog| try testing.expect(hog.mood != .fight);

    // On foot, on the side of it where the lane goes on.
    const first = players[0].position;
    meadow.hunter.position = first.add(math.Vec3.init(herds.FIGHT_M - 1, 0, 0));
    meadow.step();
    try testing.expectEqual(.fight, herd.hogs[0].mood);
    // It squeals once and stays where it is with its head down, facing him.
    const squeal = herd.hogs[herd.nextSqueal().?].position;
    try testing.expect(herds.flatDistance(first, squeal) < 0.1);
    for (0..herds.WARN_TICKS - 2) |_| meadow.step();
    try testing.expect(herds.flatDistance(squeal, players[0].position) < 0.3);
    try testing.expect(players[0].pitch < -anatomy.DIP_MAX);
    try testing.expect(@abs(std.math.wrap(herds.headingTo(players[0].position, meadow.hunter.position) - players[0].yaw, std.math.pi)) < 0.1);
    for (0..HZ / 2) |_| meadow.step();
    try testing.expect(herds.flatDistance(squeal, players[0].position) > 1);
    // A hit does not turn it around.
    meadow.health.hp[0] -= 24;
    meadow.weapon.shots_fired += 1;
    var gored = false;
    for (0..8 * HZ) |_| {
        meadow.step();
        var fighters: u32 = 0;
        for (&herd.hogs) |*hog| fighters += @intFromBool(hog.mood == .fight);
        try testing.expect(fighters <= herds.CHARGERS_MAX);
        gored = gored or melee.reaches(&players[0], &meadow.hunter, &meadow.bvh) != null;
    }
    try testing.expect(gored);

    // Out of its reach again, he is let go.
    meadow.hunter.position = meadow.level.desc.spawns[0];
    meadow.step();
    for (&herd.hogs) |*hog| try testing.expect(hog.mood != .fight);
}

test "hog: a herd that has learned hides every hog from the stand, then charges up it and gores" {
    // The hunter shoots into the air and stands still. After three losses the
    // herd has to gather, unseen, and reach him by the ramp.
    const meadow = try Meadow.init(5, 11);
    defer testing.allocator.destroy(meadow);
    for (0..HZ) |_| meadow.step();
    const herd = &meadow.herd;
    meadow.hunter.pitch = 1.2;
    meadow.weapon.shots_fired += 1;
    meadow.memory.levels = 3;
    herd.leader.last = .raid;
    var charged = false;
    var gored = false;
    for (0..90 * HZ) |_| {
        const before = herd.leader.order.kind;
        meadow.step();
        if (herd.leader.order.kind == .charge and before != .charge) {
            charged = true;
            // Every one that comes says so, and nobody else.
            var chargers: u32 = 0;
            for (herd.hogs[0..5]) |*hog| chargers += @intFromBool(hog.mood == .charge);
            for (0..chargers) |_| try testing.expect(herd.nextSqueal() != null);
            try testing.expectEqual(null, herd.nextSqueal());
            const eye = pawn.eyePosition(&meadow.hunter);
            for (herd.hogs[0..5], meadow.peer_players.players[0..5]) |*hog, *player| {
                if (hog.mood != .charge) continue;
                // Its middle and its ears.
                for ([_]f32{ 0.5, 0.85 }) |height| {
                    const way = math.Vec3.init(player.position.x(), player.position.y(), height).sub(eye);
                    try testing.expect(accel.traceRay(&meadow.bvh, math.Ray.init(eye, way.normalize()), way.length()).hit);
                }
            }
        }
        for (meadow.peer_players.players[0..5]) |*player| {
            if (melee.reaches(player, &meadow.hunter, &meadow.bvh) != null) gored = true;
        }
        if (gored) break;
    }
    try testing.expect(charged);
    try testing.expect(gored);

    // With the hunter down they plunder the farm.
    meadow.health.hp[vitals.HOST_INDEX] = 0;
    for (0..HZ) |_| meadow.step();
    try testing.expectEqual(.raid, herd.leader.order.kind);
    for (herd.hogs[0..5]) |*hog| try testing.expect(hog.mood != .charge);
}

test "hog: a charge keeps its distance, gets three to the hunter and leaves the rest in cover" {
    // They come from both sides of the field and meet at the foot of the ramp.
    // The first one up must not block the deck for the rest either.
    for ([_]f32{ std.math.pi / 2.0, 0.2, 2.9 }) |yaw| {
        const meadow = try Meadow.init(5, 11);
        defer testing.allocator.destroy(meadow);
        for (0..HZ) |_| meadow.step();
        const herd = &meadow.herd;
        const players = meadow.peer_players.players[0..5];
        meadow.hunter.yaw = yaw;
        meadow.hunter.pitch = 1.2;
        meadow.weapon.shots_fired += 1;
        meadow.memory.levels = 3;
        herd.leader.last = .raid;
        var gored: [5]bool = @splat(false);
        // In the open, from two seconds into the charge.
        var gaps_m: f32 = 0;
        var gaps: f32 = 0;
        for (0..90 * HZ) |_| {
            const charging = herd.leader.order.kind == .charge;
            meadow.step();
            if (charging and herd.leader.order.kind != .charge) break;
            if (!charging) continue;
            var chargers: u32 = 0;
            for (herd.hogs[0..5]) |*hog| chargers += @intFromBool(hog.mood == .charge);
            try testing.expect(chargers <= 3);
            for (players, 0..) |*player, index| {
                if (herd.hogs[index].mood == .charge and melee.reaches(player, &meadow.hunter, &meadow.bvh) != null) gored[index] = true;
                var nearest = std.math.inf(f32);
                for (players, 0..) |*other, at| {
                    if (at == index or @abs(other.position.z() - player.position.z()) >= pawn.PLAYER_HEIGHT) continue;
                    nearest = @min(nearest, herds.flatDistance(player.position, other.position));
                }
                try testing.expect(nearest > anatomy.TOUCH_M - 0.01);
                if (herd.tick - herd.leader.since < 2 * HZ or player.position.z() > 1 or nearest > 8) continue;
                gaps_m += nearest;
                gaps += 1;
            }
        }
        try testing.expect(std.mem.count(bool, &gored, &.{true}) >= 3);
        try testing.expect(gaps > 0);
        try testing.expect(gaps_m / gaps > 3);
    }
}

test "hog: a naive herd wrecks the farm slowly and by chance, a taught one sooner" {
    // Nobody shoots, so both win. What the herd has learned has to show, or
    // levels would not get harder. Chance decides a single game, so three
    // count together.
    var seconds: [2]u32 = @splat(0);
    for (&seconds, [_]u32{ 0, 6 }) |*spent, levels| for ([_]u64{ 21, 22, 23 }) |seed| {
        const meadow = try Meadow.init(limits.MAX_HOGS, seed);
        defer testing.allocator.destroy(meadow);
        meadow.memory.levels = levels;
        while (!meadow.farm.lost()) : (spent.* += 1) {
            try testing.expect(spent.* < 3 * 720);
            for (0..HZ) |_| meadow.step();
            var raiding: u32 = 0;
            for (&meadow.herd.hogs) |*hog| raiding += @intFromBool(hog.mood == .raid);
            try testing.expect(raiding <= @as(u32, if (levels == 0) 4 else 6));
        }
    };
    try testing.expect(seconds[1] < seconds[0]);
    // And even that one leaves the hunter a minute and a half.
    try testing.expect(seconds[1] > 3 * 90);
}

test "hog: the end of a level goes into the memory once, and the next begins with it" {
    const meadow = try Meadow.init(5, 4);
    defer testing.allocator.destroy(meadow);
    for (0..HZ) |_| meadow.step();
    // Two hogs fall, and the farm is lost.
    for (0..2) |slot| meadow.health.hp[slot] = 0;
    for (0..farms.WRECKS_TO_WIN) |index| while (meadow.farm.stands(index)) {
        _ = meadow.farm.ram(index);
    };
    meadow.match.time_left_ticks -= 60 * HZ;
    meadow.match.phase = .over;
    for (0..3 * HZ) |_| meadow.step();
    try testing.expectEqual(1, meadow.memory.levels);
    try testing.expectEqual(1, meadow.memory.wins);
    try testing.expectEqual(2, meadow.memory.kills);

    meadow.farm.initInPlace();
    meadow.match.time_left_ticks = meadow.match.time_limit_ticks;
    meadow.match.phase = .live;
    for (0..3 * HZ) |_| meadow.step();
    try testing.expectEqual(0, meadow.herd.kills);
    try testing.expectEqual(1, meadow.memory.levels);
    try testing.expectEqual(1, meadow.memory.skill());
}

test "hog: the last one comes for the hunter from anywhere, and does not wait behind a bale" {
    const meadow = try Meadow.init(3, 11);
    defer testing.allocator.destroy(meadow);
    meadow.memory.levels = 3;
    for (0..5 * HZ) |_| meadow.step();
    // One that grazed or hid until now, at the far end of the field.
    for (0..2) |slot| meadow.health.hp[slot] = 0;
    meadow.hunter.pitch = 1.2;
    for (0..40 * HZ) |_| {
        meadow.step();
        if (melee.reaches(&meadow.peer_players.players[2], &meadow.hunter, &meadow.bvh) != null) break;
    } else return error.TestUnexpectedResult;
}

test "hog: the last one gets past whatever stands in its way" {
    // On this field it used to push against a tree until time was up.
    const meadow = try Meadow.initOn(&plans.fromSeed(.farm, 147), 2, 247);
    defer testing.allocator.destroy(meadow);
    meadow.hunter.pitch = 1.2;
    for (0..37 * HZ) |_| meadow.step();
    meadow.memory.levels = 3;
    meadow.health.hp[0] = 0;
    for (0..45 * HZ) |_| {
        meadow.step();
        if (melee.reaches(&meadow.peer_players.players[1], &meadow.hunter, &meadow.bvh) != null) break;
    } else return error.TestUnexpectedResult;
}

test "hog: one that runs away gets around two that stand in its way" {
    // The gap between them is too narrow, and it used to run on the spot there
    // for as long as they grazed. From every spot behind them it has to get out.
    for (0..9) |start| {
        const meadow = try Meadow.init(3, 5);
        defer testing.allocator.destroy(meadow);
        meadow.step();
        const middle = math.Vec3.init(-4, 46, 0.9);
        const aside = 0.1 * (@as(f32, @floatFromInt(start)) - 4);
        for ([_]math.Vec3{ .init(-1.1, 0, 0), .init(1.1, 0, 0), .init(aside, -1.7, 0) }, 0..) |offset, slot| {
            meadow.peer_players.players[slot].position = middle.add(offset);
        }
        // It takes a hog that was moved for one that came to life, and has it
        // graze. Only after that can this one run.
        meadow.step();
        const runner = &meadow.herd.hogs[2];
        runner.mood = .bolt;
        runner.goal = middle.add(math.Vec3.init(0, 20, 0));
        runner.until = meadow.herd.tick + 12 * HZ;
        meadow.step();
        try testing.expectEqual(.bolt, runner.mood);
        for (0..4 * HZ) |_| meadow.step();
        try testing.expect(herds.flatDistance(meadow.peer_players.players[2].position, middle) > 6);
    }
}

test "hog: after a charge nobody stays up on the stand" {
    // The hunter survives here, so the charge runs out of time with hogs all
    // around him. They have to find the ramp again, or no raid ever follows.
    const meadow = try Meadow.init(5, 11);
    defer testing.allocator.destroy(meadow);
    for (0..HZ) |_| meadow.step();
    const herd = &meadow.herd;
    meadow.hunter.pitch = 1.2;
    meadow.weapon.shots_fired += 1;
    meadow.memory.levels = 3;
    herd.leader.last = .raid;
    var highest: u32 = 0;
    for (0..90 * HZ) |_| {
        const charging = herd.leader.order.kind == .charge;
        meadow.step();
        highest = @max(highest, aloft(meadow));
        if (charging and herd.leader.order.kind != .charge) break;
    }
    try testing.expect(highest >= 2);
    for (0..12 * HZ) |_| meadow.step();
    try testing.expectEqual(0, aloft(meadow));
}

fn aloft(meadow: *const Meadow) u32 {
    var count: u32 = 0;
    for (meadow.peer_players.players[0..meadow.herd.options.count]) |*player| count += @intFromBool(player.position.z() > 2);
    return count;
}

test "hog: the boss breaks one good after another, whatever hits it and whatever the herd is told" {
    // It starts wounded and is shot at the whole time, which makes any other
    // hog limp, bolt or hide. The herd has learned everything, and by the end
    // it is the last hog, which any other would spend on a charge.
    for ([_]u64{ 3, 11 }) |seed| {
        const meadow = try Meadow.initOn(&plans.fromSeed(.farm, 40 + seed), 4, seed);
        defer testing.allocator.destroy(meadow);
        meadow.has_boss = true;
        meadow.memory.levels = 4;
        const boss = &meadow.herd.hogs[anatomy.BOSS];
        meadow.step();
        meadow.health.hp[anatomy.BOSS] = vitals.MAX_HP / 2;
        var last = boss.mood;
        var charges: u32 = 0;
        for (0..600 * HZ) |index| {
            if (index % HZ == 0 and meadow.health.hp[anatomy.BOSS] > 10) meadow.health.hp[anatomy.BOSS] -= 1;
            if (index == 20 * HZ) for (1..4) |slot| {
                meadow.health.hp[slot] = 0;
            };
            meadow.step();
            try testing.expect(boss.mood != .cover);
            charges += @intFromBool(boss.mood == .charge and last != .charge);
            last = boss.mood;
            if (meadow.farm.lost()) break;
        } else return error.TestUnexpectedResult;
        // Not so soon that nobody could have stopped it.
        try testing.expect(meadow.tick > 60 * HZ);
        try testing.expect(charges >= 2);
    }
}

test "hog: the boss comes up the stand for the hunter, and then goes back down to the farm" {
    const meadow = try Meadow.init(1, 7);
    defer testing.allocator.destroy(meadow);
    meadow.has_boss = true;
    const boss = &meadow.herd.hogs[anatomy.BOSS];
    const player = &meadow.peer_players.players[anatomy.BOSS];
    for (0..90 * HZ) |_| {
        meadow.step();
        if (melee.reaches(player, &meadow.hunter, &meadow.bvh) != null) break;
    } else return error.TestUnexpectedResult;
    try testing.expectEqual(.charge, boss.mood);
    const wrecked = meadow.farm.left;
    for (0..60 * HZ) |_| {
        meadow.step();
        if (!std.meta.eql(wrecked, meadow.farm.left)) break;
    } else return error.TestUnexpectedResult;
}

test "hog: the boss turns on a hunter who walks up to it, and goes back to the farm once he is gone" {
    const meadow = try Meadow.init(1, 7);
    defer testing.allocator.destroy(meadow);
    meadow.has_boss = true;
    const boss = &meadow.herd.hogs[anatomy.BOSS];
    // It has just set off, so no good is broken yet.
    for (0..15 * HZ) |_| {
        meadow.step();
        if (boss.mood == .raid) break;
    } else return error.TestUnexpectedResult;
    const stand = meadow.hunter.position;
    meadow.hunter.position = meadow.peer_players.players[anatomy.BOSS].position.add(math.Vec3.init(0, 8, 0));
    for (0..HZ / 4) |_| meadow.step();
    try testing.expectEqual(.fight, boss.mood);
    meadow.hunter.position = stand;
    for (0..60 * HZ) |_| meadow.step();
    try testing.expect(boss.mood != .fight);
    const whole: farms.Farm = farm: {
        var farm: farms.Farm = undefined;
        farm.initInPlace();
        break :farm farm;
    };
    try testing.expect(!std.meta.eql(whole.left, meadow.farm.left));
}

test "hog: a zombie leaves the farm alone, climbs the stand for the hunter, and goes away while he is down" {
    const meadow = try Meadow.init(limits.MAX_HOGS, 7);
    defer testing.allocator.destroy(meadow);
    meadow.undead = true;
    const whole = meadow.farm.left;
    const kept = meadow.memory;
    meadow.weapon.shots_fired += 1;
    var fastest: f32 = 0;
    var bitten: ?u32 = null;
    for (0..60 * HZ) |_| {
        meadow.step();
        for (meadow.peer_players.players[0..limits.MAX_HOGS], 0..) |*player, slot| {
            const speed = math.Vec3.init(player.velocity.x(), player.velocity.y(), 0).length();
            // The lunge at the end is another matter.
            if (herds.flatDistance(player.position, meadow.hunter.position) > 5) fastest = @max(fastest, speed);
            if (melee.reaches(player, &meadow.hunter, &meadow.bvh) != null) bitten = @intCast(slot);
        }
        if (bitten != null) break;
    } else return error.TestUnexpectedResult;
    // Not quite as fast as a hog that charges, which runs like a player.
    try testing.expect(fastest < 0.8 * pawn.WALK_SPEED_M_S);
    try testing.expect(fastest > 0.6 * pawn.WALK_SPEED_M_S);

    meadow.health.hp[vitals.HOST_INDEX] = 0;
    for (0..vitals.RESPAWN_DELAY_TICKS) |_| meadow.step();
    var nearest = std.math.inf(f32);
    for (meadow.peer_players.players[0..limits.MAX_HOGS]) |*player| nearest = @min(nearest, herds.flatDistance(player.position, meadow.hunter.position));
    try testing.expect(nearest > 5);
    meadow.health.hp[vitals.HOST_INDEX] = vitals.MAX_HP;
    for (0..60 * HZ) |_| {
        meadow.step();
        if (melee.reaches(&meadow.peer_players.players[bitten.?], &meadow.hunter, &meadow.bvh) != null) break;
    } else return error.TestUnexpectedResult;
    try testing.expectEqual(whole, meadow.farm.left);
    try testing.expectEqualDeep(kept, meadow.memory);
}
