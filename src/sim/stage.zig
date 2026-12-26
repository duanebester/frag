//! Moves the parts of a map during play, from one layout to another.
//!
//! A layout says which state every part is in, so any of them can change at
//! once and the rest stay put. There is one collision mesh and one tree over
//! it. A move rewrites the vertices of the pieces that travel and refits the
//! tree around them each tick, so shots, players and bots always meet the map as it is now.
//! Everything that holds the map or its tree keeps the same pointer.
//!
//! It also fills the slots a map keeps for additions (`geom/addition.zig`).
//! That happens under the floor. Rising and sinking are moves like any other.
//!
//! Nobody is ever crushed. People standing on a piece ride it, people in
//! its way are pushed, and if that would leave someone inside a wall the
//! whole move waits, like an elevator door.

const std = @import("std");
const assert = std.debug.assert;

const accel = @import("../core/bvh.zig");
const additions = @import("../geom/addition.zig");
const capsule = @import("../core/capsule.zig");
const decal = @import("decal_ring.zig");
const geom = @import("../geom/comptime.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const pawn = @import("../game/player.zig");
const peers = @import("peer_players.zig");
const snapshot = @import("../core/snapshot.zig");

const HZ = limits.SIM_HZ;
/// The pieces crack open this far and wait, which warns everyone on them.
const CRACK: f32 = 0.02;
const CRACK_TICKS: u32 = HZ * 3 / 10;
pub const WARNING_TICKS: u32 = HZ * 3 / 2;
pub const SLIDE_TICKS: u32 = HZ * 5 / 2;
pub const MOVE_TICKS: u32 = WARNING_TICKS + SLIDE_TICKS;
/// Sounds repeat this often: an alarm, then the grinding of the slide.
const ALARM_EVERY_TICKS: u32 = HZ / 2;
const GRIND_EVERY_TICKS: u32 = HZ * 2 / 5;
pub const SOUND_ID_ALARM: u8 = 6;
pub const SOUND_ID_GRIND: u8 = 7;
/// Below the footfalls of a firefight nothing matters more than this.
const SOUND_PRIORITY: u8 = 255;
/// How far under the feet a piece still carries someone.
pub const FOOTING_M: f32 = 0.12;
/// How fast a slanted top slides people off, in metres per second.
const SHED_M_S: f32 = 3;
/// A piece this close to someone may touch them. More than any piece moves
/// in a tick.
const REACH_MARGIN_M: f32 = 0.2;
/// The same for a bullet hole, which looks 0.1 m around for its wall.
const MARK_MARGIN_M: f32 = 0.2;

/// Everyone and everything that moves with the map.
pub const Riders = struct {
    host: *pawn.Player,
    peer_players: ?*peers.PeerPlayers,
    decals: *decal.DecalRing,
};

/// ~95 KiB. Heap-allocate it.
pub const Stage = struct {
    map: *const geom.BakedMap,
    bvh: *accel.Bvh,
    /// The moving vertices, inside the map's own.
    vertices: []geom.Vertex,
    /// The map's own pieces, writable. Only slots ever change.
    pieces: []geom.Piece,
    /// How many of them are slots, at the end.
    slot_count: u32,
    /// The slots' vertices while empty.
    parked: [limits.MAX_ADDITIONS][additions.SLOT_VERTICES]geom.Vertex,
    /// Whether any slot is not as the map was built.
    altered: bool,
    /// Those vertices as built.
    built: [limits.MAX_PIECE_VERTICES]math.Vec3,
    /// Each piece's two far corners as built.
    corners: [limits.MAX_MAP_PIECES][2]math.Vec3,
    /// The layouts the last move went between. Once it is over the map is
    /// in `target`.
    source: geom.Layout,
    target: geom.Layout,
    /// How far along that move is, 0 to 1.
    progress: f32,
    /// The same one tick earlier, for drawing between ticks.
    progress_before: f32,
    /// Ticks into the current move; `MOVE_TICKS` when none is running.
    elapsed: u32,
    /// Ticks spent waiting for someone to get out of the way.
    waited: u32,

    /// `vertices` and `pieces` are the map's, writable. The pieces must be where they were built.
    pub fn initInPlace(self: *Stage, map: *const geom.BakedMap, vertices: []geom.Vertex, pieces: []geom.Piece, bvh: *accel.Bvh) void {
        assert(map.pieces.len > 0);
        assert(vertices.ptr == map.vertices.ptr);
        assert(pieces.ptr == map.pieces.ptr);
        const first = map.pieces[0].first_vertex;
        self.map = map;
        self.bvh = bvh;
        self.vertices = vertices[first..map.vertices.len];
        self.pieces = pieces;
        assert(self.vertices.len <= self.built.len);
        for (self.built[0..self.vertices.len], self.vertices) |*built, vertex| built.* = vertex.position;
        assert(map.pieces.len <= self.corners.len);
        for (0..map.pieces.len) |index| self.measure(@intCast(index));
        const slots = map.slots();
        self.slot_count = @intCast(slots.len);
        for (slots, self.parked[0..slots.len]) |*slot, *parked| parked.* = self.vertices[slot.first_vertex - first ..][0..additions.SLOT_VERTICES].*;
        self.altered = false;
        self.source = geom.AS_BUILT;
        self.target = geom.AS_BUILT;
        self.progress = 1;
        self.progress_before = 1;
        self.elapsed = MOVE_TICKS;
        self.waited = 0;
    }

    /// Note a piece's far corners.
    fn measure(self: *Stage, index: u32) void {
        const piece = &self.map.pieces[index];
        assert(piece.vertex_count > 0);
        const own = self.built[piece.first_vertex - self.map.pieces[0].first_vertex ..][0..piece.vertex_count];
        var corners = [2]math.Vec3{ own[0], own[0] };
        for (own) |position| corners = .{ corners[0].min(position), corners[1].max(position) };
        assert(corners[0].isFinite());
        self.corners[index] = corners;
    }

    /// The part a slot moves as, whose state 1 is standing.
    pub fn slotPart(slot: u32) u32 {
        assert(slot < limits.MAX_ADDITIONS);
        return limits.MAX_MAP_PARTS + slot;
    }

    fn slotPiece(self: *const Stage, slot: u32) u32 {
        assert(slot < self.slot_count);
        const index = self.map.pieces.len - self.slot_count + slot;
        assert(self.map.pieces[index].slot().? == slot);
        return @intCast(index);
    }

    /// Lay `what` ready under the floor. Only for an empty slot, between
    /// moves. The tree keeps its shape from before, so build it again.
    pub fn fill(self: *Stage, slot: u32, what: *const additions.Addition) void {
        var shape: [additions.SLOT_VERTICES]geom.Vertex = undefined;
        what.write(&shape);
        self.lay(slot, &shape, .{ .rise = what.rise(), .sheds = what.sheds });
        self.altered = true;
        assert(self.offset(&self.map.pieces[self.slotPiece(slot)], 1).lengthSquared() == 0);
    }

    fn lay(self: *Stage, slot: u32, shape: *const [additions.SLOT_VERTICES]geom.Vertex, options: struct { rise: f32, sheds: math.Vec3 }) void {
        assert(!self.moving());
        assert(self.target[slotPart(slot)] == 0);
        const index = self.slotPiece(slot);
        const piece = &self.pieces[index];
        piece.offsets = @splat(math.Vec3.zero);
        piece.offsets[1] = math.Vec3.init(0, 0, options.rise);
        piece.sheds = options.sheds;
        const first = piece.first_vertex - self.map.pieces[0].first_vertex;
        @memcpy(self.vertices[first..][0..shape.len], shape);
        for (self.built[first..][0..shape.len], shape) |*built, vertex| built.* = vertex.position;
        self.measure(index);
    }

    /// Take over an addition that `trial` holds, a stage over a copy of this
    /// map, together with the tree built for it. Quick enough for a tick.
    pub fn adopt(self: *Stage, trial: *const Stage, slot: u32) void {
        assert(trial != self);
        assert(trial.vertices.len == self.vertices.len);
        const piece = &trial.map.pieces[trial.slotPiece(slot)];
        const first = piece.first_vertex - trial.map.pieces[0].first_vertex;
        var shape: [additions.SLOT_VERTICES]geom.Vertex = trial.vertices[first..][0..additions.SLOT_VERTICES].*;
        for (&shape, trial.built[first..][0..shape.len]) |*vertex, built| vertex.position = built;
        self.lay(slot, &shape, .{ .rise = piece.offsets[1].z(), .sheds = piece.sheds });
        self.altered = true;
        accel.copyShape(self.bvh, trial.bvh);
        self.place(1);
    }

    /// Back to the map as built, with every slot empty.
    pub fn restore(self: *Stage) void {
        self.jump(&geom.AS_BUILT);
        self.waited = 0;
        if (!self.altered) return;
        for (self.parked[0..self.slot_count], 0..) |*shape, slot| self.lay(@intCast(slot), shape, .{ .rise = 0, .sheds = math.Vec3.zero });
        // Built the same way every time, so that a replay meets the same tree.
        geom.buildTree(self.bvh, self.map);
        self.altered = false;
        assert(!self.moving());
    }

    pub fn moving(self: *const Stage) bool {
        assert(self.elapsed <= MOVE_TICKS);
        return self.elapsed < MOVE_TICKS;
    }

    /// Start sliding to `layout`. Only between moves.
    pub fn send(self: *Stage, layout: *const geom.Layout) void {
        assert(!self.moving());
        assert(!std.meta.eql(layout.*, self.target));
        self.source = self.target;
        self.target = layout.*;
        self.progress = 0;
        self.progress_before = 0;
        self.elapsed = 0;
        self.waited = 0;
        var ranges: [limits.MAX_MAP_PIECES]accel.TriRange = undefined;
        var count: u32 = 0;
        for (self.map.pieces) |*piece| {
            if (self.source[piece.part] == self.target[piece.part]) continue;
            ranges[count] = .{ .first = @divExact(piece.first_index, 3), .count = @divExact(piece.index_count, 3) };
            count += 1;
        }
        accel.watch(self.bvh, ranges[0..count]);
    }

    /// Put the map in `layout` at once, with nobody around.
    pub fn jump(self: *Stage, layout: *const geom.Layout) void {
        self.source = layout.*;
        self.target = layout.*;
        self.progress_before = 1;
        self.elapsed = MOVE_TICKS;
        self.place(1);
        assert(!self.moving());
    }

    /// Where a piece stands, from where it was built, `progress` of the way
    /// through the move.
    pub fn offset(self: *const Stage, piece: *const geom.Piece, progress: f32) math.Vec3 {
        assert(progress >= 0);
        assert(progress <= 1);
        const from = piece.offsets[self.source[piece.part]];
        // Exact at both ends, or a map would creep a little with every move.
        if (progress == 1) return piece.offsets[self.target[piece.part]];
        return from.add(self.travel(piece).scale(progress));
    }

    /// How a piece carries whoever stands on it while the move gets `moved`
    /// further, which takes `ticks`.
    pub fn ride(self: *const Stage, piece: *const geom.Piece, moved: f32, ticks: f32) math.Vec3 {
        assert(moved >= 0);
        assert(ticks > 0);
        const travelled = self.travel(piece).scale(moved);
        if (travelled.lengthSquared() == 0) return travelled;
        return travelled.add(piece.sheds.scale(SHED_M_S * ticks / HZ));
    }

    /// All a piece travels in this move. Zero when its part stays put.
    pub fn travel(self: *const Stage, piece: *const geom.Piece) math.Vec3 {
        assert(self.source[piece.part] < limits.MAX_PART_STATES);
        assert(self.target[piece.part] < limits.MAX_PART_STATES);
        return piece.offsets[self.target[piece.part]].sub(piece.offsets[self.source[piece.part]]);
    }

    /// Put every piece `progress` of the way through the move.
    pub fn place(self: *Stage, progress: f32) void {
        assert(progress >= 0);
        assert(progress <= 1);
        for (self.map.pieces) |*piece| self.placePiece(piece, progress);
        const first_index = self.map.pieces[0].first_index;
        accel.refit(self.bvh, @divExact(first_index, 3), @intCast(@divExact(self.map.indices.len - first_index, 3)));
        self.progress = progress;
    }

    fn placePiece(self: *Stage, piece: *const geom.Piece, progress: f32) void {
        assert(piece.vertex_count > 0);
        const first = piece.first_vertex - self.map.pieces[0].first_vertex;
        const at = self.offset(piece, progress);
        assert(at.isFinite());
        for (self.vertices[first..][0..piece.vertex_count], self.built[first..][0..piece.vertex_count]) |*vertex, built| {
            vertex.position = built.add(at);
        }
    }

    /// The same as `place` during a move, when all that stays put is in
    /// place already.
    fn slide(self: *Stage, progress: f32) void {
        assert(self.moving());
        assert(progress <= 1);
        // The pieces wait between the crack and the slide.
        if (progress == self.progress) return;
        for (self.map.pieces) |*piece| {
            if (self.source[piece.part] != self.target[piece.part]) self.placePiece(piece, progress);
        }
        accel.refitWatched(self.bvh);
        self.progress = progress;
    }

    /// Advance a tick. Returns the sound to play, if any.
    pub fn step(self: *Stage, riders: *const Riders) ?snapshot.AudioEvent {
        self.progress_before = self.progress;
        if (!self.moving()) return null;
        const before = self.progress;
        const next = progressAt(self.elapsed + 1);
        assert(next >= before);

        // Find who rides what before anything moves.
        var crew: Crew = .{ .count = 0 };
        crew.add(self, riders.host);
        if (riders.peer_players) |all| for (&all.players, all.state) |*player, state| {
            if (state == .active) crew.add(self, player);
        };
        const marks = riders.decals.decals[0..riders.decals.count];
        var carried: [limits.MAX_DECALS]math.Vec3 = undefined;
        for (marks, carried[0..marks.len]) |*mark, *motion| {
            motion.* = math.Vec3.zero;
            // Late in a fight there are hundreds, nearly all far away.
            if (!self.nearMover(mark.position, math.Vec3.init(MARK_MARGIN_M, MARK_MARGIN_M, MARK_MARGIN_M))) continue;
            const carrier = self.pieceUnder(mark.position.add(mark.normal.scale(0.05)), mark.normal.neg(), 0.1);
            if (carrier) |piece| motion.* = self.travel(piece).scale(next - before);
        }

        self.slide(next);
        if (!crew.settle(self, next - before)) {
            self.slide(before);
            crew.restore();
            self.waited += 1;
            return null;
        }
        for (marks, carried[0..marks.len]) |*mark, motion| mark.position = mark.position.add(motion);
        self.elapsed += 1;
        return self.sound();
    }

    /// Whether a moving piece is near enough to touch someone at `position`.
    fn reaches(self: *const Stage, position: math.Vec3) bool {
        const wide = pawn.PLAYER_RADIUS + REACH_MARGIN_M;
        assert(position.isFinite());
        return self.nearMover(position, math.Vec3.init(wide, wide, pawn.PLAYER_HEIGHT * 0.5 + REACH_MARGIN_M));
    }

    /// Whether a box of `size` to each side of `position` meets the box
    /// around a moving piece.
    fn nearMover(self: *const Stage, position: math.Vec3, size: math.Vec3) bool {
        assert(size.isFinite());
        assert(self.map.pieces.len > 0);
        for (self.map.pieces, self.corners[0..self.map.pieces.len]) |*piece, corners| {
            // One that stays put cannot squeeze anyone.
            if (self.source[piece.part] == self.target[piece.part]) continue;
            const at = self.offset(piece, self.progress);
            const low = corners[0].add(at).sub(size);
            const high = corners[1].add(at).add(size);
            const across = position.x() >= low.x() and position.x() <= high.x() and position.y() >= low.y() and position.y() <= high.y();
            if (across and position.z() >= low.z() and position.z() <= high.z()) return true;
        }
        return false;
    }

    fn sound(self: *const Stage) ?snapshot.AudioEvent {
        assert(self.elapsed > 0);
        const tick = self.elapsed - 1;
        const warning = tick < WARNING_TICKS;
        const every = if (warning) ALARM_EVERY_TICKS else GRIND_EVERY_TICKS;
        const since = if (warning) tick else tick - WARNING_TICKS;
        if (since % every != 0) return null;
        const at = self.sounding(@divExact(since, every));
        assert(at.isFinite());
        return .{
            .sound_id = if (warning) SOUND_ID_ALARM else SOUND_ID_GRIND,
            .voice_priority = SOUND_PRIORITY,
            .position_x_q15 = snapshot.quantizePos(at.x()),
            .position_y_q15 = snapshot.quantizePos(at.y()),
            .position_z_q15 = snapshot.quantizePos(at.z()),
            .tick_emitted = 0,
        };
    }

    /// Where the next sound comes from. The moving pieces take turns, so
    /// that everyone hears the one near them.
    fn sounding(self: *const Stage, turn: u32) math.Vec3 {
        assert(!std.meta.eql(self.source, self.target));
        var movers: [limits.MAX_MAP_PIECES]u32 = undefined;
        var count: u32 = 0;
        for (self.map.pieces, 0..) |*piece, index| {
            if (self.source[piece.part] == self.target[piece.part]) continue;
            movers[count] = @intCast(index);
            count += 1;
        }
        assert(count > 0);
        const index = movers[turn % count];
        const middle = self.corners[index][0].add(self.corners[index][1]).scale(0.5);
        return middle.add(self.offset(&self.map.pieces[index], self.progress));
    }

    /// The piece that takes someone at `position` along, if there is one.
    pub fn carrierOf(self: *const Stage, position: math.Vec3) ?*const geom.Piece {
        assert(position.isFinite());
        const half = pawn.PLAYER_HEIGHT * 0.5;
        if (self.pieceUnder(position, math.Vec3.z_axis.neg(), half + FOOTING_M)) |piece| return piece;
        // Someone hanging over the end of a slanted top is held by its edge,
        // where the ray misses. It has to shed them too.
        const feet = position.z() - half;
        for (self.map.pieces, self.corners[0..self.map.pieces.len]) |*piece, corners| {
            if (piece.sheds.lengthSquared() == 0) continue;
            if (self.source[piece.part] == self.target[piece.part]) continue;
            const at = self.offset(piece, self.progress);
            const low = corners[0].add(at);
            const high = corners[1].add(at);
            if (feet < high.z() - pawn.PLAYER_HEIGHT * 0.5 or feet > high.z() + FOOTING_M) continue;
            const over_x = position.x() > low.x() - pawn.PLAYER_RADIUS and position.x() < high.x() + pawn.PLAYER_RADIUS;
            if (over_x and position.y() > low.y() - pawn.PLAYER_RADIUS and position.y() < high.y() + pawn.PLAYER_RADIUS) return piece;
        }
        return null;
    }

    /// The piece a short ray meets first, if it meets one.
    pub fn pieceUnder(self: *const Stage, from: math.Vec3, way: math.Vec3, reach_m: f32) ?*const geom.Piece {
        assert(from.isFinite());
        assert(reach_m > 0);
        const hit = accel.traceRay(self.bvh, math.Ray.init(from, way), reach_m);
        if (!hit.hit) return null;
        for (self.map.pieces) |*piece| {
            const index = hit.tri_id * 3;
            if (index >= piece.first_index and index < piece.first_index + piece.index_count) return piece;
        }
        return null;
    }
};

const Crew = struct {
    const MAX: u32 = limits.MAX_NET_PLAYERS + 1;
    const Member = struct { player: *pawn.Player, position: math.Vec3, carrier: ?*const geom.Piece };

    count: u32,
    members: [MAX]Member = undefined,

    fn add(self: *Crew, stage: *const Stage, player: *pawn.Player) void {
        assert(self.count < MAX);
        assert(player.position.isFinite());
        // Rising through the air is a jump, not a ride.
        const carrier = if (player.velocity.z() > 0) null else stage.carrierOf(player.position);
        self.members[self.count] = .{ .player = player, .position = player.position, .carrier = carrier };
        self.count += 1;
    }

    /// Carry and push everyone. False when someone has nowhere to go.
    fn settle(self: *Crew, stage: *const Stage, progress: f32) bool {
        const bvh = stage.bvh;
        assert(@abs(progress) <= 1);
        assert(self.count > 0);
        for (self.members[0..self.count]) |*member| {
            const ride = if (member.carrier) |piece| stage.ride(piece, progress, 1) else math.Vec3.zero;
            // A tight corner of the map can wedge someone just as two
            // pieces would. Out of reach of them, that is no reason to
            // wait: one person there used to stop the map for good.
            if (member.carrier == null and !stage.reaches(member.position)) continue;
            member.player.position = shove(member.position, ride, bvh) orelse return false;
        }
        return true;
    }

    fn restore(self: *Crew) void {
        assert(self.count <= MAX);
        for (self.members[0..self.count]) |*member| {
            assert(member.position.isFinite());
            member.player.position = member.position;
        }
    }
};

/// Where someone ends up when what carries them moves by `ride` and
/// everything else pushes them out of its way. Null when they have nowhere
/// to go.
pub fn shove(position: math.Vec3, ride: math.Vec3, bvh: *const accel.Bvh) ?math.Vec3 {
    const settled = push(position, ride, bvh).position;
    assert(settled.isFinite());
    // Two walls closing in push back and forth and never let go.
    if (push(settled, math.Vec3.zero, bvh).iterations_used == capsule.MAX_PUSH_ITERATIONS) return null;
    return settled;
}

fn push(position: math.Vec3, motion: math.Vec3, bvh: *const accel.Bvh) capsule.MoveResult {
    assert(position.isFinite());
    assert(motion.isFinite());
    return capsule.moveAndSlide(position, motion, pawn.PLAYER_HEIGHT, pawn.PLAYER_RADIUS, bvh);
}

/// How far along a move is after `elapsed` ticks.
fn progressAt(elapsed: u32) f32 {
    assert(elapsed <= MOVE_TICKS);
    const travelled = if (elapsed <= WARNING_TICKS)
        CRACK * ease(elapsed, CRACK_TICKS)
    else
        CRACK + (1 - CRACK) * ease(elapsed - WARNING_TICKS, SLIDE_TICKS);
    assert(travelled <= 1);
    return travelled;
}

fn ease(elapsed: u32, whole: u32) f32 {
    assert(whole > 0);
    const t = @min(1, @as(f32, @floatFromInt(elapsed)) / @as(f32, @floatFromInt(whole)));
    assert(t >= 0);
    return t * t * (3 - 2 * t);
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;
const bake = @import("../geom/bake.zig");
const v = math.Vec3.init;

/// A floor, a platform that slides along x toward a wall, and two blocks
/// that rise out of the floor. The second is a wall that sheds people. The platform stops half a metre short of
/// the wall, less than a player is wide.
const yard: bake.MapDesc = .{
    .brushes = &.{
        .{ .box = .{ .min = v(-10, -10, -0.5), .max = v(10, 10, 0) } },
        .{ .box = .{ .min = v(6.5, -10, 0), .max = v(7, 10, 4) } },
        // A gap far from the pieces, narrower than a player.
        .{ .box = .{ .min = v(-10, -6, 0), .max = v(-9.5, -3, 4) } },
        .{ .box = .{ .min = v(-8.8, -6, 0), .max = v(-8.3, -3, 4) } },
    },
    .spawns = &.{v(-8, -8, 1)},
    .sun_dir = v(0, 0.6, -0.8),
    .parts = &.{
        .{ .name = "platform", .states = &.{ .{ .name = "near", .note = "" }, .{ .name = "far", .note = "" }, .{ .name = "aside", .note = "" } }, .pieces = &.{
            .{ .offsets = &.{ v(4, 0, 0), v(0, 5, 0) }, .brushes = &.{.{ .box = .{ .min = v(-2, -2, 0.02), .max = v(2, 2, 1) } }} },
        } },
        .{ .name = "block", .states = &.{ .{ .name = "down", .note = "" }, .{ .name = "up", .note = "" } }, .pieces = &.{
            .{ .offsets = &.{v(0, 0, 1.52)}, .brushes = &.{.{ .box = .{ .min = v(-6, 4, -1.52), .max = v(-4, 6, -0.02) } }} },
        } },
        .{ .name = "wall", .states = &.{ .{ .name = "down", .note = "" }, .{ .name = "up", .note = "" } }, .pieces = &.{
            .{ .offsets = &.{v(0, 0, 3.02)}, .sheds = v(1, 0, 0), .brushes = &.{.{ .box = .{ .min = v(-5.2, -4, -3.02), .max = v(-4.8, -2, -0.02) } }} },
        } },
    },
};

fn layoutOf(platform: u8, block: u8) geom.Layout {
    var layout = geom.AS_BUILT;
    layout[0] = platform;
    layout[1] = block;
    return layout;
}

const Rig = struct {
    pool: bake.MapPool,
    bvh: accel.Bvh,
    stage: Stage,
    host: pawn.Player,
    decals: decal.DecalRing,

    fn init() !*Rig {
        const self = try testing.allocator.create(Rig);
        errdefer testing.allocator.destroy(self);
        const map = try bake.bake(&self.pool, &yard);
        geom.buildTree(&self.bvh, map);
        self.stage.initInPlace(map, self.pool.vertices[0..map.vertices.len], self.pool.pieces[0..map.pieces.len], &self.bvh);
        pawn.initInPlace(&self.host, v(-8, -8, 1), 0);
        decal.initInPlace(&self.decals);
        return self;
    }

    /// One tick in the order `tick.tickOnce` uses, standing still.
    fn step(self: *Rig) void {
        _ = self.stage.step(&.{ .host = &self.host, .peer_players = null, .decals = &self.decals });
        pawn.update(&self.host, &@import("../game/input_state.zig").zero_command, 1.0 / @as(f32, HZ), &self.bvh);
    }

    fn stand(self: *Rig, position: math.Vec3) void {
        self.host.position = position;
        for (0..HZ) |_| self.step();
        assert(self.host.on_ground);
    }
};

test "stage: people and bullet holes ride a piece out and back" {
    const rig = try Rig.init();
    defer testing.allocator.destroy(rig);
    rig.stand(v(0.5, 1, 1.95));
    const start = rig.host.position;
    decal.push(&rig.decals, .{ .position = v(2, 0, 0.5), .normal = v(1, 0, 0), .color = 0, .radius_metres = 0.05, .tick_spawned = 0 });
    decal.push(&rig.decals, .{ .position = v(-9, 0, 0), .normal = v(0, 0, 1), .color = 0, .radius_metres = 0.05, .tick_spawned = 0 });

    for ([_]f32{ 4, 0 }, [_]u8{ 1, 0 }) |offset, state| {
        rig.stage.send(&layoutOf(state, 0));
        for (0..MOVE_TICKS) |_| rig.step();
        try testing.expect(!rig.stage.moving());
        try testing.expectApproxEqAbs(start.x() + offset, rig.host.position.x(), 0.01);
        try testing.expectApproxEqAbs(start.y(), rig.host.position.y(), 0.01);
        try testing.expectApproxEqAbs(start.z(), rig.host.position.z(), 0.01);
        try testing.expectApproxEqAbs(2 + offset, rig.decals.decals[0].position.x(), 0.01);
        try testing.expectApproxEqAbs(-9, rig.decals.decals[1].position.x(), 1e-6);
        // Shots stop at the platform where it is now, not where it was.
        const hit = accel.traceRay(&rig.bvh, math.Ray.init(v(offset, -9, 0.5), v(0, 1, 0)), 20);
        try testing.expectApproxEqAbs(@as(f32, 7), hit.t, 1e-3);
    }
}

test "stage: rising cover lifts whoever stands on it" {
    const rig = try Rig.init();
    defer testing.allocator.destroy(rig);
    rig.stand(v(-5, 5, 0.95));
    rig.stage.send(&layoutOf(1, 1));
    for (0..MOVE_TICKS) |_| rig.step();
    try testing.expectApproxEqAbs(@as(f32, 1.5 + 0.9), rig.host.position.z(), 0.01);
}

test "stage: a rising wall sheds whoever stands on it, or they could leave a roof from its top" {
    const rig = try Rig.init();
    defer testing.allocator.destroy(rig);
    rig.stand(v(-5, -3, 0.95));
    var layout = geom.AS_BUILT;
    layout[2] = 1;
    rig.stage.send(&layout);
    for (0..MOVE_TICKS + HZ) |_| rig.step();
    try testing.expect(!rig.stage.moving());
    try testing.expect(rig.host.position.x() > -4.8);
    try testing.expectApproxEqAbs(@as(f32, 0.9), rig.host.position.z(), 0.01);
}

test "stage: a move waits rather than crush someone, then finishes" {
    const rig = try Rig.init();
    defer testing.allocator.destroy(rig);
    rig.stand(v(6.05, 0, 0.95)); // Against the wall, in the platform's way.
    rig.stage.send(&layoutOf(1, 1));
    for (0..2 * MOVE_TICKS) |_| rig.step();
    try testing.expect(rig.stage.moving());
    try testing.expect(rig.stage.waited > HZ);
    try testing.expectApproxEqAbs(@as(f32, 6.05), rig.host.position.x(), 0.06);
    // Out of the way, the platform carries on.
    rig.host.position = v(-8, -8, 0.95);
    for (0..MOVE_TICKS) |_| rig.step();
    try testing.expect(!rig.stage.moving());
    try testing.expectEqual(@as(f32, 1), rig.stage.progress);
}

test "stage: someone wedged far from every piece does not hold it up" {
    const rig = try Rig.init();
    defer testing.allocator.destroy(rig);
    rig.host.position = v(-9.15, -4.5, 0.95);
    // The gap does wedge them, or this would prove nothing.
    try testing.expectEqual(capsule.MAX_PUSH_ITERATIONS, push(rig.host.position, math.Vec3.zero, &rig.bvh).iterations_used);
    rig.stage.send(&layoutOf(1, 1));
    for (0..MOVE_TICKS) |_| rig.step();
    try testing.expect(!rig.stage.moving());
    try testing.expectEqual(0, rig.stage.waited);
}

test "stage: one part changes while the rest stay, straight from any state to any other" {
    const rig = try Rig.init();
    defer testing.allocator.destroy(rig);
    const exact = try testing.allocator.create(accel.Bvh);
    defer testing.allocator.destroy(exact);
    // Height of whatever lies under a spot.
    const Probe = struct {
        fn height(bvh: *const accel.Bvh, x: f32, y: f32) f32 {
            return 8 - accel.traceRay(bvh, math.Ray.init(v(x, y, 8), v(0, 0, -1)), 20).t;
        }
    };
    for ([_]geom.Layout{ layoutOf(1, 0), layoutOf(2, 0), layoutOf(2, 1), layoutOf(0, 1) }) |layout| {
        const before = rig.stage.target;
        rig.stage.send(&layout);
        for (0..MOVE_TICKS) |_| {
            rig.step();
            // Following only what moves must leave the tree a full refit
            // would, or shots go through a piece that has moved on.
            @memcpy(std.mem.asBytes(exact), std.mem.asBytes(&rig.bvh));
            const first = @divExact(rig.stage.map.pieces[0].first_index, 3);
            accel.refit(exact, first, exact.tri_count - first);
            for (exact.nodes[0..exact.node_count], rig.bvh.nodes[0..exact.node_count]) |want, got| try testing.expectEqual(want, got);
            const block = Probe.height(&rig.bvh, -5, 5);
            if (layout[1] == before[1]) try testing.expectApproxEqAbs(@as(f32, if (layout[1] == 1) 1.5 else 0), block, 1e-3);
        }
        try testing.expect(!rig.stage.moving());
        for ([_][2]f32{ .{ 0, -1 }, .{ 4, 0 }, .{ 0, 6 } }, 0..) |spot, state| {
            const there: f32 = if (layout[0] == state) 1 else 0;
            // The states overlap, so look where only one of them reaches.
            const x = spot[0] + @as(f32, if (state == 1) 1.5 else -1.5);
            try testing.expectApproxEqAbs(there, Probe.height(&rig.bvh, x, spot[1]), 1e-3);
        }
    }
}

test "stage: an addition is refused for what stands in the way now, what would later, and a side's own ground" {
    const pool = try testing.allocator.create(bake.MapPool);
    defer testing.allocator.destroy(pool);
    const tree = try testing.allocator.create(accel.Bvh);
    defer testing.allocator.destroy(tree);
    const stage = try testing.allocator.create(Stage);
    defer testing.allocator.destroy(stage);
    const map = try bake.bake(pool, &@import("../maps/skyline.zig").shifting);
    geom.buildTree(tree, map);
    stage.initInPlace(map, pool.vertices[0..map.vertices.len], pool.pieces[0..map.pieces.len], tree);

    const Case = struct { shape: additions.Shape, spot: math.Vec3, facing: geom.RisingAxis = .x, expected: ?additions.Refusal };
    for ([_]Case{
        .{ .shape = .cover, .spot = v(5, -8.8, 0), .expected = null },
        // Under the bridge there is room for cover but not for a deck.
        .{ .shape = .cover, .spot = v(0.2, 7.5, 0), .expected = null },
        .{ .shape = .bridge, .spot = v(-3, 7.5, 0), .expected = .blocked },
        // The drum stands there.
        .{ .shape = .cover, .spot = v(0, -2, 0), .expected = .blocked },
        // Only a wall that is still down does, and it may come up.
        .{ .shape = .cover, .spot = v(3.6, -6.3, 0), .expected = .blocked },
        .{ .shape = .cover, .spot = v(-22, -8.5, 0), .expected = .base },
        .{ .shape = .cover, .spot = v(80, 0, 0), .expected = .outside },
    }) |case| {
        const what = case.shape.at(case.spot, case.facing);
        try testing.expectEqual(case.expected, what.misfit(map, stage.corners[0..map.pieces.len], &geom.AS_BUILT));
    }
    // Standing flush against the pylon of the bridge is fine.
    var flush = additions.Shape.cover.at(v(5, 5.7, 0), .x);
    flush.blocks[0].box = .{ .min = v(5, 5.35, 0), .max = v(7.4, 6.1, 1.1) };
    try testing.expectEqual(null, flush.misfit(map, stage.corners[0..map.pieces.len], &geom.AS_BUILT));

    var bad = additions.Shape.cover.at(v(5, -8.8, 0), .x);
    bad.blocks[0].box.max = v(std.math.nan(f32), 0, 1);
    try testing.expectEqual(.shape, bad.misfit(map, stage.corners[0..map.pieces.len], &geom.AS_BUILT));
    bad.count = 0;
    try testing.expectEqual(.shape, bad.misfit(map, stage.corners[0..map.pieces.len], &geom.AS_BUILT));
}
