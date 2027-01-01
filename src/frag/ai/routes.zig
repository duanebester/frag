//! Where a player can go on a map, found by trying it.
//!
//! `explore` starts at every spawn and floods outward: from each place it
//! has reached it walks and jumps in eight directions with the real
//! movement code (`pawn.update`), and records where each move comes to
//! rest. The result is a graph of places and moves. It answers three
//! questions about a map nobody has annotated:
//!
//!   * Is it sound? `Report` counts ways off the map (unless the map is
//!     meant to be fallen off, `death_below`), spawns cut off from each
//!     other, places with no way back, and zones nobody can enter.
//!   * How does a bot get from here to there? `Walker` follows the graph.
//!   * How much of it did a match cover? Places are stable indices, so a
//!     caller can mark the ones players stood on.
//!
//! A place is a 0.5 m cell holding the exact spot a move ended. Landing
//! counts as stopping there: a player can let go of the keys in the air.
//! That is slightly generous, which is the right side to err on when
//! looking for escapes.

const std = @import("std");
const assert = std.debug.assert;

const accel = @import("../../core/bvh.zig");
const geom = @import("../../geom/comptime.zig");
const input_state = @import("../../game/input_state.zig");
const limits = @import("../../limits.zig");
const math = @import("../../core/math.zig");
const pawn = @import("../../game/player.zig");
const random = @import("../../core/rng.zig");

const CELL_M: f32 = 0.5;
const HEADINGS: u32 = 8;
/// Edges 0-7 walk along a heading, 8-15 jump along it.
const MOVES: u32 = HEADINGS * 2;
const DT: f32 = 1.0 / @as(f32, @floatFromInt(limits.SIM_HZ));
/// A walk that has not left its cell by now is blocked. Crossing a cell's
/// diagonal from a standstill takes about 22 ticks.
const WALK_TICKS_MAX: u32 = 32;
/// Long enough to land from any drop on a map; a longer fall is an escape.
const MOVE_TICKS_MAX: u32 = limits.SIM_HZ * 8;
const RUN_SPEED_M_S: f32 = 6.0;
const NONE: u32 = std.math.maxInt(u32);
const TABLE_SIZE: u32 = limits.MAX_ROUTE_PLACES * 2;

comptime {
    assert(std.math.isPowerOfTwo(TABLE_SIZE));
    assert(MOVE_TICKS_MAX <= std.math.maxInt(u16));
}

pub const ExploreError = error{ TooManyPlaces, Cancelled };

/// One way off the map: the place it starts from and where it went out.
pub const Escape = struct { from: math.Vec3, out: math.Vec3 };

pub const Report = struct {
    escapes: u32,
    first_escape: ?Escape,
    /// Spawns inside geometry, or that cannot reach every other spawn.
    sealed_spawns: u32,
    /// Places with no way back to a spawn, such as a pit.
    traps: u32,
    first_trap: ?math.Vec3,
    /// Bit i is set when a player can stand in the map's zone i.
    zones_reached: u64,

    pub fn sound(self: *const Report, map: *const geom.BakedMap) bool {
        assert(map.zones.len <= limits.MAX_MAP_ZONES);
        assert(self.escapes == 0 or self.first_escape != null);
        return self.escapes == 0 and self.sealed_spawns == 0 and self.traps == 0 and
            self.zones_reached == allZones(map);
    }
};

const Landing = struct { position: math.Vec3, ticks: u16, end: enum { nowhere, landed, fell, escaped } };
/// Places explored between two merges.
const BATCH_PLACES: u32 = 512;

/// About 7 MiB, so always heap-allocated.
pub const Routes = struct {
    count: u32,
    positions: [limits.MAX_ROUTE_PLACES]math.Vec3,
    /// Place each move ends at, or `NONE` when it goes nowhere new.
    targets: [limits.MAX_ROUTE_PLACES][MOVES]u32,
    ticks: [limits.MAX_ROUTE_PLACES][MOVES]u16,
    /// Open-addressed cell -> place table, so map size costs nothing.
    table: [TABLE_SIZE]u32,
    spawn_places: [limits.MAX_MAP_SPAWNS]u32,
    /// Working memory for the checks after exploring.
    marks: [limits.MAX_ROUTE_PLACES]bool,
    scratch: [limits.MAX_ROUTE_PLACES]u32,
    landings: [BATCH_PLACES][MOVES]Landing,
    origin: math.Vec3,
    /// Whether a bot in the air without a route steers for a floor: on a map
    /// with lifts or with an edge to fall off.
    seeks_floor: bool,
    /// Whether a fall kills here (`bake.MapDesc.death_below`).
    deadly: bool,
    report: Report,
};

/// Mask with a bit for each of the map's zones.
pub fn allZones(map: *const geom.BakedMap) u64 {
    assert(map.zones.len <= limits.MAX_MAP_ZONES);
    if (map.zones.len == 64) return std.math.maxInt(u64);
    return (@as(u64, 1) << @intCast(map.zones.len)) - 1;
}

/// Mask of the zones holding a player whose capsule centre is `position`.
pub fn zonesAt(map: *const geom.BakedMap, position: math.Vec3) u64 {
    assert(position.isFinite());
    assert(map.zones.len <= limits.MAX_MAP_ZONES);
    var mask: u64 = 0;
    for (map.zones, 0..) |zone, index| {
        if (contains(zone.bounds_min, zone.bounds_max, position)) mask |= @as(u64, 1) << @intCast(index);
    }
    return mask;
}

/// Whether a player's centre is over the map and above its lowest floor. On
/// a map that people can fall off, the open air beside it counts as well,
/// down to where they die.
pub fn insideMap(map: *const geom.BakedMap, position: math.Vec3) bool {
    assert(position.isFinite());
    assert(map.bounds_min.z() <= map.bounds_max.z());
    if (map.death_below) |height| return position.z() >= height;
    if (position.x() < map.bounds_min.x() or position.x() > map.bounds_max.x()) return false;
    if (position.y() < map.bounds_min.y() or position.y() > map.bounds_max.y()) return false;
    return position.z() >= map.bounds_min.z();
}

pub fn contains(low: math.Vec3, high: math.Vec3, point: math.Vec3) bool {
    assert(low.x() <= high.x());
    assert(low.z() <= high.z());
    if (point.x() < low.x() or point.x() > high.x()) return false;
    if (point.y() < low.y() or point.y() > high.y()) return false;
    return point.z() >= low.z() and point.z() <= high.z();
}

// =============================================================================
// Exploring
// =============================================================================

pub const ExploreOptions = struct {
    /// Threads to share the work, this one included. One starts none.
    workers: u32 = limits.EXPLORE_WORKERS,
    /// Where people may already be when a map changes shape. The report
    /// covers them, so a pocket that closes around someone is a trap even
    /// though no spawn leads there. They are not kept as places.
    crowd: []const math.Vec3 = &.{},
    /// Gives up within a fraction of a second once this is set.
    cancelled: ?*const std.atomic.Value(bool) = null,
};

pub noinline fn explore(self: *Routes, map: *const geom.BakedMap, bvh: *const accel.Bvh, options: ExploreOptions) ExploreError!void {
    assert(map.spawns.len > 0);
    assert(bvh.tri_count > 0);
    assert(options.workers > 0);
    assert(options.workers <= limits.EXPLORE_WORKERS);
    self.count = 0;
    self.origin = map.bounds_min;
    self.deadly = map.death_below != null;
    self.seeks_floor = map.updrafts.len > 0 or map.death_below != null;
    assert(bvh.updrafts.len == map.updrafts.len);
    @memset(&self.table, NONE);
    self.report = .{ .escapes = 0, .first_escape = null, .sealed_spawns = 0, .traps = 0, .first_trap = null, .zones_reached = 0 };

    var blocked_spawns: u32 = 0;
    for (map.spawns, 0..) |spawn, index| {
        var player: pawn.Player = undefined;
        pawn.initInPlace(&player, spawn, 0);
        const start = player.position;
        for (0..limits.SIM_HZ / 2) |_| pawn.update(&player, &input_state.zero_command, DT, bvh);
        // A spawn inside geometry gets pushed out of it, or falls.
        if (player.position.sub(start).length() > 0.05) blocked_spawns += 1;
        self.spawn_places[index] = try place(self, map, player.position);
    }

    try flood(self, map, bvh, 0, &options);
    const reached = self.count;
    const zones = self.report.zones_reached;
    for (options.crowd) |position| try admit(self, map, bvh, position);
    try flood(self, map, bvh, reached, &options);
    self.report.sealed_spawns = blocked_spawns + countSealed(self, @intCast(map.spawns.len));
    countTraps(self, @intCast(map.spawns.len));
    forget(self, reached);
    self.report.zones_reached = zones;
}

/// Explore from place `first` on until nothing new turns up.
fn flood(self: *Routes, map: *const geom.BakedMap, bvh: *const accel.Bvh, first: u32, options: *const ExploreOptions) ExploreError!void {
    assert(first <= self.count);
    var next = first;
    // Every round takes at least one place, and `place` caps those.
    for (0..limits.MAX_ROUTE_PLACES + 1) |_| {
        const batch = @min(self.count - next, BATCH_PLACES);
        if (batch == 0) break;
        if (options.cancelled) |cancelled| if (cancelled.load(.acquire)) return error.Cancelled;
        try exploreBatch(self, map, bvh, .{ .first = next, .count = batch, .workers = options.workers });
        next += batch;
    }
    assert(next == self.count);
}

/// Add where someone at `position` comes to rest, unless it is known.
fn admit(self: *Routes, map: *const geom.BakedMap, bvh: *const accel.Bvh, position: math.Vec3) ExploreError!void {
    assert(position.isFinite());
    assert(self.count > 0);
    if (placeAt(self, position) != null) return;
    var player: pawn.Player = undefined;
    pawn.initInPlace(&player, position, 0);
    player.position = position;
    for (0..MOVE_TICKS_MAX) |_| {
        const before = player.position;
        pawn.update(&player, &input_state.zero_command, DT, bvh);
        // Inside something solid now. Nobody can be there: whatever moved in
        // has pushed them out, or is waiting for them to leave. Nobody falls
        // far enough on a map to get this fast.
        const pushed = player.position.sub(before);
        if (@abs(pushed.x()) > 0.05 or @abs(pushed.y()) > 0.05 or @abs(pushed.z()) > 0.2) return;
        if (!insideMap(map, player.position)) {
            if (map.death_below != null) return;
            if (self.report.first_escape == null) self.report.first_escape = .{ .from = position, .out = player.position };
            self.report.escapes += 1;
            return;
        }
        if (player.on_ground) break;
    } else return;
    _ = try place(self, map, player.position);
}

/// Drop every place from `count` on. They were added last, so nothing kept
/// leads to them and no earlier place was filed behind them.
fn forget(self: *Routes, count: u32) void {
    assert(count > 0);
    assert(count <= self.count);
    for (&self.table) |*slot| if (slot.* != NONE and slot.* >= count) {
        slot.* = NONE;
    };
    self.count = count;
}

/// Threads try the moves of a batch of places. Which thread tries a move
/// changes nothing, because a move depends only on where it starts.
const Scouts = struct {
    routes: *Routes,
    map: *const geom.BakedMap,
    bvh: *const accel.Bvh,
    first: u32,
    count: u32,
    next: std.atomic.Value(u32) = .init(0),

    fn run(self: *Scouts) void {
        assert(self.count > 0);
        assert(self.count <= BATCH_PLACES);
        for (0..self.count) |_| {
            const index = self.next.fetchAdd(1, .monotonic);
            if (index >= self.count) return;
            for (&self.routes.landings[index], 0..) |*landing, move| {
                const start = self.routes.positions[self.first + index];
                landing.* = tryMove(self.map, self.bvh, self.routes.origin, start, .{ .move = @intCast(move) });
                if (self.map.death_below == null or landing.end != .landed or move < HEADINGS) continue;
                // Bots do not always get their run-up, and take off anywhere
                // within reach of the spot. Where a jump that falls short
                // kills, only one with room to spare will do.
                const yaw = headingYaw(@intCast(move % HEADINGS));
                const early = start.sub(math.Vec3.init(@cos(yaw), @sin(yaw), 0).scale(ARRIVE_RADIUS_M));
                const slow = tryMove(self.map, self.bvh, self.routes.origin, early, .{ .move = @intCast(move), .speed_m_s = TURNING_SPEED_M_S });
                if (slow.end == .fell) landing.end = .nowhere;
            }
        }
    }
};

/// Try every move from `count` places, then record where they end in
/// order, so the graph is the same as if one thread had done it all.
fn exploreBatch(self: *Routes, map: *const geom.BakedMap, bvh: *const accel.Bvh, batch: struct { first: u32, count: u32, workers: u32 }) ExploreError!void {
    const first = batch.first;
    const count = batch.count;
    assert(first + count <= self.count);
    assert(batch.workers <= limits.EXPLORE_WORKERS);
    var scouts: Scouts = .{ .routes = self, .map = map, .bvh = bvh, .first = first, .count = count };
    {
        var threads: [limits.EXPLORE_WORKERS - 1]std.Thread = undefined;
        var started: u32 = 0;
        defer for (threads[0..started]) |thread| thread.join();
        // Fewer threads only take longer, so failing to start one is fine.
        if (count > 1) for (threads[0 .. batch.workers - 1]) |*thread| {
            thread.* = std.Thread.spawn(.{}, Scouts.run, .{&scouts}) catch break;
            started += 1;
        };
        scouts.run();
    }
    for (self.landings[0..count], first..) |*landings, from| for (landings, 0..) |*landing, move| {
        self.targets[from][move] = NONE;
        self.ticks[from][move] = 0;
        switch (landing.end) {
            // Nobody goes that way, so it is no move at all.
            .nowhere, .fell => {},
            .escaped => {
                if (self.report.first_escape == null) self.report.first_escape = .{ .from = self.positions[from], .out = landing.position };
                self.report.escapes += 1;
            },
            .landed => {
                self.targets[from][move] = try place(self, map, landing.position);
                self.ticks[from][move] = landing.ticks;
            },
        }
    };
    assert(self.count >= first + count);
}

/// A move, and how fast a jump sets out.
const Attempt = struct { move: u32, speed_m_s: f32 = RUN_SPEED_M_S };

/// How fast somebody may be who has just turned toward the jump.
const TURNING_SPEED_M_S: f32 = RUN_SPEED_M_S * 0.5;
/// Steering in the air makes up for this much.
const SIDEWAYS_MAX_M_S: f32 = 1;

/// Run one move from `start` and say where it ends.
fn tryMove(map: *const geom.BakedMap, bvh: *const accel.Bvh, origin: math.Vec3, start: math.Vec3, attempt: Attempt) Landing {
    const move = attempt.move;
    assert(start.isFinite());
    assert(move < MOVES);
    const nowhere: Landing = .{ .position = start, .ticks = 0, .end = .nowhere };
    const jumping = move >= HEADINGS;
    var player: pawn.Player = undefined;
    pawn.initInPlace(&player, start, headingYaw(move % HEADINGS));
    player.position = start;
    // Jumps start at a run, which takes only 0.3 m to reach.
    if (jumping) player.velocity = pawn.lookDirection(&player).scale(attempt.speed_m_s);
    var command = input_state.zero_command;
    command.move_forward = 1;
    command.jump = if (jumping) 1 else 0;

    var tick: u32 = 1;
    while (tick <= MOVE_TICKS_MAX) : (tick += 1) {
        pawn.update(&player, &command, DT, bvh);
        command.jump = 0;
        if (!insideMap(map, player.position)) return .{ .position = player.position, .ticks = 0, .end = if (map.death_below == null) .escaped else .fell };
        if (!player.on_ground) continue;
        if (cellKey(origin, player.position) != cellKey(origin, start)) {
            if (map.death_below != null and !overFloor(bvh, player.position)) return nowhere;
            return .{ .position = player.position, .ticks = @intCast(tick), .end = .landed };
        }
        if (jumping or tick >= WALK_TICKS_MAX) return nowhere;
    }
    // Never landed: wedged against geometry, not lost, since every tick
    // was inside the map.
    return nowhere;
}

/// Whether there is a floor right under the middle of someone who stands at
/// `position`. A body can balance on an edge by the last of its radius. Where
/// a slip kills, that is no place to send a bot along.
fn overFloor(bvh: *const accel.Bvh, position: math.Vec3) bool {
    assert(position.isFinite());
    // On the steepest ramp the floor is a little below the feet.
    const reach = pawn.PLAYER_HEIGHT * 0.5 + pawn.PLAYER_RADIUS;
    comptime assert(reach < pawn.PLAYER_HEIGHT);
    return accel.traceRay(bvh, math.Ray.init(position, math.Vec3.z_axis.neg()), reach).hit;
}

/// The place for `position`'s cell, added if this is the first visit.
fn place(self: *Routes, map: *const geom.BakedMap, position: math.Vec3) ExploreError!u32 {
    assert(position.isFinite());
    assert(self.count <= limits.MAX_ROUTE_PLACES);
    const slot = tableSlot(self, cellKey(self.origin, position));
    if (self.table[slot] != NONE) return self.table[slot];
    if (self.count == limits.MAX_ROUTE_PLACES) return error.TooManyPlaces;
    const index = self.count;
    self.positions[index] = position;
    self.table[slot] = index;
    self.count += 1;
    self.report.zones_reached |= zonesAt(map, position);
    return index;
}

fn cellKey(origin: math.Vec3, position: math.Vec3) u64 {
    assert(position.isFinite());
    // Half a cell of lift keeps feet resting on a floor, a skin's width
    // above it, off a cell boundary.
    const feet = position.z() - pawn.PLAYER_HEIGHT * 0.5 - origin.z() + CELL_M * 0.5;
    const key = cellIndex(position.x() - origin.x()) |
        (cellIndex(position.y() - origin.y()) << 20) |
        (cellIndex(feet) << 40);
    assert(key >> 60 == 0);
    return key;
}

/// Offset so a position just outside the map still has a cell.
fn cellIndex(offset_m: f32) u64 {
    const index: i64 = @intFromFloat(@floor(offset_m / CELL_M));
    assert(index >= -1024);
    assert(index < (1 << 20) - 1024);
    return @intCast(index + 1024);
}

/// Slot holding `key`'s place, or the empty slot where it belongs.
fn tableSlot(self: *const Routes, key: u64) u32 {
    // At most half full, so probing always finds a hole.
    assert(self.count <= TABLE_SIZE / 2);
    var state = key;
    var slot: u32 = @truncate(random.splitMix64(&state) & (TABLE_SIZE - 1));
    for (0..TABLE_SIZE) |_| {
        const found = self.table[slot];
        if (found == NONE) return slot;
        if (cellKey(self.origin, self.positions[found]) == key) return slot;
        slot = (slot + 1) & (TABLE_SIZE - 1);
    }
    unreachable;
}

fn headingYaw(heading: u32) f32 {
    assert(heading < HEADINGS);
    const yaw = @as(f32, @floatFromInt(heading)) * (2 * std.math.pi / @as(f32, HEADINGS));
    return if (yaw > std.math.pi) yaw - 2 * std.math.pi else yaw;
}

/// Spawns that cannot walk to every other spawn.
fn countSealed(self: *Routes, spawn_count: u32) u32 {
    assert(spawn_count > 0);
    assert(spawn_count <= limits.MAX_MAP_SPAWNS);
    var sealed: u32 = 0;
    for (self.spawn_places[0..spawn_count]) |origin| {
        @memset(self.marks[0..self.count], false);
        // `scratch` is a queue: each place enters it once, when marked.
        self.scratch[0] = origin;
        self.marks[origin] = true;
        var head: u32 = 0;
        var tail: u32 = 1;
        while (head < tail) : (head += 1) {
            for (self.targets[self.scratch[head]]) |target| {
                if (target == NONE or self.marks[target]) continue;
                self.marks[target] = true;
                self.scratch[tail] = target;
                tail += 1;
            }
        }
        for (self.spawn_places[0..spawn_count]) |other| {
            if (self.marks[other]) continue;
            sealed += 1;
            break;
        }
    }
    return sealed;
}

/// Mark every place that can get back to a spawn; the rest are traps.
fn countTraps(self: *Routes, spawn_count: u32) void {
    assert(self.count > 0);
    assert(spawn_count > 0);
    @memset(self.marks[0..self.count], false);
    for (self.spawn_places[0..spawn_count]) |origin| self.marks[origin] = true;
    // Each pass marks at least one more place or is the last.
    for (0..self.count) |_| {
        var changed = false;
        var index = self.count;
        while (index > 0) {
            index -= 1;
            if (self.marks[index]) continue;
            for (self.targets[index]) |target| {
                if (target == NONE or !self.marks[target]) continue;
                self.marks[index] = true;
                changed = true;
                break;
            }
        }
        if (!changed) break;
    }
    for (self.marks[0..self.count], 0..) |returns, index| {
        if (returns) continue;
        if (self.report.first_trap == null) self.report.first_trap = self.positions[index];
        self.report.traps += 1;
    }
}

/// The place whose cell holds `position`, if the explorer reached it.
pub fn placeAt(self: *const Routes, position: math.Vec3) ?u32 {
    assert(position.isFinite());
    assert(self.count > 0);
    const found = self.table[tableSlot(self, cellKey(self.origin, position))];
    return if (found == NONE) null else found;
}

/// The closest place to `position`. A full scan, for a player who
/// stopped in a cell the explorer never rested in.
pub fn nearestPlace(self: *const Routes, position: math.Vec3) u32 {
    assert(position.isFinite());
    assert(self.count > 0);
    var best: u32 = 0;
    var best_distance = std.math.inf(f32);
    for (self.positions[0..self.count], 0..) |candidate, index| {
        const distance = candidate.sub(position).lengthSquared();
        if (distance >= best_distance) continue;
        best_distance = distance;
        best = @intCast(index);
    }
    return best;
}

/// A random place inside zone `zone`, or anywhere when it is null.
pub fn pickPlace(self: *const Routes, map: *const geom.BakedMap, zone: ?u32, rng: *random.Rng) ?u32 {
    assert(self.count > 0);
    const wanted = zone orelse return random.next_u32_below(rng, self.count);
    assert(wanted < map.zones.len);
    const area = map.zones[wanted];
    var chosen: ?u32 = null;
    var seen: u32 = 0;
    for (self.positions[0..self.count], 0..) |position, index| {
        if (!contains(area.bounds_min, area.bounds_max, position)) continue;
        // Reservoir sampling: every place in the zone is equally likely.
        seen += 1;
        if (random.next_u32_below(rng, seen) == 0) chosen = @intCast(index);
    }
    return chosen;
}

// =============================================================================
// Following a route
// =============================================================================

/// Extra cost of a jump. Zero makes a route hop wherever that is as
/// quick; the other value jumps only where walking is much longer.
const JUMP_COST_TICKS = [_]u32{ 0, 96 };
/// Cost of a move this walker already failed, so it tries another way.
const FAILED_COST_TICKS: u32 = 10_000;
const FAILED_MOVES_MAX: u32 = 16;
const ROUTE_STEPS_MAX: u32 = 1024;
/// More than any single move can cost. A power of two keeps `%` cheap.
const COST_SPAN: u32 = 1 << 14;
comptime {
    assert(MOVE_TICKS_MAX + JUMP_COST_TICKS[1] + FAILED_COST_TICKS < COST_SPAN);
}
const ARRIVE_RADIUS_M: f32 = 0.3;
const ARRIVE_HEIGHT_M: f32 = 0.6;
/// How late a step may run before the walker looks for another route.
const STEP_GRACE_TICKS: u32 = limits.SIM_HZ / 2;
/// Longest straight run checked at once. It bounds the work per tick, and a
/// longer one is found as the walker comes closer.
const STRAIGHT_MAX_M: f32 = 14;
/// Half a cell, so a straight run is checked in every cell it crosses.
const SAMPLE_M: f32 = CELL_M * 0.5;
/// Floor needed on either side of a straight run, since a walker drifts a
/// little and would slip off the edge of a ramp.
const MARGIN_M: f32 = 0.3;
/// More than a ramp rises between two samples, and less than a ledge worth
/// walking round.
const SAMPLE_RISE_MAX_M: f32 = 0.32;

/// Working memory for one route search. Shared by every walker in a
/// match; too large for the stack.
pub const Planner = struct {
    visits: [limits.MAX_ROUTE_PLACES]Visit,
    /// Waiting places in lists by rank, so the best is always at hand.
    /// Waiting ranks span less than `COST_SPAN`, which lets the lists wrap.
    first: [COST_SPAN]u32,
    /// How many places one call may settle before it has to be continued.
    places_max: u32,
    /// Whose search is unfinished, for what, and on which map.
    owner: ?*const Walker,
    goal: ?u32,
    routes: *const Routes,
    start: u32,
    /// How far it is: the rank being settled, and how many places wait.
    rank: u32,
    waiting: u32,

    /// What a search knows of one place. Kept together, since a search
    /// jumps around the map and every place it looks at is a cache miss.
    const Visit = struct {
        /// Ticks to get here, or `NONE` before anything leads here.
        cost: u32 = NONE,
        /// `cost` and what is left to the goal at best.
        rank: u32 = 0,
        parent: u32 = NONE,
        after: u32 = NONE,
        before: u32 = NONE,
        parent_move: u8 = 0,
        settled: bool = false,
    };

    /// Walkers that take turns between ticks may only share a planner whose
    /// searches finish at once: `places_max` of `limits.MAX_ROUTE_PLACES`.
    pub fn initInPlace(self: *Planner, places_max: u32) void {
        assert(places_max > 0);
        assert(places_max <= limits.MAX_ROUTE_PLACES);
        self.places_max = places_max;
        self.owner = null;
    }

    /// Whether `walker` left off in the middle of just this search.
    fn resumes(self: *const Planner, walker: *const Walker, routes: *const Routes, goal: ?u32) bool {
        assert(self.places_max > 0);
        if (self.owner != walker or !walker.searching) return false;
        assert(self.start < self.routes.count);
        return self.routes == routes and std.meta.eql(self.goal, goal);
    }

    fn insert(self: *Planner, index: u32) void {
        const visit = &self.visits[index];
        assert(visit.cost != NONE);
        assert(!visit.settled);
        const list = &self.first[visit.rank % COST_SPAN];
        assert(list.* != index);
        visit.after = list.*;
        visit.before = NONE;
        if (list.* != NONE) self.visits[list.*].before = index;
        list.* = index;
    }

    fn remove(self: *Planner, index: u32) void {
        const visit = &self.visits[index];
        const list = &self.first[visit.rank % COST_SPAN];
        assert(list.* != NONE);
        assert(visit.before != NONE or list.* == index);
        if (visit.before == NONE) list.* = visit.after else self.visits[visit.before].after = visit.after;
        if (visit.after != NONE) self.visits[visit.after].before = visit.before;
    }
};

const Step = struct { place: u32, from: u32, move: u8 };

pub const Walker = struct {
    goal: ?u32,
    steps: [ROUTE_STEPS_MAX]Step,
    step_count: u32,
    step_index: u32,
    /// Ticks spent on the current step, and how many it should take.
    step_ticks: u32,
    step_budget: u32,
    /// Heads straight for a later step where the floor allows it. Off after
    /// a straight run got stuck, until the next goal.
    straight: bool,
    jumped: bool,
    jump_cost: u32,
    /// The last moves that failed on the way to this goal.
    failed: [FAILED_MOVES_MAX]Step,
    failed_total: u32,
    /// Had to plan and got no planner, or not for long enough.
    waiting: bool,
    /// A planner may still hold a search that is of use.
    searching: bool,

    pub fn initInPlace(self: *Walker) void {
        self.goal = null;
        self.step_count = 0;
        self.step_index = 0;
        self.step_ticks = 0;
        self.step_budget = 0;
        self.straight = true;
        self.jumped = false;
        self.jump_cost = 0;
        self.failed_total = 0;
        self.waiting = false;
        self.searching = false;
        assert(self.goal == null);
    }

    pub fn setGoal(self: *Walker, goal: u32, rng: *random.Rng) void {
        assert(goal < limits.MAX_ROUTE_PLACES);
        self.goal = goal;
        self.step_count = 0;
        self.step_index = 0;
        self.failed_total = 0;
        self.straight = true;
        self.searching = false;
        self.jump_cost = JUMP_COST_TICKS[random.next_u32_below(rng, JUMP_COST_TICKS.len)];
        assert(self.step_index == self.step_count);
    }
};

/// Where to push this tick, in world space, and whether to jump.
/// `arrived` means the walker stands at its goal and holds still.
pub const Steer = struct { x: f32, y: f32, jump: bool, arrived: bool };
const HOLD: Steer = .{ .x = 0, .y = 0, .jump = false, .arrived = false };

/// Follow the route to `walker.goal`, planning one when there is none. A
/// search is the most work a bot ever does in a tick, so a caller with many
/// walkers passes a planner to one at a time. The others wait.
pub fn steer(walker: *Walker, planner: ?*Planner, self: *const Routes, player: *const pawn.Player) Steer {
    assert(player.position.isFinite());
    const goal = walker.goal orelse return HOLD;
    assert(goal < self.count);
    if (walker.step_index < walker.step_count) {
        const step = walker.steps[walker.step_index];
        const late = walker.step_ticks > walker.step_budget + STEP_GRACE_TICKS;
        // Too late on a step, or respawned elsewhere: this route is over.
        if (late) {
            const cut = walker.step_budget != self.ticks[step.from][step.move];
            // The move itself was never tried, only the short way to it.
            if (cut) {
                walker.straight = false;
            } else {
                // The oldest makes room, or a walker with a full memory would
                // plan the move that just failed again, for good.
                walker.failed[walker.failed_total % FAILED_MOVES_MAX] = step;
                walker.failed_total += 1;
            }
            walker.step_count = 0;
            walker.step_index = 0;
        } else if (player.on_ground and near(player.position, self.positions[step.place])) {
            nextStep(walker, self);
        }
    }
    if (walker.step_index >= walker.step_count) {
        if (!player.on_ground) {
            // Routes start on the floor. Someone squeezed against a wall may
            // touch it only now and then, so a turn it cannot use is kept.
            if (planner != null) walker.waiting = true;
            return if (self.seeks_floor) seekFloor(self, player) else HOLD;
        }
        if (near(player.position, self.positions[goal])) return .{ .x = 0, .y = 0, .jump = false, .arrived = true };
        const memory = planner orelse {
            walker.waiting = true;
            return HOLD;
        };
        plan(walker, memory, self, player.position, goal);
        if (walker.step_count == 0) return HOLD;
    }
    if (walker.straight and player.on_ground) straighten(walker, self, player.position);
    return follow(walker, self, player);
}

/// Push a bot in the air without a route toward the nearest place to stand.
/// Holding still would leave one knocked about in a lift bobbing there, and
/// one knocked over an edge falling to its death.
fn seekFloor(self: *const Routes, player: *const pawn.Player) Steer {
    assert(self.seeks_floor);
    assert(!player.on_ground);
    const target = self.positions[nearestPlace(self, player.position)];
    const x = target.x() - player.position.x();
    const y = target.y() - player.position.y();
    const distance = @sqrt(x * x + y * y);
    if (distance < 0.05) return HOLD;
    return .{ .x = x / distance, .y = y / distance, .jump = false, .arrived = false };
}

/// Turn a world-space push into the movement keys, for the way the player
/// will face once this tick's mouse movement has been applied.
pub fn steerCommand(command: *input_state.FrameCommand, me: *const pawn.Player, push: Steer) void {
    assert(std.math.isFinite(push.x));
    assert(std.math.isFinite(push.y));
    var yaw = me.yaw;
    var pitch = me.pitch;
    pawn.integrateLook(&yaw, &pitch, command.mouse_delta_x, command.mouse_delta_y);
    const cos_yaw = std.math.cos(yaw);
    const sin_yaw = std.math.sin(yaw);
    command.move_forward = std.math.clamp(push.x * cos_yaw + push.y * sin_yaw, -1, 1);
    command.move_right = std.math.clamp(push.x * sin_yaw - push.y * cos_yaw, -1, 1);
    command.jump = if (push.jump) 1 else 0;
}

/// The first place on the way that is at least `distance_m` from `position`,
/// or the last one. Null without a route.
pub fn placeAhead(walker: *const Walker, self: *const Routes, position: math.Vec3, distance_m: f32) ?math.Vec3 {
    assert(distance_m > 0);
    assert(walker.step_index <= walker.step_count);
    if (walker.goal == null or walker.step_index == walker.step_count) return null;
    const steps = walker.steps[walker.step_index..walker.step_count];
    for (steps) |step| {
        const target = self.positions[step.place];
        if (target.sub(position).length() >= distance_m) return target;
    }
    return self.positions[steps[steps.len - 1].place];
}

fn nextStep(walker: *Walker, self: *const Routes) void {
    assert(walker.step_index < walker.step_count);
    beginStep(walker, self, walker.step_index + 1);
    assert(walker.step_index <= walker.step_count);
}

fn beginStep(walker: *Walker, self: *const Routes, index: u32) void {
    assert(index <= walker.step_count);
    walker.step_index = index;
    walker.step_ticks = 0;
    walker.jumped = false;
    if (index == walker.step_count) return;
    const step = walker.steps[index];
    walker.step_budget = self.ticks[step.from][step.move];
    assert(walker.step_budget > 0);
}

/// Aim one step further along the route if the way there is clear. Moves
/// only go in eight directions, so walking them one by one zigzags. One
/// more step per tick is several times faster than anyone walks them, and
/// spreads the work out.
fn straighten(walker: *Walker, self: *const Routes, position: math.Vec3) void {
    assert(walker.straight);
    assert(walker.step_index < walker.step_count);
    if (walker.step_index + 1 == walker.step_count) return;
    // A jump has to start from its own place.
    if (walker.steps[walker.step_index].move >= HEADINGS) return;
    if (walker.steps[walker.step_index + 1].move >= HEADINGS) return;
    const target = self.positions[walker.steps[walker.step_index + 1].place];
    const x = target.x() - position.x();
    const y = target.y() - position.y();
    const distance = @sqrt(x * x + y * y);
    if (distance > STRAIGHT_MAX_M or !clearRun(self, position, target)) return;
    beginStep(walker, self, walker.step_index + 1);
    // One more than any walk this long takes, which also marks it as a cut.
    const budget: u32 = @intFromFloat(@ceil(distance / RUN_SPEED_M_S * limits.SIM_HZ));
    walker.step_budget = @max(budget, WALK_TICKS_MAX) + 1;
}

/// Whether the straight line between two spots can be walked. Every cell on
/// it must lead to the next one by a walk the explorer really made, so the
/// side of a ramp counts as the wall it is. It costs table lookups only.
fn clearRun(self: *const Routes, from: math.Vec3, to: math.Vec3) bool {
    assert(from.isFinite());
    assert(to.isFinite());
    const x = to.x() - from.x();
    const y = to.y() - from.y();
    const distance = @sqrt(x * x + y * y);
    if (distance < SAMPLE_M) return @abs(to.z() - from.z()) <= SAMPLE_RISE_MAX_M;
    const side = math.Vec3.init(-y / distance, x / distance, 0).scale(MARGIN_M);
    const count: u32 = @intFromFloat(@ceil(distance / SAMPLE_M));
    var here = floorAt(self, from) orelse return false;
    for (1..count + 1) |index| {
        const along = @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(count));
        const spot = math.Vec3.init(from.x() + x * along, from.y() + y * along, self.positions[here].z());
        const next = floorAt(self, spot) orelse return false;
        if (next != here and !walksTo(self, here, next)) return false;
        here = next;
        // It may start beside a wall or an edge, as long as it leads away.
        if (along * distance < CELL_M) continue;
        if (floorAt(self, spot.add(side)) == null) return false;
        if (floorAt(self, spot.sub(side)) == null) return false;
    }
    return @abs(to.z() - self.positions[here].z()) <= SAMPLE_RISE_MAX_M;
}

/// The place in the cell at `spot`, or null if nobody can stand there at
/// about that height.
fn floorAt(self: *const Routes, spot: math.Vec3) ?u32 {
    assert(spot.isFinite());
    assert(SAMPLE_RISE_MAX_M < CELL_M);
    for ([_]f32{ 0, CELL_M, -CELL_M }) |lift| {
        const found = placeAt(self, spot.add(math.Vec3.init(0, 0, lift))) orelse continue;
        if (@abs(self.positions[found].z() - spot.z()) <= SAMPLE_RISE_MAX_M) return found;
    }
    return null;
}

/// Whether a single walk leads from one place to the other.
fn walksTo(self: *const Routes, from: u32, to: u32) bool {
    assert(from < self.count);
    assert(to < self.count);
    for (self.targets[from][0..HEADINGS]) |target| if (target == to) return true;
    return false;
}

fn follow(walker: *Walker, self: *const Routes, player: *const pawn.Player) Steer {
    assert(walker.step_index < walker.step_count);
    assert(self.count > 0);
    const step = walker.steps[walker.step_index];
    walker.step_ticks += 1;
    const target = self.positions[step.place];
    const x = target.x() - player.position.x();
    const y = target.y() - player.position.y();
    const distance = @sqrt(x * x + y * y);
    const due = step.move >= HEADINGS and player.on_ground and !walker.jumped;
    // Whoever takes off still running sideways misses the landing. That costs
    // a second try where there is a floor below, and a life where there is not.
    const jump = due and (!self.deadly or heads(player, x, y));
    if (jump) walker.jumped = true;
    // On target horizontally but still falling: stop pushing.
    if (distance < 0.05) return .{ .x = 0, .y = 0, .jump = jump, .arrived = false };
    return .{ .x = x / distance, .y = y / distance, .jump = jump, .arrived = false };
}

/// Whether `player` has turned to run along (x, y).
fn heads(player: *const pawn.Player, x: f32, y: f32) bool {
    const distance = @sqrt(x * x + y * y);
    if (distance < 0.05) return true;
    const ahead = (player.velocity.x() * x + player.velocity.y() * y) / distance;
    const aside = (player.velocity.x() * y - player.velocity.y() * x) / distance;
    assert(std.math.isFinite(ahead));
    assert(std.math.isFinite(aside));
    return ahead >= TURNING_SPEED_M_S and @abs(aside) <= SIDEWAYS_MAX_M_S;
}

fn near(a: math.Vec3, b: math.Vec3) bool {
    const offset = a.sub(b);
    assert(offset.isFinite());
    assert(ARRIVE_RADIUS_M < CELL_M);
    if (@abs(offset.z()) > ARRIVE_HEIGHT_M) return false;
    return offset.x() * offset.x() + offset.y() * offset.y() < ARRIVE_RADIUS_M * ARRIVE_RADIUS_M;
}

/// A quick route from `position` to `goal`, written into the walker's steps. Leaves no steps when the goal is out of reach.
fn plan(walker: *Walker, planner: *Planner, self: *const Routes, position: math.Vec3, goal: u32) void {
    assert(goal < self.count);
    walker.step_count = 0;
    walker.step_index = 0;
    walker.step_ticks = 0;
    walker.jumped = false;
    switch (search(walker, planner, self, .{ .position = position, .goal = goal }, Arrival{ .routes = self, .goal = goal, .from = position })) {
        .none, .unfinished => return,
        .found => |found| assert(found == goal),
    }
    const start = planner.start;
    if (goal == start) return;

    var length: u32 = 0;
    var cursor = goal;
    while (cursor != start) : (cursor = planner.visits[cursor].parent) length += 1;
    // A route longer than the cap keeps its first steps; the walker plans
    // the rest when it gets there.
    walker.step_count = @min(length, ROUTE_STEPS_MAX);
    cursor = goal;
    while (cursor != start) : (cursor = planner.visits[cursor].parent) {
        length -= 1;
        if (length >= ROUTE_STEPS_MAX) continue;
        walker.steps[length] = .{ .place = cursor, .from = planner.visits[cursor].parent, .move = planner.visits[cursor].parent_move };
    }
    assert(length == 0);
    beginStep(walker, self, 0);
}

/// The place that takes least time to reach among those `aim.reached` says
/// yes to, within `ticks_max`. When unfinished, ask again next tick.
pub fn nearestWhere(walker: *Walker, planner: *Planner, self: *const Routes, position: math.Vec3, ticks_max: u32, aim: anytype) Search {
    assert(position.isFinite());
    assert(ticks_max < NONE);
    return search(walker, planner, self, .{ .position = position, .ticks_max = ticks_max }, aim);
}

pub const Search = union(enum) { found: u32, none, unfinished };
/// `goal` is null for a search that takes the first place that will do.
const Errand = struct { position: math.Vec3, goal: ?u32 = null, ticks_max: u32 = NONE };

/// Small beside the 21 ticks it takes to run a metre.
const ASIDE_TICKS_PER_M: f32 = 2;

/// The aim of a search for one place. Knowing how far that is keeps the
/// search from flooding the other half of the map.
const Arrival = struct {
    routes: *const Routes,
    goal: u32,
    /// Where the walker sets out.
    from: math.Vec3,

    fn reached(self: *const Arrival, index: u32) bool {
        return index == self.goal;
    }

    /// Part of the time a straight run there takes. All of it makes routes
    /// 6% longer than the best on Skyline, since snapping to cells makes
    /// some moves faster than running; this much makes them under 1%, and
    /// still looks at a third of the places.
    fn ticksLeft(self: *const Arrival, index: u32) u32 {
        const way = self.routes.positions[self.goal].sub(self.routes.positions[index]);
        const flat = @sqrt(way.x() * way.x() + way.y() * way.y());
        assert(std.math.isFinite(flat));
        // Of many routes that take the same time, prefer one that keeps to
        // the straight line, or a walker sets out at an angle.
        const whole = self.routes.positions[self.goal].sub(self.from);
        const length = @max(@sqrt(whole.x() * whole.x() + whole.y() * whole.y()), CELL_M);
        const aside = @abs(whole.x() * way.y() - whole.y() * way.x()) / length;
        return @intFromFloat(flat * (0.75 * @as(f32, limits.SIM_HZ) / RUN_SPEED_M_S) + aside * ASIDE_TICKS_PER_M);
    }
};

/// Start a search, or go on with the one `walker` left off.
fn search(walker: *Walker, planner: *Planner, self: *const Routes, errand: Errand, aim: anytype) Search {
    assert(self.count > 0);
    if (!planner.resumes(walker, self, errand.goal)) {
        const start = placeAt(self, errand.position) orelse nearestPlace(self, errand.position);
        @memset(planner.visits[0..self.count], .{});
        @memset(&planner.first, NONE);
        planner.owner = walker;
        planner.goal = errand.goal;
        planner.routes = self;
        planner.start = start;
        planner.rank = aim.ticksLeft(start);
        planner.visits[start].cost = 0;
        planner.visits[start].rank = planner.rank;
        planner.insert(start);
        planner.waiting = 1;
    }
    const outcome = settle(walker, planner, self, errand.ticks_max, aim);
    const unfinished = outcome == .unfinished;
    if (!unfinished) planner.owner = null;
    walker.searching = unfinished;
    if (unfinished) walker.waiting = true;
    return outcome;
}

/// Settle places in order of rank until the aim is reached, the rest are
/// too far, or this was enough for one call. It is A*, or Dijkstra's search
/// when `aim.ticksLeft` is always 0.
fn settle(walker: *const Walker, planner: *Planner, self: *const Routes, ticks_max: u32, aim: anytype) Search {
    assert(planner.owner == walker);
    var settled: u32 = 0;
    while (planner.waiting > 0) {
        const from = planner.first[planner.rank % COST_SPAN];
        if (from == NONE) {
            planner.rank += 1;
            if (planner.rank > ticks_max) return .none;
            continue;
        }
        if (settled == planner.places_max) return .unfinished;
        settled += 1;
        planner.remove(from);
        planner.waiting -= 1;
        assert(planner.visits[from].rank == planner.rank);
        planner.visits[from].settled = true;
        if (aim.reached(from)) return .{ .found = from };
        spread(walker, planner, self, from, aim);
    }
    return .none;
}

/// Note every place one move from `from` that this is the quickest way to.
fn spread(walker: *const Walker, planner: *Planner, self: *const Routes, from: u32, aim: anytype) void {
    const cost = planner.visits[from].cost;
    assert(cost != NONE);
    for (self.targets[from], self.ticks[from], 0..) |target, ticks, move| {
        if (target == NONE) continue;
        const visit = &planner.visits[target];
        const total = cost + ticks + extraCost(walker, from, @intCast(move));
        if (visit.settled or total >= visit.cost) continue;
        assert(ticks > 0);
        if (visit.cost == NONE) planner.waiting += 1 else planner.remove(target);
        visit.cost = total;
        // Never behind the one being settled, or the lists would lose it.
        visit.rank = @max(planner.rank, total + aim.ticksLeft(target));
        assert(visit.rank - planner.rank < COST_SPAN);
        visit.parent = from;
        visit.parent_move = @intCast(move);
        planner.insert(target);
    }
}

fn extraCost(walker: *const Walker, from: u32, move: u32) u32 {
    assert(move < MOVES);
    const remembered = @min(walker.failed_total, FAILED_MOVES_MAX);
    for (walker.failed[0..remembered]) |step| {
        if (step.from == from and step.move == move) return FAILED_COST_TICKS;
    }
    return if (move >= HEADINGS) walker.jump_cost else 0;
}

// =============================================================================
// Tests
// =============================================================================
//
// Each map is an 8 x 6 m walled yard with one thing changed, so a report
// that is not sound can only be about that change. Wall heights sit either
// side of what a player can climb. That is 1.75 m, not the 1.40 m a jump
// rises: the capsule's rounded foot slides up over an edge it meets.

const testing = std.testing;
const bake = @import("../../geom/bake.zig");

fn at(x: f32, y: f32, z: f32) math.Vec3 {
    return math.Vec3.init(x, y, z);
}

fn block(low: math.Vec3, high: math.Vec3) bake.BrushDesc {
    return .{ .box = .{ .min = low, .max = high } };
}

fn yard(comptime wall_m: f32) [5]bake.BrushDesc {
    return .{
        block(at(-4, -3, -0.5), at(4, 3, 0)),
        block(at(-4, -3, 0), at(-3.5, 3, wall_m)),
        block(at(3.5, -3, 0), at(4, 3, wall_m)),
        block(at(-4, -3, 0), at(4, -2.5, wall_m)),
        block(at(-4, 2.5, 0), at(4, 3, wall_m)),
    };
}

const Rig = struct {
    pool: *bake.MapPool,
    bvh: *accel.Bvh,
    routes: *Routes,
    map: *const geom.BakedMap,

    fn init(brushes: []const bake.BrushDesc, zones: []const geom.Zone) !Rig {
        return initFrom(&.{
            .brushes = brushes,
            .spawns = &.{ at(-3, 0, 1), at(3, 0, 1) },
            .sun_dir = at(0, 0, -1),
            .zones = zones,
        });
    }

    fn initFrom(desc: *const bake.MapDesc) !Rig {
        const pool = try testing.allocator.create(bake.MapPool);
        errdefer testing.allocator.destroy(pool);
        const bvh = try testing.allocator.create(accel.Bvh);
        errdefer testing.allocator.destroy(bvh);
        const routes = try testing.allocator.create(Routes);
        errdefer testing.allocator.destroy(routes);
        const map = try bake.bake(pool, desc);
        geom.buildTree(bvh, map);
        try explore(routes, map, bvh, .{});
        return .{ .pool = pool, .bvh = bvh, .routes = routes, .map = map };
    }

    fn deinit(self: *const Rig) void {
        testing.allocator.destroy(self.pool);
        testing.allocator.destroy(self.bvh);
        testing.allocator.destroy(self.routes);
    }
};

test "explore: a wall holds only when it is higher than a player can climb" {
    const tall = try Rig.init(&yard(1.9), &.{});
    defer tall.deinit();
    try testing.expect(tall.routes.report.sound(tall.map));

    const low = try Rig.init(&yard(1.7), &.{});
    defer low.deinit();
    try testing.expect(low.routes.report.escapes > 0);
    try testing.expect(!low.routes.report.sound(low.map));
}

test "explore: an open edge is a way off, unless the fall is meant to kill" {
    // A plate with a post on it. The edge must cost bots nothing but the way
    // over it.
    const plate = [_]bake.BrushDesc{ block(at(-4, -3, -0.5), at(4, 3, 0)), block(at(-0.2, -0.2, 0), at(0.2, 0.2, 3)) };
    var desc: bake.MapDesc = .{ .brushes = &plate, .spawns = &.{ at(-3, 0, 1), at(3, 0, 1) }, .sun_dir = at(0, 0, -1) };
    const leaky = try Rig.initFrom(&desc);
    defer leaky.deinit();
    try testing.expect(leaky.routes.report.escapes > 0);

    desc.death_below = -6;
    const open = try Rig.initFrom(&desc);
    defer open.deinit();
    try testing.expect(open.routes.report.sound(open.map));
    try testing.expectEqual(leaky.routes.count, open.routes.count);
    for (open.routes.positions[0..open.routes.count]) |position| try testing.expect(position.z() > 0);
    // A fall that lands is no death.
    try testing.expect(insideMap(open.map, at(40, 0, -5)));
    try testing.expect(!insideMap(open.map, at(0, 0, -7)));
}

test "explore: reports spawns that cannot reach each other" {
    const divided = try Rig.init(&(yard(4) ++ .{block(at(-0.25, -2.5, 0), at(0.25, 2.5, 4))}), &.{});
    defer divided.deinit();
    try testing.expectEqual(@as(u32, 2), divided.routes.report.sealed_spawns);
    try testing.expectEqual(@as(u32, 0), divided.routes.report.escapes);

    const buried = try Rig.init(&(yard(4) ++ .{block(at(2.8, -1, 0), at(3.5, 1, 4))}), &.{});
    defer buried.deinit();
    try testing.expect(buried.routes.report.sealed_spawns > 0);
}

test "explore: a pit too deep to jump out of is a trap" {
    // The same yard raised onto blocks around a hole in the middle.
    const rim = [_]bake.BrushDesc{
        block(at(-4, -3, -3), at(-1, 3, 0)),
        block(at(1, -3, -3), at(4, 3, 0)),
        block(at(-1, 1, -3), at(1, 3, 0)),
        block(at(-1, -3, -3), at(1, -1, 0)),
    };
    const walls = yard(4)[1..].*;
    const deep = try Rig.init(&(rim ++ walls ++ .{block(at(-1, -1, -3), at(1, 1, -2))}), &.{});
    defer deep.deinit();
    try testing.expect(deep.routes.report.traps > 0);
    try testing.expectEqual(@as(u32, 0), deep.routes.report.escapes);

    const shallow = try Rig.init(&(rim ++ walls ++ .{block(at(-1, -1, -3), at(1, 1, -1))}), &.{});
    defer shallow.deinit();
    try testing.expectEqual(@as(u32, 0), shallow.routes.report.traps);
}

test "walker: reaches a ledge by its ramp, which nobody can reach without one" {
    const zones = [_]geom.Zone{.{ .name = "ledge", .bounds_min = at(-1, 0.5, 2), .bounds_max = at(1, 2.5, 4) }};
    const ledge = yard(4) ++ .{block(at(-1, 0.5, 0), at(1, 2.5, 2))};
    const bare = try Rig.init(&ledge, &zones);
    defer bare.deinit();
    try testing.expectEqual(@as(u64, 0), bare.routes.report.zones_reached);
    try testing.expect(!bare.routes.report.sound(bare.map));

    const ramp: bake.BrushDesc = .{ .wedge = .{ .min = at(-1, -2.5, 0), .max = at(1, 0.5, 2), .rising_axis = .y } };
    const rig = try Rig.init(&(ledge ++ .{ramp}), &zones);
    defer rig.deinit();
    try testing.expect(rig.routes.report.sound(rig.map));

    const planner = try testing.allocator.create(Planner);
    defer testing.allocator.destroy(planner);
    planner.initInPlace(limits.MAX_ROUTE_PLACES);
    var rng = random.init(7);
    var walker: Walker = undefined;
    walker.initInPlace();
    walker.setGoal(pickPlace(rig.routes, rig.map, 0, &rng).?, &rng);
    var player: pawn.Player = undefined;
    pawn.initInPlace(&player, rig.map.spawns[0], 0);
    for (0..limits.SIM_HZ * 10) |_| {
        const push = steer(&walker, planner, rig.routes, &player);
        if (push.arrived) break;
        var command = input_state.zero_command;
        // Facing +x: forward is x and right is -y.
        command.move_forward = push.x;
        command.move_right = -push.y;
        command.jump = if (push.jump) 1 else 0;
        pawn.update(&player, &command, DT, rig.bvh);
    } else return error.NeverArrived;
    try testing.expectEqual(@as(u64, 1), zonesAt(rig.map, player.position));
}

test "walker: crosses open floor in a straight line, and still goes round a wall" {
    const open = try Rig.init(&yard(4), &.{});
    defer open.deinit();
    const walled = try Rig.init(&(yard(4) ++ .{block(at(-0.25, -2.5, 0), at(0.25, 1, 4))}), &.{});
    defer walled.deinit();
    const planner = try testing.allocator.create(Planner);
    defer testing.allocator.destroy(planner);
    planner.initInPlace(limits.MAX_ROUTE_PLACES);
    var rng = random.init(7);
    for ([_]*const Rig{ &open, &walled }) |rig| {
        // Halfway between two of the eight directions, where zigzags are
        // worst.
        const start = at(-3, -1.25, 0.9);
        const target = at(2.5, 1.03, 0.9);
        var walker: Walker = undefined;
        walker.initInPlace();
        walker.setGoal(nearestPlace(rig.routes, target), &rng);
        walker.jump_cost = JUMP_COST_TICKS[1];
        var player: pawn.Player = undefined;
        pawn.initInPlace(&player, start, 0);
        const way = rig.routes.positions[walker.goal.?].sub(player.position);
        var drift: f32 = 0;
        for (0..limits.SIM_HZ * 6) |_| {
            const push = steer(&walker, planner, rig.routes, &player);
            if (push.arrived) break;
            var command = input_state.zero_command;
            steerCommand(&command, &player, push);
            pawn.update(&player, &command, DT, rig.bvh);
            const gone = player.position.sub(start);
            drift = @max(drift, @abs(gone.x() * way.y() - gone.y() * way.x()) / @sqrt(way.x() * way.x() + way.y() * way.y()));
        } else return error.NeverArrived;
        try testing.expect(walker.straight); // Nothing got in the way.
        if (rig == &open) try testing.expect(drift < 0.25) else try testing.expect(drift > 1);
    }
}

test "walker: finds a way round what blocks it, however often it failed before" {
    // The end of a round holds everyone still for seconds, which a walker
    // takes for one failed move after another. With its memory full of those
    // it then has to learn about a wall that its routes know nothing of.
    const known = try Rig.init(&yard(4), &.{});
    defer known.deinit();
    const real = try Rig.init(&(yard(4) ++ .{block(at(-0.25, -1.5, 0), at(0.25, 1.5, 4))}), &.{});
    defer real.deinit();
    const planner = try testing.allocator.create(Planner);
    defer testing.allocator.destroy(planner);
    planner.initInPlace(limits.MAX_ROUTE_PLACES);
    var rng = random.init(7);
    var walker: Walker = undefined;
    walker.initInPlace();
    walker.setGoal(nearestPlace(known.routes, at(2.5, 0, 0.9)), &rng);
    var player: pawn.Player = undefined;
    pawn.initInPlace(&player, at(-1, 0, 0.9), 0);
    player.on_ground = true;
    while (walker.failed_total < FAILED_MOVES_MAX) _ = steer(&walker, planner, known.routes, &player);
    for (0..limits.SIM_HZ * 20) |_| {
        const push = steer(&walker, planner, known.routes, &player);
        if (push.arrived) break;
        var command = input_state.zero_command;
        steerCommand(&command, &player, push);
        pawn.update(&player, &command, DT, real.bvh);
    } else return error.NeverArrived;
}

test "walker: a turn to plan that comes while it is off the floor is not lost" {
    const rig = try Rig.init(&yard(4), &.{});
    defer rig.deinit();
    const planner = try testing.allocator.create(Planner);
    defer testing.allocator.destroy(planner);
    planner.initInPlace(limits.MAX_PLAN_PLACES_PER_TICK);
    var rng = random.init(7);
    var walker: Walker = undefined;
    walker.initInPlace();
    walker.setGoal(nearestPlace(rig.routes, at(2.5, 1, 0.9)), &rng);
    var player: pawn.Player = undefined;
    pawn.initInPlace(&player, at(-3, 0, 1), 0);
    // Asks on the floor, gets its turn in the air, and the next one after.
    for ([_]bool{ true, false, true }, [_]?*Planner{ null, planner, planner }, 0..) |on_ground, turn, tick| {
        walker.waiting = false;
        player.on_ground = on_ground;
        _ = steer(&walker, turn, rig.routes, &player);
        try testing.expectEqual(tick < 2, walker.waiting);
    }
    try testing.expect(walker.step_count > 0);
}

/// The lift yard, explored. `updrafts` replaces its lifts.
fn liftRig(updrafts: []const math.AABB) !Rig {
    var desc = @import("../maps/lift_yard.zig").desc;
    desc.updrafts = updrafts;
    const pool = try testing.allocator.create(bake.MapPool);
    errdefer testing.allocator.destroy(pool);
    const bvh = try testing.allocator.create(accel.Bvh);
    errdefer testing.allocator.destroy(bvh);
    const routes = try testing.allocator.create(Routes);
    errdefer testing.allocator.destroy(routes);
    const map = try bake.bake(pool, &desc);
    geom.buildTree(bvh, map);
    try explore(routes, map, bvh, .{});
    return .{ .pool = pool, .bvh = bvh, .routes = routes, .map = map };
}

test "lift: the only way up to a deck, and nobody rides out of the map" {
    const rig = try liftRig(@import("../maps/lift_yard.zig").desc.updrafts);
    defer rig.deinit();
    try testing.expect(rig.routes.report.sound(rig.map));

    const still = try liftRig(&.{});
    defer still.deinit();
    // Zone 2 is the deck, and all the others stay in reach.
    try testing.expectEqualStrings("deck", still.map.zones[2].name);
    try testing.expectEqual(allZones(still.map) & ~@as(u64, 1 << 2), still.routes.report.zones_reached);
}

test "lift: bots ride it to the deck, even when thrown into it without a route" {
    const rig = try liftRig(@import("../maps/lift_yard.zig").desc.updrafts);
    defer rig.deinit();
    const planner = try testing.allocator.create(Planner);
    defer testing.allocator.destroy(planner);
    planner.initInPlace(limits.MAX_ROUTE_PLACES);
    var rng = random.init(11);
    for (0..40) |trial| {
        var walker: Walker = undefined;
        walker.initInPlace();
        walker.setGoal(pickPlace(rig.routes, rig.map, 2, &rng).?, &rng);
        var player: pawn.Player = undefined;
        pawn.initInPlace(&player, rig.map.spawns[trial % 4], 0);
        // Every other one starts in the air of a lift, tumbling.
        if (trial % 2 == 1) {
            const column = rig.map.updrafts[trial / 2 % 2];
            player.position = column.min.add(column.max).scale(0.5);
            player.velocity = at(random.next_range_f32(&rng, -3, 3), random.next_range_f32(&rng, -3, 3), -6);
            // Or sinks slowly into its top.
            if (trial % 8 >= 4) {
                player.position.v[2] = column.max.z();
                player.velocity.v[2] = -0.1;
            }
            player.on_ground = false;
        }
        for (0..limits.SIM_HZ * 15) |_| {
            const push = steer(&walker, planner, rig.routes, &player);
            if (push.arrived) break;
            var command = input_state.zero_command;
            steerCommand(&command, &player, push);
            pawn.update(&player, &command, DT, rig.bvh);
        } else return error.NeverArrived;
        try testing.expect(zonesAt(rig.map, player.position) & (1 << 2) != 0);
    }
}
