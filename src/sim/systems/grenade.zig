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
//! Snapshots on the wire do not carry grenades yet. A client runs its own
//! throw to show it, and `mayHurt` keeps that copy from hurting anybody.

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
const vitals = @import("../health.zig");
const weapons = @import("../weapons.zig");

const SimState = tick.SimState;
const HZ = limits.SIM_HZ;

/// Along the view, plus a little upwards, so that aiming straight at
/// someone 8 to 14 m away sets it off beside them.
const THROW_SPEED_M_S: f32 = 13;
const THROW_LIFT_M_S: f32 = 3;
/// The same gravity players jump against.
const GRAVITY_M_S2: f32 = 12;
const RADIUS_M: f32 = 0.08;
/// Speed kept by a bounce, straight off the surface and along it.
const BOUNCE: f32 = 0.38;
const SLIDE: f32 = 0.36;
/// Slower than this off a surface, it stops bouncing and rolls.
const SETTLE_M_S: f32 = 0.9;
/// Loud enough to hear bounce.
const CLINK_M_S: f32 = 1.5;
/// Wall contacts followed within one tick. A corner takes two.
const CONTACTS_MAX: u32 = 3;

const FUSE_TICKS: u16 = HZ;
/// Goes off by itself after this long, if it never touches anything.
const FLIGHT_TICKS_MAX: u16 = 3 * HZ;
/// How long a blast stays in the snapshot for the renderer to draw.
pub const BURST_TICKS: u16 = HZ * 7 / 10;

pub const BLAST_RADIUS_M: f32 = 5;
/// Kills a fresh player up to here, then falls off evenly to the edge.
const LETHAL_RADIUS_M: f32 = 1.4;
const EDGE_DAMAGE: f32 = 12;
const SCORCH_RADIUS_M: f32 = 0.8;
const SCORCH_RGBA: u32 = 0x101010_B0;

const Grenade = struct {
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
    const weapon = damage.weaponOf(self, id);
    const player = damage.playerOf(self, id);
    assert(weapon.grenades <= weapons.GRENADES_CARRIED);
    assert(weapon.throw_ticks <= weapons.THROW_TICKS);
    weapon.throw_ticks -|= 1;
    const wants = cmd.grenade != 0 and weapon.grenades > 0;
    if (wants and weapon.throw_ticks == 0 and !pawn.swingBlocksFire(player)) {
        const aim = pawn.lookDirection(player).scale(THROW_SPEED_M_S);
        const thrown = self.grenades.add(.{
            .position = pawn.eyePosition(player),
            .velocity = aim.add(math.Vec3.init(0, 0, THROW_LIFT_M_S)).add(player.velocity),
            .owner = id,
            .lit = false,
            .left = FLIGHT_TICKS_MAX,
            .burst = false,
        });
        if (thrown) {
            weapon.grenades -= 1;
            weapon.throw_ticks = weapons.THROW_TICKS;
            damage.play(self, sounds.SOUND_ID_SWING, weapons.IMPACT_VOICE_PRIORITY, player.position);
        }
    }
    if (weapons.throwAge(weapon)) |age| if (age < weapons.THROW_NO_FIRE_TICKS) {
        cmd.fire = 0;
        weapon.burst_remaining = 0;
    };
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
    const peer_players = self.peer_players orelse return false;
    return peer_players.state[id] == .active;
}

/// Returns the speed of the hardest knock against the map.
fn fly(grenade: *Grenade, bvh: *const accel.Bvh, dt_seconds: f32) f32 {
    assert(grenade.position.isFinite());
    assert(!grenade.burst);
    grenade.velocity = grenade.velocity.add(math.Vec3.init(0, 0, -GRAVITY_M_S2 * dt_seconds));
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
    const into = velocity.dot(normal);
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
    if (!mayHurt(self)) return;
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

/// A sim that records its inputs is a client predicting a server. Only the
/// server decides who gets hurt.
fn mayHurt(self: *const SimState) bool {
    if (self.input_history != null) assert(self.peer_players == null);
    return self.input_history == null;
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
    pawn.initInPlace(&player, math.Vec3.zero, 0);

    const low: f32 = RADIUS_M;
    try testing.expectEqual(vitals.MAX_HP, harmTo(&player, math.Vec3.init(-1.5, 0, low), bvh));
    const near = harmTo(&player, math.Vec3.init(-3, 0, low), bvh);
    const far = harmTo(&player, math.Vec3.init(-5, 0, low), bvh);
    try testing.expect(near < vitals.MAX_HP);
    try testing.expect(far < near);
    try testing.expect(far > 0);
    try testing.expectEqual(0, harmTo(&player, math.Vec3.init(-6, 0, low), bvh));
    // The same distances on the far side of the wall.
    try testing.expectEqual(0, harmTo(&player, math.Vec3.init(1.6, 0, low), bvh));
    try testing.expect(harmTo(&player, math.Vec3.init(3, 0, 1.5), bvh) > 0);
}
