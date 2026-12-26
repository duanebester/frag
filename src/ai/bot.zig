//! Pieces every bot shares.
//!
//!   * `BotDriver` makes repeatable random input. The soak test
//!     (`bot_soak.zig`) drives its players with it to exercise the
//!     simulation and the network; it does not try to play.
//!   * `aimAt` turns toward a point like a wrist does and decides when to
//!     shoot. The game's bots (`tactics.zig`) and VOPR both use it.
//!   * `botSpawnPose` finds each bot a place to start, away from the player.

const std = @import("std");
const assert = std.debug.assert;

const accel = @import("../core/bvh.zig");
const input_state = @import("../game/input_state.zig");
const geom = @import("../geom/comptime.zig");
const limits = @import("../limits.zig");
const maps = @import("../maps/maps.zig");
const math = @import("../core/math.zig");
const peers = @import("../sim/peer_players.zig");
const teams = @import("../sim/teams.zig");
const pawn = @import("../game/player.zig");
const figure = @import("../geom/figure.zig");
const random = @import("../core/rng.zig");

// =============================================================================
// BotDriver tunables
// =============================================================================

/// Fire duty-cycle period in ticks. ~2 s at 128 Hz; the bot
/// holds the trigger for the first half of every period and
/// releases for the second half. The phase is offset by `slot`
/// so peers don't all fire on the same tick (which would amplify
/// peak per-tick cost in a way that's unrepresentative of a real
/// match).
const FIRE_PERIOD_TICKS: u32 = 256;

/// Half of `FIRE_PERIOD_TICKS`. Asserted to stay synchronised.
const FIRE_HOLD_TICKS: u32 = FIRE_PERIOD_TICKS / 2;

comptime {
    assert(FIRE_PERIOD_TICKS == FIRE_HOLD_TICKS * 2);
    // Period must be > the weapon's per-shot cooldown so a hold
    // window emits multiple shots — otherwise the duty cycle
    // collapses to one-shot-per-period and never exercises the
    // "held trigger" code path. Pass 7.3's `weapons.zig` ships
    // ~13 ticks of cooldown @ 128 Hz, so 128 hold ticks ≈ 10
    // shots per period.
    assert(FIRE_HOLD_TICKS > 13);
}

/// Mouse delta clamp, in points-per-tick. The look direction
/// rotates at most `MAX_MOUSE_DELTA_POINTS *
/// MOUSE_SENSITIVITY_RAD_PER_POINT` rad per tick — a tight
/// bound that keeps the bot's view stable enough for the
/// lag-comp rewind to consistently find peer capsules in its
/// field of view.
const MAX_MOUSE_DELTA_POINTS: f32 = 2.0;

/// IIR low-pass coefficient on the per-tick mouse delta. Each
/// tick: `delta_next = lerp(rng_raw, prev_delta, alpha)`. With
/// `alpha = 0.85` the corner is around `(1 - alpha) * 128 ≈
/// 19 Hz` — slow enough to feel like a human's wrist motion
/// rather than a Brownian-noise scrub.
const MOUSE_DELTA_LP_ALPHA: f32 = 0.85;

/// Movement axis change period in ticks. The driver re-rolls
/// `move_forward` and `move_right` from `{-1, 0, +1}` every
/// `MOVE_CHANGE_PERIOD_TICKS` ticks; in between the held axis
/// values are constant. ~0.5 s at 128 Hz.
const MOVE_CHANGE_PERIOD_TICKS: u32 = 64;

// =============================================================================
// BotDriver
// =============================================================================

/// Deterministic synthetic input generator used by the Pass 8.9
/// soak harness. Each call to `next` produces one `FrameCommand`
/// and is bit-deterministic in `(seed, slot, tick)`. Pass 7.6
/// keeps this surface intact — only its home moved.
///
/// `Bot` (below) wraps this driver and *replaces* its `next`
/// output with a perception-driven AI command on every tick.
/// The driver's RNG state is reused as the bot's source of
/// pseudo-randomness, so the
/// determinism property survives into AI mode for free.
pub const BotDriver = struct {
    rng: random.Rng,
    slot: u32,
    last_mouse_delta_x: f32,
    last_mouse_delta_y: f32,
    cached_move_forward: f32,
    cached_move_right: f32,
};

/// Initialise a driver in place. The seed is mixed with the
/// slot via splitmix64 so two drivers built from the same
/// `global_seed` with different slots produce *different*
/// streams (CLAUDE rule 11: positive statement of "(seed, slot)
/// is the unique stream key").
///
/// CLAUDE rule 5: 16 lines.
pub fn botDriverInitInPlace(
    self: *BotDriver,
    global_seed: u64,
    slot: u32,
) void {
    // Pre: slot is in the legal range for the bot soak. The
    // harness owns the cap (`MAX_BOTS`) and asserts it at the
    // SoakPeer layer; we mirror the assertion here in case a
    // future test driver passes a stray value.
    assert(slot < 64);

    var s = global_seed ^ (@as(u64, slot) *% 0x9E3779B97F4A7C15);
    s = random.splitMix64(&s);
    random.initInPlace(&self.rng, s);

    self.slot = slot;
    self.last_mouse_delta_x = 0;
    self.last_mouse_delta_y = 0;
    self.cached_move_forward = 0;
    self.cached_move_right = 0;

    // Post: subsequent reads see what we just stored.
    assert(self.slot == slot);
    assert(self.last_mouse_delta_x == 0);
}

/// Produce one synthetic `FrameCommand` for `tick`. Reads +
/// advances the driver's RNG state. Bit-deterministic in
/// `(driver_initial_state, tick)`.
///
/// Used by the Pass 8.9 soak harness directly. The new `Bot`
/// path in this module does *not* call `next` — perception +
/// aim produces a different command each tick. `next` is left
/// pub-exported only for the soak harness's continued use.
///
/// CLAUDE rule 5: 36 lines.
pub fn next(self: *BotDriver, tick: u32) input_state.FrameCommand {
    // 1. Movement axes — re-rolled every `MOVE_CHANGE_PERIOD_TICKS`,
    //    held constant in between.
    if (tick % MOVE_CHANGE_PERIOD_TICKS == 0) {
        self.cached_move_forward = nextAxis(&self.rng);
        self.cached_move_right = nextAxis(&self.rng);
    }

    // 2. Mouse delta — random raw value in [-MAX, +MAX] passed
    //    through a one-pole IIR low-pass.
    const raw_x = random.next_range_f32(
        &self.rng,
        -MAX_MOUSE_DELTA_POINTS,
        MAX_MOUSE_DELTA_POINTS,
    );
    const raw_y = random.next_range_f32(
        &self.rng,
        -MAX_MOUSE_DELTA_POINTS,
        MAX_MOUSE_DELTA_POINTS,
    );
    const dx = lowPass(self.last_mouse_delta_x, raw_x, MOUSE_DELTA_LP_ALPHA);
    const dy = lowPass(self.last_mouse_delta_y, raw_y, MOUSE_DELTA_LP_ALPHA);
    self.last_mouse_delta_x = dx;
    self.last_mouse_delta_y = dy;

    // 3. Fire bit — duty-cycle phased by `slot`.
    const phased_tick = tick +% (self.slot *% (FIRE_HOLD_TICKS / 4));
    const fire: f32 = if (phased_tick % FIRE_PERIOD_TICKS < FIRE_HOLD_TICKS) 1.0 else 0.0;

    // 4. Pack into a `FrameCommand`. `view_tick` stays at the
    //    default `0` — the harness stamps the real value before
    //    calling `clientSendInput`, matching the engine path.
    const cmd: input_state.FrameCommand = .{
        .move_forward = self.cached_move_forward,
        .move_right = self.cached_move_right,
        .jump = 0,
        .fire = fire,
        .mouse_delta_x = dx,
        .mouse_delta_y = dy,
    };

    assert(@abs(cmd.move_forward) <= 1.0);
    assert(@abs(cmd.move_right) <= 1.0);
    assert(cmd.fire == 0.0 or cmd.fire == 1.0);
    assert(@abs(cmd.mouse_delta_x) <= MAX_MOUSE_DELTA_POINTS);
    assert(@abs(cmd.mouse_delta_y) <= MAX_MOUSE_DELTA_POINTS);
    return cmd;
}

// =============================================================================
// Bot AI tunables
// =============================================================================

/// Hard cap on the number of bots in offline mode. Equal to
/// `MAX_NET_PLAYERS` because bots occupy peer slots and there
/// are exactly that many slots. CLAUDE rule 4.
pub const MAX_BOTS: u32 = limits.MAX_NET_PLAYERS;

/// Bot fires when the angle between aim and target is below this
/// threshold. ~3° total (yaw + pitch combined), tight enough that
/// blind firing is rare, loose enough that the rate-limited aim
/// snap can usually settle into the firing cone within a couple
/// of ticks.
pub const FIRE_ANGLE_THRESHOLD_RAD: f32 = 0.05;

/// Hard cap on per-tick mouse delta the AI emits. Equivalent to
/// 60 points × 0.0025 rad/point = 0.15 rad/tick = 19.2 rad/s,
/// or ~1100 deg/s. Fast enough to track a strafing target,
/// slow enough that the snap is not super-human (would otherwise
/// land in the firing cone in a single tick from any starting
/// orientation). CLAUDE rule 4: rate cap is the difference
/// between "AI" and "aimbot".
pub const MAX_AIM_DELTA_POINTS_PER_TICK: f32 = 60.0;

/// Minimum distance (m) a fresh bot spawn keeps from the host. The
/// arena is 64 m wide; 24 m means even a bot running straight in
/// needs ~4 s to reach the host, which keeps the opening fair.
pub const BOT_SPAWN_MIN_DISTANCE_M: f32 = 24.0;

/// Keep bot spawns this far inside the arena walls so the capsule
/// sweep never starts embedded in a wall brush.
const BOT_SPAWN_MARGIN_M: f32 = 4.0;

/// Bounded rejection-sampling budget for a far-enough spawn.
/// CLAUDE rule 4: every loop is capped. If every candidate lands
/// inside the min-distance ring (only likely with the host dead
/// centre of a tiny arena), `botSpawnPose` keeps the farthest one
/// sampled rather than looping forever.
const BOT_SPAWN_MAX_ATTEMPTS: u32 = 32;

/// Clearance used by `hasStandingRoom`, beyond the player capsule.
const STANDING_CLEARANCE_M: f32 = 0.3;

comptime {
    assert(FIRE_ANGLE_THRESHOLD_RAD > 0.0);
    assert(MAX_AIM_DELTA_POINTS_PER_TICK > 0.0);
    assert(BOT_SPAWN_MIN_DISTANCE_M > 0.0);
    assert(BOT_SPAWN_MARGIN_M > 0.0);
    assert(BOT_SPAWN_MAX_ATTEMPTS > 0);
}

// =============================================================================
// Spawning
// =============================================================================

/// Pick a deterministic-random spawn pose for an offline bot,
/// biased far from the host. Rejection-samples up to
/// `BOT_SPAWN_MAX_ATTEMPTS` points in the arena's playable
/// rectangle, taking the first that clears `BOT_SPAWN_MIN_DISTANCE_M`
/// from `host_xy` (else the farthest sampled), and faces the host.
///
/// Why not `peer_players.peerSpawnForSlot`: that round-robins the
/// box map's two fixed spawns, which put bot slot 0 *on* the host's
/// own spawn and kept every bot ~20 m away on the same axis. This
/// scatters bots across the arena and guarantees a standoff so the
/// host isn't deleted before it can move. Seeded from `(global_seed, slot)` so
/// the opening layout replays from CLI args alone. The z component
/// is that of a spawn on the ground floor, the only one it picks from.
///
/// CLAUDE rule 5: under 70 lines.
pub fn botSpawnPose(
    global_seed: u64,
    slot: u32,
    host_xy: math.Vec3,
    bvh: *const accel.Bvh,
) teams.Spot {
    // Two preconditions per CLAUDE rule 3.
    assert(slot < MAX_BOTS);
    assert(std.math.isFinite(host_xy.x()));
    assert(std.math.isFinite(host_xy.y()));

    var rng = spawnRng(global_seed, slot);

    // Per-axis, per-side sampling bounds — §6.1 retires the old
    // square-and-centred `ARENA_HALF` scalar (CLAUDE rule 11).
    const min_x = maps.active.bounds_min.x() + BOT_SPAWN_MARGIN_M;
    const max_x = maps.active.bounds_max.x() - BOT_SPAWN_MARGIN_M;
    const min_y = maps.active.bounds_min.y() + BOT_SPAWN_MARGIN_M;
    const max_y = maps.active.bounds_max.y() - BOT_SPAWN_MARGIN_M;
    // Pair assertion (CLAUDE rule 3) replacing the old `max_xy > 0.0`.
    assert(min_x < max_x);
    assert(min_y < max_y);
    // Moved from the top-of-file comptime block: `maps.active` is a
    // runtime pointer, so this can't run at comptime (CLAUDE rule 16
    // — the check still exists, it just moved).
    assert(BOT_SPAWN_MIN_DISTANCE_M < @max(max_x - min_x, max_y - min_y));
    const min_dist_sq = BOT_SPAWN_MIN_DISTANCE_M * BOT_SPAWN_MIN_DISTANCE_M;

    // Fallback: the map spawn farthest from the host. Spawns are open
    // floor by design, so even if every sample lands in cover the bot
    // never starts embedded in a brush.
    const fallback = farthestSpawn(host_xy);
    var best_x: f32 = fallback.x();
    var best_y: f32 = fallback.y();
    // -1 so the first open sample always replaces the fallback; the
    // fallback is only for when no sample has standing room.
    var best_dist_sq: f32 = -1.0;

    var attempt: u32 = 0;
    while (attempt < BOT_SPAWN_MAX_ATTEMPTS) : (attempt += 1) {
        const x = random.next_range_f32(&rng, min_x, max_x);
        const y = random.next_range_f32(&rng, min_y, max_y);
        if (!hasStandingRoom(bvh, math.Vec3.init(x, y, figure.SPAWN_ABOVE_FLOOR_M))) continue;
        const dx = x - host_xy.x();
        const dy = y - host_xy.y();
        const dist_sq = dx * dx + dy * dy;
        if (dist_sq > best_dist_sq) {
            best_dist_sq = dist_sq;
            best_x = x;
            best_y = y;
        }
        // Positive form: stop as soon as we clear the standoff ring.
        if (dist_sq >= min_dist_sq) break;
    }

    // Face the host from the chosen spot.
    const yaw = std.math.atan2(host_xy.y() - best_y, host_xy.x() - best_x);
    assert(std.math.isFinite(yaw));
    // Post: inside the map (a sample is inside the margin rectangle;
    // the fallback is a validated spawn). Positive form, rule 11.
    assert(best_x >= maps.active.bounds_min.x());
    assert(best_x <= maps.active.bounds_max.x());
    assert(best_y >= maps.active.bounds_min.y());
    assert(best_y <= maps.active.bounds_max.y());
    return .{ .position = math.Vec3.init(best_x, best_y, figure.SPAWN_ABOVE_FLOOR_M), .yaw = yaw };
}

fn spawnRng(global_seed: u64, slot: u32) random.Rng {
    assert(slot < MAX_BOTS);
    // Independent RNG stream from the patrol driver: salt the seed
    // with an arbitrary odd constant so a bot's spawn pick doesn't
    // consume bits from (or correlate with) its patrol stream
    // (CLAUDE rule 10 — keep the streams decoupled).
    var seed_state = global_seed ^
        (@as(u64, slot) *% 0x9E3779B97F4A7C15) ^ 0xD1B54A32D192ED03;
    const seed = random.splitMix64(&seed_state);
    var rng: random.Rng = undefined;
    random.initInPlace(&rng, seed);
    return rng;
}

/// True when a player could stand at `spawn`, on the floor
/// `figure.SPAWN_ABOVE_FLOOR_M` below it: that floor is there, nothing
/// solid above it within a player's height (an upward ray from just
/// above the floor), and nothing within capsule radius plus
/// clearance at waist height (four horizontal rays). Rays are
/// two-sided, so a point inside a brush hits that brush from inside
/// and is rejected. Points on raised surfaces (the catwalk) also fail,
/// which only means bots never *target* them; they can still walk up.
///
/// Control plane, called a handful of times per waypoint pick — five
/// short BVH rays, a few microseconds.
pub fn hasStandingRoom(bvh: *const accel.Bvh, spawn: math.Vec3) bool {
    assert(spawn.isFinite());
    assert(bvh.tri_count > 0);
    const waist = figure.standingAt(spawn);
    // Beside a raised spawn there may be nothing to stand on.
    const floor_below = accel.traceRay(bvh, math.Ray.init(waist, math.Vec3.z_axis.neg()), figure.PLAYER_HEIGHT * 0.5 + 0.1);
    if (!floor_below.hit) return false;

    // One long upward ray answers two questions. Its first hit must be
    // above head height, and must face *down* (toward the ray). A hit
    // facing up means the ray started inside a solid and is leaving
    // through its top: a point inside a pillar or block wider than the
    // side rays below. Brush normals all point outward, so this is exact.
    const floor_point = spawn.add(math.Vec3.init(0, 0, 0.05 - figure.SPAWN_ABOVE_FLOOR_M));
    const up_length = maps.active.bounds_max.z() + 1.0;
    const up_hit = accel.traceRay(bvh, math.Ray.init(floor_point, math.Vec3.z_axis), up_length);
    if (up_hit.hit) {
        if (up_hit.t < figure.PLAYER_HEIGHT + STANDING_CLEARANCE_M) return false;
        if (faceNormal(up_hit.tri_id).z() > 0) return false;
    }

    // Four long horizontal rays at waist height, with the same facing
    // test: a wall within capsule reach rejects, and a first hit facing
    // away from the point means the point is inside that solid. The
    // upward test alone misses solids whose top is coplanar with the
    // ceiling (floor-to-ceiling pillars), so both are needed.
    const side_length = figure.PLAYER_RADIUS + STANDING_CLEARANCE_M;
    const map_span = maps.active.bounds_max.sub(maps.active.bounds_min).length();
    const directions = [_]math.Vec3{
        math.Vec3.init(1, 0, 0), math.Vec3.init(-1, 0, 0),
        math.Vec3.init(0, 1, 0), math.Vec3.init(0, -1, 0),
    };
    for (directions) |direction| {
        const hit = accel.traceRay(bvh, math.Ray.init(waist, direction), map_span);
        if (!hit.hit) continue;
        if (hit.t < side_length) return false;
        if (faceNormal(hit.tri_id).dot(direction) > 0) return false;
    }
    return true;
}

/// Sideways gap between teammates at the start.
pub const TEAM_GAP_M: f32 = 1.6;

/// Fill in where each side spawns: the map's own spawns, then places in
/// line beside them, nearest first. `maps.active` must alternate its
/// spawns west and east.
pub fn findTeamSpots(table: *teams.Teams, bvh: *const accel.Bvh) void {
    const count: u32 = @intCast(maps.active.spawns.len);
    assert(count >= 2);
    assert(count % 2 == 0);
    for (0..limits.MAX_TEAM_SPOTS) |ring| {
        // 0, 1, -1, 2, -2 and so on.
        const steps: f32 = @floatFromInt((ring + 1) / 2);
        const offset = TEAM_GAP_M * if (ring % 2 == 1) steps else -steps;
        for (0..count) |index| {
            const spawn = peers.peerSpawnForSlot(@intCast(index));
            const beside = math.Vec3.init(-@sin(spawn.yaw), @cos(spawn.yaw), 0).scale(offset);
            const position = spawn.position.add(beside);
            if (ring > 0) {
                if (!hasStandingRoom(bvh, position)) continue;
                // Not on the far side of a wall.
                const way = beside.normalize();
                const waist = figure.standingAt(spawn.position);
                if (accel.traceRay(bvh, math.Ray.init(waist, way), @abs(offset)).hit) continue;
            }
            table.addSpot(if (index % 2 == 0) .west else .east, .{ .position = position, .yaw = spawn.yaw });
        }
    }
    assert(table.spot_counts[0] > 0);
    assert(table.spot_counts[1] > 0);
}

/// Outward normal of baked triangle `tri_id` in `maps.active`. Brushes
/// emit flat per-face normals, so the first vertex's normal is the
/// face's (cylinder sides are radial, still outward).
fn faceNormal(tri_id: u32) math.Vec3 {
    const first_index = tri_id * 3;
    assert(first_index + 2 < maps.active.indices.len); // BVH built from `maps.active`.
    const normal = maps.active.vertices[maps.active.indices[first_index]].normal;
    assert(std.math.isFinite(normal.x()));
    return normal;
}

fn horizontalDistanceSquared(a: math.Vec3, b: math.Vec3) f32 {
    const dx = a.x() - b.x();
    const dy = a.y() - b.y();
    const result = dx * dx + dy * dy;
    assert(std.math.isFinite(result));
    assert(result >= 0);
    return result;
}

/// The map spawn farthest from `from` in XY. Spawns are validated to
/// sit inside the map, and maps place them on open floor.
fn farthestSpawn(from: math.Vec3) math.Vec3 {
    const spawns = maps.active.spawns;
    assert(spawns.len > 0);
    var best = spawns[0];
    for (spawns[1..]) |spawn| {
        if (horizontalDistanceSquared(spawn, from) > horizontalDistanceSquared(best, from)) best = spawn;
    }
    assert(horizontalDistanceSquared(best, from) >= horizontalDistanceSquared(spawns[0], from));
    return best;
}

// =============================================================================
// Aiming
// =============================================================================

/// One tick of turning toward `aim_point` from `me`'s eye, rate-limited
/// like a human wrist, with the trigger pulled once the aim settles.
pub const Aim = struct {
    dx: f32,
    dy: f32,
    fire: f32,
    horizontal_distance_m: f32,
};

/// Turn toward `aim_point` and decide whether to fire. Shared by the
/// gameplay bot and the VOPR (`vopr.zig`), so the VOPR's fights use the
/// same aim the game does.
pub fn aimAt(me: *const pawn.Player, aim_point: math.Vec3) Aim {
    const delta = aim_point.sub(pawn.eyePosition(me));
    const dx = delta.x();
    const dy = delta.y();
    const dz = delta.z();
    assert(std.math.isFinite(dx));
    assert(std.math.isFinite(dz));

    const desired_yaw = std.math.atan2(dy, dx);
    const horizontal_distance = std.math.sqrt(dx * dx + dy * dy);
    const desired_pitch: f32 = if (horizontal_distance > 1e-6)
        std.math.atan2(dz, horizontal_distance)
    else
        0.0;

    const turn = computeAimDeltas(
        me.yaw,
        me.pitch,
        desired_yaw,
        desired_pitch,
        MAX_AIM_DELTA_POINTS_PER_TICK,
    );

    // Fire gate (see `fireGate`): the trigger is pulled the tick
    // the *pre-rotation* aim error first falls inside the
    // threshold, the same semantic as a player squeezing the
    // moment the reticle settles. CLAUDE rule 11: positive form.
    const yaw_err = wrapToPi(desired_yaw - me.yaw);
    const pitch_err = desired_pitch - me.pitch;
    return .{
        .dx = turn.dx,
        .dy = turn.dy,
        .fire = if (fireGate(yaw_err, pitch_err)) 1.0 else 0.0,
        .horizontal_distance_m = horizontal_distance,
    };
}

/// Fire-gate decision: true once both yaw and pitch errors fall
/// inside `FIRE_ANGLE_THRESHOLD_RAD`. Evaluated on the pre-rotation
/// error so the bot fires the tick it first lines up.
///
/// Why this gate matters beyond "bots can shoot": a missed shot
/// stamps a decal on whatever wall it hits, and decals are how the
/// level visually accumulates the firefight. With the gate disabled
/// bots became target dummies and the box-map walls stayed pristine
/// — "we lost bullet holes" was the symptom. Decals on `.capsule`
/// hits are suppressed elsewhere, so this only produces wall decals
/// from missed bot shots, never floating ones on the host capsule.
///
/// CLAUDE rule 20: primitive args, no `*Bot`.
fn fireGate(yaw_err: f32, pitch_err: f32) bool {
    assert(std.math.isFinite(yaw_err));
    assert(std.math.isFinite(pitch_err));
    return @abs(yaw_err) < FIRE_ANGLE_THRESHOLD_RAD and
        @abs(pitch_err) < FIRE_ANGLE_THRESHOLD_RAD;
}

/// Rate-limited aim-delta computation. Returns the
/// `mouse_delta_x` / `mouse_delta_y` values that would rotate
/// `(current_yaw, current_pitch)` toward `(desired_yaw,
/// desired_pitch)` through `player.update`'s integration
/// (`yaw -= dx * SENS`), clamped at `±max_points` per axis.
///
/// CLAUDE rule 20: primitive args — no `*Bot` /
/// `*Player` so the compiler can register-cache. CLAUDE rule
/// 5: 14 lines.
fn computeAimDeltas(
    current_yaw: f32,
    current_pitch: f32,
    desired_yaw: f32,
    desired_pitch: f32,
    max_points: f32,
) struct { dx: f32, dy: f32 } {
    assert(max_points > 0.0);
    assert(std.math.isFinite(desired_yaw));

    var yaw_diff = desired_yaw - current_yaw;
    yaw_diff = wrapToPi(yaw_diff);
    const pitch_diff = desired_pitch - current_pitch;

    // `player.update`: yaw -= dx * SENS → dx = (current - desired) / SENS = -diff / SENS.
    const dx = -yaw_diff / pawn.MOUSE_SENSITIVITY_RAD_PER_POINT;
    const dy = -pitch_diff / pawn.MOUSE_SENSITIVITY_RAD_PER_POINT;
    return .{
        .dx = std.math.clamp(dx, -max_points, max_points),
        .dy = std.math.clamp(dy, -max_points, max_points),
    };
}

/// Wrap an angle difference into `(-π, π]`. Necessary because
/// `desired_yaw - current_yaw` can land at e.g. +π + ε when
/// the shortest rotation is actually -π + ε. CLAUDE rule 20:
/// primitive in, primitive out.
fn wrapToPi(a: f32) f32 {
    // Callers pass finite angle *differences*; a NaN/inf would make
    // the reduction below meaningless (CLAUDE rule 3).
    assert(std.math.isFinite(a));
    // O(1) reduction into [-π, π] via round-to-nearest, replacing
    // the old unbounded `while` subtract loops (CLAUDE rule 4: every
    // loop — here, none — has a hard bound). `@round` is
    // round-half-away-from-zero, deterministic across builds.
    const two_pi = 2.0 * std.math.pi;
    const x = a - two_pi * @round(a / two_pi);
    // Allow a hair of float slack at the rails (CLAUDE rule 3).
    assert(@abs(x) <= std.math.pi + 1e-4);
    return x;
}

// =============================================================================
// BotDriver internal helpers
// =============================================================================

/// Pick one of {-1.0, 0.0, +1.0} uniformly at random.
fn nextAxis(r: *random.Rng) f32 {
    const v = random.next_u32_below(r, 3);
    assert(v < 3);
    const axis: f32 = switch (v) {
        0 => -1.0,
        1 => 0.0,
        2 => 1.0,
        else => unreachable, // `next_u32_below(_, 3)` returns 0..3.
    };
    // Post: exactly one of the three discrete axis values (rule 3).
    assert(axis == -1.0 or axis == 0.0 or axis == 1.0);
    return axis;
}

/// One-pole IIR low-pass: `y[n] = alpha * y[n-1] + (1 - alpha)
/// * x[n]`. Used to smooth the bench driver's mouse delta stream.
inline fn lowPass(prev: f32, raw: f32, alpha: f32) f32 {
    // A one-pole IIR coefficient is a convex weight (CLAUDE rule 3,
    // split per the one-assert-per-property guidance).
    assert(alpha >= 0.0);
    assert(alpha <= 1.0);
    return alpha * prev + (1.0 - alpha) * raw;
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;
const test_arena = @import("../maps/test_arena.zig");

// ---- BotDriver determinism tests ----

test "BotDriver: determinism over 1024 ticks" {
    var a: BotDriver = undefined;
    var b: BotDriver = undefined;
    botDriverInitInPlace(&a, 0xDEADBEEF, 3);
    botDriverInitInPlace(&b, 0xDEADBEEF, 3);

    var tick: u32 = 0;
    while (tick < 1024) : (tick += 1) {
        const cmd_a = next(&a, tick);
        const cmd_b = next(&b, tick);
        try testing.expectEqual(cmd_a, cmd_b);
    }
}

test "BotDriver: different slots produce different streams" {
    var a: BotDriver = undefined;
    var b: BotDriver = undefined;
    botDriverInitInPlace(&a, 0xC0FFEE_42, 0);
    botDriverInitInPlace(&b, 0xC0FFEE_42, 7);

    var any_differ = false;
    var tick: u32 = 0;
    while (tick < 64) : (tick += 1) {
        const cmd_a = next(&a, tick);
        const cmd_b = next(&b, tick);
        if (!std.meta.eql(cmd_a, cmd_b)) {
            any_differ = true;
            break;
        }
    }
    try testing.expect(any_differ);
}

test "BotDriver: fire duty cycle holds for FIRE_HOLD_TICKS, releases for FIRE_HOLD_TICKS" {
    var d: BotDriver = undefined;
    botDriverInitInPlace(&d, 1, 0);

    var tick: u32 = 0;
    while (tick < FIRE_PERIOD_TICKS) : (tick += 1) {
        const cmd = next(&d, tick);
        const expected: f32 = if (tick < FIRE_HOLD_TICKS) 1.0 else 0.0;
        try testing.expectEqual(expected, cmd.fire);
    }
}

test "BotDriver: bounds — every emitted axis is in [-1, +1]" {
    var d: BotDriver = undefined;
    botDriverInitInPlace(&d, 12345, 0);
    var tick: u32 = 0;
    while (tick < 2048) : (tick += 1) {
        const cmd = next(&d, tick);
        try testing.expect(cmd.move_forward >= -1.0 and cmd.move_forward <= 1.0);
        try testing.expect(cmd.move_right >= -1.0 and cmd.move_right <= 1.0);
        try testing.expect(@abs(cmd.mouse_delta_x) <= MAX_MOUSE_DELTA_POINTS);
        try testing.expect(@abs(cmd.mouse_delta_y) <= MAX_MOUSE_DELTA_POINTS);
        try testing.expect(cmd.jump == 0.0);
        try testing.expect(cmd.fire == 0.0 or cmd.fire == 1.0);
    }
}

test "BotDriver: view_tick is zero on driver output (harness stamps it)" {
    var d: BotDriver = undefined;
    botDriverInitInPlace(&d, 99, 1);
    var tick: u32 = 0;
    while (tick < 16) : (tick += 1) {
        const cmd = next(&d, tick);
        try testing.expectEqual(@as(u32, 0), cmd.view_tick);
    }
}

test "BotDriver: movement axes change at most once per MOVE_CHANGE_PERIOD ticks" {
    var d: BotDriver = undefined;
    botDriverInitInPlace(&d, 77, 0);
    const first: input_state.FrameCommand = next(&d, 0);
    var tick: u32 = 1;
    while (tick < MOVE_CHANGE_PERIOD_TICKS) : (tick += 1) {
        const cmd = next(&d, tick);
        try testing.expectEqual(first.move_forward, cmd.move_forward);
        try testing.expectEqual(first.move_right, cmd.move_right);
    }
}

// ---- Bot AI tests (Pass 7.6) ----

/// Build an empty BVH for tests that don't need wall occlusion.
/// Sweep / ray APIs short-circuit on `tri_count == 0`.
/// BVH of `maps.active` (the default arena), for tests whose sampling
/// must respect real cover.
fn activeMapBvhForTest() !*accel.Bvh {
    const bvh = try testing.allocator.create(accel.Bvh);
    geom.buildTree(bvh, maps.active);
    return bvh;
}

test "computeAimDeltas: zero error produces zero delta" {
    const aim = computeAimDeltas(1.5, 0.1, 1.5, 0.1, 100.0);
    try testing.expectApproxEqAbs(@as(f32, 0.0), aim.dx, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.0), aim.dy, 1e-5);
}

test "computeAimDeltas: positive yaw error produces negative dx (player.update sign)" {
    // `player.update` does `yaw -= dx * SENS`. To increase yaw
    // (current → larger), dx must be negative.
    const sens = pawn.MOUSE_SENSITIVITY_RAD_PER_POINT;
    const aim = computeAimDeltas(0.0, 0.0, 0.1, 0.0, 1000.0);
    try testing.expect(aim.dx < 0.0);
    // Magnitude check: |dx * SENS| ≈ 0.1
    try testing.expectApproxEqAbs(@as(f32, 0.1), @abs(aim.dx) * sens, 1e-5);
}

test "computeAimDeltas: clamps at max_points per axis" {
    // 1 rad of yaw error / 0.0025 rad/point = 400 points raw; clamp at 50.
    const aim = computeAimDeltas(0.0, 0.0, 1.0, 0.0, 50.0);
    try testing.expectApproxEqAbs(@as(f32, -50.0), aim.dx, 1e-5);
}

test "computeAimDeltas: yaw wrap chooses shortest rotation" {
    // current_yaw = +π - 0.1, desired = -π + 0.1.
    // Raw diff = -2π + 0.2; wrap to +0.2 → dx < 0 (clamped).
    const current = std.math.pi - 0.1;
    const desired = -std.math.pi + 0.1;
    const aim = computeAimDeltas(current, 0.0, desired, 0.0, 1000.0);
    try testing.expect(aim.dx < 0.0);
}

test "wrapToPi: idempotent on values already in (-π, π]" {
    try testing.expectApproxEqAbs(@as(f32, 0.5), wrapToPi(0.5), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, -0.5), wrapToPi(-0.5), 1e-6);
}

test "wrapToPi: maps +3π/2 to -π/2" {
    const a = wrapToPi(1.5 * std.math.pi);
    try testing.expectApproxEqAbs(-0.5 * std.math.pi, a, 1e-5);
}

test "botSpawnPose: every spawn lands inside the playable rectangle" {
    const bvh = try activeMapBvhForTest();
    defer testing.allocator.destroy(bvh);
    // Sampling is clamped to [min_x, max_x] x [min_y, max_y] against
    // the live map (§6.1), so this holds for every slot regardless
    // of the draw; yaw is always finite.
    const host = math.Vec3.init(-10, 0, 1);
    const min_x = maps.active.bounds_min.x() + BOT_SPAWN_MARGIN_M;
    const max_x = maps.active.bounds_max.x() - BOT_SPAWN_MARGIN_M;
    const min_y = maps.active.bounds_min.y() + BOT_SPAWN_MARGIN_M;
    const max_y = maps.active.bounds_max.y() - BOT_SPAWN_MARGIN_M;
    var slot: u32 = 0;
    while (slot < MAX_BOTS) : (slot += 1) {
        const s = botSpawnPose(0xABCDEF, slot, host, bvh);
        try testing.expect(s.position.x() >= min_x - 1e-3);
        try testing.expect(s.position.x() <= max_x + 1e-3);
        try testing.expect(s.position.y() >= min_y - 1e-3);
        try testing.expect(s.position.y() <= max_y + 1e-3);
        try testing.expect(std.math.isFinite(s.yaw));
    }
}

test "botSpawnPose: keeps the standoff distance from the host" {
    const bvh = try activeMapBvhForTest();
    defer testing.allocator.destroy(bvh);
    // Host in a corner so the far region dominates the arena and the
    // 8-attempt budget reliably clears the 24 m ring — this pins the
    // standoff guarantee deterministically (fixed seed → fixed draw).
    const host = math.Vec3.init(
        maps.active.bounds_min.x() + BOT_SPAWN_MARGIN_M,
        maps.active.bounds_min.y() + BOT_SPAWN_MARGIN_M,
        1,
    );
    const min_sq = BOT_SPAWN_MIN_DISTANCE_M * BOT_SPAWN_MIN_DISTANCE_M;
    var slot: u32 = 0;
    while (slot < 8) : (slot += 1) {
        const s = botSpawnPose(0x13579B, slot, host, bvh);
        const dx = s.position.x() - host.x();
        const dy = s.position.y() - host.y();
        try testing.expect(dx * dx + dy * dy >= min_sq);
    }
}

test "botSpawnPose: deterministic in (seed, slot); distinct slots diverge" {
    const bvh = try activeMapBvhForTest();
    defer testing.allocator.destroy(bvh);
    const host = math.Vec3.init(-10, 0, 1);
    const a = botSpawnPose(0x1234, 2, host, bvh);
    const b = botSpawnPose(0x1234, 2, host, bvh);
    try testing.expectEqual(a.position.x(), b.position.x());
    try testing.expectEqual(a.position.y(), b.position.y());
    try testing.expectEqual(a.yaw, b.yaw);

    // A different slot draws an independent stream.
    const c = botSpawnPose(0x1234, 3, host, bvh);
    try testing.expect(a.position.x() != c.position.x() or a.position.y() != c.position.y());
}

test "hasStandingRoom: rejects points inside or against arena geometry" {
    // Known points on the default arena. The pillar case is the one a
    // short-ray check gets wrong: it is wider than capsule reach and its
    // top is coplanar with the ceiling.
    const bvh = try activeMapBvhForTest();
    defer testing.allocator.destroy(bvh);
    try testing.expect(!hasStandingRoom(bvh, math.Vec3.init(0, 0, 1))); // inside the mid pillar
    try testing.expect(!hasStandingRoom(bvh, math.Vec3.init(-7, 4, 1))); // inside a mid cover box
    try testing.expect(!hasStandingRoom(bvh, math.Vec3.init(0, 18, 1))); // inside the catwalk block
    try testing.expect(!hasStandingRoom(bvh, math.Vec3.init(-31.8, 0, 1))); // touching the west wall
    try testing.expect(hasStandingRoom(bvh, math.Vec3.init(15, 0, 1))); // open floor
    try testing.expect(hasStandingRoom(bvh, math.Vec3.init(0, 10, 1))); // between the ramps
    for (maps.active.spawns) |spawn| try testing.expect(hasStandingRoom(bvh, spawn));
}

test "findTeamSpots: a full team starts at its own end with room between" {
    const bvh = try activeMapBvhForTest();
    defer testing.allocator.destroy(bvh);
    var table: teams.Teams = undefined;
    table.initInPlace(.{ .first_slot = 0, .enemies = 4, .teammates = 3 });
    findTeamSpots(&table, bvh);
    for (0..table.sides.len) |index| {
        const spot = table.spotFor(@intCast(index), 0);
        const west = table.sides[index] == .west;
        try testing.expect(if (west) spot.position.x() < 0 else spot.position.x() > 0);
        try testing.expect(hasStandingRoom(bvh, spot.position));
    }
    for (0..4) |a| for (0..a) |b| {
        const gap = table.spotFor(@intCast(a), 0).position.sub(table.spotFor(@intCast(b), 0).position);
        try testing.expect(gap.length() > 2 * figure.PLAYER_RADIUS);
    };
}
