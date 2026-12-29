//! The hog hunt as a game on the engine (`engine/game.zig`): its hogs, its
//! field and its goggles, and how a hunt starts.

const std = @import("std");
const assert = std.debug.assert;

const herds = @import("herd.zig");
const counsels = @import("counsel.zig");
const crop = @import("crop.zig");
const farms = @import("farm.zig");
const anatomy = @import("hog.zig");
const hog_field = @import("hog_field.zig");
const rules = @import("rules.zig");
const memories = @import("memory.zig");
const plans = @import("plan.zig");
const shaders = @import("shaders.zig");
const vision = @import("vision.zig");

const clock = @import("../platform/clock.zig");
const combat_hud = @import("../gfx/combat_hud.zig");
const commands = @import("../game/input_state.zig");
const damage = @import("../sim/systems/damage.zig");
const decal = @import("../sim/decal_ring.zig");
const engine = @import("../engine.zig");
const figures = @import("../gfx/peers.zig");
const frame = @import("../gfx/frame.zig");
const gameplay = @import("../engine/game.zig");
const geom = @import("../geom/comptime.zig");
const limits = @import("../limits.zig");
const log = @import("../core/log.zig");
const map_bake = @import("../geom/bake.zig");
const maps = @import("../maps/maps.zig");
const match = @import("../game/match.zig");
const math = @import("../core/math.zig");
const objc = @import("../platform/objc.zig");
const occlusion = @import("../geom/ao.zig");
const peers = @import("../sim/peer_players.zig");
const pipelines = @import("../gfx/pipelines.zig");
const outdoor = @import("../maps/outdoor.zig");
const socket = @import("../platform/socket.zig");
const sounds = @import("../audio/sounds.zig");
const tick = @import("../sim/tick.zig");
const vitals = @import("../sim/health.zig");
const weapons = @import("../sim/weapons.zig");

/// Night is complete this far into a round, to leave time to hunt in it.
const FULL_NIGHT_AT: f32 = 0.75;
/// Longer than a level and its scoreboard, so a hog that was shot only comes
/// back with the next herd.
const HOG_AWAY_TICKS: u32 = limits.HUNT_TIME_LIMIT_TICKS + 2 * limits.MATCH_OVER_TICKS;
/// The next field is built this long before the scoreboard goes, so that
/// everybody comes to life on it. Longer than any frame takes ticks.
const BUILD_AHEAD_TICKS: u32 = 4 * limits.MAX_SUBSTEPS_PER_FRAME;
/// How high a good's bar floats, above the goods and the hogs that ram them.
const MARK_Z: f32 = 1.8;
/// A squeal is never fainter than from here. Nobody hears past 32 m.
const SQUEAL_FAR_M: f32 = 10;
/// How long the screen says which goggles are on.
const NOTE_NS: u64 = 1500 * std.time.ns_per_ms;

/// Short steps at a walk and long ones at a gallop. What flies off is straw,
/// not blood.
const hog: figures.Species = .{
    .mesh = figures.besideRunner(anatomy.bake()),
    .tint = .{ 1.0, 0.62, 0.18 },
    .step_m = 1.25,
    .bound_m = 2.8,
    .dipOf = anatomy.dipOf,
};

/// Where the herd's memory is written. `home` has to outlive the hunt.
pub const Shelf = struct { io: std.Io, home: []const u8 };

pub const Hunt = struct {
    /// The field being played, and which one it is, from 1.
    level: hog_field.Level,
    level_number: u32,
    farm: farms.Farm,
    /// The farm as it was last drawn.
    shown: farms.Farm,
    /// The same for the HUD, from west to east, and each good's place in it.
    marks: [plans.GOODS]combat_hud.Mark,
    places: [plans.GOODS]u8,
    /// What the herd knows from earlier levels, and where that is kept.
    memory: memories.Memory,
    shelf: ?Shelf,
    /// Whether the field for the next round stands already.
    ready: bool,
    /// Set by `startBots`, so null without a herd.
    shooter: ?*engine.Engine,
    /// Set by `startBots`.
    herd: herds.Herd,
    /// Where a language model listens that may lead the herd, or null.
    adviser: ?socket.Endpoint,
    counsel: counsels.Counsel,
    /// Whether `counsel` runs, and so has to be stopped.
    counselled: bool,
    /// Both set by `initGraphics`.
    wheat: crop.Crop,
    goggles: pipelines.HudPso,
    /// What the hunter sees through, and when they last changed it.
    seeing: vision.Vision,
    changed_ns: u64,
    /// What the goggles paint this frame with.
    painted: vision.Context,

    pub fn initInPlace(self: *Hunt, adviser: ?socket.Endpoint, memory: *const memories.Memory, shelf: ?Shelf) void {
        self.memory = memory.*;
        self.shelf = shelf;
        self.level.initInPlace(&plans.harvest());
        self.level_number = 1;
        self.farm.initInPlace();
        self.shown = self.farm;
        setMarks(self);
        self.ready = false;
        self.shooter = null;
        self.adviser = adviser;
        self.counselled = false;
        self.seeing = .eyes;
        self.changed_ns = 0;
    }

    /// Ends the counsel's thread, which uses this memory.
    pub fn deinit(self: *Hunt) void {
        if (self.counselled) self.counsel.courier.stop();
        self.counselled = false;
    }

    /// Hogs that live. None comes back before the next level.
    fn herdLeft(self: *const Hunt) u32 {
        const shooter = self.shooter.?;
        assert(shooter.bot_count > 0);
        var count: u32 = 0;
        for (shooter.sim.health.hp[0..shooter.bot_count]) |hp| count += @intFromBool(hp > 0);
        return count;
    }

    pub fn game(self: *Hunt) gameplay.Game {
        assert(self.seeing == .eyes);
        assert(self.changed_ns == 0);
        return .{
            .context = self,
            .species = &hog,
            .rules = &rules.rules,
            .radar = false,
            .map_msl = shaders.field_msl,
            .figure_msl = shaders.figure_msl,
            .finishMap = finishMap,
            .initGraphics = initGraphics,
            .startBots = startBots,
            // Its thread is `deinit`'s to end, and only touches the hunt.
            .stop = null,
            .think = null,
            .press = press,
            .nightShare = nightShare,
            .scenery = .{ .ctx = &self.wheat, .draw = crop.draw },
            .overlay = overlay,
            .note = note,
            .notice = null,
            .marks = marksOf,
            .verdict = verdict,
        };
    }
};

fn finishMap(context: *anyopaque, pool: *map_bake.MapPool, ambient: *occlusion.AoPool) outdoor.Surface {
    const self: *Hunt = @ptrCast(@alignCast(context));
    return hog_field.finish(&self.level, pool, ambient);
}

fn initGraphics(context: *anyopaque, device: objc.Id, formats: pipelines.Formats) !void {
    const self: *Hunt = @ptrCast(@alignCast(context));
    assert(device != null);
    assert(formats.sample_count > 0);
    try crop.initInPlace(&self.wheat, device, formats, &self.level.plan);
    try pipelines.hudInitInPlace(&self.goggles, device, vision.program, formats.color, formats.depth, formats.surface, formats.sample_count);
}

/// The bots are hogs. `hunt.zig` in `src` made sure that nobody is online.
fn startBots(context: *anyopaque, shooter: *engine.Engine) !void {
    const self: *Hunt = @ptrCast(@alignCast(context));
    assert(shooter.net == null);
    assert(shooter.bot_count <= limits.MAX_HOGS);
    const sim = &shooter.sim;
    // The herd decides when a level ends, and no number of kills does.
    sim.match.frag_limit = match.NO_FRAG_LIMIT;
    sim.match.time_limit_ticks = limits.HUNT_TIME_LIMIT_TICKS;
    sim.match.time_left_ticks = limits.HUNT_TIME_LIMIT_TICKS;
    sim.peer_respawn_delay_ticks = HOG_AWAY_TICKS;
    for (0..shooter.bot_count) |index| {
        const slot: u32 = @intCast(index);
        const spot = rules.spotFor(slot, 0);
        peers.peerActivate(shooter.peer_players, slot, spot.position, spot.yaw);
        vitals.healthResetSlot(&sim.health, slot);
    }
    self.shooter = shooter;
    if (self.adviser) |endpoint| {
        self.counselled = if (self.counsel.start(endpoint)) true else |err| none: {
            std.debug.print("warning: the herd leads itself: {s}\n", .{@errorName(err)});
            break :none false;
        };
    }
    self.herd.initInPlace(&.{
        .peer_players = shooter.peer_players,
        .health = &sim.health,
        .hunter = &sim.player,
        .weapon = &sim.weapon,
        .bvh = shooter.bvh,
        .plan = &self.level.plan,
        .farm = &self.farm,
        .memory = &self.memory,
        .match = &sim.match,
        .nightShare = nightShare,
        .counsel = if (self.counselled) &self.counsel else null,
        .count = shooter.bot_count,
        .seed = engine.BOT_SEED_V1,
    });
    tick.simAttachPeerPlayers(sim, shooter.peer_players, @ptrCast(&self.herd), herds.lookup);
}

/// One press goes on to the next goggles.
fn press(context: *anyopaque, state: *commands.InputState, now_ns: u64) void {
    const self: *Hunt = @ptrCast(@alignCast(context));
    assert(now_ns > 0);
    assert(self.changed_ns <= now_ns);
    if (self.shooter) |shooter| referee(self, shooter, now_ns);
    if (!state.vision_tapped) return;
    self.seeing = self.seeing.next();
    self.changed_ns = now_ns;
}

/// Show what broke, end the round when the farm is lost, and have the next
/// field ready when the scoreboard goes.
fn referee(self: *Hunt, shooter: *engine.Engine, now_ns: u64) void {
    const sim = &shooter.sim;
    assert(sim.match.frag_limit == match.NO_FRAG_LIMIT);
    for (&self.shown.left, self.farm.left, &self.level.plan.goods, 0..) |*shown, left, *good, index| {
        if (shown.* == left) continue;
        shown.* = left;
        const mark = &self.marks[self.places[index]];
        mark.left = @as(f32, @floatFromInt(left)) / farms.RAMS;
        mark.hit_ns = now_ns;
        damage.play(sim, sounds.SOUND_ID_PUNCH, weapons.FIRE_VOICE_PRIORITY, math.Vec3.init(good.x, good.y, 0.6));
        if (left > 0) continue;
        const patch = hog_field.wreck(&self.level, shooter.map_pool, shooter.bvh, @intCast(index));
        engine.redrawLevel(shooter, patch.first, patch.vertices, shooter.ao.slice()[patch.first..][0..patch.vertices.len]);
        log.note("hunt: {s} wrecked, {d} of {d}\n", .{ @tagName(good.ware), self.farm.wrecked(), farms.WRECKS_TO_WIN });
    }
    for (0..limits.MAX_HOGS) |_| {
        const from = self.herd.nextSqueal() orelse break;
        damage.play(sim, sounds.SOUND_ID_SQUEAL, sounds.HURT_VOICE_PRIORITY, heardAt(sim.player.position, from));
    }
    if (self.memory.changed and sim.match.phase == .over) keep(self);
    if (sim.match.phase == .live) {
        self.ready = false;
        sim.called_winner = winnerOf(&self.farm, self.herdLeft(), &sim.match);
        return;
    }
    const shown_ticks = @as(u32, @truncate(sim.tick_index)) -% sim.match.phase_started_tick;
    if (self.ready or shown_ticks + BUILD_AHEAD_TICKS < limits.MATCH_OVER_TICKS) return;
    self.ready = true;
    self.level_number += 1;
    build(self, shooter, &plans.fromSeed(now_ns));
    log.note("hunt: level {d}, seed {d}, built in {d} us\n", .{ self.level_number, now_ns, (clock.nowNanoseconds() - now_ns) / 1000 });
}

/// Where a squeal seems to come from: the right way, but never so far off that
/// it is faint, because a charge may start at the other end of the field.
fn heardAt(ear: math.Vec3, from: math.Vec3) math.Vec3 {
    assert(ear.isFinite());
    assert(from.isFinite());
    const way = from.sub(ear);
    const far = way.length();
    return if (far > SQUEAL_FAR_M) ear.add(way.scale(SQUEAL_FAR_M / far)) else from;
}

/// Who has won: the herd once it has wrecked enough, whose first slot stands
/// for all of it, and otherwise the hunter once no hog is left or the time is
/// up. Just before that, or whoever leads in kills would win first.
fn winnerOf(farm: *const farms.Farm, hogs_left: u32, state: *const match.MatchState) ?u32 {
    assert(state.phase == .live);
    assert(hogs_left <= limits.MAX_HOGS);
    if (farm.lost()) return 0;
    comptime assert(vitals.HOST_INDEX >= limits.MAX_HOGS);
    if (hogs_left == 0) return vitals.HOST_INDEX;
    return if (state.time_left_ticks <= limits.MAX_SUBSTEPS_PER_FRAME) vitals.HOST_INDEX else null;
}

fn marksOf(context: *const anyopaque) []const combat_hud.Mark {
    const self: *const Hunt = @ptrCast(@alignCast(context));
    assert(self.level_number > 0);
    return &self.marks;
}

/// A whole farm, from west to east as the hunter sees it from the stand.
fn setMarks(self: *Hunt) void {
    comptime assert(plans.GOODS <= limits.MAX_HUD_MARKS);
    const goods = &self.level.plan.goods;
    for (goods, 0..) |*good, index| {
        var place: u8 = 0;
        for (goods, 0..) |*other, at| place += @intFromBool(other.x < good.x or (other.x == good.x and at < index));
        self.places[index] = place;
        self.marks[place] = .{ .position = math.Vec3.init(good.x, good.y, MARK_Z), .left = 1, .hit_ns = 0 };
    }
    for (self.marks[1..], self.marks[0 .. plans.GOODS - 1]) |*mark, *before| assert(mark.position.x() >= before.position.x());
}

fn verdict(context: *const anyopaque) ?[]const u8 {
    const self: *const Hunt = @ptrCast(@alignCast(context));
    assert(self.level_number > 0);
    // The next farm is whole again, a moment before the result goes.
    if (self.ready) return null;
    if (self.farm.lost()) return "THE HERD WRECKED THE FARM";
    return if (self.herdLeft() == 0) "YOU SHOT THE WHOLE HERD" else "THE FARM STILL STANDS";
}

/// Write the memory down. Only while the scoreboard is up, where nobody
/// notices if the disk is slow.
fn keep(self: *Hunt) void {
    assert(self.memory.changed);
    self.memory.changed = false;
    const shelf = self.shelf orelse return;
    assert(shelf.home.len > 0);
    memories.save(shelf.io, shelf.home, &self.memory) catch |err| std.debug.print("warning: the herd forgets this level: {s}\n", .{@errorName(err)});
}

/// Put another field in place of this one, in the memory it already has.
fn build(self: *Hunt, shooter: *engine.Engine, plan: *const plans.Plan) void {
    const pool = shooter.map_pool;
    assert(maps.active == &pool.map);
    // The old wheat may still be on its way to the screen.
    _ = frame.waitForInFlightFrame(&shooter.renderer);
    self.level.initInPlace(plan);
    // The same pool, so `maps.active` is the new field from here on.
    const map = map_bake.bake(pool, &self.level.desc) catch |err| std.debug.panic("a field that cannot be built: {s}", .{@errorName(err)});
    geom.buildTree(shooter.bvh, map);
    const surface = hog_field.finish(&self.level, pool, shooter.ao);
    engine.redrawLevel(shooter, 0, surface.vertices, surface.light);
    crop.sow(&self.wheat, plan);
    decal.clear(shooter.decal_ring);
    self.farm.initInPlace();
    self.shown = self.farm;
    setMarks(self);
    assert(map.spawns.len == plans.entries.len + 1);
}

/// Night falls with the round's clock.
fn nightShare(state: *const match.MatchState) f32 {
    assert(state.time_limit_ticks > 0);
    assert(state.time_left_ticks <= state.time_limit_ticks);
    const spent: f32 = @floatFromInt(state.time_limit_ticks - state.time_left_ticks);
    return @min(spent / (FULL_NIGHT_AT * @as(f32, @floatFromInt(state.time_limit_ticks))), 1);
}

fn overlay(context: *anyopaque, view: gameplay.View) ?frame.Overlay {
    const self: *Hunt = @ptrCast(@alignCast(context));
    assert(view.night >= 0);
    assert(view.aspect > 0);
    if (self.seeing == .eyes) return null;
    self.painted = .{
        .pso = &self.goggles,
        .uniforms = vision.uniformsFor(self.seeing, .{ .night = view.night, .aspect = view.aspect, .now_ns = view.now_ns }),
    };
    return .{ .ctx = &self.painted, .encode = vision.encode };
}

/// What the hunter sees through, just after a switch, and otherwise how the
/// farm and the herd are doing.
fn note(context: *const anyopaque, now_ns: u64) ?[]const u8 {
    const self: *const Hunt = @ptrCast(@alignCast(context));
    assert(self.changed_ns <= now_ns);
    if (self.changed_ns == 0 or now_ns - self.changed_ns >= NOTE_NS) {
        return if (self.shooter == null) null else scores[@min(self.farm.wrecked(), farms.WRECKS_TO_WIN)][self.herdLeft()];
    }
    return self.seeing.note();
}

/// Written out ahead, because a note has to outlast the call.
const scores = scores: {
    @setEvalBranchQuota(20_000);
    var words: [farms.WRECKS_TO_WIN + 1][limits.MAX_HOGS + 1][]const u8 = undefined;
    for (&words, 0..) |*row, wrecks| for (row, 0..) |*line, left| {
        line.* = std.fmt.comptimePrint("WRECKED {d} OF {d}     {d} HOG{s} LEFT", .{ wrecks, farms.WRECKS_TO_WIN, left, if (left == 1) "" else "S" });
    };
    break :scores words;
};

const testing = std.testing;

test "hunt: night falls with the clock, and the last quarter is all night" {
    var state: match.MatchState = undefined;
    state.initInPlace(match.NO_FRAG_LIMIT, 0);
    state.time_limit_ticks = 1000;
    const Case = struct { left: u32, night: f32 };
    for ([_]Case{ .{ .left = 1000, .night = 0 }, .{ .left = 700, .night = 0.4 }, .{ .left = 250, .night = 1 }, .{ .left = 0, .night = 1 } }) |case| {
        state.time_left_ticks = case.left;
        try testing.expectApproxEqAbs(case.night, nightShare(&state), 1e-6);
    }
}

test "hunt: the herd wins with the farm, the hunter with the last hog or the clock" {
    var state: match.MatchState = undefined;
    state.initInPlace(match.NO_FRAG_LIMIT, 0);
    var farm: farms.Farm = undefined;
    farm.initInPlace();
    // A hog leads in kills, but the farm stands when the time is up.
    state.recordFrag(2, vitals.HOST_INDEX);
    try testing.expectEqual(null, winnerOf(&farm, 1, &state));
    try testing.expectEqual(vitals.HOST_INDEX, winnerOf(&farm, 0, &state).?);
    state.time_left_ticks = 1;
    try testing.expectEqual(vitals.HOST_INDEX, winnerOf(&farm, 1, &state).?);
    // In the last moment the fifth good falls after all.
    for (0..farms.WRECKS_TO_WIN) |index| while (farm.stands(index)) {
        _ = farm.ram(index);
    };
    try testing.expectEqual(0, winnerOf(&farm, 1, &state).?);
}

test "hunt: a squeal comes from where the hog is, and from nearer if that is far off" {
    const ear = math.Vec3.init(3, 60, 1);
    const near = math.Vec3.init(3, 55, 1);
    try testing.expectEqual(near, heardAt(ear, near));
    // At the far side of the field, to the south west.
    const heard = heardAt(ear, math.Vec3.init(-27, 20, 1)).sub(ear);
    try testing.expectApproxEqAbs(-6, heard.x(), 1e-3);
    try testing.expectApproxEqAbs(-8, heard.y(), 1e-3);
}

test "hunt: one press changes the goggles once, says so for a moment, and three come back" {
    var self: Hunt = undefined;
    self.initInPlace(null, &.{}, null);
    var state: commands.InputState = undefined;
    commands.initInPlace(&state);
    const view: gameplay.View = .{ .night = 0, .aspect = 1.6, .now_ns = 1 };
    press(&self, &state, 5);
    try testing.expect(overlay(&self, view) == null);
    try testing.expect(note(&self, 5) == null);
    state.vision_tapped = true;
    press(&self, &state, 10);
    try testing.expect(overlay(&self, view) != null);
    try testing.expect(note(&self, 10) != null);
    try testing.expect(note(&self, 10 + NOTE_NS) == null);
    press(&self, &state, 20);
    press(&self, &state, 30);
    try testing.expect(overlay(&self, view) == null);
}
