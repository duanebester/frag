//! One simulated duel: two bots with different styles, one per side of a
//! map, playing with the game's own movement, weapon and damage code.
//!
//! The VOPR's matches test the network, so one player hosts and the others
//! lag. That would bias every balance number, and a map cannot change it.
//! A duel has no network and treats both seats alike: both decide from the
//! same tick, both move, then both shoot at once. It touches no global
//! state, so many can run in parallel on different maps.
//!
//! Each life a bot is given a lane (a zone without a spawn in it) to fight
//! from, chosen evenly at random. What happens is credited to that lane,
//! even when the bot dies on the way there: the question is what choosing
//! the lane is worth.
//!
//! The bots are not good players. They stand in for people in the ways that
//! make a map matter: they see only what is in front of them and not behind
//! cover, react late, and miss more at range. When hurt they run to the
//! nearest place the other player cannot see, heal there, and come back.

const std = @import("std");
const assert = std.debug.assert;

const accel = @import("../core/bvh.zig");
const ai_bot = @import("../ai/bot.zig");
const decal = @import("../sim/decal_ring.zig");
const geom = @import("../geom/comptime.zig");
const input_state = @import("../game/input_state.zig");
const lagcomp = @import("../sim/systems/lagcomp.zig");
const limits = @import("../limits.zig");
const map_bake = @import("../geom/bake.zig");
const math = @import("../core/math.zig");
const pathing = @import("../ai/routes.zig");
const pawn = @import("../game/player.zig");
const rng = @import("../core/rng.zig");
const tracer = @import("../sim/tracer_ring.zig");
const vitals = @import("../sim/health.zig");
const weapons = @import("../sim/weapons.zig");

const HZ = limits.SIM_HZ;
const DT: f32 = 1.0 / @as(f32, HZ);
pub const DUEL_TICKS: u32 = 120 * HZ;
pub const MAX_LANES: u32 = 8;

/// Ticks between looks for the other player; 32 a second is plenty.
const LOOK_TICKS: u32 = 4;
/// Half the view: a player notices what is within 55 degrees of the
/// crosshair, about what a 16:9 screen shows.
const VIEW_COSINE: f32 = 0.574;
/// Between seeing someone and shooting at them.
const REACTION_TICKS: u32 = HZ / 4;
/// The aim trails the target by this much, so moving sideways helps.
const AIM_LAG_TICKS: u32 = 16;
/// Spread of the aim around the target. One degree keeps most shots on a
/// body at 15 m and about a third at 40 m.
const AIM_ERROR_RAD: f32 = 0.0175;
const AIM_DRIFT_TICKS: u32 = HZ / 4;
/// Being shot tells a player where the shooter is for this long.
const ALERT_TICKS: u32 = HZ;
const CHASE_REPLAN_TICKS: u32 = HZ / 2;
const STRAFE_DISTANCE_M: f32 = 6;
const HOLD_TICKS: u32 = 15 * HZ;
/// A hurt player looks for cover this far away, and looks again this often
/// while the other can still see it.
const COVER_REACH_TICKS: u32 = 3 * HZ;
const COVER_RETRY_TICKS: u32 = HZ / 2;
/// Candidate spots a holder compares before settling on the best view.
const HOLD_CHOICES: u32 = 12;
/// Grid of points on the floor that a place is tested against.
const VIEW_COLUMNS: u32 = 12;
const VIEW_ROWS: u32 = 8;

/// Dying sooner than this after spawning means having had no say in it: a
/// kill alone takes about two seconds. Meeting nobody for `CONTACT_LATE`
/// means having spent the time walking.
const QUICK_DEATH_TICKS: u32 = 5 * HZ;
const CONTACT_LATE_TICKS: u32 = 20 * HZ;

pub const Style = enum(u2) {
    /// Closes in on whoever it sees.
    rusher = 0,
    /// Fights while moving, and comes back by another lane after healing.
    flanker = 1,
    /// Finds the best spot in its lane, one with a wide view that shows
    /// little of itself, and waits there.
    holder = 2,
};
pub const STYLE_COUNT: u32 = 3;
/// A plan is what a player chooses for a life: a lane and a style.
pub const MAX_PLANS: u32 = MAX_LANES * STYLE_COUNT;
/// How often a side picks each plan. Weights need not add up to one.
pub const Mix = [MAX_PLANS]f32;

/// One style, every lane equally often.
pub fn styleMix(style: Style, lane_count: u32) Mix {
    assert(lane_count > 0);
    assert(lane_count <= MAX_LANES);
    var mix: Mix = @splat(0);
    for (0..lane_count) |lane| mix[lane * STYLE_COUNT + @backingInt(style)] = 1;
    return mix;
}

/// A map ready for duels. Shared by every thread and never written again.
pub const Ground = struct {
    pool: *map_bake.MapPool,
    map: *const geom.BakedMap,
    bvh: *accel.Bvh,
    routes: *pathing.Routes,
    /// How good each place is to hold: the share of the map it overlooks,
    /// less half the share that can hit its body.
    views: []f32,
    lanes: [MAX_LANES]u32,
    lane_count: u32,

    pub fn init(gpa: std.mem.Allocator, desc: *const map_bake.MapDesc) !Ground {
        const pool = try gpa.create(map_bake.MapPool);
        errdefer gpa.destroy(pool);
        const map = try map_bake.bake(pool, desc);

        const bvh = try gpa.create(accel.Bvh);
        errdefer gpa.destroy(bvh);
        accel.initInPlace(bvh);
        accel.buildFromMesh(bvh, map.vertices, map.indices);

        const routes = try gpa.create(pathing.Routes);
        errdefer gpa.destroy(routes);
        try pathing.explore(routes, map, bvh);
        // Spawns alternate sides, as `peerSpawnForSlot` already assumes.
        if (map.spawns.len % 2 != 0) return error.OddSpawnCount;
        if (!routes.report.sound(map)) return error.BrokenMap;

        const views = try gpa.alloc(f32, routes.count);
        errdefer gpa.free(views);
        measureViews(views, map, routes, bvh);

        var self: Ground = .{ .pool = pool, .map = map, .bvh = bvh, .routes = routes, .views = views, .lanes = undefined, .lane_count = 0 };
        for (map.zones, 0..) |*zone, index| {
            if (holdsSpawn(map, zone)) continue;
            if (self.lane_count == MAX_LANES) return error.TooManyLanes;
            self.lanes[self.lane_count] = @intCast(index);
            self.lane_count += 1;
        }
        if (self.lane_count == 0) return error.NoLanes;
        assert(self.views.len == self.routes.count);
        return self;
    }

    pub fn deinit(self: *Ground, gpa: std.mem.Allocator) void {
        assert(self.views.len == self.routes.count);
        assert(self.lane_count <= MAX_LANES);
        gpa.free(self.views);
        gpa.destroy(self.routes);
        gpa.destroy(self.bvh);
        gpa.destroy(self.pool);
        self.* = undefined;
    }
};

fn holdsSpawn(map: *const geom.BakedMap, zone: *const geom.Zone) bool {
    assert(map.spawns.len > 0);
    for (map.spawns) |spawn| {
        assert(spawn.isFinite());
        const inside_x = spawn.x() >= zone.bounds_min.x() and spawn.x() <= zone.bounds_max.x();
        const inside_y = spawn.y() >= zone.bounds_min.y() and spawn.y() <= zone.bounds_max.y();
        if (inside_x and inside_y) return true;
    }
    return false;
}

/// Look from every place at an even grid of points at chest height. The
/// explored places would not do as targets: they are not mirrored, so one
/// end of a mirrored tower looked better and the nearer side got it first.
fn measureViews(views: []f32, map: *const geom.BakedMap, routes: *const pathing.Routes, bvh: *const accel.Bvh) void {
    assert(views.len == routes.count);
    assert(views.len > 0);
    const eye = math.Vec3.init(0, 0, pawn.EYE_HEIGHT_FROM_CENTER);
    const size = map.bounds_max.sub(map.bounds_min);
    for (views, routes.positions[0..routes.count]) |*view, position| {
        var seen: u32 = 0;
        var exposed: u32 = 0;
        for (0..VIEW_COLUMNS) |column| for (0..VIEW_ROWS) |row| {
            const x = (@as(f32, @floatFromInt(column)) + 0.5) / VIEW_COLUMNS;
            const y = (@as(f32, @floatFromInt(row)) + 0.5) / VIEW_ROWS;
            const point = math.Vec3.init(map.bounds_min.x() + x * size.x(), map.bounds_min.y() + y * size.y(), pawn.PLAYER_HEIGHT * 0.5);
            seen += @intFromBool(clearBetween(bvh, position.add(eye), point));
            const chest = math.Vec3.init(0, 0, pawn.BODY_CENTER_Z_OFFSET_M);
            exposed += @intFromBool(clearBetween(bvh, point.add(eye), position.add(chest)));
        };
        view.* = (@as(f32, @floatFromInt(seen)) - 0.5 * @as(f32, @floatFromInt(exposed))) / (VIEW_COLUMNS * VIEW_ROWS);
    }
}

fn clearBetween(bvh: *const accel.Bvh, from: math.Vec3, to: math.Vec3) bool {
    assert(from.isFinite());
    assert(to.isFinite());
    const way = to.sub(from);
    const distance = way.length();
    if (distance < 0.1) return true;
    return !accel.traceRay(bvh, math.Ray.init(from, way.scale(1 / distance)), distance).hit;
}

pub const Lane = struct { ticks: u64 = 0, kills: u32 = 0, deaths: u32 = 0 };

pub const Outcome = struct {
    /// By side: 0 is the side of spawns 0, 2, ...; 1 of spawns 1, 3, ...
    kills: [2]u32 = .{ 0, 0 },
    lanes: [MAX_LANES]Lane = @splat(.{}),
    /// Kills by side 0's plan, side 1's plan and the winning side.
    clashes: [MAX_PLANS][MAX_PLANS][2]u8 = @splat(@splat(.{ 0, 0 })),
    /// Lives that met the other player, and those that took too long to.
    met: u32 = 0,
    met_late: u32 = 0,
    quick_deaths: u32 = 0,
    /// Times someone fell to half health, and times they healed fully.
    hurt: u32 = 0,
    recovered: u32 = 0,
};

const Fighter = struct {
    player: pawn.Player,
    weapon: weapons.Weapon,
    walker: pathing.Walker,
    random: rng.Rng,
    style: Style,
    side: u32,
    /// Index into `Ground.lanes`.
    lane: u32,
    /// Between reaching the lane and reaching the other side's spawn.
    in_lane: bool,
    hold_until: u32,
    /// 1 or -1: which way it turns and strafes first this life. A fixed
    /// way would suit one side of a mirrored map and hurt the other.
    handed: f32,
    /// Fell to half health and has not healed since.
    hurt: bool,
    /// Has somewhere to hide and is going there or waiting there.
    hiding: bool,
    cover_after: u32,
    /// Where the other player's eye was when last seen or felt.
    threat: math.Vec3,
    chase_after: u32,
    born: u32,
    met: bool,
    /// Tick the other player came into view, null while out of sight.
    seen_since: ?u32,
    /// Only the other player's head shows, so that is what to shoot at.
    head_only: bool,
    alert_until: u32,
    aim_error: [2]f32,
    trail: [AIM_LAG_TICKS]math.Vec3,
};

/// One thread's working memory, ~2 MiB. Heap-allocate it once and reuse it.
pub const Workspace = struct {
    fighters: [2]Fighter,
    mixes: [2]Mix,
    health: vitals.HealthState,
    planner: pathing.Planner,
    decals: decal.DecalRing,
    tracers: tracer.TracerRing,
    outcome: Outcome,
};

/// Play one duel. `mixes` are by side. Same arguments, same outcome.
pub fn run(space: *Workspace, ground: *const Ground, mixes: *const [2]Mix, seed: u64) Outcome {
    assert(ground.lane_count > 0);
    assert(ground.map.spawns.len % 2 == 0);
    vitals.healthInitInPlace(&space.health);
    decal.initInPlace(&space.decals);
    tracer.initInPlace(&space.tracers);
    space.outcome = .{};
    var state = seed;
    space.mixes = mixes.*;
    for (&space.fighters, mixes, 0..) |*fighter, *mix, side| {
        rng.initInPlace(&fighter.random, rng.splitMix64(&state));
        enter(fighter, ground, mix, @intCast(side), 1, null);
    }
    var t: u32 = 1;
    while (t <= DUEL_TICKS) : (t += 1) step(space, ground, t);
    return space.outcome;
}

fn enter(self: *Fighter, ground: *const Ground, mix: *const Mix, side: u32, t: u32, foe: ?*const Fighter) void {
    assert(side < 2);
    assert(t > 0);
    const per_side: u32 = @intCast(ground.map.spawns.len / 2);
    var index = rng.next_u32_below(&self.random, per_side);
    // Prefer a spawn the other player is not looking at from close by.
    if (foe) |other| for (0..per_side) |_| {
        const at = ground.map.spawns[index * 2 + side];
        const chest = math.Vec3.init(at.x(), at.y(), pawn.PLAYER_HEIGHT * 0.5);
        if (!clearBetween(ground.bvh, pawn.eyePosition(&other.player), chest)) break;
        index = (index + 1) % per_side;
    };
    const place = index * 2 + side;
    const yaw = if (ground.map.spawn_yaws.len > 0) ground.map.spawn_yaws[place] else 0;
    pawn.initInPlace(&self.player, ground.map.spawns[place], yaw);
    weapons.initInPlace(&self.weapon);
    self.walker.initInPlace();
    self.side = side;
    const plan = pickPlan(mix, &self.random);
    self.lane = plan / STYLE_COUNT;
    self.style = @fromBackingInt(@intCast(plan % STYLE_COUNT));
    assert(self.lane < ground.lane_count);
    self.in_lane = false;
    self.hold_until = 0;
    self.handed = if (rng.next_u32_below(&self.random, 2) == 0) 1 else -1;
    self.hurt = false;
    self.hiding = false;
    self.cover_after = 0;
    self.threat = self.player.position;
    self.chase_after = 0;
    self.born = t;
    self.met = false;
    self.seen_since = null;
    self.head_only = false;
    self.alert_until = 0;
    self.aim_error = .{ 0, 0 };
    self.trail = @splat(self.player.position);
}

fn pickPlan(mix: *const Mix, random: *rng.Rng) u32 {
    var total: f32 = 0;
    var last: u32 = 0;
    for (mix, 0..) |weight, plan| {
        assert(weight >= 0);
        if (weight > 0) last = @intCast(plan);
        total += weight;
    }
    assert(total > 0);
    var left = rng.next_f32(random) * total;
    for (mix, 0..) |weight, plan| {
        if (weight == 0) continue;
        if (left < weight) return @intCast(plan);
        left -= weight;
    }
    return last; // Rounding used up the total.
}

fn step(space: *Workspace, ground: *const Ground, t: u32) void {
    assert(t > 0);
    const fighters = &space.fighters;
    vitals.regenerate(&space.health, t);
    for (fighters, 0..) |*fighter, side| {
        if (!vitals.isRespawnReady(&space.health, @intCast(side), t)) continue;
        enter(fighter, ground, &space.mixes[side], @intCast(side), t, &fighters[1 - side]);
        vitals.completeRespawn(&space.health, @intCast(side));
    }
    // Both decide before either moves, so neither seat has the last word.
    var commands: [2]input_state.FrameCommand = @splat(input_state.zero_command);
    var alive: [2]bool = undefined;
    for (&alive, 0..) |*living, side| living.* = vitals.isAlive(&space.health, @intCast(side));
    for (fighters, 0..) |*fighter, side| {
        if (!alive[side]) continue;
        const foe = &fighters[1 - side];
        look(space, ground, fighter, if (alive[1 - side]) foe else null, t);
        commands[side] = decide(space, ground, fighter, foe, space.health.hp[side], t);
        space.outcome.lanes[fighter.lane].ticks += 1;
    }
    for (fighters, &commands, alive) |*fighter, *command, living| {
        if (living) pawn.update(&fighter.player, command, DT, ground.bvh);
        fighter.trail[t % AIM_LAG_TICKS] = fighter.player.position;
    }
    var shots: [2]weapons.UpdateOutputs = undefined;
    for (&shots, 0..) |*shot, side| {
        if (alive[side]) shoot(space, ground, side, alive[1 - side], &commands[side], t, shot) else shot.last_shot_kind = .miss;
    }
    for (&shots, 0..) |*shot, side| {
        if (shot.last_shot_kind == .capsule) land(space, @intCast(side), shot.last_shot_region, t);
    }
}

fn shoot(space: *Workspace, ground: *const Ground, side: usize, foe_alive: bool, command: *const input_state.FrameCommand, t: u32, out: *weapons.UpdateOutputs) void {
    assert(side < 2);
    var volumes: [limits.MAX_HIT_CAPSULES]weapons.CapsuleTarget = undefined;
    var count: u32 = 0;
    if (foe_alive) lagcomp.appendPlayerHitboxes(&volumes, &count, space.fighters[1 - side].player.position, @intCast(1 - side));
    weapons.update(&space.fighters[side].weapon, .{
        .player = &space.fighters[side].player,
        .cmd = command,
        .bvh = ground.bvh,
        .tick_index = t,
        .capsules = volumes[0..count],
    }, .{ .decals = &space.decals, .tracers = &space.tracers }, out);
    assert(out.last_shot_kind != .capsule or foe_alive);
}

/// Apply one hit by `side` and keep the books.
fn land(space: *Workspace, side: u8, region: weapons.HitRegion, t: u32) void {
    assert(side < 2);
    assert(t > 0);
    const target = 1 - side;
    const damage = switch (region) {
        .head => vitals.headshotDamage(&space.health, target),
        .body => vitals.DAMAGE_PER_HIT,
    };
    const victim = &space.fighters[target];
    victim.alert_until = t + ALERT_TICKS;
    victim.threat = pawn.eyePosition(&space.fighters[side].player);
    meet(&space.outcome, victim, t);
    if (vitals.applyDamage(&space.health, target, damage, t) != .killed) return;
    space.outcome.kills[side] += 1;
    if (t - victim.born < QUICK_DEATH_TICKS) space.outcome.quick_deaths += 1;
    space.outcome.lanes[space.fighters[side].lane].kills += 1;
    space.outcome.lanes[victim.lane].deaths += 1;
    // A kill takes seconds and a respawn four, so a duel has far below 255.
    space.outcome.clashes[planOf(&space.fighters[0])][planOf(&space.fighters[1])][side] += 1;
}

fn planOf(self: *const Fighter) u32 {
    assert(self.lane < MAX_LANES);
    const plan = self.lane * STYLE_COUNT + @backingInt(self.style);
    assert(plan < MAX_PLANS);
    return plan;
}

fn meet(outcome: *Outcome, self: *Fighter, t: u32) void {
    assert(t >= self.born);
    if (self.met) return;
    self.met = true;
    outcome.met += 1;
    if (t - self.born > CONTACT_LATE_TICKS) outcome.met_late += 1;
}

/// Update what this fighter can see. `foe` is null while it is dead.
fn look(space: *Workspace, ground: *const Ground, self: *Fighter, foe: ?*const Fighter, t: u32) void {
    assert(t > 0);
    const other = foe orelse {
        self.seen_since = null;
        return;
    };
    if (t % LOOK_TICKS != 0) return;
    const eye = pawn.eyePosition(&self.player);
    const chest = pawn.bodyCenterPosition(&other.player);
    const way = chest.sub(eye);
    const distance = @max(way.length(), 0.01);
    assert(std.math.isFinite(distance));
    const facing = pawn.lookDirection(&self.player).dot(way) >= VIEW_COSINE * distance;
    const noticed = facing or t < self.alert_until;
    const body = noticed and clearBetween(ground.bvh, eye, chest);
    const visible = body or (noticed and clearBetween(ground.bvh, eye, pawn.eyePosition(&other.player)));
    if (!visible) {
        self.seen_since = null;
        return;
    }
    self.head_only = !body;
    self.threat = pawn.eyePosition(&other.player);
    if (self.seen_since == null) self.seen_since = t;
    meet(&space.outcome, self, t);
}

fn decide(space: *Workspace, ground: *const Ground, self: *Fighter, foe: *const Fighter, hp: u16, t: u32) input_state.FrameCommand {
    assert(hp > 0);
    assert(self.lane < ground.lane_count);
    const engaged = self.seen_since != null;
    const push = travel(space, ground, self, foe, hp, t);
    var command = input_state.zero_command;
    if (engaged) {
        const aim = ai_bot.aimAt(&self.player, aimPoint(self, foe, t));
        command.mouse_delta_x = aim.dx;
        command.mouse_delta_y = aim.dy;
        if (t - self.seen_since.? >= REACTION_TICKS) command.fire = aim.fire;
    } else {
        const aim = ai_bot.aimAt(&self.player, pawn.eyePosition(&self.player).add(watch(ground, self, foe, push, t)));
        // Turn at a third of the speed of a snap onto a target.
        command.mouse_delta_x = aim.dx / 3;
        command.mouse_delta_y = aim.dy / 3;
    }
    pathing.steerCommand(&command, &self.player, push);
    return command;
}

/// Where to look when nobody is in view, as an offset from the eye.
fn watch(ground: *const Ground, self: *const Fighter, foe: *const Fighter, push: pathing.Steer, t: u32) math.Vec3 {
    assert(ground.map.spawns.len > 1);
    if (t < self.alert_until) return foe.player.position.sub(self.player.position).add(math.Vec3.init(0, 0, 0.01));
    if (self.hiding) return self.threat.sub(pawn.eyePosition(&self.player)).add(math.Vec3.init(0, 0, 0.01));
    if (push.x != 0 or push.y != 0) return math.Vec3.init(push.x * 10, push.y * 10, 0);
    // Standing still: sweep across the way the other side has to come.
    const spawns = ground.map.spawns;
    const middle = spawns[1 - self.side].add(spawns[spawns.len - 1 - self.side]).scale(0.5);
    const centre = std.math.atan2(middle.y() - self.player.position.y(), middle.x() - self.player.position.x());
    const sweep = @sin(@as(f32, @floatFromInt(t - self.born)) * DT * 1.5) * self.handed;
    assert(std.math.isFinite(centre));
    return math.Vec3.init(@cos(centre + sweep) * 10, @sin(centre + sweep) * 10, -0.05 * @max(self.player.position.z() - 1, 0) * 10);
}

fn aimPoint(self: *Fighter, foe: *const Fighter, t: u32) math.Vec3 {
    if (t % AIM_DRIFT_TICKS == 0) {
        // Two uniform draws make a triangular spread, close to a normal one.
        for (&self.aim_error) |*value| {
            value.* = AIM_ERROR_RAD * 1.22 * (rng.next_range_f32(&self.random, -1, 1) + rng.next_range_f32(&self.random, -1, 1));
        }
    }
    const height: f32 = if (self.head_only) pawn.HEAD_CENTER_Z_OFFSET_M else pawn.BODY_CENTER_Z_OFFSET_M;
    const seen = foe.trail[(t + 1) % AIM_LAG_TICKS].add(math.Vec3.init(0, 0, height));
    const way = seen.sub(pawn.eyePosition(&self.player));
    const distance = way.length();
    const flat = @max(@sqrt(way.x() * way.x() + way.y() * way.y()), 0.01);
    assert(std.math.isFinite(distance));
    assert(flat > 0);
    const side = math.Vec3.init(-way.y() / flat, way.x() / flat, 0).scale(self.aim_error[0] * distance);
    return seen.add(side).add(math.Vec3.init(0, 0, self.aim_error[1] * distance));
}

/// Notice being hurt and being healed again.
fn checkHealth(space: *Workspace, ground: *const Ground, self: *Fighter, hp: u16, t: u32) void {
    assert(hp > 0);
    assert(hp <= vitals.MAX_HP);
    if (!self.hurt) {
        if (hp > vitals.MAX_HP / 2) return;
        self.hurt = true;
        space.outcome.hurt += 1;
        return;
    }
    if (hp < vitals.MAX_HP) return;
    self.hurt = false;
    self.hiding = false;
    space.outcome.recovered += 1;
    self.walker.goal = null;
    self.hold_until = t; // A holder leaves its cover for another spot.
    if (self.style != .flanker) return;
    if (anotherLane(ground, self)) |goal| self.walker.setGoal(goal, &self.random);
}

/// The way to cover, or null to fight on because there is none in reach.
fn retreat(space: *Workspace, ground: *const Ground, self: *Fighter, t: u32) ?pathing.Steer {
    assert(self.hurt);
    const engaged = self.seen_since != null;
    // Turning away from someone this close only helps them.
    if (engaged and self.threat.sub(self.player.position).length() < STRAFE_DISTANCE_M) {
        self.hiding = false;
        return null;
    }
    if ((engaged or !self.hiding) and t >= self.cover_after) {
        self.cover_after = t + COVER_RETRY_TICKS;
        const place = findCover(space, ground, self);
        self.hiding = place != null;
        if (place) |goal| self.walker.setGoal(goal, &self.random);
    }
    if (!self.hiding) return null;
    assert(self.walker.goal != null);
    var push = pathing.steer(&self.walker, &space.planner, ground.routes, &self.player);
    push.arrived = false; // Arriving at cover is not arriving at the lane.
    return push;
}

/// The place out of the threat's sight that takes least time to reach.
fn findCover(space: *Workspace, ground: *const Ground, self: *const Fighter) ?u32 {
    assert(self.threat.isFinite());
    const ticks = pathing.reach(&self.walker, &space.planner, ground.routes, self.player.position, COVER_REACH_TICKS);
    assert(ticks.len == ground.routes.count);
    var best: ?u32 = null;
    var nearest: u32 = COVER_REACH_TICKS;
    for (ticks, 0..) |cost, place| {
        if (cost >= nearest) continue;
        if (!hiddenFrom(ground.bvh, self.threat, ground.routes.positions[place])) continue;
        nearest = cost;
        best = @intCast(place);
    }
    return best;
}

/// Whether head and both shoulders of a player at `position` are covered.
fn hiddenFrom(bvh: *const accel.Bvh, eye: math.Vec3, position: math.Vec3) bool {
    assert(eye.isFinite());
    const way = position.sub(eye);
    const flat = @max(@sqrt(way.x() * way.x() + way.y() * way.y()), 0.01);
    assert(std.math.isFinite(flat));
    const shoulder = math.Vec3.init(-way.y() / flat, way.x() / flat, 0).scale(pawn.PLAYER_RADIUS);
    if (clearBetween(bvh, eye, position.add(math.Vec3.init(0, 0, pawn.HEAD_CENTER_Z_OFFSET_M)))) return false;
    return !clearBetween(bvh, eye, position.add(shoulder)) and !clearBetween(bvh, eye, position.sub(shoulder));
}

/// Close up, everyone moves sideways to be harder to hit.
fn sidestep(self: *const Fighter, foe: *const Fighter, t: u32) ?pathing.Steer {
    assert(self.seen_since != null);
    const way = foe.player.position.sub(self.player.position);
    const flat = @sqrt(way.x() * way.x() + way.y() * way.y());
    assert(std.math.isFinite(flat));
    if (flat >= STRAFE_DISTANCE_M or flat <= 0.5) return null;
    const turn: f32 = if ((t / (HZ / 2)) % 2 == 0) self.handed else -self.handed;
    return .{ .x = -way.y() / flat * turn, .y = way.x() / flat * turn, .jump = false, .arrived = false };
}

/// Where to go. Styles differ mostly here.
fn travel(space: *Workspace, ground: *const Ground, self: *Fighter, foe: *const Fighter, hp: u16, t: u32) pathing.Steer {
    assert(hp <= vitals.MAX_HP);
    const still: pathing.Steer = .{ .x = 0, .y = 0, .jump = false, .arrived = false };
    checkHealth(space, ground, self, hp, t);
    if (self.hurt) if (retreat(space, ground, self, t)) |push| return push;
    const engaged = self.seen_since != null;
    if (engaged) if (sidestep(self, foe, t)) |push| return push;
    switch (self.style) {
        .rusher => if (engaged) {
            if (t >= self.chase_after) if (pathing.placeAt(ground.routes, foe.player.position)) |place| {
                self.chase_after = t + CHASE_REPLAN_TICKS;
                self.walker.setGoal(place, &self.random);
            };
        },
        .flanker => {},
        // Driven off its spot, it picks another once it has healed.
        .holder => if (self.in_lane and !self.hurt and self.walker.goal == null and t < self.hold_until) return still,
    }
    if (self.walker.goal == null) pickGoal(ground, self);
    const push = pathing.steer(&self.walker, &space.planner, ground.routes, &self.player);
    if (push.arrived) {
        self.walker.goal = null;
        // Attackers go back and forth between the lane and the enemy.
        self.in_lane = self.style == .holder or !self.in_lane;
        self.hold_until = t + HOLD_TICKS;
    }
    return push;
}

/// The lane first. After that a holder looks for another spot in it, and
/// the others push on to the enemy's spawn: in a duel both players know
/// which side the other comes from.
fn pickGoal(ground: *const Ground, self: *Fighter) void {
    assert(self.walker.goal == null);
    assert(ground.map.zones.len > 0);
    const lane = ground.lanes[self.lane];
    var goal: ?u32 = null;
    if (self.style == .holder) {
        for (0..HOLD_CHOICES) |_| {
            const place = pathing.pickPlace(ground.routes, ground.map, lane, &self.random) orelse break;
            if (goal == null or ground.views[place] > ground.views[goal.?]) goal = place;
        }
    } else if (self.in_lane) {
        const pick = rng.next_u32_below(&self.random, @intCast(ground.map.spawns.len / 2));
        goal = ground.routes.spawn_places[pick * 2 + 1 - self.side];
    } else goal = pathing.pickPlace(ground.routes, ground.map, lane, &self.random);
    self.walker.setGoal(goal.?, &self.random); // `sound` proved every zone reachable.
}

fn anotherLane(ground: *const Ground, self: *Fighter) ?u32 {
    assert(ground.lane_count > 0);
    assert(self.lane < ground.lane_count);
    const offset = if (ground.lane_count == 1) 0 else 1 + rng.next_u32_below(&self.random, ground.lane_count - 1);
    const zone = ground.lanes[(self.lane + offset) % ground.lane_count];
    return pathing.pickPlace(ground.routes, ground.map, zone, &self.random);
}
