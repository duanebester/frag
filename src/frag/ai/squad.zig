//! The bots people play with and against, offline or on a server: one shared
//! mind (`tactics.zig`) per bot, plus what makes a group of them fun to
//! fight.
//!
//! In a duel each side shoots as fast as it can. Four bots doing that to
//! one person would end every fight in two seconds, so only a couple may
//! shoot at the same person and the rest move. They also tell each other
//! where someone was last seen, the way a team talks.
//!
//! With teams, bots fight everyone on the other side, bots included, and
//! only share what their own side has seen. Without, they all go after the
//! people.
//!
//! Bots live where the match is decided. A client sees them as players in
//! its snapshots and never runs any of this.

const std = @import("std");
const assert = std.debug.assert;

const input_state = @import("../../game/input_state.zig");
const geom = @import("../../geom/comptime.zig");
const limits = @import("../../limits.zig");
const math = @import("../../core/math.zig");
const pathing = @import("routes.zig");
const pawn = @import("../../game/player.zig");
const peers = @import("../../sim/peer_players.zig");
const plays = @import("plays.zig");
const rng = @import("../../core/rng.zig");
const tactics = @import("tactics.zig");
const teams = @import("../../sim/teams.zig");
const vitals = @import("../../sim/health.zig");
const weapons = @import("../../sim/weapons.zig");

const HZ = limits.SIM_HZ;
pub const MAX_MEMBERS: u32 = limits.MAX_NET_PLAYERS;
/// Fighters are numbered like the health table: bots and clients by slot,
/// and the player at this machine as `vitals.HOST_INDEX`.
pub const MAX_FIGHTERS: u32 = vitals.HEALTH_TABLE_SIZE;
/// Bots that may attack one fighter at once, and how long each keeps its turn.
const SHOOTERS_MAX: u32 = 2;
const TURN_TICKS: u32 = 2 * HZ;
/// Between a bot seeing the player and its first shot.
const WARNING_TICKS: u32 = HZ * 3 / 5;
/// Between two bursts of one bot.
const BURST_PAUSE_TICKS: u32 = HZ * 9 / 10;
/// A side throws one grenade in about this long, so blasts stay events.
const GRENADE_PAUSE_TICKS: u32 = 5 * HZ;
/// Aiming straight at someone this far away sets it off near them, and
/// nearer than this the thrower would be in the blast.
const GRENADE_NEAR_M: f32 = 9;
const GRENADE_FAR_M: f32 = 17;
/// A callout older than this is no longer worth following.
const CALLOUT_TICKS: u32 = 12 * HZ;
/// Further than anyone moves in a tick, so the bot was put somewhere.
const TELEPORT_M: f32 = 1.5;
/// Posts compared when picking where to pin the player from.
const PIN_CHOICES: u32 = 64;
const PIN_NEAR_M: f32 = 8;
const PIN_FAR_M: f32 = 32;
/// Two posts in one play are at least this far apart.
const POST_APART_M: f32 = 5;
/// Bots that gather stand within about this much of each other.
const GATHER_SPREAD_M: f32 = 3;

/// What the director wants from one bot. It replaces the bot's own choice
/// of lane and style until it runs out. Whom to shoot at stays up to the
/// bot, so nobody runs past an enemy because of an order.
pub const Order = struct {
    style: tactics.Style,
    lane: u32,
    /// Where to end up; see `Mind.spot`.
    spot: ?u32,
    /// Go to `spot` at once, not through the lane first.
    direct: bool,
    until: u32,
};

const Member = struct {
    mind: tactics.Mind,
    /// The fighter it is up against, or looks for right now.
    foe: u32,
    alive: bool,
    hp: u16,
    position: math.Vec3,
    order: ?Order,
    turn_until: u32,
    next_burst: u32,
};

/// Where a side last saw an enemy, and when.
const Sighting = struct { at: math.Vec3, tick: ?u32 };

/// ~2 MiB, mostly the route planner. Heap-allocate it.
pub const Squad = struct {
    ground: *const tactics.Ground,
    peer_players: *const peers.PeerPlayers,
    /// The player at this machine.
    host: *const pawn.Player,
    health: *const vitals.HealthState,
    /// Bots take the player slots from here on; people have those below.
    first_slot: u32,
    count: u32,
    /// Null while bots fight only people.
    teams: ?*const teams.Teams,
    /// The first this many bots are the enemy, and the director leads
    /// them. The rest are on the host's side.
    enemy_count: u32,
    members: [MAX_MEMBERS]Member,
    planner: pathing.Planner,
    /// The bot that may use it this tick. One a tick, so that an order to a
    /// whole team costs no more in any one frame than an order to one bot.
    planning: ?u32,
    /// Where each fighter was over the last few ticks.
    trails: [MAX_FIGHTERS][tactics.AIM_LAG_TICKS]math.Vec3,
    here: [MAX_FIGHTERS]bool,
    tick: u32,
    /// By `teams.Side`.
    sightings: [2]Sighting,
    /// When each side may throw again.
    next_grenade: [2]u32,
    /// Bots leave everyone alone. For drills.
    peaceful: bool,

    pub const Options = struct {
        ground: *const tactics.Ground,
        peer_players: *const peers.PeerPlayers,
        host: *const pawn.Player,
        health: *const vitals.HealthState,
        first_slot: u32,
        count: u32,
        teams: ?*const teams.Teams,
        enemy_count: u32,
        seed: u64,
    };

    pub noinline fn initInPlace(self: *Squad, options: *const Options) void {
        assert(options.first_slot + options.count <= limits.MAX_NET_PLAYERS);
        assert(options.ground.lane_count > 0);
        assert(options.enemy_count <= options.count);
        if (options.teams == null) assert(options.enemy_count == options.count);
        self.ground = options.ground;
        self.peer_players = options.peer_players;
        self.host = options.host;
        self.health = options.health;
        self.first_slot = options.first_slot;
        self.count = options.count;
        self.teams = options.teams;
        self.enemy_count = options.enemy_count;
        self.trails = @splat(@splat(math.Vec3.zero));
        self.here = @splat(false);
        self.tick = 0;
        self.planning = null;
        self.planner.initInPlace(limits.MAX_PLAN_PLACES_PER_TICK);
        self.sightings = @splat(.{ .at = math.Vec3.zero, .tick = null });
        self.next_grenade = @splat(GRENADE_PAUSE_TICKS);
        self.peaceful = false;
        var state = options.seed;
        for (&self.members) |*member| {
            rng.initInPlace(&member.mind.random, rng.splitMix64(&state));
            member.foe = vitals.HOST_INDEX;
            member.alive = false;
            member.hp = 0;
            member.position = math.Vec3.zero;
            member.order = null;
            member.turn_until = 0;
            member.next_burst = 0;
        }
    }

    /// Whoever holds this number, or null if nobody does.
    pub fn fighter(self: *const Squad, index: u32) ?*const pawn.Player {
        assert(index < MAX_FIGHTERS);
        if (index == vitals.HOST_INDEX) return self.host;
        assert(index < limits.MAX_NET_PLAYERS);
        return if (self.peer_players.state[index] == .active) &self.peer_players.players[index] else null;
    }

    /// The same, but null for a bot.
    pub fn person(self: *const Squad, index: u32) ?*const pawn.Player {
        assert(index < MAX_FIGHTERS);
        assert(self.first_slot <= limits.MAX_NET_PLAYERS);
        const is_bot = index >= self.first_slot and index < self.first_slot + self.count;
        return if (is_bot) null else self.fighter(index);
    }

    pub fn living(self: *const Squad, index: u32) bool {
        assert(index < MAX_FIGHTERS);
        return self.fighter(index) != null and vitals.isAlive(self.health, index);
    }

    /// Whether bot `index` should fight `who`, who is alive.
    fn hunts(self: *const Squad, index: u32, who: u32) bool {
        assert(index < self.count);
        if (self.peaceful or !self.living(who)) return false;
        if (self.teams == null) return self.person(who) != null;
        const me = self.first_slot + index;
        return who != me and !teams.allied(self.teams, me, who);
    }

    fn sideOf(self: *const Squad, index: u32) teams.Side {
        assert(index < self.count);
        const table = self.teams orelse return .east;
        return table.sides[self.first_slot + index];
    }

    pub fn bot(self: *const Squad, index: u32) *const pawn.Player {
        assert(index < self.count);
        return &self.peer_players.players[self.first_slot + index];
    }

    fn reloading(self: *const Squad, index: u32) bool {
        assert(index < self.count);
        assert(self.first_slot + index < limits.MAX_NET_PLAYERS);
        return weapons.reloadAge(&self.peer_players.weapons[self.first_slot + index]) != null;
    }

    pub fn botHealth(self: *const Squad, index: u32) u16 {
        assert(index < self.count);
        return self.health.hp[self.first_slot + index];
    }

    /// Give a bot an order. It drops what it was doing unless it is hurt.
    pub fn command(self: *Squad, index: u32, order: Order) void {
        assert(index < self.count);
        assert(order.lane < self.ground.lane_count);
        if (order.direct) assert(order.spot != null);
        const member = &self.members[index];
        member.order = order;
        if (!member.alive) return; // It starts its next life with it.
        const mind = &member.mind;
        mind.style = order.style;
        mind.lane = order.lane;
        mind.spot = order.spot;
        mind.in_lane = order.direct;
        mind.hold_until = 0;
        if (!mind.hiding) mind.walker.goal = null;
    }

    /// Carry out one bot's part of a play, on the map as it is now.
    /// `taken` are the posts others got in the same play.
    pub fn assign(self: *Squad, index: u32, task: plays.Task, target: math.Vec3, taken: []const math.Vec3, until: u32) ?math.Vec3 {
        assert(index < self.count);
        assert(task.lane < self.ground.lane_count);
        const routes = self.ground.routes;
        const spot: ?u32 = switch (task.duty) {
            .home => self.homePlace(index),
            .gather => self.gatherPlace(index, task.lane, self.ground.routes.positions[self.homePlace(index)]),
            .march => self.gatherPlace(index, task.lane, target),
            .post => self.postFor(index, target, taken),
            .strike => pathing.placeAt(routes, target) orelse
                pathing.pickPlace(routes, self.ground.map, self.ground.lanes[task.lane], &self.members[index].mind.random),
            .roam => null,
        };
        const style: tactics.Style = switch (task.duty) {
            .home, .gather, .post, .march => .holder,
            .strike => .rusher,
            .roam => .flanker,
        };
        self.command(index, .{ .style = style, .lane = task.lane, .spot = spot, .direct = task.duty == .strike, .until = until });
        return if (spot) |place| routes.positions[place] else null;
    }

    /// Where this bot waits for its team: one of its side's own spawns.
    fn homePlace(self: *const Squad, index: u32) u32 {
        const pairs: u32 = @intCast(self.ground.map.spawns.len / 2);
        assert(pairs > 0);
        assert(index < self.count);
        return self.ground.routes.spawn_places[index % pairs * 2 + @backingInt(self.sideOf(index))];
    }

    /// The part of a lane nearest to `near`, a little apart from the others
    /// there.
    fn gatherPlace(self: *Squad, index: u32, lane: u32, near: math.Vec3) ?u32 {
        const ground = self.ground;
        assert(lane < ground.lane_count);
        const zone = &ground.map.zones[ground.lanes[lane]];
        assert(near.isFinite());
        const random = &self.members[index].mind.random;
        var best: ?u32 = null;
        var best_distance = std.math.inf(f32);
        for (ground.routes.positions[0..ground.routes.count], 0..) |position, place| {
            if (!pathing.contains(zone.bounds_min, zone.bounds_max, position)) continue;
            const distance = position.sub(near).length() + rng.next_range_f32(random, 0, GATHER_SPREAD_M);
            assert(std.math.isFinite(distance));
            if (distance >= best_distance) continue;
            best_distance = distance;
            best = @intCast(place);
        }
        return best;
    }

    /// A post with a clear shot at someone standing at `target` and a good
    /// view, on this bot's side of it and away from the `taken` ones, so
    /// that the lines of fire cross. Null if none turns up.
    fn postFor(self: *Squad, index: u32, target: math.Vec3, taken: []const math.Vec3) ?u32 {
        assert(index < self.count);
        assert(target.isFinite());
        const ground = self.ground;
        const chest = target.add(math.Vec3.init(0, 0, pawn.BODY_CENTER_Z_OFFSET_M));
        const home = ground.routes.positions[self.homePlace(index)];
        var best: ?u32 = null;
        for (0..PIN_CHOICES) |_| {
            const place = rng.next_u32_below(&self.members[index].mind.random, ground.routes.count);
            const position = ground.routes.positions[place];
            const eye = position.add(math.Vec3.init(0, 0, pawn.EYE_HEIGHT_FROM_CENTER));
            const distance = eye.sub(chest).length();
            if (distance < PIN_NEAR_M or distance > PIN_FAR_M) continue;
            // Getting behind the enemy is somebody else's job.
            if (position.sub(home).length() > target.sub(home).length()) continue;
            if (best) |known| if (ground.views[place] <= ground.views[known]) continue;
            const crowded = for (taken) |other| {
                if (other.sub(position).length() < POST_APART_M) break true;
            } else false;
            if (crowded) continue;
            if (tactics.clearBetween(ground.bvh, eye, chest)) best = place;
        }
        return best;
    }

    /// Whether a bot stands where its order sent it.
    pub fn inPlace(self: *const Squad, index: u32) bool {
        assert(index < self.count);
        const mind = &self.members[index].mind;
        assert(mind.lane < self.ground.lane_count or !self.members[index].alive);
        return self.members[index].alive and mind.style == .holder and mind.in_lane;
    }

    /// Whether one of the director's bots has `who` in view.
    pub fn spotted(self: *const Squad, who: u32) bool {
        assert(who < MAX_FIGHTERS);
        assert(self.enemy_count <= self.count);
        for (self.members[0..self.enemy_count]) |*member| {
            if (member.alive and member.foe == who and member.mind.seen_since != null) return true;
        }
        return false;
    }

    /// The map changed shape: `ground` is what the bots know from now on.
    pub fn moveTo(self: *Squad, ground: *const tactics.Ground) void {
        assert(ground.lane_count == self.ground.lane_count);
        assert(ground.map == self.ground.map);
        if (ground == self.ground) return;
        self.ground = ground;
        for (self.members[0..self.count]) |*member| {
            // Places are numbered per ground, so old ones mean nothing.
            if (!member.alive) continue;
            member.mind.walker.initInPlace();
            member.mind.hiding = false;
            member.mind.spot = null;
            member.mind.cover_after = 0;
        }
        for (self.members[0..self.count]) |*member| if (member.order) |*order| {
            order.spot = null;
            order.direct = false;
        };
    }
};

/// Sim's per-tick question: what does the bot in `slot` press? Null for a
/// slot that is not a bot's. Matches `tick.PeerInputLookupFn`.
pub fn lookup(context: *anyopaque, slot: u32, tick_index: u64) ?input_state.FrameCommand {
    const self: *Squad = @ptrCast(@alignCast(context));
    assert(slot < limits.MAX_NET_PLAYERS);
    if (slot < self.first_slot or slot >= self.first_slot + self.count) return null;
    // Sim starts at tick 0, which minds use for "never".
    const t: u32 = @intCast(tick_index + 1);
    if (t != self.tick) beginTick(self, t);
    const index = slot - self.first_slot;
    const member = &self.members[index];
    const me = self.bot(index);
    const hp = self.botHealth(index);
    notice(self, index, me, hp, t);
    if (hp == 0) return input_state.zero_command;
    if (t % tactics.LOOK_TICKS == 0) lookForSomeone(self, index, t);

    // Someone who just left stays in view of nobody.
    const foe = self.fighter(member.foe) orelse self.host;
    const planning = self.planning == index;
    if (planning) member.mind.walker.waiting = false;
    var command = member.mind.think(&.{
        .ground = self.ground,
        .planner = if (planning) &self.planner else null,
        .me = me,
        .hp = hp,
        .foe = foe,
        .foe_alive = self.hunts(index, member.foe),
        .foe_lagged = self.trails[member.foe][(t + 1) % tactics.AIM_LAG_TICKS],
        .rounds = self.peer_players.weapons[slot].rounds,
        .t = t,
    });
    if (member.mind.seen_since) |since| {
        self.sightings[@backingInt(self.sideOf(index))] = .{ .at = foe.position, .tick = t };
        if (t - since < WARNING_TICKS) {
            command.fire = 0;
            command.melee = 0;
        }
    }
    if (command.fire > 0.5 and t < member.turn_until) command.grenade = @intFromBool(throwNow(self, index, me, foe, t));
    if (command.fire > 0.5) {
        if (t < member.turn_until and t >= member.next_burst) {
            member.next_burst = t + BURST_PAUSE_TICKS;
        } else command.fire = 0;
    }
    // Only whoever has a turn may attack at all.
    if (t >= member.turn_until) command.melee = 0;
    // A server checks each shot against the tick its shooter was looking
    // at, and one that names no tick hits nobody. Bots see the present.
    command.view_tick = t;
    return command;
}

/// Whether a bot that is on target should throw instead of shoot.
fn throwNow(self: *Squad, index: u32, me: *const pawn.Player, foe: *const pawn.Player, t: u32) bool {
    assert(index < self.count);
    const side = @backingInt(self.sideOf(index));
    if (t < self.next_grenade[side]) return false;
    if (self.peer_players.weapons[self.first_slot + index].grenades == 0) return false;
    const way = foe.position.sub(me.position);
    const flat = @sqrt(way.x() * way.x() + way.y() * way.y());
    assert(std.math.isFinite(flat));
    if (flat < GRENADE_NEAR_M or flat > GRENADE_FAR_M or @abs(way.z()) > 1.5) return false;
    // Uneven, so nobody can count the seconds.
    const random = &self.members[index].mind.random;
    self.next_grenade[side] = t + GRENADE_PAUSE_TICKS / 2 + rng.next_u32_below(random, GRENADE_PAUSE_TICKS);
    return true;
}

/// Keep up with what the simulation did to this bot since the last tick.
fn notice(self: *Squad, index: u32, me: *const pawn.Player, hp: u16, t: u32) void {
    const member = &self.members[index];
    assert(hp <= vitals.MAX_HP);
    assert(me.position.isFinite());
    defer {
        member.alive = hp > 0;
        member.hp = hp;
        member.position = me.position;
    }
    if (hp == 0) return;
    const moved = me.position.sub(member.position).length() > TELEPORT_M;
    if (!member.alive or moved) {
        enter(self, index, me, t);
    } else if (hp < member.hp) feelShot(self, index, me, t);
    if (member.order) |order| if (t >= order.until) {
        member.order = null;
    };
    // Its own idea of where to end up: wherever anyone was last seen.
    if (member.order == null) member.mind.spot = if (member.mind.style == .holder) null else lastSeen(self, self.sideOf(index), t);
}

/// Turn to whoever shot. Damage does not say who that was, so an unseen
/// shooter is taken to be the nearest enemy.
fn feelShot(self: *Squad, index: u32, me: *const pawn.Player, t: u32) void {
    const member = &self.members[index];
    assert(member.alive);
    assert(me.position.isFinite());
    if (member.mind.seen_since == null) {
        var nearest = std.math.inf(f32);
        for (0..MAX_FIGHTERS) |other| {
            const who: u32 = @intCast(other);
            if (!self.hunts(index, who)) continue;
            const distance = self.fighter(who).?.position.sub(me.position).length();
            if (distance >= nearest) continue;
            nearest = distance;
            member.foe = who;
        }
    }
    if (!self.hunts(index, member.foe)) return;
    const foe = self.fighter(member.foe).?;
    member.mind.feel(pawn.eyePosition(foe), t);
}

/// A bot checks for one enemy at a time. While it sees nobody it goes
/// round all of them, unless it was just shot at.
fn lookForSomeone(self: *Squad, index: u32, t: u32) void {
    const member = &self.members[index];
    assert(member.alive);
    assert(member.foe < MAX_FIGHTERS);
    const alive = self.hunts(index, member.foe);
    if (alive and (member.mind.seen_since != null or t < member.mind.alert_until)) return;
    for (1..MAX_FIGHTERS + 1) |step| {
        const who: u32 = @intCast((member.foe + step) % MAX_FIGHTERS);
        if (self.hunts(index, who)) return face(member, who);
    }
}

fn face(member: *Member, who: u32) void {
    assert(who < MAX_FIGHTERS);
    if (member.foe == who) return;
    member.foe = who;
    member.mind.seen_since = null;
    member.turn_until = 0;
    assert(member.foe == who);
}

fn enter(self: *Squad, index: u32, me: *const pawn.Player, t: u32) void {
    const member = &self.members[index];
    assert(self.ground.lane_count > 0);
    const random = &member.mind.random;
    const order = member.order;
    member.mind.enter(me.position, .{
        .style = if (order) |o| o.style else @fromBackingInt(@intCast(rng.next_u32_below(random, tactics.STYLE_COUNT))),
        .lane = if (order) |o| o.lane else rng.next_u32_below(random, self.ground.lane_count),
        .side = @backingInt(self.sideOf(index)),
    }, t);
    if (order) |o| {
        member.mind.spot = o.spot;
        member.mind.in_lane = o.direct;
    }
    member.turn_until = 0;
    assert(member.mind.lane < self.ground.lane_count);
}

fn lastSeen(self: *const Squad, side: teams.Side, t: u32) ?u32 {
    const sighting = &self.sightings[@backingInt(side)];
    const when = sighting.tick orelse return null;
    assert(t >= when);
    assert(sighting.at.isFinite());
    if (t - when > CALLOUT_TICKS) return null;
    return pathing.placeAt(self.ground.routes, sighting.at);
}

/// Once a tick: remember where everyone was, and hand out turns to shoot.
fn beginTick(self: *Squad, t: u32) void {
    assert(t > 0);
    self.tick = t;
    for (&self.trails, &self.here, 0..) |*trail, *here, index| {
        const someone = self.fighter(@intCast(index));
        // A newcomer has no past to aim at yet.
        if (someone) |player| if (!here.*) {
            trail.* = @splat(player.position);
        };
        here.* = someone != null;
        if (someone) |player| trail[t % tactics.AIM_LAG_TICKS] = player.position;
    }
    var shooting: [MAX_FIGHTERS]u32 = @splat(0);
    for (self.members[0..self.count], 0..) |*member, index| {
        // Losing sight of someone, or running dry, gives the turn to
        // another bot.
        const armed = !self.reloading(@intCast(index));
        if (!member.alive or !armed or member.mind.seen_since == null) member.turn_until = 0;
        shooting[member.foe] += @intFromBool(member.turn_until > t);
    }
    for (&shooting, self.here, 0..) |*turns, here, who| {
        if (!here) continue;
        while (turns.* < SHOOTERS_MAX) : (turns.* += 1) {
            const next = longestWaiting(self, @intCast(who), t) orelse break;
            self.members[next].turn_until = t + TURN_TICKS;
        }
        assert(turns.* <= SHOOTERS_MAX);
    }
    self.planning = nextToPlan(self);
}

/// The bot whose search is unfinished, or else the next one after it that
/// waits to plan, so that everyone gets a turn.
fn nextToPlan(self: *const Squad) ?u32 {
    assert(self.count <= MAX_MEMBERS);
    const last = self.planning orelse 0;
    assert(last < MAX_MEMBERS);
    const unfinished = self.members[last].mind.walker.searching and self.planner.owner == &self.members[last].mind.walker;
    const first: u32 = if (unfinished) 0 else 1;
    for (first..self.count + 1) |step| {
        const index: u32 = @intCast((last + step) % self.count);
        if (self.members[index].alive and self.members[index].mind.walker.waiting) return index;
    }
    return null;
}

/// The bot that has gone longest without a turn among those who can see
/// `who`.
fn longestWaiting(self: *const Squad, who: u32, t: u32) ?u32 {
    assert(self.count <= MAX_MEMBERS);
    assert(t == self.tick);
    var best: ?u32 = null;
    for (self.members[0..self.count], 0..) |*member, index| {
        if (member.foe != who or !member.alive or member.mind.seen_since == null) continue;
        if (member.turn_until > t or self.reloading(@intCast(index))) continue;
        if (best) |known| if (member.next_burst >= self.members[known].next_burst) continue;
        best = @intCast(index);
    }
    return best;
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

/// A squad on a map with a player who stands still, moved by the real
/// movement code but without weapons, so nobody dies.
const Drill = struct {
    pool: map_bake.MapPool,
    bvh: accel.Bvh,
    ground: tactics.Ground,
    peer_players: peers.PeerPlayers,
    health: vitals.HealthState,
    player: pawn.Player,
    squad: Squad,
    tick: u32,
    /// Tick each bot last pulled the trigger, and the shortest wait between
    /// two pulls by the same bot.
    fired: [MAX_MEMBERS]?u32,
    shortest_pause: u32,

    const accel = @import("../../core/bvh.zig");
    const map_bake = @import("../../geom/bake.zig");

    fn init(desc: *const map_bake.MapDesc, count: u32) !*Drill {
        const self = try testing.allocator.create(Drill);
        errdefer testing.allocator.destroy(self);
        const map = try map_bake.bake(&self.pool, desc);
        geom.buildTree(&self.bvh, map);
        self.ground = try tactics.Ground.init(testing.allocator, map, &self.bvh);
        peers.peerPlayersInitInPlace(&self.peer_players);
        vitals.healthInitInPlace(&self.health);
        pawn.initInPlace(&self.player, map.spawns[0], 0);
        for (0..count) |slot| peers.peerActivate(&self.peer_players, @intCast(slot), map.spawns[slot % 2 * 2 + 1], 0);
        self.squad.initInPlace(&.{ .ground = &self.ground, .peer_players = &self.peer_players, .host = &self.player, .health = &self.health, .first_slot = 0, .count = count, .teams = null, .enemy_count = count, .seed = 5 });
        self.tick = 0;
        self.fired = @splat(null);
        self.shortest_pause = std.math.maxInt(u32);
        return self;
    }

    fn deinit(self: *Drill) void {
        self.ground.deinit(testing.allocator);
        testing.allocator.destroy(self);
    }

    /// Advance a tick and return how many bots pulled the trigger.
    fn step(self: *Drill) u32 {
        var shots: u32 = 0;
        for (0..self.squad.count) |slot| {
            const command = lookup(&self.squad, @intCast(slot), self.tick).?;
            if (command.fire > 0.5) {
                shots += 1;
                if (self.fired[slot]) |last| self.shortest_pause = @min(self.shortest_pause, self.tick - last);
                self.fired[slot] = self.tick;
            }
            pawn.update(&self.peer_players.players[slot], &command, 1.0 / @as(f32, HZ), &self.bvh);
        }
        self.tick += 1;
        return shots;
    }
};

test "squad: bots find a player who stands still, and take turns shooting" {
    const drill = try Drill.init(@import("../maps/catalog.zig").default_desc, 4);
    defer drill.deinit();
    var shots: u32 = 0;
    for (0..40 * HZ) |_| {
        shots += drill.step();
        var turns: u32 = 0;
        for (drill.squad.members[0..4]) |*member| turns += @intFromBool(member.turn_until > drill.squad.tick);
        try testing.expect(turns <= SHOOTERS_MAX);
    }
    try testing.expect(shots > 15);
    // 0.9 s. The pause is each bot's own: one that takes over a turn may
    // shoot at once.
    try testing.expect(drill.shortest_pause >= HZ * 9 / 10);
}

test "squad: an ordered bot climbs to its post and an order runs out" {
    const skyline = @import("../maps/skyline.zig");
    const drill = try Drill.init(&skyline.desc, 1);
    defer drill.deinit();
    const map = drill.ground.map;
    var bridge: u32 = 0;
    while (!std.mem.eql(u8, map.zones[drill.ground.lanes[bridge]].name, "bridge")) bridge += 1;
    const zone = drill.ground.lanes[bridge];
    _ = drill.step();
    drill.squad.command(0, .{ .style = .holder, .lane = bridge, .direct = false, .spot = pathing.pickPlace(drill.ground.routes, map, zone, &drill.squad.members[0].mind.random), .until = 12 * HZ });
    for (0..12 * HZ) |_| _ = drill.step();
    try testing.expect(pathing.zonesAt(map, drill.peer_players.players[0].position) & (@as(u64, 1) << @intCast(zone)) != 0);
    for (0..HZ) |_| _ = drill.step();
    try testing.expectEqual(null, drill.squad.members[0].order);
}

test "squad: on a server, bots share the shooting and let go of someone who leaves" {
    const drill = try Drill.init(@import("../maps/catalog.zig").default_desc, 0);
    defer drill.deinit();
    const map = drill.ground.map;
    const first: u32 = 27;
    const client: u32 = 2;
    // The client stands where bots start. The host is at the far end.
    peers.peerActivate(&drill.peer_players, client, map.spawns[1], 0);
    for (0..4) |index| peers.peerActivate(&drill.peer_players, @intCast(first + index), map.spawns[index % map.spawns.len], 0);
    drill.squad.initInPlace(&.{ .ground = &drill.ground, .peer_players = &drill.peer_players, .host = &drill.player, .health = &drill.health, .first_slot = first, .count = 4, .teams = null, .enemy_count = 4, .seed = 5 });
    try testing.expectEqual(null, lookup(&drill.squad, client, 0));
    var shots: [MAX_FIGHTERS]u32 = @splat(0);
    for (0..80 * HZ) |tick| {
        if (tick == 40 * HZ) {
            try testing.expect(shots[client] > 5);
            shots[client] = 0;
            peers.peerDeactivate(&drill.peer_players, client);
        }
        for (0..4) |index| {
            const slot: u32 = @intCast(first + index);
            const command = lookup(&drill.squad, slot, drill.tick).?;
            // Without it the server would let every shot miss.
            try testing.expectEqual(drill.tick + 1, command.view_tick);
            shots[drill.squad.members[index].foe] += @intFromBool(command.fire > 0.5);
            pawn.update(&drill.peer_players.players[slot], &command, 1.0 / @as(f32, HZ), &drill.bvh);
        }
        var turns: [MAX_FIGHTERS]u32 = @splat(0);
        for (drill.squad.members[0..4]) |*member| turns[member.foe] += @intFromBool(member.turn_until > drill.squad.tick);
        for (turns) |count| try testing.expect(count <= SHOOTERS_MAX);
        drill.tick += 1;
    }
    try testing.expectEqual(0, shots[client]);
    try testing.expect(shots[vitals.HOST_INDEX] > 5);
}

test "squad: teams fight each other from their own ends, and spare their own" {
    const skyline = @import("../maps/skyline.zig");
    const drill = try Drill.init(&skyline.desc, 0);
    defer drill.deinit();
    const map = drill.ground.map;
    var table: teams.Teams = undefined;
    table.initInPlace(.{ .first_slot = 0, .enemies = 3, .teammates = 3 });
    for (map.spawns, 0..) |spawn, index| table.addSpot(if (index % 2 == 0) .west else .east, .{ .position = spawn, .yaw = 0 });
    for (0..6) |slot| {
        const spot = table.spotFor(@intCast(slot), 0);
        peers.peerActivate(&drill.peer_players, @intCast(slot), spot.position, spot.yaw);
    }
    drill.squad.initInPlace(&.{ .ground = &drill.ground, .peer_players = &drill.peer_players, .host = &drill.player, .health = &drill.health, .first_slot = 0, .count = 6, .teams = &table, .enemy_count = 3, .seed = 5 });
    var shots: [2]u32 = @splat(0);
    var at_bots: u32 = 0;
    for (0..40 * HZ) |_| {
        for (0..6) |index| {
            const slot: u32 = @intCast(index);
            const command = lookup(&drill.squad, slot, drill.tick).?;
            pawn.update(&drill.peer_players.players[slot], &command, 1.0 / @as(f32, HZ), &drill.bvh);
            if (command.fire < 0.5) continue;
            const foe = drill.squad.members[index].foe;
            try testing.expect(foe != slot);
            try testing.expect(table.sides[foe] != table.sides[slot]);
            shots[@backingInt(table.sides[slot])] += 1;
            at_bots += @intFromBool(foe != vitals.HOST_INDEX);
        }
        drill.tick += 1;
    }
    try testing.expect(shots[0] > 5);
    try testing.expect(shots[1] > 5);
    try testing.expect(at_bots > shots[0]); // The east shoots at bots too.
}
