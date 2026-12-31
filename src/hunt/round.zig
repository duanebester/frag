//! A hunt without its looks, which are in `hunt.zig`: the field, the farm, the
//! herd, and who wins.
//!
//! Whoever hosts a game runs it for everybody. A client has one too, but no
//! herd in it. It follows what the server says (`hear`), and builds the field
//! that the server describes.

const std = @import("std");
const assert = std.debug.assert;

const counsels = @import("counsel.zig");
const farms = @import("farm.zig");
const herds = @import("herd.zig");
const hog_field = @import("hog_field.zig");
const memories = @import("memory.zig");
const newspaper = @import("news.zig");
const anatomy = @import("hog.zig");
const plans = @import("plan.zig");
const rules = @import("rules.zig");
const terrains = @import("terrain.zig");
const trails = @import("trail.zig");

const accel = @import("../core/bvh.zig");
const geom = @import("../geom/comptime.zig");
const input_state = @import("../game/input_state.zig");
const limits = @import("../limits.zig");
const log = @import("../core/log.zig");
const map_bake = @import("../geom/bake.zig");
const maps = @import("../maps/maps.zig");
const match = @import("../game/match.zig");
const math = @import("../core/math.zig");
const pawn = @import("../game/player.zig");
const peers = @import("../sim/peer_players.zig");
const referee = @import("../sim/systems/match.zig");
const snapshot = @import("../core/snapshot.zig");
const socket = @import("../platform/socket.zig");
const tick = @import("../sim/tick.zig");
const vitals = @import("../sim/health.zig");
const skies = @import("weather.zig");
const wears = @import("wear.zig");

/// A day is this many levels long. The first starts by day and the last is
/// played at night, and then a new day begins.
const DAY_LEVELS: u32 = 4;
comptime {
    // The last level is a night, and the first comes after it in the morning.
    assert(limits.HUNT_LEVELS % DAY_LEVELS == 0);
}
/// How far the night comes on during a level that takes all its time. The next
/// one starts there, however soon this one is over.
const LEVEL_NIGHT: f32 = 2.0 / @as(f32, DAY_LEVELS - 1);
/// How often a zombie has to be shot dead, and how long it lies there before it
/// gets up.
const ZOMBIE_LIVES: u8 = 3;
const RISE_TICKS: u32 = 4 * limits.SIM_HZ;
/// The zombies win once the hunters have died this often, all of them together.
/// They leave the farm alone, so nothing there could end the level. One who
/// hunts alone has a chance less.
const CHANCES: u2 = 3;
const CHANCES_ALONE: u2 = 2;
/// The next field is built this long before the scoreboard goes, so that
/// everybody comes to life on it. Longer than any frame takes ticks.
const BUILD_AHEAD_TICKS: u32 = 4 * limits.MAX_SUBSTEPS_PER_FRAME;
/// Every herd does the same at first, so a level can be played again.
const HERD_SEED: u64 = 0xB07_5EED_BEEF_C0DE;

/// Where the herd's memory is written. `home` has to outlive the hunt.
pub const Shelf = struct { io: std.Io, home: []const u8 };

/// What a round is played on. It all has to outlive the round.
pub const Ground = struct {
    sim: *tick.SimState,
    peer_players: *peers.PeerPlayers,
    /// Holds the active map, and every later field takes its place there.
    pool: *map_bake.MapPool,
    bvh: *accel.Bvh,
};

/// Where the commands of people come from who joined over a network.
pub const People = struct { context: *anyopaque, lookup: tick.PeerInputLookupFn };

pub const Round = struct {
    /// The field being played, and which one it is, from 1.
    level: hog_field.Level,
    level_number: u32,
    /// Whether the boss is on it (`setLevel`), and how much health it has left.
    has_boss: bool,
    boss_hp: u16,
    /// Whether the hogs on it are undead, and how often each will still get up.
    /// A client does not know `rises`.
    undead: bool,
    rises: [limits.MAX_HOGS]u8,
    /// How many deaths are left to the hunters, where they are counted: among
    /// zombies and on a trail.
    chances: u2,
    /// How many deaths they had to begin with. It never falls, or somebody who
    /// leaves could end the level for the others.
    granted: u8,
    /// How often hunters have died on this level. The match forgets the deaths of
    /// whoever leaves, and lives would come back with them. `tallied` is what it
    /// said when they were last added up.
    deaths: u32,
    tallied: [match.FRAG_TABLE_SIZE - limits.MAX_HOGS]u16,
    /// How far along the trail they are, on the level that is one. A client
    /// knows the stretch, when it began and whom the others wait for.
    walk: trails.Walk,
    /// What the sky will do on this level.
    forecast: skies.Forecast,
    /// Fields built so far. Whoever draws them sees by this that one is new.
    planted: u32,
    /// A hash of the field as it was built, before anything broke.
    field: u32,
    farm: farms.Farm,
    /// The wrecks that nobody runs into any more.
    cleared: [plans.GOODS]bool,
    /// How often each hog has squealed.
    squeals: [limits.MAX_HOGS]u8,
    /// -1 by day, 0 at dusk and 1 at night (`darken`).
    night: f32,
    /// What the sky does on this level (`darken`).
    weather: skies.Weather,
    /// How worn everybody's suppressor is. A client knows only its own, which
    /// is the first.
    wear: wears.Wear,
    /// Whether the zombies are next, because the hunters have just won the last
    /// level that they missed.
    summoned: bool,
    /// Hogs that live, or will get up again. No other comes back before the
    /// next level.
    living: u32,
    /// Whether the field for the next level stands already.
    ready: bool,
    /// Whether this client cannot tell what the server plays on, or built
    /// something else from its description. It would run into other walls.
    astray: bool,
    /// A field that this client tried to build as described and got wrong, by
    /// the server's hash. 0 for none.
    refused: u32,
    /// What the herd knows from earlier levels, and where that is kept.
    memory: memories.Memory,
    shelf: ?Shelf,
    /// Where a language model listens that may lead the herd, or null.
    adviser: ?socket.Endpoint,
    counsel: counsels.Counsel,
    /// Whether `counsel` runs, and so has to be stopped.
    counselled: bool,
    /// Set by `start` or `follow`.
    ground: ?Ground,
    people: ?People,
    /// Set by `start`. A client has none.
    herd: herds.Herd,
    hogs: u32,

    pub fn initInPlace(self: *Round, adviser: ?socket.Endpoint, memory: *const memories.Memory, shelf: ?Shelf) void {
        self.memory = memory.*;
        self.shelf = shelf;
        self.level.initInPlace(&plans.harvest());
        self.forecast = skies.forecastFor(0);
        self.level_number = 1;
        self.has_boss = hasBoss(1);
        self.boss_hp = 0;
        self.undead = false;
        self.rises = @splat(0);
        self.chances = 0;
        self.granted = 0;
        self.deaths = 0;
        self.tallied = @splat(0);
        self.walk = .none;
        self.summoned = false;
        self.planted = 1;
        self.field = 0;
        self.farm.initInPlace();
        self.cleared = @splat(false);
        self.squeals = @splat(0);
        self.night = nightOn(1, 0);
        self.weather = self.forecast.at(0);
        self.wear.initInPlace();
        self.living = 0;
        self.ready = false;
        self.astray = false;
        self.refused = 0;
        self.adviser = adviser;
        self.counselled = false;
        self.ground = null;
        self.people = null;
        self.hogs = 0;
    }

    /// Begin with this level, instead of one that defends the first field.
    /// Call before `start`, and before anybody bakes the field. The same level
    /// always begins with the same field.
    pub fn startOn(self: *Round, number: u32) void {
        assert(self.ground == null);
        assert(self.planted == 1);
        const seed = HERD_SEED +% number;
        self.walk = .onLevel(number);
        self.level.initInPlace(&planFor(self, number, seed));
        setLevel(self, number, kindOf(number));
        // The first hunt of all is on a clear day, whose seed is 0.
        self.forecast = forecastOn(number, if (number == 1) 0 else seed);
        self.night = nightOn(number, 0);
        self.weather = self.forecast.at(0);
    }

    /// Leave this level for another at once. Call between ticks. `seed` is as
    /// for `step`.
    pub fn jumpTo(self: *Round, number: u32, seed: u64) void {
        assert(self.hogs > 0);
        assert(number != self.level_number);
        turnTo(self, number, seed);
        referee.restart(self.ground.?.sim);
        herds.restart(&self.herd);
        self.ready = false;
        post(self);
        self.living = hogsHere(self);
        darken(self);
    }

    /// Ends the counsel's thread, which uses this memory.
    pub fn deinit(self: *Round) void {
        if (self.counselled) self.counsel.courier.stop();
        self.counselled = false;
    }

    /// Let `hogs` hogs loose on the ground, whose map is this level's field.
    /// `people` is null unless others may join.
    pub fn start(self: *Round, ground: *const Ground, people: ?People, hogs: u32) void {
        assert(self.ground == null);
        assert(hogs > 0);
        assert(hogs <= limits.MAX_HOGS);
        settleOn(self, ground);
        self.people = people;
        self.hogs = hogs;
        self.living = hogs;
        for (0..hogs) |index| {
            const slot: u32 = @intCast(index);
            const spot = rules.spotFor(slot, 0);
            peers.peerActivate(ground.peer_players, slot, spot.position, spot.yaw);
            vitals.healthResetSlot(&ground.sim.health, slot);
        }
        if (self.adviser) |endpoint| {
            self.counselled = if (self.counsel.start(endpoint)) true else |err| none: {
                std.debug.print("warning: the herd leads itself: {s}\n", .{@errorName(err)});
                break :none false;
            };
        }
        gatherHerd(self);
        post(self);
        tick.simAttachPeerPlayers(ground.sim, ground.peer_players, @ptrCast(self), lookup);
    }

    /// Be the round of a client, which hears of everything from a server.
    pub fn follow(self: *Round, ground: *const Ground) void {
        assert(self.ground == null);
        assert(self.hogs == 0);
        settleOn(self, ground);
    }

    /// Judge the round. Call between ticks. `seed` is for the next field, if
    /// this is the moment for one, and never the same twice.
    pub fn step(self: *Round, seed: u64) void {
        const sim = self.ground.?.sim;
        assert(sim.match.frag_limit == match.NO_FRAG_LIMIT);
        assert(self.hogs > 0);
        defer darken(self);
        for (0..limits.MAX_HOGS) |_| self.squeals[self.herd.nextSqueal() orelse break] +%= 1;
        clearWrecks(self);
        countShots(self);
        if (self.undead and sim.match.phase == .live) wake(self);
        tallyDeaths(self);
        if (self.walk.walks() and sim.match.phase == .live) walkOn(self, seed);
        if (self.undead or self.walk.walks()) countDeaths(self);
        self.living = 0;
        for (sim.health.hp[0..self.hogs], self.rises[0..self.hogs]) |hp, rises| self.living += @intFromBool(hp > 0 or rises > 0);
        self.boss_hp = if (self.has_boss) sim.health.hp[anatomy.BOSS] else 0;
        if (sim.match.phase == .over and !self.ready) credit(self);
        if (self.memory.changed and sim.match.phase == .over) keep(self);
        if (sim.match.phase == .live) {
            self.ready = false;
            // Before the last stretch there is always more to come.
            const ahead = @intFromBool(self.walk.hasGate());
            sim.called_winner = winnerOf(self.undone(), @max(self.living, ahead), &sim.match);
            return;
        }
        const shown_ticks = @as(u32, @truncate(sim.tick_index)) -% sim.match.phase_started_tick;
        if (self.ready or shown_ticks + BUILD_AHEAD_TICKS < limits.MATCH_OVER_TICKS) return;
        self.ready = true;
        turnTo(self, nextAfter(self), seed);
    }

    /// Whether the hunters have lost.
    pub fn undone(self: *const Round) bool {
        if (self.undead) return self.chances == 0;
        if (self.walk.walks() and self.chances == 0) return true;
        // Whoever dawdles on a trail never gets to its end.
        if (self.walk.hasGate()) return self.ground.?.sim.match.time_left_ticks <= limits.MAX_SUBSTEPS_PER_FRAME;
        return self.farm.lost();
    }

    /// What a server has to say about this round.
    pub fn tell(self: *const Round) newspaper.News {
        assert(self.level_number > 0);
        return .{ .level = @intCast(self.level_number), .farm = self.farm, .squeals = self.squeals, .field = self.field, .worn = wornGuests(&self.wear), .boss = self.has_boss, .zombies = if (self.undead) .{ .chances = self.chances, .left = @intCast(self.living) } else null, .trail = if (self.walk.walks()) .{ .stretch = @intCast(self.walk.stretch), .chances = self.chances, .waiting = self.walk.waiting } else null };
    }

    /// The same about what it is played on, which is worth saying once.
    pub fn describe(self: *const Round) terrains.Terrain {
        assert(self.ground != null);
        return .{ .field = self.field, .forecast = self.forecast, .plan = self.level.plan };
    }

    /// Follow what the server says, in its news and in the snapshot they came
    /// with. `terrain` is the last it described, or null if it made no sense.
    /// `slot` is the one it gave to this client.
    pub fn hear(self: *Round, news: *const newspaper.News, terrain: ?*const terrains.Terrain, world: *const snapshot.WorldSnapshot, slot: u32) void {
        assert(self.hogs == 0);
        assert(world.player_count <= limits.MAX_PLAYERS);
        defer darken(self);
        const over = self.ground.?.sim.match.phase == .over;
        // A server that started over has the first field again, and whole.
        var mended = false;
        for (self.cleared, 0..) |gone, index| mended = mended or (gone and news.farm.stands(index));
        // It may be ahead of the news, and then its turn is still to come.
        const described = if (terrain) |sent| (if (sent.field == news.field) sent else null) else null;
        if (described) |sent| self.forecast = sent.forecast;
        if (news.field != self.field or mended) {
            if (described) |sent| if (sent.field != self.refused) {
                plant(self, &sent.plan);
                // Building it again would not help.
                if (self.field != sent.field) self.refused = sent.field;
                self.ready = over;
            };
        }
        if (!over) self.ready = false;
        self.astray = news.field != self.field;
        if (news.level != self.level_number and renews(self.level_number, news.level)) self.wear.renew();
        followWalk(self, news.level, news.trail);
        setLevel(self, news.level, if (news.zombies != null) .undead else if (news.boss) .boss else .usual);
        self.farm = news.farm;
        self.squeals = news.squeals;
        // The packet decides the slot too.
        const known = slot >= limits.MAX_HOGS and slot < limits.MAX_HOGS + limits.MAX_HUNTERS;
        self.wear.countAsGuest(&self.ground.?.sim.weapon, known and news.worn >> @intCast(slot - limits.MAX_HOGS) & 1 != 0);
        self.living = 0;
        self.boss_hp = 0;
        for (world.player_ids[0..world.player_count], world.players[0..world.player_count]) |id, *player| {
            self.living += @intFromBool(id < limits.MAX_HOGS and player.health > 0);
            if (self.has_boss and id == anatomy.BOSS) self.boss_hp = @min(player.health, vitals.MAX_HP);
        }
        // The packet may name one twice.
        self.living = @min(self.living, limits.MAX_HOGS);
        if (news.zombies) |zombies| {
            self.living = zombies.left;
            self.chances = zombies.chances;
        }
        if (news.trail) |trail| self.chances = trail.chances;
        clearWrecks(self);
    }
};

fn settleOn(self: *Round, ground: *const Ground) void {
    assert(maps.active == &ground.pool.map);
    assert(ground.sim.rules.beasts == limits.MAX_HOGS);
    self.ground = ground.*;
    setLevel(self, self.level_number, if (self.undead) .undead else if (self.has_boss) .boss else .usual);
    self.field = @truncate(maps.fingerprint(maps.active));
    const state = &ground.sim.match;
    // The herd decides when a level ends, and no number of kills does.
    state.frag_limit = match.NO_FRAG_LIMIT;
    state.time_limit_ticks = limits.HUNT_TIME_LIMIT_TICKS;
    state.time_left_ticks = limits.HUNT_TIME_LIMIT_TICKS;
}

fn gatherHerd(self: *Round) void {
    const ground = &self.ground.?;
    assert(self.hogs > 0);
    self.herd.initInPlace(&.{
        .peer_players = ground.peer_players,
        .health = &ground.sim.health,
        .host = .{ .player = &ground.sim.player, .weapon = &ground.sim.weapon },
        .bvh = ground.bvh,
        .plan = &self.level.plan,
        .farm = &self.farm,
        .memory = &self.memory,
        .match = &ground.sim.match,
        .night = &self.night,
        .has_boss = &self.has_boss,
        .undead = &self.undead,
        .counsel = if (self.counselled) &self.counsel else null,
        .count = self.hogs,
        .seed = HERD_SEED,
    });
}

/// What whoever is in `slot` presses. Matches `tick.PeerInputLookupFn`.
fn lookup(context: *anyopaque, slot: u32, tick_index: u64) ?input_state.FrameCommand {
    const self: *Round = @ptrCast(@alignCast(context));
    assert(slot < limits.MAX_NET_PLAYERS);
    if (slot < limits.MAX_HOGS) {
        return herds.lookup(&self.herd, slot, tick_index);
    }
    const people = self.people orelse return null;
    return people.lookup(people.context, slot, tick_index);
}

/// Go on to a level, on a new field.
fn turnTo(self: *Round, number: u32, seed: u64) void {
    assert(self.hogs > 0);
    if (renews(self.level_number, number)) self.wear.renew();
    self.walk = .onLevel(number);
    setLevel(self, number, kindOf(number));
    self.summoned = false;
    self.forecast = forecastOn(number, seed);
    plant(self, &planFor(self, number, seed));
    if (!self.walk.walks()) post(self);
    log.note("hunt: level {d}, seed {d}\n", .{ number, seed });
}

const Kind = enum { usual, boss, undead };

/// The boss is larger and tougher than the hog whose place it takes, and the
/// simulation learns that from its rules.
fn setLevel(self: *Round, number: u32, kind: Kind) void {
    assert(number > 0);
    self.level_number = number;
    self.has_boss = kind == .boss;
    self.undead = kind == .undead;
    self.rises = @splat(if (self.undead) ZOMBIE_LIVES - 1 else 0);
    self.chances = if (self.undead) CHANCES_ALONE else if (self.walk.walks()) trails.LIVES else 0;
    self.granted = self.chances;
    self.deaths = 0;
    if (self.ground) |*ground| ground.sim.rules = switch (kind) {
        .usual => &rules.rules,
        .boss => &rules.boss_rules,
        .undead => &rules.undead_rules,
    };
}

/// The field that `number` begins with.
fn planFor(self: *const Round, number: u32, seed: u64) plans.Plan {
    assert(number > 0);
    if (!self.walk.walks()) return plans.fromSeed(landOn(number), seed);
    const stretch = self.walk.here();
    return plans.forSite(stretch.land, stretch.site, seed);
}

/// How many hogs belong on this field.
fn hogsHere(self: *const Round) u32 {
    assert(self.hogs <= limits.MAX_HOGS);
    return if (self.walk.walks()) @min(self.walk.hogs(), self.hogs) else self.hogs;
}

/// Put the hogs of this field in their places, alive. A trail does not need all
/// of them everywhere, and those left over are not there at all: as dead ones
/// they would lie about.
fn post(self: *Round) void {
    const ground = &self.ground.?;
    const count = hogsHere(self);
    for (0..self.hogs) |index| {
        const slot: u32 = @intCast(index);
        if (slot < count) {
            const spot = rules.spotFor(slot, 0);
            peers.peerActivate(ground.peer_players, slot, spot.position, spot.yaw);
            vitals.healthResetSlot(&ground.sim.health, slot);
        } else {
            peers.peerDeactivate(ground.peer_players, slot);
            ground.sim.health.hp[slot] = 0;
            // 0 would mean alive.
            ground.sim.health.death_tick[slot] = 1;
        }
    }
    self.walk.posted = true;
    assert(count > 0 or self.hogs == 0);
}

/// Take the hunters through a trail: to the next stretch once they are at the
/// gate. Between two ticks, so nobody sees half of it.
fn walkOn(self: *Round, seed: u64) void {
    const sim = self.ground.?.sim;
    assert(self.walk.walks());
    assert(sim.match.phase == .live);
    // A new round has just put all hogs on this field.
    if (!self.walk.posted) post(self);
    if (!self.walk.hasGate()) return;
    var places: [1 + limits.MAX_HUNTERS]math.Vec3 = undefined;
    var living: u32 = 0;
    var unhurt = true;
    for (0..places.len) |index| {
        const hunter = hunterAt(self, index) orelse continue;
        places[living] = hunter.position;
        living += 1;
        unhurt = unhurt and sim.health.hp[slotOf(index)] == vitals.MAX_HP;
    }
    if (!self.walk.passes(places[0..living])) return;
    // They may have lost one before, or it is one more than they came with.
    if (self.walk.here().site == .yard and plans.GOODS - self.farm.wrecked() >= trails.GOODS_FOR_LIFE and self.chances < trails.LIVES) self.granted += 1;
    self.walk.advance(&.{ .deaths = self.deaths - self.walk.deaths, .ticks = self.walk.entered - sim.match.time_left_ticks, .unhurt = unhurt });
    plant(self, &planFor(self, self.level_number, seed));
    bringHunters(self);
    herds.scatter(&self.herd);
    post(self);
    log.note("hunt: stretch {d} of {d}, {d} hogs, seed {d}\n", .{ self.walk.stretch, trails.LAST, self.walk.hogs(), seed });
}

/// The hunter with this number who is alive: the player at this machine, then
/// the slots that a server gives to people.
fn hunterAt(self: *const Round, index: usize) ?*pawn.Player {
    const ground = &self.ground.?;
    const slot = slotOf(index);
    if (index == 0 and !ground.sim.host_plays) return null;
    if (index > 0 and ground.peer_players.state[slot] != .active) return null;
    if (ground.sim.health.hp[slot] == 0) return null;
    return if (index == 0) &ground.sim.player else &ground.peer_players.players[slot];
}

fn slotOf(index: usize) u32 {
    assert(index <= limits.MAX_HUNTERS);
    return if (index == 0) vitals.HOST_INDEX else @intCast(limits.MAX_HOGS + index - 1);
}

/// Put everybody who lives in front of the south gate of the next stretch. They
/// keep their guns and look and run where they did, so one who hunts alone
/// walks through without a break. The dead return there by themselves.
fn bringHunters(self: *Round) void {
    assert(self.walk.stretch > 1);
    const alone = for (1..1 + limits.MAX_HUNTERS) |index| {
        if (hunterAt(self, index) != null) break false;
    } else true;
    for (0..1 + limits.MAX_HUNTERS) |index| {
        const hunter = hunterAt(self, index) orelse continue;
        const spot = rules.spotFor(slotOf(index), 0).position;
        const on_foot = self.level.plan.site != .stand;
        const aside = if (alone and on_foot) std.math.clamp(hunter.position.x() - hog_field.GATE.x, -hog_field.GATE.half, hog_field.GATE.half) else 0;
        hunter.position = spot.add(math.Vec3.init(aside, 0, 0));
        assert(hunter.position.isFinite());
    }
}

/// A client's part of a trail: what the server says about it.
fn followWalk(self: *Round, level: u32, news: ?newspaper.Trail) void {
    assert(self.hogs == 0);
    const trail = news orelse {
        self.walk = .none;
        return;
    };
    assert(trail.stretch <= trails.LAST);
    if (trail.stretch != self.walk.stretch or level != self.walk.level) {
        self.walk = .none;
        self.walk.level = level;
        self.walk.stretch = trail.stretch;
        // A new level is announced while the clock of the last one still shows.
        self.walk.entered = if (trail.stretch == 1) limits.HUNT_TIME_LIMIT_TICKS else self.ground.?.sim.match.time_left_ticks;
    }
    self.walk.waiting = trail.waiting;
}

/// Add up how often hunters died since the last tick.
fn tallyDeaths(self: *Round) void {
    assert(self.hogs > 0);
    const before = self.deaths;
    for (self.ground.?.sim.match.deaths[limits.MAX_HOGS..], &self.tallied) |count, *tallied| {
        // It starts from 0 again for whoever comes next, and in a new round.
        self.deaths += if (count < tallied.*) count else count - tallied.*;
        tallied.* = count;
    }
    assert(self.deaths >= before);
}

/// See how many deaths the hunters have left.
fn countDeaths(self: *Round) void {
    if (self.undead) {
        for (self.ground.?.peer_players.state[limits.MAX_HOGS..]) |state| if (state == .active) {
            self.granted = CHANCES;
        };
    }
    assert(self.granted > 0);
    self.chances = @intCast(self.granted -| self.deaths);
}

/// Let those get up whose time has come, where they fell.
fn wake(self: *Round) void {
    const sim = self.ground.?.sim;
    assert(self.undead);
    assert(sim.match.phase == .live);
    const now: u32 = @truncate(sim.tick_index);
    for (self.rises[0..self.hogs], 0..) |*rises, index| {
        const slot: u32 = @intCast(index);
        if (rises.* == 0 or !vitals.isRespawnReadyWithDelay(&sim.health, slot, now, RISE_TICKS)) continue;
        rises.* -= 1;
        vitals.completeRespawn(&sim.health, slot);
    }
}

/// Note a level that the hunters have won. Only while the scoreboard is up.
fn credit(self: *Round) void {
    assert(self.ground.?.sim.match.phase == .over);
    if (self.undone() or self.level_number > limits.HUNT_LEVELS) return;
    if (self.memory.beat(self.level_number)) self.summoned = true;
    assert(self.memory.beaten != 0);
}

/// After the last level the hunt starts over, on a new field and with a herd
/// that remembers. Before that the dead come back, if every level is won.
fn nextAfter(self: *const Round) u32 {
    assert(self.level_number > 0);
    const last = self.level_number == limits.HUNT_LEVELS;
    if (self.summoned or (last and self.memory.allBeaten())) return limits.ZOMBIE_LEVEL;
    return if (self.level_number >= limits.HUNT_LEVELS) 1 else self.level_number + 1;
}

/// Put another field in place of this one, in the memory it already has.
fn plant(self: *Round, plan: *const plans.Plan) void {
    const ground = &self.ground.?;
    assert(maps.active == &ground.pool.map);
    self.level.initInPlace(plan);
    // The same pool, so `maps.active` is the new field from here on.
    const map = map_bake.bake(ground.pool, &self.level.desc) catch |err| std.debug.panic("a field that cannot be built: {s}", .{@errorName(err)});
    geom.buildTree(ground.bvh, map);
    self.field = @truncate(maps.fingerprint(map));
    self.farm.initInPlace();
    self.cleared = @splat(false);
    self.planted +%= 1;
    assert(map.spawns.len == plans.entries.len + 1);
}

/// Wear down the suppressors of everybody who hunts here.
fn countShots(self: *Round) void {
    const ground = &self.ground.?;
    assert(self.hogs > 0);
    self.wear.count(0, &ground.sim.weapon);
    const everybody = ground.peer_players;
    for (1..wears.HUNTERS) |index| {
        const slot = limits.MAX_HOGS + index - 1;
        assert(slot < limits.MAX_NET_PLAYERS);
        self.wear.count(@intCast(index), if (everybody.state[slot] == .active) &everybody.weapons[slot] else null);
    }
}

fn clearWrecks(self: *Round) void {
    const ground = &self.ground.?;
    for (&self.cleared, 0..) |*gone, index| {
        if (gone.* or self.farm.stands(index)) continue;
        gone.* = true;
        hog_field.clear(ground.pool, ground.bvh, @intCast(index));
        log.note("hunt: {s} wrecked, {d} of {d}\n", .{ @tagName(self.level.plan.goods[index].ware), self.farm.wrecked(), farms.WRECKS_TO_WIN });
    }
    assert(std.mem.countScalar(bool, &self.cleared, true) == self.farm.wrecked());
}

/// Who has won: the herd once the hunters are undone, whose first slot stands
/// for all of it, and otherwise the hunters once no hog is left or the time is
/// up. Just before that, or whoever leads in kills would win first.
fn winnerOf(undone: bool, hogs_left: u32, state: *const match.MatchState) ?u32 {
    assert(state.phase == .live);
    assert(hogs_left <= limits.MAX_HOGS);
    if (undone) return 0;
    comptime assert(vitals.HOST_INDEX >= limits.MAX_HOGS);
    if (hogs_left == 0) return vitals.HOST_INDEX;
    return if (state.time_left_ticks <= limits.MAX_SUBSTEPS_PER_FRAME) vitals.HOST_INDEX else null;
}

/// Write the memory down. Only while the scoreboard is up, where nobody
/// notices if the disk is slow.
fn keep(self: *Round) void {
    assert(self.memory.changed);
    self.memory.changed = false;
    const shelf = self.shelf orelse return;
    assert(shelf.home.len > 0);
    memories.save(shelf.io, shelf.home, &self.memory) catch |err| std.debug.print("warning: the herd forgets this level: {s}\n", .{@errorName(err)});
}

/// Which map a level is on. A new one comes with each morning.
fn landOn(level_number: u32) plans.Land {
    assert(level_number > 0);
    assert(level_number <= limits.ZOMBIE_LEVEL);
    // Back to where it began.
    if (level_number == limits.ZOMBIE_LEVEL) return .farm;
    return switch ((level_number - 1) / DAY_LEVELS) {
        0 => .farm,
        1 => .marsh,
        2 => .snow,
        else => unreachable,
    };
}

/// Whether the boss is on this level, the last and darkest of each day. Only a
/// host decides by this. Its guests hear of it.
fn hasBoss(level_number: u32) bool {
    assert(level_number > 0);
    return level_number <= limits.HUNT_LEVELS and level_number % DAY_LEVELS == 0;
}

fn kindOf(level_number: u32) Kind {
    if (level_number == limits.ZOMBIE_LEVEL) return .undead;
    return if (hasBoss(level_number)) .boss else .usual;
}

fn forecastOn(level_number: u32, seed: u64) skies.Forecast {
    assert(level_number <= limits.ZOMBIE_LEVEL);
    return if (level_number == limits.ZOMBIE_LEVEL) skies.haunted else skies.forecastFor(seed);
}

/// Whether everybody gets a new suppressor on the way from one level to
/// another: each morning, or when the player skips to another day.
fn renews(from: u32, to: u32) bool {
    assert(from > 0);
    assert(to > 0);
    const is_morning = (to - 1) % DAY_LEVELS == 0;
    return is_morning or (from - 1) / DAY_LEVELS != (to - 1) / DAY_LEVELS;
}

/// A bit for each guest whose suppressor is worn out.
fn wornGuests(wear: *const wears.Wear) u8 {
    comptime assert(limits.MAX_HUNTERS == 8);
    var worn: u8 = 0;
    for (wear.left[1..], 0..) |left, guest| worn |= @as(u8, @intFromBool(left == 0)) << @intCast(guest);
    assert(@popCount(worn) <= limits.MAX_HUNTERS);
    return worn;
}

/// How dark it is on this level: -1 by day, 0 at dusk and 1 at night.
fn nightOn(level_number: u32, spent: f32) f32 {
    assert(level_number > 0);
    assert(spent >= 0);
    assert(spent <= 1);
    // A newer host may have more levels, and then any light will do.
    if (level_number == limits.ZOMBIE_LEVEL) return 1;
    const past: f32 = @floatFromInt((level_number - 1) % DAY_LEVELS);
    return @min(-1 + LEVEL_NIGHT * (past + spent), 1);
}

/// Read the clock. A server and those who joined it know the same level,
/// forecast and time, so it is as dark for all of them, and rains on all.
fn darken(self: *Round) void {
    const state = &self.ground.?.sim.match;
    assert(state.time_limit_ticks > 0);
    assert(state.time_left_ticks <= state.time_limit_ticks);
    const past: f32 = @floatFromInt(state.time_limit_ticks - state.time_left_ticks);
    // The next field stands already while the last round's clock is still up.
    const spent = if (self.ready) 0 else past / @as(f32, @floatFromInt(state.time_limit_ticks));
    // A trail takes less time than a farm holds out, so its light goes by how
    // far the hunters have come.
    const come = if (self.walk.walks()) @as(f32, @floatFromInt(self.walk.stretch - 1)) / @as(f32, @floatFromInt(trails.LAST)) else 0;
    self.night = nightOn(self.level_number, @max(spent, come));
    self.weather = self.forecast.at(spent);
}

const testing = std.testing;

test "hunt: the first level starts by day, the fourth at night, and none is lighter than the one before" {
    const Case = struct { level: u32, spent: f32 = 0, night: f32 };
    for ([_]Case{
        .{ .level = 1, .night = -1 },
        .{ .level = 1, .spent = 0.5, .night = -2.0 / 3.0 },
        .{ .level = 2, .night = -1.0 / 3.0 },
        .{ .level = 3, .night = 1.0 / 3.0 },
        .{ .level = 3, .spent = 1, .night = 1 },
        .{ .level = 4, .night = 1 },
        .{ .level = 4, .spent = 1, .night = 1 },
        // The next morning.
        .{ .level = 5, .night = -1 },
        .{ .level = 8, .night = 1 },
        .{ .level = limits.ZOMBIE_LEVEL, .night = 1 },
    }) |case| try testing.expectApproxEqAbs(case.night, nightOn(case.level, case.spent), 1e-5);
}

test "hunt: the herd wins with the farm, the hunters with the last hog or the clock" {
    var state: match.MatchState = undefined;
    state.initInPlace(match.NO_FRAG_LIMIT, 0);
    var farm: farms.Farm = undefined;
    farm.initInPlace();
    // A hog leads in kills, but the farm stands when the time is up.
    state.recordFrag(2, vitals.HOST_INDEX);
    try testing.expectEqual(null, winnerOf(farm.lost(), 1, &state));
    try testing.expectEqual(vitals.HOST_INDEX, winnerOf(farm.lost(), 0, &state).?);
    state.time_left_ticks = 1;
    try testing.expectEqual(vitals.HOST_INDEX, winnerOf(farm.lost(), 1, &state).?);
    // In the last moment the fifth good falls after all.
    for (0..farms.WRECKS_TO_WIN) |index| while (farm.stands(index)) {
        _ = farm.ram(index);
    };
    try testing.expectEqual(0, winnerOf(farm.lost(), 1, &state).?);
}

test "hunt: levels 1 to 4 are on the farm, 5 to 8 in the marsh and 9 to 12 in the snow" {
    for (1..limits.HUNT_LEVELS + 1) |level| {
        const wanted: plans.Land = if (level <= 4) .farm else if (level <= 8) .marsh else .snow;
        try testing.expectEqual(wanted, landOn(@intCast(level)));
    }
}
