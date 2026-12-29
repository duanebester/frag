//! The boar hunt as a game on the engine (`engine/game.zig`): its boars, its
//! field and its goggles, and how a hunt starts.

const std = @import("std");
const assert = std.debug.assert;

const boars = @import("boar.zig");
const counsels = @import("counsel.zig");
const crop = @import("crop.zig");
const hog = @import("hog.zig");
const hog_field = @import("hog_field.zig");
const rules = @import("rules.zig");
const shaders = @import("shaders.zig");
const vision = @import("vision.zig");

const commands = @import("../game/input_state.zig");
const engine = @import("../engine.zig");
const figures = @import("../gfx/peers.zig");
const frame = @import("../gfx/frame.zig");
const gameplay = @import("../engine/game.zig");
const limits = @import("../limits.zig");
const match = @import("../game/match.zig");
const objc = @import("../platform/objc.zig");
const peers = @import("../sim/peer_players.zig");
const pipelines = @import("../gfx/pipelines.zig");
const socket = @import("../platform/socket.zig");
const tick = @import("../sim/tick.zig");
const vitals = @import("../sim/health.zig");

/// Night is complete this far into a round, to leave time to hunt in it.
const FULL_NIGHT_AT: f32 = 0.75;
/// How long the screen says which goggles are on.
const NOTE_NS: u64 = 1500 * std.time.ns_per_ms;

/// Short steps at a walk and long ones at a gallop. What flies off is straw,
/// not blood.
const boar: figures.Species = .{
    .mesh = figures.besideRunner(hog.bake()),
    .tint = .{ 1.0, 0.62, 0.18 },
    .step_m = 1.25,
    .bound_m = 2.8,
    .dipOf = hog.dipOf,
};

pub const Hunt = struct {
    /// Set by `startBots`.
    herd: boars.Herd,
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

    pub fn initInPlace(self: *Hunt, adviser: ?socket.Endpoint) void {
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

    pub fn game(self: *Hunt) gameplay.Game {
        assert(self.seeing == .eyes);
        assert(self.changed_ns == 0);
        return .{
            .context = self,
            .species = &boar,
            .rules = &rules.rules,
            .radar = false,
            .map_msl = shaders.field_msl,
            .figure_msl = shaders.figure_msl,
            .finishMap = hog_field.finish,
            .initGraphics = initGraphics,
            .startBots = startBots,
            .press = press,
            .nightShare = nightShare,
            .scenery = .{ .ctx = &self.wheat, .draw = crop.draw },
            .overlay = overlay,
            .note = note,
        };
    }
};

fn initGraphics(context: *anyopaque, device: objc.Id, formats: pipelines.Formats) !void {
    const self: *Hunt = @ptrCast(@alignCast(context));
    assert(device != null);
    assert(formats.sample_count > 0);
    try crop.initInPlace(&self.wheat, device, formats);
    try pipelines.hudInitInPlace(&self.goggles, device, vision.program, formats.color, formats.depth, formats.surface, formats.sample_count);
}

/// The bots are boars. `hunt.zig` in `src` made sure that nobody is online.
fn startBots(context: *anyopaque, shooter: *engine.Engine) void {
    const self: *Hunt = @ptrCast(@alignCast(context));
    assert(shooter.net == null);
    assert(shooter.bot_count <= limits.MAX_HOGS);
    const sim = &shooter.sim;
    // Night has to fall however good the hunter is, so kills end no round.
    sim.match.frag_limit = match.NO_FRAG_LIMIT;
    sim.match.time_limit_ticks = limits.HUNT_TIME_LIMIT_TICKS;
    sim.match.time_left_ticks = limits.HUNT_TIME_LIMIT_TICKS;
    sim.peer_respawn_delay_ticks = vitals.BOT_RESPAWN_DELAY_TICKS;
    for (0..shooter.bot_count) |index| {
        const slot: u32 = @intCast(index);
        const spot = rules.spotFor(slot, 0);
        peers.peerActivate(shooter.peer_players, slot, spot.position, spot.yaw);
        vitals.healthResetSlot(&sim.health, slot);
    }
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
        .match = &sim.match,
        .nightShare = nightShare,
        .counsel = if (self.counselled) &self.counsel else null,
        .count = shooter.bot_count,
        .seed = engine.BOT_SEED_V1,
    });
    tick.simAttachPeerPlayers(sim, shooter.peer_players, @ptrCast(&self.herd), boars.lookup);
}

/// One press goes on to the next goggles.
fn press(context: *anyopaque, state: *commands.InputState, now_ns: u64) void {
    const self: *Hunt = @ptrCast(@alignCast(context));
    assert(now_ns > 0);
    assert(self.changed_ns <= now_ns);
    if (!state.vision_tapped) return;
    self.seeing = self.seeing.next();
    self.changed_ns = now_ns;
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

/// What the hunter sees through, just after a switch.
fn note(context: *const anyopaque, now_ns: u64) ?[]const u8 {
    const self: *const Hunt = @ptrCast(@alignCast(context));
    assert(self.changed_ns <= now_ns);
    if (self.changed_ns == 0 or now_ns - self.changed_ns >= NOTE_NS) return null;
    return self.seeing.note();
}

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

test "hunt: one press changes the goggles once, says so for a moment, and three come back" {
    var self: Hunt = undefined;
    self.initInPlace(null);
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
