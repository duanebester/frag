//! Footsteps, jumps, landings and rides on a lift.
//!
//! They are worked out from the snapshots a machine draws and not sent by
//! the simulation, so a network client hears everyone it sees without a
//! byte more on the wire. The price is that a player the snapshots leave
//! out is silent.
//!
//! An enemy's steps carry as far as other sounds do and fade with distance,
//! which is what tells you that somebody is coming. Your own are quiet.

const std = @import("std");
const assert = std.debug.assert;

const event_ring = @import("event_ring.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const snapshot = @import("../core/snapshot.zig");
const sounds = @import("sounds.zig");
const updraft = @import("../core/updraft.zig");

/// Half of the stride that the runners and the rifle's bob are drawn with.
const STEP_LENGTH_M: f32 = 1.3;
/// Slower than this is shuffling, such as a push against a wall.
const STEP_SPEED_MIN_M_S: f32 = 2.0;
/// A softer landing is a step down.
const LAND_SPEED_MIN_M_S: f32 = 2.5;
const JUMP_SPEED_MIN_M_S: f32 = 3.0;
/// Farther than anyone moves in a frame, so it was a respawn.
const RESPAWN_JUMP_M: f32 = 2.0;

const Feet = struct {
    /// Who this slot held last time, `PLAYER_ID_NONE` for nobody.
    id: u8,
    on_ground: bool,
    /// In a lift.
    riding: bool,
    position: math.Vec3,
    vertical_speed: f32,
    /// Ground covered since the last step.
    walked_m: f32,
};

pub const Steps = struct {
    feet: [limits.MAX_PLAYERS]Feet,

    pub fn initInPlace(self: *Steps) void {
        for (&self.feet) |*feet| feet.* = .{ .id = snapshot.PLAYER_ID_NONE, .on_ground = true, .riding = false, .position = math.Vec3.zero, .vertical_speed = 0, .walked_m = 0 };
        assert(self.feet[0].id == snapshot.PLAYER_ID_NONE);
    }

    /// Compare `world` with the last one and push the sounds in between.
    /// Call from the thread that runs the simulation, the ring's one
    /// producer. Hearing the same snapshot twice adds nothing.
    pub fn listen(self: *Steps, world: *const snapshot.WorldSnapshot, updrafts: []const math.AABB, ring: *event_ring.AudioEventRing) void {
        assert(world.player_count <= limits.MAX_PLAYERS);
        for (self.feet[0..world.player_count], world.players[0..world.player_count], world.player_ids[0..world.player_count], 0..) |*feet, *player, id, slot| {
            const sound = hear(feet, player, updrafts, .{ .id = id, .own = slot == 0 }) orelse continue;
            const at = player.transform.position;
            // A full ring counts its own losses, and a step is no loss.
            _ = event_ring.push(ring, .{
                .sound_id = sound,
                .voice_priority = switch (sound) {
                    sounds.SOUND_ID_LAND, sounds.SOUND_ID_LIFT => sounds.LAND_VOICE_PRIORITY,
                    else => sounds.STEP_VOICE_PRIORITY,
                },
                .position_x_q15 = snapshot.quantizePos(at.x()),
                .position_y_q15 = snapshot.quantizePos(at.y()),
                .position_z_q15 = snapshot.quantizePos(at.z()),
                .tick_emitted = @truncate(world.tick),
            });
        }
        for (self.feet[world.player_count..]) |*feet| feet.id = snapshot.PLAYER_ID_NONE;
    }
};

/// The sound this player's feet made since the last look, if any.
fn hear(feet: *Feet, player: *const snapshot.PlayerSnapshot, updrafts: []const math.AABB, who: struct { id: u8, own: bool }) ?u8 {
    const before = feet.*;
    const position = player.transform.position;
    const velocity = player.velocity.linear;
    assert(position.isFinite());
    assert(velocity.isFinite());
    feet.id = who.id;
    feet.on_ground = player.flags & snapshot.PLAYER_FLAG_ON_GROUND != 0;
    feet.riding = updraft.holds(updrafts, position);
    feet.position = position;
    feet.vertical_speed = velocity.z();

    const moved = position.sub(before.position);
    if (before.id != who.id or player.health == 0 or moved.length() > RESPAWN_JUMP_M) {
        feet.walked_m = 0;
        return null;
    }
    if (feet.riding and !before.riding) {
        feet.walked_m = 0;
        return sounds.SOUND_ID_LIFT;
    }
    if (feet.on_ground and !before.on_ground) {
        feet.walked_m = 0;
        return if (before.vertical_speed < -LAND_SPEED_MIN_M_S) sounds.SOUND_ID_LAND else null;
    }
    if (!feet.on_ground) return if (before.on_ground and velocity.z() > JUMP_SPEED_MIN_M_S) sounds.SOUND_ID_JUMP else null;

    const speed = @sqrt(velocity.x() * velocity.x() + velocity.y() * velocity.y());
    if (speed < STEP_SPEED_MIN_M_S) return null;
    feet.walked_m += @sqrt(moved.x() * moved.x() + moved.y() * moved.y());
    if (feet.walked_m < STEP_LENGTH_M) return null;
    // Keep the rest, so the rhythm does not depend on the frame rate.
    feet.walked_m = @mod(feet.walked_m, STEP_LENGTH_M);
    return if (who.own) sounds.SOUND_ID_OWN_STEP else sounds.SOUND_ID_STEP;
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

const Scene = struct {
    steps: *Steps,
    world: *snapshot.WorldSnapshot,
    ring: *event_ring.AudioEventRing,

    fn init() !Scene {
        const steps = try testing.allocator.create(Steps);
        errdefer testing.allocator.destroy(steps);
        const world = try testing.allocator.create(snapshot.WorldSnapshot);
        errdefer testing.allocator.destroy(world);
        const ring = try testing.allocator.create(event_ring.AudioEventRing);
        steps.initInPlace();
        event_ring.initInPlace(ring);
        @memset(std.mem.asBytes(world), 0);
        world.player_count = 2;
        world.player_ids[0] = snapshot.PLAYER_ID_HOST;
        for (world.players[0..2]) |*player| {
            player.health = 100;
            player.flags = snapshot.PLAYER_FLAG_ON_GROUND;
        }
        return .{ .steps = steps, .world = world, .ring = ring };
    }

    fn deinit(self: *const Scene) void {
        testing.allocator.destroy(self.steps);
        testing.allocator.destroy(self.world);
        testing.allocator.destroy(self.ring);
    }

    /// Times each sound was pushed since the last count.
    fn heard(self: *const Scene) [limits.MAX_SOUND_IDS]u32 {
        var counts: [limits.MAX_SOUND_IDS]u32 = @splat(0);
        for (0..event_ring.Capacity) |_| counts[(event_ring.tryConsume(self.ring) orelse break).sound_id] += 1;
        return counts;
    }

    fn run(self: *const Scene, slot: usize, frames: u32, frame_s: f32) void {
        const player = &self.world.players[slot];
        player.velocity.linear = math.Vec3.init(6, 0, 0);
        for (0..frames) |_| {
            player.transform.position = player.transform.position.add(player.velocity.linear.scale(frame_s));
            self.steps.listen(self.world, &.{}, self.ring);
        }
        player.velocity.linear = math.Vec3.zero;
    }
};

test "steps: running sounds the same at any frame rate, and own steps are told apart" {
    const scene = try Scene.init();
    defer scene.deinit();
    scene.steps.listen(scene.world, &.{}, scene.ring);
    // 3 seconds at 6 m/s is 18 m: 13 whole steps.
    scene.run(0, 180, 1.0 / 60.0);
    scene.run(1, 720, 1.0 / 240.0);
    const counts = scene.heard();
    try testing.expectEqual(13, counts[sounds.SOUND_ID_OWN_STEP]);
    try testing.expectEqual(13, counts[sounds.SOUND_ID_STEP]);
    // Standing still is silent.
    for (0..100) |_| scene.steps.listen(scene.world, &.{}, scene.ring);
    try testing.expectEqual(0, event_ring.pendingCount(scene.ring));
}

test "steps: a jump and its landing sound once, a respawn and a corpse never" {
    const scene = try Scene.init();
    defer scene.deinit();
    scene.steps.listen(scene.world, &.{}, scene.ring);
    const player = &scene.world.players[1];
    player.flags = 0;
    for ([_]f32{ 5.7, 2, -2, -5.6 }) |speed| {
        player.velocity.linear = math.Vec3.init(0, 0, speed);
        scene.steps.listen(scene.world, &.{}, scene.ring);
    }
    player.flags = snapshot.PLAYER_FLAG_ON_GROUND;
    player.velocity.linear = math.Vec3.zero;
    for (0..3) |_| scene.steps.listen(scene.world, &.{}, scene.ring);
    const counts = scene.heard();
    try testing.expectEqual(1, counts[sounds.SOUND_ID_JUMP]);
    try testing.expectEqual(1, counts[sounds.SOUND_ID_LAND]);

    player.velocity.linear = math.Vec3.init(6, 0, 0);
    player.transform.position = math.Vec3.init(20, 0, 0);
    scene.steps.listen(scene.world, &.{}, scene.ring);
    player.health = 0;
    scene.run(1, 60, 1.0 / 60.0);
    try testing.expectEqual(0, event_ring.pendingCount(scene.ring));
}

test "steps: a ride on a lift sounds once, when the rider steps in" {
    // Walks in from the side, rises past the top of the column, and lands
    // on a floor above it, at 60 frames a second.
    const scene = try Scene.init();
    defer scene.deinit();
    const column = [_]math.AABB{.{ .min = math.Vec3.init(1, -1, 0), .max = math.Vec3.init(3, 1, 3) }};
    const player = &scene.world.players[1];
    player.transform.position = math.Vec3.init(0.5, 0, 0.9);
    scene.steps.listen(scene.world, &column, scene.ring);
    try testing.expectEqual(0, event_ring.pendingCount(scene.ring));
    player.flags = 0;
    for ([_]f32{ 0.9, 1.4, 2.4, 3.4, 4.4, 5.2 }) |height| {
        player.transform.position = math.Vec3.init(1.5, 0, height);
        scene.steps.listen(scene.world, &column, scene.ring);
    }
    const counts = scene.heard();
    try testing.expectEqual(1, counts[sounds.SOUND_ID_LIFT]);
    try testing.expectEqual(0, counts[sounds.SOUND_ID_JUMP]);
}
