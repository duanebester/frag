//! How a bot fights: what it notices, where it goes and how it aims.
//!
//! The offline game (`squad.zig`) and the map scoring (`bench/duel.zig`)
//! share these minds, so a map is scored by the bots people meet on it.
//!
//! The bots see only what is in front of them and not behind cover, react
//! late, and miss more at range. When hurt they run to the nearest place
//! the other player cannot see, heal there, and come back.

const std = @import("std");
const assert = std.debug.assert;

const accel = @import("../../core/bvh.zig");
const ai_bot = @import("bot.zig");
const geom = @import("../../geom/comptime.zig");
const input_state = @import("../../game/input_state.zig");
const limits = @import("../../limits.zig");
const melee = @import("../../sim/systems/melee.zig");
const math = @import("../../core/math.zig");
const pathing = @import("routes.zig");
const pawn = @import("../../game/player.zig");
const rng = @import("../../core/rng.zig");
const vitals = @import("../../sim/health.zig");
const weapons = @import("../../sim/weapons.zig");

const HZ = limits.SIM_HZ;
const DT: f32 = 1.0 / @as(f32, HZ);

/// Ticks between looks for the other player; 32 a second is plenty.
pub const LOOK_TICKS: u32 = 4;
/// Half the view: a player notices what is within 55 degrees of the
/// crosshair, about what a 16:9 screen shows.
const VIEW_COSINE: f32 = 0.574;
/// Between seeing someone and shooting at them.
const REACTION_TICKS: u32 = HZ / 4;
/// The aim trails the target by this much, so moving sideways helps.
pub const AIM_LAG_TICKS: u32 = 16;
/// Spread of the aim around the target. One degree keeps most shots on a
/// body at 15 m and about a third at 40 m.
const AIM_ERROR_RAD: f32 = 0.0175;
const AIM_DRIFT_TICKS: u32 = HZ / 4;
/// Being shot tells a player where the shooter is for this long.
const ALERT_TICKS: u32 = HZ;
const CHASE_REPLAN_TICKS: u32 = HZ / 2;
const STRAFE_DISTANCE_M: f32 = 6;
/// A rusher this close goes in for a melee instead of moving sideways.
const CHARGE_DISTANCE_M: f32 = 4.5;
/// Swinging pays off from here: most of the dash, then the reach.
const SWING_DISTANCE_M: f32 = melee.REACH_M + 0.8;
const HOLD_TICKS: u32 = 15 * HZ;
const RELOAD_BELOW_ROUNDS: u8 = weapons.MAGAZINE_ROUNDS / 2;
/// A hurt player looks for cover this far away, and looks again this often
/// while the other can still see it.
const COVER_REACH_TICKS: u32 = 3 * HZ;
const COVER_RETRY_TICKS: u32 = HZ / 2;
/// Candidate spots a holder compares before settling on the best view.
const HOLD_CHOICES: u32 = 12;
/// Random places tried to find them. A lane is a tenth of the map or more.
const HOLD_GUESSES: u32 = 128;
/// Grid of points on the floor that a place is tested against.
const VIEW_COLUMNS: u32 = 12;
const VIEW_ROWS: u32 = 8;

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

/// What bots know about a map in one layout, before they enter it. Shared
/// by every bot and never written while any of them uses it.
pub const Ground = struct {
    map: *const geom.BakedMap,
    bvh: *const accel.Bvh,
    routes: *pathing.Routes,
    /// How good each place is to hold: the share of the map it overlooks,
    /// less half the share that can hit its body.
    views: []f32,
    /// Memory for `views`, enough for any layout.
    view_memory: []f32,
    /// The same in every layout, so any thread may read them.
    lanes: [limits.MAX_LANES]u32,
    lane_count: u32,

    /// Explore `map`. The caller keeps the map and its BVH alive.
    pub fn init(gpa: std.mem.Allocator, map: *const geom.BakedMap, bvh: *const accel.Bvh) !Ground {
        assert(bvh.tri_count > 0);
        const routes = try gpa.create(pathing.Routes);
        errdefer gpa.destroy(routes);
        try pathing.explore(routes, map, bvh, .{});
        // Spawns alternate sides, as `peerSpawnForSlot` already assumes.
        if (map.spawns.len % 2 != 0) return error.OddSpawnCount;
        if (!routes.report.sound(map)) return error.BrokenMap;

        const view_memory = try gpa.alloc(f32, limits.MAX_ROUTE_PLACES);
        errdefer gpa.free(view_memory);
        const views = view_memory[0..routes.count];
        measureViews(views, map, routes, bvh, limits.EXPLORE_WORKERS);
        @memset(view_memory[routes.count..], 0);

        var self: Ground = .{ .map = map, .bvh = bvh, .routes = routes, .views = views, .view_memory = view_memory, .lanes = undefined, .lane_count = 0 };
        for (map.zones, 0..) |*zone, index| {
            if (map.isBase(zone)) continue;
            if (self.lane_count == limits.MAX_LANES) return error.TooManyLanes;
            self.lanes[self.lane_count] = @intCast(index);
            self.lane_count += 1;
        }
        if (self.lane_count == 0) return error.NoLanes;
        assert(self.views.len == self.routes.count);
        return self;
    }

    pub fn deinit(self: *Ground, gpa: std.mem.Allocator) void {
        assert(self.views.len == self.routes.count);
        assert(self.lane_count <= limits.MAX_LANES);
        gpa.free(self.view_memory);
        gpa.destroy(self.routes);
        self.* = undefined;
    }

    /// A second one that knows the same, in memory of its own.
    pub fn clone(self: *const Ground, gpa: std.mem.Allocator) !Ground {
        assert(self.views.len == self.routes.count);
        var copy = self.*;
        copy.routes = try gpa.create(pathing.Routes);
        errdefer gpa.destroy(copy.routes);
        copy.routes.* = self.routes.*;
        copy.view_memory = try gpa.dupe(f32, self.view_memory);
        copy.views = copy.view_memory[0..self.views.len];
        assert(copy.routes != self.routes);
        return copy;
    }

    /// Learn the map again in another layout, tried out in `map` and `bvh`,
    /// which are not the ones being played on. Allocates nothing. False when
    /// that layout would let someone out, in or down a hole; then nobody may
    /// use this ground until it has learned one that works.
    pub fn relearn(self: *Ground, map: *const geom.BakedMap, bvh: *const accel.Bvh, options: pathing.ExploreOptions) bool {
        assert(map.zones.len == self.map.zones.len);
        assert(bvh != self.bvh);
        pathing.explore(self.routes, map, bvh, options) catch return false;
        self.views = self.view_memory[0..self.routes.count];
        if (!self.routes.report.sound(map)) return false;
        measureViews(self.views, map, self.routes, bvh, options.workers);
        return true;
    }
};

/// Look from every place at an even grid of points at chest height, on each
/// floor that somebody starts on. The
/// explored places would not do as targets: they are not mirrored, so one
/// end of a mirrored tower looked better and the nearer side got it first.
fn measureViews(views: []f32, map: *const geom.BakedMap, routes: *const pathing.Routes, bvh: *const accel.Bvh, workers: u32) void {
    assert(workers > 0);
    assert(views.len == routes.count);
    assert(views.len > 0);
    var survey: Survey = .{ .views = views, .map = map, .routes = routes, .bvh = bvh };
    var threads: [limits.EXPLORE_WORKERS - 1]std.Thread = undefined;
    var started: u32 = 0;
    defer for (threads[0..started]) |thread| thread.join();
    // Fewer threads only take longer, so failing to start one is fine.
    for (threads[0 .. workers - 1]) |*thread| {
        thread.* = std.Thread.spawn(.{}, Survey.run, .{&survey}) catch break;
        started += 1;
    }
    survey.run();
}

const Survey = struct {
    views: []f32,
    map: *const geom.BakedMap,
    routes: *const pathing.Routes,
    bvh: *const accel.Bvh,
    next: std.atomic.Value(u32) = .init(0),

    fn run(self: *Survey) void {
        assert(self.views.len == self.routes.count);
        assert(self.views.len <= limits.MAX_ROUTE_PLACES);
        for (0..self.views.len) |_| {
            const index = self.next.fetchAdd(1, .monotonic);
            if (index >= self.views.len) return;
            self.views[index] = viewFrom(self.map, self.bvh, self.routes.positions[index]);
        }
    }
};

fn viewFrom(map: *const geom.BakedMap, bvh: *const accel.Bvh, position: math.Vec3) f32 {
    assert(position.isFinite());
    const eye = math.Vec3.init(0, 0, pawn.EYE_HEIGHT_FROM_CENTER);
    const chest = math.Vec3.init(0, 0, pawn.BODY_CENTER_Z_OFFSET_M);
    const size = map.bounds_max.sub(map.bounds_min);
    assert(size.x() > 0);
    var seen: u32 = 0;
    var exposed: u32 = 0;
    var floors: u32 = 0;
    for (map.spawns, 0..) |spawn, index| {
        // Each height that people start at counts once.
        const known = for (map.spawns[0..index]) |earlier| {
            if (earlier.z() == spawn.z()) break true;
        } else false;
        if (known) continue;
        floors += 1;
        const chest_m = pawn.standingAt(spawn).z();
        for (0..VIEW_COLUMNS) |column| for (0..VIEW_ROWS) |row| {
            const x = (@as(f32, @floatFromInt(column)) + 0.5) / VIEW_COLUMNS;
            const y = (@as(f32, @floatFromInt(row)) + 0.5) / VIEW_ROWS;
            const point = math.Vec3.init(map.bounds_min.x() + x * size.x(), map.bounds_min.y() + y * size.y(), chest_m);
            // Nobody stands in the open air beside a raised floor.
            if (map.death_below != null and !hasFloor(bvh, point)) continue;
            seen += @intFromBool(clearBetween(bvh, position.add(eye), point));
            exposed += @intFromBool(clearBetween(bvh, point.add(eye), position.add(chest)));
        };
    }
    assert(floors > 0);
    return (@as(f32, @floatFromInt(seen)) - 0.5 * @as(f32, @floatFromInt(exposed))) / @as(f32, @floatFromInt(VIEW_COLUMNS * VIEW_ROWS * floors));
}

/// Whether there is a floor under a chest at `point`.
fn hasFloor(bvh: *const accel.Bvh, point: math.Vec3) bool {
    assert(point.isFinite());
    assert(bvh.tri_count > 0);
    return accel.traceRay(bvh, math.Ray.init(point, math.Vec3.z_axis.neg()), pawn.PLAYER_HEIGHT).hit;
}

pub fn clearBetween(bvh: *const accel.Bvh, from: math.Vec3, to: math.Vec3) bool {
    assert(from.isFinite());
    assert(to.isFinite());
    const way = to.sub(from);
    const distance = way.length();
    if (distance < 0.1) return true;
    return !accel.traceRay(bvh, math.Ray.init(from, way.scale(1 / distance)), distance).hit;
}

/// What one bot has to go on this tick.
pub const Scene = struct {
    ground: *const Ground,
    /// Null while it is another bot's turn to plan.
    planner: ?*pathing.Planner,
    me: *const pawn.Player,
    hp: u16,
    foe: *const pawn.Player,
    foe_alive: bool,
    /// Where the other player was `AIM_LAG_TICKS` ago, which is where a
    /// bot aims.
    foe_lagged: math.Vec3,
    /// Left in this bot's rifle.
    rounds: u8,
    t: u32,
};

/// What a bot sets out to do with a life.
pub const Plan = struct {
    style: Style,
    /// Index into `Ground.lanes`.
    lane: u32,
    side: u32,
};

pub const Mind = struct {
    walker: pathing.Walker,
    random: rng.Rng,
    style: Style,
    side: u32,
    /// Index into `Ground.lanes`.
    lane: u32,
    /// Between reaching the lane and reaching the other side's spawn.
    in_lane: bool,
    /// Where this bot ends up after its lane: a holder's post, or where an
    /// attacker expects the other player. Null leaves it to the bot.
    spot: ?u32,
    hold_until: u32,
    /// 1 or -1: which way it turns and strafes first this life. A fixed
    /// way would suit one side of a mirrored map and hurt the other.
    handed: f32,
    /// Lost its whole shield and has not healed since.
    hurt: bool,
    /// Has somewhere to hide and is going there or waiting there.
    hiding: bool,
    cover_after: u32,
    /// Where the other player's eye was when last seen or felt.
    threat: math.Vec3,
    chase_after: u32,
    born: u32,
    /// Tick the other player came into view, null while out of sight.
    seen_since: ?u32,
    /// Only the other player's head shows, so that is what to shoot at.
    head_only: bool,
    alert_until: u32,
    aim_error: [2]f32,

    /// Start a life at `position`. `random` carries over from the last one.
    pub fn enter(self: *Mind, position: math.Vec3, plan: Plan, t: u32) void {
        assert(plan.side < 2);
        assert(plan.lane < limits.MAX_LANES);
        self.walker.initInPlace();
        self.side = plan.side;
        self.lane = plan.lane;
        self.style = plan.style;
        self.in_lane = false;
        self.spot = null;
        self.hold_until = 0;
        self.handed = if (rng.next_u32_below(&self.random, 2) == 0) 1 else -1;
        self.hurt = false;
        self.hiding = false;
        self.cover_after = 0;
        self.threat = position;
        self.chase_after = 0;
        self.born = t;
        self.seen_since = null;
        self.head_only = false;
        self.alert_until = 0;
        self.aim_error = .{ 0, 0 };
    }

    /// Being hit tells a bot where the shot came from.
    pub fn feel(self: *Mind, eye: math.Vec3, t: u32) void {
        assert(eye.isFinite());
        assert(t >= self.born);
        self.alert_until = t + ALERT_TICKS;
        self.threat = eye;
    }

    /// Look around, then choose this tick's keys and mouse movement.
    pub fn think(self: *Mind, scene: *const Scene) input_state.FrameCommand {
        assert(scene.hp > 0);
        assert(self.lane < scene.ground.lane_count);
        look(self, scene);
        const push = travel(self, scene);
        var command = input_state.zero_command;
        if (self.seen_since) |since| {
            const aim = ai_bot.aimAt(scene.me, aimPoint(self, scene));
            command.mouse_delta_x = aim.dx;
            command.mouse_delta_y = aim.dy;
            if (scene.t - since >= REACTION_TICKS) {
                command.fire = aim.fire;
                command.melee = @intFromBool(inSwingReach(scene));
            }
        } else {
            const aim = ai_bot.aimAt(scene.me, pawn.eyePosition(scene.me).add(watch(self, scene, push)));
            // Turn at a third of the speed of a snap onto a target.
            command.mouse_delta_x = aim.dx / 3;
            command.mouse_delta_y = aim.dy / 3;
            // In a quiet moment, so the next fight starts with a full rifle.
            const quiet = scene.t >= self.alert_until;
            command.reload = @intFromBool(quiet and scene.rounds <= RELOAD_BELOW_ROUNDS);
        }
        pathing.steerCommand(&command, scene.me, push);
        return command;
    }
};

/// Update whether the other player is in view.
fn look(self: *Mind, scene: *const Scene) void {
    assert(scene.t > 0);
    if (!scene.foe_alive) {
        self.seen_since = null;
        return;
    }
    if (scene.t % LOOK_TICKS != 0) return;
    const eye = pawn.eyePosition(scene.me);
    const chest = pawn.bodyCenterPosition(scene.foe);
    const way = chest.sub(eye);
    const distance = @max(way.length(), 0.01);
    assert(std.math.isFinite(distance));
    const facing = pawn.lookDirection(scene.me).dot(way) >= VIEW_COSINE * distance;
    const noticed = facing or scene.t < self.alert_until;
    const body = noticed and clearBetween(scene.ground.bvh, eye, chest);
    const visible = body or (noticed and clearBetween(scene.ground.bvh, eye, pawn.eyePosition(scene.foe)));
    if (!visible) {
        self.seen_since = null;
        return;
    }
    self.head_only = !body;
    self.threat = pawn.eyePosition(scene.foe);
    if (self.seen_since == null) self.seen_since = scene.t;
}

/// Where to look when nobody is in view, as an offset from the eye.
fn watch(self: *const Mind, scene: *const Scene, push: pathing.Steer) math.Vec3 {
    assert(scene.ground.map.spawns.len > 1);
    if (scene.t < self.alert_until) return scene.foe.position.sub(scene.me.position).add(math.Vec3.init(0, 0, 0.01));
    if (self.hiding) return self.threat.sub(pawn.eyePosition(scene.me)).add(math.Vec3.init(0, 0, 0.01));
    if (push.x != 0 or push.y != 0) return math.Vec3.init(push.x * 10, push.y * 10, 0);
    // Standing still: sweep across the way the other side has to come.
    const spawns = scene.ground.map.spawns;
    const middle = spawns[1 - self.side].add(spawns[spawns.len - 1 - self.side]).scale(0.5);
    const centre = std.math.atan2(middle.y() - scene.me.position.y(), middle.x() - scene.me.position.x());
    const sweep = @sin(@as(f32, @floatFromInt(scene.t - self.born)) * DT * 1.5) * self.handed;
    assert(std.math.isFinite(centre));
    return math.Vec3.init(@cos(centre + sweep) * 10, @sin(centre + sweep) * 10, -0.05 * @max(scene.me.position.z() - 1, 0) * 10);
}

/// Whether a swing started now would reach the other player.
fn inSwingReach(scene: *const Scene) bool {
    const way = scene.foe.position.sub(scene.me.position);
    const flat = @sqrt(way.x() * way.x() + way.y() * way.y());
    assert(std.math.isFinite(flat));
    assert(SWING_DISTANCE_M < STRAFE_DISTANCE_M);
    if (flat > SWING_DISTANCE_M or @abs(way.z()) > 1) return false;
    return way.x() * @cos(scene.me.yaw) + way.y() * @sin(scene.me.yaw) > 0.9 * flat;
}

fn aimPoint(self: *Mind, scene: *const Scene) math.Vec3 {
    if (scene.t % AIM_DRIFT_TICKS == 0) {
        // Two uniform draws make a triangular spread, close to a normal one.
        for (&self.aim_error) |*value| {
            value.* = AIM_ERROR_RAD * 1.22 * (rng.next_range_f32(&self.random, -1, 1) + rng.next_range_f32(&self.random, -1, 1));
        }
    }
    const height: f32 = if (self.head_only) pawn.HEAD_CENTER_Z_OFFSET_M else pawn.BODY_CENTER_Z_OFFSET_M;
    const seen = scene.foe_lagged.add(math.Vec3.init(0, 0, height));
    const way = seen.sub(pawn.eyePosition(scene.me));
    const distance = way.length();
    const flat = @max(@sqrt(way.x() * way.x() + way.y() * way.y()), 0.01);
    assert(std.math.isFinite(distance));
    assert(flat > 0);
    const side = math.Vec3.init(-way.y() / flat, way.x() / flat, 0).scale(self.aim_error[0] * distance);
    return seen.add(side).add(math.Vec3.init(0, 0, self.aim_error[1] * distance));
}

/// Notice being hurt and being healed again.
fn checkHealth(self: *Mind, scene: *const Scene) void {
    assert(scene.hp > 0);
    assert(scene.hp <= vitals.MAX_HP);
    if (!self.hurt) {
        // With any shield left it stays in the fight.
        if (scene.hp > vitals.BODY_HP) return;
        self.hurt = true;
        return;
    }
    if (scene.hp < vitals.MAX_HP) return;
    self.hurt = false;
    self.hiding = false;
    self.walker.goal = null;
    self.hold_until = scene.t; // A holder leaves its cover for another spot.
    if (self.style != .flanker) return;
    if (anotherLane(self, scene.ground)) |goal| self.walker.setGoal(goal, &self.random);
}

/// The way to cover, or null to fight on because there is none in reach.
fn retreat(self: *Mind, scene: *const Scene) ?pathing.Steer {
    assert(self.hurt);
    const engaged = self.seen_since != null;
    // Turning away from someone this close only helps them.
    if (engaged and self.threat.sub(scene.me.position).length() < STRAFE_DISTANCE_M) {
        self.hiding = false;
        return null;
    }
    const routes = scene.ground.routes;
    if ((engaged or !self.hiding) and scene.t >= self.cover_after) {
        const outcome: pathing.Search = if (scene.planner) |planner| findCover(self, scene, planner) else .unfinished;
        if (outcome == .unfinished) {
            self.walker.waiting = true;
            // Keep dodging, or going where it was going, until it knows.
            if (engaged) if (sidestep(self, scene)) |push| return push;
            return pathing.steer(&self.walker, null, routes, scene.me);
        }
        self.cover_after = scene.t + COVER_RETRY_TICKS;
        self.hiding = outcome == .found;
        // One search is enough for this tick. The way there comes next.
        if (outcome == .found) {
            self.walker.setGoal(outcome.found, &self.random);
            self.walker.waiting = true;
            return .{ .x = 0, .y = 0, .jump = false, .arrived = false };
        }
    }
    if (!self.hiding) return null;
    assert(self.walker.goal != null);
    var push = pathing.steer(&self.walker, scene.planner, routes, scene.me);
    push.arrived = false; // Arriving at cover is not arriving at the lane.
    return push;
}

/// The place out of the threat's sight that takes least time to reach.
fn findCover(self: *Mind, scene: *const Scene, planner: *pathing.Planner) pathing.Search {
    assert(self.threat.isFinite());
    const routes = scene.ground.routes;
    const aim: Cover = .{ .bvh = scene.ground.bvh, .routes = routes, .threat = self.threat };
    return pathing.nearestWhere(&self.walker, planner, routes, scene.me.position, COVER_REACH_TICKS, aim);
}

/// What `findCover` looks for.
const Cover = struct {
    bvh: *const accel.Bvh,
    routes: *const pathing.Routes,
    threat: math.Vec3,

    pub fn reached(self: *const Cover, place: u32) bool {
        return hiddenFrom(self.bvh, self.threat, self.routes.positions[place]);
    }

    /// It could be anywhere.
    pub fn ticksLeft(_: *const Cover, _: u32) u32 {
        return 0;
    }
};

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

/// Close up, everyone moves sideways to be harder to hit, except that a
/// rusher charges the last stretch.
fn sidestep(self: *const Mind, scene: *const Scene) ?pathing.Steer {
    assert(self.seen_since != null);
    const way = scene.foe.position.sub(scene.me.position);
    const flat = @sqrt(way.x() * way.x() + way.y() * way.y());
    assert(std.math.isFinite(flat));
    if (flat >= STRAFE_DISTANCE_M or flat <= 0.5) return null;
    // Turning in the middle of a jump over open air ends in it.
    if (scene.ground.map.death_below != null and !scene.me.on_ground) return null;
    const charging = self.style == .rusher and flat < CHARGE_DISTANCE_M and !self.head_only and @abs(way.z()) < 0.6;
    const ahead = math.Vec3.init(way.x() / flat, way.y() / flat, 0);
    if (charging and !leadsOver(scene, ahead)) return .{ .x = ahead.x(), .y = ahead.y(), .jump = false, .arrived = false };
    const turn: f32 = if ((scene.t / (HZ / 2)) % 2 == 0) self.handed else -self.handed;
    const aside = math.Vec3.init(-ahead.y() * turn, ahead.x() * turn, 0);
    // Beside an edge it keeps to the other side, and on a ledge with one on
    // both it goes on along its route.
    for ([_]math.Vec3{ aside, aside.neg() }) |push| {
        if (!leadsOver(scene, push)) return .{ .x = push.x(), .y = push.y(), .jump = false, .arrived = false };
    }
    return null;
}

/// Longer than it takes to stop or turn round at full speed.
const EDGE_LOOK_M: f32 = 1.2;

/// Whether a few steps along `push` end over a fall to death. Routes never
/// lead there, so only a push that follows none has to ask.
fn leadsOver(scene: *const Scene, push: math.Vec3) bool {
    assert(@abs(push.length() - 1) < 1e-3);
    const height = scene.ground.map.death_below orelse return false;
    const spot = scene.me.position.add(push.scale(EDGE_LOOK_M));
    const drop = spot.z() - height;
    if (drop <= 0) return true;
    assert(std.math.isFinite(drop));
    return !accel.traceRay(scene.ground.bvh, math.Ray.init(spot, math.Vec3.z_axis.neg()), drop).hit;
}

/// Where to go. Styles differ mostly here.
fn travel(self: *Mind, scene: *const Scene) pathing.Steer {
    assert(scene.hp <= vitals.MAX_HP);
    const still: pathing.Steer = .{ .x = 0, .y = 0, .jump = false, .arrived = false };
    checkHealth(self, scene);
    if (self.hurt) if (retreat(self, scene)) |push| return push;
    const engaged = self.seen_since != null;
    if (engaged) if (sidestep(self, scene)) |push| return push;
    switch (self.style) {
        .rusher => if (engaged) {
            if (scene.t >= self.chase_after) if (pathing.placeAt(scene.ground.routes, scene.foe.position)) |place| {
                self.chase_after = scene.t + CHASE_REPLAN_TICKS;
                self.walker.setGoal(place, &self.random);
            };
        },
        .flanker => {},
        // Driven off its spot, it picks another once it has healed.
        .holder => if (self.in_lane and !self.hurt and self.walker.goal == null and scene.t < self.hold_until) return still,
    }
    if (self.walker.goal == null) {
        if (scene.planner == null) {
            self.walker.waiting = true;
            return still;
        }
        pickGoal(self, scene.ground);
    }
    const push = pathing.steer(&self.walker, scene.planner, scene.ground.routes, scene.me);
    if (push.arrived) {
        self.walker.goal = null;
        // Attackers go back and forth between the lane and the enemy.
        self.in_lane = self.style == .holder or !self.in_lane;
        self.hold_until = scene.t + HOLD_TICKS;
    }
    return push;
}

/// The lane first. After that a holder looks for another spot in it, and
/// the others push on to the enemy's spawn: in a duel both players know
/// which side the other comes from.
fn pickGoal(self: *Mind, ground: *const Ground) void {
    assert(self.walker.goal == null);
    assert(ground.map.zones.len > 0);
    const lane = ground.lanes[self.lane];
    var goal: ?u32 = null;
    if (self.spot != null and (self.in_lane or self.style == .holder)) {
        goal = self.spot;
    } else if (self.style == .holder) {
        goal = pickPost(self, ground, lane);
    } else if (self.in_lane) {
        const pick = rng.next_u32_below(&self.random, @intCast(ground.map.spawns.len / 2));
        goal = ground.routes.spawn_places[pick * 2 + 1 - self.side];
    } else goal = pathing.pickPlace(ground.routes, ground.map, lane, &self.random);
    self.walker.setGoal(goal.?, &self.random); // `sound` proved every zone reachable.
}

/// The place with the best view among a few random ones in a zone.
fn pickPost(self: *Mind, ground: *const Ground, zone: u32) ?u32 {
    assert(zone < ground.map.zones.len);
    assert(ground.routes.count > 0);
    const area = &ground.map.zones[zone];
    var best: ?u32 = null;
    var choices: u32 = 0;
    // Guessing costs less than one look at every place on the map.
    for (0..HOLD_GUESSES) |_| {
        const place = rng.next_u32_below(&self.random, ground.routes.count);
        if (!pathing.contains(area.bounds_min, area.bounds_max, ground.routes.positions[place])) continue;
        if (best == null or ground.views[place] > ground.views[best.?]) best = place;
        choices += 1;
        if (choices == HOLD_CHOICES) break;
    }
    return best orelse pathing.pickPlace(ground.routes, ground.map, zone, &self.random);
}

fn anotherLane(self: *Mind, ground: *const Ground) ?u32 {
    assert(ground.lane_count > 0);
    assert(self.lane < ground.lane_count);
    const offset = if (ground.lane_count == 1) 0 else 1 + rng.next_u32_below(&self.random, ground.lane_count - 1);
    const zone = ground.lanes[(self.lane + offset) % ground.lane_count];
    return pathing.pickPlace(ground.routes, ground.map, zone, &self.random);
}
