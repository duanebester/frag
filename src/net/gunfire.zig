//! Other people's shots on an online client.
//!
//! The server does not send shots. It sends where everybody looks and how
//! many rounds they have fired, so a client can fire each round again as a
//! copy that only shows and sounds: tracer, bullet hole and gunshot. The
//! copy leaves at the moment its shooter is drawn, from where they are
//! drawn, and stops at whoever is drawn in its way.
//!
//! Who was really hit is the server's word (`net/hit_feed.zig`).

const std = @import("std");
const assert = std.debug.assert;

const accel = @import("../core/bvh.zig");
const event_ring = @import("../audio/event_ring.zig");
const input_state = @import("../game/input_state.zig");
const lagcomp = @import("../sim/systems/lagcomp.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const pawn = @import("../game/player.zig");
const pose_history = @import("../sim/player_history.zig");
const snapshot = @import("../core/snapshot.zig");
const weapons = @import("../sim/weapons.zig");

/// Where a copied shot leaves its marks: the client's own simulation.
pub const Stage = struct {
    bvh: *const accel.Bvh,
    rings: weapons.UpdateRings,
    audio_events: *event_ring.AudioEventRing,
    tick_index: u64,
    /// Whom shots pass through.
    sides: lagcomp.Sides,
};

pub const Gunfire = struct {
    /// Rounds each player had fired when last shown, by id. Null for
    /// nobody, so that whoever comes into view does not start with a shot.
    fired: [limits.MAX_NET_PLAYERS]?u32,
    /// Everybody where this frame draws them. The player's own shots, which
    /// the simulation shows at once, stop at them too.
    shown: lagcomp.Shown,

    pub fn initInPlace(self: *Gunfire) void {
        self.fired = @splat(null);
        self.shown.count = 0;
        assert(self.fired[0] == null);
    }

    /// Fire what was fired since the last call. `before` and `after` are the
    /// worlds around the moment shown, with this client's player first.
    pub fn show(self: *Gunfire, before: *const snapshot.WorldSnapshot, after: *const snapshot.WorldSnapshot, alpha: f32, stage: *const Stage) void {
        assert(before.player_count <= limits.MAX_PLAYERS);
        assert(alpha >= 0);
        assert(alpha <= 1);
        self.place(before, after, alpha);
        const earlier = self.fired;
        self.fired = @splat(null);
        for (1..@max(before.player_count, 1)) |index| {
            const id = before.player_ids[index];
            // `Playback` gives everybody but this client's player a slot.
            assert(id < limits.MAX_NET_PLAYERS);
            const player = &before.players[index];
            self.fired[id] = player.shots_fired;
            const seen = earlier[id] orelse continue;
            // A respawn sets the count back, which is no shot. Several
            // rounds since the last frame mean a stutter, and show as one.
            if (player.shots_fired > seen) self.fire(player, id, stage);
        }
    }

    fn place(self: *Gunfire, before: *const snapshot.WorldSnapshot, after: *const snapshot.WorldSnapshot, alpha: f32) void {
        assert(after.player_count <= limits.MAX_PLAYERS);
        self.shown.count = 0;
        for (after.players[0..after.player_count], after.player_ids[0..after.player_count]) |*player, id| {
            // The dead are not drawn.
            if (player.health == 0) continue;
            const from = positionOf(before, id) orelse player.transform.position;
            self.shown.ids[self.shown.count] = id;
            self.shown.stances[self.shown.count] = .{
                .position = from.lerp(player.transform.position, alpha),
                .velocity = player.velocity.linear,
                .yaw = player.look_yaw,
                .pitch = player.look_pitch,
            };
            self.shown.count += 1;
        }
        assert(self.shown.count <= after.player_count);
    }

    fn fire(self: *const Gunfire, from: *const snapshot.PlayerSnapshot, id: u8, stage: *const Stage) void {
        // Hit sparks belong to the player's own shots.
        assert(stage.rings.hit_sparks == null);
        var player: pawn.Player = undefined;
        pose_history.playerFromSnapshot(from, &player);
        var weapon: weapons.Weapon = undefined;
        weapons.initInPlace(&weapon);
        weapon.kind = snapshot.unpackWeapon(from.flags);
        weapon.suppressed = from.flags & snapshot.PLAYER_FLAG_SUPPRESSED != 0;
        var targets: [limits.MAX_HIT_CAPSULES]weapons.CapsuleTarget = undefined;
        const target_count = lagcomp.packShownCapsules(&self.shown, stage.sides, id, &targets);
        assert(target_count <= targets.len);

        var out: weapons.UpdateOutputs = undefined;
        out.audio_event_count = 0;
        weapons.tryFireShot(&weapon, .{
            .player = &player,
            .cmd = &input_state.zero_command,
            .bvh = stage.bvh,
            .tick_index = stage.tick_index,
            .capsules = targets[0..target_count],
        }, stage.rings, &out);
        // A full ring drops the sound and counts it.
        for (out.audio_events_out[0..out.audio_event_count]) |event| _ = event_ring.push(stage.audio_events, event);
    }
};

fn positionOf(world: *const snapshot.WorldSnapshot, id: u8) ?math.Vec3 {
    assert(id != snapshot.PLAYER_ID_NONE);
    assert(world.player_count <= limits.MAX_PLAYERS);
    for (world.players[0..world.player_count], world.player_ids[0..world.player_count]) |*player, other| {
        // Someone who just came back to life did not slide here.
        if (other == id) return if (player.health > 0) player.transform.position else null;
    }
    return null;
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;
const decal = @import("../sim/decal_ring.zig");
const test_arena = @import("../maps/test_arena.zig");
const tracer = @import("../sim/tracer_ring.zig");

/// The client in the arena at (0, -5), and player 7 four metres up at
/// (`x`, 5), looking at it along -Y and slightly down.
const Scene = struct {
    arena: std.heap.ArenaAllocator,
    gunfire: *Gunfire,
    world: *snapshot.WorldSnapshot,
    stage: Stage,

    fn init() !Scene {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer arena.deinit();
        const gpa = arena.allocator();
        const bvh = try gpa.create(accel.Bvh);
        accel.initInPlace(bvh);
        accel.buildFromMesh(bvh, test_arena.map.vertices, test_arena.map.indices);
        const decals = try gpa.create(decal.DecalRing);
        decal.initInPlace(decals);
        const tracers = try gpa.create(tracer.TracerRing);
        tracer.initInPlace(tracers);
        const audio_events = try gpa.create(event_ring.AudioEventRing);
        event_ring.initInPlace(audio_events);
        const gunfire = try gpa.create(Gunfire);
        gunfire.initInPlace();
        const world = try gpa.create(snapshot.WorldSnapshot);
        @memset(std.mem.asBytes(world), 0);
        world.player_count = 2;
        world.player_ids[0] = snapshot.PLAYER_ID_HOST;
        world.player_ids[1] = 7;
        world.players[0].health = 100;
        world.players[0].transform.position = math.Vec3.init(0, -5, 0.9);
        world.players[1].health = 100;
        world.players[1].transform.position = math.Vec3.init(0, 5, 0.9);
        world.players[1].look_yaw = -std.math.pi / 2.0;
        world.players[1].shots_fired = 40;
        return .{ .arena = arena, .gunfire = gunfire, .world = world, .stage = .{
            .bvh = bvh,
            .rings = .{ .decals = decals, .tracers = tracers, .hit_sparks = null },
            .audio_events = audio_events,
            .tick_index = 9,
            .sides = .{ .rules = &.{}, .teams = null },
        } };
    }

    fn show(self: *const Scene) void {
        self.gunfire.show(self.world, self.world, 0, &self.stage);
    }

    fn soundId(self: *const Scene) ?u8 {
        return (event_ring.tryConsume(self.stage.audio_events) orelse return null).sound_id;
    }
};

test "gunfire: a round shows once, from its shooter to whoever is in the way" {
    const scene = try Scene.init();
    defer scene.arena.deinit();
    const tracers = scene.stage.rings.tracers;
    const shooter = &scene.world.players[1];
    // Forty rounds fired before this client looked are no news.
    scene.show();
    scene.show();
    try testing.expectEqual(0, tracers.count);

    shooter.shots_fired = 41;
    scene.show();
    scene.show();
    try testing.expectEqual(1, tracers.count);
    // It ends at the client's front and not on the wall behind.
    try testing.expectApproxEqAbs(-5 + pawn.HEAD_RADIUS_M, tracers.tracers[0].end.y(), 0.05);
    try testing.expect(tracers.tracers[0].origin.y() > 4);
    try testing.expectEqual(0, scene.stage.rings.decals.count);
    try testing.expectEqual(weapons.SOUND_ID_FIRE, scene.soundId().?);
    try testing.expectEqual(weapons.SOUND_ID_IMPACT, scene.soundId().?);
    try testing.expectEqual(null, scene.soundId());

    // Dead, the client is no obstacle, and the wall takes the hole. The
    // sniper has a sound of its own.
    scene.world.players[0].health = 0;
    shooter.shots_fired = 42;
    shooter.flags = snapshot.packWeapon(.sniper);
    scene.show();
    try testing.expect(tracers.tracers[1].end.y() < -6);
    try testing.expectEqual(1, scene.stage.rings.decals.count);
    try testing.expectEqual(weapons.SOUND_ID_SNIPER, scene.soundId().?);
    try testing.expectEqual(weapons.SOUND_ID_IMPACT, scene.soundId().?);
    shooter.shots_fired = 43;
    shooter.flags |= snapshot.PLAYER_FLAG_SUPPRESSED;
    scene.show();
    try testing.expectEqual(weapons.SOUND_ID_SUPPRESSED, scene.soundId().?);
}

test "gunfire: a respawn, a stranger and the client's own rounds are silent" {
    const scene = try Scene.init();
    defer scene.arena.deinit();
    const tracers = scene.stage.rings.tracers;
    scene.show();
    scene.world.players[0].shots_fired = 3;
    scene.world.players[1].shots_fired = 0;
    scene.show();
    // Someone else in the same slot after a tick without anybody.
    scene.world.player_count = 1;
    scene.show();
    scene.world.player_count = 2;
    scene.world.players[1].shots_fired = 12;
    scene.show();
    try testing.expectEqual(0, tracers.count);
    scene.world.players[1].shots_fired = 13;
    scene.show();
    try testing.expectEqual(1, tracers.count);
}
