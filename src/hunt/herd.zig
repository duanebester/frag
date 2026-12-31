//! What hogs do on the hog field: graze, wander along the lanes, ram what the
//! farm left there and bolt, and, once the herd has learned to (`orders.zig`),
//! hide behind bales, raid and charge.
//!
//! A hog sits in a player's slot and presses a player's keys, so movement,
//! shots and respawns are the same code as for everybody else. It needs none
//! of what `squad.zig` knows about cover and routes: the field is open, and a
//! few rays keep it off the hedge, the bales and the trees.
//!
//! Its head follows its pitch (`hog.dipOf`), so looking down is grazing.

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

const accel = @import("../core/bvh.zig");
const counsels = @import("counsel.zig");
const farms = @import("farm.zig");
const bodies = @import("../sim/systems/bodies.zig");
const anatomy = @import("hog.zig");
const hog_field = @import("hog_field.zig");
const input_state = @import("../game/input_state.zig");
const limits = @import("../limits.zig");
const log = @import("../core/log.zig");
const match = @import("../game/match.zig");
const math = @import("../core/math.zig");
const melee = @import("../sim/systems/melee.zig");
const memories = @import("memory.zig");
const orders = @import("orders.zig");
const pawn = @import("../game/player.zig");
const plans = @import("plan.zig");
const peers = @import("../sim/peer_players.zig");
const rng = @import("../core/rng.zig");
const trails = @import("trail.zig");
const vitals = @import("../sim/health.zig");
const weapons = @import("../sim/weapons.zig");

const HZ = limits.SIM_HZ;
/// Turning and aiming take longer with a phone in the hands than with a mouse.
/// The numbers that depend on it make an attack on a phone easier to stop.
const ON_PHONE = builtin.target.os.tag == .ios;
/// Shares of a player's run.
const AMBLE: f32 = 0.22;
const TROT: f32 = 0.45;
const TURN_RAD_S: f32 = 1.8;
const BOLT_TURN_RAD_S: f32 = 5.0;
const NOD_RAD_S: f32 = 1.4;
/// A bullet this close to a hog frightens it, and so does a hunter.
const NEAR_MISS_M: f32 = 5;
/// From a gun with a suppressor it hears only the bullet, and only this close.
const QUIET_MISS_M: f32 = 1.5;
/// A hog minds a hunter with a suppressor as if he were this much farther off
/// than one it can hear. So one who shoots loud can drive the herd to another
/// who does not.
const QUIET_M: f32 = 30;
const HUNTER_NEAR_M: f32 = 9;
/// How far shots are followed. Past the far hedge there is no hog.
const SHOT_REACH_M: f32 = 140;
const ARRIVED_M: f32 = 1.2;
/// Farther than this, a calm hog trots.
const FAR_M: f32 = 14;
/// A hunter on foot this close makes a hog turn on him instead. Farther off
/// than it would flee from, or he could walk up to each and shoot it.
const FIGHT_M: f32 = 16;
/// From here it comes to the aid of one that fights already, or when he wounds
/// it. A hog alone is an easy target, and three from different sides are not.
const FIGHT_JOIN_M: f32 = 35;
/// It gives up when he got this far away.
const FIGHT_LOST_M: f32 = 45;
/// Share of a player's run. Nobody gets away from it by walking backwards.
const FIGHT_PACE: f32 = if (ON_PHONE) 1.1 else 1.45;
/// A wounded hog gets no faster than this share of a player's run, whatever it
/// does. A hunter who hit it once can then hit it again, or walk away from it.
const LIMP: f32 = 0.5;
/// Before it goes for him, a hog squeals and lowers its head for this long, so
/// that he can turn around. The nod is quick, or he would not see it.
const WARN_TICKS: u32 = 3 * HZ / 4;
const WARN_NOD_RAD_S: f32 = 5;
/// It throws itself at him from here. The dash covers the last metre.
const FIGHT_DASH_M: f32 = 2.7;
/// It swerves on its way to him, by this angle and this often, and runs
/// straight for the last part. Only a little: a hog that darted from side to
/// side did not look like one, and was no fun to shoot at.
const SWERVE_RAD: f32 = 0.2;
const SWERVE_TICKS: u32 = 5 * HZ / 4;
const SWERVE_FROM_M: f32 = 4;
/// A hog runs at least this far before it calms down.
const BOLT_M: f32 = 20;
/// Longest anyone keeps at one goal, in case it cannot be reached.
const GOAL_TICKS: u32 = 40 * HZ;
/// How often a hog looks for something in its way, and how far.
const FEEL_TICKS: u32 = 8;
const FEEL_M: f32 = 3;
/// Half as wide as the rays that feel ahead are apart, about a shoulder.
const SHOULDER_M: f32 = 0.5;
/// Below the top of a bale, which is the lowest thing in the way.
const FEEL_HEIGHT_M: f32 = 0.6;
/// Farther than anyone moves in a tick, so the hog was put somewhere.
const TELEPORT_M: f32 = 1.5;
/// A hog that got less far than this in a second is stuck.
const STUCK_M: f32 = 0.3;
const GOAL_TRIES: u32 = 8;

/// From the middle of a bale to the middle of the hog behind it. Its snout
/// almost touches the hay.
const COVER_M: f32 = 2.0;
/// This close to that spot it counts as hidden.
const HIDDEN_M: f32 = 1.0;
/// A hog slows down over this distance, so it does not overshoot.
const BRAKE_M: f32 = 2.5;
/// How often the herd thinks, and how long it leaves the model alone.
const THINK_TICKS: u32 = HZ / 2;
const COUNSEL_TICKS: u32 = 3 * HZ;
/// Two who stand on the same floor, or almost.
const LEVEL_M: f32 = 1.0;
/// Where a charge comes round the stand, and where it turns up the ramp.
const CORNER_X: f32 = 4.5;
const CORNER_Y: f32 = -9;
/// Nearer to the south hedge than this, a hog is beside the stand or on it.
const STAND_Y: f32 = 4;
/// The middle of a hog that has left the ground for the stand.
const ALOFT_Z: f32 = 2;
const RAMP_FOOT_Y: f32 = hog_field.RAMP.foot_y - 1.2;

/// No more than this many raid at once, and one more for every two skills. The
/// others wait in cover. Without more raiders an old herd would do worse than a
/// young one, because it attacks sooner and so loses its hogs sooner.
const RAIDERS: u32 = 4;
/// No more than this many charge or fight at once. The others stay in cover
/// or run, so the hunter never meets the whole herd.
const CHARGERS_MAX: u32 = if (ON_PHONE) 2 else 3;
/// Hogs that charge keep this far apart where they have the room, and one
/// that follows another stops at the shorter distance. A line of them up the
/// ramp then gives the hunter a target at a time.
const SPACE_M: f32 = 4;
const HOLD_M: f32 = 2.4;
/// How far beside the hunter the second and the third attack from. In reach,
/// and clear of the first.
const FLANK_M: f32 = 1.6;
/// So close to the top of the ramp, a hog already picks its side.
const NEAR_LEVEL_M: f32 = 0.4;
/// A hunter must be this much nearer before a hog minds them instead.
const SWITCH_M: f32 = 5;
/// A hog runs this much farther to a hunter for each other that charges the
/// one who is nearer.
const CROWD_M: f32 = 15;
/// How strongly they veer from each other, against the pull of the goal.
const VEER: f32 = 1.5;

/// The herd also learns with time, one lesson in this many seconds. If only
/// losses taught it, a herd that hides well would do nothing else all night.
const LESSON_S: u32 = 120;
/// How often a naive hog that sets off goes for one of the farm's goods.
const PEST_SHARE: f32 = 0.03;
/// From the middle of a hog to the middle of what it rams. Its dash covers
/// the rest.
const RAM_M: f32 = 1.9;
/// From here on nothing but the good itself is in the way, because the plan
/// keeps bales and trees farther off.
const CLOSING_M: f32 = 4.2;
/// How far beyond the middle of a good the second hog aims.
const BESIDE_M: f32 = 1.8;
/// How far into a swing it hits, and the pause until the next one.
const RAM_AGE: u8 = 10;
const RAM_TICKS: u32 = 6 * HZ / 5;
/// More than this many at one good would be in each other's way.
const SHARE_MAX: u32 = 2;

/// The boss takes no orders and fears nobody. It runs at this share of a
/// player's run, wounded or not. At half of that it was an easy target.
const BOSS_PACE: f32 = 0.95;
/// It rams a good this often, broken or not, and then charges a hunter,
/// up on the stand as well. After that it is another good's turn. One that only
/// wrecked the farm could be shot at in peace.
const BOSS_STAY: u8 = 2;
/// Longest that one charge takes, which is enough to cross the field, and how
/// long it keeps at a hunter it has reached.
const BOSS_CHARGE_TICKS: u32 = 20 * HZ;
const BOSS_MAUL_TICKS: u32 = 3 * HZ;
/// A hunter on foot this close makes it turn on him at any time.
const BOSS_FIGHT_M: f32 = 30;
/// It is longer than the others, and each of its rams counts double, because it
/// spends half of its time on the hunters.
const BOSS_RAM_M: f32 = 2.6;
const BOSS_RAMS: u32 = 2;

/// A zombie wants the hunters and nothing else. It is slower than a hog that
/// charges, but there is no order to wait for, and all of them come at once.
/// These are its shares of a player's run, by how often it has died. It gets
/// angrier each time, and a wound does not slow what is dead.
const ZOMBIE_PACES = [_]f32{ 0.75, 0.85, 0.95 };
/// It stands for this long after it got up, while its pieces come together.
const ZOMBIE_WAKE_TICKS: u32 = 3 * HZ / 2;
/// Once the hunters are down it goes away for this long, or it would wait for
/// them where they come back to life.
const ZOMBIE_LEAVE_TICKS: u32 = 5 * HZ;
/// How long it goes another way when it is stuck.
const ZOMBIE_ASIDE_TICKS: u32 = 2 * HZ;

/// `charge` follows an order, and `fight` is a hog's own answer to a hunter who
/// comes too close.
const Mood = enum { graze, wander, bolt, raid, cover, charge, fight };

const Hog = struct {
    mood: Mood,
    /// The tick at which this mood ends by itself.
    until: u32,
    goal: math.Vec3,
    /// Which of `Herd.hunters` it hides from, flees or goes for.
    prey: u8,
    /// The bale it hides behind, or null.
    bale: ?u8,
    /// The good it rams, or null, and when it may ram again.
    good: ?u8,
    ram_at: u32,
    /// How often it has rammed that one since it came.
    rams: u8,
    /// Until when it only threatens, and whether nobody has heard that yet.
    warns_until: u32,
    squeals: bool,
    /// Added to the way to the goal to get around something.
    detour: f32,
    /// Its own beat to swerve to, so that two do not move as one.
    stride: u32,
    /// How often it has died on this level. Only the undead get past one.
    deaths: u8,
    random: rng.Rng,
    hp: u16,
    position: math.Vec3,
    /// Where it was up to a second ago.
    mark: math.Vec3,
};

/// The player at this machine, then the slots that a server gives to people.
const HUNTERS: u32 = 1 + limits.MAX_HUNTERS;

/// What the herd noticed of one hunter this tick.
const Hunter = struct {
    /// Whether anybody has this place, dead or alive.
    present: bool,
    position: math.Vec3,
    yaw: f32,
    hp: u16,
    shots: u32,
    /// The line of a shot fired since the last tick.
    shot: ?math.Ray,
    shot_length: f32,
    /// Whether that gun wears a suppressor.
    quiet: bool,

    /// An empty place counts as the stand, which is what the herd watches
    /// while nobody hunts it.
    const absent: Hunter = .{ .present = false, .position = hog_field.STAND, .yaw = std.math.pi / 2.0, .hp = 0, .shots = 0, .shot = null, .shot_length = 0, .quiet = false };
};

/// The hunter at this machine.
pub const Host = struct { player: *const pawn.Player, weapon: *const weapons.Weapon };

pub const Options = struct {
    /// The hogs, from slot 0, and after them the hunters of a server.
    peer_players: *const peers.PeerPlayers,
    health: *const vitals.HealthState,
    /// Null on a server that nobody plays on.
    host: ?Host,
    bvh: *const accel.Bvh,
    /// The field they are on.
    plan: *const plans.Plan,
    farm: *farms.Farm,
    memory: *memories.Memory,
    match: *const match.MatchState,
    /// How dark it is, from -1 by day to 1 at night.
    night: *const f32,
    /// Whether the hog in `anatomy.BOSS` is the boss on this level.
    has_boss: *const bool,
    /// Whether all of them are undead (`haunt`).
    undead: *const bool,
    /// Null when the herd leads itself.
    counsel: ?*counsels.Counsel,
    count: u32,
    seed: u64,
};

pub const Herd = struct {
    options: Options,
    hogs: [limits.MAX_HOGS]Hog,
    hunters: [HUNTERS]Hunter,
    leader: orders.Leader,
    /// Hogs killed on this level, and how often tusks hurt a hunter.
    kills: u32,
    gored: u32,
    /// The same two and the wrecks when the order in force was given.
    kills_then: u32,
    gored_then: u32,
    wrecked_then: u32,
    /// What was left of the round, to notice a new one.
    time_left: u32,
    /// Whether this level's end has gone into the memory, and its outcome
    /// until the model has been asked about it.
    closed: bool,
    outcome: ?counsels.Outcome,
    /// The ticks of the last shot the herd heard and of the model's last answer.
    shot_at: ?u32,
    advised_at: u32,
    /// The tick being decided.
    tick: u32,

    pub noinline fn initInPlace(self: *Herd, options: *const Options) void {
        assert(options.count > 0);
        assert(options.count <= limits.MAX_HOGS);
        self.options = options.*;
        self.tick = 0;
        self.leader.initInPlace(0);
        self.hunters = @splat(.absent);
        self.time_left = options.match.time_left_ticks;
        self.outcome = null;
        openLevel(self);
        self.shot_at = null;
        self.advised_at = 0;
        var state = options.seed;
        for (&self.hogs, 0..) |*hog, index| {
            hog.* = .{ .stride = @as(u32, @intCast(index)) * SWERVE_TICKS / 3, .deaths = 0, .mood = .graze, .until = 0, .goal = math.Vec3.zero, .prey = 0, .bale = null, .good = null, .ram_at = 0, .rams = 0, .warns_until = 0, .squeals = false, .detour = 0, .random = rng.init(rng.splitMix64(&state)), .hp = 0, .position = math.Vec3.zero, .mark = math.Vec3.zero };
        }
    }

    /// Which hog has just squealed, once for each time one did.
    pub fn nextSqueal(self: *Herd) ?u32 {
        assert(self.options.count <= limits.MAX_HOGS);
        for (self.hogs[0..self.options.count], 0..) |*hog, index| {
            if (!hog.squeals) continue;
            hog.squeals = false;
            assert(hog.position.isFinite());
            return @intCast(index);
        }
        return null;
    }
};

/// The player went to another level before this one was over. What happened on
/// it teaches the herd nothing, and everybody starts afresh.
pub fn restart(self: *Herd) void {
    openLevel(self);
    self.outcome = null;
    self.time_left = self.options.match.time_left_ticks;
    // As if they had been dead, so each settles where it comes to life.
    for (&self.hogs) |*hog| hog.hp = 0;
    assert(self.time_left == self.options.match.time_limit_ticks);
}

/// The next stretch of a trail has taken the place of this one, and the hogs on
/// it are others. What the herd did so far still counts.
pub fn scatter(self: *Herd) void {
    self.leader.initInPlace(self.tick);
    self.kills_then = self.kills;
    self.gored_then = self.gored;
    // The farm is whole again.
    self.wrecked_then = 0;
    for (&self.hogs) |*hog| {
        hog.hp = 0;
        hog.good = null;
        hog.bale = null;
    }
    assert(self.options.farm.wrecked() == 0);
}

fn isBoss(self: *const Herd, hog: *const Hog) bool {
    return self.options.has_boss.* and hog == &self.hogs[anatomy.BOSS];
}

/// A level begins with a herd that only knows what the memory holds.
fn openLevel(self: *Herd) void {
    self.kills = 0;
    self.gored = 0;
    self.kills_then = 0;
    self.gored_then = 0;
    self.wrecked_then = 0;
    self.closed = false;
    for (&self.hogs) |*hog| hog.deaths = 0;
    self.leader.initInPlace(self.tick);
    assert(!self.leader.attacking());
}

/// What the hog in `slot` presses. Matches `tick.PeerInputLookupFn`.
pub fn lookup(context: *anyopaque, slot: u32, tick_index: u64) ?input_state.FrameCommand {
    const self: *Herd = @ptrCast(@alignCast(context));
    assert(slot < limits.MAX_NET_PLAYERS);
    if (slot >= self.options.count) return null;
    // Tick 0 is for "never".
    const t: u32 = @truncate(tick_index + 1);
    if (t != self.tick) beginTick(self, t);
    const hog = &self.hogs[slot];
    const me = &self.options.peer_players.players[slot];
    const hp = self.options.health.hp[slot];
    const before = hog.hp;
    const moved = me.position.sub(hog.position).length();
    hog.hp = hp;
    hog.position = me.position;
    if (hp > 0) watch(self, hog);
    if (hp == 0) {
        if (before > 0) {
            self.kills += 1;
            hog.deaths +|= 1;
        }
        hog.good = null;
        return input_state.zero_command;
    }

    const woke = before == 0 or moved > TELEPORT_M;
    if (woke) {
        hog.bale = null;
        settle(hog, me.position, t);
    }
    if (self.options.undead.*) {
        haunt(self, hog, woke);
    } else {
        if (!woke and hog.mood != .charge) startle(self, hog, if (hp < before) attackerOf(self, slot) else null, t);
        follow(self, hog);
        ram(self, hog, me);
    }
    decide(self, hog, t);
    if (hog.mood != .charge and stranded(self, me.position)) return climbDown(self, me, t);
    if (threatens(hog, t)) return brace(self, hog, me, t);
    if (hog.mood == .raid) hog.goal = approach(self, hog);
    if (hog.mood != .graze and t % FEEL_TICKS == slot % FEEL_TICKS) {
        const straight = onRamp(self, me.position) or (closing(self, hog, CLOSING_M) and std.meta.eql(hog.goal, goodAt(self, hog)));
        hog.detour = if (straight) 0 else wayAround(self, hog);
    }
    if (closing(self, hog, ramReach(self, hog))) return dash(self, hog, me, t);
    return press(self, hog, me, t);
}

/// Run from a wound, or from what is frightening. One in cover stays there
/// unless the hunter comes for it, because it cannot be seen. `wounder` is who
/// has just hit it, if anybody.
fn startle(self: *const Herd, hog: *Hog, wounder: ?u8, t: u32) void {
    assert(hog.hp > 0);
    assert(hog.mood != .charge);
    if (hog.mood == .fight) return;
    // The boss goes on to the farm when it is hit, or a shot would lure it off.
    if (provoked(self, hog, wounder != null and !isBoss(self, hog))) |hunter| {
        hog.prey = hunter;
        hog.bale = null;
        return rouse(self, hog, .fight);
    }
    if (isBoss(self, hog)) return;
    const near = hunterNear(self, hog.position, HUNTER_NEAR_M);
    if (wounder) |hunter| return bolt(self, hog, near orelse knownShooter(self, hunter), t);
    // A herd that raids together keeps its nerve. A stray hog does not.
    if (self.leader.order.kind == .raid) return;
    // One that already runs keeps its way, or a burst would turn it on the
    // spot.
    if (hog.mood == .bolt) return;
    if (near) |hunter| return bolt(self, hog, hunter, t);
    if (hog.mood == .cover) return;
    if (shotNear(self, hog.position)) |hunter| bolt(self, hog, knownShooter(self, hunter), t);
}

/// Who hit the hog in `slot` last. Somebody who has left since counts as the
/// one it minds.
fn attackerOf(self: *const Herd, slot: u32) u8 {
    assert(slot < self.options.count);
    const attacker = self.options.health.last_attacker[slot];
    for (0..HUNTERS) |index| {
        if (slotOf(@intCast(index)) == attacker) return @intCast(index);
    }
    assert(self.hogs[slot].prey < HUNTERS);
    return self.hogs[slot].prey;
}

/// The hunter himself if a hog can tell where he shoots from, and otherwise
/// null.
fn knownShooter(self: *const Herd, hunter: u8) ?u8 {
    assert(hunter < HUNTERS);
    return if (self.hunters[hunter].quiet) null else hunter;
}

/// Keep to the hunter who matters most to a hog, which is the nearest one that
/// lives, but rather one without a suppressor. It does not turn from one to another for a few steps' difference, and
/// one that attacks stays with whom it chose.
fn watch(self: *const Herd, hog: *Hog) void {
    assert(hog.hp > 0);
    const kept = hog.prey;
    if (self.hunters[kept].hp > 0 and (hog.mood == .charge or hog.mood == .fight)) return;
    var best = std.math.inf(f32);
    for (&self.hunters, 0..) |*hunter, index| {
        if (!hunter.present) continue;
        const away = flatDistance(hog.position, hunter.position) + @as(f32, if (hunter.quiet) QUIET_M else 0) - @as(f32, if (index == kept) SWITCH_M else 0);
        // Farther than the field is long, so the living come first.
        const cost = if (hunter.hp > 0) away else away + 1000;
        if (cost >= best) continue;
        best = cost;
        hog.prey = @intCast(index);
    }
    assert(hog.prey < HUNTERS);
}

/// Where the hunter is whom a hog watches.
fn preyOf(self: *const Herd, hog: *const Hog) math.Vec3 {
    const position = self.hunters[hog.prey].position;
    assert(position.isFinite());
    return position;
}

/// Whom a hog should charge: whoever it reaches first, but rather somebody
/// that no other goes for already.
fn victimFor(self: *const Herd, hog: *const Hog) u8 {
    assert(hog.hp > 0);
    var best = std.math.inf(f32);
    var victim = hog.prey;
    for (&self.hunters, 0..) |*hunter, index| {
        if (hunter.hp == 0) continue;
        var rivals: f32 = 0;
        for (self.hogs[0..self.options.count]) |*other| {
            if (other != hog and other.hp > 0 and other.mood == .charge and other.prey == index) rivals += 1;
        }
        const cost = chargeLeft(self, hog.position, hunter.position) + CROWD_M * rivals;
        if (cost >= best) continue;
        best = cost;
        victim = @intCast(index);
    }
    return victim;
}

/// Set a hog on its prey, with a warning first.
fn rouse(self: *const Herd, hog: *Hog, mood: Mood) void {
    assert(hog.hp > 0);
    assert(mood == .charge or mood == .fight);
    hog.mood = mood;
    hog.good = null;
    hog.detour = 0;
    hog.warns_until = self.tick + WARN_TICKS;
    hog.squeals = true;
    // It may have stood still until now, which is not being stuck.
    hog.mark = preyOf(self, hog);
}

fn threatens(hog: *const Hog, t: u32) bool {
    assert(hog.hp > 0);
    const over = @as(i32, @bitCast(t -% hog.warns_until)) >= 0;
    return !over and (hog.mood == .charge or hog.mood == .fight);
}

/// Stand still, face the prey and lower the head.
fn brace(self: *const Herd, hog: *const Hog, me: *const pawn.Player, t: u32) input_state.FrameCommand {
    assert(me.position.isFinite());
    assert(std.math.isFinite(me.pitch));
    var command = input_state.zero_command;
    command.view_tick = t;
    const turn = std.math.wrap(headingTo(me.position, preyOf(self, hog)) - me.yaw, std.math.pi);
    command.mouse_delta_x = points(turn, BOLT_TURN_RAD_S);
    command.mouse_delta_y = points(anatomy.BRACED_PITCH - me.pitch, WARN_NOD_RAD_S);
    return command;
}

/// The hunter whom a hog turns on, or null. Only one on foot, because on the
/// stand they are neither heard nor smelled, and only while few others do.
fn provoked(self: *const Herd, hog: *const Hog, hurt: bool) ?u8 {
    assert(hog.hp > 0);
    assert(hog.mood != .fight);
    if (self.closed) return null;
    var count: u32 = 0;
    for (self.hogs[0..self.options.count]) |*other| count += @intFromBool(other.hp > 0 and (other.mood == .fight or other.mood == .charge));
    if (count >= CHARGERS_MAX) return null;
    var nearest: ?u8 = null;
    var limit: f32 = FIGHT_JOIN_M;
    for (&self.hunters, 0..) |*hunter, index| {
        // A hog has to come across one with a suppressor by itself. A wound
        // does not tell it where he is, and a fight elsewhere even less.
        const reach: f32 = if (isBoss(self, hog)) BOSS_FIGHT_M else if ((hurt or count > 0) and !hunter.quiet) FIGHT_JOIN_M else FIGHT_M;
        if (!onFoot(self, @intCast(index), hog.position, @min(reach, limit))) continue;
        nearest = @intCast(index);
        // Nobody can be nearer than no distance at all.
        limit = @max(flatDistance(hunter.position, hog.position), 1e-3);
    }
    return nearest;
}

/// Bring a hog's mood in line with the herd's order.
fn follow(self: *Herd, hog: *Hog) void {
    assert(hog.hp > 0);
    const kind = self.leader.order.kind;
    if (hog.mood == .raid and !self.options.farm.stands(hog.good.?)) settle(hog, hog.position, self.tick);
    if (hog.mood == .fight) {
        if (!onFoot(self, hog.prey, hog.position, FIGHT_LOST_M)) if (hunterNear(self, hog.position, FIGHT_LOST_M)) |hunter| {
            hog.prey = hunter;
        };
        hog.goal = preyOf(self, hog);
        if (onFoot(self, hog.prey, hog.position, FIGHT_LOST_M)) return;
        settle(hog, hog.position, self.tick);
    }
    if (isBoss(self, hog)) return march(self, hog);
    if (kind == .forage) {
        if (hog.mood == .cover or hog.mood == .charge) settle(hog, hog.position, self.tick);
        return;
    }
    // One that runs from something finishes that first. It may have been stuck.
    if (kind == .charge and self.leader.desperate and hog.mood != .charge and hog.mood != .bolt) {
        hog.bale = null;
        // One that fights already has warned them.
        if (hog.mood == .fight) {
            hog.mood = .charge;
        } else {
            hog.prey = victimFor(self, hog);
            rouse(self, hog, .charge);
        }
    }
    if (hog.mood == .charge and kind == .charge) return pursue(self, hog);
    if (hog.mood == .bolt) return;
    // Whoever finds no room in the raid waits in cover.
    if (kind == .raid and (hog.mood == .raid or (raiders(self) < RAIDERS + self.options.memory.skill() / 2 and seek(self, hog)))) {
        hog.bale = null;
        return;
    }
    hog.good = null;
    hog.mood = .cover;
    if (hog.bale == null) claim(self, hog);
    hog.goal = hideSpot(&self.options.plan.bales[hog.bale.?], preyOf(self, hog));
}

/// All that a zombie does: go for the nearest hunter, wherever he is. It fears
/// nothing, does not hide and leaves the farm alone.
fn haunt(self: *const Herd, hog: *Hog, woke: bool) void {
    assert(self.options.undead.*);
    assert(hog.hp > 0);
    if (self.closed or hog.mood == .bolt) return;
    const chases = hog.mood == .charge and self.hunters[hog.prey].hp > 0;
    const victim = if (chases) hog.prey else victimFor(self, hog);
    if (self.hunters[victim].hp == 0) {
        if (hog.mood != .charge) return;
        bolt(self, hog, victim, self.tick);
        hog.until = self.tick +% ZOMBIE_LEAVE_TICKS;
        return;
    }
    hog.prey = victim;
    if (woke) {
        rouse(self, hog, .charge);
        hog.warns_until = self.tick +% ZOMBIE_WAKE_TICKS;
    } else if (hog.mood != .charge) {
        hog.mood = .charge;
        hog.good = null;
        hog.detour = 0;
        // It may have stood still until now, which is not being stuck.
        hog.mark = preyOf(self, hog);
    }
    pursue(self, hog);
}

/// Set the goal of a hog that charges: the next point on the way to its prey.
fn pursue(self: *const Herd, hog: *Hog) void {
    assert(hog.mood == .charge);
    const hunter = preyOf(self, hog);
    hog.goal = chargeGoal(self, hog.position, hunter);
    if (closesIn(self, hog.position, hunter)) hog.goal = placeAt(self, hog) orelse hunter;
    assert(hog.goal.isFinite());
}

/// Send the boss to a good, or on with its charge. It never rests. It squeals
/// after a wreck or a fight, so that the hunter knows where it is.
fn march(self: *const Herd, hog: *Hog) void {
    assert(isBoss(self, hog));
    assert(hog.mood != .cover);
    if (hog.mood == .charge) {
        const over = @as(i32, @bitCast(self.tick -% hog.until)) >= 0;
        if (!over and self.hunters[hog.prey].hp > 0) {
            pursue(self, hog);
            const there = closesIn(self, hog.position, preyOf(self, hog)) and flatDistance(hog.position, preyOf(self, hog)) < melee.REACH_M;
            if (there and hog.until -% self.tick > BOSS_MAUL_TICKS) hog.until = self.tick +% BOSS_MAUL_TICKS;
            return;
        }
        settle(hog, hog.position, self.tick);
    }
    if (hog.mood == .raid or hog.mood == .bolt or self.closed) return;
    if (seek(self, hog)) hog.squeals = true;
}

/// Set the boss on the hunter it reaches first, or on another good if all of
/// them are down.
fn lunge(self: *const Herd, hog: *Hog) void {
    assert(isBoss(self, hog));
    const victim = victimFor(self, hog);
    if (self.hunters[victim].hp == 0) {
        _ = seek(self, hog);
        return;
    }
    hog.prey = victim;
    rouse(self, hog, .charge);
    hog.until = self.tick +% BOSS_CHARGE_TICKS;
    assert(hog.good == null);
}

/// The raiders who follow the order, which the boss does not.
fn raiders(self: *const Herd) u32 {
    var count: u32 = 0;
    for (self.hogs[0..self.options.count]) |*hog| count += @intFromBool(hog.hp > 0 and hog.mood == .raid and !isBoss(self, hog));
    assert(count <= limits.MAX_HOGS);
    return count;
}

/// Set off for the nearest good that still stands, on the order's side if
/// there is one, but not for the one it is at already. Returns whether there
/// was any.
fn seek(self: *const Herd, hog: *Hog) bool {
    assert(hog.hp > 0);
    var best = std.math.inf(f32);
    var found: ?u8 = null;
    for (&self.options.plan.goods, 0..) |*good, index| {
        if (!self.options.farm.stands(index) or hog.good == @as(u8, @intCast(index))) continue;
        var takers: u32 = 0;
        for (self.hogs[0..self.options.count]) |*other| takers += @intFromBool(other != hog and other.good == @as(u8, @intCast(index)));
        if (takers >= SHARE_MAX) continue;
        const away = flatDistance(hog.position, math.Vec3.init(good.x, good.y, 0));
        // Better to spread out than to queue. The last part is farther than
        // the field is long, so any on the right side comes first.
        const cost = away + 12 * @as(f32, @floatFromInt(takers)) + @as(f32, if (isBoss(self, hog) or self.leader.order.side.covers(flankOf(good))) 0 else 1000);
        if (cost >= best) continue;
        best = cost;
        found = @intCast(index);
    }
    const index = found orelse return false;
    const good = &self.options.plan.goods[index];
    hog.good = index;
    hog.rams = 0;
    hog.mood = .raid;
    hog.until = self.tick + GOAL_TICKS;
    hog.goal = math.Vec3.init(good.x, good.y, hog.position.z());
    // It may have waited somewhere until now, which is not being stuck.
    hog.mark = hog.goal;
    return true;
}

fn flankOf(good: *const plans.Good) plans.Flank {
    assert(std.math.isFinite(good.x));
    return if (good.x < 0) .west else .east;
}

/// The middle of what a hog rams.
fn goodAt(self: *const Herd, hog: *const Hog) math.Vec3 {
    assert(hog.mood == .raid);
    const good = &self.options.plan.goods[hog.good.?];
    return math.Vec3.init(good.x, good.y, hog.position.z());
}

/// Where to get at the good from. Hogs are solid, so a second one goes round
/// to the far side instead of standing behind the first.
fn approach(self: *const Herd, hog: *const Hog) math.Vec3 {
    const middle = goodAt(self, hog);
    const mine = flatDistance(hog.position, middle);
    if (mine < ramReach(self, hog)) return middle;
    for (self.hogs[0..self.options.count]) |*other| {
        if (other == hog or other.good != hog.good) continue;
        const theirs = flatDistance(other.position, middle);
        if (theirs >= mine or theirs < 0.1) continue;
        const across = middle.sub(other.position).scale(BESIDE_M / theirs);
        return middle.add(math.Vec3.init(across.x(), across.y(), 0));
    }
    return middle;
}

/// Whether it is within `reach` of what it rams.
fn closing(self: *const Herd, hog: *const Hog, reach: f32) bool {
    assert(reach > 0);
    return hog.mood == .raid and flatDistance(hog.position, goodAt(self, hog)) < reach;
}

fn ramReach(self: *const Herd, hog: *const Hog) f32 {
    comptime assert(BOSS_RAM_M < CLOSING_M);
    return if (isBoss(self, hog)) BOSS_RAM_M else RAM_M;
}

/// Count a dash that hits the good.
fn ram(self: *Herd, hog: *Hog, me: *const pawn.Player) void {
    if (!closing(self, hog, ramReach(self, hog))) return;
    const good = hog.good.?;
    assert(self.options.farm.stands(good));
    // Every age of a swing lasts one tick, so each counts once.
    if (pawn.swingAge(me) != RAM_AGE) return;
    hog.ram_at = self.tick + RAM_TICKS;
    // Whoever draws the farm notices what broke.
    for (0..if (isBoss(self, hog)) BOSS_RAMS else 1) |_| {
        if (self.options.farm.ram(good)) break;
    }
    if (!isBoss(self, hog)) return;
    hog.rams +|= 1;
    if (hog.rams >= BOSS_STAY or !self.options.farm.stands(good)) lunge(self, hog);
}

/// Face the good and throw itself against it, with a pause in between.
fn dash(self: *const Herd, hog: *const Hog, me: *const pawn.Player, t: u32) input_state.FrameCommand {
    assert(hog.mood == .raid);
    assert(hog.hp > 0);
    var command = input_state.zero_command;
    command.view_tick = t;
    const turn = std.math.wrap(headingTo(me.position, goodAt(self, hog)) - me.yaw, std.math.pi);
    command.mouse_delta_x = points(turn, BOLT_TURN_RAD_S);
    command.mouse_delta_y = points(-me.pitch, NOD_RAD_S);
    const recovered = @as(i32, @bitCast(t -% hog.ram_at)) >= 0;
    command.melee = @intFromBool(recovered and @abs(turn) < 0.3);
    return command;
}

/// Take the nearest bale that nobody else has. A herd that gathers fills the
/// rows on its side first.
fn claim(self: *const Herd, hog: *Hog) void {
    comptime assert(plans.BALES >= limits.MAX_HOGS);
    var best = std.math.inf(f32);
    var found: ?u8 = null;
    bales: for (&self.options.plan.bales, 0..) |*bale, index| {
        for (self.hogs[0..self.options.count]) |*other| if (other != hog and other.bale == @as(u8, @intCast(index))) continue :bales;
        const away = flatDistance(hog.position, math.Vec3.init(bale.x, bale.y, 0));
        // Farther than the field is long, so any wanted bale comes first.
        const cost = if (wanted(self.leader.order, bale)) away else away + 1000;
        if (cost >= best) continue;
        best = cost;
        found = @intCast(index);
    }
    assert(found != null);
    hog.bale = found;
    // It may have waited somewhere until now, which is not being stuck.
    const bale = &self.options.plan.bales[found.?];
    hog.mark = math.Vec3.init(bale.x, bale.y, hog.position.z());
}

/// Whether the order is to be behind this bale rather than others.
fn wanted(order: orders.Order, bale: *const plans.Bale) bool {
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
fn hideSpot(bale: *const plans.Bale, hunter: math.Vec3) math.Vec3 {
    assert(hunter.isFinite());
    const middle = math.Vec3.init(bale.x, bale.y, hunter.z());
    const away = if (flatDistance(hunter, middle) > 0.1) headingTo(hunter, middle) else 0;
    return middle.add(math.Vec3.init(@cos(away), @sin(away), 0).scale(COVER_M));
}

/// The next point on the way to the hunter. The stand can only be climbed by
/// its ramp, which is behind it.
fn chargeGoal(self: *const Herd, from: math.Vec3, hunter: math.Vec3) math.Vec3 {
    assert(from.isFinite());
    assert(hunter.isFinite());
    if (self.options.plan.site != .stand) return hunter;
    if (onRamp(self, from)) return math.Vec3.init(0, hog_field.RAMP.top_y + 0.6, from.z());
    if (@abs(hunter.z() - from.z()) < LEVEL_M) return hunter;
    if (from.y() < CORNER_Y + 1) return math.Vec3.init(0, RAMP_FOOT_Y, from.z());
    return math.Vec3.init(if (from.x() < 0) -CORNER_X else CORNER_X, CORNER_Y, from.z());
}

/// How far a hog still has to run to the hunter, by the way of `chargeGoal`.
fn chargeLeft(self: *const Herd, from: math.Vec3, hunter: math.Vec3) f32 {
    const goal = chargeGoal(self, from, hunter);
    assert(goal.isFinite());
    if (self.options.plan.site != .stand or onRamp(self, from) or @abs(hunter.z() - from.z()) < LEVEL_M) return flatDistance(from, hunter);
    const foot = math.Vec3.init(0, RAMP_FOOT_Y, from.z());
    const rest = flatDistance(goal, foot) + flatDistance(foot, hunter);
    assert(rest > 0);
    return flatDistance(from, goal) + rest;
}

/// Where a hog wants to run. One that charges across the field also veers
/// away from the others, so that they come side by side and not as a clump.
fn headingOf(self: *const Herd, hog: *const Hog) f32 {
    assert(hog.hp > 0);
    const ahead = headingTo(hog.position, hog.goal);
    // The ramp and the deck are too narrow for that.
    if ((hog.mood != .charge and hog.mood != .fight) or onRamp(self, hog.position) or hog.position.z() > LEVEL_M - anatomy.GROUND_Z) return ahead;
    var way = math.Vec3.init(@cos(ahead), @sin(ahead), 0);
    for (self.hogs[0..self.options.count]) |*other| {
        if (other == hog or other.hp == 0) continue;
        const gap = flatDistance(other.position, hog.position);
        if (gap >= SPACE_M or gap < 0.01) continue;
        const apart = hog.position.sub(other.position).scale(1 / gap);
        way = way.add(math.Vec3.init(apart.x(), apart.y(), 0).scale(VEER * (1 - gap / SPACE_M)));
    }
    assert(way.isFinite());
    return std.math.atan2(way.y(), way.x());
}

/// Whether a hog has only the hunter ahead of it, and no more ramp.
fn closesIn(self: *const Herd, position: math.Vec3, hunter: math.Vec3) bool {
    assert(position.isFinite());
    assert(hunter.isFinite());
    return @abs(hunter.z() - position.z()) < if (onRamp(self, position)) NEAR_LEVEL_M else LEVEL_M;
}

/// From where a hog attacks: straight on, or from the hunter's side if
/// another is in front of it. Null when both sides are taken too.
fn placeAt(self: *const Herd, hog: *const Hog) ?math.Vec3 {
    const hunter = preyOf(self, hog);
    assert(hog.mood == .charge);
    assert(closesIn(self, hog.position, hunter));
    const mine = flatDistance(hog.position, hunter);
    if (mine < melee.REACH_M) return hunter;
    var first: ?*const Hog = null;
    for (self.hogs[0..self.options.count]) |*other| {
        if (other == hog or other.hp == 0 or !closesIn(self, other.position, hunter)) continue;
        const near = flatDistance(other.position, hunter);
        if (near < mine and (first == null or near < flatDistance(first.?.position, hunter))) first = other;
    }
    const front = first orelse return hunter;
    const facing = headingTo(front.position, hunter);
    const left = math.Vec3.init(-@sin(facing), @cos(facing), 0).scale(FLANK_M);
    // Its own side first, so that nobody crosses over behind the first one.
    const beside = hog.position.sub(front.position).dot(left) >= 0;
    for ([_]math.Vec3{ if (beside) left else left.neg(), if (beside) left.neg() else left }) |side| {
        const place = hunter.add(side);
        for (self.hogs[0..self.options.count]) |*other| {
            if (other == hog or other.hp == 0 or @abs(other.position.z() - place.z()) >= LEVEL_M) continue;
            if (flatDistance(other.position, place) < @min(FLANK_M, flatDistance(hog.position, place))) break;
        } else return place;
    }
    return null;
}

/// The share of its run that keeps a charging hog clear of those who are
/// nearer to the hunter. Whoever is nearest never waits, so no two wait for
/// each other.
fn chargePace(self: *const Herd, hog: *const Hog) f32 {
    assert(hog.mood == .charge);
    const hunter = preyOf(self, hog);
    if (closesIn(self, hog.position, hunter) and placeAt(self, hog) != null) return 1;
    const left = chargeLeft(self, hog.position, hunter);
    var pace: f32 = 1;
    for (self.hogs[0..self.options.count]) |*other| {
        // Two that wait for each other would need the same hunter in mind.
        if (other == hog or other.hp == 0 or other.mood != .charge or other.prey != hog.prey) continue;
        const others = chargeLeft(self, other.position, hunter);
        if (others > left or (others == left and @intFromPtr(other) > @intFromPtr(hog))) continue;
        pace = @min(pace, (flatDistance(other.position, hog.position) - HOLD_M) / (SPACE_M - HOLD_M));
    }
    assert(pace <= 1);
    return @max(pace, 0);
}

/// Up on the deck or on the ramp. Only a charge has any business there.
fn stranded(self: *const Herd, position: math.Vec3) bool {
    assert(position.isFinite());
    if (self.options.plan.site != .stand) return false;
    const on_deck = position.z() > ALOFT_Z;
    return on_deck or (onRamp(self, position) and position.y() > RAMP_FOOT_Y + ARRIVED_M);
}

/// Walk to the top of the ramp and down. The rays that keep a hog off things
/// would only show it the rails.
fn climbDown(self: *const Herd, me: *const pawn.Player, t: u32) input_state.FrameCommand {
    assert(stranded(self, me.position));
    var command = input_state.zero_command;
    command.view_tick = t;
    const top = math.Vec3.init(0, hog_field.RAMP.top_y + 0.7, me.position.z());
    const lined_up = @abs(me.position.x()) < 0.45;
    const goal = if (lined_up or onRamp(self, me.position)) math.Vec3.init(0, RAMP_FOOT_Y - ARRIVED_M, me.position.z()) else top;
    const turn = std.math.wrap(headingTo(me.position, goal) - me.yaw, std.math.pi);
    command.mouse_delta_x = points(turn, BOLT_TURN_RAD_S);
    command.mouse_delta_y = points(-me.pitch, NOD_RAD_S);
    command.move_forward = if (@abs(turn) < 0.6) 1 else 0.1;
    return command;
}

/// On the ramp, or in front of its foot and about to be. On a trail there is
/// none.
fn onRamp(self: *const Herd, position: math.Vec3) bool {
    assert(position.isFinite());
    return self.options.plan.site == .stand and @abs(position.x()) < hog_field.RAMP.half and position.y() < hog_field.RAMP.top_y;
}

/// Look once per tick at every hunter, and where their bullets went.
fn beginTick(self: *Herd, t: u32) void {
    assert(t > 0);
    self.tick = t;
    var present: u32 = 0;
    for (&self.hunters, 0..) |*hunter, index| {
        notice(self, hunter, @intCast(index));
        present += @intFromBool(hunter.present);
        // The herd hides from guns it hears. Quiet ones leave it on the farm,
        // where it is easier to hit and does more harm.
        if (hunter.shot != null and !hunter.quiet) self.shot_at = t;
    }
    assert(present <= HUNTERS);
    if (t % THINK_TICKS == 0) lead(self, t);
}

/// The slot of a hunter in the health table.
fn slotOf(index: u32) u32 {
    assert(index < HUNTERS);
    return if (index == 0) vitals.HOST_INDEX else limits.MAX_HOGS + index - 1;
}

/// Bring what the herd knows of one hunter up to this tick.
fn notice(self: *Herd, hunter: *Hunter, index: u32) void {
    const slot = slotOf(index);
    const everybody = self.options.peer_players;
    const who: Host = if (index == 0)
        self.options.host orelse return
    else if (everybody.state[slot] == .active)
        .{ .player = &everybody.players[slot], .weapon = &everybody.weapons[slot] }
    else {
        hunter.* = .absent;
        return;
    };
    const before = hunter.*;
    hunter.* = .{ .present = true, .position = who.player.position, .yaw = who.player.yaw, .hp = self.options.health.hp[slot], .shots = who.weapon.shots_fired, .shot = null, .shot_length = 0, .quiet = who.weapon.suppressed };
    if (!before.present) return;
    // Every hit counts. Few charges bring anybody down, and a herd that only
    // counted those would give up charging. What another hunter did teaches it
    // nothing.
    if (hunter.hp < before.hp and self.options.health.last_attacker[slot] < limits.MAX_HOGS) self.gored += 1;
    // A lower count is a respawn, which clears it.
    if (hunter.shots <= before.shots) return;
    const line = math.Ray.init(pawn.eyePosition(who.player), pawn.lookDirection(who.player));
    hunter.shot = line;
    hunter.shot_length = accel.traceRay(self.options.bvh, line, SHOT_REACH_M).t;
    assert(hunter.shot_length <= SHOT_REACH_M);
}

/// Settle what the herd does next, and make everybody ready for it.
fn lead(self: *Herd, t: u32) void {
    assert(t == self.tick);
    const time_left = self.options.match.time_left_ticks;
    if (time_left > self.time_left) {
        if (!self.options.undead.*) self.options.memory.fade();
        openLevel(self);
    }
    self.time_left = time_left;
    if (self.options.undead.*) return leadDead(self);
    if (self.options.match.phase == .over) {
        if (!self.closed) closeLevel(self);
        _ = advise(self, null);
        return;
    }
    if (trails.orderAt(self.options.plan.site)) |order| {
        self.leader.order = order;
        return;
    }
    const sight = look(self, t);
    const advice = advise(self, &sight);
    const before = self.leader.order;
    if (!self.leader.decide(&sight, advice)) return;
    noteAttack(self, before);
    const order = self.leader.order;
    log.note("herd: {s} {s}, {d} live, {d} ready, {d} killed, {d} lessons{s}\n", .{ @tagName(order.kind), @tagName(order.side), sight.living, sight.ready, sight.kills, sight.lessons, if (advice != null) ", as advised" else "" });
    if (order.kind == .charge) return if (!self.leader.desperate) muster(self, sight.ready);
    for (self.hogs[0..self.options.count]) |*hog| {
        if (order.kind == .forage) {
            hog.bale = null;
        } else if (order.kind == .raid) {
            // Strays join in, on the side of this order.
            if (hog.mood == .raid and !isBoss(self, hog)) settle(hog, hog.position, t);
        } else if (hog.bale) |bale| {
            if (!wanted(order, &self.options.plan.bales[bale])) hog.bale = null;
        }
    }
}

/// The dead take no orders and learn nothing, and the living learn nothing
/// from them.
fn leadDead(self: *Herd) void {
    assert(self.options.undead.*);
    if (self.options.match.phase != .over or self.closed) return;
    self.closed = true;
    for (self.hogs[0..self.options.count]) |*hog| if (hog.hp > 0) settle(hog, hog.position, self.tick);
    assert(self.leader.order.kind == .forage);
}

/// Send those in cover who are nearest to a hunter, but never all of them.
fn muster(self: *Herd, ready: u32) void {
    assert(self.leader.order.kind == .charge);
    assert(ready >= orders.BAND_MIN);
    for (0..@min(ready - 1, CHARGERS_MAX)) |_| {
        var nearest: ?*Hog = null;
        for (self.hogs[0..self.options.count]) |*hog| {
            // Whoever has been sent is no longer hidden.
            if (!hidden(hog)) continue;
            if (nearest) |other| if (chargeLeft(self, hog.position, preyOf(self, hog)) >= chargeLeft(self, other.position, preyOf(self, other))) continue;
            nearest = hog;
        }
        nearest.?.prey = victimFor(self, nearest.?);
        rouse(self, nearest.?, .charge);
    }
}

/// Remember what the attack that `before` ordered has brought.
fn noteAttack(self: *Herd, before: orders.Order) void {
    const wrecked = self.options.farm.wrecked();
    assert(wrecked >= self.wrecked_then);
    assert(self.kills >= self.kills_then);
    const lost = self.kills - self.kills_then;
    if (before.kind == .raid) self.options.memory.note(.raid, before.side.flanks(), .{ .gained = wrecked - self.wrecked_then, .lost = lost });
    if (before.kind == .charge) self.options.memory.note(.charge, before.side.flanks(), .{ .gained = self.gored - self.gored_then, .lost = lost });
    self.kills_then = self.kills;
    self.gored_then = self.gored;
    self.wrecked_then = wrecked;
}

/// The round is over: keep what it taught.
fn closeLevel(self: *Herd) void {
    assert(!self.closed);
    noteAttack(self, self.leader.order);
    const state = self.options.match;
    assert(state.time_left_ticks <= state.time_limit_ticks);
    // The herd also wins a trail that the hunters do not get to the end of. Its
    // first slot stands for all of it.
    const won = state.leader_slot < limits.MAX_HOGS;
    if (self.options.farm.lost()) assert(won);
    self.options.memory.closeLevel(.{ .won = won, .kills = self.kills });
    self.outcome = .{ .won = won, .kills = self.kills, .wrecked = self.options.farm.wrecked(), .gored = self.gored, .seconds = (state.time_limit_ticks - state.time_left_ticks) / HZ };
    self.closed = true;
    log.note("herd: {s} the level after {d} s, {d} wrecked, {d} killed, gored {d}. Next skill {d}\n", .{ if (won) "won" else "lost", self.outcome.?.seconds, self.outcome.?.wrecked, self.kills, self.gored, self.options.memory.skill() });
    self.leader.initInPlace(self.tick);
    for (self.hogs[0..self.options.count]) |*hog| if (hog.hp > 0) settle(hog, hog.position, self.tick);
}

fn look(self: *const Herd, t: u32) orders.Sight {
    const hunter = guard(self);
    assert(hunter.position.isFinite());
    const state = self.options.match;
    const played_s = (state.time_limit_ticks - state.time_left_ticks) / HZ;
    var sight: orders.Sight = .{
        .tick = t,
        .living = 0,
        .ready = 0,
        .charging = 0,
        .lessons = self.options.memory.skill() + self.kills + played_s / LESSON_S,
        .kills = self.kills,
        .standing = .{ 0, 0 },
        .wrecked = self.options.farm.wrecked(),
        .memory = self.options.memory,
        .quiet_s = if (self.shot_at) |tick| @as(f32, @floatFromInt(t - tick)) / HZ else std.math.floatMax(f32),
        .hunter_hp = hunter.hp,
        .hunter_on_stand = hunter.position.z() > ALOFT_Z,
        .hunter_yaw = hunter.yaw,
        .night = self.options.night.*,
    };
    for (&self.options.plan.goods, 0..) |*good, index| sight.standing[@backingInt(flankOf(good))] += @intFromBool(self.options.farm.stands(index));
    for (self.hogs[0..self.options.count]) |*hog| {
        if (hog.hp == 0) continue;
        sight.living += 1;
        sight.ready += @intFromBool(hidden(hog));
        // The boss goes on its own account, which ends no order.
        sight.charging += @intFromBool(hog.mood == .charge and !isBoss(self, hog));
    }
    assert(sight.ready + sight.charging <= sight.living);
    return sight;
}

/// The hunter who counts when the herd decides: one who watches from the stand
/// if there is any, and otherwise one who lives. Only when all are down does
/// nobody guard the farm.
fn guard(self: *const Herd) *const Hunter {
    var best: *const Hunter = &self.hunters[0];
    var worth: u32 = 0;
    for (&self.hunters) |*hunter| {
        if (hunter.hp == 0) continue;
        assert(hunter.present);
        const value: u32 = if (hunter.position.z() > ALOFT_Z) 2 else 1;
        if (value <= worth) continue;
        worth = value;
        best = hunter;
    }
    return best;
}

fn hidden(hog: *const Hog) bool {
    assert(hog.position.isFinite());
    return hog.hp > 0 and hog.mood == .cover and hog.bale != null and flatDistance(hog.position, hog.goal) < HIDDEN_M;
}

/// Take the model's answer if there is a new one, and ask again. `sight` is
/// null between levels, when there is nothing to order.
fn advise(self: *Herd, sight: ?*const orders.Sight) ?orders.Order {
    const counsel = self.options.counsel orelse return null;
    const t = self.tick;
    assert(t >= self.advised_at);
    const arrived = counsel.courier.arrived() catch |err| {
        log.note("herd: {s}\n", .{@errorName(err)});
        return null;
    };
    if (arrived) {
        self.advised_at = t;
        return hear(self, counsel, sight != null);
    }
    if (!counsel.courier.ready()) return null;
    if (self.outcome) |*outcome| {
        counsel.review(outcome, self.options.memory, t);
        self.outcome = null;
        return null;
    }
    const now = sight orelse return null;
    // A naive herd has nothing to choose from, and an attack nothing to ask.
    if (self.leader.attacking() or self.leader.allowed(now).count() < 2) return null;
    if (t - self.advised_at >= COUNSEL_TICKS) counsel.ask(&self.leader, now);
    return null;
}

/// Keep a plan, or pass on an order if there is anything to order.
fn hear(self: *Herd, counsel: *const counsels.Counsel, live: bool) ?orders.Order {
    const answer = &counsel.answer;
    assert(self.tick >= answer.asked);
    const waited_ms = @as(u64, self.tick - answer.asked) * 1000 / HZ;
    switch (counsel.topic) {
        .plan => {
            self.options.memory.setPlan(answer.words());
            log.note("herd: planned after {d} ms: {s}\n", .{ waited_ms, answer.words() });
            return null;
        },
        .order => {
            log.note("herd: advised after {d} ms: {s} {s}: {s}\n", .{ waited_ms, @tagName(answer.order.kind), @tagName(answer.order.side), answer.words() });
            return if (live) answer.order else null;
        },
    }
}

/// Whether that hunter lives and is on foot within `reach`.
fn onFoot(self: *const Herd, index: u8, position: math.Vec3, reach: f32) bool {
    assert(position.isFinite());
    assert(reach > 0);
    const hunter = &self.hunters[index];
    // From up on the stand a hunter is neither heard nor smelled.
    const level = @abs(hunter.position.z() - position.z()) < 1.5;
    return level and hunter.hp > 0 and flatDistance(hunter.position, position) < reach;
}

/// The nearest living hunter on foot within `reach`, or null.
fn hunterNear(self: *const Herd, position: math.Vec3, reach: f32) ?u8 {
    var nearest: ?u8 = null;
    var limit = reach;
    for (0..HUNTERS) |index| {
        if (!onFoot(self, @intCast(index), position, limit)) continue;
        nearest = @intCast(index);
        // Nobody can be nearer than no distance at all.
        limit = @max(flatDistance(self.hunters[index].position, position), 1e-3);
    }
    if (nearest) |index| assert(self.hunters[index].present);
    return nearest;
}

/// Whose bullet has just passed close by, or null. One that a hog can hear
/// comes before one that it cannot.
fn shotNear(self: *const Herd, position: math.Vec3) ?u8 {
    assert(position.isFinite());
    var quiet: ?u8 = null;
    for (&self.hunters, 0..) |*hunter, index| {
        const line = hunter.shot orelse continue;
        const along = std.math.clamp(position.sub(line.origin).dot(line.direction), 0, hunter.shot_length);
        const nearest = line.origin.add(line.direction.scale(along));
        assert(nearest.isFinite());
        if (nearest.sub(position).length() >= @as(f32, if (hunter.quiet) QUIET_MISS_M else NEAR_MISS_M)) continue;
        if (!hunter.quiet) return @intCast(index);
        quiet = @intCast(index);
    }
    return quiet;
}

/// Graze where it stands, for a while that differs each time.
fn settle(hog: *Hog, position: math.Vec3, t: u32) void {
    assert(position.isFinite());
    hog.mood = .graze;
    hog.good = null;
    hog.until = t + 4 * HZ + rng.next_u32_below(&hog.random, 6 * HZ);
    hog.mark = position;
    hog.detour = 0;
    assert(hog.until > t);
}

/// Pick, out of a few places all over the field, the one that is most
/// directly away from `hunter`. Null if it cannot tell where the danger is.
/// Then it runs anywhere.
fn bolt(self: *const Herd, hog: *Hog, hunter: ?u8, t: u32) void {
    assert(hog.hp > 0);
    const from = hog.position;
    const away = if (hunter) |index| headingTo(self.hunters[index].position, from) else rng.next_range_f32(&hog.random, -std.math.pi, std.math.pi);
    var best = -std.math.inf(f32);
    for (0..GOAL_TRIES) |_| {
        const place = math.Vec3.init(rng.next_range_f32(&hog.random, -44, 44), rng.next_range_f32(&hog.random, 14, 69), from.z());
        // Farther counts too, but only up to a point, or all would end up in
        // the two far corners.
        const score = @cos(headingTo(from, place) - away) + @min(flatDistance(from, place) / BOLT_M, 1) * 2;
        if (score <= best) continue;
        best = score;
        hog.goal = place;
    }
    assert(hog.goal.isFinite());
    hog.mood = .bolt;
    hog.good = null;
    hog.until = t + 12 * HZ;
    hog.mark = from;
}

/// Mostly a few steps on in the lane it is in, because that is where the
/// hunter sees all of it. Now and then to another lane, through the wheat.
fn wander(self: *const Herd, hog: *Hog, t: u32) void {
    const from = hog.position;
    assert(from.isFinite());
    // Not over the scoreboard, where a wreck would count for nothing.
    const strays = self.leader.order.kind == .forage and !self.closed and !self.options.undead.* and rng.next_f32(&hog.random) < PEST_SHARE;
    if (strays and seek(self, hog)) return;
    const stay = rng.next_f32(&hog.random) < 0.75;
    const lanes = &self.options.plan.lanes;
    var lane = &lanes[rng.next_u32_below(&hog.random, lanes.len)];
    if (stay) for (lanes) |*other| {
        if (@abs(from.y() - plans.laneY(other, from.x())) < @abs(from.y() - plans.laneY(lane, from.x()))) lane = other;
    };
    hog.mood = .wander;
    hog.until = t + GOAL_TICKS;
    hog.mark = from;
    for (0..GOAL_TRIES) |_| {
        const step = rng.next_range_f32(&hog.random, 4, 13);
        const side: f32 = if (rng.next_f32(&hog.random) < 0.5) -1 else 1;
        const x = std.math.clamp(from.x() + side * step, -42, 42);
        const aside = rng.next_range_f32(&hog.random, -0.5, 0.5) * lane.half;
        hog.goal = math.Vec3.init(x, plans.laneY(lane, x) + aside, from.z());
        if (flatDistance(from, hog.goal) > 3 and roomAt(self.options.bvh, hog.goal)) return;
    }
    // Nowhere to go is a reason to stay and eat.
    settle(hog, from, t);
}

fn decide(self: *const Herd, hog: *Hog, t: u32) void {
    assert(hog.hp > 0);
    const arrived = flatDistance(hog.position, hog.goal) < ARRIVED_M;
    // Compared as a difference, which survives the tick's wrap.
    const over = @as(i32, @bitCast(t -% hog.until)) >= 0;
    if (hog.mood == .graze) {
        // One in an ambush stays where the hunter has to pass it.
        if (over and self.options.plan.site != .ambush) wander(self, hog, t);
        return;
    }
    if (t % HZ == 0) {
        const stuck = flatDistance(hog.position, hog.mark) < STUCK_M;
        hog.mark = hog.position;
        // One that rams may also stand behind another.
        const waiting = threatens(hog, t) or closing(self, hog, ramReach(self, hog) + bodies.TOUCH_M) or (hog.mood == .cover and flatDistance(hog.position, hog.goal) < HIDDEN_M);
        // Those who charge jostle around the stand or keep their distance, and
        // that sorts itself out.
        const jostling = hog.mood == .charge and ((self.options.plan.site == .stand and hog.position.y() < STAND_Y) or chargePace(self, hog) < 1);
        if (stuck and !waiting and !jostling) {
            if (hog.mood == .wander) return settle(hog, hog.position, t);
            bolt(self, hog, hog.prey, t);
            if (self.options.undead.*) hog.until = t +% ZOMBIE_ASIDE_TICKS;
            return;
        }
    }
    // The herd's orders end these, and a wreck ends a raid.
    if (hog.mood == .cover or hog.mood == .charge or hog.mood == .fight) return;
    if (hog.mood == .raid) return if (over and self.leader.order.kind != .raid) settle(hog, hog.position, t);
    if (!arrived and !over) return;
    // Out of breath in the wheat, it heads back to a lane.
    if (hog.mood == .bolt) wander(self, hog, t) else settle(hog, hog.position, t);
}

/// How far to turn from the way to `goal` to walk free of everything solid.
/// The smallest turn wins, and zero if there is no way out.
fn wayAround(self: *const Herd, hog: *const Hog) f32 {
    assert(hog.position.isFinite());
    const bvh = self.options.bvh;
    const position = hog.position;
    const heading = headingOf(self, hog);
    // What stands behind the goal is not in the way. For one that hides that
    // is the bale itself.
    const reach = @min(FEEL_M, flatDistance(position, hog.goal) + 0.3);
    assert(reach > 0);
    for ([_]f32{ 0, 0.4, -0.4, 0.8, -0.8, 1.3, -1.3, 1.9, -1.9, 2.6, -2.6 }) |turn| {
        const way = math.Vec3.init(@cos(heading + turn), @sin(heading + turn), 0);
        const left = math.Vec3.init(-way.y(), way.x(), 0).scale(SHOULDER_M);
        const low = position.add(math.Vec3.init(0, 0, anatomy.GROUND_Z + FEEL_HEIGHT_M));
        if (accel.traceRay(bvh, math.Ray.init(low.add(left), way), reach).hit) continue;
        if (accel.traceRay(bvh, math.Ray.init(low.sub(left), way), reach).hit) continue;
        // The others mostly get out of the way by themselves, but not from
        // their place behind a bale.
        if (hog.mood == .cover and hogAhead(self, hog, way, reach)) continue;
        return turn;
    }
    return 0;
}

/// Whether another hog stands in the way within `reach`.
fn hogAhead(self: *const Herd, hog: *const Hog, way: math.Vec3, reach: f32) bool {
    assert(@abs(way.lengthSquared() - 1) < 1e-3);
    assert(reach > 0);
    for (self.hogs[0..self.options.count]) |*other| {
        if (other == hog or other.hp == 0) continue;
        const between = other.position.sub(hog.position);
        const along = between.x() * way.x() + between.y() * way.y();
        const aside = between.y() * way.x() - between.x() * way.y();
        if (along > 0 and along < reach and @abs(aside) < bodies.TOUCH_M) return true;
    }
    return false;
}

fn roomAt(bvh: *const accel.Bvh, place: math.Vec3) bool {
    assert(place.isFinite());
    const low = place.add(math.Vec3.init(0, 0, anatomy.GROUND_Z + FEEL_HEIGHT_M));
    // From above, because a ray that starts inside a bale misses it.
    if (accel.traceRay(bvh, math.Ray.init(place.add(math.Vec3.init(0, 0, 1)), math.Vec3.z_axis.neg()), 1 - anatomy.GROUND_Z - 0.1).hit) return false;
    for ([_]math.Vec3{ math.Vec3.x_axis, math.Vec3.y_axis, math.Vec3.x_axis.neg(), math.Vec3.y_axis.neg() }) |way| {
        if (accel.traceRay(bvh, math.Ray.init(low, way), 1.2).hit) return false;
    }
    return true;
}

/// Turn a mood into keys and mouse.
fn press(self: *const Herd, hog: *const Hog, me: *const pawn.Player, t: u32) input_state.FrameCommand {
    assert(hog.hp > 0);
    assert(std.math.isFinite(me.yaw));
    var command = input_state.zero_command;
    command.view_tick = t;
    // Up for a look around one second in every five.
    const alert = t % (5 * HZ) < HZ;
    const nod: f32 = if (hog.mood == .graze and !alert) -anatomy.DIP_MAX else 0;
    command.mouse_delta_y = points(nod - me.pitch, NOD_RAD_S);
    if (hog.mood == .graze) return command;

    const hunter = preyOf(self, hog);
    const left = flatDistance(me.position, hog.goal);
    // In its place behind the bale it watches the hunter.
    const placed = hog.mood == .cover and left < HIDDEN_M * 0.5;
    const way = if (placed) headingTo(me.position, hunter) else headingOf(self, hog) + hog.detour;
    const weaves = hog.mood == .fight and hog.detour == 0 and left > SWERVE_FROM_M;
    const swerve = if (weaves) SWERVE_RAD * @sin(std.math.tau * @as(f32, @floatFromInt((t + hog.stride) % SWERVE_TICKS)) / SWERVE_TICKS) else 0;
    const turn = std.math.wrap(way + swerve - me.yaw, std.math.pi);
    const runs = hog.mood != .wander;
    command.mouse_delta_x = points(turn, if (runs) BOLT_TURN_RAD_S else TURN_RAD_S);
    if (placed) return command;
    if (hog.mood == .charge) command.melee = @intFromBool(gores(me, hunter, melee.REACH_M));
    if (hog.mood == .fight) command.melee = @intFromBool(gores(me, hunter, FIGHT_DASH_M));
    const sound: f32 = switch (hog.mood) {
        .graze => unreachable,
        .wander => if (left > FAR_M) TROT else AMBLE,
        .raid => if (isBoss(self, hog)) BOSS_PACE else if (self.leader.order.kind == .raid) 1 else TROT,
        .bolt => 1,
        .fight => FIGHT_PACE,
        .charge => chargePace(self, hog) * @as(f32, if (isBoss(self, hog)) BOSS_PACE else 1),
        .cover => std.math.clamp(left / BRAKE_M, AMBLE, 1),
    };
    const limps = hog.hp < vitals.MAX_HP and !isBoss(self, hog) and !self.options.undead.*;
    const own = if (self.options.undead.*) sound * ZOMBIE_PACES[@min(hog.deaths, ZOMBIE_PACES.len - 1)] else sound;
    const pace = if (limps) @min(own, LIMP) else own;
    // It walks where it faces, so it slows down until it faces its way.
    command.move_forward = if (@abs(turn) < 0.6) pace else pace * 0.4;
    assert(command.move_forward <= pawn.SPRINT_MAX);
    return command;
}

/// Whether a swing now would land, with the hunter `reach` away at most.
/// `melee.zig` has the last word.
fn gores(me: *const pawn.Player, hunter: math.Vec3, reach: f32) bool {
    assert(me.position.isFinite());
    assert(reach >= melee.REACH_M);
    const turn = std.math.wrap(headingTo(me.position, hunter) - me.yaw, std.math.pi);
    return @abs(hunter.z() - me.position.z()) < LEVEL_M and flatDistance(me.position, hunter) < reach and @abs(turn) < 0.6;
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
    herd: Herd,
    has_boss: bool,
    undead: bool,
    tick: u32,

    const map_bake = @import("../geom/bake.zig");
    const geom = @import("../geom/comptime.zig");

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
            const command = lookup(&self.herd, @intCast(slot), self.tick).?;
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

    settle(hog, player.position, herd.tick);
    friend.position = player.position.add(math.Vec3.init(FIGHT_M - 1, 0, 0));
    for (0..WARN_TICKS) |_| meadow.step();
    try testing.expectEqual(.fight, hog.mood);
    try testing.expect(@abs(std.math.wrap(headingTo(player.position, friend.position) - player.yaw, std.math.pi)) < 0.1);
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
        meadow.hunter.position = player.position.add(math.Vec3.init(0, -0.5 * (FIGHT_M + FIGHT_JOIN_M), 0));
        meadow.step();
        try testing.expectEqual(.graze, hog.mood);
        meadow.health.hp[0] -= 60;
        meadow.health.last_attacker[0] = vitals.HOST_INDEX;
        meadow.step();
        try testing.expectEqual(@as(Mood, if (quiet) .bolt else .fight), hog.mood);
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
            loud.pitch = std.math.atan2(way.z(), flatDistance(way, math.Vec3.zero));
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

test "hog: an ambush lies in the wheat until the hunter comes by, then goes for him" {
    for (0..12) |seed| {
        const meadow = try Meadow.initOn(&plans.forSite(.farm, .ambush, seed), 3, seed);
        defer testing.allocator.destroy(meadow);
        // However long he takes to set out.
        for (0..60 * HZ) |_| meadow.step();
        for (meadow.herd.hogs[0..3], 0..) |*hog, index| {
            const lair = meadow.level.plan.entry(index);
            try testing.expect(flatDistance(hog.position, math.Vec3.init(lair.x, lair.y, 0)) < 1);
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
    try testing.expect(flatDistance(start, player.position) > 7);

    settle(hog, player.position, meadow.herd.tick);
    meadow.health.hp[0] -= 10;
    meadow.step();
    try testing.expectEqual(.bolt, hog.mood);
    // Half as fast as before, once it has turned.
    for (0..HZ) |_| meadow.step();
    const limps = player.position;
    for (0..HZ) |_| meadow.step();
    try testing.expectApproxEqAbs(0.5 * pawn.WALK_SPEED_M_S, flatDistance(limps, player.position), 0.3);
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
    meadow.hunter.position = first.add(math.Vec3.init(FIGHT_M - 1, 0, 0));
    meadow.step();
    try testing.expectEqual(.fight, herd.hogs[0].mood);
    // It squeals once and stays where it is with its head down, facing him.
    const squeal = herd.hogs[herd.nextSqueal().?].position;
    try testing.expect(flatDistance(first, squeal) < 0.1);
    for (0..WARN_TICKS - 2) |_| meadow.step();
    try testing.expect(flatDistance(squeal, players[0].position) < 0.3);
    try testing.expect(players[0].pitch < -anatomy.DIP_MAX);
    try testing.expect(@abs(std.math.wrap(headingTo(players[0].position, meadow.hunter.position) - players[0].yaw, std.math.pi)) < 0.1);
    for (0..HZ / 2) |_| meadow.step();
    try testing.expect(flatDistance(squeal, players[0].position) > 1);
    // A hit does not turn it around.
    meadow.health.hp[0] -= 24;
    meadow.weapon.shots_fired += 1;
    var gored = false;
    for (0..8 * HZ) |_| {
        meadow.step();
        var fighters: u32 = 0;
        for (&herd.hogs) |*hog| fighters += @intFromBool(hog.mood == .fight);
        try testing.expect(fighters <= CHARGERS_MAX);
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
                    nearest = @min(nearest, flatDistance(player.position, other.position));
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
            if (flatDistance(player.position, meadow.hunter.position) > 5) fastest = @max(fastest, speed);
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
    for (meadow.peer_players.players[0..limits.MAX_HOGS]) |*player| nearest = @min(nearest, flatDistance(player.position, meadow.hunter.position));
    try testing.expect(nearest > 5);
    meadow.health.hp[vitals.HOST_INDEX] = vitals.MAX_HP;
    for (0..60 * HZ) |_| {
        meadow.step();
        if (melee.reaches(&meadow.peer_players.players[bitten.?], &meadow.hunter, &meadow.bvh) != null) break;
    } else return error.TestUnexpectedResult;
    try testing.expectEqual(whole, meadow.farm.left);
    try testing.expectEqualDeep(kept, meadow.memory);
}
