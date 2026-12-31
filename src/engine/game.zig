//! What a game built on this engine brings along: who its peers are, what its
//! world looks like and how its match starts.
//!
//! Every game fills in a `Game` and hands it to `engine.initInPlace`: frag
//! (`frag/frag.zig`) and the hog hunt (`hunt/hunt.zig`) alike. The engine
//! never imports one and plays nothing by itself; `check_layers` sees to that.
//! Null leaves a part to the engine's own plain version of it. The game's own
//! state stays behind `context`, and both must outlive the engine.

const std = @import("std");

const combat_hud = @import("../gfx/combat_hud.zig");
const commands = @import("../game/input_state.zig");
const engine = @import("../engine.zig");
const frame = @import("../gfx/frame.zig");
const map_bake = @import("../geom/bake.zig");
const objc = @import("../platform/objc.zig");
const outdoor = @import("../maps/outdoor.zig");
const occlusion = @import("../geom/ao.zig");
const peers = @import("../gfx/peers.zig");
const pipelines = @import("../gfx/pipelines.zig");
const rulebook = @import("../sim/rules.zig");

pub const Game = struct {
    context: *anyopaque,
    /// Who the peers are, or null for people.
    species: ?*const peers.Species,
    rules: *const rulebook.Rules,
    /// Whether the HUD has a radar.
    radar: bool,
    /// The shaders of a map whose look is `.own`, and of the figures on it.
    /// Both are null in a game that has no such map.
    map_msl: ?[:0]const u8,
    figure_msl: ?[:0]const u8,

    /// Draw a map whose look is `.own` into what is left of its pool.
    finishMap: ?*const fn (context: *anyopaque, pool: *map_bake.MapPool, ambient: *occlusion.AoPool) outdoor.Surface,
    /// Make what the game draws itself. Runs once, before the first frame.
    initGraphics: ?*const fn (context: *anyopaque, device: objc.Id, formats: pipelines.Formats) anyerror!void,
    /// Put the bots in their slots and say who decides for them. Runs last,
    /// and only if there are any.
    startBots: *const fn (context: *anyopaque, self: *engine.Engine) anyerror!void,
    /// Get ready to be a client, or null if there is nothing to do. Runs last,
    /// in place of `startBots`. The server's news is in `NetState.news`.
    follow: ?*const fn (context: *anyopaque, self: *engine.Engine) void,
    /// End what `startBots` started that uses the engine's memory, and free
    /// what it allocated. Runs before the engine frees anything of the map.
    stop: ?*const fn (context: *anyopaque) void,

    /// Act on the keys that only this game knows, before each frame's ticks.
    press: *const fn (context: *anyopaque, state: *commands.InputState, now_ns: u64) void,
    /// Runs before every tick, in which the map and the bots stand still.
    think: ?*const fn (context: *anyopaque, now_ns: u64) void,
    /// How the scene is lit, or null in a game that has no time of day.
    light: ?*const fn (context: *const anyopaque) Light,
    /// Drawn right after the map, with everything the map left bound.
    scenery: ?frame.Scenery,
    /// Painted over the finished scene and under the HUD, or null. What it
    /// returns has to last until the frame is encoded.
    overlay: ?*const fn (context: *anyopaque, view: View) ?frame.Overlay,
    /// A line beside the stats, or null.
    note: ?*const fn (context: *const anyopaque, now_ns: u64) ?[]const u8,
    /// A line across the screen when the engine has nothing to say there.
    notice: ?*const fn (context: *const anyopaque, now_ns: u64) ?[]const u8,
    /// What the player protects, for the HUD, or null.
    marks: ?*const fn (context: *const anyopaque) []const combat_hud.Mark,
    /// The one opponent whose health everybody sees, or null.
    foe: ?*const fn (context: *const anyopaque) ?combat_hud.Foe,
    /// How many levels the game has, from which the player may choose one in
    /// the settings (`InputState.level_wish`). 0 for a game without.
    levels: u32,
    /// How far the game has got, for the head of the table, or null.
    progress: ?*const fn (context: *const anyopaque) ?[]const u8,
    /// Why the round that just ended was won or lost, under the result. Null
    /// names its best player.
    verdict: ?*const fn (context: *const anyopaque) ?[]const u8,
};

pub const Light = struct {
    /// -1 by day, 0 at dusk and 1 at night. What the engine draws itself, like
    /// the gun, only gets darker from dusk on.
    night: f32,
    /// How bright the player's own flashlight is, from 0 for off to 1. Only a
    /// game's own shaders know about it.
    lamp: f32,
    /// How clouded the sky is, and how thick the mist, each from 0 to 1. These
    /// too are only for a game's own shaders.
    cloud: f32,
    mist: f32,
};

pub const View = struct {
    night: f32,
    aspect: f32,
    now_ns: u64,
    /// Where an overlay can have the finished scene put (`frame.Overlay`), and
    /// the past ones it had kept, smaller and one a layer. A new texture means
    /// that they are gone.
    scene: objc.Id,
    past: objc.Id,
};
