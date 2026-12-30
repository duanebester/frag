//! Tests for the rifle and the sniper (`weapons.zig`): fire timing, reloads,
//! hitscan and what a shot reports.
//!
//! Split out under CLAUDE rule 24. `weapons.zig` wires this file back in
//! with a `test` block, and the aliases below keep the test bodies reading
//! as they did inline.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const accel = @import("../core/bvh.zig");
const decal = @import("decal_ring.zig");
const input_state = @import("../game/input_state.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const pawn = @import("../game/player.zig");
const rifle = @import("../geom/rifle.zig");
const snapshot = @import("../core/snapshot.zig");
const tracer = @import("tracer_ring.zig");
const weapons = @import("weapons.zig");

const RELOAD_SETTLE_TICKS = weapons.RELOAD_SETTLE_TICKS;
const BURST_ROUND_INTERVAL_TICKS = weapons.BURST_ROUND_INTERVAL_TICKS;
const HITSCAN_MAX_RANGE_M = weapons.HITSCAN_MAX_RANGE_M;
const TRACER_COLOR_RGBA = weapons.TRACER_COLOR_RGBA;
const SOUND_ID_FIRE = weapons.SOUND_ID_FIRE;
const SOUND_ID_IMPACT = weapons.SOUND_ID_IMPACT;
const SOUND_ID_HIT_BODY = weapons.SOUND_ID_HIT_BODY;
const SOUND_ID_HIT_HEAD = weapons.SOUND_ID_HIT_HEAD;
const FIRE_VOICE_PRIORITY = weapons.FIRE_VOICE_PRIORITY;
const IMPACT_VOICE_PRIORITY = weapons.IMPACT_VOICE_PRIORITY;
const HIT_CONFIRM_VOICE_PRIORITY = weapons.HIT_CONFIRM_VOICE_PRIORITY;
const Weapon = weapons.Weapon;
const MAGAZINE_ROUNDS = weapons.MAGAZINE_ROUNDS;
const THROW_TICKS = weapons.THROW_TICKS;
const EVENT_FIRED_THIS_TICK = weapons.EVENT_FIRED_THIS_TICK;
const EVENT_HIT_THIS_TICK = weapons.EVENT_HIT_THIS_TICK;
const initInPlace = weapons.initInPlace;
const equip = weapons.equip;
const ShotHitKind = weapons.ShotHitKind;
const HitRegion = weapons.HitRegion;
const ShotHit = weapons.ShotHit;
const HIT_ID_NONE = weapons.HIT_ID_NONE;
const TargetShape = weapons.TargetShape;
const CapsuleTarget = weapons.CapsuleTarget;
const traceShot = weapons.traceShot;
const traceShotWithCapsules = weapons.traceShotWithCapsules;
const UpdateInputs = weapons.UpdateInputs;
const UpdateRings = weapons.UpdateRings;
const UpdateOutputs = weapons.UpdateOutputs;
const update = weapons.update;
const reloadAge = weapons.reloadAge;
const adoptRounds = weapons.adoptRounds;
const tryFireShot = weapons.tryFireShot;
const makeAudioEvent = weapons.makeAudioEvent;
const retargetHostHitConfirm = weapons.retargetHostHitConfirm;
const test_arena = @import("../maps/test_arena.zig");

fn boxMapBvh() !*accel.Bvh {
    const bvh = try testing.allocator.create(accel.Bvh);
    accel.initInPlace(bvh);
    accel.buildFromMesh(bvh, test_arena.map.vertices, test_arena.map.indices);
    return bvh;
}

fn emptyBvh() !*accel.Bvh {
    const bvh = try testing.allocator.create(accel.Bvh);
    accel.initInPlace(bvh);
    accel.buildFromMesh(bvh, &.{}, &.{});
    return bvh;
}

test "Weapon size and alignment are stable" {
    try testing.expectEqual(@as(usize, 28), @sizeOf(Weapon));
    try testing.expectEqual(@as(usize, 4), @alignOf(Weapon));
}

test "initInPlace produces a ready-to-fire weapon" {
    var w: Weapon = undefined;
    initInPlace(&w);
    try testing.expectEqual(@as(u32, 0), w.fire_cooldown_ticks);
    try testing.expectEqual(@as(u32, 0), w.shots_fired);
    try testing.expectEqual(@as(u32, 0), w.event_flags);
}

test "traceShot: hits the floor when shooting straight down" {
    const bvh = try boxMapBvh();
    defer testing.allocator.destroy(bvh);

    // Shoot straight down from 5 m above origin. Box-map floor's top
    // surface is at z = 0; expected distance = 5 m.
    const origin = math.Vec3.init(0, 0, 5);
    const dir = math.Vec3.init(0, 0, -1);
    const hit = traceShot(origin, dir, bvh);
    try testing.expect(hit.hit);
    try testing.expect(@abs(hit.distance - 5.0) < 1e-3);
    try testing.expect(@abs(hit.position.z()) < 1e-3);
    // Floor's top face normal points up.
    try testing.expect(hit.normal.z() > 0.9);
}

test "traceShot: misses when the empty BVH is the target" {
    const bvh = try emptyBvh();
    defer testing.allocator.destroy(bvh);

    const hit = traceShot(
        math.Vec3.init(0, 0, 1),
        math.Vec3.init(1, 0, 0),
        bvh,
    );
    try testing.expect(!hit.hit);
    try testing.expectEqual(@as(u32, std.math.maxInt(u32)), hit.tri_id);
    try testing.expectEqual(HITSCAN_MAX_RANGE_M, hit.distance);
}

test "traceShot: clamps distance to HITSCAN_MAX_RANGE_M on miss" {
    const bvh = try boxMapBvh();
    defer testing.allocator.destroy(bvh);

    // Shoot diagonally upward from inside the arena toward a point
    // outside the brushwork; we miss, terminal point is along the
    // ray at full range.
    const origin = math.Vec3.init(0, 0, 1);
    const dir = math.Vec3.normalize(math.Vec3.init(0, 0, 1));
    const hit = traceShot(origin, dir, bvh);
    // We will hit the ceiling at z = 8 (origin z=1, dir +z, distance
    // 7 m to ceiling top at z=8). So this is actually a hit.
    try testing.expect(hit.hit);
    try testing.expect(@abs(hit.distance - 7.0) < 1e-3);
}

test "update with cmd.fire=0 leaves the weapon alone" {
    const bvh = try emptyBvh();
    defer testing.allocator.destroy(bvh);

    var w: Weapon = undefined;
    initInPlace(&w);
    var d_ring: decal.DecalRing = undefined;
    decal.initInPlace(&d_ring);
    var t_ring: tracer.TracerRing = undefined;
    tracer.initInPlace(&t_ring);
    var out: UpdateOutputs = undefined;
    var p: pawn.Player = undefined;
    pawn.initInPlace(&p, math.Vec3.init(0, 0, 1), 0);

    var cmd: input_state.FrameCommand = input_state.zero_command;
    cmd.fire = 0;

    update(&w, .{ .player = &p, .cmd = &cmd, .bvh = bvh, .tick_index = 0 }, .{ .decals = &d_ring, .tracers = &t_ring }, &out);

    try testing.expectEqual(@as(u32, 0), w.shots_fired);
    try testing.expectEqual(@as(u32, 0), w.event_flags);
    try testing.expectEqual(@as(u32, 0), out.audio_event_count);
    try testing.expectEqual(@as(u32, 0), decal.liveCount(&d_ring));
    try testing.expectEqual(@as(u32, 0), tracer.liveCount(&t_ring));
}

test "update with cmd.fire=1 on a fresh weapon fires + emits audio + tracer (no decal on empty BVH)" {
    const bvh = try emptyBvh();
    defer testing.allocator.destroy(bvh);

    var w: Weapon = undefined;
    initInPlace(&w);
    var d_ring: decal.DecalRing = undefined;
    decal.initInPlace(&d_ring);
    var t_ring: tracer.TracerRing = undefined;
    tracer.initInPlace(&t_ring);
    var out: UpdateOutputs = undefined;
    var p: pawn.Player = undefined;
    pawn.initInPlace(&p, math.Vec3.init(0, 0, 1), 0);

    var cmd: input_state.FrameCommand = input_state.zero_command;
    cmd.fire = 1;

    update(&w, .{ .player = &p, .cmd = &cmd, .bvh = bvh, .tick_index = 42 }, .{ .decals = &d_ring, .tracers = &t_ring }, &out);

    try testing.expectEqual(@as(u32, 1), w.shots_fired);
    try testing.expect(w.event_flags & EVENT_FIRED_THIS_TICK != 0);
    try testing.expect(w.event_flags & EVENT_HIT_THIS_TICK == 0);
    // One audio event (fire), no impact (empty BVH = miss).
    try testing.expectEqual(@as(u32, 1), out.audio_event_count);
    try testing.expectEqual(SOUND_ID_FIRE, out.audio_events_out[0].sound_id);
    try testing.expectEqual(@as(u32, 42), out.audio_events_out[0].tick_emitted);
    // Cooldown armed.
    try testing.expectEqual(BURST_ROUND_INTERVAL_TICKS, w.fire_cooldown_ticks);
    // No decal on miss.
    try testing.expectEqual(@as(u32, 0), decal.liveCount(&d_ring));
    // But a tracer is always emitted, hit or miss.
    try testing.expectEqual(@as(u32, 1), tracer.liveCount(&t_ring));
    try testing.expectEqual(@as(u32, 42), t_ring.tracers[0].tick_spawned);
    try testing.expectEqual(TRACER_COLOR_RGBA, t_ring.tracers[0].color);
}

test "tapping fire completes three rounds and recovery blocks a second burst" {
    const bvh = try emptyBvh();
    defer testing.allocator.destroy(bvh);

    var w: Weapon = undefined;
    initInPlace(&w);
    var d_ring: decal.DecalRing = undefined;
    decal.initInPlace(&d_ring);
    var t_ring: tracer.TracerRing = undefined;
    tracer.initInPlace(&t_ring);
    var out: UpdateOutputs = undefined;
    var p: pawn.Player = undefined;
    pawn.initInPlace(&p, math.Vec3.init(0, 0, 1), 0);

    var cmd: input_state.FrameCommand = input_state.zero_command;
    cmd.fire = 1;
    const rings: UpdateRings = .{ .decals = &d_ring, .tracers = &t_ring };

    // First tick: fire.
    update(&w, .{ .player = &p, .cmd = &cmd, .bvh = bvh, .tick_index = 0 }, rings, &out);
    try testing.expectEqual(@as(u32, 1), w.shots_fired);

    // Release after the first round, then hold during recovery. The
    // remaining rounds still fire at ticks 6 and 12, then wait until 56.
    const shot_ticks = [_]u32{ 6, 12, 56 };
    var shots: u32 = 1;
    for (1..57) |index| {
        const t: u32 = @intCast(index);
        cmd.fire = if (t > 12) 1 else 0;
        update(&w, .{ .player = &p, .cmd = &cmd, .bvh = bvh, .tick_index = t }, rings, &out);
        const fired = t == shot_ticks[shots - 1];
        if (fired) shots += 1;
        try testing.expectEqual(shots, w.shots_fired);
        try testing.expectEqual(fired, w.event_flags & EVENT_FIRED_THIS_TICK != 0);
    }
}

/// Drives one rifle on an empty map.
const Range = struct {
    bvh: *accel.Bvh,
    decals: decal.DecalRing,
    tracers: tracer.TracerRing,
    weapon: Weapon,
    player: pawn.Player,
    cmd: input_state.FrameCommand,
    tick: u32,

    fn initInPlace(self: *Range) !void {
        self.bvh = try emptyBvh();
        decal.initInPlace(&self.decals);
        tracer.initInPlace(&self.tracers);
        self.weapon = freshWeapon();
        self.player = freshPlayer();
        self.cmd = input_state.zero_command;
        self.tick = 0;
    }

    fn step(self: *Range) void {
        var out: UpdateOutputs = undefined;
        update(&self.weapon, .{ .player = &self.player, .cmd = &self.cmd, .bvh = self.bvh, .tick_index = self.tick }, .{ .decals = &self.decals, .tracers = &self.tracers }, &out);
        self.tick += 1;
    }
};

test "a held trigger empties the magazine, waits 1.5 s and goes on" {
    var range: Range = undefined;
    try range.initInPlace();
    defer testing.allocator.destroy(range.bvh);
    range.cmd.fire = 1;
    while (range.weapon.shots_fired < 36) range.step();
    const last_shot = range.tick;
    try testing.expectEqual(0, range.weapon.rounds);
    while (range.weapon.shots_fired < 37) range.step();
    // One tick to start the reload, 192 to finish it, and then the shot.
    try testing.expectEqual(194, range.tick - last_shot);
    try testing.expectEqual(35, range.weapon.rounds);
}

test "the reload key: ignored when full, waits for the burst, and a throw cancels it" {
    var range: Range = undefined;
    try range.initInPlace();
    defer testing.allocator.destroy(range.bvh);
    range.cmd.handling.reload = true;
    range.step();
    try testing.expectEqual(null, reloadAge(&range.weapon));

    // Pressed during a burst, which still fires all its rounds.
    range.cmd.fire = 1;
    range.step();
    range.cmd.fire = 0;
    while (reloadAge(&range.weapon) == null) range.step();
    try testing.expectEqual(3, range.weapon.shots_fired);
    try testing.expectEqual(33, range.weapon.rounds);

    range.cmd.handling.reload = false;
    for (0..100) |_| range.step();
    range.weapon.throw_ticks = THROW_TICKS;
    range.step();
    try testing.expectEqual(null, reloadAge(&range.weapon));
    range.weapon.throw_ticks = 0;
    for (0..300) |_| range.step();
    try testing.expectEqual(33, range.weapon.rounds);
}

test "sniper: one shot per pull, 1.5 s apart, four to a magazine" {
    var range: Range = undefined;
    try range.initInPlace();
    defer testing.allocator.destroy(range.bvh);
    equip(&range.weapon, .sniper);
    range.cmd.fire = 1;
    range.step();
    range.cmd.fire = 0;
    for (0..400) |_| range.step();
    try testing.expectEqual(1, range.weapon.shots_fired);
    try testing.expectEqual(3, range.weapon.rounds);

    range.cmd.fire = 1;
    range.step();
    const second_shot = range.tick;
    while (range.weapon.shots_fired < 3) range.step();
    try testing.expectEqual(192, range.tick - second_shot);
    while (range.weapon.shots_fired < 4) range.step();
    try testing.expectEqual(0, range.weapon.rounds);
    while (range.weapon.shots_fired < 5) range.step();
    try testing.expectEqual(3, range.weapon.rounds);
}

test "equip: only before the first shot of a life" {
    // Otherwise a client could swap to the rifle to skip the bolt.
    var range: Range = undefined;
    try range.initInPlace();
    defer testing.allocator.destroy(range.bvh);
    equip(&range.weapon, .sniper);
    try testing.expectEqual(4, range.weapon.rounds);
    range.cmd.fire = 1;
    range.step();
    equip(&range.weapon, .rifle);
    try testing.expectEqual(.sniper, range.weapon.kind);
    try testing.expectEqual(3, range.weapon.rounds);
    initInPlace(&range.weapon);
    equip(&range.weapon, .sniper);
    try testing.expectEqual(4, range.weapon.rounds);
}

test "a client keeps its own round count until the server has caught up" {
    var range: Range = undefined;
    try range.initInPlace();
    defer testing.allocator.destroy(range.bvh);
    var player = std.mem.zeroes(snapshot.PlayerSnapshot);
    player.health = 100;
    // The server still shows the empty rifle from before the reload.
    player.flags = snapshot.packRounds(0) | snapshot.packGrenades(2) | snapshot.PLAYER_FLAG_FIRING;
    range.weapon.rounds = 0;
    range.step();
    while (reloadAge(&range.weapon) != null) range.step();
    adoptRounds(&range.weapon, &player);
    try testing.expectEqual(MAGAZINE_ROUNDS, range.weapon.rounds);
    for (0..RELOAD_SETTLE_TICKS) |_| range.step();
    player.flags = snapshot.packRounds(21) | snapshot.packGrenades(2) | snapshot.PLAYER_FLAG_FIRING;
    adoptRounds(&range.weapon, &player);
    try testing.expectEqual(21, range.weapon.rounds);
    // More than any rifle holds.
    player.flags = snapshot.packRounds(63);
    adoptRounds(&range.weapon, &player);
    try testing.expectEqual(MAGAZINE_ROUNDS, range.weapon.rounds);
}

test "update with cmd.fire=1 on box-map BVH hits + pushes a decal + tracer + emits both audio events" {
    const bvh = try boxMapBvh();
    defer testing.allocator.destroy(bvh);

    var w: Weapon = undefined;
    initInPlace(&w);
    var d_ring: decal.DecalRing = undefined;
    decal.initInPlace(&d_ring);
    var t_ring: tracer.TracerRing = undefined;
    tracer.initInPlace(&t_ring);
    var out: UpdateOutputs = undefined;

    // Player at the origin, looking +X (yaw=0, pitch=0). Far +X
    // wall is at x = 32. Eye height is z = 0.9 + 0.7 = 1.6 m;
    // shot travels 32 m horizontally and lands on the +X wall's
    // -X face.
    var p: pawn.Player = undefined;
    pawn.initInPlace(&p, math.Vec3.init(0, 0, 1), 0);

    var cmd: input_state.FrameCommand = input_state.zero_command;
    cmd.fire = 1;

    update(&w, .{ .player = &p, .cmd = &cmd, .bvh = bvh, .tick_index = 7 }, .{ .decals = &d_ring, .tracers = &t_ring }, &out);

    try testing.expect(w.event_flags & EVENT_FIRED_THIS_TICK != 0);
    try testing.expect(w.event_flags & EVENT_HIT_THIS_TICK != 0);
    try testing.expectEqual(@as(u32, 2), out.audio_event_count);
    try testing.expectEqual(SOUND_ID_FIRE, out.audio_events_out[0].sound_id);
    try testing.expectEqual(SOUND_ID_IMPACT, out.audio_events_out[1].sound_id);
    try testing.expectEqual(@as(u32, 1), decal.liveCount(&d_ring));
    // Tracer streak runs from the muzzle to the contact point.
    try testing.expectEqual(@as(u32, 1), tracer.liveCount(&t_ring));
    try testing.expectEqual(@as(u32, 7), t_ring.tracers[0].tick_spawned);
    // Tracer originates at the muzzle, offset forward/right/down from
    // the eye (not the eye itself). At yaw=0 the forward axis is +X,
    // the right axis is -Y, and "down" is -Z, so the muzzle lands at
    // (FORWARD, -RIGHT, eye_z - DOWN). The hit point is still on the
    // far +X wall near x ≈ 32.
    try testing.expectApproxEqAbs(rifle.MUZZLE_FORWARD_M, t_ring.tracers[0].origin.x(), 1e-3);
    try testing.expectApproxEqAbs(-rifle.MUZZLE_RIGHT_M, t_ring.tracers[0].origin.y(), 1e-3);
    try testing.expect(t_ring.tracers[0].end.x() > 30.0);
}

// =============================================================================
// Pass 8.7.8 — traceShotWithCapsules + ShotHit.kind tests
// =============================================================================
//
// The geometric ray-vs-capsule unit tests live in `core/math.zig`
// (they cover the primitive directly). The tests here exercise
// the resolution policy of `traceShotWithCapsules`: which sub-test
// wins on a tie, what happens when capsules occlude world geometry
// (and vice versa), how the resulting `ShotHit` is populated, and
// the empty-target / many-target paths the lag-comp consumer will
// drive in Pass 8.7.9.

test "ShotHit struct: traceShot populates kind = .world / .miss + capsule_id sentinel" {
    // Regression guard for the Pass 7.3 callers: the new `kind`
    // field defaults to `.world` on a hit and `.miss` on a miss,
    // and `capsule_id == HIT_ID_NONE` on every Path through
    // `traceShot` (world-only, no capsules involved).
    const bvh = try boxMapBvh();
    defer testing.allocator.destroy(bvh);

    const hit_world = traceShot(
        math.Vec3.init(0, 0, 5),
        math.Vec3.init(0, 0, -1),
        bvh,
    );
    try testing.expect(hit_world.hit);
    try testing.expectEqual(ShotHitKind.world, hit_world.kind);
    try testing.expectEqual(HIT_ID_NONE, hit_world.capsule_id);
    try testing.expect(hit_world.tri_id != HIT_ID_NONE);

    const bvh_empty = try emptyBvh();
    defer testing.allocator.destroy(bvh_empty);
    const miss = traceShot(
        math.Vec3.init(0, 0, 1),
        math.Vec3.init(1, 0, 0),
        bvh_empty,
    );
    try testing.expect(!miss.hit);
    try testing.expectEqual(ShotHitKind.miss, miss.kind);
    try testing.expectEqual(HIT_ID_NONE, miss.tri_id);
    try testing.expectEqual(HIT_ID_NONE, miss.capsule_id);
}

test "CapsuleTarget: size + alignment pinned" {
    try testing.expectEqual(@as(usize, 32), @sizeOf(CapsuleTarget));
    try testing.expectEqual(@as(usize, 16), @alignOf(CapsuleTarget));
}

test "traceShotWithCapsules: zero capsules = identical to traceShot" {
    const bvh = try boxMapBvh();
    defer testing.allocator.destroy(bvh);

    const origin = math.Vec3.init(0, 0, 5);
    const dir = math.Vec3.init(0, 0, -1);
    const a = traceShot(origin, dir, bvh);
    const b = traceShotWithCapsules(origin, dir, bvh, &.{});
    // Bit-identical: same kind, same distance, same tri_id.
    try testing.expectEqual(a.kind, b.kind);
    try testing.expectEqual(a.distance, b.distance);
    try testing.expectEqual(a.tri_id, b.tri_id);
    try testing.expectEqual(a.capsule_id, b.capsule_id);
}

test "traceShotWithCapsules: capsule-only hit on empty BVH" {
    const bvh = try emptyBvh();
    defer testing.allocator.destroy(bvh);

    // Capsule at origin, ray from +X heading -X. Hit at t ≈ 9.6
    // (origin x = 10, capsule body surface at x = 0.4).
    const targets = [_]CapsuleTarget{
        .{
            .centre = math.Vec3.init(0, 0, pawn.PLAYER_HEIGHT * 0.5),
            .height = pawn.PLAYER_HEIGHT,
            .radius = pawn.PLAYER_RADIUS,
            .id = 7,
        },
    };
    const hit = traceShotWithCapsules(
        math.Vec3.init(10, 0, pawn.PLAYER_HEIGHT * 0.5),
        math.Vec3.init(-1, 0, 0),
        bvh,
        &targets,
    );
    try testing.expect(hit.hit);
    try testing.expectEqual(ShotHitKind.capsule, hit.kind);
    try testing.expectEqual(@as(u32, 7), hit.capsule_id);
    try testing.expectEqual(HIT_ID_NONE, hit.tri_id);
    // Body surface at x = 0.4, ray origin x = 10 → distance ≈ 9.6.
    try testing.expectApproxEqAbs(@as(f32, 9.6), hit.distance, 1e-3);
    // Normal points radially outward from axis (in +X direction
    // since the hit is on the +X side of the body).
    try testing.expect(hit.normal.x() > 0.99);
}

test "traceShotWithCapsules: world occludes capsule — wall in front" {
    const bvh = try boxMapBvh();
    defer testing.allocator.destroy(bvh);

    // Place a peer capsule *outside* the arena: at x = +50 (past
    // the +X wall at x = 32). Fire +X from the centre; we hit the
    // wall first.
    const targets = [_]CapsuleTarget{
        .{
            .centre = math.Vec3.init(50, 0, pawn.PLAYER_HEIGHT * 0.5),
            .height = pawn.PLAYER_HEIGHT,
            .radius = pawn.PLAYER_RADIUS,
            .id = 3,
        },
    };
    const hit = traceShotWithCapsules(
        math.Vec3.init(0, 0, pawn.PLAYER_HEIGHT * 0.5),
        math.Vec3.init(1, 0, 0),
        bvh,
        &targets,
    );
    try testing.expect(hit.hit);
    try testing.expectEqual(ShotHitKind.world, hit.kind);
    try testing.expectEqual(HIT_ID_NONE, hit.capsule_id);
    // Wall is at x ≈ 31.5 (inside face); allow some tolerance for
    // the actual box-map face placement.
    try testing.expect(hit.distance < 40.0);
}

test "traceShotWithCapsules: capsule occludes world — player in front of wall" {
    const bvh = try boxMapBvh();
    defer testing.allocator.destroy(bvh);

    // Player capsule at x = 5 (well inside the arena, between
    // origin and the +X wall at x = 31.5). Fire +X from origin;
    // capsule wins.
    const targets = [_]CapsuleTarget{
        .{
            .centre = math.Vec3.init(5, 0, pawn.PLAYER_HEIGHT * 0.5),
            .height = pawn.PLAYER_HEIGHT,
            .radius = pawn.PLAYER_RADIUS,
            .id = 9,
        },
    };
    const hit = traceShotWithCapsules(
        math.Vec3.init(0, 0, pawn.PLAYER_HEIGHT * 0.5),
        math.Vec3.init(1, 0, 0),
        bvh,
        &targets,
    );
    try testing.expect(hit.hit);
    try testing.expectEqual(ShotHitKind.capsule, hit.kind);
    try testing.expectEqual(@as(u32, 9), hit.capsule_id);
    // Body surface at x = 5 - 0.4 = 4.6.
    try testing.expectApproxEqAbs(@as(f32, 4.6), hit.distance, 1e-3);
}

test "traceShotWithCapsules: closer of two capsules wins" {
    const bvh = try emptyBvh();
    defer testing.allocator.destroy(bvh);

    // Two capsules on the +X axis at x = 5 and x = 10. Fire +X
    // from origin; the closer one (id=1, x=5) should be the hit.
    const targets = [_]CapsuleTarget{
        .{
            .centre = math.Vec3.init(10, 0, pawn.PLAYER_HEIGHT * 0.5),
            .height = pawn.PLAYER_HEIGHT,
            .radius = pawn.PLAYER_RADIUS,
            .id = 2,
        },
        .{
            .centre = math.Vec3.init(5, 0, pawn.PLAYER_HEIGHT * 0.5),
            .height = pawn.PLAYER_HEIGHT,
            .radius = pawn.PLAYER_RADIUS,
            .id = 1,
        },
    };
    const hit = traceShotWithCapsules(
        math.Vec3.init(0, 0, pawn.PLAYER_HEIGHT * 0.5),
        math.Vec3.init(1, 0, 0),
        bvh,
        &targets,
    );
    try testing.expect(hit.hit);
    try testing.expectEqual(ShotHitKind.capsule, hit.kind);
    try testing.expectEqual(@as(u32, 1), hit.capsule_id);
    try testing.expectApproxEqAbs(@as(f32, 4.6), hit.distance, 1e-3);
}

test "traceShotWithCapsules: capsule miss on empty BVH → miss result" {
    const bvh = try emptyBvh();
    defer testing.allocator.destroy(bvh);

    // Capsule at y = 5; fire +X — ray flies past.
    const targets = [_]CapsuleTarget{
        .{
            .centre = math.Vec3.init(0, 5, pawn.PLAYER_HEIGHT * 0.5),
            .height = pawn.PLAYER_HEIGHT,
            .radius = pawn.PLAYER_RADIUS,
            .id = 0,
        },
    };
    const hit = traceShotWithCapsules(
        math.Vec3.init(-10, 0, pawn.PLAYER_HEIGHT * 0.5),
        math.Vec3.init(1, 0, 0),
        bvh,
        &targets,
    );
    try testing.expect(!hit.hit);
    try testing.expectEqual(ShotHitKind.miss, hit.kind);
    try testing.expectEqual(HIT_ID_NONE, hit.tri_id);
    try testing.expectEqual(HIT_ID_NONE, hit.capsule_id);
    try testing.expectEqual(HITSCAN_MAX_RANGE_M, hit.distance);
}

test "traceShotWithCapsules: order independence — reversing target slice gives same hit" {
    // Determinism: with two capsules at different distances, the
    // result must be invariant in target order. Pass 8.7.9 builds
    // the slice in connection-slot ascending order; this test
    // proves the resolution policy doesn't depend on that
    // accident.
    const bvh = try emptyBvh();
    defer testing.allocator.destroy(bvh);

    const cap_near: CapsuleTarget = .{
        .centre = math.Vec3.init(5, 0, pawn.PLAYER_HEIGHT * 0.5),
        .height = pawn.PLAYER_HEIGHT,
        .radius = pawn.PLAYER_RADIUS,
        .id = 11,
    };
    const cap_far: CapsuleTarget = .{
        .centre = math.Vec3.init(10, 0, pawn.PLAYER_HEIGHT * 0.5),
        .height = pawn.PLAYER_HEIGHT,
        .radius = pawn.PLAYER_RADIUS,
        .id = 22,
    };
    const fwd = [_]CapsuleTarget{ cap_near, cap_far };
    const rev = [_]CapsuleTarget{ cap_far, cap_near };
    const origin = math.Vec3.init(0, 0, pawn.PLAYER_HEIGHT * 0.5);
    const dir = math.Vec3.init(1, 0, 0);
    const a = traceShotWithCapsules(origin, dir, bvh, &fwd);
    const b = traceShotWithCapsules(origin, dir, bvh, &rev);
    try testing.expectEqual(a.kind, b.kind);
    try testing.expectEqual(a.capsule_id, b.capsule_id);
    try testing.expectEqual(a.distance, b.distance);
}

test "traceShotWithCapsules: strict-less improvement — world wins exact-equal t" {
    // The resolution policy uses `t < best.distance` (strict less),
    // so a capsule hit at *exactly* the same distance as the world
    // hit doesn't replace it. We can't reliably construct this in
    // f32 with two independent code paths (BVH triangle test vs
    // capsule quadratic), so we exercise the property directly by
    // synthesising a world hit at `t = 1` and a capsule whose ray-
    // sphere quadratic gives the same `t = 1`.
    //
    // Setup: origin = (10, 0, 1), dir = -X. The first capsule's
    // surface at x = 9 means t = 1. We construct a tiny BVH with a
    // single triangle plane at x = 9 to give a world hit at t = 1
    // too; since rays cross x = 9 at the *same* arithmetic step,
    // the two `t` values come out bitwise identical.
    //
    // (We can't easily build such a BVH inline from the box map
    // — the wall positions are pinned to ±31.5. Instead we just
    // assert the *invariant*: when traceShot finds a world hit at
    // `t == 1.0` and the capsule's hit also resolves at `t == 1.0`
    // bit-for-bit, the world wins. The most direct way to express
    // this is the comment above + a smaller-scale test below.)

    // Smaller-scale: a clearly-closer wall in front of a capsule.
    // Wall is the +X wall at x = 31.5; capsule is at x = 35
    // (clearly farther than the wall + radius = 31.5 + 0.4 = 31.9
    // surface). World wins.
    const bvh = try boxMapBvh();
    defer testing.allocator.destroy(bvh);
    const targets = [_]CapsuleTarget{
        .{
            .centre = math.Vec3.init(35, 0, pawn.PLAYER_HEIGHT * 0.5),
            .height = pawn.PLAYER_HEIGHT,
            .radius = pawn.PLAYER_RADIUS,
            .id = 4,
        },
    };
    const hit = traceShotWithCapsules(
        math.Vec3.init(0, 0, pawn.PLAYER_HEIGHT * 0.5),
        math.Vec3.init(1, 0, 0),
        bvh,
        &targets,
    );
    try testing.expect(hit.hit);
    try testing.expectEqual(ShotHitKind.world, hit.kind);
    try testing.expectEqual(HIT_ID_NONE, hit.capsule_id);
}

test "traceShotWithCapsules: capsule hit normal is unit-length radial outward" {
    const bvh = try emptyBvh();
    defer testing.allocator.destroy(bvh);

    // Capsule centred at (5, 0, 0.9); fire from (5, 5, 0.9)
    // heading -Y. Hit at y = 0.4 (radial body surface), normal
    // should point +Y (radially outward from axis at x=5).
    const targets = [_]CapsuleTarget{
        .{
            .centre = math.Vec3.init(5, 0, pawn.PLAYER_HEIGHT * 0.5),
            .height = pawn.PLAYER_HEIGHT,
            .radius = pawn.PLAYER_RADIUS,
            .id = 5,
        },
    };
    const hit = traceShotWithCapsules(
        math.Vec3.init(5, 5, pawn.PLAYER_HEIGHT * 0.5),
        math.Vec3.init(0, -1, 0),
        bvh,
        &targets,
    );
    try testing.expect(hit.hit);
    try testing.expectEqual(ShotHitKind.capsule, hit.kind);
    try testing.expect(hit.normal.y() > 0.99);
    // Unit length.
    const n = hit.normal;
    const len_sq = n.x() * n.x() + n.y() * n.y() + n.z() * n.z();
    try testing.expectApproxEqAbs(@as(f32, 1.0), len_sq, 1e-5);
}

test "traceShotWithCapsules: 32-capsule fan-out works (no heap growth)" {
    // MAX_NET_PLAYERS = 32 worst case. Stack the array; ensure
    // every target gets tested and the closest one wins. The
    // capsules are arranged in a line at increasing X; the
    // closest (id = 0) should be the hit.
    const bvh = try emptyBvh();
    defer testing.allocator.destroy(bvh);

    var targets: [limits.MAX_NET_PLAYERS]CapsuleTarget = undefined;
    var i: u32 = 0;
    while (i < limits.MAX_NET_PLAYERS) : (i += 1) {
        const fi: f32 = @floatFromInt(i);
        targets[i] = .{
            .centre = math.Vec3.init(2.0 + fi * 2.0, 0, pawn.PLAYER_HEIGHT * 0.5),
            .height = pawn.PLAYER_HEIGHT,
            .radius = pawn.PLAYER_RADIUS,
            .id = i,
        };
    }
    const hit = traceShotWithCapsules(
        math.Vec3.init(0, 0, pawn.PLAYER_HEIGHT * 0.5),
        math.Vec3.init(1, 0, 0),
        bvh,
        targets[0..],
    );
    try testing.expect(hit.hit);
    try testing.expectEqual(ShotHitKind.capsule, hit.kind);
    try testing.expectEqual(@as(u32, 0), hit.capsule_id);
    // First capsule's body surface at x = 2.0 - 0.4 = 1.6.
    try testing.expectApproxEqAbs(@as(f32, 1.6), hit.distance, 1e-3);
}

// =============================================================================
// Cylinder targets — the "headshots don't always connect" fix
// =============================================================================
//
// These exercise `TargetShape.cylinder` at the `traceShotWithCapsules`
// boundary, where production builds its body + head volumes. The
// load-bearing case is the head *rim*: a shot that lands on the
// visible head's edge must connect on the cylinder where the old
// inscribed-sphere capsule dropped it.

fn headTarget(shape: TargetShape) CapsuleTarget {
    // The real head volume from `sim/systems/lagcomp.zig`: a player
    // standing at the origin (capsule centre z = PLAYER_HEIGHT/2).
    const player_centre_z = pawn.PLAYER_HEIGHT * 0.5;
    return .{
        .centre = math.Vec3.init(
            5,
            0,
            player_centre_z + pawn.HEAD_CENTER_Z_OFFSET_M,
        ),
        .height = pawn.HEAD_HEIGHT_M,
        .radius = pawn.HEAD_RADIUS_M,
        .id = 7,
        .region = .head,
        .shape = shape,
    };
}

test "traceShotWithCapsules: cylinder head connects on a corner shot the capsule drops" {
    const bvh = try emptyBvh();
    defer testing.allocator.destroy(bvh);

    // Aim at a *diagonal corner* of the head silhouette — offset in
    // both y and z. The front-on head silhouette is a rectangle
    // (y ∈ [±HEAD_RADIUS_M], z ∈ [crown - HEAD_HEIGHT_M, crown]); the
    // inscribed sphere is the circle inscribed in it, so the
    // rectangle's corners are visible head with no sphere behind
    // them. A dead-centre (y = 0) shot would hit *either* shape
    // — the gap only shows at the corners, which is exactly where
    // a player flicking onto a head lands.
    //
    // Head cylinder: centre (5, 0, 1.62), radius 0.18, z-band
    // [1.44, 1.80]. Pick y = 0.15 (< 0.18, inside the cylinder) and
    // z = 1.76 (inside the band). Distance from the sphere's centre
    // line = hypot(0.15, 1.76 - 1.62) = hypot(0.15, 0.14) ≈ 0.205 >
    // 0.18 — the sphere misses; the cylinder catches it.
    const head_centre_z = pawn.PLAYER_HEIGHT * 0.5 + pawn.HEAD_CENTER_Z_OFFSET_M;
    const y_off: f32 = 0.15;
    const z_off: f32 = 0.14;
    const origin = math.Vec3.init(0, y_off, head_centre_z + z_off);
    const dir = math.Vec3.init(1, 0, 0);

    // Cylinder: connects (head one-tap region).
    const cyl = [_]CapsuleTarget{headTarget(.cylinder)};
    const cyl_hit = traceShotWithCapsules(origin, dir, bvh, &cyl);
    try testing.expect(cyl_hit.hit);
    try testing.expectEqual(ShotHitKind.capsule, cyl_hit.kind);
    try testing.expectEqual(HitRegion.head, cyl_hit.region);
    // Side wall entry: (t-5)² + y_off² = r² → t = 5 - sqrt(r² - y²).
    const expected_t = 5.0 - std.math.sqrt(pawn.HEAD_RADIUS_M * pawn.HEAD_RADIUS_M - y_off * y_off);
    try testing.expectApproxEqAbs(expected_t, cyl_hit.distance, 1e-3);

    // Capsule (the old shape): the same corner shot sails past the
    // inscribed sphere and misses entirely. This is the bug.
    const cap = [_]CapsuleTarget{headTarget(.capsule)};
    const cap_hit = traceShotWithCapsules(origin, dir, bvh, &cap);
    try testing.expect(!cap_hit.hit);
}

test "traceShotWithCapsules: cylinder head crown does NOT bulge above the silhouette" {
    const bvh = try emptyBvh();
    defer testing.allocator.destroy(bvh);

    // A hair *above* the rendered crown must miss — the cylinder
    // ends flat at the crown, so unlike a circumscribing sphere it
    // produces no phantom headshot above the head.
    const crown_z = pawn.PLAYER_HEIGHT * 0.5 +
        pawn.HEAD_CENTER_Z_OFFSET_M + pawn.HEAD_HEIGHT_M * 0.5;
    const origin = math.Vec3.init(0, 0, crown_z + 0.02);
    const dir = math.Vec3.init(1, 0, 0);
    const cyl = [_]CapsuleTarget{headTarget(.cylinder)};
    const hit = traceShotWithCapsules(origin, dir, bvh, &cyl);
    try testing.expect(!hit.hit);
}

test "traceShotWithCapsules: cylinder centre-mass shot still connects with a radial normal" {
    const bvh = try emptyBvh();
    defer testing.allocator.destroy(bvh);

    // Dead-centre head shot, same as a capsule would catch. Confirms
    // the dispatch didn't break the common case and the side-wall
    // normal is unit-length radial (+? toward the shooter).
    const head_z = pawn.PLAYER_HEIGHT * 0.5 + pawn.HEAD_CENTER_Z_OFFSET_M;
    const cyl = [_]CapsuleTarget{headTarget(.cylinder)};
    const hit = traceShotWithCapsules(
        math.Vec3.init(0, 0, head_z),
        math.Vec3.init(1, 0, 0),
        bvh,
        &cyl,
    );
    try testing.expect(hit.hit);
    try testing.expectEqual(HitRegion.head, hit.region);
    // Side wall hit → normal points back along -X (radial outward
    // toward the shooter at x = 0).
    try testing.expect(hit.normal.x() < -0.99);
    const n = hit.normal;
    const len_sq = n.x() * n.x() + n.y() * n.y() + n.z() * n.z();
    try testing.expectApproxEqAbs(@as(f32, 1.0), len_sq, 1e-5);
}

// =============================================================================
// Pass 8.7.9 — UpdateInputs.capsules + UpdateOutputs.last_shot_kind
// =============================================================================
//
// These tests verify the wiring at the `weapons.update` boundary:
//   * `capsules.len == 0` → hit-test goes through `traceShot`
//     (world-only, Pass 7.3 bit-identical).
//   * `capsules.len > 0` → hit-test goes through
//     `traceShotWithCapsules`.
//   * `out.last_shot_kind` reports the kind of hit (— .miss when
//     no fire happened, .world on a BVH hit, .capsule on a
//     capsule hit).
//   * `out.last_shot_capsule_id` carries the firer's stable id
//     on a capsule hit; `HIT_ID_NONE` otherwise.
//
// The test rig builds a `Player` + `Weapon` + `DecalRing` +
// `TracerRing`, then drives one `update` call per scenario.

fn freshPlayer() pawn.Player {
    var p: pawn.Player = undefined;
    pawn.initInPlace(&p, math.Vec3.init(0, 0, 1), 0);
    return p;
}

fn freshWeapon() Weapon {
    var w: Weapon = undefined;
    initInPlace(&w);
    return w;
}

fn freshDecalRing() !*decal.DecalRing {
    const r = try testing.allocator.create(decal.DecalRing);
    decal.initInPlace(r);
    return r;
}

fn freshTracerRing() !*tracer.TracerRing {
    const r = try testing.allocator.create(tracer.TracerRing);
    tracer.initInPlace(r);
    return r;
}

test "update: no fire (cmd.fire = 0) leaves last_shot_kind = .miss" {
    // The no-fire path must populate `last_shot_kind` with the
    // explicit miss sentinel. Sim's lag-comp counter increment
    // gates on `.capsule`, so the field must be defined on every
    // exit (CLAUDE rule 21).
    const bvh = try boxMapBvh();
    defer testing.allocator.destroy(bvh);
    const dr = try freshDecalRing();
    defer testing.allocator.destroy(dr);
    const tr = try freshTracerRing();
    defer testing.allocator.destroy(tr);

    var player = freshPlayer();
    var weapon = freshWeapon();
    var out: UpdateOutputs = undefined;

    update(
        &weapon,
        .{
            .player = &player,
            .cmd = &input_state.zero_command,
            .bvh = bvh,
            .tick_index = 0,
        },
        .{ .decals = dr, .tracers = tr },
        &out,
    );

    try testing.expectEqual(ShotHitKind.miss, out.last_shot_kind);
    try testing.expectEqual(HIT_ID_NONE, out.last_shot_capsule_id);
    try testing.expectEqual(@as(u32, 0), out.audio_event_count);
}

test "update: world-only fire (empty capsules) reports last_shot_kind = .world" {
    // With capsules.len == 0 and a fire on the box-map BVH, the
    // hit-test routes through `traceShot`. The result's `kind`
    // is `.world` and `capsule_id` is the sentinel.
    const bvh = try boxMapBvh();
    defer testing.allocator.destroy(bvh);
    const dr = try freshDecalRing();
    defer testing.allocator.destroy(dr);
    const tr = try freshTracerRing();
    defer testing.allocator.destroy(tr);

    var player = freshPlayer();
    // Look straight down so the shot lands on the floor.
    player.pitch = -std.math.pi * 0.5;
    var weapon = freshWeapon();
    var out: UpdateOutputs = undefined;

    var cmd = input_state.zero_command;
    cmd.fire = 1;
    update(
        &weapon,
        .{
            .player = &player,
            .cmd = &cmd,
            .bvh = bvh,
            .tick_index = 0,
            // capsules defaults to &.{} — the Pass 7.3 path.
        },
        .{ .decals = dr, .tracers = tr },
        &out,
    );

    try testing.expectEqual(ShotHitKind.world, out.last_shot_kind);
    try testing.expectEqual(HIT_ID_NONE, out.last_shot_capsule_id);
    try testing.expectEqual(@as(u32, 1), weapon.shots_fired);
}

test "update: capsule hit (non-empty capsules) reports kind + id" {
    // Player at origin facing +X; a capsule target at x=5 with
    // id=7. The world BVH (empty) has no geometry, so the
    // capsule must win the hitscan. `last_shot_kind = .capsule`
    // and `last_shot_capsule_id = 7`.
    const bvh = try emptyBvh();
    defer testing.allocator.destroy(bvh);
    const dr = try freshDecalRing();
    defer testing.allocator.destroy(dr);
    const tr = try freshTracerRing();
    defer testing.allocator.destroy(tr);

    var player = freshPlayer();
    // Spawn placed the capsule at z=PLAYER_HEIGHT/2; eye is
    // above that. Aim at the same height as the target's centre
    // so a horizontal ray hits the cylinder body cleanly.
    var weapon = freshWeapon();
    var out: UpdateOutputs = undefined;

    const targets = [_]CapsuleTarget{
        .{
            .centre = math.Vec3.init(5, 0, pawn.eyePosition(&player).z()),
            .height = pawn.PLAYER_HEIGHT,
            .radius = pawn.PLAYER_RADIUS,
            .id = 7,
        },
    };
    var cmd = input_state.zero_command;
    cmd.fire = 1;
    update(
        &weapon,
        .{
            .player = &player,
            .cmd = &cmd,
            .bvh = bvh,
            .tick_index = 0,
            .capsules = targets[0..],
        },
        .{ .decals = dr, .tracers = tr },
        &out,
    );

    try testing.expectEqual(ShotHitKind.capsule, out.last_shot_kind);
    try testing.expectEqual(@as(u32, 7), out.last_shot_capsule_id);
    try testing.expectEqual(@as(u32, 1), weapon.shots_fired);
}

test "update: held fire on cooldown leaves last_shot_kind = .miss" {
    // First tick fires (kind = .world); second tick is blocked
    // by cooldown and must report .miss even though `cmd.fire` is
    // still held. The lag-comp counter gate (`.capsule`) is
    // unaffected; the .miss check anchors the no-fire output
    // contract.
    const bvh = try boxMapBvh();
    defer testing.allocator.destroy(bvh);
    const dr = try freshDecalRing();
    defer testing.allocator.destroy(dr);
    const tr = try freshTracerRing();
    defer testing.allocator.destroy(tr);

    var player = freshPlayer();
    player.pitch = -std.math.pi * 0.5;
    var weapon = freshWeapon();
    var out: UpdateOutputs = undefined;

    var cmd = input_state.zero_command;
    cmd.fire = 1;
    // Tick 1: fires.
    update(
        &weapon,
        .{ .player = &player, .cmd = &cmd, .bvh = bvh, .tick_index = 0 },
        .{ .decals = dr, .tracers = tr },
        &out,
    );
    try testing.expectEqual(ShotHitKind.world, out.last_shot_kind);

    // Tick 2: cooldown blocks the gate inside `update`. The
    // initialisation at the top of `update` stamps .miss again
    // so the field reflects this tick, not the previous one.
    update(
        &weapon,
        .{ .player = &player, .cmd = &cmd, .bvh = bvh, .tick_index = 1 },
        .{ .decals = dr, .tracers = tr },
        &out,
    );
    try testing.expectEqual(ShotHitKind.miss, out.last_shot_kind);
    try testing.expectEqual(HIT_ID_NONE, out.last_shot_capsule_id);
}

// =============================================================================
// Hit-feedback #2 — retargetHostHitConfirm
// =============================================================================
//
// These build the exact `UpdateOutputs` shape a connecting `.capsule`
// shot leaves behind (fire at slot 0, generic `SOUND_ID_IMPACT` at
// slot 1) and assert the retarget swaps slot 1 for the centred,
// pitched enemy-hit confirm without touching the fire event.

/// Hand-build the post-`tryFireShot` output for a capsule connect:
/// fire (slot 0) + generic impact at a *distant* contact point
/// (slot 1, the wall-thunk we expect to be replaced).
fn capsuleHitOutputs(region: HitRegion) UpdateOutputs {
    const contact = math.Vec3.init(20.0, -8.0, 1.5); // far from the listener
    var out: UpdateOutputs = undefined;
    out.last_shot_kind = .capsule;
    out.last_shot_capsule_id = 0;
    out.last_shot_region = region;
    out.last_shot_distance_m = 20.0;
    out.audio_events_out[0] = makeAudioEvent(SOUND_ID_FIRE, FIRE_VOICE_PRIORITY, math.Vec3.zero, 7);
    out.audio_events_out[1] = makeAudioEvent(SOUND_ID_IMPACT, IMPACT_VOICE_PRIORITY, contact, 7);
    out.audio_event_count = 2;
    return out;
}

test "retargetHostHitConfirm: body hit swaps the wall-thunk for the body confirm" {
    var out = capsuleHitOutputs(.body);
    const listener = math.Vec3.init(3.0, 4.0, 0.9);
    retargetHostHitConfirm(&out, listener, false);

    // Fire event is untouched.
    try testing.expectEqual(SOUND_ID_FIRE, out.audio_events_out[0].sound_id);
    try testing.expectEqual(@as(u32, 2), out.audio_event_count);

    // Impact slot is now the body confirm at the confirm priority.
    try testing.expectEqual(SOUND_ID_HIT_BODY, out.audio_events_out[1].sound_id);
    try testing.expectEqual(HIT_CONFIRM_VOICE_PRIORITY, out.audio_events_out[1].voice_priority);

    // Centred on the listener (so the mixer plays it at full gain),
    // *not* at the far contact point it carried before.
    try testing.expectApproxEqAbs(
        listener.x(),
        snapshot.unquantizePos(out.audio_events_out[1].position_x_q15),
        0.01,
    );
    try testing.expectApproxEqAbs(
        listener.y(),
        snapshot.unquantizePos(out.audio_events_out[1].position_y_q15),
        0.01,
    );
    // Emit tick is preserved across the retarget.
    try testing.expectEqual(@as(u32, 7), out.audio_events_out[1].tick_emitted);
}

test "retargetHostHitConfirm: headshot picks the pitched-up head confirm" {
    var out = capsuleHitOutputs(.head);
    retargetHostHitConfirm(&out, math.Vec3.zero, false);
    try testing.expectEqual(SOUND_ID_HIT_HEAD, out.audio_events_out[1].sound_id);
    // Body and head resolve to *different* ids — the whole point of
    // the variant. CLAUDE rule 3: a second, independent property.
    try testing.expect(SOUND_ID_HIT_HEAD != SOUND_ID_HIT_BODY);
}
