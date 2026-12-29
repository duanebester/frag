//! What a game built on this engine brings along: who its peers are, what its
//! world looks like and how its match starts.
//!
//! The engine by itself plays frag. Another game fills in a `Game` and hands
//! it to `engine.initInPlace`, so the engine never imports one. The game's own
//! state stays behind `context`, and both must outlive the engine.

const std = @import("std");

const commands = @import("../game/input_state.zig");
const engine = @import("../engine.zig");
const frame = @import("../gfx/frame.zig");
const map_bake = @import("../geom/bake.zig");
const match = @import("../game/match.zig");
const objc = @import("../platform/objc.zig");
const occlusion = @import("../geom/ao.zig");
const peers = @import("../gfx/peers.zig");
const pipelines = @import("../gfx/pipelines.zig");
const rulebook = @import("../sim/rules.zig");
const skyline = @import("../maps/skyline.zig");

pub const Game = struct {
    context: *anyopaque,
    species: *const peers.Species,
    rules: *const rulebook.Rules,
    /// Whether the HUD has a radar.
    radar: bool,
    /// The shaders of a map whose look is `.own`, and of the figures on it.
    map_msl: [:0]const u8,
    figure_msl: [:0]const u8,

    /// Draw a map whose look is `.own` into what is left of its pool.
    finishMap: *const fn (context: *anyopaque, pool: *map_bake.MapPool, ambient: *occlusion.AoPool) skyline.Surface,
    /// Make what the game draws itself. Runs once, before the first frame.
    initGraphics: *const fn (context: *anyopaque, device: objc.Id, formats: pipelines.Formats) anyerror!void,
    /// Put the bots in their slots and say who decides for them. Runs last,
    /// and only if there are any.
    startBots: *const fn (context: *anyopaque, self: *engine.Engine) void,

    /// Act on the keys that only this game knows, before each frame's ticks.
    press: *const fn (context: *anyopaque, state: *commands.InputState, now_ns: u64) void,
    /// How much of the way to full night it is, from 0 to 1.
    nightShare: *const fn (state: *const match.MatchState) f32,
    /// Drawn right after the map, with everything the map left bound.
    scenery: frame.Scenery,
    /// Painted over the finished scene and under the HUD, or null. What it
    /// returns has to last until the frame is encoded.
    overlay: *const fn (context: *anyopaque, view: View) ?frame.Overlay,
    /// A line beside the stats, or null.
    note: *const fn (context: *const anyopaque, now_ns: u64) ?[]const u8,
    /// Why the round that just ended was won or lost, under the result. Null
    /// names its best player.
    verdict: *const fn (context: *const anyopaque) ?[]const u8,
};

pub const View = struct { night: f32, aspect: f32, now_ns: u64 };
