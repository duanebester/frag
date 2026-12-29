//! What frag tells a developer about its bots and their director.

const std = @import("std");
const assert = std.debug.assert;

const ai_bot = @import("ai/bot.zig");
const dispatches = @import("ai/dispatch.zig");
const Frag = @import("frag.zig").Frag;

const engine = @import("../engine.zig");
const geom = @import("../geom/comptime.zig");
const limits = @import("../limits.zig");
const log = @import("../core/log.zig");
const maps = @import("../maps/maps.zig");

/// Who plays, and what it took to teach them the map.
pub fn logBots(self: *const Frag) void {
    const ground = &self.ground.?;
    assert(ground.routes.count > 0);
    assert(self.arena.?.bot_count > 0);
    log.note("frag: bots={d} places={d} explore_ms={d:.0} aim_cap={d:.0}pts/tick fire_thresh={d:.3}rad seed=0x{x}\n", .{
        self.arena.?.bot_count,
        ground.routes.count,
        @as(f64, @floatFromInt(self.explore_ns)) / 1.0e6,
        ai_bot.MAX_AIM_DELTA_POINTS_PER_TICK,
        ai_bot.FIRE_ANGLE_THRESHOLD_RAD,
        engine.BOT_SEED_V1,
    });
}

/// One line per decision, so a run can be read back afterwards. A drill
/// prints in every build: `--drill` is only good for what it reports.
pub fn logDirector(self: *const Frag, beat: *const dispatches.Beat) void {
    const zones = maps.active.zones;
    const ground = &self.ground.?;
    const arena = self.arena.?;
    assert(zones.len > 0);
    assert(ground.lane_count > 0);
    const seconds = @as(f32, @floatFromInt(arena.sim.tick_index)) / limits.SIM_HZ;
    switch (beat.trial) {
        .none => {},
        .refused => log.note("[map] {d:.1} s: refused: {s}\n", .{ seconds, @tagName(beat.plan.?.refusal.?) }),
        .moves => logLayout(self, "moves to", &arena.stage.?.target, seconds),
    }
    switch (beat.action orelse return) {
        .play => |*orders| log.note("[director] {d:.1} s: {s} at {s} by {s}, {s}\n", .{
            seconds,                                       @tagName(orders.plan.kind),                        zones[ground.lanes[orders.plan.place]].name,
            zones[ground.lanes[orders.plan.by_lane]].name, if (orders.step == .gather) "gathering" else "go",
        }),
        .march => |march| {
            if (march.leg.done) |*report| {
                std.debug.print("[drill] {d:.1} s: {s}:", .{ seconds, zones[ground.lanes[report.lane]].name });
                for (report.ticks[0..report.count], 0..) |ticks, bot| {
                    if (ticks) |taken| std.debug.print(" bot {d} arrived in {d:.1} s;", .{ bot, @as(f32, @floatFromInt(taken)) / limits.SIM_HZ }) else std.debug.print(" bot {d} NEVER ARRIVED;", .{bot});
                }
                std.debug.print("\n", .{});
            }
            std.debug.print("[drill] {d:.1} s: everyone to {s}\n", .{ seconds, zones[ground.lanes[march.leg.lane]].name });
        },
        .reshape => |*layout| logLayout(self, "tries", layout, seconds),
    }
}

/// Every part that is not as built.
fn logLayout(self: *const Frag, verb: []const u8, layout: *const geom.Layout, seconds: f32) void {
    const parts = self.dispatch.?.director.parts;
    assert(parts.len > 0);
    assert(parts.len <= layout.len);
    log.note("[map] {d:.1} s: {s}", .{ seconds, verb });
    for (parts, layout[0..parts.len]) |*part, state| if (state != 0) log.note(" {s}={s}", .{ part.name, part.states[state].name });
    var added: u32 = 0;
    for (layout[limits.MAX_MAP_PARTS..]) |state| added += state;
    if (added > 0) log.note(" +{d} added", .{added});
    log.note("{s}\n", .{if (std.meta.eql(layout.*, geom.AS_BUILT)) " the map as built" else ""});
}
