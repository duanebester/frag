//! The hog hunt as a game on the engine (`engine/game.zig`): its hogs, its
//! field and its goggles, and how a hunt starts.

const std = @import("std");
const assert = std.debug.assert;

const crop = @import("crop.zig");
const farms = @import("farm.zig");
const anatomy = @import("hog.zig");
const hog_field = @import("hog_field.zig");
const newspaper = @import("news.zig");
const rain = @import("rain.zig");
const rounds = @import("round.zig");
const rules = @import("rules.zig");
const memories = @import("memory.zig");
const plans = @import("plan.zig");
const shaders = @import("shaders.zig");
const terrains = @import("terrain.zig");
const trails = @import("trail.zig");
const vision = @import("vision.zig");
const vitals = @import("../sim/health.zig");
const wears = @import("wear.zig");

const combat_hud = @import("../gfx/combat_hud.zig");
const commands = @import("../game/input_state.zig");
const damage = @import("../sim/systems/damage.zig");
const decal = @import("../sim/decal_ring.zig");
const driver = @import("../sim/tick.zig");
const engine = @import("../engine.zig");
const figures = @import("../gfx/peers.zig");
const frame = @import("../gfx/frame.zig");
const gameplay = @import("../engine/game.zig");
const limits = @import("../limits.zig");
const map_bake = @import("../geom/bake.zig");
const maps = @import("../maps/maps.zig");
const math = @import("../core/math.zig");
const network = @import("../net/net.zig");
const objc = @import("../platform/objc.zig");
const occlusion = @import("../geom/ao.zig");
const peers = @import("../sim/peer_players.zig");
const pipelines = @import("../gfx/pipelines.zig");
const outdoor = @import("../maps/outdoor.zig");
const socket = @import("../platform/socket.zig");
const sounds = @import("../audio/sounds.zig");
const weapons = @import("../sim/weapons.zig");

/// How high a good's bar floats, above the goods and the hogs that ram them.
const MARK_Z: f32 = 1.8;
/// A squeal is never fainter than from here. Nobody hears past 32 m.
const SQUEAL_FAR_M: f32 = 10;
/// How long the screen says at the start of a level that the boss or the
/// zombies are on it.
const NOTICE_TICKS: u32 = 6 * limits.SIM_HZ;
/// How long the screen says which goggles are on.
const NOTE_NS: u64 = 1500 * std.time.ns_per_ms;
/// The sound of rain starts again this often. It lasts longer, and its slow
/// edges overlap into one.
const PATTER_NS: u64 = 1100 * std.time.ns_per_ms;
/// How far off a drizzle sounds. A full rain is right at the ear.
const PATTER_FAR_M: f32 = 30;

/// Short steps at a walk and long ones at a gallop. What flies off is straw,
/// not blood.
const hog: figures.Species = .{
    .slots = limits.MAX_HOGS,
    .mesh = figures.besideRunner(anatomy.bake()),
    .tint = .{ 1.0, 0.62, 0.18 },
    .undead_tint = .{ 0.38, 0.80, 0.26 },
    .step_m = 1.25,
    .bound_m = 2.8,
    .dipOf = anatomy.dipOf,
};

pub const Hunt = struct {
    /// What happens, whoever watches.
    round: rounds.Round,
    /// The farm and the squeals as they were last shown, and which field.
    shown: farms.Farm,
    heard: [limits.MAX_HOGS]u8,
    drawn: u32,
    /// The same for the HUD, from west to east, and each good's place in it.
    marks: [plans.GOODS]combat_hud.Mark,
    places: [plans.GOODS]u8,
    /// Set by `startBots` or `follow`, so null without a herd.
    shooter: ?*engine.Engine,
    /// Whether other people may hunt the same herd.
    shared: bool,
    /// Whether the server has said anything yet, on a client.
    informed: bool,
    /// When the sound of rain last started.
    pattered_ns: u64,
    /// These four set by `initGraphics`.
    wheat: crop.Crop,
    drops: pipelines.SolidPso,
    night_vision: pipelines.HudPso,
    thermal: pipelines.HudPso,
    /// What the hunter sees through, and when they last changed it.
    seeing: vision.Vision,
    changed_ns: u64,
    /// How the farm, the herd and the suppressor are doing, in words. Here
    /// because a note has to outlast the call.
    score: [SCORE_BYTES]u8,
    score_len: u32,
    /// Why a level was won, and how many are by now. Empty for a guest, who
    /// does not know what the host has won.
    victory: [VICTORY_BYTES]u8,
    victory_len: u32,
    /// What the thermal sight has seen lately.
    feed: vision.Feed,
    /// What the goggles paint this frame with.
    painted: vision.Context,

    pub fn initInPlace(self: *Hunt, adviser: ?socket.Endpoint, memory: *const memories.Memory, shelf: ?rounds.Shelf, shared: bool) void {
        self.round.initInPlace(adviser, memory, shelf);
        self.shown = self.round.farm;
        self.heard = self.round.squeals;
        self.drawn = self.round.planted;
        setMarks(self);
        self.shooter = null;
        self.shared = shared;
        self.informed = false;
        self.seeing = .eyes;
        self.changed_ns = 0;
        self.pattered_ns = 0;
        self.feed.clear();
        self.score_len = 0;
        self.victory_len = 0;
    }

    /// Begin with this level. Call before the engine starts.
    pub fn startOn(self: *Hunt, level: u32) void {
        assert(self.shooter == null);
        assert(level <= limits.ZOMBIE_LEVEL);
        self.round.startOn(level);
        setMarks(self);
    }

    /// Ends the counsel's thread, which uses this memory.
    pub fn deinit(self: *Hunt) void {
        self.round.deinit();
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
            .follow = follow,
            // Its thread is `deinit`'s to end, and only touches the hunt.
            .stop = null,
            .think = null,
            .press = press,
            .light = lightOf,
            .scenery = .{ .ctx = self, .draw = drawScenery },
            .overlay = overlay,
            .note = note,
            .notice = notice,
            .marks = marksOf,
            .foe = foeOf,
            .levels = limits.ZOMBIE_LEVEL,
            .progress = progress,
            .verdict = verdict,
        };
    }
};

fn finishMap(context: *anyopaque, pool: *map_bake.MapPool, ambient: *occlusion.AoPool) outdoor.Surface {
    const self: *Hunt = @ptrCast(@alignCast(context));
    return hog_field.finish(&self.round.level, pool, ambient);
}

fn initGraphics(context: *anyopaque, device: objc.Id, formats: pipelines.Formats) !void {
    const self: *Hunt = @ptrCast(@alignCast(context));
    assert(device != null);
    assert(formats.sample_count > 0);
    try crop.initInPlace(&self.wheat, device, formats, &self.round.level.plan);
    try rain.initInPlace(&self.drops, device, formats);
    try pipelines.hudInitInPlace(&self.night_vision, device, vision.night_program, formats.color, formats.depth, formats.surface, formats.sample_count);
    try pipelines.hudInitInPlace(&self.thermal, device, vision.thermal_program, formats.color, formats.depth, formats.surface, formats.sample_count);
}

/// The wheat, and the rain over it.
fn drawScenery(context: *const anyopaque, encoder: objc.Id, now_ns: u64) void {
    const self: *const Hunt = @ptrCast(@alignCast(context));
    assert(encoder != null);
    assert(self.round.weather.rain >= 0);
    crop.draw(&self.wheat, encoder, now_ns);
    rain.draw(&self.drops, encoder, self.round.weather.rain, now_ns);
}

/// The bots are hogs. Offline and for a host they run here.
fn startBots(context: *anyopaque, shooter: *engine.Engine) !void {
    const self: *Hunt = @ptrCast(@alignCast(context));
    assert(shooter.bot_count <= limits.MAX_HOGS);
    self.shooter = shooter;
    const people: ?rounds.People = if (shooter.net) |server| .{ .context = server, .lookup = network.netLookupInputForSim } else null;
    self.round.start(&groundOf(shooter), people, shooter.bot_count);
}

/// Hunt a server's herd. The field is ours to build and the rest is news.
fn follow(context: *anyopaque, shooter: *engine.Engine) void {
    const self: *Hunt = @ptrCast(@alignCast(context));
    assert(self.shared);
    assert(shooter.bot_count == 0);
    self.shooter = shooter;
    self.round.follow(&groundOf(shooter));
}

/// Judge the round, and tell whoever joined.
fn lead(self: *Hunt, shooter: *engine.Engine, now_ns: u64) void {
    assert(shooter.bot_count > 0);
    self.round.step(now_ns);
    const server = shooter.net orelse return;
    assert(self.shared);
    network.serverNoteNews(server, &newspaper.write(&self.round.tell()));
    network.serverNoteTerrain(server, &terrains.write(&self.round.describe()));
}

/// Take in the server's newest word, if it has said anything.
fn hear(self: *Hunt, server: *const network.NetState) void {
    assert(self.shared);
    assert(server.mode == .client);
    if (server.news_len == 0) return;
    const news = newspaper.read(server.news[0..server.news_len]) orelse {
        self.round.astray = true;
        return;
    };
    const terrain = terrains.read(server.terrain[0..server.terrain_len]);
    self.round.hear(&news, if (terrain) |*sent| sent else null, server.latest_decoded.?, server.client_handshake.response.client_id);
    // Whatever squealed before we came is over.
    if (!self.informed) self.heard = news.squeals;
    self.informed = true;
}

fn groundOf(shooter: *engine.Engine) rounds.Ground {
    assert(maps.active == &shooter.map_pool.map);
    return .{ .sim = &shooter.sim, .peer_players = shooter.peer_players, .pool = shooter.map_pool, .bvh = shooter.bvh };
}

/// One press goes on to the next goggles.
fn press(context: *anyopaque, state: *commands.InputState, now_ns: u64) void {
    const self: *Hunt = @ptrCast(@alignCast(context));
    assert(now_ns > 0);
    assert(self.changed_ns <= now_ns);
    if (self.shooter) |shooter| {
        if (state.level_wish) |level| {
            assert(shooter.bot_count > 0); // A guest's panel offers none.
            state.level_wish = null;
            // The last one may have ended while the panel was open.
            if (level != self.round.level_number) self.round.jumpTo(level, now_ns);
        }
        if (shooter.bot_count > 0) lead(self, shooter, now_ns) else hear(self, shooter.net.?);
        if (shooter.bot_count > 0) {
            state.level = self.round.level_number;
            assert(state.level <= shooter.panel.offer.levels);
            const words = std.fmt.bufPrint(&self.victory, "{s}. {d} OF {d} LEVELS WON", .{ successOf(&self.round), @popCount(self.round.memory.beaten), limits.HUNT_LEVELS }) catch unreachable;
            self.victory_len = @intCast(words.len);
        }
        show(self, shooter, now_ns);
        self.score_len = @intCast(writeScore(&self.score, &.{ .wrecks = self.round.farm.wrecked(), .chances = if (self.round.undead or self.round.walk.walks()) self.round.chances else null, .stretch = self.round.walk.stretch, .hogs = self.round.living, .quiet = if (state.settings.suppressor) self.round.wear.left[0] else null }).len);
    }
    const has_lamp = state.settings.flashlight;
    if (!has_lamp and self.seeing == .lamp) self.seeing = .eyes;
    if (!state.vision_tapped) return;
    self.seeing = self.seeing.next(has_lamp);
    self.changed_ns = now_ns;
}

/// Show and sound what the round did since the last frame.
fn show(self: *Hunt, shooter: *engine.Engine, now_ns: u64) void {
    const sim = &shooter.sim;
    const round = &self.round;
    assert(round.level_number > 0);
    if (self.drawn != round.planted) redraw(self, shooter);
    for (&self.shown.left, round.farm.left, &round.level.plan.goods, 0..) |*shown, left, *good, index| {
        if (shown.* == left) continue;
        shown.* = left;
        const mark = &self.marks[self.places[index]];
        mark.left = @as(f32, @floatFromInt(left)) / farms.RAMS;
        mark.hit_ns = now_ns;
        damage.play(sim, sounds.SOUND_ID_PUNCH, weapons.FIRE_VOICE_PRIORITY, math.Vec3.init(good.x, good.y, 0.6));
        if (left > 0) continue;
        const patch = hog_field.wreck(&round.level, shooter.map_pool, @intCast(index));
        engine.redrawLevel(shooter, patch.first, patch.vertices, shooter.ao.slice()[patch.first..][0..patch.vertices.len]);
    }
    for (&self.heard, round.squeals, 0..) |*heard, count, index| {
        if (heard.* == count) continue;
        heard.* = count;
        const from = whereIs(shooter, @intCast(index)) orelse continue;
        damage.play(sim, if (round.undead) sounds.SOUND_ID_GROAN else sounds.SOUND_ID_SQUEAL, sounds.HURT_VOICE_PRIORITY, heardAt(sim.player.position, from));
    }
    patter(self, sim, now_ns);
}

/// Let the rain be heard, from straight above, so that it is on both ears.
fn patter(self: *Hunt, sim: *driver.SimState, now_ns: u64) void {
    const ear = sim.player.position;
    const strength = self.round.weather.rain;
    assert(strength >= 0);
    assert(ear.isFinite());
    // Snow falls without a sound.
    if (self.round.level.plan.land == .snow) return;
    if (strength == 0 or now_ns -| self.pattered_ns < PATTER_NS) return;
    self.pattered_ns = now_ns;
    damage.play(sim, sounds.SOUND_ID_RAIN, sounds.RAIN_VOICE_PRIORITY, ear.add(math.Vec3.init(0, 0, PATTER_FAR_M * (1 - strength))));
}

/// Where a hog is, by the simulation that runs it.
fn whereIs(shooter: *const engine.Engine, index: u32) ?math.Vec3 {
    assert(index < limits.MAX_HOGS);
    if (shooter.bot_count > 0) return shooter.peer_players.players[index].position;
    const server = shooter.net.?;
    const world = server.latest_decoded.?;
    assert(world.player_count <= limits.MAX_PLAYERS);
    for (world.player_ids[0..world.player_count], world.players[0..world.player_count]) |id, *player| {
        if (id == index) return player.transform.position;
    }
    return null;
}

/// What keeps the hunter from hunting properly, if anything does.
fn notice(context: *const anyopaque, now_ns: u64) ?[]const u8 {
    const self: *const Hunt = @ptrCast(@alignCast(context));
    assert(now_ns > 0);
    if (self.round.astray) return "THE HOST HAS ANOTHER VERSION OF THE GAME";
    // The engine goes on offline without a socket, where a guest has no herd.
    if (self.shared and self.shooter == null) return "NO NETWORK. START THE APP AGAIN";
    const shooter = self.shooter orelse return null;
    const state = &shooter.sim.match;
    if (state.phase == .over) return null;
    const walk = &self.round.walk;
    if (walk.waiting > 0) return waiting_words[walk.waiting - 1];
    const began = if (walk.walks()) walk.entered else state.time_limit_ticks;
    // On a client the news may be a moment ahead of the clock.
    if (began -| state.time_left_ticks >= NOTICE_TICKS) return null;
    if (walk.walks()) return walk.here().words;
    if (self.round.undead) return "THE DEAD ARE BACK, AND THEY WANT YOU";
    if (self.round.boss_hp == 0) return null;
    return if (self.round.level.plan.land == .farm) "THE BOSS HOG IS COMING FOR THE FARM" else "THE BOSS HOG IS COMING FOR THE CAMP";
}

/// Written out ahead, because the words have to outlast the call.
const waiting_words = words: {
    var words: [limits.MAX_HUNTERS - 1][]const u8 = undefined;
    for (&words, 1..) |*line, count| line.* = std.fmt.comptimePrint("WAITING FOR {d} HUNTER{s} AT THE GATE", .{ count, if (count == 1) "" else "S" });
    break :words words;
};

/// The boss while it lives.
fn foeOf(context: *const anyopaque) ?combat_hud.Foe {
    const self: *const Hunt = @ptrCast(@alignCast(context));
    assert(self.round.boss_hp <= vitals.MAX_HP);
    if (self.round.boss_hp == 0) return null;
    return .{ .name = "BOSS HOG", .left = @as(f32, @floatFromInt(self.round.boss_hp)) / vitals.MAX_HP };
}

/// Draw the field that the round has just built, whole.
fn redraw(self: *Hunt, shooter: *engine.Engine) void {
    assert(self.drawn != self.round.planted);
    // The old wheat may still be on its way to the screen.
    _ = frame.waitForInFlightFrame(&shooter.renderer);
    const surface = hog_field.finish(&self.round.level, shooter.map_pool, shooter.ao);
    engine.redrawLevel(shooter, 0, surface.vertices, surface.light);
    crop.sow(&self.wheat, &self.round.level.plan);
    decal.clear(shooter.decal_ring);
    self.shown.initInPlace();
    setMarks(self);
    self.drawn = self.round.planted;
    assert(self.shown.wrecked() == 0);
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

fn marksOf(context: *const anyopaque) []const combat_hud.Mark {
    const self: *const Hunt = @ptrCast(@alignCast(context));
    assert(self.round.level_number > 0);
    // Zombies do not touch the farm, and only on two stretches of a trail does
    // it matter.
    const walk = &self.round.walk;
    const matters = !walk.walks() or walk.here().site == .yard or walk.here().site == .stand;
    return if (self.round.undead or !matters) &.{} else &self.marks;
}

/// A whole farm, from west to east as the hunter sees it from the stand.
fn setMarks(self: *Hunt) void {
    comptime assert(plans.GOODS <= limits.MAX_HUD_MARKS);
    const goods = &self.round.level.plan.goods;
    for (goods, 0..) |*good, index| {
        var place: u8 = 0;
        for (goods, 0..) |*other, at| place += @intFromBool(other.x < good.x or (other.x == good.x and at < index));
        self.places[index] = place;
        self.marks[place] = .{ .position = math.Vec3.init(good.x, good.y, MARK_Z), .left = 1, .hit_ns = 0 };
    }
    for (self.marks[1..], self.marks[0 .. plans.GOODS - 1]) |*mark, *before| assert(mark.position.x() >= before.position.x());
}

fn progress(context: *const anyopaque) ?[]const u8 {
    const self: *const Hunt = @ptrCast(@alignCast(context));
    assert(self.round.level_number > 0);
    // It is the next level's number already, a moment before the result goes.
    if (self.round.ready) return null;
    // A newer host may have more levels.
    if (self.round.level_number > limits.ZOMBIE_LEVEL) return null;
    if (self.round.level_number == limits.ZOMBIE_LEVEL) return std.fmt.comptimePrint("LEVEL {d}", .{limits.ZOMBIE_LEVEL});
    return level_words[self.round.level_number - 1];
}

/// Written out ahead, because the words have to outlast the call.
const level_words = words: {
    var words: [limits.HUNT_LEVELS][]const u8 = undefined;
    for (&words, 1..) |*line, number| line.* = std.fmt.comptimePrint("LEVEL {d} OF {d}", .{ number, limits.HUNT_LEVELS });
    break :words words;
};

fn verdict(context: *const anyopaque) ?[]const u8 {
    const self: *const Hunt = @ptrCast(@alignCast(context));
    assert(self.round.level_number > 0);
    // The next farm is whole again, a moment before the result goes.
    if (self.round.ready) return null;
    if (self.round.undead) {
        if (self.round.undone()) return "THE DEAD GOT YOU";
        return successOf(&self.round);
    }
    const camp = self.round.level.plan.land != .farm;
    if (self.round.walk.hasGate() or (self.round.walk.walks() and self.round.chances == 0)) return "THE HERD STOPPED YOU ON THE TRAIL";
    if (self.round.farm.lost()) return if (camp) "THE HERD WRECKED THE CAMP" else "THE HERD WRECKED THE FARM";
    return if (self.victory_len > 0) self.victory[0..self.victory_len] else successOf(&self.round);
}

/// Why the hunters have won, if they have.
fn successOf(round: *const rounds.Round) []const u8 {
    assert(round.living <= limits.MAX_HOGS);
    if (round.undead) return if (round.living == 0) "NOW THEY ARE DEAD FOR GOOD" else "YOU LIVED THROUGH THE NIGHT";
    if (round.walk.walks()) return "YOU MADE IT DOWN THE TRAIL";
    if (round.living == 0) return "YOU SHOT THE WHOLE HERD";
    return if (round.level.plan.land != .farm) "THE CAMP STILL STANDS" else "THE FARM STILL STANDS";
}

fn lightOf(context: *const anyopaque) gameplay.Light {
    const self: *const Hunt = @ptrCast(@alignCast(context));
    assert(self.round.night >= -1);
    assert(self.round.night <= 1);
    const weather = &self.round.weather;
    return .{ .night = self.round.night, .lamp = if (self.seeing == .lamp) 1 else 0, .cloud = weather.cloud, .mist = weather.mist };
}

fn overlay(context: *anyopaque, view: gameplay.View) ?frame.Overlay {
    const self: *Hunt = @ptrCast(@alignCast(context));
    assert(view.night >= -1);
    assert(view.aspect > 0);
    if (self.seeing != .thermal) self.feed.clear();
    if (!self.seeing.repaints()) return null;
    const turn: vision.Feed.Turn = if (self.seeing == .thermal) self.feed.advance(view.past, view.now_ns) else .{ .show = null, .keep = null };
    self.painted = .{
        .pso = if (self.seeing == .thermal) &self.thermal else &self.night_vision,
        .past = if (self.seeing == .thermal) view.past else null,
        .uniforms = vision.uniformsFor(.{ .night = view.night, .aspect = view.aspect, .now_ns = view.now_ns, .picture = turn.show }),
    };
    return .{ .ctx = &self.painted, .encode = vision.encode, .scene = if (self.seeing == .thermal) view.scene else null, .keep = turn.keep };
}

/// What the hunter sees through, just after a switch, and otherwise how the
/// farm and the herd are doing.
fn note(context: *const anyopaque, now_ns: u64) ?[]const u8 {
    const self: *const Hunt = @ptrCast(@alignCast(context));
    assert(self.changed_ns <= now_ns);
    if (self.changed_ns == 0 or now_ns - self.changed_ns >= NOTE_NS) {
        return if (self.score_len == 0) null else self.score[0..self.score_len];
    }
    return self.seeing.note();
}

const SCORE_BYTES: u32 = 80;
const VICTORY_BYTES: u32 = 64;
/// `quiet` is what the suppressor still muffles, or null for a hunter without.
/// `chances` is how often the hunters may still die, or null if it does not
/// matter, and `stretch` how far along a trail they are, or 0.
const Score = struct { wrecks: u32, chances: ?u2, stretch: u8 = 0, hogs: u32, quiet: ?u8 };

fn writeScore(buffer: *[SCORE_BYTES]u8, score: *const Score) []const u8 {
    assert(score.hogs <= limits.MAX_HOGS);
    var writer: std.Io.Writer = .fixed(buffer);
    // The longest line has 67 letters.
    const more = if (score.hogs == 1) "" else "S";
    if (score.chances) |chances| {
        if (score.stretch > 0) writer.print("TRAIL {d} OF {d}     ", .{ score.stretch, trails.LAST }) catch unreachable;
        if (score.stretch > 0 and score.stretch < trails.LAST and score.hogs == 0) {
            writer.writeAll("GO TO THE GATE") catch unreachable;
        } else writer.print("{d} {s}{s} LEFT", .{ score.hogs, if (score.stretch > 0) "HOG" else "ZOMBIE", more }) catch unreachable;
        writer.print("     {d} {s}", .{ chances, if (chances == 1) "LIFE" else "LIVES" }) catch unreachable;
    } else writer.print("WRECKED {d} OF {d}     {d} HOG{s} LEFT", .{ @min(score.wrecks, farms.WRECKS_TO_WIN), farms.WRECKS_TO_WIN, score.hogs, more }) catch unreachable;
    if (score.quiet) |left| {
        assert(left <= wears.SHOTS);
        if (left == 0) writer.writeAll("     SUPPRESSOR WORN OUT") catch unreachable else writer.print("     {d} QUIET SHOT{s}", .{ left, if (left == 1) "" else "S" }) catch unreachable;
    }
    return writer.buffered();
}

const testing = std.testing;

test "hunt: a squeal comes from where the hog is, and from nearer if that is far off" {
    const ear = math.Vec3.init(3, 60, 1);
    const near = math.Vec3.init(3, 55, 1);
    try testing.expectEqual(near, heardAt(ear, near));
    // At the far side of the field, to the south west.
    const heard = heardAt(ear, math.Vec3.init(-27, 20, 1)).sub(ear);
    try testing.expectApproxEqAbs(-6, heard.x(), 1e-3);
    try testing.expectApproxEqAbs(-8, heard.y(), 1e-3);
}

test "hunt: one press changes the light or the goggles once, says so for a moment, and four come back" {
    var self: Hunt = undefined;
    self.initInPlace(null, &.{}, null, false);
    var state: commands.InputState = undefined;
    commands.initInPlace(&state);
    const view: gameplay.View = .{ .night = 0, .aspect = 1.6, .now_ns = 1, .scene = null, .past = null };
    press(&self, &state, 5);
    try testing.expect(overlay(&self, view) == null);
    try testing.expect(note(&self, 5) == null);
    state.vision_tapped = true;
    try testing.expectEqual(0, lightOf(&self).lamp);
    press(&self, &state, 10);
    // The flashlight comes first, and paints nothing over.
    try testing.expectEqual(1, lightOf(&self).lamp);
    try testing.expect(overlay(&self, view) == null);
    try testing.expect(note(&self, 10) != null);
    try testing.expect(note(&self, 10 + NOTE_NS) == null);
    for ([_]u64{ 20, 30 }) |now_ns| {
        press(&self, &state, now_ns);
        try testing.expect(overlay(&self, view) != null);
        try testing.expectEqual(0, lightOf(&self).lamp);
    }
    press(&self, &state, 40);
    try testing.expect(overlay(&self, view) == null);
    try testing.expectEqual(0, lightOf(&self).lamp);
    // Back to the flashlight, which goes out when it is left at home, and the
    // next press skips it.
    press(&self, &state, 50);
    try testing.expectEqual(1, lightOf(&self).lamp);
    state.vision_tapped = false;
    state.settings.flashlight = false;
    press(&self, &state, 60);
    try testing.expectEqual(.eyes, self.seeing);
    state.vision_tapped = true;
    press(&self, &state, 70);
    try testing.expectEqual(.night, self.seeing);
}

test "hunt: the line on the farm and the herd names the suppressor only for who wears one" {
    var buffer: [SCORE_BYTES]u8 = undefined;
    try testing.expectEqualStrings("8 ZOMBIES LEFT     1 LIFE     43 QUIET SHOTS", writeScore(&buffer, &.{ .wrecks = 0, .chances = 1, .hogs = 8, .quiet = 43 }));
    try testing.expectEqualStrings("TRAIL 3 OF 4     8 HOGS LEFT     3 LIVES     SUPPRESSOR WORN OUT", writeScore(&buffer, &.{ .wrecks = 0, .chances = 3, .stretch = 3, .hogs = 8, .quiet = 0 }));
    try testing.expectEqualStrings("TRAIL 3 OF 4     GO TO THE GATE     1 LIFE", writeScore(&buffer, &.{ .wrecks = 0, .chances = 1, .stretch = 3, .hogs = 0, .quiet = null }));
    try testing.expectEqualStrings("TRAIL 4 OF 4     0 HOGS LEFT     1 LIFE", writeScore(&buffer, &.{ .wrecks = 0, .chances = 1, .stretch = 4, .hogs = 0, .quiet = null }));
    try testing.expectEqualStrings("WRECKED 0 OF 5     1 HOG LEFT", writeScore(&buffer, &.{ .wrecks = 0, .chances = null, .hogs = 1, .quiet = null }));
    try testing.expectEqualStrings("WRECKED 2 OF 5     8 HOGS LEFT     43 QUIET SHOTS", writeScore(&buffer, &.{ .wrecks = 2, .chances = null, .hogs = 8, .quiet = 43 }));
    try testing.expectEqualStrings("WRECKED 5 OF 5     8 HOGS LEFT     SUPPRESSOR WORN OUT", writeScore(&buffer, &.{ .wrecks = 7, .chances = null, .hogs = 8, .quiet = 0 }));
}
