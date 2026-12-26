//! Lets the player add pieces to the map and take them away during play.
//!
//! `B` puts the chosen shape where they look, `V` chooses the next shape and
//! `X` takes away the piece they look at. It works wherever a director runs
//! the map, because it is the director's trial that makes it safe: what
//! would trap someone or let them out is refused, and the screen says so.

const std = @import("std");
const assert = std.debug.assert;

const accel = @import("../core/bvh.zig");
const additions = @import("../geom/addition.zig");
const architects = @import("../ai/architect.zig");
const dispatches = @import("../ai/dispatch.zig");
const engine_root = @import("../engine.zig");
const geom = @import("../geom/comptime.zig");
const math = @import("../core/math.zig");
const pawn = @import("../game/player.zig");
const stages = @import("../sim/stage.zig");

const REACH_M: f32 = 40;
/// Pieces line up with each other on this grid.
const GRID_M: f32 = 0.25;
/// Aimed at a wall, a piece goes this far in front of it.
const CLEAR_M: f32 = 0.5;
const NOTICE_NS: u64 = 2 * std.time.ns_per_s;
const CHECKING = "CHECKING";

pub const Builder = struct {
    shape: additions.Shape = .cover,
    words: ?[]const u8 = null,
    said_ns: u64 = 0,
    /// Whether a trial the player asked for is still running.
    waiting: bool = false,

    fn say(self: *Builder, words: []const u8, now_ns: u64) void {
        assert(words.len > 0);
        assert(now_ns > 0);
        self.words = words;
        self.said_ns = now_ns;
    }
};

/// What to show on screen, if anything.
pub fn notice(self: *const Builder, now_ns: u64) ?[]const u8 {
    const words = self.words orelse return null;
    assert(words.len > 0);
    assert(self.said_ns > 0);
    if (now_ns -| self.said_ns < NOTICE_NS) return words;
    return if (self.waiting) CHECKING else null;
}

/// Carry out a building key pressed since the last frame. Between two ticks.
pub fn press(self: *engine_root.Engine, now_ns: u64) void {
    const key = self.input_state.build_tapped orelse return;
    self.input_state.build_tapped = null;
    const dispatch = self.dispatch orelse return;
    const stage = self.stage orelse return;
    if (stage.slot_count == 0) return;
    assert(now_ns > 0);
    const builder = &self.builder;
    if (key == .next_shape) {
        builder.shape = builder.shape.next();
        return builder.say(switch (builder.shape) {
            .cover => "COVER",
            .wall => "WALL",
            .steps => "STEPS",
            .ramp => "RAMP",
            .bridge => "BRIDGE",
        }, now_ns);
    }
    const player = &self.sim.player;
    const way = pawn.lookDirection(player);
    const eye = pawn.eyePosition(player);
    const edit: architects.Edit = if (key == .add)
        .{ .add = builder.shape.at(spotFor(eye, way, self.bvh) orelse return builder.say("LOOK AT THE MAP", now_ns), facingOf(way)) }
    else
        .{ .remove = slotAt(stage, eye, way) orelse return builder.say("ONLY ADDED PIECES CAN GO", now_ns) };
    if (!dispatch.free()) return builder.say("THE MAP IS STILL CHANGING", now_ns);
    if (dispatch.request(&edit, @intCast(self.sim.tick_index))) |why| return builder.say(wordsFor(why), now_ns);
    builder.waiting = true;
    builder.say(CHECKING, now_ns);
}

/// Tell the player how the trial they asked for ended. A piece that moves
/// speaks for itself.
pub fn hear(self: *Builder, beat: *const dispatches.Beat, now_ns: u64) void {
    if (beat.asker != .person) return;
    assert(beat.trial != .none);
    assert(beat.plan != null);
    self.waiting = false;
    if (beat.plan.?.refusal) |why| self.say(wordsFor(why), now_ns) else self.words = null;
}

fn wordsFor(why: additions.Refusal) []const u8 {
    const words = switch (why) {
        .shape => "THAT CANNOT BE BUILT",
        .outside => "OUTSIDE THE MAP",
        .base => "TOO CLOSE TO A BASE",
        .blocked => "NO ROOM THERE",
        .slots => "NO PIECES LEFT",
        .escape => "SOMEONE COULD LEAVE THE MAP",
        .trap => "SOMEONE COULD GET STUCK",
    };
    assert(words.len > 0);
    assert(words.len < 32);
    return words;
}

/// The spot on the floor under what the player looks at.
fn spotFor(eye: math.Vec3, way: math.Vec3, tree: *const accel.Bvh) ?math.Vec3 {
    assert(eye.isFinite());
    const hit = accel.traceRay(tree, math.Ray.init(eye, way), REACH_M);
    if (!hit.hit) return null;
    const back: f32 = if (@abs(way.z()) < 0.9 and eye.z() + way.z() * hit.t > GRID_M) CLEAR_M else 0;
    const spot = eye.add(way.scale(@max(0, hit.t - back)));
    assert(spot.isFinite());
    return math.Vec3.init(@round(spot.x() / GRID_M) * GRID_M, @round(spot.y() / GRID_M) * GRID_M, 0);
}

/// The axis nearest to where the player looks.
fn facingOf(way: math.Vec3) geom.RisingAxis {
    assert(way.isFinite());
    const along_x = @abs(way.x()) > @abs(way.y());
    const facing: geom.RisingAxis = if (along_x) (if (way.x() > 0) .x else .minus_x) else (if (way.y() > 0) .y else .minus_y);
    assert(way.dot(additions.wayOf(facing)) >= 0);
    return facing;
}

fn slotAt(stage: *const stages.Stage, eye: math.Vec3, way: math.Vec3) ?u32 {
    assert(eye.isFinite());
    assert(stage.slot_count > 0);
    const piece = stage.pieceUnder(eye, way, REACH_M) orelse return null;
    return piece.slot();
}
