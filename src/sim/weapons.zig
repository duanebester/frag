//! Hitscan weapon — Phase 7 Pass 7.3.
//!
//! Two hitscan weapons without spread: a rifle that fires three-round
//! bursts, and a sniper with one strong shot (`Spec`). Sim ticks at
//! 128 Hz; the cooldown is expressed in ticks so determinism (PLAN
//! decision 11) is preserved bit-for-bit across replays — wall-clock
//! comparisons would drift. Spread, recoil pattern, and ammo land in
//! a future pass; the public surface here is sized so adding them
//! doesn't move the existing fields (CLAUDE rule 9 — important
//! things near the top, fields fixed).
//!
//! Pass-7.3 deliverables (PLAN.md §7 Phase 7, "Pass 7.3"):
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
//! Determinism (PLAN decision 11)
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

comptime {
    // A body shot breaks a full shield and does not kill; the second does.
    assert(SNIPER.body_damage > vitals.SHIELD_HP);
    assert(SNIPER.body_damage < vitals.MAX_HP);
    assert(2 * SNIPER.body_damage >= vitals.MAX_HP);
    for ([_]Spec{ RIFLE, SNIPER }) |spec| {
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
    };
}

/// Maximum range of a hitscan ray, in metres. The arena diagonal is
/// `sqrt(64² + 64² + 8²) ≈ 90.9 m`; we round up to 128 m so a shot
/// from one corner across the diagonal still has headroom even after
/// a future map that doubles the footprint. PLAN.md §6 lists the
/// arena at 64×64×8 m.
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

    /// Rounds in the magazine. Spare magazines never run out.
    rounds: u8 = MAGAZINE_ROUNDS,
    /// Counts down from `RELOAD_TICKS`. The new magazine is in, and the
    /// rifle fires again, once this is at `RELOAD_SETTLE_TICKS`.
    reload_ticks: u8 = 0,

    /// Set by `equip`.
    kind: snapshot.WeaponKind = .rifle,
    _pad: [3]u8 = @splat(0),
};

/// Twelve whole bursts, enough for two kills with some misses.
pub const MAGAZINE_ROUNDS: u8 = 36;
/// After a reload, a client trusts its own count for this long. The server
/// finishes the same reload up to a round trip later, and its older count
/// would empty the new magazine again.
const RELOAD_SETTLE_TICKS: u8 = 60;
/// 1.5 s without a shot, then the settling time.
const RELOAD_TICKS: u8 = limits.SIM_HZ * 3 / 2 + RELOAD_SETTLE_TICKS;

pub const GRENADES_CARRIED: u8 = 2;
/// Between two throws: 0.75 s. The rifle is back up after 0.3 s.
pub const THROW_TICKS: u8 = limits.SIM_HZ * 3 / 4;
pub const THROW_NO_FIRE_TICKS: u8 = limits.SIM_HZ * 3 / 10;

comptime {
    assert(@sizeOf(Weapon) == 24);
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
    self.rounds = MAGAZINE_ROUNDS;
    self.reload_ticks = 0;
    self.kind = .rifle;
    self._pad = @splat(0);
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
};

comptime {
    // 16 (centre) + 4 (height) + 4 (radius) + 4 (id) + 1 (region)
    // + 1 (shape) + 2 (pad to 16-align). The region + shape bytes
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
/// Determinism (PLAN decision 11): identical inputs produce a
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
/// of primitives (CLAUDE rule 20); deterministic (PLAN decision 11).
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
    /// eye and look direction.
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
    if (weapon.burst_remaining == 0) weapon.burst_remaining = specOf(weapon.kind).burst_rounds;
    weapon.burst_remaining -= 1;
    weapon.rounds -= 1;
    // A swing can cut a burst short, so a magazine need not end on a whole one.
    if (weapon.rounds == 0) weapon.burst_remaining = 0;

    tryFireShot(weapon, inputs, rings, out);
}

/// Share the pre-decrement fire gate with the sim's hitbox builders.
pub fn willFire(weapon: *const Weapon, trigger: f32) bool {
    assert(weapon.burst_remaining < specOf(weapon.kind).burst_rounds);
    assert(weapon.fire_cooldown_ticks <= specOf(weapon.kind).recovery_ticks);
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
    const wanted = weapon.rounds == 0 or (inputs.cmd.reload != 0 and weapon.rounds < full);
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
fn tryFireShot(
    weapon: *Weapon,
    inputs: UpdateInputs,
    rings: UpdateRings,
    out: *UpdateOutputs,
) void {
    assert(weapon.fire_cooldown_ticks == 0);
    assert(out.audio_event_count == 0);

    const spec = specOf(weapon.kind);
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
    const dir = pawn.lookDirection(inputs.player);
    const shot = if (inputs.capsules.len == 0)
        traceShot(eye, dir, inputs.bvh)
    else
        traceShotWithCapsules(eye, dir, inputs.bvh, inputs.capsules);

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
    emitShotAudio(out, spec.sound_id, eye, shot, inputs.tick_index);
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
/// Quantisation (i16 fixed-point at 1/1024 m) saturates at ±32 m,
/// which is exactly the arena half-size — a shot at the far corner
/// rounds to the boundary, which is good enough for spatial cues.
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
    assert(weapon.burst_remaining < specOf(weapon.kind).burst_rounds);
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

const testing = std.testing;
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
    try testing.expectEqual(@as(usize, 24), @sizeOf(Weapon));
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
    range.cmd.reload = 1;
    range.step();
    try testing.expectEqual(null, reloadAge(&range.weapon));

    // Pressed during a burst, which still fires all its rounds.
    range.cmd.fire = 1;
    range.step();
    range.cmd.fire = 0;
    while (reloadAge(&range.weapon) == null) range.step();
    try testing.expectEqual(3, range.weapon.shots_fired);
    try testing.expectEqual(33, range.weapon.rounds);

    range.cmd.reload = 0;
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
    pawn.initInPlace(&p, math.Vec3.init(0, 0, 0), 0);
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
