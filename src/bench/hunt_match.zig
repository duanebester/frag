//! A VOPR match in the hog hunt: a host and its guests on a bad network, who
//! hunt, walk trails, die and skip levels, and whose games crash or lose the
//! server just when something changes. The host's own game may end too.
//!
//! A hunt can go wrong in ways that a fight on one map cannot. Its map changes
//! under everybody, its rules change with the level, and the screen tells a story
//! that a guest only hears about. So this asks, besides what `vopr.zig` asks:
//!
//!   * Does every guest end up in the host's hunt, down to the walls it runs into?
//!   * Do everybody's screens say the same, and never the same thing for too long?
//!   * Is every hog on the field and out of the walls, and does it get anywhere?
//!
//! The seed decides everything. After the hunt the network heals, everybody who
//! is missing comes back and stands still. The hogs do not, so the hunt goes on
//! and may change field once more. Guests are only judged once it has been on the
//! same field for `SETTLE_TICKS`.

const std = @import("std");
const assert = std.debug.assert;

const Phone = @import("phone.zig").Phone;
const crowds = @import("crowd.zig");
const herds = @import("../hunt/herd.zig");
const hog_field = @import("../hunt/hog_field.zig");
const input_state = @import("../game/input_state.zig");
const limits = @import("../limits.zig");
const maps = @import("../maps/maps.zig");
const math = @import("../core/math.zig");
const network = @import("../net/net.zig");
const pathing = @import("../frag/ai/routes.zig");
const pawn = @import("../game/player.zig");
const plans = @import("../hunt/plan.zig");
const rng = @import("../core/rng.zig");
const sim_network = @import("../net/sim_network.zig");
const snapshot = @import("../core/snapshot.zig");
const accel = @import("../core/bvh.zig");
const soak_peer = @import("soak_peer.zig");
const tick = @import("../sim/tick.zig");
const trails = @import("../hunt/trail.zig");
const vitals = @import("../sim/health.zig");
const vopr = @import("vopr.zig");
const words = @import("../hunt/words.zig");

pub const STRETCHES: u32 = trails.LAST;
const GUESTS_MAX: u32 = 3;
/// How long nothing may have changed before guests are judged. Longer than it
/// takes to respawn.
const SETTLE_TICKS: u32 = 10 * limits.SIM_HZ;
/// The end of that, in which each guest has to agree with the host at least
/// once. News is always a little late.
const CALM_TICKS: u32 = 2 * limits.SIM_HZ;
/// A hunt that has not settled by now never will.
const SETTLE_TICKS_MAX: u32 = 180 * limits.SIM_HZ;
/// A hog that wants to be elsewhere moves this far in this time. The herd looks
/// for stuck ones every second. Those who charge may have to wait for others.
const STUCK_M: f32 = 0.3;
const STUCK_TICKS: u32 = 4 * limits.SIM_HZ;
const STUCK_CHARGE_TICKS: u32 = 12 * limits.SIM_HZ;
/// How much longer than on the host words may stay on a guest's screen.
const WORDS_LATE_TICKS: u32 = 2 * limits.SIM_HZ;
/// A guest who has heard nothing for this long has lost the host, whose game may
/// have ended. Until it notices, its clock stands still.
const SILENCE_TICKS: u32 = limits.SIM_HZ;

comptime {
    assert(SETTLE_TICKS > vitals.RESPAWN_DELAY_TICKS + CALM_TICKS);
    assert(GUESTS_MAX <= limits.MAX_HUNTERS);
}

/// What the seed picks for a hunt.
pub const Conditions = struct {
    faults: sim_network.Faults,
    guests: u32,
    level: u32,
    /// Whether the host skips levels, and most of the way along a trail.
    skips: bool,
    /// Whether its game ends in the middle, as when iOS closes it, and is
    /// started again.
    restarts: bool,
};

pub fn conditionsFrom(seed: u64) Conditions {
    var random: rng.Rng = undefined;
    rng.initInPlace(&random, seed ^ 0x4065_5EED_4065_5EED);
    const latency = rng.next_u32_below(&random, 40);
    const jitter = rng.next_u32_below(&random, 60);
    return .{
        .faults = .{
            .latency_ns_min = @as(u64, latency) * std.time.ns_per_ms,
            .latency_ns_max = @as(u64, latency + jitter) * std.time.ns_per_ms,
            .drop_u16 = @intCast(rng.next_u32_below(&random, 6554)), // < 10%
            .duplicate_u16 = @intCast(rng.next_u32_below(&random, 3277)), // < 5%
            .corrupt_u16 = 0,
        },
        .guests = 1 + rng.next_u32_below(&random, GUESTS_MAX),
        .level = pickLevel(&random),
        .skips = rng.next_u32_below(&random, 2) == 0,
        .restarts = rng.next_u32_below(&random, 3) == 0,
    };
}

/// Any level, but a trail more than half the time. Those are few, and most can go
/// wrong at their gates.
fn pickLevel(random: *rng.Rng) u32 {
    const on_trail = rng.next_u32_below(random, 2) == 0;
    const level = if (on_trail) trails.levels[rng.next_u32_below(random, trails.levels.len)] else 1 + rng.next_u32_below(random, limits.ZOMBIE_LEVEL);
    assert(level <= limits.ZOMBIE_LEVEL);
    return level;
}

pub const Outcome = struct {
    fingerprint: u64,
    places: vopr.PlaceTally = .{ .off_map = 0, .in_wall = 0, .first = null },
    stuck: u32 = 0,
    stuck_at: ?math.Vec3 = null,
    /// What a guest and the host still disagree about, or null.
    apart: ?[]const u8 = null,
    unsettled: bool = false,
    /// Words that stayed on somebody's screen for too long, or null.
    stale: ?[]const u8 = null,
    decode_errors: u64 = 0,
    queue_full: u64 = 0,
    losses_unexplained: u32 = 0,
    /// What happened, so that a batch can tell whether it saw everything. A bit
    /// for each level, and for each stretch of a trail.
    levels: u32 = 0,
    stretches: u32 = 0,
    fields: u32 = 0,
    skips: u32 = 0,
    restarts: u32 = 0,
    rounds: u32 = 0,
    deaths: u64 = 0,
    kills: u32 = 0,
    crashes: u32 = 0,
    outages: u32 = 0,
    losses: u32 = 0,
    /// How often hunters at a gate began to wait for the others, and in how many
    /// ticks they waited for somebody dead.
    waits: u32 = 0,
    waits_vain: u32 = 0,
    /// Crashes and outages in the moment in which something changed.
    timely: u32 = 0,

    /// Add what happened in another hunt.
    pub fn add(self: *Outcome, other: *const Outcome) void {
        self.levels |= other.levels;
        self.stretches |= other.stretches;
        inline for (.{ "fields", "skips", "restarts", "rounds", "deaths", "kills", "crashes", "outages", "losses", "waits", "timely" }) |name| @field(self, name) += @field(other, name);
        assert(self.fields >= other.fields);
    }
};

/// The first invariant that `outcome` breaks, or null when it holds them all.
pub fn violation(outcome: *const Outcome) ?[]const u8 {
    if (outcome.places.off_map != 0) return "somebody left the field";
    if (outcome.places.in_wall != 0) return "somebody was inside something solid";
    if (outcome.stuck != 0) return "a hog wanted to go somewhere and did not move";
    if (outcome.waits_vain != 0) return "hunters at a gate waited for somebody dead";
    if (outcome.unsettled) return "the hunt never settled";
    if (outcome.apart != null) return "a guest is not in the host's hunt";
    if (outcome.stale != null) return "words stayed on the screen for too long";
    if (outcome.decode_errors != 0) return "a snapshot delta failed to decode";
    if (outcome.queue_full != 0) return "the simulated network ran out of datagram slots";
    if (outcome.losses_unexplained != 0) return "a guest lost its connection without a long outage";
    return null;
}

/// How somebody hunts.
const Mind = struct {
    random: rng.Rng,
    /// Shoots at hogs, or only runs from gate to gate.
    fights: bool,
    /// Stays where it came in, as whoever puts the phone down, so that the others
    /// have to go on without it. The host never does, or a trail might not end.
    lingers: bool,
    /// Where it was a second ago, and until when it tries to get past what
    /// stopped it.
    last: math.Vec3,
    dodge_until: u32,

    fn decide(self: *Mind, phone: *const Phone, world: ?*const snapshot.WorldSnapshot, t: u32) input_state.FrameCommand {
        const sim = &phone.peer.sim;
        const me = &sim.player;
        assert(me.position.isFinite());
        if (sim.health.hp[vitals.HOST_INDEX] == 0) return input_state.zero_command;
        const target = if (self.fights and world != null) nearestHog(world.?, &phone.bvh, pawn.eyePosition(me)) else null;
        var command = vopr.fightCommand(me, target);
        // There are none in a hunt.
        command.grenade = 0;
        if (rng.next_u32_below(&self.random, 2 * limits.SIM_HZ) == 0) command.jump = 1;
        const goal = goalFrom(phone.round.level.plan.site, me.position, self) orelse return command;
        // Whoever shoots stands still for it, or nothing would ever be hit.
        if (target != null) return command;
        const way = goal.sub(me.position);
        const flat = @max(@sqrt(way.x() * way.x() + way.y() * way.y()), 1e-3);
        var push: pathing.Steer = .{ .x = way.x() / flat, .y = way.y() / flat, .jump = false, .arrived = false };
        if (t % limits.SIM_HZ == 0) {
            if (me.position.sub(self.last).length() < STUCK_M) self.dodge_until = t + limits.SIM_HZ;
            self.last = me.position;
        }
        // Around whatever it is, now on one side and then on the other.
        if (t < self.dodge_until) {
            const side: f32 = if (self.dodge_until / limits.SIM_HZ % 4 < 2) 1 else -1;
            push = .{ .x = side * push.y, .y = -side * push.x, .jump = true, .arrived = false };
        }
        pathing.steerCommand(&command, me, push);
        return command;
    }
};

/// Where to go from here, or null to stay. A trail leads to its gate. Whoever
/// does not fight leaves the stand as well, and walks among the hogs.
fn goalFrom(site: plans.Site, from: math.Vec3, mind: *const Mind) ?math.Vec3 {
    assert(from.isFinite());
    if (site == .stand) {
        if (mind.fights) return null;
        if (from.z() > 1.5) return math.Vec3.init(0, hog_field.RAMP.foot_y - 1, 1);
        // Past the stand, which is in the way.
        if (from.y() < 4 and @abs(from.x()) < 3.6) return math.Vec3.init(5, from.y(), 1);
        if (from.y() < 4) return math.Vec3.init(5, 6, 1);
    }
    if (mind.lingers) return null;
    const ahead = @min(from.y() + 5, hog_field.GATE.y);
    return math.Vec3.init(plans.trackX(ahead), ahead, 1);
}

/// The nearest hog that lives and is in plain view.
fn nearestHog(world: *const snapshot.WorldSnapshot, bvh: *const accel.Bvh, eye: math.Vec3) ?math.Vec3 {
    assert(world.player_count <= limits.MAX_PLAYERS);
    assert(eye.isFinite());
    var best: ?math.Vec3 = null;
    var best_m: f32 = 40;
    for (world.player_ids[0..world.player_count], world.players[0..world.player_count]) |id, *player| {
        if (id >= limits.MAX_HOGS or player.health == 0) continue;
        const way = player.transform.position.sub(eye);
        const far = way.length();
        if (far >= best_m or far < 0.1) continue;
        if (accel.traceRay(bvh, math.Ray.init(eye, way.scale(1 / far)), far).hit) continue;
        best = player.transform.position;
        best_m = far;
    }
    return best;
}

/// What one screen has been saying, and since when.
const Screen = struct {
    says: ?[]const u8 = null,
    since: u32 = 0,
    planted: u32 = 0,
    /// The last snapshot that a guest decoded, and when it did.
    heard: u64 = 0,
    heard_tick: u32 = 0,

    /// Read it. Returns words that should have gone by now.
    fn read(self: *Screen, phone: *const Phone, t: u32) ?[]const u8 {
        const round = &phone.round;
        const newest: u64 = phone.peer.net.counters.latest_decoded_tick;
        if (phone.peer.is_host or newest != self.heard) {
            self.heard = newest;
            self.heard_tick = t;
        }
        assert(t >= self.heard_tick);
        if (t - self.heard_tick > SILENCE_TICKS) {
            self.* = .{};
            return null;
        }
        const now = words.notice(round, &phone.peer.sim.match);
        const same = if (now) |line| (if (self.says) |before| line.ptr == before.ptr else false) else false;
        // A new field may well begin with the same words.
        if (!same or self.planted != round.planted) {
            self.* = .{ .says = now, .since = t, .planted = round.planted, .heard = self.heard, .heard_tick = self.heard_tick };
            return null;
        }
        assert(t >= self.since);
        const usual = if (round.walk.waiting > 0) trails.PATIENCE_TICKS else words.NOTICE_TICKS;
        return if (t - self.since > usual + WORDS_LATE_TICKS) now else null;
    }
};

/// Somebody in the hunt. The first is the host, who is always there.
const Hunter = struct {
    /// Null while this person is not playing.
    phone: ?*Phone,
    line: crowds.Line,
    /// When something next happens to them.
    next_tick: u32,
    mind: Mind,
    screen: Screen,
    /// Whether it has been in the host's hunt since things calmed down, and
    /// what was wrong if not.
    agreed: bool,
    apart: []const u8,
};

const Hunt = struct {
    gpa: std.mem.Allocator,
    sim_net: *sim_network.SimNetwork,
    hunters: [1 + GUESTS_MAX]Hunter,
    count: u32,
    random: rng.Rng,
    seed: u64,
    /// The one the host starts on, and starts on again.
    level: u32,
    skip_tick: ?u32,
    restart_tick: ?u32,
    /// How things were after the last tick, to tell when something changes.
    planted: u32,
    waiting: u32,
    living: u32,
    deaths: u64,
    phase_over: bool,
    /// Whether something just changed, which is when a crash does most harm.
    moment: bool,
    /// Whether that is a new field, or the end of a level.
    turned: bool,
    /// Where each hog and hunter was, by slot.
    places: [vitals.HEALTH_TABLE_SIZE]?math.Vec3,
    /// Where a hog that is on its way was last seen to move, when, and in which
    /// mood.
    anchors: [limits.MAX_HOGS]struct { at: math.Vec3, tick: u32, mood: herds.Mood },
    outcome: Outcome,

    fn initInPlace(self: *Hunt, gpa: std.mem.Allocator, sim_net: *sim_network.SimNetwork, seed: u64, conditions: *const Conditions) !void {
        assert(conditions.guests <= GUESTS_MAX);
        self.gpa = gpa;
        self.sim_net = sim_net;
        self.count = 1 + conditions.guests;
        self.seed = seed;
        rng.initInPlace(&self.random, seed ^ 0xD20_0D20);
        for (&self.hunters, 0..) |*hunter, index| {
            hunter.* = .{ .phone = null, .line = .{}, .next_tick = 0, .mind = undefined, .screen = .{}, .agreed = false, .apart = "" };
            hunter.mind = .{ .random = rng.init(seed +% 77 * (index + 1)), .fights = rng.next_u32_below(&self.random, 4) > 0, .lingers = index == 1 and rng.next_u32_below(&self.random, 2) == 0, .last = math.Vec3.zero, .dodge_until = 0 };
        }
        self.skip_tick = if (conditions.skips) crowds.secondsBelow(&self.random, 40) else null;
        self.restart_tick = if (conditions.restarts) 10 * limits.SIM_HZ + crowds.secondsBelow(&self.random, 40) else null;
        self.level = conditions.level;
        self.moment = false;
        self.turned = false;
        self.outcome = .{ .fingerprint = seed };
        try self.open(0);
        // Half the guests are there from the start.
        for (self.hunters[1..self.count]) |*hunter| {
            hunter.next_tick = crowds.secondsBelow(&self.random, 20);
            if (rng.next_u32_below(&self.random, 2) == 0) try self.join(hunter);
        }
    }

    /// Start the host's game. It begins with the same field every time.
    fn open(self: *Hunt, t: u32) !void {
        const hunter = &self.hunters[0];
        assert(hunter.phone == null);
        const phone = try Phone.init(self.gpa, self.sim_net, null, 0);
        hunter.phone = phone;
        hunter.screen = .{};
        phone.hold();
        if (self.level != phone.round.level_number) phone.round.jumpTo(self.level, self.seed);
        self.planted = 0;
        self.waiting = 0;
        self.living = 0;
        self.deaths = 0;
        self.phase_over = false;
        self.places = @splat(null);
        self.anchors = @splat(.{ .at = math.Vec3.zero, .tick = t, .mood = .graze });
    }

    /// End the host's game without a word, and start it again. Its guests find
    /// out by themselves.
    fn restart(self: *Hunt, t: u32) !void {
        if (t != self.restart_tick orelse return) return;
        const address = self.host().peer.net.transport.sim_endpoint;
        self.host().deinit();
        self.hunters[0].phone = null;
        try self.open(t);
        const transport = &self.host().peer.net.transport;
        sim_network.takeOver(self.sim_net, transport.sim_endpoint, address);
        transport.sim_endpoint = address;
        // It takes a timeout to notice, and one more if a line is down as well.
        for (self.hunters[1..self.count]) |*hunter| hunter.line.excused_until = t + 2 * crowds.EXCUSE_TICKS;
        self.outcome.restarts += 1;
        assert(self.host().peer.sim.tick_index == 0);
    }

    fn deinit(self: *Hunt) void {
        assert(self.count > 1);
        for (&self.hunters) |*hunter| if (hunter.phone) |phone| phone.deinit();
    }

    fn host(self: *Hunt) *Phone {
        return self.hunters[0].phone.?;
    }

    /// Start this person's game. One in four had it open before the host did,
    /// so that its clock is ahead.
    fn join(self: *Hunt, hunter: *Hunter) !void {
        assert(hunter.phone == null);
        const server = &self.host().peer;
        const early = rng.next_u32_below(&self.random, 4) == 0;
        const start_tick = if (early) @as(u32, @intCast(server.sim.tick_index)) + crowds.secondsBelow(&self.random, 60) else 0;
        hunter.phone = try Phone.init(self.gpa, self.sim_net, server.net.transport.sim_endpoint, start_tick);
        hunter.line = .{};
        hunter.screen = .{};
    }

    /// People come, crash and drop out, now and then and whenever something
    /// has just changed.
    fn trouble(self: *Hunt, t: u32) !void {
        assert(t > 0);
        for (self.hunters[1..self.count]) |*hunter| {
            self.mend(hunter, t);
            const phone = hunter.phone orelse {
                if (t < hunter.next_tick) continue;
                try self.join(hunter);
                hunter.next_tick = t + crowds.secondsBelow(&self.random, 40);
                continue;
            };
            if (hunter.line.back_tick != null) continue;
            const timely = self.moment and rng.next_u32_below(&self.random, 4) == 0;
            if (!timely and t < hunter.next_tick) continue;
            self.outcome.timely += @intFromBool(timely);
            if (rng.next_u32_below(&self.random, 3) == 0) {
                self.outcome.crashes += 1;
                self.outcome.decode_errors += phone.peer.net.counters.delta_decode_errors_total;
                phone.deinit();
                hunter.phone = null;
                hunter.next_tick = t + crowds.secondsBelow(&self.random, 8);
            } else {
                self.outcome.outages += 1;
                const length = hunter.line.cut(self.sim_net, &phone.peer, &self.random, t);
                hunter.next_tick = t + length + crowds.secondsBelow(&self.random, 40);
            }
        }
    }

    fn mend(self: *Hunt, hunter: *Hunter, t: u32) void {
        const phone = hunter.phone orelse return;
        assert(!phone.peer.is_host);
        switch (hunter.line.mend(self.sim_net, &phone.peer, t)) {
            .none => {},
            .explained => self.outcome.losses += 1,
            .unexplained => self.outcome.losses_unexplained += 1,
        }
    }

    /// After the hunt all lines work, and everybody comes back. Returns whether
    /// they are all there.
    fn gather(self: *Hunt, t: u32) !bool {
        var here = true;
        for (self.hunters[1..self.count]) |*hunter| {
            hunter.line.hurry(t);
            self.mend(hunter, t);
            if (hunter.phone == null) try self.join(hunter);
            here = here and isIn(hunter);
        }
        assert(self.hunters[0].phone != null);
        return here;
    }

    /// Let the host choose another level in the settings. On a trail it is put at
    /// the gate instead, or most would die three times before the last stretch.
    fn skip(self: *Hunt, t: u32) void {
        if (t != self.skip_tick orelse return) return;
        const round = &self.host().round;
        self.skip_tick = t + crowds.secondsBelow(&self.random, 40);
        self.host().hold();
        if (round.walk.hasGate()) {
            const gate = hog_field.GATE;
            self.host().peer.sim.player.position = math.Vec3.init(gate.x, gate.y - 0.6, 1);
            // It did not walk there through any walls.
            self.places[vitals.HOST_INDEX] = null;
            return;
        }
        const level = pickLevel(&self.random);
        if (level == round.level_number) return;
        round.jumpTo(level, self.seed +% t);
        self.outcome.skips += 1;
        assert(round.level_number == level);
    }

    /// One tick for everybody, who only stand there after the hunt.
    fn step(self: *Hunt, t: u32, playing: bool) void {
        const leader = self.host();
        assert(leader.peer.is_host);
        const world = soak_peer.soakPeerLatestPublished(&leader.peer);
        const command = if (playing) self.hunters[0].mind.decide(leader, world, t) else input_state.zero_command;
        leader.lead(self.seed +% @as(u64, t) *% 7919, &command);
        self.note(world);
        for (self.hunters[1..self.count]) |*hunter| if (hunter.phone) |phone| {
            const heard = phone.peer.net.latest_decoded;
            const wish = if (playing) hunter.mind.decide(phone, heard, t) else input_state.zero_command;
            phone.follow(&wish);
            self.note(heard);
        };
        // What is judged next is the host's.
        leader.hold();
    }

    fn note(self: *Hunt, world: ?*const snapshot.WorldSnapshot) void {
        const seen = world orelse return;
        assert(seen.player_count <= limits.MAX_PLAYERS);
        self.outcome.fingerprint = std.hash.XxHash3.hash(self.outcome.fingerprint, std.mem.asBytes(seen));
    }

    /// See what changed in this tick.
    fn watch(self: *Hunt) void {
        const round = &self.host().round;
        const sim = &self.host().peer.sim;
        const over = sim.match.phase == .over;
        const planted = round.planted != self.planted;
        self.turned = planted or over != self.phase_over;
        self.moment = self.turned or sim.health.deaths_total > self.deaths or (round.walk.waiting > 0 and self.waiting == 0);
        self.outcome.fields += @intFromBool(planted);
        self.outcome.waits += @intFromBool(round.walk.waiting > 0 and self.waiting == 0);
        // The gate looks before the tick, so by who lived after the one before.
        // One of them is at it. Once the level is over it looks no more, and the
        // last count stands where no screen shows it.
        if (round.walk.waiting > 0 and !over) self.outcome.waits_vain += @intFromBool(round.walk.waiting >= self.living);
        self.outcome.rounds += @intFromBool(over and !self.phase_over);
        self.outcome.levels |= @as(u32, 1) << @intCast(round.level_number);
        if (round.walk.walks()) self.outcome.stretches |= @as(u32, 1) << @intCast(round.walk.stretch);
        self.outcome.deaths += sim.health.deaths_total - self.deaths;
        self.planted = round.planted;
        self.waiting = round.walk.waiting;
        self.living = self.countLiving();
        self.deaths = sim.health.deaths_total;
        self.phase_over = over;
        assert(self.outcome.rounds <= self.outcome.fields + 1);
    }

    /// The hunters who are alive, by the host.
    fn countLiving(self: *Hunt) u32 {
        const sim = &self.host().peer.sim;
        const guests = self.host().peer.peer_players;
        var living: u32 = @intFromBool(sim.health.hp[vitals.HOST_INDEX] > 0);
        for (limits.MAX_HOGS..limits.MAX_HOGS + limits.MAX_HUNTERS) |slot| {
            living += @intFromBool(guests.state[slot] == .active and sim.health.hp[slot] > 0);
        }
        assert(living <= self.count + GUESTS_MAX);
        return living;
    }

    /// Judge where everybody is, by the host.
    fn checkPlaces(self: *Hunt, t: u32) void {
        const sim = &self.host().peer.sim;
        const everybody = self.host().peer.peer_players;
        assert(maps.active == &self.host().pool.map);
        for (&self.places, sim.health.hp, 0..) |*before, hp, slot| {
            const is_host = slot == vitals.HOST_INDEX;
            if (hp == 0 or (!is_host and everybody.state[slot] != .active)) {
                self.outcome.kills += @intFromBool(before.* != null and slot < limits.MAX_HOGS and !self.turned);
                before.* = null;
                continue;
            }
            const at = if (is_host) sim.player.position else everybody.players[slot].position;
            // Everybody is somewhere else on another field.
            const from = if (self.moment) null else before.*;
            before.* = at;
            const bounds = &hog_field.BOUNDS;
            const off = !pathing.contains(bounds.low, bounds.high, at);
            const inside = !off and vopr.insideSolid(sim.bvh, from, at);
            self.outcome.places.off_map += @intFromBool(off);
            self.outcome.places.in_wall += @intFromBool(inside);
            if ((off or inside) and self.outcome.places.first == null) self.outcome.places.first = at;
            if (slot < limits.MAX_HOGS) self.checkMove(@intCast(slot), at, t);
        }
    }

    /// Judge whether a hog that is on its way gets anywhere.
    fn checkMove(self: *Hunt, slot: u32, at: math.Vec3, t: u32) void {
        const anchor = &self.anchors[slot];
        const herd = &self.host().round.herd;
        const mood = herd.hogs[slot].mood;
        const patience: ?u32 = switch (mood) {
            .wander, .bolt => STUCK_TICKS,
            .charge => STUCK_CHARGE_TICKS,
            .graze, .raid, .cover, .fight => null,
        };
        if (patience == null or mood != anchor.mood or at.sub(anchor.at).length() >= STUCK_M) {
            anchor.* = .{ .at = at, .tick = t, .mood = mood };
            return;
        }
        assert(t >= anchor.tick);
        if (t - anchor.tick != patience.?) return;
        self.outcome.stuck += 1;
        if (self.outcome.stuck_at == null) self.outcome.stuck_at = at;
    }

    /// Read every screen whose line is up.
    fn readScreens(self: *Hunt, t: u32) void {
        assert(t > 0);
        for (self.hunters[0..self.count], 0..) |*hunter, index| {
            if (index > 0 and !isIn(hunter)) {
                hunter.screen = .{};
                continue;
            }
            const stale = hunter.screen.read(hunter.phone.?, t);
            if (self.outcome.stale == null) self.outcome.stale = stale;
        }
    }

    /// Whether each guest is in the host's hunt, at least once while it is calm.
    fn compare(self: *Hunt) void {
        for (self.hunters[1..self.count]) |*hunter| {
            if (hunter.agreed) continue;
            if (differs(self.host(), hunter.phone.?)) |what| hunter.apart = what else hunter.agreed = true;
        }
        assert(self.count > 1);
    }

    fn finish(self: *Hunt) void {
        assert(self.host().peer.is_host);
        for (self.hunters[1..self.count]) |*hunter| {
            const guest = &hunter.phone.?.peer;
            if (!hunter.agreed) self.outcome.apart = hunter.apart;
            self.outcome.decode_errors += guest.net.counters.delta_decode_errors_total;
        }
        self.outcome.queue_full = self.sim_net.counters.queue_full_total;
        self.outcome.fingerprint ^= self.sim_net.trace_hash;
    }
};

/// Whether this guest is connected and has heard something, with its line up.
fn isIn(hunter: *const Hunter) bool {
    const phone = hunter.phone orelse return false;
    assert(!phone.peer.is_host);
    if (hunter.line.back_tick != null) return false;
    return network.clientLink(phone.peer.net) == .playing and phone.peer.net.news_len > 0;
}

/// The first thing that a guest has wrong about the hunt, or null.
fn differs(host: *const Phone, guest: *const Phone) ?[]const u8 {
    const here = &host.round;
    const there = &guest.round;
    assert(host != guest);
    if (there.astray) return "which field it is";
    if (here.level_number != there.level_number) return "the level";
    if (here.walk.stretch != there.walk.stretch) return "the stretch";
    if (!std.meta.eql(here.level.plan, there.level.plan)) return "the field";
    if (!std.meta.eql(here.forecast, there.forecast)) return "the weather";
    if (!std.meta.eql(here.farm.left, there.farm.left)) return "the farm";
    if (maps.fingerprint(&host.pool.map) != maps.fingerprint(&guest.pool.map)) return "the walls";
    if (here.living != there.living) return "the hogs left";
    if (here.boss_hp != there.boss_hp) return "the boss";
    if (host.peer.sim.rules != guest.peer.sim.rules) return "the rules";
    if (host.peer.sim.match.phase != guest.peer.sim.match.phase) return "the phase";
    // Hogs may be pushing it about, so this too only has to hold once.
    const error_m = vopr.predictionErrorM(&guest.peer) orelse return "where it stands";
    if (error_m > vopr.PREDICTION_TOLERANCE_M) return "where it stands";
    return differsOnScreen(host, guest);
}

/// The first line of the screen that is not the same for a guest, or null.
fn differsOnScreen(host: *const Phone, guest: *const Phone) ?[]const u8 {
    const state = &host.peer.sim.match;
    var lines: [2][words.SCORE_BYTES]u8 = undefined;
    assert(state.phase == guest.peer.sim.match.phase);
    if (!alike(words.notice(&host.round, state), words.notice(&guest.round, &guest.peer.sim.match))) return "the notice";
    if (!alike(words.progress(&host.round), words.progress(&guest.round))) return "the line about the level";
    if (!alike(words.score(&lines[0], &host.round, false), words.score(&lines[1], &guest.round, false))) return "the line about the herd";
    // Nobody reads why a level ended before it has.
    if (state.phase == .live) return null;
    return if (alike(words.verdict(&host.round, null), words.verdict(&guest.round, null))) null else "why the level ended";
}

fn alike(one: ?[]const u8, other: ?[]const u8) bool {
    const first = one orelse return other == null;
    return std.mem.eql(u8, first, other orelse return false);
}

/// Play `ticks` of a hunt, let it settle, and report what happened.
pub fn run(gpa: std.mem.Allocator, seed: u64, ticks: u32) !Outcome {
    assert(ticks > 0);
    // Every phone makes its own field the active one.
    const usual_map = maps.active;
    defer maps.active = usual_map;
    const conditions = conditionsFrom(seed);
    const sim_net = try gpa.create(sim_network.SimNetwork);
    defer gpa.destroy(sim_net);
    sim_network.initInPlace(sim_net, seed, conditions.faults);
    const hunt = try gpa.create(Hunt);
    defer gpa.destroy(hunt);
    try hunt.initInPlace(gpa, sim_net, seed, &conditions);
    defer hunt.deinit();

    var settled: u32 = 0;
    var t: u32 = 1;
    while (settled < SETTLE_TICKS) : (t += 1) {
        const playing = t <= ticks;
        if (t == ticks + 1) sim_network.setFaults(sim_net, sim_network.FAULTS_NONE);
        if (t > ticks + SETTLE_TICKS_MAX) {
            hunt.outcome.unsettled = true;
            break;
        }
        sim_network.advance(sim_net, @as(u64, t) * tick.TICK_PERIOD_NS);
        var here = false;
        if (playing) {
            try hunt.restart(t);
            try hunt.trouble(t);
            hunt.skip(t);
        } else here = try hunt.gather(t);
        hunt.step(t, playing);
        hunt.watch();
        hunt.checkPlaces(t);
        hunt.readScreens(t);
        const quiet = here and !hunt.turned;
        settled = if (quiet) settled + 1 else 0;
        if (!quiet) for (&hunt.hunters) |*hunter| {
            hunter.agreed = false;
        };
        if (settled > SETTLE_TICKS - CALM_TICKS) hunt.compare();
    }
    if (!hunt.outcome.unsettled) hunt.finish();
    return hunt.outcome;
}

test "vopr: a hunt replays, and its guests end up in the host's" {
    const testing = std.testing;
    const seed: u64 = 0x4065;
    const first = try run(testing.allocator, seed, 30 * limits.SIM_HZ);
    const second = try run(testing.allocator, seed, 30 * limits.SIM_HZ);
    try testing.expectEqual(first.fingerprint, second.fingerprint);
    try testing.expectEqual(@as(?[]const u8, null), violation(&first));
    try testing.expect(first.fields > 0);
}
