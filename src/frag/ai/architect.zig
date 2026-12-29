//! Tries out every change of the map before it happens.
//!
//! The director may ask for any combination of the map's parts. Nobody can
//! check them all in advance, so each one is built first in a private copy
//! of the map: the architect explores it with the real movement code, works
//! out what the bots need to know there, and has it lit. Only a layout where
//! every spawn reaches every other, every zone can be entered, and nobody
//! gets out or shut in ever reaches the game.
//!
//! That takes seconds, so it runs on two threads of its own: one explores
//! and one lights. They start no others and allocate nothing. The game asks
//! at one beat and looks for the answer at later ones.
//!
//! Adding and taking away single pieces goes through the same trial. Those
//! come from a person or a model that does not know the map by heart, so a
//! refusal says why.
//!
//! It keeps two grounds. The bots use one while the other learns the next
//! layout, and then they trade places.

const std = @import("std");
const assert = std.debug.assert;

const accel = @import("../../core/bvh.zig");
const additions = @import("../../geom/addition.zig");
const couriers = @import("../../platform/courier.zig");
const geom = @import("../../geom/comptime.zig");
const input_state = @import("../../game/input_state.zig");
const limits = @import("../../limits.zig");
const math = @import("../../core/math.zig");
const pawn = @import("../../game/player.zig");
const stages = @import("../../sim/stage.zig");
const tactics = @import("tactics.zig");

/// How often the threads look for work, in milliseconds.
const POLL_MS: u32 = 10;

/// Lights the drawn map in the layout `tree` holds. It runs on a thread of
/// the architect's.
pub const Light = struct {
    context: *anyopaque,
    run: *const fn (context: *anyopaque, tree: *const accel.Bvh, plan: *const Plan, cancelled: *const std.atomic.Value(bool)) void,
};

/// Who may touch the rest: the game in `idle` and `ready`, the threads in
/// `asked`.
const Turn = enum(u8) { idle, asked, ready };

pub const Plan = struct {
    layout: geom.Layout,
    /// What the layout has that was never there before, if anything.
    added: ?additions.Filling,
    /// Why the game may not move there, or null when it may.
    refusal: ?additions.Refusal,
};

/// One change to what stands on the map.
pub const Edit = union(enum) {
    add: additions.Addition,
    /// The slot to empty.
    remove: u32,
};

/// What the threads are asked for.
const Errand = union(enum) {
    /// Try out the plan.
    trial,
    /// Only find room for something, which takes milliseconds.
    search: additions.Wish,
};

const NO_PLAN: Plan = .{ .layout = geom.AS_BUILT, .added = null, .refusal = null };

/// About 1 MiB, and 60 more behind its pointers. Heap-allocate it.
pub const Architect = struct {
    turn: std.atomic.Value(Turn),
    /// The light thread's half of `asked`.
    dark: std.atomic.Value(bool),
    stopping: std.atomic.Value(bool),
    threads: [2]?std.Thread,
    light: ?Light,
    /// Threads for exploring, more than one only where nobody is playing.
    workers: u32,

    /// The private copy of the map, and what moves its pieces.
    vertices: []geom.Vertex,
    map: geom.BakedMap,
    pieces: [limits.MAX_MAP_PIECES]geom.Piece,
    bvh: *accel.Bvh,
    stage: stages.Stage,

    grounds: [2]*tactics.Ground,
    /// The one of them that is the architect's own.
    second: tactics.Ground,
    /// The ground of the layout being played.
    current: u32,
    plan: Plan,
    errand: Errand,
    /// What a search found.
    found: ?additions.Addition,
    /// The layout being played, and heading for during a move.
    played: geom.Layout,
    /// Everywhere someone could be once the pieces have moved.
    crowd: [limits.MAX_ROUTE_PLACES]math.Vec3,
    lifted: [limits.MAX_LIFTED]Lifted,
    lifted_count: u32,

    /// `known` is what the bots know of the map as built, and becomes the
    /// first of the two grounds. The caller keeps it, its map and its tree
    /// alive. The pieces must still be where they were built.
    pub fn initInPlace(self: *Architect, gpa: std.mem.Allocator, known: *tactics.Ground) !void {
        const map = known.map;
        assert(map.pieces.len > 0);
        assert(known.bvh.tri_count * 3 == map.indices.len);
        self.turn = .init(.idle);
        self.dark = .init(false);
        self.stopping = .init(false);
        self.threads = .{ null, null };
        self.light = null;
        self.workers = 1;
        self.current = 0;
        self.lifted_count = 0;
        self.plan = NO_PLAN;
        self.errand = .trial;
        self.found = null;
        self.played = geom.AS_BUILT;

        self.vertices = try gpa.dupe(geom.Vertex, map.vertices);
        errdefer gpa.free(self.vertices);
        self.map = map.*;
        self.map.vertices = self.vertices;
        const pieces = self.pieces[0..map.pieces.len];
        @memcpy(pieces, map.pieces);
        self.map.pieces = pieces;
        self.bvh = try gpa.create(accel.Bvh);
        errdefer gpa.destroy(self.bvh);
        geom.buildTree(self.bvh, &self.map);
        self.stage.initInPlace(&self.map, self.vertices, pieces, self.bvh);

        self.second = try known.clone(gpa);
        self.grounds = .{ known, &self.second };
    }

    pub fn deinit(self: *Architect, gpa: std.mem.Allocator) void {
        assert(self.threads[0] == null);
        assert(self.threads[1] == null);
        self.second.deinit(gpa);
        gpa.destroy(self.bvh);
        gpa.free(self.vertices);
    }

    /// Back to the map as built, for another match. Not while it works.
    pub fn reset(self: *Architect) void {
        // Without threads a trial that was asked for never began.
        if (self.threads[0] != null) assert(self.turn.load(.acquire) != .asked);
        assert(self.workers > 0);
        self.turn.store(.idle, .release);
        if (std.meta.eql(self.played, geom.AS_BUILT) and !self.stage.altered) return;
        self.stage.restore();
        const known = self.spare().relearn(&self.map, self.bvh, .{ .workers = self.workers });
        assert(known); // `initInPlace` has seen this layout work.
        self.current = 1 - self.current;
        self.plan = NO_PLAN;
        self.played = geom.AS_BUILT;
    }

    /// `light` may be null where nobody looks at the map.
    pub fn start(self: *Architect, light: ?Light) !void {
        assert(self.threads[0] == null);
        assert(!self.stopping.raw);
        self.light = light;
        self.threads[0] = try std.Thread.spawn(.{}, explorer, .{self});
        errdefer self.stop();
        if (light != null) self.threads[1] = try std.Thread.spawn(.{}, lighter, .{self});
    }

    pub fn stop(self: *Architect) void {
        assert(!self.stopping.raw);
        self.stopping.store(true, .release);
        for (&self.threads) |*thread| if (thread.*) |running| {
            running.join();
            thread.* = null;
        };
        assert(self.threads[0] == null);
    }

    /// What the bots know now.
    pub fn ground(self: *const Architect) *const tactics.Ground {
        assert(self.current < self.grounds.len);
        return self.grounds[self.current];
    }

    fn spare(self: *Architect) *tactics.Ground {
        assert(self.current < self.grounds.len);
        return self.grounds[1 - self.current];
    }

    pub fn idle(self: *const Architect) bool {
        return self.turn.load(.acquire) == .idle;
    }

    /// Try out `layout`. Only when `idle`.
    pub fn ask(self: *Architect, layout: *const geom.Layout) void {
        self.begin(&.{ .layout = layout.*, .added = null, .refusal = null });
    }

    fn begin(self: *Architect, plan: *const Plan) void {
        assert(self.idle());
        assert(!std.meta.eql(plan.layout, self.played));
        self.plan = plan.*;
        self.errand = .trial;
        self.found = null;
        // From here on the plan is the threads'.
        self.turn.store(.asked, .release);
    }

    /// Look for room for `wish` on the map being played. Only when `idle`.
    /// The answer is a refusal, or a plan that changes nothing with the
    /// addition in `found`.
    pub fn askRoom(self: *Architect, wish: *const additions.Wish) void {
        assert(self.idle());
        assert(self.stage.slot_count > 0);
        self.plan = .{ .layout = self.played, .added = null, .refusal = null };
        self.errand = .{ .search = wish.* };
        self.turn.store(.asked, .release);
    }

    /// Try out the map being played with one thing added or taken away.
    /// Only when `idle`. Refused at once when no slot fits the edit.
    pub fn askEdit(self: *Architect, edit: *const Edit) ?additions.Refusal {
        assert(self.idle());
        const standing = self.played[limits.MAX_MAP_PARTS..][0..self.stage.slot_count];
        var plan: Plan = .{ .layout = self.played, .added = null, .refusal = null };
        switch (edit.*) {
            .add => |*what| {
                const slot: u32 = @intCast(std.mem.indexOfScalar(u8, standing, 0) orelse return .slots);
                plan.layout[stages.Stage.slotPart(slot)] = 1;
                plan.added = .{ .slot = slot, .what = what.* };
            },
            .remove => |slot| {
                if (slot >= standing.len or standing[slot] == 0) return .slots;
                plan.layout[stages.Stage.slotPart(slot)] = 0;
            },
        }
        self.begin(&plan);
        return null;
    }

    /// The finished plan, or null while there is none. It stays until
    /// `settle`.
    pub fn answer(self: *const Architect) ?*const Plan {
        if (self.turn.load(.acquire) != .ready) return null;
        assert(self.plan.layout.len > 0);
        return &self.plan;
    }

    /// Whether the game moved to the plan. If so its ground is the current
    /// one from now on.
    pub fn settle(self: *Architect, moved: bool) void {
        assert(self.turn.load(.acquire) == .ready);
        if (moved) {
            assert(self.plan.refusal == null);
            assert(self.errand == .trial);
            self.current = 1 - self.current;
            self.played = self.plan.layout;
        }
        self.turn.store(.idle, .release);
    }

    /// Try out the plan that was asked for. The explorer's thread runs it,
    /// or a test does so itself.
    pub fn work(self: *Architect) void {
        assert(self.turn.load(.acquire) == .asked);
        assert(!self.dark.load(.acquire));
        self.plan.refusal = switch (self.errand) {
            .trial => self.examine(),
            .search => |*wish| self.search(wish),
        };
        while (self.dark.load(.acquire) and !self.stopping.load(.acquire)) couriers.nap(POLL_MS);
        self.turn.store(.ready, .release);
    }

    fn search(self: *Architect, wish: *const additions.Wish) ?additions.Refusal {
        self.stage.jump(&self.played);
        assert(!self.stage.moving());
        self.found = wish.nearest(&self.map, self.stage.corners[0..self.map.pieces.len], &self.played);
        return if (self.found == null) .blocked else null;
    }

    fn examine(self: *Architect) ?additions.Refusal {
        // A refused plan may have left the copy in another layout.
        self.stage.jump(&self.played);
        if (self.plan.added) |*new| {
            const corners = self.stage.corners[0..self.map.pieces.len];
            if (new.what.misfit(&self.map, corners, &self.played)) |why| return why;
            self.stage.fill(new.slot, &new.what);
            geom.buildTree(self.bvh, &self.map);
        }
        assert(!self.stage.moving());
        self.stage.target = self.plan.layout;
        self.stage.place(0);
        const crowd = self.gatherCrowd() orelse return .trap;
        self.stage.jump(&self.plan.layout);
        if (self.threads[1] != null) self.dark.store(true, .release);
        const ground_known = self.spare().relearn(&self.map, self.bvh, .{ .workers = self.workers, .crowd = crowd, .cancelled = &self.stopping });
        if (ground_known) return null;
        return if (self.spare().routes.report.escapes > 0) .escape else .trap;
    }

    /// Everywhere someone could be once the pieces have moved: where they
    /// can be now, taken along by whatever moves them. Null when more people
    /// than expected would have to be tried out.
    fn gatherCrowd(self: *Architect) ?[]const math.Vec3 {
        const routes = self.ground().routes;
        assert(routes.count > 0);
        assert(routes.count <= self.crowd.len);
        self.lifted_count = 0;
        for (self.crowd[0..routes.count], routes.positions[0..routes.count], 0..) |*after, position, index| {
            after.* = position;
            switch (self.mover(position)) {
                .none => {},
                .slides => |travel| after.* = position.add(travel),
                .lifts => {
                    if (self.lifted_count == self.lifted.len) return null;
                    const one = &self.lifted[self.lifted_count];
                    one.* = .{ .index = @intCast(index), .stuck = false, .player = undefined };
                    pawn.initInPlace(&one.player, position, 0);
                    one.player.position = position;
                    self.lifted_count += 1;
                },
            }
        }
        self.liftThem();
        for (self.lifted[0..self.lifted_count]) |*one| self.crowd[one.index] = one.player.position;
        return self.crowd[0..routes.count];
    }

    const Mover = union(enum) { none, slides: math.Vec3, lifts };

    /// What this move does to someone at `position`.
    fn mover(self: *const Architect, position: math.Vec3) Mover {
        const stage = &self.stage;
        assert(position.isFinite());
        assert(self.map.pieces.len > 0);
        const down = math.Vec3.z_axis.neg();
        if (stage.pieceUnder(position, down, pawn.PLAYER_HEIGHT * 0.5 + stages.FOOTING_M)) |piece| {
            const travel = stage.travel(piece);
            if (travel.x() != 0 or travel.y() != 0) return .{ .slides = travel };
        }
        // Whatever goes up or down can shed people on any side, or carry
        // them all the way, so near one they are tried out.
        const wide = pawn.PLAYER_RADIUS + stages.FOOTING_M;
        for (self.map.pieces, stage.corners[0..self.map.pieces.len]) |*piece, corners| {
            const rise = stage.travel(piece).z();
            if (rise == 0) continue;
            const from = piece.offsets[stage.source[piece.part]].z();
            const low = corners[0].z() + from + @min(rise, 0) - pawn.PLAYER_HEIGHT;
            const high = corners[1].z() + from + @max(rise, 0) + pawn.PLAYER_HEIGHT;
            const over_x = position.x() >= corners[0].x() - wide and position.x() <= corners[1].x() + wide;
            const over_y = position.y() >= corners[0].y() - wide and position.y() <= corners[1].y() + wide;
            if (over_x and over_y and position.z() >= low and position.z() <= high) return .lifts;
        }
        return .none;
    }

    /// Run the move with someone standing in each of those places. Whoever
    /// gets stuck would hold it up in the game, so nobody ends up there.
    fn liftThem(self: *Architect) void {
        const stage = &self.stage;
        assert(self.lifted_count <= self.lifted.len);
        const dt = 1.0 / @as(f32, limits.SIM_HZ);
        for (1..LIFT_STEPS + 1) |step| {
            const people = self.lifted[0..self.lifted_count];
            var rides: [limits.MAX_LIFTED]math.Vec3 = undefined;
            for (people, rides[0..people.len]) |*one, *ride| {
                const under = stage.carrierOf(one.player.position);
                ride.* = if (under) |piece| stage.ride(piece, 1.0 / @as(f32, LIFT_STEPS), @as(f32, stages.SLIDE_TICKS) / LIFT_STEPS) else math.Vec3.zero;
            }
            stage.place(@as(f32, @floatFromInt(step)) / LIFT_STEPS);
            for (people, rides[0..people.len]) |*one, ride| {
                if (one.stuck) continue;
                one.player.position = stages.shove(one.player.position, ride, self.bvh) orelse {
                    one.stuck = true;
                    continue;
                };
                for (0..2) |_| pawn.update(&one.player, &input_state.zero_command, dt, self.bvh);
            }
        }
        assert(stage.progress == 1);
    }
};

/// Someone tried out on a piece that goes up or down.
const Lifted = struct { index: u32, stuck: bool, player: pawn.Player };
/// Steps a trial move is made in. The game takes 320, but nothing here moves
/// more than a few centimetres in one of these.
const LIFT_STEPS = 96;

fn explorer(self: *Architect) void {
    assert(self.workers == 1);
    assert(self.map.pieces.len > 0);
    while (!self.stopping.load(.acquire)) {
        if (self.turn.load(.acquire) == .asked) self.work();
        couriers.nap(POLL_MS);
    }
}

fn lighter(self: *Architect) void {
    const light = self.light.?;
    assert(self.map.pieces.len > 0);
    assert(self.bvh.tri_count > 0);
    while (!self.stopping.load(.acquire)) {
        if (self.dark.load(.acquire)) {
            light.run(light.context, self.bvh, &self.plan, &self.stopping);
            self.dark.store(false, .release);
        }
        couriers.nap(POLL_MS);
    }
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;
const bake = @import("../../geom/bake.zig");
const pathing = @import("routes.zig");
const v = math.Vec3.init;

fn block(low: math.Vec3, high: math.Vec3) bake.BrushDesc {
    assert(low.x() < high.x());
    assert(low.z() < high.z());
    return .{ .box = .{ .min = low, .max = high } };
}

fn part(comptime name: []const u8, comptime pieces: []const bake.Piece) bake.Part {
    assert(pieces.len > 0);
    assert(name.len > 0);
    return .{ .name = name, .states = &.{ .{ .name = "down", .note = "" }, .{ .name = "up", .note = "" } }, .pieces = pieces };
}

/// A walled yard with a small room in the middle and one doorway into it.
const yard: bake.MapDesc = .{
    .brushes = &.{
        block(v(-10, -10, -0.5), v(10, 10, 0)),
        block(v(-10, -10, 0), v(10, -9.5, 3)),
        block(v(-10, 9.5, 0), v(10, 10, 3)),
        block(v(-10, -9.5, 0), v(-9.5, 9.5, 3)),
        block(v(9.5, -9.5, 0), v(10, 9.5, 3)),
        // The room, open to the south between x = -1 and 1.
        block(v(-3, 2.5, 0), v(3, 3, 5)),
        block(v(-3, -3, 0), v(-2.5, 2.5, 5)),
        block(v(2.5, -3, 0), v(3, 2.5, 5)),
        block(v(-2.5, -3, 0), v(-1, -2.5, 5)),
        block(v(1, -3, 0), v(2.5, -2.5, 5)),
    },
    .spawns = &.{ v(-6, 0, 1), v(6, 0, 1) },
    .zones = &.{.{ .name = "south", .bounds_min = v(-3, -9, 0), .bounds_max = v(3, -4, 3) }},
    .sun_dir = v(0, 0.6, -0.8),
    .additions = 2,
    .parts = &.{
        part("cover", &.{.{ .offsets = &.{v(0, 0, 1.1)}, .brushes = &.{block(v(-7, 5, -1.1), v(-5, 6, -0.02))} }}),
        // Shuts the doorway. No spawn is cut off and no zone lost, but
        // whoever is in the room stays there.
        part("door", &.{.{ .offsets = &.{v(0, 0, 3)}, .brushes = &.{block(v(-1, -3, -3), v(1, -2.5, -0.02))} }}),
        // High enough beside the wall to jump over it.
        part("tower", &.{.{ .offsets = &.{v(0, 0, 2.5)}, .brushes = &.{block(v(6, 7, -2.5), v(8, 9, -0.02))} }}),
        // The same tower, but it sheds whoever it lifts.
        part("blade", &.{.{ .offsets = &.{v(0, 0, 2.5)}, .sheds = v(0, -1, 0), .brushes = &.{block(v(6, -8.4, -2.5), v(8, -8, -0.02))} }}),
    },
};

fn attempt(architect: *Architect, state: [4]u8) bool {
    var layout = geom.AS_BUILT;
    layout[0..4].* = state;
    architect.ask(&layout);
    assert(architect.answer() == null);
    architect.work();
    return architect.answer().?.refusal == null;
}

test "architect: refuses a layout that shuts someone in or lets them ride out, though every spawn is fine" {
    const pool = try testing.allocator.create(bake.MapPool);
    defer testing.allocator.destroy(pool);
    const tree = try testing.allocator.create(accel.Bvh);
    defer testing.allocator.destroy(tree);
    const map = try bake.bake(pool, &yard);
    geom.buildTree(tree, map);
    var known = try tactics.Ground.init(testing.allocator, map, tree);
    defer known.deinit(testing.allocator);
    const architect = try testing.allocator.create(Architect);
    defer testing.allocator.destroy(architect);
    try architect.initInPlace(testing.allocator, &known);
    defer architect.deinit(testing.allocator);
    architect.workers = limits.EXPLORE_WORKERS;

    try testing.expect(!attempt(architect, .{ 0, 1, 0, 0 }));
    try testing.expect(architect.spare().routes.report.traps > 0);
    try testing.expectEqual(0, architect.spare().routes.report.sealed_spawns);
    architect.settle(false);
    try testing.expectEqual(&known, architect.ground());
    try testing.expect(!attempt(architect, .{ 0, 0, 1, 0 }));
    try testing.expect(architect.spare().routes.report.escapes > 0);
    architect.settle(false);
    try testing.expect(attempt(architect, .{ 0, 0, 0, 1 }));
    architect.settle(false); // The game may still decline.

    // A good one hands the bots a ground that knows the new cover, while the
    // map being played on has not moved.
    try testing.expect(attempt(architect, .{ 1, 0, 0, 0 }));
    const top = v(-6, 5.5, 1.08 + pawn.PLAYER_HEIGHT * 0.5);
    architect.settle(true);
    try testing.expect(architect.ground() != &known);
    try testing.expect(pathing.placeAt(architect.ground().routes, top) != null);
    try testing.expectEqual(null, pathing.placeAt(known.routes, top));
    try testing.expectApproxEqAbs(@as(f32, 4), accel.traceRay(tree, math.Ray.init(v(-6, 5.5, 4), v(0, 0, -1)), 9).t, 1e-3);
    // Another match starts on the map as built.
    architect.reset();
    try testing.expectEqual(null, pathing.placeAt(architect.ground().routes, top));
}

fn attemptEdit(architect: *Architect, edit: Edit) ?additions.Refusal {
    if (architect.askEdit(&edit)) |why| return why;
    assert(architect.answer() == null);
    architect.work();
    return architect.answer().?.refusal;
}

test "architect: adds pieces to the game's map and takes them away, and says why it will not" {
    // The game's own stage and tree take part, as in `Dispatch`: what counts
    // is what a shot meets there.
    const gpa = testing.allocator;
    const pool = try gpa.create(bake.MapPool);
    defer gpa.destroy(pool);
    const tree = try gpa.create(accel.Bvh);
    defer gpa.destroy(tree);
    const stage = try gpa.create(stages.Stage);
    defer gpa.destroy(stage);
    const map = try bake.bake(pool, &yard);
    geom.buildTree(tree, map);
    stage.initInPlace(map, pool.vertices[0..map.vertices.len], pool.pieces[0..map.pieces.len], tree);
    var known = try tactics.Ground.init(gpa, map, tree);
    defer known.deinit(gpa);
    const architect = try gpa.create(Architect);
    defer gpa.destroy(architect);
    try architect.initInPlace(gpa, &known);
    defer architect.deinit(gpa);
    architect.workers = limits.EXPLORE_WORKERS;
    const Probe = struct {
        fn height(bvh: *const accel.Bvh, x: f32, y: f32) f32 {
            return 8 - accel.traceRay(bvh, math.Ray.init(v(x, y, 8), v(0, 0, -1)), 9).t;
        }
        fn move(game: *stages.Stage, from: *Architect) void {
            const plan = from.answer().?;
            if (plan.added) |*new| game.adopt(&from.stage, new.slot);
            game.jump(&plan.layout);
            from.settle(true);
        }
    };

    const original = try gpa.dupe(geom.Vertex, map.vertices);
    defer gpa.free(original);

    // From these steps the wall of the yard is one jump away.
    try testing.expectEqual(.escape, attemptEdit(architect, .{ .add = additions.Shape.steps.at(v(5.8, 0, 0), .x) }));
    architect.settle(false);
    // It fills the doorway, and the room behind it has no other.
    var plug = additions.Shape.wall.at(v(0, -2.75, 0), .y);
    plug.blocks[0].box = .{ .min = v(-1, -3, 0), .max = v(1, -2.5, 4) };
    plug.count = 1;
    try testing.expectEqual(.blocked, attemptEdit(architect, .{ .add = plug }));
    architect.settle(false);
    // Refusals leave the game's map alone, and the slot free.
    try testing.expectApproxEqAbs(@as(f32, 0), Probe.height(tree, 7, 0), 1e-3);

    try testing.expectEqual(null, attemptEdit(architect, .{ .add = additions.Shape.cover.at(v(5, -6, 0), .y) }));
    Probe.move(stage, architect);
    try testing.expectApproxEqAbs(@as(f32, 1.1), Probe.height(tree, 5, -6), 1e-3);
    try testing.expect(pathing.placeAt(architect.ground().routes, v(5, -6, 1.1 + pawn.PLAYER_HEIGHT * 0.5)) != null);
    try testing.expectEqual(null, attemptEdit(architect, .{ .add = additions.Shape.wall.at(v(-5, -6, 0), .y) }));
    Probe.move(stage, architect);
    try testing.expectApproxEqAbs(@as(f32, 2.7), Probe.height(tree, -5, -6), 0.05);
    try testing.expectApproxEqAbs(@as(f32, 1.1), Probe.height(tree, 5, -6), 1e-3);
    try testing.expectEqual(.slots, attemptEdit(architect, .{ .add = additions.Shape.cover.at(v(0, -7, 0), .x) }));

    try testing.expectEqual(null, attemptEdit(architect, .{ .remove = 0 }));
    Probe.move(stage, architect);
    try testing.expectApproxEqAbs(@as(f32, 0), Probe.height(tree, 5, -6), 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 2.7), Probe.height(tree, -5, -6), 0.05);
    try testing.expectEqual(.slots, attemptEdit(architect, .{ .remove = 0 }));
    // The slot takes another shape at another place.
    try testing.expectEqual(null, attemptEdit(architect, .{ .add = additions.Shape.cover.at(v(5, 0, 0), .x) }));
    Probe.move(stage, architect);
    try testing.expectApproxEqAbs(@as(f32, 1.1), Probe.height(tree, 5, 0), 1e-3);

    // The next match starts without any of it, down to what lies under the
    // floor. Otherwise a replay would begin on a different map.
    stage.restore();
    architect.reset();
    for ([_][]const geom.Vertex{ map.vertices, architect.map.vertices }) |vertices| {
        for (original, vertices) |*before, *after| try testing.expectEqual(before.*, after.*);
    }
    for ([_][2]f32{ .{ 5, 0 }, .{ -5, -6 } }) |spot| {
        try testing.expectApproxEqAbs(@as(f32, 0), Probe.height(tree, spot[0], spot[1]), 1e-3);
        try testing.expectApproxEqAbs(@as(f32, 0), Probe.height(architect.bvh, spot[0], spot[1]), 1e-3);
    }
}
