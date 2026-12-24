//! Moves the sliding pieces of a map during play.
//!
//! There is one collision mesh and one tree over it. A move rewrites the
//! pieces' vertices and refits the tree in place each tick, so shots,
//! players and bots always meet the map as it is now. Everything that
//! holds the map or its tree keeps the same pointer.
//!
//! Nobody is ever crushed. People standing on a piece ride it, people in
//! its way are pushed, and if that would leave someone inside a wall the
//! whole move waits, like an elevator door.

const std = @import("std");
const assert = std.debug.assert;

const accel = @import("../core/bvh.zig");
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
const SLIDE_TICKS: u32 = HZ * 5 / 2;
pub const MOVE_TICKS: u32 = WARNING_TICKS + SLIDE_TICKS;
/// Sounds repeat this often: an alarm, then the grinding of the slide.
const ALARM_EVERY_TICKS: u32 = HZ / 2;
const GRIND_EVERY_TICKS: u32 = HZ * 2 / 5;
pub const SOUND_ID_ALARM: u8 = 6;
pub const SOUND_ID_GRIND: u8 = 7;
/// Below the footfalls of a firefight nothing matters more than this.
const SOUND_PRIORITY: u8 = 255;
/// How far under the feet a piece still carries someone.
const FOOTING_M: f32 = 0.12;
/// A piece this close to someone may touch them. More than any piece moves
/// in a tick.
const REACH_MARGIN_M: f32 = 0.2;

/// Everyone and everything that moves with the map.
pub const Riders = struct {
    host: *pawn.Player,
    peer_players: ?*peers.PeerPlayers,
    decals: *decal.DecalRing,
};

/// ~66 KiB. Heap-allocate it.
pub const Stage = struct {
    map: *const geom.BakedMap,
    bvh: *accel.Bvh,
    /// The moving vertices, inside the map's own.
    vertices: []geom.Vertex,
    rest: [limits.MAX_PIECE_VERTICES]math.Vec3,
    /// Each piece's two far corners at rest.
    corners: [limits.MAX_MAP_PIECES][2]math.Vec3,
    /// 0 with every piece at rest, 1 with all of them slid out.
    phase: f32,
    /// The phase one tick earlier, for drawing between ticks.
    phase_before: f32,
    /// Where the pieces are, or are heading.
    out: bool,
    /// Ticks into the current move; `MOVE_TICKS` when none is running.
    elapsed: u32,
    /// Ticks spent waiting for someone to get out of the way.
    waited: u32,

    /// `vertices` are the map's, writable. The pieces must be at rest.
    pub fn initInPlace(self: *Stage, map: *const geom.BakedMap, vertices: []geom.Vertex, bvh: *accel.Bvh) void {
        assert(map.pieces.len > 0);
        assert(vertices.ptr == map.vertices.ptr);
        const first = map.pieces[0].first_vertex;
        self.map = map;
        self.bvh = bvh;
        self.vertices = vertices[first..map.vertices.len];
        assert(self.vertices.len <= self.rest.len);
        for (self.rest[0..self.vertices.len], self.vertices) |*rest, vertex| rest.* = vertex.position;
        assert(map.pieces.len <= self.corners.len);
        for (map.pieces, self.corners[0..map.pieces.len]) |piece, *corners| {
            const own = self.rest[piece.first_vertex - first ..][0..piece.vertex_count];
            corners.* = .{ own[0], own[0] };
            for (own) |position| corners.* = .{ corners[0].min(position), corners[1].max(position) };
        }
        self.phase = 0;
        self.phase_before = 0;
        self.out = false;
        self.elapsed = MOVE_TICKS;
        self.waited = 0;
    }

    pub fn moving(self: *const Stage) bool {
        assert(self.elapsed <= MOVE_TICKS);
        return self.elapsed < MOVE_TICKS;
    }

    /// Slide the pieces out or back. Only between moves.
    pub fn send(self: *Stage, out: bool) void {
        assert(!self.moving());
        assert(out != self.out);
        self.out = out;
        self.elapsed = 0;
        self.waited = 0;
    }

    /// Put the pieces at `phase` with nobody around.
    pub fn place(self: *Stage, phase: f32) void {
        assert(phase >= 0);
        assert(phase <= 1);
        for (self.map.pieces) |piece| {
            const first = piece.first_vertex - self.map.pieces[0].first_vertex;
            const offset = piece.shift.scale(phase);
            for (self.vertices[first..][0..piece.vertex_count], self.rest[first..][0..piece.vertex_count]) |*vertex, rest| {
                vertex.position = rest.add(offset);
            }
        }
        const first_index = self.map.pieces[0].first_index;
        accel.refit(self.bvh, @divExact(first_index, 3), @intCast(@divExact(self.map.indices.len - first_index, 3)));
        self.phase = phase;
    }

    /// Advance a tick. Returns the sound to play, if any.
    pub fn step(self: *Stage, riders: *const Riders) ?snapshot.AudioEvent {
        self.phase_before = self.phase;
        if (!self.moving()) return null;
        const before = self.phase;
        const next = phaseAt(self.elapsed + 1, self.out);
        assert(next >= 0);

        // Find who rides what before anything moves.
        var crew: Crew = .{ .count = 0 };
        crew.add(self, riders.host);
        if (riders.peer_players) |all| for (&all.players, all.state) |*player, state| {
            if (state == .active) crew.add(self, player);
        };
        const marks = riders.decals.decals[0..riders.decals.count];
        var carried: [limits.MAX_DECALS]math.Vec3 = undefined;
        for (marks, carried[0..marks.len]) |*mark, *motion| {
            const carrier = self.pieceUnder(mark.position.add(mark.normal.scale(0.05)), mark.normal.neg(), 0.1);
            motion.* = if (carrier) |piece| piece.shift.scale(next - before) else math.Vec3.zero;
        }

        self.place(next);
        if (!crew.settle(self, next - before)) {
            self.place(before);
            crew.restore();
            self.waited += 1;
            return null;
        }
        for (marks, carried[0..marks.len]) |*mark, motion| mark.position = mark.position.add(motion);
        self.elapsed += 1;
        return self.sound();
    }

    /// Whether a piece, where it is now, is near enough to touch someone at
    /// `position`.
    fn reaches(self: *const Stage, position: math.Vec3) bool {
        assert(position.isFinite());
        assert(self.map.pieces.len > 0);
        const wide = pawn.PLAYER_RADIUS + REACH_MARGIN_M;
        const size = math.Vec3.init(wide, wide, pawn.PLAYER_HEIGHT * 0.5 + REACH_MARGIN_M);
        for (self.map.pieces, self.corners[0..self.map.pieces.len]) |piece, corners| {
            const offset = piece.shift.scale(self.phase);
            const low = corners[0].add(offset).sub(size);
            const high = corners[1].add(offset).add(size);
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
        if ((if (warning) tick else tick - WARNING_TICKS) % every != 0) return null;
        // From the first piece's nearest corner; they all move at once.
        const at = self.vertices[0].position;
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

    /// The piece a short ray meets first, if it meets one.
    fn pieceUnder(self: *const Stage, from: math.Vec3, way: math.Vec3, reach_m: f32) ?*const geom.Piece {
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
        const down = math.Vec3.z_axis.neg();
        // Rising through the air is a jump, not a ride.
        const carrier = if (player.velocity.z() > 0) null else stage.pieceUnder(player.position, down, pawn.PLAYER_HEIGHT * 0.5 + FOOTING_M);
        self.members[self.count] = .{ .player = player, .position = player.position, .carrier = carrier };
        self.count += 1;
    }

    /// Carry and push everyone. False when someone has nowhere to go.
    fn settle(self: *Crew, stage: *const Stage, progress: f32) bool {
        const bvh = stage.bvh;
        assert(@abs(progress) <= 1);
        assert(self.count > 0);
        for (self.members[0..self.count]) |*member| {
            const ride = if (member.carrier) |piece| piece.shift.scale(progress) else math.Vec3.zero;
            // A tight corner of the map can wedge someone just as two
            // pieces would. Out of reach of them, that is no reason to
            // wait: one person there used to stop the map for good.
            if (member.carrier == null and !stage.reaches(member.position)) continue;
            const settled = push(member.position, ride, bvh);
            // Two walls closing in push back and forth and never let go.
            if (push(settled.position, math.Vec3.zero, bvh).iterations_used == capsule.MAX_PUSH_ITERATIONS) return false;
            member.player.position = settled.position;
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

fn push(position: math.Vec3, motion: math.Vec3, bvh: *const accel.Bvh) capsule.MoveResult {
    assert(position.isFinite());
    assert(motion.isFinite());
    return capsule.moveAndSlide(position, motion, pawn.PLAYER_HEIGHT, pawn.PLAYER_RADIUS, bvh);
}

/// How far out the pieces are, `elapsed` ticks into a move.
fn phaseAt(elapsed: u32, out: bool) f32 {
    assert(elapsed <= MOVE_TICKS);
    const travelled = if (elapsed <= WARNING_TICKS)
        CRACK * ease(elapsed, CRACK_TICKS)
    else
        CRACK + (1 - CRACK) * ease(elapsed - WARNING_TICKS, SLIDE_TICKS);
    assert(travelled <= 1);
    return if (out) travelled else 1 - travelled;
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

/// A floor, a platform that slides along x toward a wall, and a block
/// that rises out of the floor. The platform stops half a metre short of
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
    .pieces = &.{
        .{ .shift = v(4, 0, 0), .brushes = &.{.{ .box = .{ .min = v(-2, -2, 0.02), .max = v(2, 2, 1) } }} },
        .{ .shift = v(0, 0, 1.52), .brushes = &.{.{ .box = .{ .min = v(-6, 4, -1.52), .max = v(-4, 6, -0.02) } }} },
    },
};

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
        accel.initInPlace(&self.bvh);
        accel.buildFromMesh(&self.bvh, map.vertices, map.indices);
        self.stage.initInPlace(map, self.pool.vertices[0..map.vertices.len], &self.bvh);
        pawn.initInPlace(&self.host, v(-8, -8, 0), 0);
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

    for ([_]f32{ 4, 0 }, [_]bool{ true, false }) |offset, out| {
        rig.stage.send(out);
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
    rig.stage.send(true);
    for (0..MOVE_TICKS) |_| rig.step();
    try testing.expectApproxEqAbs(@as(f32, 1.5 + 0.9), rig.host.position.z(), 0.01);
}

test "stage: a move waits rather than crush someone, then finishes" {
    const rig = try Rig.init();
    defer testing.allocator.destroy(rig);
    rig.stand(v(6.05, 0, 0.95)); // Against the wall, in the platform's way.
    rig.stage.send(true);
    for (0..2 * MOVE_TICKS) |_| rig.step();
    try testing.expect(rig.stage.moving());
    try testing.expect(rig.stage.waited > HZ);
    try testing.expectApproxEqAbs(@as(f32, 6.05), rig.host.position.x(), 0.06);
    // Out of the way, the platform carries on.
    rig.host.position = v(-8, -8, 0.95);
    for (0..MOVE_TICKS) |_| rig.step();
    try testing.expect(!rig.stage.moving());
    try testing.expectEqual(@as(f32, 1), rig.stage.phase);
}

test "stage: someone wedged far from every piece does not hold it up" {
    const rig = try Rig.init();
    defer testing.allocator.destroy(rig);
    rig.host.position = v(-9.15, -4.5, 0.95);
    // The gap does wedge them, or this would prove nothing.
    try testing.expectEqual(capsule.MAX_PUSH_ITERATIONS, push(rig.host.position, math.Vec3.zero, &rig.bvh).iterations_used);
    rig.stage.send(true);
    for (0..MOVE_TICKS) |_| rig.step();
    try testing.expect(!rig.stage.moving());
    try testing.expectEqual(0, rig.stage.waited);
}
