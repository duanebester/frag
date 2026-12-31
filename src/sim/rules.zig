//! What a game decides about a fight. The sim asks here and never knows which
//! game it runs.
//!
//! The defaults are a match between people: shields, healing, and a return to
//! the safest spot. Everyone who takes part in one match needs the same rules,
//! so they are set before the first tick. A game may change them between two
//! rounds, on every machine.
//!
//! A game may also have beasts, which people hunt together. They fill the
//! first slots, on a server as well as offline, so a slot alone says which of
//! the two somebody is.

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const pawn = @import("../game/player.zig");
const snapshot = @import("../core/snapshot.zig");
const teams = @import("teams.zig");
const weapons = @import("weapons.zig");

pub const Rules = struct {
    /// What a blow by a person does to `target`, a slot in the health table.
    /// `usual` is what it would do to a player. Null leaves it at that.
    harm: ?*const fn (target: u32, blow: Blow, usual: u16) u16 = null,
    /// Whether anyone has grenades to throw.
    grenades: bool = true,
    /// Whether everybody carries two guns and may change between them at any
    /// time. Otherwise the choice is made before the first shot of a life.
    two_guns: bool = false,
    /// Whether a rifle fires for as long as the trigger is held, and not in
    /// bursts.
    full_auto: bool = false,
    /// Whether anybody may put a suppressor on their gun.
    suppressors: bool = false,
    /// How many of the first slots belong to beasts. Beasts do not heal, and
    /// do not hurt their own kind.
    beasts: u32 = 0,
    /// Whether people who hunt beasts together can hurt one another. Killing
    /// one costs a kill.
    friendly_fire: bool = false,
    /// What a swing of the beast in `slot` takes. A person's takes a whole
    /// shield, or everything once it is down. A game with beasts needs it.
    goreOf: ?*const fn (slot: u32) u16 = null,
    /// How close the middles of two beasts may come. Two people touch at this
    /// distance, and a longer animal needs more.
    beast_touch_m: f32 = 2 * pawn.PLAYER_RADIUS,
    /// How large the beast in `slot` is, where 1 is its mesh as it was made.
    /// Whoever draws it asks here, so that it looks as large as `appendVolumes`
    /// makes it. A game with beasts needs both.
    sizeOf: ?*const fn (slot: u32) f32 = null,
    /// Whether the beasts are dead already. They look it, and one that gets up
    /// where it fell is put together again piece by piece.
    undead: bool = false,
    /// Adds what can be hit of a living beast.
    appendVolumes: ?*const fn (out: *[limits.MAX_HIT_CAPSULES]weapons.CapsuleTarget, count: *u32, beast: *const Stance, id: u32) void = null,
    /// Where `who` starts their life number `turn`. Null picks the safest of
    /// the map's spots, or of their team's.
    spotFor: ?*const fn (who: u32, turn: u32) teams.Spot = null,

    /// `slot` as in the health table.
    pub fn isBeast(self: *const Rules, slot: u32) bool {
        assert(self.beasts <= limits.MAX_HOGS);
        assert(slot <= limits.MAX_NET_PLAYERS);
        return slot < self.beasts;
    }

    /// Whether these two are on one side of a hunt.
    pub fn friends(self: *const Rules, one: u32, other: u32) bool {
        assert(one != other);
        return self.beasts > 0 and self.isBeast(one) == self.isBeast(other);
    }

    /// Whether these two cannot hurt each other. Unlike teammates they still
    /// do not walk through one another.
    pub fn spares(self: *const Rules, one: u32, other: u32) bool {
        return self.friends(one, other) and (self.isBeast(one) or !self.friendly_fire);
    }
};

/// What hit somebody, and where if it was a bullet.
pub const Blow = union(enum) { head: snapshot.WeaponKind, body: snapshot.WeaponKind, melee };

/// How somebody stands, as far as it decides where they can be hit.
pub const Stance = struct {
    position: math.Vec3,
    velocity: math.Vec3,
    yaw: f32,
    pitch: f32,

    pub fn of(player: *const pawn.Player) Stance {
        assert(player.position.isFinite());
        assert(std.math.isFinite(player.yaw));
        return .{ .position = player.position, .velocity = player.velocity, .yaw = player.yaw, .pitch = player.pitch };
    }
};
