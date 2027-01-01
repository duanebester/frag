//! A level that is walked instead of defended. A trail is a chain of whole
//! fields, its stretches. Hunters cross one from the south gate to the north
//! gate, and the next is made up and put in its place while they step through.
//! That takes a few milliseconds, so there is no map to load, and each stretch
//! can depend on how the one before it went.
//!
//! This says what the stretches are and when to go on. `round.zig` does it.

const std = @import("std");
const assert = std.debug.assert;

const hog_field = @import("hog_field.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const orders = @import("orders.zig");
const plans = @import("plan.zig");

/// Deaths that all hunters together can afford, the last one included.
pub const LIVES: u8 = 3;

const Stretch = struct {
    site: plans.Site,
    land: plans.Land,
    hogs: u32,
    /// What the screen says at its start.
    words: []const u8,
};

const Trail = struct { level: u32, stretches: [LAST]Stretch };

/// The levels that are trails, in their order. Each mixes the same three fights
/// in another order, with no fewer hogs than the one before, and ends at the stand
/// like a level that is no trail. An ambush has four places beside the track, so
/// more hogs than a few there would never meet anybody.
const trails = [_]Trail{
    .{ .level = 1, .stretches = .{
        .{ .site = .ambush, .land = .farm, .hogs = 3, .words = "FOLLOW THE TRACK. SOMETHING IS IN THE WHEAT" },
        .{ .site = .yard, .land = .farm, .hogs = 6, .words = "THE HERD IS AT THE FARM. SAVE HALF OF IT FOR A LIFE" },
        .{ .site = .crossing, .land = .marsh, .hogs = 4, .words = "HOGS AT THE CREEK. GO QUIETLY" },
        .{ .site = .stand, .land = .farm, .hogs = 8, .words = "LAST STAND. SHOOT THEM ALL" },
    } },
    // Through the marsh, where the reeds hide the next ambush.
    .{ .level = 2, .stretches = .{
        .{ .site = .crossing, .land = .marsh, .hogs = 5, .words = "THROUGH THE MARSH. HOGS AT THE CREEKS" },
        .{ .site = .yard, .land = .farm, .hogs = 7, .words = "THE HERD IS AT THE FARM. SAVE HALF OF IT FOR A LIFE" },
        .{ .site = .ambush, .land = .marsh, .hogs = 4, .words = "SOMETHING IS IN THE REEDS" },
        .{ .site = .stand, .land = .farm, .hogs = 8, .words = "LAST STAND. SHOOT THEM ALL" },
    } },
    // From sunset into the night. The farm comes late, when a life is worth most.
    .{ .level = 3, .stretches = .{
        .{ .site = .ambush, .land = .farm, .hogs = 4, .words = "THE SUN IS GOING DOWN. THEY ARE IN THE WHEAT" },
        .{ .site = .crossing, .land = .marsh, .hogs = 6, .words = "HOGS ALL OVER THE MARSH" },
        .{ .site = .yard, .land = .farm, .hogs = 8, .words = "THEY RAID THE FARM BY NIGHT. SAVE HALF FOR A LIFE" },
        .{ .site = .stand, .land = .farm, .hogs = 8, .words = "LAST STAND IN THE DARK. SHOOT THEM ALL" },
    } },
    // The second day is all marsh. By morning the creeks lead to the camp.
    .{ .level = 5, .stretches = .{
        .{ .site = .crossing, .land = .marsh, .hogs = 6, .words = "A NEW DAY IN THE MARSH. HOGS AT THE CREEKS" },
        .{ .site = .ambush, .land = .marsh, .hogs = 5, .words = "KEEP TO THE TRACK. THEY ARE IN THE REEDS" },
        .{ .site = .yard, .land = .marsh, .hogs = 8, .words = "THE HERD IS AT THE CAMP. SAVE HALF OF IT FOR A LIFE" },
        .{ .site = .stand, .land = .marsh, .hogs = 8, .words = "LAST STAND. SHOOT THEM ALL" },
    } },
    // The camp comes early here, so its life has to last.
    .{ .level = 6, .stretches = .{
        .{ .site = .ambush, .land = .marsh, .hogs = 5, .words = "THEY LIE IN THE REEDS ON BOTH SIDES" },
        .{ .site = .yard, .land = .marsh, .hogs = 8, .words = "THE HERD IS AT THE CAMP. SAVE HALF OF IT FOR A LIFE" },
        .{ .site = .crossing, .land = .marsh, .hogs = 8, .words = "HOGS AT EVERY CREEK" },
        .{ .site = .stand, .land = .marsh, .hogs = 8, .words = "LAST STAND. SHOOT THEM ALL" },
    } },
    .{ .level = 7, .stretches = .{
        .{ .site = .crossing, .land = .marsh, .hogs = 8, .words = "THE SUN IS GOING DOWN. THE HERD IS AT THE CREEKS" },
        .{ .site = .ambush, .land = .marsh, .hogs = 6, .words = "SOMETHING IS IN THE REEDS AGAIN" },
        .{ .site = .yard, .land = .marsh, .hogs = 8, .words = "THEY RAID THE CAMP BY NIGHT. SAVE HALF FOR A LIFE" },
        .{ .site = .stand, .land = .marsh, .hogs = 8, .words = "LAST STAND IN THE DARK. SHOOT THEM ALL" },
    } },
    // The third day is all snow. No field holds more hogs than these have.
    .{ .level = 9, .stretches = .{
        .{ .site = .ambush, .land = .snow, .hogs = 6, .words = "A COLD MORNING. THEY LIE IN THE FROSTED GRASS" },
        .{ .site = .crossing, .land = .snow, .hogs = 8, .words = "THE HERD IS OUT IN THE SNOW" },
        .{ .site = .yard, .land = .snow, .hogs = 8, .words = "THE HERD IS AT THE CAMP. SAVE HALF OF IT FOR A LIFE" },
        .{ .site = .stand, .land = .snow, .hogs = 8, .words = "LAST STAND. SHOOT THEM ALL" },
    } },
    .{ .level = 10, .stretches = .{
        .{ .site = .crossing, .land = .snow, .hogs = 8, .words = "HOGS IN EVERY LANE" },
        .{ .site = .yard, .land = .snow, .hogs = 8, .words = "THE HERD IS AT THE CAMP. SAVE HALF OF IT FOR A LIFE" },
        .{ .site = .ambush, .land = .snow, .hogs = 6, .words = "THEY LIE IN THE GRASS ON BOTH SIDES" },
        .{ .site = .stand, .land = .snow, .hogs = 8, .words = "LAST STAND. SHOOT THEM ALL" },
    } },
    // The camp comes first, so whoever dies later gets no life back.
    .{ .level = 11, .stretches = .{
        .{ .site = .yard, .land = .snow, .hogs = 8, .words = "THEY RAID THE CAMP AT SUNSET. SAVE HALF FOR A LIFE" },
        .{ .site = .crossing, .land = .snow, .hogs = 8, .words = "IT GETS DARK, AND THE HERD IS OUT IN THE SNOW" },
        .{ .site = .ambush, .land = .snow, .hogs = 6, .words = "SOMETHING IS IN THE GRASS" },
        .{ .site = .stand, .land = .snow, .hogs = 8, .words = "LAST STAND IN THE DARK. SHOOT THEM ALL" },
    } },
};
/// The levels that are trails.
pub const levels: [trails.len]u32 = numbers: {
    var numbers: [trails.len]u32 = undefined;
    for (&numbers, trails) |*number, trail| number.* = trail.level;
    break :numbers numbers;
};
/// Stretches in each.
pub const LAST: u8 = 4;

comptime {
    // The news has three bits for it.
    assert(LAST < 8);
    for (trails, 0..) |trail, index| {
        assert(trail.level <= limits.HUNT_LEVELS);
        if (index > 0) assert(trail.level > trails[index - 1].level);
        assert(trail.stretches[LAST - 1].site == .stand);
        for (trail.stretches) |stretch| assert(stretch.hogs <= limits.MAX_HOGS);
    }
}

fn trailOn(level: u32) ?*const Trail {
    assert(level > 0);
    return for (&trails) |*trail| {
        if (trail.level == level) break trail;
    } else null;
}

/// As many goods as this still standing at the farm are worth a life.
pub const GOODS_FOR_LIFE: u32 = plans.GOODS / 2;
/// Whoever crosses a stretch this fast and unhurt has it too easy.
const FAST_TICKS: u32 = 30 * limits.SIM_HZ;
/// How far the number of hogs may move away from the usual.
const DRIVE_MIN: i32 = -1;
const DRIVE_MAX: i32 = 2;
/// This close to the hedge behind a gate somebody touches its door, or waits at
/// it.
const TOUCH_M: f32 = 1.6;
const WAIT_M: f32 = 8;
/// One who does not come holds the others up for no longer than this.
pub const PATIENCE_TICKS: u32 = 20 * limits.SIM_HZ;

/// How a stretch went for the hunters.
pub const Result = struct { deaths: u32, ticks: u32, unhurt: bool };

pub const Walk = struct {
    /// The level whose trail this is, or 0 without one.
    level: u32,
    /// Which stretch this is, from 1, or 0 on a level without a trail.
    stretch: u8,
    /// How many hunters those at the gate wait for.
    waiting: u3,
    /// How long somebody has been at the gate.
    queued: u32,
    /// The time that was left, and how often hunters had died, when it began.
    entered: u32,
    deaths: u32,
    /// Hogs more than usual on this stretch, or fewer.
    drive: i32,
    /// Whether its hogs are in their places.
    posted: bool,

    pub const none: Walk = .{ .level = 0, .stretch = 0, .waiting = 0, .queued = 0, .entered = 0, .deaths = 0, .drive = 0, .posted = true };
    /// The start of a level: the first stretch with all its time ahead, if it is
    /// a trail.
    pub fn onLevel(level: u32) Walk {
        assert(level > 0);
        if (trailOn(level) == null) return none;
        return .{ .level = level, .stretch = 1, .waiting = 0, .queued = 0, .entered = limits.HUNT_TIME_LIMIT_TICKS, .deaths = 0, .drive = 0, .posted = false };
    }

    pub fn walks(self: *const Walk) bool {
        assert(self.stretch <= LAST);
        return self.stretch > 0;
    }

    /// Whether there is a gate to reach. The last stretch is won like any
    /// other level.
    pub fn hasGate(self: *const Walk) bool {
        return self.walks() and self.stretch < LAST;
    }

    pub fn here(self: *const Walk) *const Stretch {
        assert(self.walks());
        assert(self.level > 0);
        // A newer host may have more trails, and then any words will do.
        const trail = trailOn(self.level) orelse &trails[trails.len - 1];
        return &trail.stretches[self.stretch - 1];
    }

    pub fn hogs(self: *const Walk) u32 {
        const usual: i32 = @intCast(self.here().hogs);
        return @intCast(std.math.clamp(usual + self.drive, 1, limits.MAX_HOGS));
    }

    /// Go on to the next stretch, with more hogs or fewer after how this one
    /// went.
    pub fn advance(self: *Walk, result: *const Result) void {
        assert(self.hasGate());
        assert(self.entered >= result.ticks);
        const step: i32 = if (result.deaths > 0) -1 else if (result.unhurt and result.ticks < FAST_TICKS) 1 else 0;
        self.* = .{
            .level = self.level,
            .stretch = self.stretch + 1,
            .waiting = 0,
            .queued = 0,
            .entered = self.entered - result.ticks,
            .deaths = self.deaths + result.deaths,
            .drive = std.math.clamp(self.drive + step, DRIVE_MIN, DRIVE_MAX),
            .posted = false,
        };
        assert(self.stretch <= LAST);
    }

    /// Whether the hunters go through the gate this tick. `living` holds where
    /// each of them is who is not dead.
    pub fn passes(self: *Walk, living: []const math.Vec3) bool {
        assert(self.hasGate());
        assert(living.len <= 1 + limits.MAX_HUNTERS);
        var near: u32 = 0;
        var touches = false;
        for (living) |place| {
            near += @intFromBool(isBy(place, WAIT_M, WAIT_M));
            touches = touches or isBy(place, hog_field.GATE.half + 0.4, TOUCH_M);
        }
        self.queued = if (touches or (self.queued > 0 and near > 0)) self.queued + 1 else 0;
        self.waiting = if (self.queued > 0) @intCast(@min(living.len - near, std.math.maxInt(u3))) else 0;
        return self.queued > 0 and (self.waiting == 0 or self.queued >= PATIENCE_TICKS);
    }
};

/// Whether `place` is within `aside` and `short` metres of the north gate.
fn isBy(place: math.Vec3, aside: f32, short: f32) bool {
    assert(place.isFinite());
    assert(short > 0);
    return @abs(place.x() - hog_field.GATE.x) < aside and place.y() > hog_field.GATE.y - short;
}

/// What the herd does on this kind of field, or null where it decides itself.
/// On foot a hunter meets hogs one place after another, and a herd that hid or
/// gathered out of sight would leave most of a trail empty.
pub fn orderAt(site: plans.Site) ?orders.Order {
    return switch (site) {
        .stand => null,
        .ambush, .crossing => .{ .kind = .forage, .side = .both },
        .yard => .{ .kind = .raid, .side = .both },
    };
}

const testing = std.testing;

fn at(x: f32, y: f32) math.Vec3 {
    return math.Vec3.init(hog_field.GATE.x + x, hog_field.GATE.y + y, 1);
}

test "hunt trail: the gate opens when all who live are at it, or after a while without the last" {
    var walk = Walk.onLevel(1);
    // Near it, but nobody has touched it.
    try testing.expect(!walk.passes(&.{at(0, -5)}));
    try testing.expect(!walk.passes(&.{at(4, -0.5)}));
    try testing.expect(walk.passes(&.{at(1, -0.5)}));

    walk = .onLevel(1);
    const apart = [_]math.Vec3{ at(0, -0.5), at(5, -6), at(0, -60) };
    try testing.expect(!walk.passes(&apart));
    try testing.expectEqual(1, walk.waiting);
    try testing.expect(walk.passes(&.{ at(0, -0.5), at(5, -6), at(-6, -7) }));

    walk = .onLevel(1);
    var ticks: u32 = 0;
    while (!walk.passes(&apart)) ticks += 1;
    try testing.expectEqual(PATIENCE_TICKS - 1, ticks);

    // Whoever turns back has changed their mind.
    walk = .onLevel(1);
    _ = walk.passes(&apart);
    try testing.expect(!walk.passes(&.{ at(0, -30), at(0, -40), at(0, -60) }));
    try testing.expectEqual(0, walk.waiting);
}

test "hunt trail: no boss or zombies are on a trail, and none has fewer hogs than the one before" {
    var before: u32 = 0;
    for (1..limits.ZOMBIE_LEVEL + 1) |level| {
        var walk = Walk.onLevel(@intCast(level));
        try testing.expectEqual(level < 12 and level % 4 != 0, walk.walks());
        if (!walk.walks()) continue;
        var hogs = walk.hogs();
        while (walk.hasGate()) {
            walk.advance(&.{ .deaths = 0, .ticks = FAST_TICKS, .unhurt = true });
            hogs += walk.hogs();
        }
        try testing.expect(hogs >= before);
        before = hogs;
    }
}

test "hunt trail: a stretch has fewer hogs after a death and more after an easy one, within limits" {
    const Case = struct { result: Result, hogs: u32 };
    for ([_]Case{
        .{ .result = .{ .deaths = 0, .ticks = FAST_TICKS, .unhurt = true }, .hogs = 6 },
        .{ .result = .{ .deaths = 0, .ticks = FAST_TICKS - 1, .unhurt = true }, .hogs = 7 },
        .{ .result = .{ .deaths = 0, .ticks = FAST_TICKS - 1, .unhurt = false }, .hogs = 6 },
        .{ .result = .{ .deaths = 2, .ticks = 1, .unhurt = true }, .hogs = 5 },
    }) |case| {
        var walk = Walk.onLevel(1);
        walk.advance(&case.result);
        try testing.expectEqual(2, walk.stretch);
        try testing.expectEqual(case.hogs, walk.hogs());
        try testing.expectEqual(case.result.deaths, walk.deaths);
        try testing.expectEqual(limits.HUNT_TIME_LIMIT_TICKS - case.result.ticks, walk.entered);
    }
    var walk = Walk.onLevel(1);
    while (walk.hasGate()) walk.advance(&.{ .deaths = 0, .ticks = 1, .unhurt = true });
    try testing.expectEqual(limits.MAX_HOGS, walk.hogs());
}
