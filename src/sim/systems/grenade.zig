//! Sim system: grenades, from the throw to the blast.
//!
//! A thrown grenade flies, bounces off the map and goes off a second after
//! its first bounce, so a throw at the floor by someone's feet gives them
//! the same second wherever it was thrown from. The blast hurts everyone
//! near it that no wall covers, the thrower included, but never the
//! thrower's teammates.
//!
//! What a fighter carries and how soon they can throw again live in
//! `weapons.Weapon`, so a respawn refills them along with the rifle.
//!
//! The network carries throws, not grenades. A throw starts on a grid that
//! fits in a packet, so a client that is told of it repeats the whole flight,
//! bounce for bounce, and shows the blast where the server has it. Its own
//! throws it shows at once. `damage.mayHurt` keeps a client's grenades from
//! hurting anybody.

const std = @import("std");
const assert = std.debug.assert;

const accel = @import("../../core/bvh.zig");
const damage = @import("damage.zig");
const decal = @import("../decal_ring.zig");
const input_state = @import("../../game/input_state.zig");
const limits = @import("../../limits.zig");
const math = @import("../../core/math.zig");
const pawn = @import("../../game/player.zig");
const snapshot = @import("../../core/snapshot.zig");
const sounds = @import("../../audio/sounds.zig");
const teams = @import("../teams.zig");
const tick = @import("../tick.zig");
const updraft = @import("../../core/updraft.zig");
const vitals = @import("../health.zig");
const weapons = @import("../weapons.zig");

const SimState = tick.SimState;
const HZ = limits.SIM_HZ;

/// Along the view, plus a little upwards. Fast and heavy: a level throw
/// from standing comes down about 12 m away in 0.7 s.
const THROW_SPEED_M_S: f32 = 17;
const THROW_LIFT_M_S: f32 = 3.5;
/// Share of a run towards the target that the throw keeps. Nothing else the
/// thrower does moves it, so it goes where the crosshair points. With all of
/// the thrower's speed a strafe took it 25 degrees off, and the same aim
/// landed 2 m away falling backwards and 20 m away jumping.
const RUN_SHARE: f32 = 0.5;
/// Heavier than a player, so it arcs down instead of floating.
const GRAVITY_M_S2: f32 = 16;
/// The throwing hand, ahead, left of and below the eye.
const HAND_AHEAD_M: f32 = 0.35;
const HAND_LEFT_M: f32 = 0.22;
const HAND_BELOW_M: f32 = 0.12;
const RADIUS_M: f32 = 0.08;
/// Speed kept by a bounce, straight off the surface and along it.
const BOUNCE: f32 = 0.38;
const SLIDE: f32 = 0.30;
/// Slower than this off a surface, it stops bouncing and rolls.
const SETTLE_M_S: f32 = 0.9;
/// Loud enough to hear bounce.
const CLINK_M_S: f32 = 1.5;
/// Wall contacts followed within one tick. A corner takes two.
const CONTACTS_MAX: u32 = 3;

/// From the first touch to the blast.
pub const FUSE_TICKS: u16 = HZ;
/// Goes off by itself after this long, if it never touches anything.
const FLIGHT_TICKS_MAX: u16 = 3 * HZ;
/// How long a blast stays in the snapshot for the renderer to draw. The
/// smoke is the last of it.
pub const BURST_TICKS: u16 = HZ * 3 / 2;

pub const BLAST_RADIUS_M: f32 = 7.5;
/// Kills a fresh player up to here, then falls off evenly to the edge.
const LETHAL_RADIUS_M: f32 = 2.5;
const EDGE_DAMAGE: f32 = 15;
const SCORCH_RADIUS_M: f32 = 1.4;
const SCORCH_RGBA: u32 = 0x101010_B0;

/// Steps per metre and per metre a second at which a throw starts. Powers
/// of two, so that no float rounding creeps in on the way to a client.
pub const POSITION_STEPS: f32 = 64;
pub const VELOCITY_STEPS: f32 = 1024;

/// All there is to know about a grenade's flight.
pub const Throw = struct {
    /// On the grid of `POSITION_STEPS` and `VELOCITY_STEPS`.
    position: math.Vec3,
    velocity: math.Vec3,
    /// Health table slot of the thrower.
    owner: u8,
    /// The tick in which it left the hand, and flew for the first time.
    tick: u32,
};

/// The last throws, for a reader that keeps its own place, like
/// `combat_log.CombatLog`.
pub const ThrowLog = struct {
    throws: [CAPACITY]Throw,
    /// Throws ever written. Throw number `n` is at `n % CAPACITY`.
    total: u64,

    /// Nobody can throw twice within a frame.
    const CAPACITY: u32 = 64;

    comptime {
        assert(CAPACITY >= vitals.HEALTH_TABLE_SIZE);
        assert(weapons.THROW_TICKS > limits.MAX_SUBSTEPS_PER_FRAME);
    }

    pub fn initInPlace(self: *ThrowLog) void {
        // Slots are only read below `total`.
        self.total = 0;
        assert(self.total == 0);
    }

    pub fn push(self: *ThrowLog, throw: Throw) void {
        assert(throw.owner < vitals.HEALTH_TABLE_SIZE);
        assert(throw.velocity.isFinite());
        self.throws[@intCast(self.total % CAPACITY)] = throw;
        self.total += 1;
    }

    /// The next throw for a reader that has seen `seen` of them, or null. A
    /// reader too far behind skips what was overwritten.
    pub fn next(self: *const ThrowLog, seen: *u64) ?Throw {
        assert(seen.* <= self.total);
        if (seen.* == self.total) return null;
        seen.* = @max(seen.*, self.total -| CAPACITY);
        const throw = self.throws[@intCast(seen.* % CAPACITY)];
        seen.* += 1;
        assert(seen.* <= self.total);
        return throw;
    }
};

pub const Grenade = struct {
    position: math.Vec3,
    velocity: math.Vec3,
    /// Wire id of the thrower.
    owner: u8,
    /// Has touched something, so the fuse is burning.
    lit: bool,
    /// Ticks until it goes off, then ticks left of the blast.
    left: u16,
    burst: bool,
};

pub const Grenades = struct {
    live: [limits.MAX_PROJECTILES]Grenade,
    count: u32,
    /// What the server tells its clients.
    throws: ThrowLog,

    pub fn initInPlace(self: *Grenades) void {
        self.throws.initInPlace();
        self.clear();
    }

    /// The log stays, because its readers count on.
    pub fn clear(self: *Grenades) void {
        // Slots are only read below `count`.
        self.count = 0;
        assert(self.count == 0);
    }

    /// False when every slot is taken. The thrower keeps the grenade then.
    fn add(self: *Grenades, grenade: Grenade) bool {
        assert(self.count <= self.live.len);
        assert(grenade.velocity.isFinite());
        if (self.count == self.live.len) return false;
        self.live[self.count] = grenade;
        self.count += 1;
        return true;
    }
};

/// Throw if the button is down and there is one to throw. The rifle cannot
/// fire while the hand is busy.
pub fn handle(self: *SimState, id: u8, cmd: *input_state.FrameCommand) void {
    if (!self.rules.grenades) return;
    const weapon = damage.weaponOf(self, id);
    const player = damage.playerOf(self, id);
    assert(weapon.grenades <= weapons.GRENADES_CARRIED);
    assert(weapon.throw_ticks <= weapons.THROW_TICKS);
    weapon.throw_ticks -|= 1;
    remember(self, id, cmd.grenade != 0);
    const ready = weapon.throw_ticks == 0 and weapon.grenades > 0 and !pawn.swingBlocksFire(player);
    if (weapon.throw_queued > 0 and ready) {
        const throw: Throw = .{
            .position = onGrid(handPosition(player, self.bvh), POSITION_STEPS),
            .velocity = onGrid(throwVelocity(player), VELOCITY_STEPS),
            .owner = @intCast(vitals.healthIndexForId(id)),
            .tick = @truncate(self.tick_index),
        };
        if (self.grenades.add(leavingHand(&throw))) {
            self.grenades.throws.push(throw);
            weapon.grenades -= 1;
            weapon.throw_ticks = weapons.THROW_TICKS;
            weapon.throw_queued = 0;
            damage.play(self, sounds.SOUND_ID_SWING, weapons.IMPACT_VOICE_PRIORITY, player.position);
        }
    }
    if (weapons.throwBlocksFire(weapon)) {
        cmd.fire = 0;
        weapon.burst_remaining = 0;
    }
}

fn onGrid(vector: math.Vec3, steps_per_unit: f32) math.Vec3 {
    return snapshot.fromSteps(snapshot.toSteps(vector, steps_per_unit), steps_per_unit);
}

fn leavingHand(throw: *const Throw) Grenade {
    assert(throw.owner < vitals.HEALTH_TABLE_SIZE);
    assert(throw.position.isFinite());
    return .{
        .position = throw.position,
        .velocity = throw.velocity,
        .owner = if (throw.owner == vitals.HOST_INDEX) snapshot.PLAYER_ID_HOST else throw.owner,
        .lit = false,
        .left = FLIGHT_TICKS_MAX,
        .burst = false,
    };
}

/// Show another player's throw that the server reports to this client.
/// `late_ticks` is how long ago it was, at the moment the client draws. A
/// grenade that has gone off by then is old news and stays away.
pub fn showThrow(self: *SimState, throw: *const Throw, late_ticks: u32) void {
    assert(!damage.mayHurt(self));
    // Its own are in the air already. Only a damaged packet says this.
    if (throw.owner == vitals.HOST_INDEX) return;
    var grenade = leavingHand(throw);
    for (0..@min(late_ticks, FLIGHT_TICKS_MAX + FUSE_TICKS)) |_| {
        _ = fly(&grenade, self.bvh, tick.TICK_PERIOD_S);
        grenade.left -= 1;
        if (grenade.left == 0) return;
    }
    assert(!grenade.burst);
    // A full table drops it. The server's is as large, so that is rare.
    if (!self.grenades.add(grenade)) return;
    damage.play(self, sounds.SOUND_ID_SWING, weapons.IMPACT_VOICE_PRIORITY, throw.position);
}

/// Keep a press for a moment, so one made during a swing or just before the
/// next throw is ready still throws. Death and the end of a round drop it.
fn remember(self: *SimState, id: u8, pressed: bool) void {
    const weapon = damage.weaponOf(self, id);
    assert(weapon.throw_queued <= weapons.THROW_QUEUE_TICKS);
    const playing = self.match.phase == .live and vitals.isAlive(&self.health, vitals.healthIndexForId(id));
    if (pressed) {
        weapon.throw_queued = weapons.THROW_QUEUE_TICKS;
    } else {
        weapon.throw_queued = if (playing) weapon.throw_queued -| 1 else 0;
    }
    assert(weapon.throw_queued <= weapons.THROW_QUEUE_TICKS);
}

fn throwVelocity(player: *const pawn.Player) math.Vec3 {
    const aim = pawn.lookDirection(player);
    const ahead = math.Vec3.init(@cos(player.yaw), @sin(player.yaw), 0);
    const run = @max(player.velocity.dot(ahead), 0) * RUN_SHARE;
    // Along the aim, so running never lifts or lowers the arc's angle.
    const velocity = aim.scale(THROW_SPEED_M_S + run).add(math.Vec3.init(0, 0, THROW_LIFT_M_S));
    assert(velocity.isFinite());
    assert(velocity.length() > THROW_LIFT_M_S);
    return velocity;
}

/// Where the grenade leaves the hand: beside the eye, or at the eye when a
/// wall is in the way, so that nobody throws through a corner.
fn handPosition(player: *const pawn.Player, bvh: *const accel.Bvh) math.Vec3 {
    const eye = pawn.eyePosition(player);
    const left = math.Vec3.init(-@sin(player.yaw), @cos(player.yaw), 0);
    const reach = pawn.lookDirection(player).scale(HAND_AHEAD_M).add(left.scale(HAND_LEFT_M)).add(math.Vec3.init(0, 0, -HAND_BELOW_M));
    const distance = reach.length();
    assert(distance > 0);
    assert(eye.isFinite());
    const blocked = accel.traceRay(bvh, math.Ray.init(eye, reach.scale(1 / distance)), distance + 2 * RADIUS_M).hit;
    return if (blocked) eye else eye.add(reach);
}

/// Take over the server's count of what this client carries. The client
/// predicts its own throw, so the server's older count waits until the
/// throw is over. A dead player has none, or the button would show a throw
/// the server never makes.
pub fn adoptCount(weapon: *weapons.Weapon, player: *const snapshot.PlayerSnapshot) void {
    assert(player.health <= vitals.MAX_HP);
    if (weapons.throwAge(weapon) != null) return;
    const carried = if (player.health > 0) snapshot.unpackGrenades(player.flags) else 0;
    // The packet decides this number, so it is bounded and not asserted.
    weapon.grenades = @min(carried, weapons.GRENADES_CARRIED);
    assert(weapon.grenades <= weapons.GRENADES_CARRIED);
}

/// Move every grenade one tick and set off those whose time is up.
pub fn step(self: *SimState, dt_seconds: f32) void {
    assert(dt_seconds > 0);
    assert(self.grenades.count <= limits.MAX_PROJECTILES);
    var index: u32 = 0;
    // A finished one is replaced by the last, which has not moved yet.
    while (index < self.grenades.count) {
        const grenade = &self.grenades.live[index];
        if (!grenade.burst and !isPresent(self, grenade.owner)) grenade.* = finished(grenade.*);
        if (!grenade.burst) {
            const knock = fly(grenade, self.bvh, dt_seconds);
            if (knock > CLINK_M_S) damage.play(self, sounds.SOUND_ID_CLINK, weapons.IMPACT_VOICE_PRIORITY, grenade.position);
        }
        grenade.left -|= 1;
        if (grenade.left > 0) {
            index += 1;
        } else if (grenade.burst) {
            self.grenades.count -= 1;
            grenade.* = self.grenades.live[self.grenades.count];
        } else {
            explode(self, grenade);
            index += 1;
        }
    }
}

/// The thrower left the game, and their slot may soon be someone else's.
fn finished(grenade: Grenade) Grenade {
    assert(!grenade.burst);
    var gone = grenade;
    gone.burst = true;
    gone.left = 1;
    assert(gone.owner == grenade.owner);
    return gone;
}

fn isPresent(self: *const SimState, id: u8) bool {
    if (id == snapshot.PLAYER_ID_HOST) return true;
    assert(id < limits.MAX_NET_PLAYERS);
    // A client is not told who left. Their last grenade still goes off
    // there, and hurts nobody.
    if (!damage.mayHurt(self)) return true;
    const peer_players = self.peer_players orelse return false;
    return peer_players.state[id] == .active;
}

/// Returns the speed of the hardest knock against the map.
pub fn fly(grenade: *Grenade, bvh: *const accel.Bvh, dt_seconds: f32) f32 {
    assert(grenade.position.isFinite());
    assert(!grenade.burst);
    // Lifts carry grenades too, to clear the top before following.
    const fall = grenade.velocity.z();
    const lifted = updraft.carries(bvh.updrafts, grenade.position, fall);
    grenade.velocity.v[2] = if (lifted) updraft.rise(fall, dt_seconds) else fall - GRAVITY_M_S2 * dt_seconds;
    var left_s = dt_seconds;
    var hardest: f32 = 0;
    for (0..CONTACTS_MAX) |_| {
        const speed = grenade.velocity.length();
        if (speed < 1e-3 or left_s <= 0) break;
        const way = grenade.velocity.scale(1 / speed);
        const travel = speed * left_s;
        const contact = touch(bvh, grenade.position, way, travel) orelse {
            grenade.position = grenade.position.add(way.scale(travel));
            break;
        };
        grenade.position = grenade.position.add(way.scale(contact.distance));
        left_s -= contact.distance / speed;
        hardest = @max(hardest, -grenade.velocity.dot(contact.normal));
        grenade.velocity = bounced(grenade.velocity, contact.normal);
        if (!grenade.lit) grenade.left = FUSE_TICKS;
        grenade.lit = true;
    }
    assert(grenade.position.isFinite());
    return hardest;
}

/// Shallower than this counts as this, which bounds the look ahead.
const STEEPNESS_MIN: f32 = 0.03;

const Contact = struct { distance: f32, normal: math.Vec3 };

/// How far the ball can go before its surface meets the map, if it does.
fn touch(bvh: *const accel.Bvh, from: math.Vec3, way: math.Vec3, travel: f32) ?Contact {
    assert(travel > 0);
    assert(@abs(way.length() - 1) < 1e-3);
    // Looks further than it goes, because at a shallow angle the surface
    // of the ball touches long before its centre would.
    const hit = accel.traceRay(bvh, math.Ray.init(from, way), travel + RADIUS_M / STEEPNESS_MIN);
    if (!hit.hit) return null;
    const corner = bvh.src_indices[hit.tri_id * 3];
    var normal = bvh.src_vertices[corner].normal;
    if (normal.dot(way) > 0) normal = normal.neg();
    const steepness = @max(-normal.dot(way), STEEPNESS_MIN);
    const distance = @max(hit.t - RADIUS_M / steepness, 0);
    return if (distance < travel) .{ .distance = distance, .normal = normal } else null;
}

fn bounced(velocity: math.Vec3, normal: math.Vec3) math.Vec3 {
    // `touch` turned the normal against the flight. Along a surface both are
    // at right angles, and rounding may put this a hair above zero.
    const into = @min(velocity.dot(normal), 0);
    assert(into <= 0);
    assert(@abs(normal.lengthSquared() - 1) < 1e-2);
    const along = velocity.sub(normal.scale(into));
    // Rolling loses speed every tick, so it gets a gentler share.
    if (-into < SETTLE_M_S) return along.scale(0.97);
    return along.scale(SLIDE).add(normal.scale(-into * BOUNCE));
}

fn explode(self: *SimState, grenade: *Grenade) void {
    assert(!grenade.burst);
    grenade.burst = true;
    grenade.left = BURST_TICKS;
    grenade.velocity = math.Vec3.zero;
    const at = grenade.position;
    const owner = grenade.owner;
    decal.push(self.decal_ring, .{
        .position = at,
        .normal = math.Vec3.z_axis,
        .color = SCORCH_RGBA,
        .radius_metres = SCORCH_RADIUS_M,
        .tick_spawned = @truncate(self.tick_index),
    });
    damage.play(self, sounds.SOUND_ID_BLAST, weapons.FIRE_VOICE_PRIORITY, at);
    if (!damage.mayHurt(self)) return;
    const owner_slot = vitals.healthIndexForId(owner);
    for (0..vitals.HEALTH_TABLE_SIZE) |index| {
        const target = damage.fighterId(self, @intCast(index)) orelse continue;
        if (teams.allied(self.teams, owner_slot, @intCast(index))) continue;
        const harm = harmTo(damage.playerOf(self, target), at, self.bvh);
        if (harm == 0) continue;
        const outcome = damage.strike(self, .{ .attacker = owner, .target = target, .damage = harm, .kind = .grenade, .from = at });
        assert(outcome != .already_dead);
        if (owner == snapshot.PLAYER_ID_HOST and target != owner) damage.confirmHostHit(self, outcome == .killed);
    }
}

/// What a blast at `at` does to `player`: nothing from out of range or
/// behind a wall.
pub fn harmTo(player: *const pawn.Player, at: math.Vec3, bvh: *const accel.Bvh) u16 {
    assert(at.isFinite());
    comptime assert(LETHAL_RADIUS_M < BLAST_RADIUS_M);
    const half: f32 = pawn.PLAYER_HEIGHT * 0.5;
    const height = std.math.clamp(at.z(), player.position.z() - half, player.position.z() + half);
    const nearest = math.Vec3.init(player.position.x(), player.position.y(), height);
    const distance = @max(nearest.sub(at).length() - pawn.PLAYER_RADIUS, 0);
    if (distance >= BLAST_RADIUS_M) return 0;
    // Either the chest or the head in the open is enough.
    if (!open(bvh, at, pawn.bodyCenterPosition(player)) and !open(bvh, at, pawn.eyePosition(player))) return 0;
    const share = std.math.clamp((distance - LETHAL_RADIUS_M) / (BLAST_RADIUS_M - LETHAL_RADIUS_M), 0, 1);
    const harm: u16 = @intFromFloat(@round(std.math.lerp(@as(f32, vitals.MAX_HP), EDGE_DAMAGE, share)));
    assert(harm > 0);
    assert(harm <= vitals.MAX_HP);
    return harm;
}

fn open(bvh: *const accel.Bvh, from: math.Vec3, to: math.Vec3) bool {
    const way = to.sub(from);
    const distance = way.length();
    assert(std.math.isFinite(distance));
    if (distance < 1e-3) return true;
    return !accel.traceRay(bvh, math.Ray.init(from, way.scale(1 / distance)), distance).hit;
}

/// Copy what the renderer draws into a snapshot.
pub fn copyLive(self: *const Grenades, out: []snapshot.ProjectileSnapshot) u32 {
    assert(self.count <= out.len);
    for (self.live[0..self.count], out[0..self.count]) |*grenade, *shown| {
        assert(grenade.left > 0);
        shown.* = .{
            .position = grenade.position,
            .velocity = grenade.velocity,
            .owner_slot = vitals.healthIndexForId(grenade.owner),
            .state = if (grenade.burst) .burst else if (grenade.lit) .lit else .flying,
            .ticks = if (grenade.burst) BURST_TICKS - grenade.left else grenade.left,
        };
    }
    return self.count;
}

const testing = std.testing;
const test_arena = @import("../../maps/test_arena.zig");

fn testMap() !*accel.Bvh {
    const bvh = try testing.allocator.create(accel.Bvh);
    accel.initInPlace(bvh);
    accel.buildFromMesh(bvh, test_arena.map.vertices, test_arena.map.indices);
    return bvh;
}

test "grenade: bounces lower each time, comes to rest on the floor, and never sinks in" {
    const bvh = try testMap();
    defer testing.allocator.destroy(bvh);
    var grenade: Grenade = .{
        .position = math.Vec3.init(0, 0, 1.6),
        .velocity = math.Vec3.init(3, 1, 3),
        .owner = snapshot.PLAYER_ID_HOST,
        .lit = false,
        .left = FLIGHT_TICKS_MAX,
        .burst = false,
    };
    var hardest: f32 = std.math.inf(f32);
    var knocks: u32 = 0;
    for (0..5 * HZ) |_| {
        const knock = fly(&grenade, bvh, 1.0 / @as(f32, HZ));
        try testing.expect(grenade.position.z() > 0.5 * RADIUS_M);
        if (knock < CLINK_M_S) continue;
        try testing.expect(knock < hardest);
        try testing.expectEqual(FUSE_TICKS, if (knocks == 0) grenade.left else FUSE_TICKS);
        hardest = knock;
        knocks += 1;
    }
    try testing.expect(knocks >= 2);
    try testing.expectApproxEqAbs(RADIUS_M, grenade.position.z(), 0.02);
    try testing.expect(grenade.velocity.length() < 0.2);
}

test "grenade: skimming along a surface is no bounce, whatever the rounding" {
    // From a VOPR match: at right angles, yet the product is 2.4e-7.
    const velocity = math.Vec3.init(7.2662015e0, -4.1951427e0, -2.9973961e-2);
    const normal = math.Vec3.init(4.9999997e-1, 8.6602545e-1, 0);
    try testing.expect(velocity.dot(normal) > 0);
    const after = bounced(velocity, normal);
    try testing.expectApproxEqAbs(velocity.length() * 0.97, after.length(), 1e-3);
}

test "grenade: a fast one cannot pass through a wall" {
    const bvh = try testMap();
    defer testing.allocator.destroy(bvh);
    for (0..64) |index| {
        const angle = @as(f32, @floatFromInt(index)) * std.math.tau / 64;
        var grenade: Grenade = .{
            .position = math.Vec3.init(0, 0, 1.6),
            .velocity = math.Vec3.init(@cos(angle) * 26, @sin(angle) * 26, 4),
            .owner = snapshot.PLAYER_ID_HOST,
            .lit = false,
            .left = FLIGHT_TICKS_MAX,
            .burst = false,
        };
        for (0..3 * HZ) |_| {
            const before = grenade.position;
            _ = fly(&grenade, bvh, 1.0 / @as(f32, HZ));
            // No straight step may cross a surface. One tick can turn a
            // corner, so steps that bounced are left to the next line.
            if (!grenade.lit) try testing.expect(open(bvh, before, grenade.position));
            try testing.expect(grenade.position.z() > 0);
        }
    }
}

test "blast: falls off with distance, and a wall covers unless the head shows" {
    const geom = @import("../../geom/comptime.zig");
    // A floor and a wall whose top is 1.2 m up: it hides a chest, and hides
    // the head too from low down close by.
    const cover = comptime geom.bake(.{
        .brushes = &.{
            geom.box(math.Vec3.init(-20, -20, -1), math.Vec3.init(20, 20, 0)),
            geom.box(math.Vec3.init(1, -5, 0), math.Vec3.init(1.3, 5, 1.2)),
        },
        .spawns = &.{math.Vec3.init(0, 0, 1)},
        .sun_dir = math.Vec3.init(0.3, 0.4, -0.866),
    });
    const bvh = try testing.allocator.create(accel.Bvh);
    defer testing.allocator.destroy(bvh);
    accel.initInPlace(bvh);
    accel.buildFromMesh(bvh, cover.vertices, cover.indices);
    var player: pawn.Player = undefined;
    pawn.initInPlace(&player, math.Vec3.z_axis, 0);

    const low: f32 = RADIUS_M;
    try testing.expectEqual(vitals.MAX_HP, harmTo(&player, math.Vec3.init(-2.5, 0, low), bvh));
    const near = harmTo(&player, math.Vec3.init(-4, 0, low), bvh);
    const far = harmTo(&player, math.Vec3.init(-7.5, 0, low), bvh);
    try testing.expect(near < vitals.MAX_HP);
    try testing.expect(far < near);
    try testing.expect(far > 0);
    try testing.expectEqual(0, harmTo(&player, math.Vec3.init(-8.5, 0, low), bvh));
    // The same distances on the far side of the wall.
    try testing.expectEqual(0, harmTo(&player, math.Vec3.init(1.6, 0, low), bvh));
    try testing.expect(harmTo(&player, math.Vec3.init(3, 0, 1.5), bvh) > 0);
}

test "throw: goes where the crosshair points, however the thrower moves" {
    // Six metres a second is a full run; 5.5 is close to a jump's take-off
    // and to the speed of falling back down.
    const motions = [_]math.Vec3{
        math.Vec3.init(-6, 0, 0),
        math.Vec3.init(0, 6, 0),
        math.Vec3.init(0, -6, 0),
        math.Vec3.init(0, 0, 5.5),
        math.Vec3.init(-6, 0, -5.5),
    };
    for ([_]f32{ -1.2, -0.35, 0, 0.35, 1.2 }) |pitch| {
        var player: pawn.Player = undefined;
        pawn.initInPlace(&player, math.Vec3.z_axis, 0);
        player.pitch = pitch;
        const standing = throwVelocity(&player);
        for (motions) |motion| {
            player.velocity = motion;
            try testing.expect(throwVelocity(&player).sub(standing).length() < 1e-4);
        }
        // A run at the target throws further, and no more to either side.
        player.velocity = math.Vec3.init(6, 6, 0);
        const running = throwVelocity(&player);
        try testing.expect(running.x() > standing.x());
        try testing.expectApproxEqAbs(@as(f32, 0), running.y(), 1e-4);
    }
}

test "fly: a grenade dropped in a lift comes out above it" {
    // It must outlast its fuse in the air, or it would go off at the bottom
    // among its thrower's friends.
    const bvh = try testMap();
    defer testing.allocator.destroy(bvh);
    bvh.updrafts = &.{.{ .min = math.Vec3.init(-1, -1, 0), .max = math.Vec3.init(1, 1, 3) }};
    var inside: Grenade = .{ .position = math.Vec3.init(0, 0, 1), .velocity = math.Vec3.init(0, 0, -8), .owner = 0, .lit = false, .left = FLIGHT_TICKS_MAX, .burst = false };
    var beside = inside;
    beside.position.v[0] = 1.5;
    var highest: f32 = 0;
    for (0..HZ) |_| {
        _ = fly(&inside, bvh, 1.0 / @as(f32, HZ));
        _ = fly(&beside, bvh, 1.0 / @as(f32, HZ));
        highest = @max(highest, inside.position.z());
    }
    try testing.expect(highest > 4.5);
    try testing.expect(beside.position.z() < 1);
}

test "throw: never starts on the far side of a wall" {
    const bvh = try testMap();
    defer testing.allocator.destroy(bvh);
    var player: pawn.Player = undefined;
    pawn.initInPlace(&player, math.Vec3.z_axis, 0);
    // Walk into the map's outer wall, then turn all the way round there.
    var cmd = input_state.zero_command;
    cmd.move_forward = 1;
    for (0..20 * HZ) |_| pawn.update(&player, &cmd, 1.0 / @as(f32, HZ), bvh);
    for (0..64) |index| {
        player.yaw = @as(f32, @floatFromInt(index)) * std.math.tau / 64 - std.math.pi;
        try testing.expect(open(bvh, pawn.eyePosition(&player), handPosition(&player, bvh)));
    }
}
