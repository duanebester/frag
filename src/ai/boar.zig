//! What boars do on the hog field: graze, wander along the lanes, and bolt.
//!
//! A boar sits in a player's slot and presses a player's keys, so movement,
//! shots and respawns are the same code as for everybody else. It needs none
//! of what `squad.zig` knows about cover and routes: the field is open, and a
//! few rays keep it off the hedge, the bales and the trees.
//!
//! Its head follows its pitch (`hog.dipOf`), so looking down is grazing.

const std = @import("std");
const assert = std.debug.assert;

const accel = @import("../core/bvh.zig");
const bodies = @import("../sim/systems/bodies.zig");
const hog = @import("../geom/hog.zig");
const hog_field = @import("../maps/hog_field.zig");
const input_state = @import("../game/input_state.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const pawn = @import("../game/player.zig");
const peers = @import("../sim/peer_players.zig");
const rng = @import("../core/rng.zig");
const vitals = @import("../sim/health.zig");
const weapons = @import("../sim/weapons.zig");

const HZ = limits.SIM_HZ;
/// Shares of a player's run.
const AMBLE: f32 = 0.22;
const TROT: f32 = 0.45;
const TURN_RAD_S: f32 = 1.8;
const BOLT_TURN_RAD_S: f32 = 5.0;
const NOD_RAD_S: f32 = 1.4;
/// A bullet this close to a boar frightens it, and so does a hunter.
const NEAR_MISS_M: f32 = 5;
const HUNTER_NEAR_M: f32 = 9;
/// How far shots are followed. Past the far hedge there is no boar.
const SHOT_REACH_M: f32 = 140;
const ARRIVED_M: f32 = 1.2;
/// Farther than this, a calm boar trots.
const FAR_M: f32 = 14;
/// A boar runs at least this far before it calms down.
const BOLT_M: f32 = 20;
/// Longest anyone keeps at one goal, in case it cannot be reached.
const GOAL_TICKS: u32 = 40 * HZ;
/// How often a boar looks for something in its way, and how far.
const FEEL_TICKS: u32 = 8;
const FEEL_M: f32 = 3;
/// Half as wide as the rays that feel ahead are apart, about a shoulder.
const SHOULDER_M: f32 = 0.5;
/// Below the top of a bale, which is the lowest thing in the way.
const FEEL_HEIGHT_M: f32 = 0.6;
/// Farther than anyone moves in a tick, so the boar was put somewhere.
const TELEPORT_M: f32 = 1.5;
/// A boar that got less far than this in a second is stuck.
const STUCK_M: f32 = 0.3;
const GOAL_TRIES: u32 = 8;

const Mood = enum { graze, wander, bolt };

const Boar = struct {
    mood: Mood,
    /// The tick at which this mood ends by itself.
    until: u32,
    goal: math.Vec3,
    /// Added to the way to the goal to get around something.
    detour: f32,
    random: rng.Rng,
    hp: u16,
    position: math.Vec3,
    /// Where it was up to a second ago.
    mark: math.Vec3,
};

pub const Options = struct {
    peer_players: *const peers.PeerPlayers,
    health: *const vitals.HealthState,
    hunter: *const pawn.Player,
    weapon: *const weapons.Weapon,
    bvh: *const accel.Bvh,
    count: u32,
    seed: u64,
};

pub const Herd = struct {
    options: Options,
    boars: [limits.MAX_HOGS]Boar,
    /// The tick being decided, and the hunter's shots up to it.
    tick: u32,
    shots: u32,
    /// The line of a shot fired since the last tick.
    shot: ?math.Ray,
    shot_length: f32,

    pub noinline fn initInPlace(self: *Herd, options: *const Options) void {
        assert(options.count > 0);
        assert(options.count <= limits.MAX_HOGS);
        self.options = options.*;
        self.tick = 0;
        self.shots = options.weapon.shots_fired;
        self.shot = null;
        self.shot_length = 0;
        var state = options.seed;
        for (&self.boars) |*boar| {
            boar.* = .{ .mood = .graze, .until = 0, .goal = math.Vec3.zero, .detour = 0, .random = rng.init(rng.splitMix64(&state)), .hp = 0, .position = math.Vec3.zero, .mark = math.Vec3.zero };
        }
    }
};

/// What the boar in `slot` presses. Matches `tick.PeerInputLookupFn`.
pub fn lookup(context: *anyopaque, slot: u32, tick_index: u64) ?input_state.FrameCommand {
    const self: *Herd = @ptrCast(@alignCast(context));
    assert(slot < limits.MAX_NET_PLAYERS);
    if (slot >= self.options.count) return null;
    // Tick 0 is for "never".
    const t: u32 = @truncate(tick_index + 1);
    if (t != self.tick) beginTick(self, t);
    const boar = &self.boars[slot];
    const me = &self.options.peer_players.players[slot];
    const hp = self.options.health.hp[slot];
    const before = boar.hp;
    const moved = me.position.sub(boar.position).length();
    boar.hp = hp;
    boar.position = me.position;
    if (hp == 0) return input_state.zero_command;

    if (before == 0 or moved > TELEPORT_M) {
        settle(boar, me.position, t);
    } else if (hp < before or frightened(self, me.position)) {
        // One that already runs keeps its way, or a burst would turn it on
        // the spot. A hit still sends it farther.
        if (boar.mood != .bolt or hp < before) bolt(self, boar, t);
    }
    decide(self, boar, t);
    if (boar.mood != .graze and t % FEEL_TICKS == slot % FEEL_TICKS) boar.detour = wayAround(self.options.bvh, me.position, headingTo(me.position, boar.goal));
    return press(boar, me, t);
}

/// Work out once per tick where the hunter's bullet went.
fn beginTick(self: *Herd, t: u32) void {
    assert(t > 0);
    self.tick = t;
    const shots = self.options.weapon.shots_fired;
    // A lower count is a respawn, which clears it.
    const fired = shots > self.shots;
    self.shots = shots;
    self.shot = null;
    if (!fired) return;
    const line = math.Ray.init(pawn.eyePosition(self.options.hunter), pawn.lookDirection(self.options.hunter));
    self.shot_length = accel.traceRay(self.options.bvh, line, SHOT_REACH_M).t;
    self.shot = line;
    assert(self.shot_length <= SHOT_REACH_M);
}

fn frightened(self: *const Herd, position: math.Vec3) bool {
    assert(position.isFinite());
    const hunter = self.options.hunter.position;
    // From up on the stand a hunter is neither heard nor smelled.
    const level = @abs(hunter.z() - position.z()) < 1.5;
    if (level and flatDistance(hunter, position) < HUNTER_NEAR_M) return true;
    const line = self.shot orelse return false;
    const along = std.math.clamp(position.sub(line.origin).dot(line.direction), 0, self.shot_length);
    const nearest = line.origin.add(line.direction.scale(along));
    assert(nearest.isFinite());
    return nearest.sub(position).length() < NEAR_MISS_M;
}

/// Graze where it stands, for a while that differs each time.
fn settle(boar: *Boar, position: math.Vec3, t: u32) void {
    assert(position.isFinite());
    boar.mood = .graze;
    boar.until = t + 4 * HZ + rng.next_u32_below(&boar.random, 6 * HZ);
    boar.mark = position;
    boar.detour = 0;
    assert(boar.until > t);
}

/// Pick, out of a few places all over the field, the one that is most
/// directly away from the hunter.
fn bolt(self: *const Herd, boar: *Boar, t: u32) void {
    assert(boar.hp > 0);
    const from = boar.position;
    const away = headingTo(self.options.hunter.position, from);
    var best = -std.math.inf(f32);
    for (0..GOAL_TRIES) |_| {
        const place = math.Vec3.init(rng.next_range_f32(&boar.random, -44, 44), rng.next_range_f32(&boar.random, 14, 69), from.z());
        // Farther counts too, but only up to a point, or all would end up in
        // the two far corners.
        const score = @cos(headingTo(from, place) - away) + @min(flatDistance(from, place) / BOLT_M, 1) * 2;
        if (score <= best) continue;
        best = score;
        boar.goal = place;
    }
    assert(boar.goal.isFinite());
    boar.mood = .bolt;
    boar.until = t + 12 * HZ;
    boar.mark = from;
}

/// Mostly a few steps on in the lane it is in, because that is where the
/// hunter sees all of it. Now and then to another lane, through the wheat.
fn wander(self: *const Herd, boar: *Boar, t: u32) void {
    const from = boar.position;
    assert(from.isFinite());
    const stay = rng.next_f32(&boar.random) < 0.75;
    var lane = &hog_field.lanes[rng.next_u32_below(&boar.random, hog_field.lanes.len)];
    if (stay) for (&hog_field.lanes) |*other| {
        if (@abs(from.y() - hog_field.laneY(other, from.x())) < @abs(from.y() - hog_field.laneY(lane, from.x()))) lane = other;
    };
    boar.mood = .wander;
    boar.until = t + GOAL_TICKS;
    boar.mark = from;
    for (0..GOAL_TRIES) |_| {
        const step = rng.next_range_f32(&boar.random, 4, 13);
        const side: f32 = if (rng.next_f32(&boar.random) < 0.5) -1 else 1;
        const x = std.math.clamp(from.x() + side * step, -42, 42);
        const aside = rng.next_range_f32(&boar.random, -0.5, 0.5) * lane.half;
        boar.goal = math.Vec3.init(x, hog_field.laneY(lane, x) + aside, from.z());
        if (flatDistance(from, boar.goal) > 3 and roomAt(self.options.bvh, boar.goal)) return;
    }
    // Nowhere to go is a reason to stay and eat.
    settle(boar, from, t);
}

fn decide(self: *const Herd, boar: *Boar, t: u32) void {
    assert(boar.hp > 0);
    const arrived = flatDistance(boar.position, boar.goal) < ARRIVED_M;
    // Compared as a difference, which survives the tick's wrap.
    const over = @as(i32, @bitCast(t -% boar.until)) >= 0;
    if (boar.mood == .graze) {
        if (over) wander(self, boar, t);
        return;
    }
    if (t % HZ == 0) {
        const stuck = flatDistance(boar.position, boar.mark) < STUCK_M;
        boar.mark = boar.position;
        if (stuck) return if (boar.mood == .bolt) bolt(self, boar, t) else settle(boar, boar.position, t);
    }
    if (!arrived and !over) return;
    // Out of breath in the wheat, it heads back to a lane.
    if (boar.mood == .bolt) wander(self, boar, t) else settle(boar, boar.position, t);
}

/// How far to turn from `heading` to walk free of everything solid. The
/// smallest turn wins, and zero if there is no way out.
fn wayAround(bvh: *const accel.Bvh, position: math.Vec3, heading: f32) f32 {
    assert(position.isFinite());
    assert(std.math.isFinite(heading));
    for ([_]f32{ 0, 0.4, -0.4, 0.8, -0.8, 1.3, -1.3, 1.9, -1.9, 2.6, -2.6 }) |turn| {
        const way = math.Vec3.init(@cos(heading + turn), @sin(heading + turn), 0);
        const left = math.Vec3.init(-way.y(), way.x(), 0).scale(SHOULDER_M);
        const low = position.add(math.Vec3.init(0, 0, hog.GROUND_Z + FEEL_HEIGHT_M));
        if (accel.traceRay(bvh, math.Ray.init(low.add(left), way), FEEL_M).hit) continue;
        if (accel.traceRay(bvh, math.Ray.init(low.sub(left), way), FEEL_M).hit) continue;
        return turn;
    }
    return 0;
}

fn roomAt(bvh: *const accel.Bvh, place: math.Vec3) bool {
    assert(place.isFinite());
    const low = place.add(math.Vec3.init(0, 0, hog.GROUND_Z + FEEL_HEIGHT_M));
    // From above, because a ray that starts inside a bale misses it.
    if (accel.traceRay(bvh, math.Ray.init(place.add(math.Vec3.init(0, 0, 1)), math.Vec3.z_axis.neg()), 1 - hog.GROUND_Z - 0.1).hit) return false;
    for ([_]math.Vec3{ math.Vec3.x_axis, math.Vec3.y_axis, math.Vec3.x_axis.neg(), math.Vec3.y_axis.neg() }) |way| {
        if (accel.traceRay(bvh, math.Ray.init(low, way), 1.2).hit) return false;
    }
    return true;
}

/// Turn a mood into keys and mouse.
fn press(boar: *const Boar, me: *const pawn.Player, t: u32) input_state.FrameCommand {
    assert(boar.hp > 0);
    assert(std.math.isFinite(me.yaw));
    var command = input_state.zero_command;
    command.view_tick = t;
    // Up for a look around one second in every five.
    const alert = t % (5 * HZ) < HZ;
    const nod: f32 = if (boar.mood == .graze and !alert) -hog.DIP_MAX else 0;
    command.mouse_delta_y = points(nod - me.pitch, NOD_RAD_S);
    if (boar.mood == .graze) return command;

    const turn = std.math.wrap(headingTo(me.position, boar.goal) + boar.detour - me.yaw, std.math.pi);
    command.mouse_delta_x = points(turn, if (boar.mood == .bolt) BOLT_TURN_RAD_S else TURN_RAD_S);
    const pace: f32 = if (boar.mood == .bolt) 1 else if (flatDistance(me.position, boar.goal) > FAR_M) TROT else AMBLE;
    // It walks where it faces, so it slows down until it faces its way.
    command.move_forward = if (@abs(turn) < 0.6) pace else pace * 0.4;
    assert(command.move_forward <= 1);
    return command;
}

/// The mouse movement that turns by `angle`, no faster than `rate`.
fn points(angle: f32, rate: f32) f32 {
    assert(std.math.isFinite(angle));
    assert(rate > 0);
    const most = rate / @as(f32, HZ);
    return -std.math.clamp(angle, -most, most) / pawn.MOUSE_SENSITIVITY_RAD_PER_POINT;
}

fn headingTo(from: math.Vec3, to: math.Vec3) f32 {
    assert(from.isFinite());
    assert(to.isFinite());
    return std.math.atan2(to.y() - from.y(), to.x() - from.x());
}

fn flatDistance(a: math.Vec3, b: math.Vec3) f32 {
    const way = b.sub(a);
    assert(way.isFinite());
    return @sqrt(way.x() * way.x() + way.y() * way.y());
}

const testing = std.testing;

/// The field, a hunter on the stand, and boars moved by the real player code.
const Meadow = struct {
    pool: map_bake.MapPool,
    bvh: accel.Bvh,
    peer_players: peers.PeerPlayers,
    health: vitals.HealthState,
    hunter: pawn.Player,
    weapon: weapons.Weapon,
    herd: Herd,
    tick: u32,

    const map_bake = @import("../geom/bake.zig");
    const geom = @import("../geom/comptime.zig");

    fn init(count: u32, seed: u64) !*Meadow {
        const self = try testing.allocator.create(Meadow);
        errdefer testing.allocator.destroy(self);
        const map = try map_bake.bake(&self.pool, &hog_field.desc);
        geom.buildTree(&self.bvh, map);
        peers.peerPlayersInitInPlace(&self.peer_players);
        vitals.healthInitInPlace(&self.health);
        weapons.initInPlace(&self.weapon);
        pawn.initInPlace(&self.hunter, map.spawns[0], std.math.pi / 2.0);
        for (0..count) |slot| peers.peerActivate(&self.peer_players, @intCast(slot), map.spawns[1 + slot % (map.spawns.len - 1)], 0);
        self.herd.initInPlace(&.{ .peer_players = &self.peer_players, .health = &self.health, .hunter = &self.hunter, .weapon = &self.weapon, .bvh = &self.bvh, .count = count, .seed = seed });
        self.tick = 0;
        return self;
    }

    fn step(self: *Meadow) void {
        for (0..self.herd.options.count) |slot| {
            const command = lookup(&self.herd, @intCast(slot), self.tick).?;
            const boar = &self.peer_players.players[slot];
            const before = boar.position;
            pawn.update(boar, &command, 1.0 / @as(f32, HZ), &self.bvh);
            // As in a match, nobody walks through anybody.
            var others: [limits.MAX_HOGS]math.Vec3 = undefined;
            others[0] = self.hunter.position;
            var count: u32 = 1;
            for (self.peer_players.players[0..self.herd.options.count], 0..) |*other, index| {
                if (index == slot) continue;
                others[count] = other.position;
                count += 1;
            }
            bodies.block(boar, before, others[0..count], &self.bvh);
        }
        self.tick += 1;
    }
};

test "boar: left alone it grazes and wanders, on the field and never stuck" {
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
            eating.* += @intFromBool(hog.dipOf(player.pitch) > 0.9 * hog.DIP_MAX);
            way.* += flatDistance(place, player.position);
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

test "boar: a shot close by or a wound makes it bolt, a shot far off does not" {
    const meadow = try Meadow.init(1, 3);
    defer testing.allocator.destroy(meadow);
    const boar = &meadow.herd.boars[0];
    const player = &meadow.peer_players.players[0];
    for (0..HZ) |_| meadow.step();
    try testing.expectEqual(.graze, boar.mood);

    // Due west along the south hedge, a lane away from the boar.
    meadow.hunter.yaw = std.math.pi;
    meadow.weapon.shots_fired += 1;
    meadow.step();
    try testing.expectEqual(.graze, boar.mood);

    const start = player.position;
    const way = start.add(math.Vec3.init(2, 0, 0)).sub(pawn.eyePosition(&meadow.hunter));
    meadow.hunter.yaw = std.math.atan2(way.y(), way.x());
    meadow.hunter.pitch = std.math.atan2(way.z(), @sqrt(way.x() * way.x() + way.y() * way.y()));
    meadow.weapon.shots_fired += 1;
    meadow.step();
    try testing.expectEqual(.bolt, boar.mood);
    for (0..2 * HZ) |_| meadow.step();
    // At a player's run, less the turn it had to make first.
    try testing.expect(flatDistance(start, player.position) > 7);

    settle(boar, player.position, meadow.herd.tick);
    meadow.health.hp[0] -= 10;
    meadow.step();
    try testing.expectEqual(.bolt, boar.mood);
}
