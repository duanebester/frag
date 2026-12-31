//! Sim system: who a melee swing hits, and what that does.
//!
//! The swing itself, a short dash on a timer, belongs to the player's
//! movement (`game/player.zig`), because a client has to predict it. Here
//! the server decides whether it landed. A hit strips a whole shield, and
//! kills whoever has none left.
//!
//! Swings are judged against where everyone is now. A bullet is judged
//! against what the shooter saw (`lagcomp.zig`), but a swing stays
//! dangerous for 0.15 s, which is longer than a normal connection's delay.

const std = @import("std");
const assert = std.debug.assert;

const accel = @import("../../core/bvh.zig");
const bodies = @import("bodies.zig");
const damage = @import("damage.zig");
const math = @import("../../core/math.zig");
const pawn = @import("../../game/player.zig");
const snapshot = @import("../../core/snapshot.zig");
const sounds = @import("../../audio/sounds.zig");
const teams = @import("../teams.zig");
const tick = @import("../tick.zig");
const vitals = @import("../health.zig");
const weapons = @import("../weapons.zig");

const SimState = tick.SimState;

/// The part of a swing that hits, in ticks since it began.
const HIT_FROM: u8 = 4;
const HIT_UNTIL: u8 = 24;
/// Between the two bodies' centres. Two players touching are 0.8 m apart.
pub const REACH_M: f32 = 1.7;
/// Feet to feet. Someone on a crate is in reach, someone on a floor above
/// is not.
const REACH_HEIGHT_M: f32 = 1.4;
/// Half the swing's width: 50 degrees either side of the view, and 85 for
/// someone at arm's length. Enemies are solid, so a dash that meets one off
/// centre slides around them, and whoever still touches the attacker's
/// shoulder should feel it.
const FACING_COSINE: f32 = 0.643;
const CLOSE_FACING_COSINE: f32 = 0.087;
const CLOSE_M: f32 = bodies.TOUCH_M + 0.3;

/// Distance to `target` if this tick of `attacker`'s swing can hit it.
pub fn reaches(attacker: *const pawn.Player, target: *const pawn.Player, bvh: *const accel.Bvh) ?f32 {
    assert(attacker.position.isFinite());
    assert(target.position.isFinite());
    const age = pawn.swingAge(attacker) orelse return null;
    if (attacker.melee_spent or age < HIT_FROM or age >= HIT_UNTIL) return null;
    const way = target.position.sub(attacker.position);
    if (@abs(way.z()) > REACH_HEIGHT_M) return null;
    const flat = @sqrt(way.x() * way.x() + way.y() * way.y());
    if (flat > REACH_M) return null;
    // Two players can overlap, and then there is no direction to face.
    const ahead = way.x() * @cos(attacker.yaw) + way.y() * @sin(attacker.yaw);
    const facing: f32 = if (flat < CLOSE_M) CLOSE_FACING_COSINE else FACING_COSINE;
    if (flat > 0.1 and ahead < facing * flat) return null;
    const distance = way.length();
    if (distance > 0.1) {
        const ray = math.Ray.init(attacker.position, way.scale(1 / distance));
        if (accel.traceRay(bvh, ray, distance).hit) return null;
    }
    return flat;
}

/// The whole shield, or everything once it is down.
pub fn damageTo(hp: u16) u16 {
    assert(hp > 0);
    assert(hp <= vitals.MAX_HP);
    return if (hp > vitals.BODY_HP) hp - vitals.BODY_HP else hp;
}

const Landing = struct { attacker: u8, target: u8 };

/// Land every swing that connects this tick. All are found before any is
/// applied, so two players who swing at each other can both hit, whatever
/// their slots.
pub fn resolve(self: *SimState) void {
    var landings: [vitals.HEALTH_TABLE_SIZE]Landing = undefined;
    var count: u32 = 0;
    for (0..vitals.HEALTH_TABLE_SIZE) |index| {
        const attacker = damage.fighterId(self, @intCast(index)) orelse continue;
        const player = damage.playerOf(self, attacker);
        // The tick a swing begins is the only one with age 0.
        if (pawn.swingAge(player) == 0) damage.play(self, sounds.SOUND_ID_SWING, weapons.IMPACT_VOICE_PRIORITY, player.position);
        const target = nearestInReach(self, attacker) orelse continue;
        landings[count] = .{ .attacker = attacker, .target = target };
        count += 1;
    }
    assert(count <= landings.len);
    for (landings[0..count]) |landing| land(self, landing);
}

fn nearestInReach(self: *SimState, attacker: u8) ?u8 {
    const player = damage.playerOf(self, attacker);
    if (pawn.swingAge(player) == null) return null;
    const slot = vitals.healthIndexForId(attacker);
    var best: ?u8 = null;
    var nearest = std.math.inf(f32);
    for (0..vitals.HEALTH_TABLE_SIZE) |index| {
        const other: u32 = @intCast(index);
        if (other == slot or teams.allied(self.teams, slot, other)) continue;
        if (self.rules.spares(slot, other)) continue;
        const target = damage.fighterId(self, other) orelse continue;
        const distance = reaches(player, damage.playerOf(self, target), self.bvh) orelse continue;
        if (distance >= nearest) continue;
        nearest = distance;
        best = target;
    }
    if (best) |target| assert(target != attacker);
    return best;
}

fn land(self: *SimState, landing: Landing) void {
    const attacker = damage.playerOf(self, landing.attacker);
    assert(!attacker.melee_spent);
    attacker.melee_spent = true;
    const hp = self.health.hp[vitals.healthIndexForId(landing.target)];
    if (hp == 0) return; // Another swing got there first this tick.
    const by_host = landing.attacker == snapshot.PLAYER_ID_HOST;
    const by_beast = self.rules.isBeast(vitals.healthIndexForId(landing.attacker));
    const usual = if (by_beast) self.rules.goreOf.?(vitals.healthIndexForId(landing.attacker)) else damageTo(hp);
    const amount = if (by_beast or self.rules.harm == null) usual else self.rules.harm.?(vitals.healthIndexForId(landing.target), .melee, usual);
    const outcome = damage.strike(self, .{ .attacker = landing.attacker, .target = landing.target, .damage = amount, .kind = .melee, .from = attacker.position });
    assert(outcome != .already_dead);
    damage.play(self, sounds.SOUND_ID_PUNCH, weapons.FIRE_VOICE_PRIORITY, damage.playerOf(self, landing.target).position);
    if (by_host) damage.confirmHostHit(self, outcome == .killed);
}
