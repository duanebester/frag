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
//! make a map matter; `frag/ai/tactics.zig` explains how they fight.

const std = @import("std");
const assert = std.debug.assert;

const accel = @import("../core/bvh.zig");
const bodies = @import("../sim/systems/bodies.zig");
const decal = @import("../sim/decal_ring.zig");
const geom = @import("../geom/comptime.zig");
const input_state = @import("../game/input_state.zig");
const lagcomp = @import("../sim/systems/lagcomp.zig");
const melee = @import("../sim/systems/melee.zig");
const limits = @import("../limits.zig");
const map_bake = @import("../geom/bake.zig");
const math = @import("../core/math.zig");
const pathing = @import("../frag/ai/routes.zig");
const tactics = @import("../frag/ai/tactics.zig");
const pawn = @import("../game/player.zig");
const rng = @import("../core/rng.zig");
const tracer = @import("../sim/tracer_ring.zig");
const vitals = @import("../sim/health.zig");
const weapons = @import("../sim/weapons.zig");

const HZ = limits.SIM_HZ;
const DT: f32 = 1.0 / @as(f32, HZ);
pub const DUEL_TICKS: u32 = 120 * HZ;

/// Dying sooner than this after spawning means having had no say in it: a
/// kill alone takes about two seconds. Meeting nobody for `CONTACT_LATE`
/// means having spent the time walking.
const QUICK_DEATH_TICKS: u32 = 5 * HZ;
const CONTACT_LATE_TICKS: u32 = 20 * HZ;

const STYLE_COUNT = tactics.STYLE_COUNT;
const Style = tactics.Style;
/// A plan is what a player chooses for a life: a lane and a style.
pub const MAX_PLANS: u32 = limits.MAX_LANES * STYLE_COUNT;
/// How often a side picks each plan. Weights need not add up to one.
pub const Mix = [MAX_PLANS]f32;

/// One style, every lane equally often.
pub fn styleMix(style: Style, lane_count: u32) Mix {
    assert(lane_count > 0);
    assert(lane_count <= limits.MAX_LANES);
    var mix: Mix = @splat(0);
    for (0..lane_count) |lane| mix[lane * STYLE_COUNT + @backingInt(style)] = 1;
    return mix;
}

/// A map ready for duels. Shared by every thread and never written again.
pub const Ground = struct {
    pool: *map_bake.MapPool,
    bvh: *accel.Bvh,
    known: tactics.Ground,

    pub fn init(gpa: std.mem.Allocator, desc: *const map_bake.MapDesc) !Ground {
        assert(desc.spawns.len > 0);
        const pool = try gpa.create(map_bake.MapPool);
        errdefer gpa.destroy(pool);
        const map = try map_bake.bake(pool, desc);

        const bvh = try gpa.create(accel.Bvh);
        errdefer gpa.destroy(bvh);
        geom.buildTree(bvh, map);
        assert(bvh.tri_count > 0);
        return .{ .pool = pool, .bvh = bvh, .known = try tactics.Ground.init(gpa, map, bvh) };
    }

    pub fn deinit(self: *Ground, gpa: std.mem.Allocator) void {
        assert(self.known.map == &self.pool.map);
        assert(self.known.bvh == self.bvh);
        self.known.deinit(gpa);
        gpa.destroy(self.bvh);
        gpa.destroy(self.pool);
        self.* = undefined;
    }
};

pub const Lane = struct { ticks: u64 = 0, kills: u32 = 0, deaths: u32 = 0 };

pub const Outcome = struct {
    /// By side: 0 is the side of spawns 0, 2, ...; 1 of spawns 1, 3, ...
    kills: [2]u32 = .{ 0, 0 },
    lanes: [limits.MAX_LANES]Lane = @splat(.{}),
    /// Kills by side 0's plan, side 1's plan and the winning side.
    clashes: [MAX_PLANS][MAX_PLANS][2]u8 = @splat(@splat(.{ 0, 0 })),
    /// Lives that met the other player, and those that took too long to.
    met: u32 = 0,
    met_late: u32 = 0,
    quick_deaths: u32 = 0,
    /// Times someone lost their whole shield, and times they healed fully.
    hurt: u32 = 0,
    recovered: u32 = 0,
};

const Fighter = struct {
    player: pawn.Player,
    weapon: weapons.Weapon,
    mind: tactics.Mind,
    met: bool,
    trail: [tactics.AIM_LAG_TICKS]math.Vec3,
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
    assert(ground.known.lane_count > 0);
    assert(ground.known.map.spawns.len % 2 == 0);
    vitals.healthInitInPlace(&space.health);
    decal.initInPlace(&space.decals);
    tracer.initInPlace(&space.tracers);
    space.outcome = .{};
    var state = seed;
    space.mixes = mixes.*;
    space.planner.initInPlace(limits.MAX_ROUTE_PLACES);
    for (&space.fighters, mixes, 0..) |*fighter, *mix, side| {
        rng.initInPlace(&fighter.mind.random, rng.splitMix64(&state));
        enter(fighter, &ground.known, mix, @intCast(side), 1, null);
    }
    var t: u32 = 1;
    while (t <= DUEL_TICKS) : (t += 1) step(space, &ground.known, t);
    return space.outcome;
}

fn enter(self: *Fighter, ground: *const tactics.Ground, mix: *const Mix, side: u32, t: u32, foe: ?*const Fighter) void {
    assert(side < 2);
    assert(t > 0);
    const per_side: u32 = @intCast(ground.map.spawns.len / 2);
    var index = rng.next_u32_below(&self.mind.random, per_side);
    // Prefer a spawn the other player is not looking at from close by.
    if (foe) |other| for (0..per_side) |_| {
        const chest = pawn.standingAt(ground.map.spawns[index * 2 + side]);
        if (!tactics.clearBetween(ground.bvh, pawn.eyePosition(&other.player), chest)) break;
        index = (index + 1) % per_side;
    };
    const place = index * 2 + side;
    const yaw = if (ground.map.spawn_yaws.len > 0) ground.map.spawn_yaws[place] else 0;
    pawn.initInPlace(&self.player, ground.map.spawns[place], yaw);
    weapons.initInPlace(&self.weapon);
    const plan = pickPlan(mix, &self.mind.random);
    assert(plan / STYLE_COUNT < ground.lane_count);
    self.mind.enter(self.player.position, .{
        .lane = plan / STYLE_COUNT,
        .style = @fromBackingInt(@intCast(plan % STYLE_COUNT)),
        .side = side,
    }, t);
    self.met = false;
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

fn step(space: *Workspace, ground: *const tactics.Ground, t: u32) void {
    assert(t > 0);
    const fighters = &space.fighters;
    vitals.regenerate(&space.health, t, 0);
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
        const was_hurt = fighter.mind.hurt;
        commands[side] = fighter.mind.think(&.{
            .ground = ground,
            .planner = &space.planner,
            .me = &fighter.player,
            .hp = space.health.hp[side],
            .foe = &foe.player,
            .foe_alive = alive[1 - side],
            .foe_lagged = foe.trail[(t + 1) % tactics.AIM_LAG_TICKS],
            .rounds = fighter.weapon.rounds,
            .reloading = weapons.reloadAge(&fighter.weapon) != null,
            .danger = null,
            .t = t,
        });
        if (fighter.mind.seen_since != null) meet(&space.outcome, fighter, t);
        if (fighter.mind.hurt and !was_hurt) space.outcome.hurt += 1;
        if (was_hurt and !fighter.mind.hurt) space.outcome.recovered += 1;
        space.outcome.lanes[fighter.mind.lane].ticks += 1;
    }
    for (fighters, &commands, alive, 0..) |*fighter, *command, living, side| {
        const before = fighter.player.position;
        if (living) pawn.update(&fighter.player, command, DT, ground.bvh);
        if (living and alive[1 - side]) bodies.block(&fighter.player, before, &.{.{ .position = fighters[1 - side].player.position }}, ground.bvh);
        weapons.holsterForSwing(&fighter.weapon, command, &fighter.player);
        fighter.trail[t % tactics.AIM_LAG_TICKS] = fighter.player.position;
    }
    var shots: [2]weapons.UpdateOutputs = undefined;
    for (&shots, 0..) |*shot, side| {
        if (alive[side]) shoot(space, ground, side, alive[1 - side], &commands[side], t, shot) else shot.last_shot_kind = .miss;
    }
    // Judged before anything lands, so neither seat swings first.
    var swings: [2]bool = undefined;
    for (&swings, 0..) |*swing, side| {
        swing.* = alive[0] and alive[1] and melee.reaches(&fighters[side].player, &fighters[1 - side].player, ground.bvh) != null;
    }
    for (&shots, swings, 0..) |*shot, swing, index| {
        const side: u8 = @intCast(index);
        const hp = space.health.hp[1 - side];
        if (hp == 0) continue;
        if (swing) {
            fighters[side].player.melee_spent = true;
            land(space, side, melee.damageTo(hp), t);
        } else if (shot.last_shot_kind == .capsule) land(space, side, switch (shot.last_shot_region) {
            .head => vitals.headshotDamage(&space.health, 1 - side),
            .body => vitals.DAMAGE_PER_HIT,
        }, t);
    }
}

fn shoot(space: *Workspace, ground: *const tactics.Ground, side: usize, foe_alive: bool, command: *const input_state.FrameCommand, t: u32, out: *weapons.UpdateOutputs) void {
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
fn land(space: *Workspace, side: u8, damage: u16, t: u32) void {
    assert(side < 2);
    assert(t > 0);
    const target = 1 - side;
    const victim = &space.fighters[target];
    victim.mind.feel(pawn.eyePosition(&space.fighters[side].player), t);
    meet(&space.outcome, victim, t);
    if (vitals.applyDamage(&space.health, target, damage, t) != .killed) return;
    space.outcome.kills[side] += 1;
    if (t - victim.mind.born < QUICK_DEATH_TICKS) space.outcome.quick_deaths += 1;
    space.outcome.lanes[space.fighters[side].mind.lane].kills += 1;
    space.outcome.lanes[victim.mind.lane].deaths += 1;
    // A kill takes seconds and a respawn four, so a duel has far below 255.
    space.outcome.clashes[planOf(&space.fighters[0])][planOf(&space.fighters[1])][side] += 1;
}

fn planOf(self: *const Fighter) u32 {
    assert(self.mind.lane < limits.MAX_LANES);
    const plan = self.mind.lane * STYLE_COUNT + @backingInt(self.mind.style);
    assert(plan < MAX_PLANS);
    return plan;
}

fn meet(outcome: *Outcome, self: *Fighter, t: u32) void {
    assert(t >= self.mind.born);
    if (self.met) return;
    self.met = true;
    outcome.met += 1;
    if (t - self.mind.born > CONTACT_LATE_TICKS) outcome.met_late += 1;
}
