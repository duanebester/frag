//! Hitscan weapon — Phase 7 Pass 7.3.
//!
//! Three hitscan weapons without spread: a rifle that fires three-round
//! bursts, a sniper with one strong shot and a pistol (`Spec`). Sim ticks at
//! 128 Hz; the cooldown is expressed in ticks so determinism
//! is preserved bit-for-bit across replays — wall-clock
//! comparisons would drift. Spread, recoil pattern, and ammo land in
//! a future pass; the public surface here is sized so adding them
//! doesn't move the existing fields (CLAUDE rule 9 — important
//! things near the top, fields fixed).
//!
//! What lives here:
//!   * `Weapon`              — per-player owned state (cooldown).
//!   * `update`              — per-tick driver: consumes `cmd.fire`,
//!                              gates on cooldown, runs hitscan, emits
//!                              decal + audio event.
//!   * `traceShot`           — single-shot helper, exposed for tests
//!                              and for a future "fire on the
//!                              previous server tick under lag-comp"
//!                              caller in Phase 8.
//!
//! What this module does *not* do (deferred to Pass 7.4+):
//!   * 3D rendering of decals / tracers / muzzle flashes — the FX
//!     render pass that consumes the decal ring and the per-snapshot
//!     `audio_events` ring lands next pass.
//!   * Spread / recoil pattern — would introduce per-shot RNG; the
//!     deterministic seeded RNG already exists in `core/rng.zig`,
//!     wiring it through `SimState` is straightforward but out of
//!     this pass's scope.
//!
//! Determinism
//! ------------------------------
//! `update` is a pure function of `(weapon, player, cmd, tick_index,
//! bvh)`. The cooldown is decremented by one tick per call;
//! `traceShot` walks the BVH which is itself deterministic. The
//! replay determinism harness drives sim with `zero_command` (no
//! fire), so `weapon.fire_cooldown_ticks` stays 0 and the decal /
//! audio rings stay empty across the whole 7680-tick replay.

const std = @import("std");
const assert = std.debug.assert;

const accel = @import("../core/bvh.zig");
const decal = @import("decal_ring.zig");
const hit_spark = @import("hit_spark_ring.zig");
const input_state = @import("../game/input_state.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const pawn = @import("../game/player.zig");
const rifle = @import("../geom/rifle.zig");
const snapshot = @import("../core/snapshot.zig");
const tracer = @import("tracer_ring.zig");
const vitals = @import("health.zig");

// =============================================================================
// Tunables
// =============================================================================

pub const BURST_ROUNDS: u32 = 3;
/// A burst groups three distinct hits in about 94 ms, followed by enough
/// recovery to put the first round of the fourth burst at 1.31 s.
pub const BURST_ROUND_INTERVAL_TICKS: u32 = 6;
pub const BURST_RECOVERY_TICKS: u32 = 44;

/// What sets one weapon apart from another. Both reload in the same time.
pub const Spec = struct {
    /// Rounds one pull of the trigger fires, the ticks between them, and the
    /// ticks after the last one.
    burst_rounds: u32,
    round_interval_ticks: u32,
    recovery_ticks: u32,
    magazine_rounds: u8,
    /// The round count turns red from here down.
    low_rounds: u8,
    body_damage: u16,
    /// Whether a headshot kills through a shield. Otherwise it is a body hit
    /// until the shield is down.
    pierces_shield: bool,
    sound_id: u8,
    tracer_radius_m: f32,
};

const RIFLE: Spec = .{
    .burst_rounds = BURST_ROUNDS,
    .round_interval_ticks = BURST_ROUND_INTERVAL_TICKS,
    .recovery_ticks = BURST_RECOVERY_TICKS,
    .magazine_rounds = MAGAZINE_ROUNDS,
    .low_rounds = 2 * BURST_ROUNDS,
    .body_damage = vitals.DAMAGE_PER_HIT,
    .pierces_shield = false,
    .sound_id = SOUND_ID_FIRE,
    .tracer_radius_m = TRACER_RADIUS_M,
};

/// Halo 2's rule: one shot to the head or two to the body. The bolt takes
/// 1.5 s, longer than the rifle's whole 1.31 s kill, so a sniper who only
/// hits the body loses to a rifle that aims well.
const SNIPER: Spec = .{
    .burst_rounds = 1,
    .round_interval_ticks = 0,
    .recovery_ticks = limits.SIM_HZ * 3 / 2,
    .magazine_rounds = 4,
    .low_rounds = 1,
    .body_damage = 80,
    .pierces_shield = true,
    .sound_id = SOUND_ID_SNIPER,
    .tracer_radius_m = 2 * TRACER_RADIUS_M,
};

/// A round hits harder than the rifle's, but they come half as fast and a
/// magazine is soon empty: something to fall back on.
const PISTOL: Spec = .{
    .burst_rounds = 1,
    .round_interval_ticks = 0,
    .recovery_ticks = 22,
    .magazine_rounds = 12,
    .low_rounds = 3,
    .body_damage = 24,
    .pierces_shield = false,
    .sound_id = SOUND_ID_PISTOL,
    .tracer_radius_m = TRACER_RADIUS_M,
};

/// The rifle for a game where it fires for as long as the trigger is held:
/// 768 rounds a minute, slower than within a burst and without the pause after.
const AUTOMATIC: Spec = automatic: {
    var spec = RIFLE;
    spec.burst_rounds = 1;
    spec.round_interval_ticks = 0;
    spec.recovery_ticks = 10;
    break :automatic spec;
};

comptime {
    // A body shot breaks a full shield and does not kill; the second does.
    assert(SNIPER.body_damage > vitals.SHIELD_HP);
    assert(SNIPER.body_damage < vitals.MAX_HP);
    assert(2 * SNIPER.body_damage >= vitals.MAX_HP);
    for ([_]Spec{ RIFLE, SNIPER, PISTOL }) |spec| {
        // Or the last burst of every magazine would be cut short.
        assert(spec.magazine_rounds % spec.burst_rounds == 0);
        assert(spec.magazine_rounds <= snapshot.PLAYER_ROUNDS_MAX);
        assert(spec.low_rounds < spec.magazine_rounds);
    }
}

pub fn specOf(kind: snapshot.WeaponKind) *const Spec {
    return switch (kind) {
        .rifle => &RIFLE,
        .sniper => &SNIPER,
        .pistol => &PISTOL,
    };
}

/// Maximum range of a hitscan ray, in metres. The arena diagonal is
/// `sqrt(64² + 64² + 8²) ≈ 90.9 m`; we round up to 128 m so a shot
/// from one corner across the diagonal still has headroom even after
/// a future map that doubles the footprint.
pub const HITSCAN_MAX_RANGE_M: f32 = 128.0;

/// Decal radius in metres, painted on the surface where the shot
/// lands. 10 cm gives a 20 cm × 20 cm bullet-hole quad — sized
/// for clear visibility at typical FPS engagement distances
/// (10–20 m), where the original 5 cm value rendered at ~1–2 px
/// and was easy to miss. Bumped from 0.05 m so the player can
/// trivially see where their shots are landing. Further bumps
/// past ~0.2 m start to look like spray paint rather than
/// individual bullet holes.
pub const DECAL_RADIUS_M: f32 = 0.10;

/// Decal color, packed `0xRRGGBBAA` sRGB. A near-black hole with
/// full alpha. Tunable; future weapons may emit colored decals.
pub const DECAL_COLOR_RGBA: u32 = 0x101010_FF;

/// Tracer streak half-thickness in metres (Pass 7.4). The FX shader
/// expands this in the billboard's V axis (perpendicular to both
/// the streak direction and the view direction). 2 cm gives a 4 cm
/// visible streak — thick enough to track with the eye for the
/// ~100 ms dwell (see `FX_TRACER_LIFETIME_TICKS`), thin enough to
/// still read as a bullet trail rather than a beam. Bumping past
/// 5 cm makes shots look like laser cannons.
pub const TRACER_RADIUS_M: f32 = 0.02;

/// Tracer color, packed `0xRRGGBBAA` sRGB (Pass 7.4). Bright
/// cyan-white reads as "hot bullet" against the box-map's neutral
/// palette without colliding with the HUD histogram's green/yellow/
/// red bands. Alpha 0xFF; render-side fade scales it down by age.
pub const TRACER_COLOR_RGBA: u32 = 0xCCEEFF_FF;

/// Hit-spark half-size as a *fraction of the struck region's rendered
/// radius* — so the flash scales with the bot it lands on instead of
/// being a fixed-size blob. The FX shader expands the radius into a
/// world-space camera-facing quad of side `2 * radius` (`gfx/fx.zig`
/// builds `centre ± axis * side` then runs it through `view_proj`),
/// so the quad already shrinks with distance through the projection.
/// Pinning the metric size to the region radius is the *missing half*:
/// the old single 0.12 m constant gave a headshot on the narrow head
/// the same blob as a body hit, so the mark tracked neither the
/// target's size nor — relative to the head — its distance. Deriving
/// it from the region radius makes the mark scale with both. 0.5 reads
/// as a punchy pop centred on the struck region without blanketing it
/// (a body hit still covers only ~half the torso width, honouring the
/// original "don't smear the whole body" intent).
pub const HIT_SPARK_RADIUS_FRACTION: f32 = 0.5;

/// Concrete spark half-sizes for the two hit regions, derived from the
/// pawn model radii so the rendered proxy (`geom/bot_proxy.zig`), the
/// hit volume (`lagcomp.appendPlayerHitboxes`), and this FX flash can
/// never drift apart (CLAUDE rule 10: one source of truth). Head:
/// `0.18 m × 0.5 = 0.09 m`; body: `0.4 m × 0.5 = 0.2 m`.
pub const HIT_SPARK_HEAD_RADIUS_M: f32 = pawn.HEAD_RADIUS_M * HIT_SPARK_RADIUS_FRACTION;
pub const HIT_SPARK_BODY_RADIUS_M: f32 = pawn.BODY_RADIUS_M * HIT_SPARK_RADIUS_FRACTION;

comptime {
    // CLAUDE rule 3 — split assertions, one invariant each.
    // Both radii must be positive (the FX producer asserts
    // `radius_metres > 0` on read; catch a bad pawn constant here).
    assert(HIT_SPARK_HEAD_RADIUS_M > 0);
    assert(HIT_SPARK_BODY_RADIUS_M > 0);
    // The head is the smaller target, so its spark must be smaller too
    // — else the proportional sizing has silently inverted.
    assert(HIT_SPARK_HEAD_RADIUS_M < HIT_SPARK_BODY_RADIUS_M);
}

/// Hit-spark colour for a *body* hit, packed `0xRRGGBBAA` sRGB. A
/// hot white-orange spark — clearly distinct from the cyan tracer
/// so "my bullet flew" and "my bullet landed" never blur together.
/// Render-side fade scales alpha by age.
pub const HIT_SPARK_BODY_COLOR_RGBA: u32 = 0xFFCC66_FF;

/// Hit-spark colour for a *headshot*, packed `0xRRGGBBAA` sRGB. A
/// hotter red-white so a landed headshot reads differently from a
/// body hit at a glance — doubling as the "yes, that headshot
/// connected" confirmation the cylinder hitbox now reliably awards.
pub const HIT_SPARK_HEAD_COLOR_RGBA: u32 = 0xFF4444_FF;

/// How far along the hit normal to nudge the spark off the body so
/// it sits proud of the opponent's mesh instead of z-fighting it.
/// 2 cm, same order as the decal depth bias; the spark is
/// camera-facing so this only needs to clear the surface, not look
/// like a floating sticker.
pub const HIT_SPARK_NORMAL_BIAS_M: f32 = 0.02;

/// Sound IDs. Pinned here (the source of truth) so the snapshot
/// writer, the sim's connect site, and the audio mixer's table in
/// `audio/sounds.zig` all agree on the mapping. `audio/sounds.zig`
/// indexes its `.rodata` PCM blobs by exactly these constants.
pub const SOUND_ID_FIRE: u8 = 1;
pub const SOUND_ID_IMPACT: u8 = 2;

/// Hit-feedback #2 (hitsound) — the local player's own enemy-hit
/// confirm, distinct from the generic positional `SOUND_ID_IMPACT`
/// wall-thunk so the shooter can tell "I hit a body" from "I hit a
/// wall" by ear. Body vs head differ in pitch (the head blob is the
/// body tick pitched up — the canonical "headshot pitched up" cue).
/// Emitted local-player-only from `tick.tickOnce`'s connect site via
/// `retargetHostHitConfirm`, never the peer path — so a bot hitting
/// the host can't raise the host's confirm.
pub const SOUND_ID_HIT_BODY: u8 = 3;
pub const SOUND_ID_HIT_HEAD: u8 = 4;
/// Replaces the hit confirm on the shot that kills.
pub const SOUND_ID_KILL: u8 = 5;
/// Played where the reloading player stands, so others can hear their chance.
pub const SOUND_ID_RELOAD: u8 = 13;
pub const SOUND_ID_SNIPER: u8 = 18;
pub const SOUND_ID_PISTOL: u8 = 22;
/// Any gun with a suppressor.
pub const SOUND_ID_SUPPRESSED: u8 = 23;

/// Voice priority for the gunshot, on the 0..255 scale used by
/// `AudioEvent.voice_priority`. The mixer (Phase 7.5) will evict
/// lower-priority voices first when `MAX_SOUND_VOICES` is exhausted.
/// 200 puts gunshots well above ambient (~50) and below death cries
/// (~250).
pub const FIRE_VOICE_PRIORITY: u8 = 200;
pub const IMPACT_VOICE_PRIORITY: u8 = 150;

/// Voice priority for the local-player hit confirm. Above the
/// gunshot (200) so a rapid-fire string never steals the confirm
/// out from under the player — it's the single most important audio
/// cue in a fight — and below the reserved death cue (~250).
pub const HIT_CONFIRM_VOICE_PRIORITY: u8 = 220;

// =============================================================================
// Weapon state
// =============================================================================

/// Per-player weapon state. Pass 7.3 carries only the fire-rate
/// cooldown; future passes add ammo, reload-progress, equipped-id.
/// `extern struct` for a stable wire layout in Phase 8 (the server
/// snapshots weapon state into the per-tick delta).
///
/// Sized to 16 B so it sits inline in `SimState` without bloating
/// the struct past its "few pointers + counters" budget. Pinned via
/// the `comptime` assertion below.
pub const Weapon = extern struct {
    /// Ticks remaining until the weapon can fire again. Decremented
    /// by 1 each tick (saturating at 0); set on each round.
    fire_cooldown_ticks: u32,

    /// Total shots fired since spawn. Used by tests + the eventual
    /// scoreboard; per-weapon stat. Wraps at 2^32 (we don't expect
    /// to live that long).
    shots_fired: u32,

    /// Bitfield of one-tick events:
    ///   bit 0 = `FIRED_THIS_TICK`  — the player pulled the trigger
    ///                                this tick AND the cooldown
    ///                                allowed it. Read by the
    ///                                snapshot writer to set
    ///                                `PLAYER_FLAG_FIRING`.
    ///   bit 1 = `HIT_THIS_TICK`    — the shot landed on geometry.
    ///
    /// Cleared at the start of every `update` call; only meaningful
    /// for the immediate post-update read.
    event_flags: u32,

    /// Rounds still owed by the current burst, even after trigger release.
    burst_remaining: u32 = 0,

    /// Grenades left this life, and ticks until the next throw. Kept by
    /// `systems/grenade.zig`; here so that a respawn refills them.
    grenades: u8 = GRENADES_CARRIED,
    throw_ticks: u8 = 0,
    /// Ticks for which a press of the throw button still counts.
    throw_queued: u8 = 0,

    /// Rounds in the magazine. Spare magazines never run out.
    rounds: u8 = MAGAZINE_ROUNDS,
    /// Counts down from `RELOAD_TICKS`. The new magazine is in, and the
    /// rifle fires again, once this is at `RELOAD_SETTLE_TICKS`.
    reload_ticks: u8 = 0,

    /// Set by `equip` and `trade`.
    kind: snapshot.WeaponKind = .rifle,
    /// Whether the rifle fires on and on instead of in bursts. The game's rules
    /// decide (`tick.readyWeapon`).
    automatic: bool = false,
    /// Rounds missing from each gun that is put away (`trade`). Counted this way
    /// round, a fresh weapon needs no word about the others.
    spent: [snapshot.WEAPON_KINDS]u8 = @splat(0),
    /// Whether the gun wears a suppressor. It changes who hears a shot and not
    /// what the shot does. Decided like `automatic`.
    suppressed: bool = false,
    /// Whether it muffles nothing any more, however much the player wants it to.
    /// Only a game that lets suppressors wear out sets this, between ticks.
    suppressor_worn: bool = false,
};

/// Twelve whole bursts, enough for two kills with some misses.
pub const MAGAZINE_ROUNDS: u8 = 36;
/// After a reload, a client trusts its own count for this long. The server
/// finishes the same reload up to a round trip later, and its older count
/// would empty the new magazine again.
pub const RELOAD_SETTLE_TICKS: u8 = 60;
/// 1.5 s without a shot, then the settling time.
const RELOAD_TICKS: u8 = limits.SIM_HZ * 3 / 2 + RELOAD_SETTLE_TICKS;

/// From one gun to the other: 0.25 s, until the new one is up.
const TRADE_TICKS: u32 = limits.SIM_HZ / 4;

pub const GRENADES_CARRIED: u8 = 2;
/// Between two throws: 0.75 s. The rifle is back up after 0.3 s.
pub const THROW_TICKS: u8 = limits.SIM_HZ * 3 / 4;
/// 0.375 s: longer than a swing keeps the hand busy.
pub const THROW_QUEUE_TICKS: u8 = limits.SIM_HZ * 3 / 8;
pub const THROW_NO_FIRE_TICKS: u8 = limits.SIM_HZ * 3 / 10;

comptime {
    assert(@sizeOf(Weapon) == 28);
    assert(THROW_NO_FIRE_TICKS < THROW_TICKS);
    assert(@alignOf(Weapon) == 4);
}

/// Bit values for `Weapon.event_flags`. Set by `update`, read by the
/// snapshot writer. CLAUDE rule 11 — positive invariants.
pub const EVENT_FIRED_THIS_TICK: u32 = 1 << 0;
pub const EVENT_HIT_THIS_TICK: u32 = 1 << 1;

// =============================================================================
// Init
// =============================================================================

/// Initialise a weapon at "ready to fire" (cooldown = 0). Out-pointer
/// per CLAUDE rule 13. Caller (`tick.simInitInPlace`) places the
/// `Weapon` inside `SimState` and never calls a constructor that
/// would put it on the stack.
pub fn initInPlace(self: *Weapon) void {
    self.fire_cooldown_ticks = 0;
    self.shots_fired = 0;
    self.event_flags = 0;
    self.burst_remaining = 0;
    self.grenades = GRENADES_CARRIED;
    self.throw_ticks = 0;
    self.throw_queued = 0;
    self.rounds = MAGAZINE_ROUNDS;
    self.reload_ticks = 0;
    self.kind = .rifle;
    self.automatic = false;
    self.suppressed = false;
    self.spent = @splat(0);
    self.suppressor_worn = false;
    assert(self.fire_cooldown_ticks == 0);
    assert(self.shots_fired == 0);
}

/// Take up the weapon a player's command asks for, loaded. Only before the
/// first shot of a life: a client that could switch at any time would skip
/// the sniper's bolt and every reload.
pub fn equip(self: *Weapon, wanted: snapshot.WeaponKind) void {
    if (self.kind == wanted or self.shots_fired > 0) return;
    self.kind = wanted;
    self.rounds = specOf(wanted).magazine_rounds;
    self.reload_ticks = 0;
    self.burst_remaining = 0;
    self.fire_cooldown_ticks = 0;
    assert(self.rounds > 0);
    assert(reloadAge(self) == null);
}

/// Change to another gun, which keeps the rounds it was put away with. A
/// reload that was going on is lost, and an empty gun starts one by itself.
pub fn trade(self: *Weapon, wanted: snapshot.WeaponKind) void {
    if (self.kind == wanted) return;
    assert(self.rounds <= specOf(self.kind).magazine_rounds);
    const spent = self.spent[@backingInt(wanted)];
    assert(spent <= specOf(wanted).magazine_rounds);
    self.spent[@backingInt(self.kind)] = specOf(self.kind).magazine_rounds - self.rounds;
    self.kind = wanted;
    self.rounds = specOf(wanted).magazine_rounds - spent;
    self.reload_ticks = 0;
    self.burst_remaining = 0;
    self.fire_cooldown_ticks = TRADE_TICKS;
    assert(reloadAge(self) == null);
}

// =============================================================================
// Hitscan
// =============================================================================

/// What kind of surface a `ShotHit` landed on. The miss case is a
/// distinct variant rather than `kind == null` because callers
/// (Pass 7.4's tracer + decal emitters, Pass 8.7.9's damage path)
/// branch on the variant; an optional would just add a layer of
/// `.?` at every read site.
pub const ShotHitKind = enum(u8) {
    /// The ray didn't land on any tested surface within `max_range`.
    /// `position` is the ray's terminal point; `normal` is the
    /// sentinel `+Z`; `tri_id` / `capsule_id` are `maxInt(u32)`.
    miss = 0,
    /// Static-level geometry (the BVH-tested mesh). `tri_id` is
    /// the triangle index inside the source mesh; `capsule_id` is
    /// `maxInt(u32)`.
    world = 1,
    /// One of the per-frame `CapsuleTarget`s. `capsule_id` is the
    /// caller-supplied identifier (typically a peer's connection
    /// slot or `PLAYER_ID_HOST`); `tri_id` is `maxInt(u32)`.
    capsule = 2,
};

/// Which body region of a player a `.capsule` hit landed on. Each
/// player is packed as two hit volumes (a wide body capsule and a
/// narrow head capsule — see `game/player.zig`'s two-cylinder model);
/// the trace echoes back which one the ray struck so the damage path
/// can apply regular damage or a shield-gated headshot.
///
/// Backed by `u8` so it tucks into `CapsuleTarget`'s existing
/// trailing pad without growing the struct. Only meaningful when the
/// owning `ShotHit.kind == .capsule`; `.body` is the inert default on
/// the world / miss paths (CLAUDE rule 21: every field always defined).
pub const HitRegion = enum(u8) {
    body = 0,
    head = 1,
};

/// Result of a single hitscan probe.
pub const ShotHit = struct {
    /// Whether the ray landed on any tested surface (world or
    /// capsule) within `HITSCAN_MAX_RANGE_M`. Equivalent to
    /// `kind != .miss`; kept as an explicit bool because most
    /// callers from Pass 7.3 already read it directly and the
    /// optimiser folds the two reads into the same compare.
    hit: bool,
    /// What was hit. `.miss` mirrors `hit == false`; `.world` and
    /// `.capsule` discriminate the two non-miss cases. Pass 8.7.8
    /// added this; Pass 7.3's callers ignore it (they only ever
    /// see `.world` / `.miss`).
    kind: ShotHitKind,
    /// World-space contact point. When `kind == .miss`, this is the
    /// ray's terminal point (origin + dir * max_range), kept finite
    /// so callers don't need a separate "miss" branch when emitting
    /// a tracer (Pass 7.4).
    position: math.Vec3,
    /// Surface normal at the contact. For `.world`, taken from the
    /// source mesh's per-vertex normal (the box-map's geom generator
    /// emits face-aligned normals, so reading `vertices[idx0].normal`
    /// is equivalent to a triangle-face normal — no averaging
    /// needed). For `.capsule`, the unit vector from the closest
    /// point on the capsule's axis segment to the hit position
    /// (radial outward). For `.miss`, `+Z` as a sentinel.
    normal: math.Vec3,
    /// Triangle id within the source mesh. Valid only when
    /// `kind == .world`; `maxInt(u32)` on `.miss` / `.capsule`.
    tri_id: u32,
    /// Caller-supplied identifier for the hit capsule. Valid only
    /// when `kind == .capsule`; `maxInt(u32)` on `.miss` / `.world`.
    /// Pass 8.7.9 uses this to attribute peer-vs-peer hits back to
    /// the target's connection slot.
    capsule_id: u32,
    /// Which body region the capsule hit landed on. Valid only when
    /// `kind == .capsule`; `.body` on `.miss` / `.world` (an inert
    /// default — the damage path only reads it on the capsule branch).
    /// Copied verbatim from the winning `CapsuleTarget.region`.
    region: HitRegion,
    /// Parametric distance along the ray, clamped to
    /// `HITSCAN_MAX_RANGE_M` on miss.
    distance: f32,
};

/// Sentinel for `tri_id` / `capsule_id` when the field doesn't
/// apply to the hit kind. Spelled out so the call-site "is this a
/// real id?" check reads as a positive equality rather than a
/// magic-number comparison (CLAUDE rule 11).
pub const HIT_ID_NONE: u32 = std.math.maxInt(u32);

/// Which solid a `CapsuleTarget` is hit-tested as. The drawn
/// body reaches the rims of two *capped cylinders* (see
/// `geom/bot_proxy.zig`), so production player hitboxes use
/// `.cylinder` — a capsule
/// inscribed in that cylinder would leave the rim uncovered and
/// drop edge-of-head shots (the "headshots don't always connect"
/// report). `.capsule` is kept as the default because the older
/// hitscan tests and the lag-comp fixtures were written against
/// capsule geometry; only `sim/systems/lagcomp.zig` builds the
/// real `.cylinder` volumes. Backed by `u8` so it tucks into the
/// struct's trailing pad without growing it.
pub const TargetShape = enum(u8) {
    capsule = 0,
    cylinder = 1,
};

/// A hit-volume target for `traceShotWithCapsules` — a vertical
/// player-sized solid (capsule or cylinder, per `shape`) plus a
/// stable identifier. Built by the caller per shot from the rewound
/// `PlayerHistory` slot (or the live pose), then thrown away.
///
/// Layout: 32 B (one cache line half). Caller stacks an array of
/// these up to `MAX_NET_PLAYERS = 32` entries (~1 KiB worst case)
/// without touching the heap.
pub const CapsuleTarget = struct {
    /// World-space volume centre. Same convention as
    /// `Player.position` — the midpoint along the central axis,
    /// *not* the feet.
    centre: math.Vec3,
    /// Total height in metres along +Z. For a `.cylinder` this is
    /// the full flat-capped extent `[centre.z ± h/2]`; for a
    /// `.capsule` it's the tip-to-tip extent and the central
    /// segment spans `[centre - (h/2 - r) * Z, centre + (h/2 - r) *
    /// Z]`, so the caller need not pre-compute segment endpoints.
    height: f32,
    /// Radius in metres (`PLAYER_RADIUS = 0.4` body / `0.18` head).
    radius: f32,
    /// Caller's identifier (Pass 8.7.9 uses the peer's connection-
    /// slot index, or `PLAYER_ID_HOST` when the host is a target).
    /// Echoed back through `ShotHit.capsule_id` on hit so the
    /// caller can attribute the damage. The two volumes of one
    /// player share the same `id` and differ only in `region`.
    id: u32,
    /// Which body region this volume represents — a wide `.body`
    /// capsule or the narrow `.head` capsule on top. Echoed back
    /// through `ShotHit.region` so the damage path picks the body
    /// TTK or the shield-gated headshot. Defaults to `.body` so a target
    /// built without a head volume (the common single-capsule test
    /// fixture) still reads as a body hit; production callers in
    /// `sim/tick.zig` set it explicitly for both volumes.
    region: HitRegion = .body,
    /// Which solid to hit-test this volume as. Defaults to
    /// `.capsule` so existing capsule-era tests and fixtures are
    /// unchanged; `sim/systems/lagcomp.zig` sets `.cylinder` for
    /// the production body + head volumes, which enclose
    /// everything drawn.
    shape: TargetShape = .capsule,
    /// Whether a near miss may bend onto it (`UpdateInputs.aim_help_rad`).
    draws_aim: bool = true,
};

comptime {
    // 16 (centre) + 4 (height) + 4 (radius) + 4 (id) + 1 (region)
    // + 1 (shape) + 1 (draws_aim) + 1 (pad to 16-align). Those bytes
    // land in the trailing pad the original layout already wasted,
    // so the size is unchanged. Pinned so a future field add lights
    // up here.
    assert(@sizeOf(CapsuleTarget) == 32);
    assert(@alignOf(CapsuleTarget) == 16);
}

/// Cast one hitscan ray from `origin` in `direction` against `bvh`,
/// return the closest contact within `HITSCAN_MAX_RANGE_M`. Pure
/// function — no side effects, suitable for use by Phase 8's
/// lag-comp rewind path which evaluates "would this shot have hit on
/// tick T?" without committing the shot.
///
/// World geometry only; for the capsule-aware variant used by the
/// lag-comp rewind, see `traceShotWithCapsules`. Both functions
/// populate the same `ShotHit` struct; `traceShot` always returns
/// `kind ∈ { .miss, .world }` and `capsule_id == HIT_ID_NONE`.
///
/// CLAUDE rule 20: primitive args, no `*self` — the BVH pointer is
/// the only struct in the signature, and it's `*const`.
pub fn traceShot(
    origin: math.Vec3,
    direction: math.Vec3,
    bvh: *const accel.Bvh,
) ShotHit {
    // Two assertions per CLAUDE rule 3.
    assert(std.math.isFinite(origin.x()));
    assert(std.math.isFinite(direction.x()));
    // Ray.init asserts `|direction|² ≈ 1` to within 1e-3.
    const ray = math.Ray.init(origin, direction);

    const ray_hit = accel.traceRay(bvh, ray, HITSCAN_MAX_RANGE_M);
    if (!ray_hit.hit) {
        // Miss. Terminal point along the ray, sentinel normal.
        return .{
            .hit = false,
            .kind = .miss,
            .position = ray.at(HITSCAN_MAX_RANGE_M),
            .normal = math.Vec3.z_axis,
            .tri_id = HIT_ID_NONE,
            .capsule_id = HIT_ID_NONE,
            .region = .body,
            .distance = HITSCAN_MAX_RANGE_M,
        };
    }

    assert(ray_hit.t > 0);
    assert(ray_hit.t <= HITSCAN_MAX_RANGE_M);
    assert(ray_hit.tri_id < bvh.tri_count);

    // Read the triangle's first vertex normal as the contact normal.
    // The box-map's geom generator emits face-shared normals, so the
    // three vertices of any one triangle agree to the bit. A future
    // smooth-normal mesh would want a barycentric blend here; we
    // assert the simple-case invariant positively (CLAUDE rule 11)
    // so a future mesh that breaks it lights up at the assertion.
    const idx0 = bvh.src_indices[ray_hit.tri_id * 3 + 0];
    assert(idx0 < bvh.src_vertices.len);
    const normal = bvh.src_vertices[idx0].normal;

    return .{
        .hit = true,
        .kind = .world,
        .position = ray.at(ray_hit.t),
        .normal = normal,
        .tri_id = ray_hit.tri_id,
        .capsule_id = HIT_ID_NONE,
        .region = .body,
        .distance = ray_hit.t,
    };
}

/// Capsule-aware hitscan: cast one ray against `bvh` *and* every
/// capsule in `capsules`, return the closest contact within
/// `HITSCAN_MAX_RANGE_M`. Pure function — no side effects.
///
/// Resolution policy on a tie distance: world geometry wins over
/// capsules (static geometry stops bullets); among capsules tied at
/// the same `t`, the *earlier* slice index wins. This is
/// deterministic across runs because the slice order is fixed by
/// the caller (Pass 8.7.9 builds it in connection-slot ascending
/// order). CLAUDE rule 11: prefer-world-on-tie reads as a positive
/// invariant; the `t < best_t` strict-less comparison enforces it.
///
/// Determinism: identical inputs produce a
/// bit-identical `ShotHit`. The only float ops are those inside
/// `accel.traceRay` and `math.rayIntersectCapsule`, both
/// libm-free.
///
/// CLAUDE rule 20: primitive args + two slices, no `*self`.
/// CLAUDE rule 5: 44 lines.
pub fn traceShotWithCapsules(
    origin: math.Vec3,
    direction: math.Vec3,
    bvh: *const accel.Bvh,
    capsules: []const CapsuleTarget,
) ShotHit {
    assert(std.math.isFinite(origin.x()));
    assert(std.math.isFinite(direction.x()));
    assert(capsules.len <= limits.MAX_HIT_CAPSULES);

    // Start with the world-only result; this gives us the "world
    // wins ties" property automatically because we only replace
    // the result if a capsule's `t` is *strictly* less than the
    // current best `distance`.
    var best: ShotHit = traceShot(origin, direction, bvh);

    // No targets, or the world miss was already at max range and
    // we couldn't improve it from the start. CLAUDE rule 11:
    // positive form ("there are capsules to test").
    if (capsules.len == 0) return best;

    const ray = math.Ray.init(origin, direction);
    var capsule_index: u32 = 0;
    while (capsule_index < capsules.len) : (capsule_index += 1) {
        const target = &capsules[capsule_index];
        // `intersectTarget` dispatches on `target.shape` and returns
        // the entry distance + surface normal, or null on miss. We
        // pass `best.distance` as the leaf's `max_t` so it can
        // reject anything farther than the current winner up front.
        const maybe = intersectTarget(ray, target, best.distance);
        if (maybe) |th| {
            // The leaf already clamped to `max_t = best.distance`, so
            // a hit here is strictly an improvement — except the
            // boundary case `t == best.distance`, which we skip to
            // honour the "world wins ties / earlier target wins
            // ties" rule. CLAUDE rule 11: strict-less is the
            // positive form of that invariant.
            if (th.t < best.distance) {
                best = .{
                    .hit = true,
                    .kind = .capsule,
                    .position = ray.at(th.t),
                    .normal = th.normal,
                    .tri_id = HIT_ID_NONE,
                    .capsule_id = target.id,
                    .region = target.region,
                    .distance = th.t,
                };
            }
        }
    }
    return best;
}

/// A helped shot goes this far into its target, as a share of it. Right at the
/// surface, rounding would let some of them slip past.
const HELP_INTO: f32 = 0.2;

/// The smallest turn from `direction` that hits a target, or null if that is
/// more than `inputs.aim_help_rad` or something else is in the way.
fn helpAim(origin: math.Vec3, direction: math.Vec3, inputs: *const UpdateInputs) ?math.Vec3 {
    assert(inputs.aim_help_rad > 0);
    assert(inputs.aim_help_rad < 0.1);
    var best: ?math.Vec3 = null;
    // Between unit vectors this close, the distance is the angle.
    var least = inputs.aim_help_rad;
    for (inputs.capsules) |*target| {
        if (!target.draws_aim) continue;
        const along = target.centre.sub(origin).dot(direction);
        if (along <= 0) continue;
        // The point of the target that is nearest to where the shot passes.
        const past = origin.add(direction.scale(along)).sub(target.centre);
        const aside = @sqrt(past.x() * past.x() + past.y() * past.y());
        const radius = target.radius * (1 - HELP_INTO);
        const inward = if (aside > radius) radius / aside else 1;
        const half = target.height * 0.5 * (1 - HELP_INTO);
        const nearest = target.centre.add(math.Vec3.init(past.x() * inward, past.y() * inward, std.math.clamp(past.z(), -half, half)));
        const way = nearest.sub(origin).normalize();
        const turn = way.sub(direction).length();
        if (turn >= least) continue;
        // Nothing else may be in the way, least of all a friend.
        if (traceShotWithCapsules(origin, way, inputs.bvh, inputs.capsules).capsule_id != target.id) continue;
        least = turn;
        best = way;
    }
    return best;
}

/// Entry distance + surface normal for one resolved target hit.
/// Returned by `intersectTarget`; consumed only inside
/// `traceShotWithCapsules`. Two fields so the parent doesn't have
/// to re-derive the normal (which needs the shape-specific segment
/// / cylinder geometry the leaf already computed).
const TargetHit = struct {
    t: f32,
    normal: math.Vec3,
};

/// Intersect `ray` against one `target`, dispatching on its
/// `shape`. Returns the entry distance (clamped to `max_t`) and the
/// outward surface normal at the hit, or `null` on miss. Pure leaf
/// (CLAUDE rule 20: primitive-ish args, no `*self`); the per-target
/// shape `if` lives down here so the parent loop stays flat
/// (CLAUDE rule 6: push fors down, the dispatch with them).
fn intersectTarget(
    ray: math.Ray,
    target: *const CapsuleTarget,
    max_t: f32,
) ?TargetHit {
    assert(target.height > 0);
    assert(target.radius > 0);

    switch (target.shape) {
        .capsule => {
            // Vertical capsule — v1 has no body-tilt. Segment
            // endpoints sit at `centre ± (h/2 - r)` along +Z.
            const half_seg = (target.height * 0.5) - target.radius;
            assert(half_seg >= 0);
            const seg_a = math.Vec3.init(
                target.centre.x(),
                target.centre.y(),
                target.centre.z() - half_seg,
            );
            const seg_b = math.Vec3.init(
                target.centre.x(),
                target.centre.y(),
                target.centre.z() + half_seg,
            );
            const t = math.rayIntersectCapsule(
                ray,
                seg_a,
                seg_b,
                target.radius,
                max_t,
            ) orelse return null;
            return .{ .t = t, .normal = capsuleHitNormal(ray.at(t), seg_a, seg_b) };
        },
        .cylinder => {
            // Flat-capped cylinder matching the rendered proxy. The
            // full extent is `[centre.z ± h/2]`, so the half-height
            // is simply `h/2` (no radius subtraction — a cylinder
            // has no hemisphere caps).
            const half_height = target.height * 0.5;
            const t = math.rayIntersectVerticalCylinder(
                ray,
                target.centre,
                half_height,
                target.radius,
                max_t,
            ) orelse return null;
            return .{
                .t = t,
                .normal = cylinderHitNormal(ray.at(t), target.centre, half_height, target.radius),
            };
        },
    }
}

/// Surface normal at a capsule hit point: the unit vector pointing
/// from the closest point on the segment `[a, b]` to the hit
/// position. Works uniformly for cylinder body and hemisphere
/// regions — in both cases the closest segment point is the
/// "centre" of the local circular cross-section.
///
/// Inlined helper (not exposed) because the only caller is
/// `traceShotWithCapsules` and the body is six lines of arithmetic.
/// CLAUDE rule 20: primitive args.
fn capsuleHitNormal(hit: math.Vec3, a: math.Vec3, b: math.Vec3) math.Vec3 {
    // Project `hit - a` onto the axis to find the closest segment
    // point, clamped to [0, 1] in axial parameter.
    const n = b.sub(a);
    const m = hit.sub(a);
    const denom = n.dot(n);
    var s: f32 = 0;
    if (denom > 1.0e-12) {
        s = std.math.clamp(m.dot(n) / denom, 0.0, 1.0);
    }
    const closest = a.add(n.scale(s));
    const radial = hit.sub(closest);
    const len_sq = radial.dot(radial);
    // Defensive normalise. If the hit landed exactly on the axis
    // (degenerate case — should be impossible for a non-zero
    // radius, but worth a guard), fall back to +Z so the returned
    // normal is always finite. CLAUDE rule 21 (no NaN bleed).
    if (len_sq <= 1.0e-12) return math.Vec3.z_axis;
    return radial.scale(1.0 / std.math.sqrt(len_sq));
}

/// Surface normal at a vertical-cylinder hit point. A flat cap hit
/// (z at either end plane) returns the axial normal `±Z`; a side
/// wall hit returns the radial outward `(x, y)` unit vector. The
/// cap test compares the hit's `z` against the end planes with a
/// small tolerance because the intersection lands exactly on the
/// plane in exact arithmetic, but f32 rounding can leave it a few
/// ulps inside.
///
/// For player hits this normal is currently informational only
/// (the damage path ignores it; capsule/cylinder hits emit no
/// world decal), but we compute it correctly so a future oriented
/// hit effect can rely on it. CLAUDE rule 20: primitive args.
fn cylinderHitNormal(
    hit: math.Vec3,
    centre: math.Vec3,
    half_height: f32,
    radius: f32,
) math.Vec3 {
    assert(half_height > 0);
    assert(radius > 0);
    const dz = hit.z() - centre.z();
    // Cap tolerance: scaled to the cylinder so it works for the
    // 0.18 m head and the 0.72 m half-height body alike.
    const cap_eps = half_height * 1.0e-3;
    if (dz >= half_height - cap_eps) return math.Vec3.z_axis;
    if (dz <= -half_height + cap_eps) return math.Vec3.init(0, 0, -1);
    // Side wall — radial outward in the xy plane.
    const rx = hit.x() - centre.x();
    const ry = hit.y() - centre.y();
    const len_sq = rx * rx + ry * ry;
    // Degenerate fallback (hit on the axis): impossible for a
    // non-zero radius side hit, but keep the normal finite.
    // CLAUDE rule 21 (no NaN bleed).
    if (len_sq <= 1.0e-12) return math.Vec3.z_axis;
    const inv_len = 1.0 / std.math.sqrt(len_sq);
    return math.Vec3.init(rx * inv_len, ry * inv_len, 0);
}

/// World-space gun-muzzle position for the visual tracer origin.
/// Offsets the eye forward/right/down so the streak isn't collinear
/// with the view direction (which would make it invisible — see
/// `tryFireShot`). `dir` is the full look direction (yaw + pitch), so
/// the forward offset tracks aim; the right axis is the horizontal
/// `(sin yaw, -cos yaw, 0)` (matching `player.zig`'s movement basis)
/// and "down" is the view's own, so it tilts with pitch. Pure function
/// of primitives (CLAUDE rule 20); deterministic.
pub fn muzzlePosition(yaw: f32, eye: math.Vec3, dir: math.Vec3) math.Vec3 {
    assert(std.math.isFinite(yaw));
    assert(std.math.isFinite(eye.x()));
    const sin_y = std.math.sin(yaw);
    const cos_y = std.math.cos(yaw);
    const right = math.Vec3.init(sin_y, -cos_y, 0);
    const muzzle = eye
        .add(dir.scale(rifle.MUZZLE_FORWARD_M))
        .add(right.scale(rifle.MUZZLE_RIGHT_M))
        .sub(right.cross(dir).scale(rifle.MUZZLE_DOWN_M));
    assert(std.math.isFinite(muzzle.x()));
    assert(std.math.isFinite(muzzle.z()));
    return muzzle;
}

// =============================================================================
// Per-tick update
// =============================================================================

/// Inputs to `update`. Bundling them in a struct keeps the per-tick
/// call site readable (`tick.tickOnce` already passes 5+ args
/// through `player.update`); CLAUDE rule 9 — named arguments via
/// options struct when arguments could be mixed up.
pub const UpdateInputs = struct {
    /// Player whose eye + look direction sources the ray.
    player: *const pawn.Player,
    /// Per-frame command. Only `cmd.fire` is read here; the rest is
    /// the player's domain.
    cmd: *const input_state.FrameCommand,
    /// Static-level BVH. Pass-through to `traceShot`.
    bvh: *const accel.Bvh,
    /// Sim's current tick index. Stamped onto every emitted decal,
    /// tracer, and audio event so the FX pass (7.4) and audio
    /// mixer (7.5) can time-fade them deterministically.
    tick_index: u64,
    /// Pass 8.7.9 — capsule targets for lag-comp rewind. Empty for
    /// the local player (no rewind needed: the local view IS the
    /// current state) and for peer fires whose `view_tick == 0`;
    /// populated by sim's `applyOnePeerInput` with the rewound
    /// `PlayerHistory` slot's poses, the firer's own row excluded.
    /// When empty, hitscan routes through world-only `traceShot`
    /// (bit-identical to Pass 7.3 — the determinism replay gate);
    /// when non-empty, through `traceShotWithCapsules`. Caller
    /// owns the storage; backing array is per-call and may be
    /// stack-resident.
    capsules: []const CapsuleTarget = &.{},
    /// How far a shot that misses every target may turn to reach one, in
    /// radians. 0 is no help, as everywhere but on a phone.
    aim_help_rad: f32 = 0,
};

/// Per-tick rings the weapon may push onto. Bundled per CLAUDE
/// rule 9 so adding a future ring (e.g. ejected casings) is a
/// one-field struct change rather than a positional-arg
/// re-shuffle at every call site.
pub const UpdateRings = struct {
    decals: *decal.DecalRing,
    tracers: *tracer.TracerRing,
    /// Optional opponent hit-spark ring. Only the *local* player's
    /// fire supplies it (`tick.tickOnce`); the peer/bot fire path
    /// leaves it null so a bot shooting the host never parks a
    /// flash in front of the host camera. Null → no spark pushed,
    /// which keeps every headless caller (replay, soak, tests)
    /// byte-identical. CLAUDE rule 11: present-means-emit.
    hit_sparks: ?*hit_spark.HitSparkRing = null,
};

/// Outputs from `update`. The caller (`tick.tickOnce`) inspects
/// these to push events into the SPSC audio ring
/// (`audio/event_ring.zig`). The decal and tracer are already in
/// their respective rings by the time `update` returns; only the
/// audio events round-trip through this struct because the ring
/// pointer doesn't belong in the per-update inputs.
pub const UpdateOutputs = struct {
    /// Number of audio events written into `audio_events_out` this
    /// tick. ≤ 2 (one fire + one impact).
    audio_event_count: u32,
    /// Audio events, oldest first. Caller copies the slice
    /// `[0..audio_event_count]` into the SPSC audio event ring
    /// drained by the CoreAudio mixer.
    audio_events_out: [2]snapshot.AudioEvent,
    /// Pass 8.7.9 — kind of hit produced by *this tick's* shot,
    /// or `.miss` if no shot fired. Sim reads this in
    /// `applyOnePeerInput` to bump `lagcomp.capsule_hits_total`
    /// when a peer's rewound hitscan landed on another peer.
    /// Defaults to `.miss` on the no-fire path so the field is
    /// always defined when the caller reads it (CLAUDE rule 21).
    last_shot_kind: ShotHitKind,
    /// Pass 8.7.9 — stable identifier of the capsule that was
    /// hit (the firer's `CapsuleTarget.id`, which sim sets to the
    /// target's connection-slot index / `PLAYER_ID_HOST`).
    /// Valid iff `last_shot_kind == .capsule`; `HIT_ID_NONE` otherwise.
    /// Pass 8.7.10+ will turn this into damage application.
    last_shot_capsule_id: u32,
    /// Which body region this tick's capsule hit landed on. Valid iff
    /// `last_shot_kind == .capsule`; `.body` otherwise. Sim's
    /// `applyDamageFromCapsuleHit` reads it to choose the body TTK
    /// (`DAMAGE_PER_HIT`) or the shield-gated headshot (`headshotDamage`).
    last_shot_region: HitRegion,
    /// Distance along the shot ray to this tick's contact. Valid iff
    /// `last_shot_kind != .miss`; 0 otherwise. Sim's hit log carries
    /// it so a checker can rebuild the contact point from the firer's
    /// eye and look direction, unless `aim_help_rad` bent the shot.
    last_shot_distance_m: f32,
};

/// Per-tick weapon driver. Wires `cmd.fire` to the cooldown gate;
/// runs hitscan on a successful pull; emits decal + audio events.
///
/// Order of operations (load-bearing):
///   1. Decrement cooldown (saturating at 0).
///   2. Clear last tick's `event_flags`.
///   3. If ready, fire a pending burst round or start a held-trigger burst.
///   4. On a hit, push a decal onto `decal_ring`.
///   5. Emit a fire audio event always (so the player hears their
///      own shots even on a miss); emit an impact audio event only
///      on hit. Both events are stamped with `tick_index` so the
///      mixer can prioritise by recency.
///
/// The cooldown is decremented *before* the gate so a fresh weapon
/// (cooldown = 0) can fire on its very first tick. CLAUDE rule 5
/// (70-line limit): the body is at the limit; the per-shot work is
/// delegated to `tryFireShot`.
pub fn update(
    weapon: *Weapon,
    inputs: UpdateInputs,
    rings: UpdateRings,
    out: *UpdateOutputs,
) void {
    const fires = willFire(weapon, inputs.cmd.fire);
    // 1. Cooldown decrement (saturating). The branch keeps `0 - 1`
    // from wrapping to `maxInt(u32)` and turning the gate inside-out.
    if (weapon.fire_cooldown_ticks > 0) weapon.fire_cooldown_ticks -= 1;

    // 2. Clear event flags from the previous tick. The snapshot
    // writer reads `event_flags` *after* this update returns, so
    // the bits must reflect this tick only.
    weapon.event_flags = 0;
    out.audio_event_count = 0;
    // Pass 8.7.9 — default the shot-result fields to "no shot
    // happened this tick". The fire path overwrites them when a
    // shot actually resolves; the no-fire path leaves them as the
    // explicit miss sentinels. CLAUDE rule 21: every code path
    // through `update` populates every field of `out`.
    out.last_shot_kind = .miss;
    out.last_shot_capsule_id = HIT_ID_NONE;
    out.last_shot_region = .body;
    out.last_shot_distance_m = 0;

    if (!fires) return stepReload(weapon, inputs, out);
    if (weapon.burst_remaining == 0) weapon.burst_remaining = firingSpec(weapon).burst_rounds;
    // `willFire` refuses an empty magazine, so neither count can wrap.
    assert(weapon.burst_remaining > 0);
    assert(weapon.rounds > 0);
    weapon.burst_remaining -= 1;
    weapon.rounds -= 1;
    // A swing can cut a burst short, so a magazine need not end on a whole one.
    if (weapon.rounds == 0) weapon.burst_remaining = 0;

    tryFireShot(weapon, inputs, rings, out);
}

/// How the gun fires, which for the rifle depends on the game.
fn firingSpec(weapon: *const Weapon) *const Spec {
    const spec = if (weapon.kind == .rifle and weapon.automatic) &AUTOMATIC else specOf(weapon.kind);
    assert(spec.burst_rounds > 0);
    assert(spec.magazine_rounds == specOf(weapon.kind).magazine_rounds);
    return spec;
}

/// Share the pre-decrement fire gate with the sim's hitbox builders.
pub fn willFire(weapon: *const Weapon, trigger: f32) bool {
    const spec = firingSpec(weapon);
    assert(weapon.burst_remaining < spec.burst_rounds);
    // After a shot, or after changing guns.
    assert(weapon.fire_cooldown_ticks <= @max(spec.recovery_ticks, TRADE_TICKS));
    if (weapon.rounds == 0 or reloadAge(weapon) != null) return false;
    return weapon.fire_cooldown_ticks <= 1 and (weapon.burst_remaining > 0 or trigger > 0.5);
}

/// Ticks since the running reload began, or null while the rifle is loaded.
pub fn reloadAge(weapon: *const Weapon) ?u8 {
    assert(weapon.rounds <= specOf(weapon.kind).magazine_rounds);
    assert(weapon.reload_ticks <= RELOAD_TICKS);
    if (weapon.reload_ticks <= RELOAD_SETTLE_TICKS) return null;
    return RELOAD_TICKS - weapon.reload_ticks;
}

/// Whether the hand that throws is still off the rifle.
pub fn throwBlocksFire(weapon: *const Weapon) bool {
    const age = throwAge(weapon) orelse return false;
    assert(age <= THROW_TICKS);
    return age < THROW_NO_FIRE_TICKS;
}

/// Take over the server's count of rounds. The client predicts its own
/// shots and reloads, so the server's older count waits until both are over.
/// Nearly every round trip is shorter than the pause after a burst.
pub fn adoptRounds(weapon: *Weapon, player: *const snapshot.PlayerSnapshot) void {
    const full = specOf(weapon.kind).magazine_rounds;
    assert(weapon.rounds <= full);
    if (player.health == 0) {
        // The next life starts loaded.
        weapon.rounds = full;
        weapon.reload_ticks = 0;
        return;
    }
    if (weapon.reload_ticks > 0 or weapon.fire_cooldown_ticks > 0) return;
    // The server has not heard of a change to the other gun yet, and these
    // are the rounds in that one.
    if (snapshot.unpackWeapon(player.flags) != weapon.kind) return;
    // The packet decides this number, so it is bounded and not asserted.
    weapon.rounds = @min(snapshot.unpackRounds(player.flags), full);
    assert(weapon.rounds <= full);
}

// =============================================================================
// Internals
// =============================================================================

/// Run on every tick without a shot: finish, cancel or start a reload. An
/// empty rifle reloads by itself. A swing or a throw cancels, because both
/// need the hand that holds the magazine.
fn stepReload(weapon: *Weapon, inputs: UpdateInputs, out: *UpdateOutputs) void {
    assert(out.audio_event_count == 0);
    const full = specOf(weapon.kind).magazine_rounds;
    const hand_busy = pawn.swingBlocksFire(inputs.player) or throwBlocksFire(weapon);
    if (reloadAge(weapon) != null) {
        weapon.reload_ticks = if (hand_busy) 0 else weapon.reload_ticks - 1;
        if (weapon.reload_ticks != RELOAD_SETTLE_TICKS) return;
        weapon.rounds = full;
        return emitReloadClick(inputs, out);
    }
    weapon.reload_ticks -|= 1;
    const wanted = weapon.rounds == 0 or (inputs.cmd.handling.reload and weapon.rounds < full);
    if (!wanted or hand_busy or weapon.burst_remaining > 0) return;
    weapon.reload_ticks = RELOAD_TICKS;
    emitReloadClick(inputs, out);
    assert(reloadAge(weapon) == 0);
}

/// Heard as the old magazine comes out and again as the new one goes in.
fn emitReloadClick(inputs: UpdateInputs, out: *UpdateOutputs) void {
    assert(out.audio_event_count == 0);
    out.audio_events_out[0] = makeAudioEvent(SOUND_ID_RELOAD, IMPACT_VOICE_PRIORITY, inputs.player.position, inputs.tick_index);
    out.audio_event_count = 1;
    assert(out.last_shot_kind == .miss);
}

/// Inner shot-firing helper, split per CLAUDE rule 5 so `update`
/// stays readable. Mutates `weapon` (cooldown + event_flags +
/// shots_fired), pushes onto the decal + tracer rings, and
/// writes audio events into `out`.
pub fn tryFireShot(
    weapon: *Weapon,
    inputs: UpdateInputs,
    rings: UpdateRings,
    out: *UpdateOutputs,
) void {
    assert(weapon.fire_cooldown_ticks == 0);
    assert(out.audio_event_count == 0);

    const spec = firingSpec(weapon);
    weapon.fire_cooldown_ticks = if (weapon.burst_remaining == 0) spec.recovery_ticks else spec.round_interval_ticks;
    weapon.shots_fired += 1;
    weapon.event_flags |= EVENT_FIRED_THIS_TICK;

    // Hitscan from the player's eye in the look direction.
    // Pass 8.7.9 — the capsule-aware path runs only when the
    // caller supplied capsule targets (peer fires with a valid
    // rewind). The world-only path is preserved bit-for-bit when
    // `capsules.len == 0`, which is the local-player path and
    // every Pass 7.3-era call site — critical for the Phase 4
    // Pass 3 determinism replay gate.
    const eye = pawn.eyePosition(inputs.player);
    var dir = pawn.lookDirection(inputs.player);
    var shot = if (inputs.capsules.len == 0)
        traceShot(eye, dir, inputs.bvh)
    else
        traceShotWithCapsules(eye, dir, inputs.bvh, inputs.capsules);
    // From here on `dir` is where the shot really goes, tracer and all.
    if (shot.kind != .capsule and inputs.aim_help_rad > 0) {
        if (helpAim(eye, dir, &inputs)) |helped| {
            dir = helped;
            shot = traceShotWithCapsules(eye, dir, inputs.bvh, inputs.capsules);
            assert(shot.kind == .capsule);
        }
    }

    // Pass 8.7.9 — surface the hit outcome to the caller so sim
    // can bump `lagcomp.capsule_hits_total` and (future) apply
    // damage. The fields are wire-format-stable enums + u32, so
    // an early-return after the fire gate has already populated
    // them positively above.
    out.last_shot_kind = shot.kind;
    out.last_shot_capsule_id = shot.capsule_id;
    out.last_shot_region = shot.region;
    out.last_shot_distance_m = shot.distance;

    // Emission stages. Each is split into a pure-ish leaf (CLAUDE
    // rule 5 / rule 20) so this function stays the fire control-flow:
    // a tracer for every shot, an impact FX (decal or spark) on a
    // hit, and the fire/impact audio pair. The `& 0xFFFF_FFFF`
    // narrows the tick index to the `u32` the FX rings stamp.
    const tick_u32: u32 = @intCast(inputs.tick_index & 0xFFFF_FFFF);
    // Sparks are attached for the local player's rifle only.
    const from_viewer = rings.hit_sparks != null;
    emitShotTracer(rings.tracers, inputs.player.yaw, eye, dir, shot, .{ .tick = tick_u32, .from_viewer = from_viewer, .radius_m = spec.tracer_radius_m });
    emitShotImpactFx(weapon, rings, shot, tick_u32);
    emitShotAudio(out, if (weapon.suppressed) SOUND_ID_SUPPRESSED else spec.sound_id, eye, shot, inputs.tick_index);
}

/// Push the shot's tracer streak from the visual gun muzzle to the
/// contact point. Every shot — hit or miss — emits exactly one: the
/// streak ends at the BVH contact on a hit, or at the ray's
/// max-range terminus on a miss, and `shot.position` is finite in
/// both cases (CLAUDE rule 21: no NaN/inf bleeds into render). The
/// streak originates at the muzzle, NOT the eye — an eye-collinear
/// tracer collapses to a point at screen centre. Gameplay is
/// unaffected: only the rendered start moves; `shot.position` (the
/// hit) is the same. See `muzzlePosition` and the `MUZZLE_*_M`
/// constants in `geom/rifle.zig`. CLAUDE rule 20: primitive args, the ring is the only
/// pointer.
fn emitShotTracer(
    tracers: *tracer.TracerRing,
    yaw: f32,
    eye: math.Vec3,
    dir: math.Vec3,
    shot: ShotHit,
    options: struct { tick: u32, from_viewer: bool, radius_m: f32 },
) void {
    assert(std.math.isFinite(shot.position.x()));
    assert(std.math.isFinite(yaw));
    const muzzle = muzzlePosition(yaw, eye, dir);
    tracer.push(tracers, .{
        .origin = muzzle,
        .end = shot.position,
        .color = TRACER_COLOR_RGBA,
        .radius_metres = options.radius_m,
        .tick_spawned = options.tick,
        .from_viewer = @intFromBool(options.from_viewer),
    });
}

/// Resolve a shot's impact FX. A miss emits nothing. On a hit we
/// flag `EVENT_HIT_THIS_TICK` and then either stamp a world decal
/// (`.world`) or push an opponent hit spark (`.capsule`).
///
/// Why the two kinds diverge: a world decal lives in world-space and
/// does not track a moving capsule, so a hole stamped at a capsule
/// hit point hangs in mid-air the instant the target steps forward
/// (the original "bullet holes against my HUD" bug — and worse when
/// the kill point is ~0.5 m off the host's eye). A `.capsule` hit
/// instead uses a short-lived camera-facing spark that is gone before
/// the target drifts, pushed only when a ring is attached (the
/// local-player fire path). `EVENT_HIT_THIS_TICK` is set on both
/// kinds so the "this shot connected" signal stays accurate for any
/// future HUD hit-marker. CLAUDE rule 11: positive form on the hit,
/// explicit `else` on the kind (CLAUDE rule 6).
fn emitShotImpactFx(
    weapon: *Weapon,
    rings: UpdateRings,
    shot: ShotHit,
    tick_u32: u32,
) void {
    assert(shot.hit == (shot.kind != .miss));
    if (shot.hit) assert(std.math.isFinite(shot.position.x()));

    if (shot.hit) {
        weapon.event_flags |= EVENT_HIT_THIS_TICK;
        if (shot.kind == .world) {
            decal.push(rings.decals, .{
                .position = shot.position,
                .normal = shot.normal,
                .color = DECAL_COLOR_RGBA,
                .radius_metres = DECAL_RADIUS_M,
                .tick_spawned = tick_u32,
            });
        } else {
            assert(shot.kind == .capsule);
            if (rings.hit_sparks) |sparks| {
                pushHitSpark(sparks, shot, tick_u32);
            }
        }
    }
}

/// Emit the shot's audio events into `out`: a fire event at the eye
/// position always (the listener is co-located with the eye, so this
/// is effectively at-ear), plus an impact event at the contact point
/// on a hit (a positional cue for the mixer). Both are stamped with
/// `tick_index & 0xFFFFFFFF` because `AudioEvent.tick_emitted` is
/// `u32` — at 128 Hz that is ~388 days of monotonic ticks before
/// wrap, way past v1's session length. CLAUDE rule 11: positive form
/// on the hit for the second event.
fn emitShotAudio(
    out: *UpdateOutputs,
    fire_sound_id: u8,
    eye: math.Vec3,
    shot: ShotHit,
    tick_index: u64,
) void {
    out.audio_events_out[0] = makeAudioEvent(
        fire_sound_id,
        FIRE_VOICE_PRIORITY,
        eye,
        tick_index,
    );
    out.audio_event_count = 1;
    if (shot.hit) {
        out.audio_events_out[1] = makeAudioEvent(
            SOUND_ID_IMPACT,
            IMPACT_VOICE_PRIORITY,
            shot.position,
            tick_index,
        );
        out.audio_event_count = 2;
    }
    assert(out.audio_event_count >= 1);
    assert(out.audio_event_count <= limits.MAX_AUDIO_EVENTS_PER_TICK);
}

/// Push one opponent hit spark from a resolved `.capsule` shot.
/// Colour is chosen by hit region so a headshot flashes hotter than
/// a body hit — doubling as the "that headshot connected"
/// confirmation. The spark sits at the impact point, nudged
/// `HIT_SPARK_NORMAL_BIAS_M` along the hit normal so it clears the
/// opponent's mesh rather than z-fighting it. CLAUDE rule 20:
/// primitive-ish args (`shot` is a value, `sparks` the only
/// pointer).
fn pushHitSpark(sparks: *hit_spark.HitSparkRing, shot: ShotHit, tick_u32: u32) void {
    assert(shot.hit);
    assert(shot.kind == .capsule);
    // Single region→FX table: colour *and* size both key off the
    // struck region, so resolve them together rather than in two
    // parallel switches that could fall out of sync. Headshots flash
    // hotter (red) and tighter (head radius); body hits flash
    // white-orange and wider (body radius).
    const fx: struct { color: u32, radius_metres: f32 } = switch (shot.region) {
        .head => .{ .color = HIT_SPARK_HEAD_COLOR_RGBA, .radius_metres = HIT_SPARK_HEAD_RADIUS_M },
        .body => .{ .color = HIT_SPARK_BODY_COLOR_RGBA, .radius_metres = HIT_SPARK_BODY_RADIUS_M },
    };
    assert(fx.radius_metres > 0);
    const biased = shot.position.add(shot.normal.scale(HIT_SPARK_NORMAL_BIAS_M));
    hit_spark.push(sparks, .{
        .position = biased,
        .normal = shot.normal,
        .color = fx.color,
        .radius_metres = fx.radius_metres,
        .tick_spawned = tick_u32,
    });
}

/// Build one `AudioEvent` from the unquantised world position.
/// Quantisation (i16 fixed-point at 1/256 m) saturates at ±128 m, which
/// is past the edge of every map.
pub fn makeAudioEvent(
    sound_id: u8,
    voice_priority: u8,
    pos: math.Vec3,
    tick_index: u64,
) snapshot.AudioEvent {
    return .{
        .sound_id = sound_id,
        .voice_priority = voice_priority,
        .position_x_q15 = snapshot.quantizePos(pos.x()),
        .position_y_q15 = snapshot.quantizePos(pos.y()),
        .position_z_q15 = snapshot.quantizePos(pos.z()),
        .tick_emitted = @intCast(tick_index & 0xFFFF_FFFF),
    };
}

/// Ticks since the last throw, or null once the next one is allowed.
pub fn throwAge(weapon: *const Weapon) ?u8 {
    assert(weapon.throw_ticks <= THROW_TICKS);
    if (weapon.throw_ticks == 0) return null;
    return THROW_TICKS - weapon.throw_ticks;
}

/// Take the trigger away while the rifle is being swung. A burst does not
/// resume after the swing.
pub fn holsterForSwing(weapon: *Weapon, cmd: *input_state.FrameCommand, player: *const pawn.Player) void {
    assert(weapon.burst_remaining < firingSpec(weapon).burst_rounds);
    if (!pawn.swingBlocksFire(player)) return;
    cmd.fire = 0;
    weapon.burst_remaining = 0;
    assert(!willFire(weapon, cmd.fire));
}

/// Hit-feedback #2 (hitsound) — retarget the local player's own
/// impact audio event from the generic positional wall-thunk
/// (`SOUND_ID_IMPACT`) to a dedicated, centred enemy-hit confirm
/// (body vs head → distinct pitch). Called *only* from the host's
/// connect site in `tick.tickOnce`, never the peer path, so a bot
/// hitting the host can't raise the host's confirm — the same
/// locality the hit-spark ring and the hit-marker counter enforce.
///
/// Why retarget index 1 rather than push a third event: a connecting
/// `.capsule` shot always emits exactly fire (slot 0) + impact
/// (slot 1), and `audio_events_out` is a fixed `[2]` — there is no
/// third slot without an ABI change. Replacing the wall-thunk is
/// also what the "enemy-hit vs wall" distinction asks for: an enemy
/// hit should sound *different from* a wall hit, not wall-plus-extra.
///
/// Why centre on the listener (`listener_pos`, the host's own capsule
/// centre) instead of leaving it at the capsule contact point: this
/// is UI feedback for the shooter, not a world sound, so it must read
/// at full gain regardless of how far the target was. The mixer
/// attenuates positional voices (`MAX_HEAR_DIST_M = 32 m`), so a 20 m
/// headshot left at the contact point would be near-inaudible —
/// exactly the off-screen case the hitsound channel exists to cover.
/// Co-locating with the listener lands on the mixer's centre-pan,
/// full-gain path.
pub fn retargetHostHitConfirm(
    out: *UpdateOutputs,
    listener_pos: math.Vec3,
    killed: bool,
) void {
    // Only ever called on a resolved opponent connect, where the
    // fire + impact pair is guaranteed present. CLAUDE rule 3:
    // three assertions record independent properties of the shape
    // we're about to mutate, so a future change to the emit order
    // lights up here rather than silently mis-pitching the confirm.
    assert(out.last_shot_kind == .capsule);
    assert(out.audio_event_count == 2);
    assert(out.audio_events_out[1].sound_id == SOUND_ID_IMPACT);

    const sound_id: u8 = if (killed) SOUND_ID_KILL else switch (out.last_shot_region) {
        .head => SOUND_ID_HIT_HEAD,
        .body => SOUND_ID_HIT_BODY,
    };
    // Preserve the original emit tick — the confirm and its retargeted
    // wall-thunk fired on the same tick, by construction.
    out.audio_events_out[1] = makeAudioEvent(
        sound_id,
        HIT_CONFIRM_VOICE_PRIORITY,
        listener_pos,
        out.audio_events_out[1].tick_emitted,
    );
    assert(out.audio_events_out[1].sound_id != SOUND_ID_IMPACT);
}

// =============================================================================
// Tests
// =============================================================================

// The suite lives in a sibling file, because this one passed 1000 lines of
// production code (CLAUDE rule 24).
test {
    _ = @import("weapons_test.zig");
}
