//! frag as a game on the engine (`engine/game.zig`): people in shields who
//! fight over a rooftop, the bots among them, and the director that leads the
//! bots and moves the map.

const std = @import("std");
const assert = std.debug.assert;

const advisers = @import("ai/adviser.zig");
const ai_bot = @import("ai/bot.zig");
const architects = @import("ai/architect.zig");
const builders = @import("builder.zig");
const directors = @import("ai/director.zig");
const dispatches = @import("ai/dispatch.zig");
const drills = @import("ai/drill.zig");
const report = @import("report.zig");
const squads = @import("ai/squad.zig");
const tactics = @import("ai/tactics.zig");

const accel = @import("../core/bvh.zig");
const clock = @import("../platform/clock.zig");
const commands = @import("../game/input_state.zig");
const engine = @import("../engine.zig");
const frame = @import("../gfx/frame.zig");
const gameplay = @import("../engine/game.zig");
const limits = @import("../limits.zig");
const map_bake = @import("../geom/bake.zig");
const maps = @import("../maps/maps.zig");
const network = @import("../net/net.zig");
const objc = @import("../platform/objc.zig");
const peers = @import("../sim/peer_players.zig");
const pipelines = @import("../gfx/pipelines.zig");
const rulebook = @import("../sim/rules.zig");
const tick = @import("../sim/tick.zig");
const vision = @import("../gfx/vision.zig");
const vitals = @import("../sim/health.zig");

/// A match between people is what the sim's defaults describe.
const rules: rulebook.Rules = .{};

pub const Frag = struct {
    map: *const map_bake.MapDesc,
    /// Set by `startBots`, so null without bots, as is all that follows.
    arena: ?*engine.Engine,
    /// What the bots know about the map, and the bots. Exploring a map takes
    /// most of a second.
    ground: ?tactics.Ground,
    explore_ns: u64,
    squad: ?*squads.Squad,
    /// `--director` only, on a map with parts that change. Tries out each new
    /// layout before the engine's stage moves the map there.
    architect: ?*architects.Architect,
    /// Runs the director on its own thread.
    dispatch: ?*dispatches.Dispatch,
    /// Lets the player add to the map and take away again, with the director.
    builder: builders.Builder,
    /// `--adviser` only.
    adviser: ?*advisers.Adviser,
    goggles: vision.Goggles,

    /// `map` is the one the engine is about to bake.
    pub fn initInPlace(self: *Frag, map: *const map_bake.MapDesc) void {
        assert(map.look != .own);
        assert(map.spawns.len > 0);
        self.map = map;
        self.arena = null;
        self.ground = null;
        self.explore_ns = 0;
        self.squad = null;
        self.architect = null;
        self.dispatch = null;
        self.builder = .{};
        self.adviser = null;
        self.goggles.initInPlace();
    }

    pub fn game(self: *Frag) gameplay.Game {
        assert(self.arena == null);
        assert(self.squad == null);
        return .{
            .context = self,
            .species = null,
            .rules = &rules,
            .radar = true,
            .map_msl = null,
            .figure_msl = null,
            .finishMap = null,
            .initGraphics = initGraphics,
            .startBots = startBots,
            .follow = null,
            .stop = stop,
            .press = press,
            .think = think,
            .light = null,
            .scenery = null,
            .overlay = overlay,
            .note = note,
            .notice = notice,
            .marks = null,
            .foe = null,
            .levels = 0,
            .progress = null,
            .verdict = null,
        };
    }
};

/// Bots take player slots that nobody else will, and the squad
/// answers for them wherever sim asks for a peer's input. A server that
/// failed to open its socket has fallen back to offline by now, but its
/// bots keep the slots they were promised.
fn startBots(context: *anyopaque, arena: *engine.Engine) !void {
    const self: *Frag = @ptrCast(@alignCast(context));
    assert(arena.bot_count > 0);
    assert(arena.net_config.mode != .client);
    self.arena = arena;
    const first_slot = arena.first_bot_slot;
    activateSlots(arena, first_slot);
    try initSquad(self, arena, first_slot);
    tick.simAttachPeerPlayers(&arena.sim, arena.peer_players, @ptrCast(self), lookup);
    arena.sim.stage = arena.stage;
    if (arena.net_config.director) try initDirector(self, arena);
    // Bots respawn on a short cadence (3 s) rather than the
    // human delay (4 s), so they stay in the fight. The host
    // keeps the human delay (resolved separately in
    // `applyRespawns`). See `health.BOT_RESPAWN_DELAY_TICKS`
    // for the rationale.
    // On a server the delay also covers clients, so it stays human.
    if (arena.net == null) arena.sim.peer_respawn_delay_ticks = vitals.BOT_RESPAWN_DELAY_TICKS;
    report.logBots(self);
}

/// Bring the bots into the match, at their team's end or, without teams, far
/// from the player: a bot that starts on the player's own spawn shoots at
/// once. They never leave.
fn activateSlots(arena: *engine.Engine, first_slot: u32) void {
    assert(arena.bot_count > 0);
    assert(arena.bot_count <= ai_bot.MAX_BOTS);
    const host_xy = maps.active.spawns[0];
    for (0..arena.bot_count) |index| {
        const slot = first_slot + @as(u32, @intCast(index));
        const spot = if (arena.sim.teams) |table| table.spotFor(slot, 0) else ai_bot.botSpawnPose(engine.BOT_SEED_V1, @intCast(index), host_xy, arena.bvh);
        peers.peerActivate(arena.peer_players, slot, spot.position, spot.yaw);
        // As the network does for a client, so it starts at full health.
        vitals.healthResetSlot(&arena.sim.health, slot);
    }
}

/// Let the bots explore the map and set them up. Runs after the player and
/// the health table exist, because the squad watches both.
fn initSquad(self: *Frag, arena: *engine.Engine, first_slot: u32) !void {
    assert(self.ground == null);
    assert(self.squad == null);
    const started = clock.nowNanoseconds();
    self.ground = tactics.Ground.init(arena.gpa, maps.active, arena.bvh) catch |err| {
        std.debug.print("frag: bots cannot use this map: {s}\n", .{@errorName(err)});
        return err;
    };
    errdefer self.ground.?.deinit(arena.gpa);
    self.explore_ns = clock.nowNanoseconds() - started;

    const squad = try arena.gpa.create(squads.Squad);
    squad.initInPlace(&.{
        .ground = &self.ground.?,
        .peer_players = arena.peer_players,
        .host = &arena.sim.player,
        .host_weapon = &arena.sim.weapon,
        .health = &arena.sim.health,
        .grenades = &arena.sim.grenades,
        .first_slot = first_slot,
        .count = arena.bot_count,
        .teams = arena.sim.teams,
        .enemy_count = arena.net_config.bot_count,
        .seed = engine.BOT_SEED_V1,
    });
    self.squad = squad;
}

/// Put someone in charge of the squad and, on a map that moves, the map.
fn initDirector(self: *Frag, arena: *engine.Engine) !void {
    assert(self.squad != null);
    assert(self.ground != null);
    const gpa = arena.gpa;
    if (arena.stage != null) {
        const architect = try gpa.create(architects.Architect);
        errdefer gpa.destroy(architect);
        try architect.initInPlace(gpa, &self.ground.?);
        errdefer architect.deinit(gpa);
        try architect.start(.{ .context = @ptrCast(arena), .run = light });
        self.architect = architect;
    }
    const drill = if (arena.net_config.drill) |path| try readDrill(path, &self.ground.?) else null;
    if (arena.net_config.adviser) |endpoint| {
        const adviser = try gpa.create(advisers.Adviser);
        errdefer gpa.destroy(adviser);
        try adviser.start(endpoint);
        self.adviser = adviser;
    }
    const dispatch = try gpa.create(dispatches.Dispatch);
    errdefer gpa.destroy(dispatch);
    dispatch.initInPlace(&.{
        .squad = self.squad.?,
        .match = &arena.sim.match,
        .ground = &self.ground.?,
        .stage = arena.stage,
        .architect = self.architect,
        .parts = if (arena.stage != null) self.map.parts else &.{},
        // Unlike the bots' seed this one is new every time, or the map would
        // change in much the same way in every match.
        .seed = clock.nowNanoseconds(),
        .adviser = self.adviser,
        .mason = self.adviser != null,
        .drill = drill,
    });
    try dispatch.start();
    self.dispatch = dispatch;
}

fn readDrill(path: []const u8, ground: *const tactics.Ground) !drills.Drill {
    assert(ground.lane_count > 0);
    return drills.Drill.parse(path, ground) catch |err| {
        std.debug.print("error: --drill {s}: {s}. At most {d} of these, separated by commas:", .{ path, @errorName(err), limits.MAX_DRILL_LEGS });
        for (ground.lanes[0..ground.lane_count]) |zone| {
            assert(zone < ground.map.zones.len);
            std.debug.print(" {s}", .{ground.map.zones[zone].name});
        }
        std.debug.print("\n", .{});
        return err;
    };
}

/// Runs on one of the architect's threads. Matches `architects.Light`.
fn light(context: *anyopaque, tree: *const accel.Bvh, plan: *const architects.Plan, cancelled: *const std.atomic.Value(bool)) void {
    const arena: *engine.Engine = @ptrCast(@alignCast(context));
    // Not `plan.refusal`: the thread that explores may be writing it.
    assert(plan.layout.len > 0);
    engine.lightLayout(arena, tree, &plan.layout, if (plan.added) |*new| new else null, cancelled);
}

/// What a peer presses this tick: a bot's squad decides for it, and a
/// client's own packets do for the client.
fn lookup(context: *anyopaque, slot: u32, tick_index: u64) ?commands.FrameCommand {
    const self: *Frag = @ptrCast(@alignCast(context));
    assert(slot < limits.MAX_NET_PLAYERS);
    const squad = self.squad.?;
    if (slot >= squad.first_slot) return squads.lookup(squad, slot, tick_index);
    return network.netLookupInputForSim(self.arena.?.net orelse return null, slot, tick_index);
}

/// Hear the director before the ticks it decides on.
fn think(context: *anyopaque, now_ns: u64) void {
    const self: *Frag = @ptrCast(@alignCast(context));
    const dispatch = self.dispatch orelse return;
    const arena = self.arena.?;
    if (arena.sim.tick_index % directors.THINK_TICKS != 0) return;
    const beat = dispatch.exchange(@intCast(arena.sim.tick_index));
    // The new light is ready, and fades in as the pieces move.
    if (beat.trial == .moves) engine.showLayout(arena, if (beat.plan.?.added) |*new| new else null);
    builders.hear(&self.builder, &beat, now_ns);
    report.logDirector(self, &beat);
}

fn press(context: *anyopaque, state: *commands.InputState, now_ns: u64) void {
    const self: *Frag = @ptrCast(@alignCast(context));
    assert(now_ns > 0);
    // Nobody has a flashlight, because it is always day here.
    self.goggles.press(.{ .tapped = state.vision_tapped, .has_lamp = false, .now_ns = now_ns });
    const key = state.build_tapped orelse return;
    builders.press(self, key, now_ns);
}

fn initGraphics(context: *anyopaque, device: objc.Id, formats: pipelines.Formats) !void {
    const self: *Frag = @ptrCast(@alignCast(context));
    try self.goggles.initGraphics(device, formats);
}

fn overlay(context: *anyopaque, view: frame.View) ?frame.Overlay {
    const self: *Frag = @ptrCast(@alignCast(context));
    return self.goggles.overlay(view);
}

fn note(context: *const anyopaque, now_ns: u64) ?[]const u8 {
    const self: *const Frag = @ptrCast(@alignCast(context));
    return self.goggles.note(now_ns);
}

fn notice(context: *const anyopaque, now_ns: u64) ?[]const u8 {
    const self: *const Frag = @ptrCast(@alignCast(context));
    assert(now_ns > 0);
    return builders.notice(&self.builder, now_ns);
}

fn stop(context: *anyopaque) void {
    const self: *Frag = @ptrCast(@alignCast(context));
    const gpa = (self.arena orelse return).gpa;
    // The director's thread asks the adviser and reads the ground, so it
    // ends first.
    if (self.dispatch) |dispatch| {
        dispatch.stop();
        gpa.destroy(dispatch);
    }
    if (self.adviser) |adviser| {
        adviser.stop();
        gpa.destroy(adviser);
    }
    // Its light goes into the mesh's buffers, which are still there.
    if (self.architect) |architect| {
        architect.stop();
        architect.deinit(gpa);
        gpa.destroy(architect);
    }
    gpa.destroy(self.squad.?);
    self.ground.?.deinit(gpa);
    self.initInPlace(self.map);
}
