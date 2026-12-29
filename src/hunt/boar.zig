//! What boars do on the hog field: graze, wander along the lanes and bolt, and,
//! once the herd has learned to (`orders.zig`), hide behind bales and charge.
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
const counsels = @import("counsel.zig");
const bodies = @import("../sim/systems/bodies.zig");
const hog = @import("hog.zig");
const hog_field = @import("hog_field.zig");
const input_state = @import("../game/input_state.zig");
const limits = @import("../limits.zig");
const log = @import("../core/log.zig");
const match = @import("../game/match.zig");
const math = @import("../core/math.zig");
const melee = @import("../sim/systems/melee.zig");
const orders = @import("orders.zig");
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

/// From the middle of a bale to the middle of the boar behind it. Its snout
/// almost touches the hay.
const COVER_M: f32 = 2.0;
/// This close to that spot it counts as hidden.
const HIDDEN_M: f32 = 1.0;
/// A boar slows down over this distance, so it does not overshoot.
const BRAKE_M: f32 = 2.5;
/// How often the herd thinks, and how long it leaves the model alone.
const THINK_TICKS: u32 = HZ / 2;
const COUNSEL_TICKS: u32 = 3 * HZ;
/// Two who stand on the same floor, or almost.
const LEVEL_M: f32 = 1.0;
/// Where a charge comes round the stand, and where it turns up the ramp.
const CORNER_X: f32 = 4.5;
const CORNER_Y: f32 = -9;
const RAMP_FOOT_Y: f32 = hog_field.RAMP.foot_y - 1.2;

/// Boars that charge keep this far apart where they have the room, and one
/// that follows another stops at the shorter distance. A line of them up the
/// ramp then gives the hunter a target at a time.
const SPACE_M: f32 = 4;
const HOLD_M: f32 = 2.4;
/// How far beside the hunter the second and the third attack from. In reach,
/// and clear of the first.
const FLANK_M: f32 = 1.6;
/// So close to the top of the ramp, a boar already picks its side.
const NEAR_LEVEL_M: f32 = 0.4;
/// How strongly they veer from each other, against the pull of the goal.
const VEER: f32 = 1.5;

const Mood = enum { graze, wander, bolt, cover, charge };

const Boar = struct {
    mood: Mood,
    /// The tick at which this mood ends by itself.
    until: u32,
    goal: math.Vec3,
    /// The bale it hides behind, or null.
    bale: ?u8,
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
    match: *const match.MatchState,
    nightShare: *const fn (state: *const match.MatchState) f32,
    /// Null when the herd leads itself.
    counsel: ?*counsels.Counsel,
    count: u32,
    seed: u64,
};

pub const Herd = struct {
    options: Options,
    boars: [limits.MAX_HOGS]Boar,
    leader: orders.Leader,
    /// Boars killed in this round, and what was left of it.
    lessons: u32,
    time_left: u32,
    /// The ticks of the hunter's last shot and of the model's last answer.
    shot_at: ?u32,
    advised_at: u32,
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
        self.leader.initInPlace(0);
        self.lessons = 0;
        self.time_left = options.match.time_left_ticks;
        self.shot_at = null;
        self.advised_at = 0;
        self.shots = options.weapon.shots_fired;
        self.shot = null;
        self.shot_length = 0;
        var state = options.seed;
        for (&self.boars) |*boar| {
            boar.* = .{ .mood = .graze, .until = 0, .goal = math.Vec3.zero, .bale = null, .detour = 0, .random = rng.init(rng.splitMix64(&state)), .hp = 0, .position = math.Vec3.zero, .mark = math.Vec3.zero };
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
    if (hp == 0) {
        if (before > 0) self.lessons += 1;
        return input_state.zero_command;
    }

    if (before == 0 or moved > TELEPORT_M) {
        boar.bale = null;
        settle(boar, me.position, t);
    } else if (boar.mood != .charge) startle(self, boar, hp < before, t);
    follow(self, boar);
    decide(self, boar, t);
    if (boar.mood != .graze and t % FEEL_TICKS == slot % FEEL_TICKS) boar.detour = if (onRamp(me.position)) 0 else wayAround(self, boar);
    return press(self, boar, me, t);
}

/// Run from a wound, or from what is frightening. One in cover stays there
/// unless the hunter comes for it, because it cannot be seen.
fn startle(self: *const Herd, boar: *Boar, hurt: bool, t: u32) void {
    assert(boar.hp > 0);
    assert(boar.mood != .charge);
    if (hurt) return bolt(self, boar, t);
    // One that already runs keeps its way, or a burst would turn it on the
    // spot.
    if (boar.mood == .bolt) return;
    if (hunterNear(self, boar.position) or (boar.mood != .cover and shotNear(self, boar.position))) bolt(self, boar, t);
}

/// Bring a boar's mood in line with the herd's order.
fn follow(self: *Herd, boar: *Boar) void {
    assert(boar.hp > 0);
    const kind = self.leader.order.kind;
    if (kind == .forage) {
        if (boar.mood == .cover or boar.mood == .charge) settle(boar, boar.position, self.tick);
        return;
    }
    if (boar.mood == .charge) {
        if (kind == .charge) {
            const hunter = self.options.hunter.position;
            boar.goal = chargeGoal(boar.position, hunter);
            if (closesIn(boar.position, hunter)) boar.goal = placeAt(self, boar) orelse hunter;
            return;
        }
    } else if (boar.mood == .bolt) return;
    boar.mood = .cover;
    if (boar.bale == null) claim(self, boar);
    boar.goal = hideSpot(&hog_field.bales[boar.bale.?], self.options.hunter.position);
}

/// Take the nearest bale that nobody else has. A herd that gathers fills the
/// rows on its side first.
fn claim(self: *const Herd, boar: *Boar) void {
    comptime assert(hog_field.bales.len >= limits.MAX_HOGS);
    var best = std.math.inf(f32);
    var found: ?u8 = null;
    bales: for (&hog_field.bales, 0..) |*bale, index| {
        for (self.boars[0..self.options.count]) |*other| if (other != boar and other.bale == @as(u8, @intCast(index))) continue :bales;
        const away = flatDistance(boar.position, math.Vec3.init(bale.x, bale.y, 0));
        // Farther than the field is long, so any wanted bale comes first.
        const cost = if (wanted(self.leader.order, bale)) away else away + 1000;
        if (cost >= best) continue;
        best = cost;
        found = @intCast(index);
    }
    assert(found != null);
    boar.bale = found;
    // It may have waited somewhere until now, which is not being stuck.
    const bale = &hog_field.bales[found.?];
    boar.mark = math.Vec3.init(bale.x, bale.y, boar.position.z());
}

/// Whether the order is to be behind this bale rather than others.
fn wanted(order: orders.Order, bale: *const hog_field.Bale) bool {
    assert(order.kind != .forage);
    if (order.kind != .gather) return true;
    const row = bale.row orelse return false;
    return switch (order.side) {
        .both => true,
        .west => row == .west,
        .east => row == .east,
    };
}

/// Behind the bale as the hunter sees it.
fn hideSpot(bale: *const hog_field.Bale, hunter: math.Vec3) math.Vec3 {
    assert(hunter.isFinite());
    const middle = math.Vec3.init(bale.x, bale.y, hunter.z());
    const away = if (flatDistance(hunter, middle) > 0.1) headingTo(hunter, middle) else 0;
    return middle.add(math.Vec3.init(@cos(away), @sin(away), 0).scale(COVER_M));
}

/// The next point on the way to the hunter. The stand can only be climbed by
/// its ramp, which is behind it.
fn chargeGoal(from: math.Vec3, hunter: math.Vec3) math.Vec3 {
    assert(from.isFinite());
    assert(hunter.isFinite());
    if (onRamp(from)) return math.Vec3.init(0, hog_field.RAMP.top_y + 0.6, from.z());
    if (@abs(hunter.z() - from.z()) < LEVEL_M) return hunter;
    if (from.y() < CORNER_Y + 1) return math.Vec3.init(0, RAMP_FOOT_Y, from.z());
    return math.Vec3.init(if (from.x() < 0) -CORNER_X else CORNER_X, CORNER_Y, from.z());
}

/// How far a boar still has to run to the hunter, by the way of `chargeGoal`.
fn chargeLeft(from: math.Vec3, hunter: math.Vec3) f32 {
    const goal = chargeGoal(from, hunter);
    assert(goal.isFinite());
    if (onRamp(from) or @abs(hunter.z() - from.z()) < LEVEL_M) return flatDistance(from, hunter);
    const foot = math.Vec3.init(0, RAMP_FOOT_Y, from.z());
    const rest = flatDistance(goal, foot) + flatDistance(foot, hunter);
    assert(rest > 0);
    return flatDistance(from, goal) + rest;
}

/// Where a boar wants to run. One that charges across the field also veers
/// away from the others, so that they come side by side and not as a clump.
fn headingOf(self: *const Herd, boar: *const Boar) f32 {
    assert(boar.hp > 0);
    const ahead = headingTo(boar.position, boar.goal);
    // The ramp and the deck are too narrow for that.
    if (boar.mood != .charge or onRamp(boar.position) or boar.position.z() > LEVEL_M - hog.GROUND_Z) return ahead;
    var way = math.Vec3.init(@cos(ahead), @sin(ahead), 0);
    for (self.boars[0..self.options.count]) |*other| {
        if (other == boar or other.hp == 0) continue;
        const gap = flatDistance(other.position, boar.position);
        if (gap >= SPACE_M or gap < 0.01) continue;
        const apart = boar.position.sub(other.position).scale(1 / gap);
        way = way.add(math.Vec3.init(apart.x(), apart.y(), 0).scale(VEER * (1 - gap / SPACE_M)));
    }
    assert(way.isFinite());
    return std.math.atan2(way.y(), way.x());
}

/// Whether a boar has only the hunter ahead of it, and no more ramp.
fn closesIn(position: math.Vec3, hunter: math.Vec3) bool {
    assert(position.isFinite());
    assert(hunter.isFinite());
    return @abs(hunter.z() - position.z()) < if (onRamp(position)) NEAR_LEVEL_M else LEVEL_M;
}

/// From where a boar attacks: straight on, or from the hunter's side if
/// another is in front of it. Null when both sides are taken too.
fn placeAt(self: *const Herd, boar: *const Boar) ?math.Vec3 {
    const hunter = self.options.hunter.position;
    assert(boar.mood == .charge);
    assert(closesIn(boar.position, hunter));
    const mine = flatDistance(boar.position, hunter);
    if (mine < melee.REACH_M) return hunter;
    var first: ?*const Boar = null;
    for (self.boars[0..self.options.count]) |*other| {
        if (other == boar or other.hp == 0 or !closesIn(other.position, hunter)) continue;
        const near = flatDistance(other.position, hunter);
        if (near < mine and (first == null or near < flatDistance(first.?.position, hunter))) first = other;
    }
    const front = first orelse return hunter;
    const facing = headingTo(front.position, hunter);
    const left = math.Vec3.init(-@sin(facing), @cos(facing), 0).scale(FLANK_M);
    // Its own side first, so that nobody crosses over behind the first one.
    const beside = boar.position.sub(front.position).dot(left) >= 0;
    for ([_]math.Vec3{ if (beside) left else left.neg(), if (beside) left.neg() else left }) |side| {
        const place = hunter.add(side);
        for (self.boars[0..self.options.count]) |*other| {
            if (other == boar or other.hp == 0 or @abs(other.position.z() - place.z()) >= LEVEL_M) continue;
            if (flatDistance(other.position, place) < @min(FLANK_M, flatDistance(boar.position, place))) break;
        } else return place;
    }
    return null;
}

/// The share of its run that keeps a charging boar clear of those who are
/// nearer to the hunter. Whoever is nearest never waits, so no two wait for
/// each other.
fn chargePace(self: *const Herd, boar: *const Boar) f32 {
    assert(boar.mood == .charge);
    const hunter = self.options.hunter.position;
    if (closesIn(boar.position, hunter) and placeAt(self, boar) != null) return 1;
    const left = chargeLeft(boar.position, hunter);
    var pace: f32 = 1;
    for (self.boars[0..self.options.count]) |*other| {
        if (other == boar or other.hp == 0 or other.mood != .charge) continue;
        const others = chargeLeft(other.position, hunter);
        if (others > left or (others == left and @intFromPtr(other) > @intFromPtr(boar))) continue;
        pace = @min(pace, (flatDistance(other.position, boar.position) - HOLD_M) / (SPACE_M - HOLD_M));
    }
    assert(pace <= 1);
    return @max(pace, 0);
}

/// On the ramp, or in front of its foot and about to be.
fn onRamp(position: math.Vec3) bool {
    assert(position.isFinite());
    return @abs(position.x()) < hog_field.RAMP.half and position.y() < hog_field.RAMP.top_y;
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
    if (fired) self.shot_at = t;
    if (t % THINK_TICKS == 0) lead(self, t);
    if (!fired) return;
    const line = math.Ray.init(pawn.eyePosition(self.options.hunter), pawn.lookDirection(self.options.hunter));
    self.shot_length = accel.traceRay(self.options.bvh, line, SHOT_REACH_M).t;
    self.shot = line;
    assert(self.shot_length <= SHOT_REACH_M);
}

/// Settle what the herd does next, and make everybody ready for it.
fn lead(self: *Herd, t: u32) void {
    assert(t == self.tick);
    const time_left = self.options.match.time_left_ticks;
    // A new round brings a herd that has seen nothing yet.
    if (time_left > self.time_left) {
        self.lessons = 0;
        self.leader.initInPlace(t);
    }
    self.time_left = time_left;
    const sight = look(self, t);
    const advice = advise(self, &sight);
    if (!self.leader.decide(&sight, advice)) return;
    const order = self.leader.order;
    log.note("herd: {s} {s}, {d} live, {d} ready, {d} killed{s}\n", .{ @tagName(order.kind), @tagName(order.side), sight.living, sight.ready, sight.lessons, if (advice != null) ", as advised" else "" });
    for (self.boars[0..self.options.count]) |*boar| {
        if (order.kind == .charge) {
            if (hidden(boar)) boar.mood = .charge;
        } else if (order.kind == .forage) {
            boar.bale = null;
        } else if (boar.bale) |bale| {
            if (!wanted(order, &hog_field.bales[bale])) boar.bale = null;
        }
    }
}

fn look(self: *const Herd, t: u32) orders.Sight {
    const hunter = self.options.hunter;
    assert(hunter.position.isFinite());
    var sight: orders.Sight = .{
        .tick = t,
        .living = 0,
        .ready = 0,
        .charging = 0,
        .lessons = self.lessons,
        .quiet_s = if (self.shot_at) |tick| @as(f32, @floatFromInt(t - tick)) / HZ else std.math.floatMax(f32),
        .hunter_hp = self.options.health.hp[vitals.HOST_INDEX],
        .hunter_on_stand = hunter.position.z() > 2,
        .hunter_yaw = hunter.yaw,
        .night = self.options.nightShare(self.options.match),
    };
    for (self.boars[0..self.options.count]) |*boar| {
        if (boar.hp == 0) continue;
        sight.living += 1;
        sight.ready += @intFromBool(hidden(boar));
        sight.charging += @intFromBool(boar.mood == .charge);
    }
    assert(sight.ready + sight.charging <= sight.living);
    return sight;
}

fn hidden(boar: *const Boar) bool {
    assert(boar.position.isFinite());
    return boar.hp > 0 and boar.mood == .cover and boar.bale != null and flatDistance(boar.position, boar.goal) < HIDDEN_M;
}

/// Take the model's answer if there is a new one, and ask again.
fn advise(self: *Herd, sight: *const orders.Sight) ?orders.Order {
    const counsel = self.options.counsel orelse return null;
    assert(sight.tick == self.tick);
    const arrived = counsel.courier.arrived() catch |err| {
        log.note("herd: {s}\n", .{@errorName(err)});
        return null;
    };
    if (arrived) {
        self.advised_at = sight.tick;
        const answer = &counsel.answer;
        log.note("herd: advised after {d} ms: {s} {s}: {s}\n", .{ (sight.tick - answer.asked) * 1000 / HZ, @tagName(answer.order.kind), @tagName(answer.order.side), answer.why() });
        return answer.order;
    }
    // A naive herd has nothing to choose from, and a charge nothing to ask.
    const choices = self.leader.allowed(sight).count();
    if (choices < 2 or self.leader.order.kind == .charge) return null;
    if (counsel.courier.ready() and sight.tick - self.advised_at >= COUNSEL_TICKS) counsel.ask(&self.leader, sight);
    return null;
}

fn hunterNear(self: *const Herd, position: math.Vec3) bool {
    assert(position.isFinite());
    const hunter = self.options.hunter.position;
    assert(hunter.isFinite());
    // From up on the stand a hunter is neither heard nor smelled.
    return @abs(hunter.z() - position.z()) < 1.5 and flatDistance(hunter, position) < HUNTER_NEAR_M;
}

fn shotNear(self: *const Herd, position: math.Vec3) bool {
    assert(position.isFinite());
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
        const waiting = boar.mood == .cover and flatDistance(boar.position, boar.goal) < HIDDEN_M;
        // Those who charge jostle on the ramp, and that sorts itself out.
        if (stuck and !waiting and boar.mood != .charge) return if (boar.mood == .wander) settle(boar, boar.position, t) else bolt(self, boar, t);
    }
    // The herd's orders end these two.
    if (boar.mood == .cover or boar.mood == .charge) return;
    if (!arrived and !over) return;
    // Out of breath in the wheat, it heads back to a lane.
    if (boar.mood == .bolt) wander(self, boar, t) else settle(boar, boar.position, t);
}

/// How far to turn from the way to `goal` to walk free of everything solid.
/// The smallest turn wins, and zero if there is no way out.
fn wayAround(self: *const Herd, boar: *const Boar) f32 {
    assert(boar.position.isFinite());
    const bvh = self.options.bvh;
    const position = boar.position;
    const heading = headingOf(self, boar);
    // What stands behind the goal is not in the way. For one that hides that
    // is the bale itself.
    const reach = @min(FEEL_M, flatDistance(position, boar.goal) + 0.3);
    assert(reach > 0);
    for ([_]f32{ 0, 0.4, -0.4, 0.8, -0.8, 1.3, -1.3, 1.9, -1.9, 2.6, -2.6 }) |turn| {
        const way = math.Vec3.init(@cos(heading + turn), @sin(heading + turn), 0);
        const left = math.Vec3.init(-way.y(), way.x(), 0).scale(SHOULDER_M);
        const low = position.add(math.Vec3.init(0, 0, hog.GROUND_Z + FEEL_HEIGHT_M));
        if (accel.traceRay(bvh, math.Ray.init(low.add(left), way), reach).hit) continue;
        if (accel.traceRay(bvh, math.Ray.init(low.sub(left), way), reach).hit) continue;
        // The others mostly get out of the way by themselves, but not from
        // their place behind a bale.
        if (boar.mood == .cover and boarAhead(self, boar, way, reach)) continue;
        return turn;
    }
    return 0;
}

/// Whether another boar stands in the way within `reach`.
fn boarAhead(self: *const Herd, boar: *const Boar, way: math.Vec3, reach: f32) bool {
    assert(@abs(way.lengthSquared() - 1) < 1e-3);
    assert(reach > 0);
    for (self.boars[0..self.options.count]) |*other| {
        if (other == boar or other.hp == 0) continue;
        const between = other.position.sub(boar.position);
        const along = between.x() * way.x() + between.y() * way.y();
        const aside = between.y() * way.x() - between.x() * way.y();
        if (along > 0 and along < reach and @abs(aside) < bodies.TOUCH_M) return true;
    }
    return false;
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
fn press(self: *const Herd, boar: *const Boar, me: *const pawn.Player, t: u32) input_state.FrameCommand {
    assert(boar.hp > 0);
    assert(std.math.isFinite(me.yaw));
    var command = input_state.zero_command;
    command.view_tick = t;
    // Up for a look around one second in every five.
    const alert = t % (5 * HZ) < HZ;
    const nod: f32 = if (boar.mood == .graze and !alert) -hog.DIP_MAX else 0;
    command.mouse_delta_y = points(nod - me.pitch, NOD_RAD_S);
    if (boar.mood == .graze) return command;

    const hunter = self.options.hunter.position;
    const left = flatDistance(me.position, boar.goal);
    // In its place behind the bale it watches the hunter.
    const placed = boar.mood == .cover and left < HIDDEN_M * 0.5;
    const way = if (placed) headingTo(me.position, hunter) else headingOf(self, boar) + boar.detour;
    const turn = std.math.wrap(way - me.yaw, std.math.pi);
    const runs = boar.mood != .wander;
    command.mouse_delta_x = points(turn, if (runs) BOLT_TURN_RAD_S else TURN_RAD_S);
    if (placed) return command;
    if (boar.mood == .charge) command.melee = @intFromBool(gores(me, hunter));
    const pace: f32 = switch (boar.mood) {
        .graze => unreachable,
        .wander => if (left > FAR_M) TROT else AMBLE,
        .bolt => 1,
        .charge => chargePace(self, boar),
        .cover => std.math.clamp(left / BRAKE_M, AMBLE, 1),
    };
    // It walks where it faces, so it slows down until it faces its way.
    command.move_forward = if (@abs(turn) < 0.6) pace else pace * 0.4;
    assert(command.move_forward <= 1);
    return command;
}

/// Whether a swing now would land. `melee.zig` has the last word.
fn gores(me: *const pawn.Player, hunter: math.Vec3) bool {
    assert(me.position.isFinite());
    const turn = std.math.wrap(headingTo(me.position, hunter) - me.yaw, std.math.pi);
    return @abs(hunter.z() - me.position.z()) < LEVEL_M and flatDistance(me.position, hunter) < melee.REACH_M and @abs(turn) < 0.6;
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
    match: match.MatchState,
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
        self.match.initInPlace(match.NO_FRAG_LIMIT, 0);
        self.herd.initInPlace(&.{ .match = &self.match, .nightShare = dusk, .counsel = null, .peer_players = &self.peer_players, .health = &self.health, .hunter = &self.hunter, .weapon = &self.weapon, .bvh = &self.bvh, .count = count, .seed = seed });
        self.tick = 0;
        return self;
    }

    fn dusk(state: *const match.MatchState) f32 {
        assert(state.frag_limit == match.NO_FRAG_LIMIT);
        return 0;
    }

    fn step(self: *Meadow) void {
        for (0..self.herd.options.count) |slot| {
            const command = lookup(&self.herd, @intCast(slot), self.tick).?;
            const boar = &self.peer_players.players[slot];
            const before = boar.position;
            pawn.update(boar, &command, 1.0 / @as(f32, HZ), &self.bvh);
            // As in a match, nobody walks through anybody.
            var others: [limits.MAX_HOGS]bodies.Body = undefined;
            others[0] = .{ .position = self.hunter.position };
            var count: u32 = 1;
            for (self.peer_players.players[0..self.herd.options.count], 0..) |*other, index| {
                if (index == slot) continue;
                others[count] = .{ .position = other.position, .touch_m = hog.TOUCH_M };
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

test "boar: a herd that has learned hides every boar from the stand, then charges up it and gores" {
    // The hunter shoots into the air and stands still. After three losses the
    // herd has to gather, unseen, and reach him by the ramp.
    const meadow = try Meadow.init(5, 11);
    defer testing.allocator.destroy(meadow);
    for (0..HZ) |_| meadow.step();
    const herd = &meadow.herd;
    meadow.hunter.pitch = 1.2;
    meadow.weapon.shots_fired += 1;
    herd.lessons = 3;
    var charged = false;
    var gored = false;
    for (0..90 * HZ) |_| {
        const before = herd.leader.order.kind;
        meadow.step();
        if (herd.leader.order.kind == .charge and before != .charge) {
            charged = true;
            const eye = pawn.eyePosition(&meadow.hunter);
            for (herd.boars[0..5], meadow.peer_players.players[0..5]) |*boar, *player| {
                if (boar.mood != .charge) continue;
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

    // With the hunter down they lose interest.
    meadow.health.hp[vitals.HOST_INDEX] = 0;
    for (0..HZ) |_| meadow.step();
    try testing.expectEqual(.forage, herd.leader.order.kind);
    for (herd.boars[0..5]) |*boar| try testing.expect(boar.mood != .charge);
}

test "boar: a charge keeps its distance, and still gets three to the hunter" {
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
        herd.lessons = 3;
        var gored: [5]bool = @splat(false);
        // In the open, from two seconds into the charge.
        var gaps_m: f32 = 0;
        var gaps: f32 = 0;
        for (0..90 * HZ) |_| {
            const charging = herd.leader.order.kind == .charge;
            meadow.step();
            if (charging and herd.leader.order.kind != .charge) break;
            if (!charging) continue;
            for (players, 0..) |*player, index| {
                if (herd.boars[index].mood == .charge and melee.reaches(player, &meadow.hunter, &meadow.bvh) != null) gored[index] = true;
                var nearest = std.math.inf(f32);
                for (players, 0..) |*other, at| {
                    if (at == index or @abs(other.position.z() - player.position.z()) >= pawn.PLAYER_HEIGHT) continue;
                    nearest = @min(nearest, flatDistance(player.position, other.position));
                }
                try testing.expect(nearest > hog.TOUCH_M - 0.01);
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
