//! The bots people fight, offline or on a server: one shared
//! mind (`tactics.zig`) per bot, plus what makes a group of them fun to
//! fight.
//!
//! In a duel each side shoots as fast as it can. Four bots doing that to
//! one person would end every fight in two seconds, so only a couple may
//! shoot at the same person and the rest move. They also tell each other
//! where someone was last seen, the way a team talks.
//!
//! Bots live where the match is decided. A client sees them as players in
//! its snapshots and never runs any of this.

const std = @import("std");
const assert = std.debug.assert;

const input_state = @import("../game/input_state.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const pathing = @import("routes.zig");
const pawn = @import("../game/player.zig");
const peers = @import("../sim/peer_players.zig");
const rng = @import("../core/rng.zig");
const tactics = @import("tactics.zig");
const vitals = @import("../sim/health.zig");

const HZ = limits.SIM_HZ;
pub const MAX_MEMBERS: u32 = limits.MAX_NET_PLAYERS;
/// Fighters are numbered like the health table: bots and clients by slot,
/// and the player at this machine as `vitals.HOST_INDEX`.
pub const MAX_FIGHTERS: u32 = vitals.HEALTH_TABLE_SIZE;
/// Bots that may shoot at one fighter at once, and how long each keeps its turn.
const SHOOTERS_MAX: u32 = 2;
const TURN_TICKS: u32 = 2 * HZ;
/// Between a bot seeing the player and its first shot.
const WARNING_TICKS: u32 = HZ * 3 / 5;
/// Between two bursts of one bot.
const BURST_PAUSE_TICKS: u32 = HZ * 9 / 10;
/// A callout older than this is no longer worth following.
const CALLOUT_TICKS: u32 = 12 * HZ;
/// Further than anyone moves in a tick, so the bot was put somewhere.
const TELEPORT_M: f32 = 1.5;
const Member = struct {
    mind: tactics.Mind,
    /// The fighter it is up against, or looks for right now.
    foe: u32,
    alive: bool,
    hp: u16,
    position: math.Vec3,
    turn_until: u32,
    next_burst: u32,
};

/// Where any bot last saw someone, and when.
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
    members: [MAX_MEMBERS]Member,
    planner: pathing.Planner,
    /// Where each fighter was over the last few ticks.
    trails: [MAX_FIGHTERS][tactics.AIM_LAG_TICKS]math.Vec3,
    here: [MAX_FIGHTERS]bool,
    tick: u32,
    sighting: Sighting,

    pub const Options = struct {
        ground: *const tactics.Ground,
        peer_players: *const peers.PeerPlayers,
        host: *const pawn.Player,
        health: *const vitals.HealthState,
        first_slot: u32,
        count: u32,
        seed: u64,
    };

    pub noinline fn initInPlace(self: *Squad, options: *const Options) void {
        assert(options.first_slot + options.count <= limits.MAX_NET_PLAYERS);
        assert(options.ground.lane_count > 0);
        self.ground = options.ground;
        self.peer_players = options.peer_players;
        self.host = options.host;
        self.health = options.health;
        self.first_slot = options.first_slot;
        self.count = options.count;
        self.trails = @splat(@splat(math.Vec3.zero));
        self.here = @splat(false);
        self.tick = 0;
        self.sighting = .{ .at = math.Vec3.zero, .tick = null };
        var state = options.seed;
        for (&self.members) |*member| {
            rng.initInPlace(&member.mind.random, rng.splitMix64(&state));
            member.foe = vitals.HOST_INDEX;
            member.alive = false;
            member.hp = 0;
            member.position = math.Vec3.zero;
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
        return self.living(who) and self.person(who) != null;
    }

    pub fn bot(self: *const Squad, index: u32) *const pawn.Player {
        assert(index < self.count);
        return &self.peer_players.players[self.first_slot + index];
    }

    pub fn botHealth(self: *const Squad, index: u32) u16 {
        assert(index < self.count);
        return self.health.hp[self.first_slot + index];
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
    var command = member.mind.think(&.{
        .ground = self.ground,
        .planner = &self.planner,
        .me = me,
        .hp = hp,
        .foe = foe,
        .foe_alive = self.hunts(index, member.foe),
        .foe_lagged = self.trails[member.foe][(t + 1) % tactics.AIM_LAG_TICKS],
        .t = t,
    });
    if (member.mind.seen_since) |since| {
        self.sighting = .{ .at = foe.position, .tick = t };
        if (t - since < WARNING_TICKS) command.fire = 0;
    }
    if (command.fire > 0.5) {
        if (t < member.turn_until and t >= member.next_burst) {
            member.next_burst = t + BURST_PAUSE_TICKS;
        } else command.fire = 0;
    }
    // A server checks each shot against the tick its shooter was looking
    // at, and one that names no tick hits nobody. Bots see the present.
    command.view_tick = t;
    return command;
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
    // Head for wherever anyone was last seen.
    member.mind.spot = if (member.mind.style == .holder) null else lastSeen(self, t);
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
    member.mind.enter(me.position, .{
        .style = @fromBackingInt(@intCast(rng.next_u32_below(random, tactics.STYLE_COUNT))),
        .lane = rng.next_u32_below(random, self.ground.lane_count),
        .side = 1, // The far end from the host.
    }, t);
    member.turn_until = 0;
    assert(member.mind.lane < self.ground.lane_count);
}

fn lastSeen(self: *const Squad, t: u32) ?u32 {
    const sighting = &self.sighting;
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
    for (self.members[0..self.count]) |*member| {
        // Losing sight of someone gives the turn to another bot.
        if (!member.alive or member.mind.seen_since == null) member.turn_until = 0;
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
}

/// The bot that has gone longest without a turn among those who can see
/// `who`.
fn longestWaiting(self: *const Squad, who: u32, t: u32) ?u32 {
    assert(self.count <= MAX_MEMBERS);
    assert(t == self.tick);
    var best: ?u32 = null;
    for (self.members[0..self.count], 0..) |*member, index| {
        if (member.foe != who or !member.alive or member.mind.seen_since == null) continue;
        if (member.turn_until > t) continue;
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

    const accel = @import("../core/bvh.zig");
    const map_bake = @import("../geom/bake.zig");

    fn init(desc: *const map_bake.MapDesc, count: u32) !*Drill {
        const self = try testing.allocator.create(Drill);
        errdefer testing.allocator.destroy(self);
        const map = try map_bake.bake(&self.pool, desc);
        accel.initInPlace(&self.bvh);
        accel.buildFromMesh(&self.bvh, map.vertices, map.indices);
        self.ground = try tactics.Ground.init(testing.allocator, map, &self.bvh);
        peers.peerPlayersInitInPlace(&self.peer_players);
        vitals.healthInitInPlace(&self.health);
        pawn.initInPlace(&self.player, map.spawns[0], 0);
        for (0..count) |slot| peers.peerActivate(&self.peer_players, @intCast(slot), map.spawns[slot % 2 * 2 + 1], 0);
        self.squad.initInPlace(&.{ .ground = &self.ground, .peer_players = &self.peer_players, .host = &self.player, .health = &self.health, .first_slot = 0, .count = count, .seed = 5 });
        self.tick = 0;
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
            shots += @intFromBool(command.fire > 0.5);
            pawn.update(&self.peer_players.players[slot], &command, 1.0 / @as(f32, HZ), &self.bvh);
        }
        self.tick += 1;
        return shots;
    }
};

test "squad: bots find a player who stands still, and take turns shooting" {
    const drill = try Drill.init(@import("../maps/maps.zig").default_desc, 4);
    defer drill.deinit();
    var shots: u32 = 0;
    for (0..40 * HZ) |_| {
        shots += drill.step();
        var turns: u32 = 0;
        for (drill.squad.members[0..4]) |*member| turns += @intFromBool(member.turn_until > drill.squad.tick);
        try testing.expect(turns <= SHOOTERS_MAX);
    }
    // Two shooters with a pause of 0.9 s can fire at most 90 bursts.
    try testing.expect(shots > 15);
    try testing.expect(shots <= 90);
}

test "squad: on a server, bots share the shooting and let go of someone who leaves" {
    const drill = try Drill.init(@import("../maps/maps.zig").default_desc, 0);
    defer drill.deinit();
    const map = drill.ground.map;
    const first: u32 = 27;
    const client: u32 = 2;
    // The client stands where bots start. The host is at the far end.
    peers.peerActivate(&drill.peer_players, client, map.spawns[1], 0);
    for (0..4) |index| peers.peerActivate(&drill.peer_players, @intCast(first + index), map.spawns[index % map.spawns.len], 0);
    drill.squad.initInPlace(&.{ .ground = &drill.ground, .peer_players = &drill.peer_players, .host = &drill.player, .health = &drill.health, .first_slot = first, .count = 4, .seed = 5 });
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
