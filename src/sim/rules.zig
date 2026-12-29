//! What a game decides about a fight. The sim asks here and never knows which
//! game it runs.
//!
//! The defaults are a match between people: shields, healing, and a return to
//! the safest spot. Everyone who takes part in one match needs the same rules,
//! so they are set once, before the first tick.

const limits = @import("../limits.zig");
const pawn = @import("../game/player.zig");
const teams = @import("teams.zig");
const weapons = @import("weapons.zig");

pub const Rules = struct {
    /// Whether any gun kills with one hit to the head, shield or not.
    head_kills: bool = false,
    /// What a hit to the body does at least, whatever the gun says.
    body_damage_min: u16 = 0,
    /// Whether anyone has grenades to throw.
    grenades: bool = true,
    /// Whether the host carries two guns and may change between them at any
    /// time. Otherwise the choice is made before the first shot of a life.
    host_has_two_guns: bool = false,
    /// Whether the host's rifle fires one round for each pull of the trigger,
    /// as fast as they can pull it, and not bursts.
    host_single_shots: bool = false,
    /// What a peer's swing takes from the host. Null is a whole shield, or
    /// everything once it is down, as between people.
    peer_melee_damage: ?u16 = null,
    /// Whether peers recover from wounds. The host always does.
    peers_heal: bool = true,
    /// Whether a peer's swing passes over other peers. Teams would do that
    /// too, but teammates also walk through one another.
    peers_spare_peers: bool = false,
    /// How close the middles of two peers may come. Two people touch at this
    /// distance, and a longer animal needs more.
    peer_touch_m: f32 = 2 * pawn.PLAYER_RADIUS,
    /// Where `who` starts their life number `turn`. Null picks the safest of
    /// the map's spots, or of their team's.
    spotFor: ?*const fn (who: u32, turn: u32) teams.Spot = null,
    /// Adds what can be hit of a living peer. Null is a person's body and head.
    appendVolumes: ?*const fn (out: *[limits.MAX_HIT_CAPSULES]weapons.CapsuleTarget, count: *u32, peer: *const pawn.Player, id: u32) void = null,
};
