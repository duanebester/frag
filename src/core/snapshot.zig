//! Triple-buffered snapshot ring for the sim → render handshake.
//! Phase 4.
//!
//! Why this lives in `core/` (not `sim/`)
//! --------------------------------------
//! `WorldSnapshot` is the shared world-state *record* — the wire and
//! interpolation contract that sim (the sole producer), render/`gfx`,
//! `net`, and `audio` all read or write. It is data, not sim logic,
//! and it depends only on `core/math.zig`, `core/transform.zig`, and
//! `limits`. Keeping it in `sim/` forced `audio` to import `sim` for
//! the listener pose, which closed the `sim ↔ audio` cycle (and the
//! `platform → audio → sim → game → platform` cycle through it).
//! Sitting in `core` — beside the other shared, stateful primitives
//! `pool`/`arena`/`bvh` — the contract has no upward dependency, so
//! the layer checker can now *prove* every higher subsystem reaches
//! down to it and never the reverse (build.zig item-8 third cut).
//!
//! Layout
//! ------
//!   * `Snapshots` owns three `WorldSnapshot` buffers + an atomic
//!     `published_pair` that names two of them: the *latest* and
//!     *previous* sim-completed snapshots. The third (= 3 - latest -
//!     prev) is sim's next write target.
//!   * `WorldSnapshot` carries the render-relevant world state.
//!     Audio events used to live here too; they were moved to a
//!     dedicated SPSC ring (`audio/event_ring.zig`) because the
//!     triple-buffer's overwrite-on-publish semantics lost events
//!     across multi-substep frames. The audio thread still uses
//!     the snapshot for the listener pose (`players[0]`), just not
//!     for the events themselves.
//!
//! Why two visible snapshots, not one
//! ----------------------------------
//! Render interpolates between the two most-recent committed
//! snapshots by `alpha = (t_render - tick_prev) / (tick_latest -
//! tick_prev)`, and **never extrapolates**.
//! With three buffers we can let render hold both for the
//! duration of a frame while sim still has one to write into.
//!
//! Producer / consumer roles
//! -------------------------
//! Sim is the **only** producer. Phase 4 wires it onto a single
//! dedicated worker; Phase 7 keeps it that way (no parallel
//! producers — that breaks determinism).
//!
//! Render is the primary consumer. Phase 6 will move it onto a
//! display-link callback, but it stays a single consumer too.
//!
//! Audio events are NOT in this struct — they're delivered through
//! the dedicated SPSC ring in `audio/event_ring.zig`. The mixer
//! still reads `players[0]` from the published snapshot for the
//! listener pose (a slightly stale pose at the audio cadence is
//! perfectly acceptable), but the events themselves never touch
//! this triple-buffer.
//!
//! What the SPMC story does *not* yet handle
//! -----------------------------------------
//! If audio is slow enough that sim cycles around and starts writing
//! a new snapshot into the slot audio is still draining, the read
//! is racy. Phase 7's audio mixer will copy-out the events into its
//! own ring inside the callback before returning, bounding the read
//! window to the callback's < 5.3 ms deadline. v1's CoreAudio
//! callback isn't wired yet, so the issue is theoretical here.
//!
//! Memory ordering
//! ---------------
//!   * Sim publishes with `release`; render and audio acquire with
//!     `acquire`. That's the canonical pattern for "writer fills a
//!     buffer, then advertises it via an atomic index."
//!   * The `published_pair` is a single `u32` so a single CAS
//!     update is enough to reveal both `prev` and `latest` to the
//!     consumer atomically — no torn read can show a half-old pair.

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");
const math = @import("math.zig");
const transform = @import("transform.zig");

// =============================================================================
// AudioEvent
// =============================================================================

/// 12-byte fixed-layout audio event written by sim, drained by the
/// CoreAudio callback. Quantised positions use a signed 16-bit
/// Q7.8 fixed point (scale 256 = 2^8, i.e. 8 fractional bits):
/// ±128 m world coverage at ~4 mm precision.
///
/// Field-name caveat: the `position_*_q15` fields are a *misnomer* —
/// the scale is 2^8, not 2^15, so they are really `_q8`. Renaming
/// the fields is a cross-layer change (consumers in `audio/mixer.zig`,
/// `audio/event_ring.zig`, `sim/weapons.zig`); it is deferred to a
/// dedicated rename so this audit stays scoped to `core/`. The scale
/// constant below is the single source of truth.
///
/// `extern struct` (not `packed`) because every field is already
/// byte-aligned and `extern` gives us a stable cross-process layout
/// for the Phase 8 wire format. CLAUDE rule 21 (buffer bleeds): no
/// implicit padding — the 12-byte size is the sum of explicit
/// fields, asserted below.
pub const AudioEvent = extern struct {
    sound_id: u8,
    voice_priority: u8,
    position_x_q15: i16,
    position_y_q15: i16,
    position_z_q15: i16,
    tick_emitted: u32,
};

comptime {
    // Pinned size — Phase 8 will stream these across the wire and a
    // silent layout change would desync server and client.
    assert(@sizeOf(AudioEvent) == 12);
    assert(@alignOf(AudioEvent) == 4);
}

/// World-position fixed-point scale: 2^8 = 256 LSB per metre (Q7.8
/// in a signed 16-bit field). Single source of truth for the
/// quantiser pair below — see the `AudioEvent` doc for the `_q15`
/// field-name caveat.
const POS_SCALE: f32 = 256.0;

/// Decode the 16-bit fixed-point world position back to f32 metres.
/// Range: ±128 m at ~4 mm precision. A map wider than that would play the
/// sounds beyond it from the wrong side.
pub inline fn unquantizePos(q: i16) f32 {
    const metres = @as(f32, @floatFromInt(q)) * (1.0 / POS_SCALE);
    // Post-condition (rule 3/11): an `i16` over a finite scale is
    // always finite — a blatantly-true assert that documents the
    // contract callers (the mixer's pan/distance math) rely on.
    assert(std.math.isFinite(metres));
    return metres;
}

/// Encode an f32 world position into i16 fixed-point. Saturates
/// at ±128 m. Out-of-range positions are clamped, not wrapped.
pub fn quantizePos(p: f32) i16 {
    // Pre-condition (rule 3): finite input. A NaN compares false to
    // both bounds below and would reach `@intFromFloat(NaN)` — UB.
    assert(std.math.isFinite(p));
    const scaled = p * POS_SCALE;
    if (scaled <= @as(f32, std.math.minInt(i16))) return std.math.minInt(i16);
    if (scaled >= @as(f32, std.math.maxInt(i16))) return std.math.maxInt(i16);
    return @intFromFloat(scaled);
}

/// A vector as whole steps of `1 / steps_per_unit`, clamped to what fits.
pub fn toSteps(vector: math.Vec3, steps_per_unit: f32) [3]i16 {
    assert(vector.isFinite());
    assert(steps_per_unit > 0);
    var steps: [3]i16 = undefined;
    for (&steps, [_]f32{ vector.x(), vector.y(), vector.z() }) |*step, value| {
        const clamped = std.math.clamp(@round(value * steps_per_unit), std.math.minInt(i16), std.math.maxInt(i16));
        step.* = @intFromFloat(clamped);
    }
    return steps;
}

/// Exact for a power of two, so `toSteps` gives the same steps again.
pub fn fromSteps(steps: [3]i16, steps_per_unit: f32) math.Vec3 {
    assert(steps_per_unit > 0);
    const vector = math.Vec3.init(
        @as(f32, @floatFromInt(steps[0])) / steps_per_unit,
        @as(f32, @floatFromInt(steps[1])) / steps_per_unit,
        @as(f32, @floatFromInt(steps[2])) / steps_per_unit,
    );
    assert(vector.isFinite());
    return vector;
}

// =============================================================================
// Per-entity render snapshots
// =============================================================================

/// Per-player snapshot data. Carries everything render and audio
/// will need for v1: transform (for camera + body draw), velocity
/// (for view-bob / bullet-spread effects in Phase 7), and the
/// (Phase 7) game-state slot for health, plus the camera yaw/pitch
/// the renderer needs to lerp pose between two snapshots.
///
/// Why yaw/pitch are stored explicitly when `transform.rotation`
/// already encodes orientation
/// -------------------------------------------------------------
/// CS-style players don't *pitch their body* — only the camera
/// pitches; the body orientation is yaw-only. We could encode that
/// in `transform.rotation` and re-derive pitch from a separate slot,
/// but the renderer needs *both* to lerp the camera pose, and
/// quaternion-slerp doesn't compose with the wrap-aware angle lerp
/// we want for yaw (a 359° → 1° rotation should take the short way).
/// Storing yaw/pitch as scalars makes that lerp a one-liner; storing
/// the body rotation in `transform.rotation` keeps Phase 8's body-
/// draw path unchanged. Costs 8 bytes, fits cleanly in the existing
/// 64-byte budget.
///
/// Sized to a clean 64 bytes (one cache line) so the iterating
/// pass over `players[0..player_count]` touches one line per
/// entity. Explicit `_pad*` fields document the trailing bytes
/// instead of leaving them as silent struct-alignment padding
/// (CLAUDE rule 21).
pub const PlayerSnapshot = extern struct {
    transform: transform.Transform,
    velocity: transform.Velocity,
    health: u16,
    /// Bitfield: bit 0 = on_ground, bit 1 = crouched, bit 2 = firing,
    /// bits 3 and 4 = grenades left, bits 5 to 10 = rounds in the rifle,
    /// bits 11 and 12 = the gun, bit 13 = suppressed,
    /// bit 14 = reloading, bit 15 = swinging.
    /// Producer (sim) sets bit 0 from `Player.on_ground`; bits 1/2
    /// stay zero in v1 and are reserved for Pass 7.2/7.3.
    flags: u16,
    /// Camera yaw in radians, normalised to (-π, π]. Render lerps
    /// this between two snapshots with wrap-aware shortest-arc
    /// math. Sim writes from `Player.yaw`.
    look_yaw: f32,
    /// Camera pitch in radians, in [-MAX_PITCH, +MAX_PITCH]
    /// (~ ±89°). Render lerps linearly. Sim writes from
    /// `Player.pitch`.
    look_pitch: f32,
    /// Cumulative shots fired since sim init. Monotonically
    /// non-decreasing (sim mirrors `Weapon.shots_fired`). Render
    /// compares against its own last-observed value to detect
    /// "shot happened" without relying on the edge-triggered
    /// `PLAYER_FLAG_FIRING` bit, which can be lost when sim
    /// publishes 3+ snapshots between renders (multi-substep
    /// frames under load — same bug class as the audio-event
    /// loss fixed in Pass 7.5.1). Wraps at 2^32 (~13 years of
    /// sustained 9.85 Hz auto-fire). Pinned in the slot that
    /// was previously `_pad0` so size + alignment do not drift
    /// (CLAUDE rule 21: the bytes were already explicitly
    /// zero-initialised, this just upgrades their semantics).
    shots_fired: u32 = 0,
};

comptime {
    // 32 (Transform) + 16 (Velocity) + 2+2 (health + flags) +
    // 4+4 (look_yaw + look_pitch) + 4 (shots_fired) = 64.
    assert(@sizeOf(PlayerSnapshot) == 64);
    assert(@alignOf(PlayerSnapshot) == 16);
}

/// What a player's gun does when it fires; `sim/weapons.zig` holds the
/// numbers. Sent as a byte with every input, so the values must not change.
pub const WeaponKind = enum(u8) { rifle = 0, sniper = 1, pistol = 2 };
pub const WEAPON_KINDS: u32 = @typeInfo(WeaponKind).@"enum".field_names.len;

/// Bit values for `PlayerSnapshot.flags`. Pinned in one place so
/// Phase 8's wire format and the renderer agree on the layout.
pub const PLAYER_FLAG_ON_GROUND: u16 = 1 << 0;
pub const PLAYER_FLAG_CROUCHED: u16 = 1 << 1;
pub const PLAYER_FLAG_FIRING: u16 = 1 << 2;
/// The gun wears a suppressor, so others hear its shots as such.
pub const PLAYER_FLAG_SUPPRESSED: u16 = 1 << 13;
/// Bits 3 and 4 hold the grenades a player has left. A client cannot work
/// that out alone, because only the server knows when it died or respawned.
const PLAYER_GRENADES_SHIFT: u4 = 3;
const PLAYER_GRENADES_MAX: u16 = 3;

/// Bits 5 to 10 hold the rounds in the rifle, for the same reason.
const PLAYER_ROUNDS_SHIFT: u4 = 5;
pub const PLAYER_ROUNDS_MAX: u16 = 63;

pub fn packRounds(count: u8) u16 {
    assert(count <= PLAYER_ROUNDS_MAX);
    const bits = @as(u16, count) << PLAYER_ROUNDS_SHIFT;
    assert(bits & (PLAYER_GRENADES_MAX << PLAYER_GRENADES_SHIFT) == 0);
    return bits;
}

pub fn unpackRounds(flags: u16) u8 {
    const count: u8 = @intCast((flags >> PLAYER_ROUNDS_SHIFT) & PLAYER_ROUNDS_MAX);
    assert(count <= PLAYER_ROUNDS_MAX);
    return count;
}

/// Bits 11 and 12 say which gun it is, for what others see and hear of it.
const PLAYER_WEAPON_SHIFT: u4 = 11;
const PLAYER_WEAPON_MAX: u16 = 3;

pub fn packWeapon(kind: WeaponKind) u16 {
    comptime assert(WEAPON_KINDS <= PLAYER_WEAPON_MAX + 1);
    const bits = @as(u16, @backingInt(kind)) << PLAYER_WEAPON_SHIFT;
    assert(bits & (PLAYER_ROUNDS_MAX << PLAYER_ROUNDS_SHIFT) == 0);
    return bits;
}

/// What the hands are busy with, so that others see it. They work out how far
/// along it is from when the bit came on.
pub const PLAYER_FLAG_RELOADING: u16 = 1 << 14;
pub const PLAYER_FLAG_SWINGING: u16 = 1 << 15;

comptime {
    const others = PLAYER_FLAG_ON_GROUND | PLAYER_FLAG_CROUCHED | PLAYER_FLAG_FIRING |
        (PLAYER_GRENADES_MAX << PLAYER_GRENADES_SHIFT) | (PLAYER_ROUNDS_MAX << PLAYER_ROUNDS_SHIFT) | (PLAYER_WEAPON_MAX << PLAYER_WEAPON_SHIFT) | PLAYER_FLAG_SUPPRESSED;
    assert((PLAYER_FLAG_RELOADING | PLAYER_FLAG_SWINGING) & others == 0);
}

pub fn unpackWeapon(flags: u16) WeaponKind {
    // Two bits can hold a gun that does not exist, and a packet may say so.
    const kind = std.enums.fromInt(WeaponKind, (flags >> PLAYER_WEAPON_SHIFT) & PLAYER_WEAPON_MAX) orelse .rifle;
    assert(packWeapon(kind) & ~flags == 0);
    return kind;
}

pub fn packGrenades(count: u8) u16 {
    assert(count <= PLAYER_GRENADES_MAX);
    const bits = @as(u16, count) << PLAYER_GRENADES_SHIFT;
    assert(bits & (PLAYER_FLAG_ON_GROUND | PLAYER_FLAG_CROUCHED | PLAYER_FLAG_FIRING) == 0);
    return bits;
}

pub fn unpackGrenades(flags: u16) u8 {
    const count: u8 = @intCast((flags >> PLAYER_GRENADES_SHIFT) & PLAYER_GRENADES_MAX);
    assert(count <= PLAYER_GRENADES_MAX);
    return count;
}

// =============================================================================
// Stable player identity (Pass 8.7.4)
// =============================================================================

/// Reserved `player_ids[]` value meaning "no peer occupies this
/// slot." Producer (`sim/tick.zig:writePlayers`) writes this into
/// every trailing slot `i >= player_count`; the wire format
/// transmits it untouched so the receiver doesn't have to guess.
///
/// Lifecycle: producer-only. The reconciler's slot lookup walks
/// `[0..player_count)` and never reads from `[player_count..]`,
/// so a stray PLAYER_ID_NONE in the visible range would be a
/// producer bug rather than a wire-format hazard. Asserted in the
/// producer.
pub const PLAYER_ID_NONE: u8 = 0xFF;

/// Reserved `player_ids[]` value for the server's local player —
/// always at `players[0]` regardless of which peers are connected.
///
/// Picked outside the legal connection-slot range
/// (`0..MAX_NET_PLAYERS-1`) so a careless cast from a connection
/// slot index can never alias the host. The hex value `0xFE` reads
/// distinctly in raw-memory hexdumps too — `0xFF` is the dropped-
/// in-transit / uninitialised-memory sentinel, `0xFE` is
/// unambiguous.
///
/// Why a u8 (and not a wider type): every value in
/// `player_ids[]` is either a connection slot index (≤ 31) or the
/// host sentinel. The compact form keeps the wire-format overhead
/// at one byte per slot — see `net/snapshot_delta.zig`.
pub const PLAYER_ID_HOST: u8 = 0xFE;

comptime {
    // The host sentinel must sit strictly above every legal
    // connection-slot index, otherwise a peer with the matching
    // slot index would shadow the host. CLAUDE rule 11: stated
    // as a positive invariant.
    assert(limits.MAX_NET_PLAYERS <= PLAYER_ID_HOST);
    // And below `PLAYER_ID_NONE` so a u8 cast can still produce
    // either sentinel without ambiguity.
    assert(PLAYER_ID_HOST < PLAYER_ID_NONE);
}

/// A grenade in the air, or the blast it left. Written by
/// `sim/systems/grenade.zig` and read by the FX pass.
pub const ProjectileSnapshot = extern struct {
    position: math.Vec3,
    velocity: math.Vec3,
    /// Health table slot of the thrower, for its colour.
    owner_slot: u32,
    state: State,
    /// Ticks until it goes off, or since it did.
    ticks: u32,
    _pad: u32 = 0,

    pub const State = enum(u32) { flying = 0, lit = 1, burst = 2 };
};

comptime {
    assert(@sizeOf(ProjectileSnapshot) == 48);
    assert(@alignOf(ProjectileSnapshot) == 16);
}

/// Decal placement — Phase 7 will fully populate. v1 stubs the
/// shape so the Phase 4 snapshot ring is the right size and Phase 7
/// only needs to wire the writers.
pub const DecalSnapshot = extern struct {
    position: math.Vec3,
    normal: math.Vec3,
    /// 0xRRGGBBAA, sRGB.
    color: u32,
    radius_metres: f32,
    tick_spawned: u32,
    _pad: u32 = 0,
};

comptime {
    assert(@sizeOf(DecalSnapshot) == 48);
    assert(@alignOf(DecalSnapshot) == 16);
}

/// Tracer streak — Phase 7 Pass 7.4. One per fired shot; the FX
/// render pass draws a thin oriented quad from `origin` to `end`
/// that fades over `FX_TRACER_LIFETIME_TICKS` ticks. The render
/// side decides the visual; sim only owns the geometry and a
/// timestamp.
///
/// Why `extern struct`: Phase 8's wire format will memcpy the
/// snapshot's tracers slice across the network alongside decals,
/// audio events, and player state — pinning the layout here means
/// the wire format is stable from day one.
pub const TracerSnapshot = extern struct {
    /// World-space ray origin (typically the shooter's eye).
    origin: math.Vec3,
    /// World-space terminal point (BVH hit, or origin + dir *
    /// HITSCAN_MAX_RANGE_M on miss). Always finite — never the
    /// special `inf`/`nan` values an out-of-range trace might
    /// otherwise tempt us into.
    end: math.Vec3,
    /// 0xRRGGBBAA, sRGB. Bright cyan-white in v1 reads well against
    /// the box-map's neutral palette without bleeding into the HUD
    /// histogram's green/yellow/red.
    color: u32,
    /// Half-thickness of the streak in metres. The FX shader
    /// expands this in the billboard's V axis (perpendicular to
    /// both the streak and the view direction).
    radius_metres: f32,
    /// Tick at which the tracer was emitted; the FX producer fades
    /// alpha by `(current_tick - tick_spawned) / lifetime`.
    tick_spawned: u32,
    /// 1 when the local player fired it. Only then must the streak start at
    /// the first-person rifle, which moves when its owner aims.
    from_viewer: u32 = 0,
};

comptime {
    // Same layout as `DecalSnapshot` so the FX shader can share
    // a per-instance struct shape if a future pass merges the two
    // passes into one. Currently they're separate slices but the
    // size match is intentional.
    assert(@sizeOf(TracerSnapshot) == 48);
    assert(@alignOf(TracerSnapshot) == 16);
}

/// Hit spark — the impact flash stamped on an opponent's body when
/// the local player's hitscan lands on a capsule/cylinder hit
/// volume. The complement to the wall/floor decal: decals mark
/// *world* hits, hit sparks mark *player* hits. The FX render pass
/// draws each as a short-lived camera-facing quad that fades over
/// `fx.FX_HIT_SPARK_LIFETIME_TICKS` (~100 ms).
///
/// Why short-lived and camera-facing (not a stamped decal): the
/// hit point lives in world space but the opponent is moving, so a
/// long-lived stamped quad would hang in mid-air the instant they
/// step away (the original "bullet holes against my HUD" bug that
/// made `weapons.update` skip decals on capsule hits). A flash that
/// is gone within ~100 ms reads as "impact here" before the target
/// drifts far enough for the placement to look wrong.
///
/// Layout matches `DecalSnapshot` / `TracerSnapshot` (48 B) so a
/// future pass that merges the FX slices shares one shape. `normal`
/// is the surface normal at the hit (pointing back toward the
/// shooter); v1 uses it only to nudge the flash a few mm proud of
/// the body so it doesn't z-fight, but it's carried for a future
/// oriented spurt effect.
pub const HitSparkSnapshot = extern struct {
    /// World-space impact point (the capsule/cylinder hit position).
    position: math.Vec3,
    /// Surface normal at the hit, unit length, pointing outward
    /// toward the shooter. Used for the depth-bias nudge; reserved
    /// otherwise.
    normal: math.Vec3,
    /// 0xRRGGBBAA, sRGB. Tinted by hit region — a neutral spark for
    /// a body hit, a hotter colour for a headshot — so the flash
    /// doubles as headshot confirmation.
    color: u32,
    /// Spark half-size in metres; the FX shader expands it into a
    /// camera-facing quad of side `2 * radius_metres`.
    radius_metres: f32,
    /// Tick at which the spark was emitted; the FX producer fades
    /// alpha by `(current_tick - tick_spawned) / lifetime`.
    tick_spawned: u32,
    _pad: u32 = 0,
};

comptime {
    assert(@sizeOf(HitSparkSnapshot) == 48);
    assert(@alignOf(HitSparkSnapshot) == 16);
}

// =============================================================================
// WorldSnapshot
// =============================================================================

/// One sim-tick's worth of render-visible world state. All counts
/// are bounded by their respective `limits.*`; iteration is always
/// `for i in 0..count`.
///
/// Tail-slot contract (CLAUDE rule 21 — read before adding a
/// consumer): the three ring buffers are zero-filled exactly once in
/// `snapshotsInitInPlace`, then reused round-robin. A per-tick write
/// fills only `<array>[0..<array>_count)`; the trailing entries keep
/// the bytes of whatever occupant used this buffer three ticks ago.
/// We deliberately do NOT re-zero the tails every tick — zeroing
/// ~75 KiB per tick at `SIM_HZ` would burn sim budget for slots
/// nobody reads. Therefore every consumer MUST be strictly
/// count-bounded; reading `players[count..]` (or any tail) yields
/// stale, non-deterministic data and would corrupt a wire delta.
/// The one sanctioned exception is `player_ids`: the producer keeps
/// its trailing slots at `PLAYER_ID_NONE`, so the net encoder may
/// copy the whole fixed 32-byte block (see `net/snapshot_delta.zig`).
///
/// Layout discipline: every field is `extern`-friendly so a Phase 8
/// memcpy over the wire is one operation. The struct is large
/// (~75 KiB) — instances live inline in `Snapshots.buffers` (which
/// is itself heap-allocated) and are never copied through registers.
pub const WorldSnapshot = extern struct {
    /// Monotonic tick counter — the sim's clock, never wall-clock.
    /// Determinism: replays produce identical tick sequences.
    tick: u64,

    /// Padding to keep the next `extern struct` at its natural
    /// alignment without surprise. Explicit per CLAUDE rule 21.
    _pad0: u64 = 0,

    player_count: u32,
    _pad1: u32 = 0,
    players: [limits.MAX_PLAYERS]PlayerSnapshot,

    projectile_count: u32,
    _pad2: u32 = 0,
    projectiles: [limits.MAX_PROJECTILES]ProjectileSnapshot,

    decal_count: u32,
    _pad3: u32 = 0,
    decals: [limits.MAX_DECALS]DecalSnapshot,

    tracer_count: u32,
    _pad4: u32 = 0,
    tracers: [limits.MAX_TRACERS]TracerSnapshot,

    /// Hit sparks emitted this frame's live window — the impact
    /// flashes on opponents the local player struck. Copied from
    /// `SimState.hit_spark_ring` each tick, same lifetime-vs-
    /// handover split as decals/tracers. Local-only FX: never
    /// serialised over the wire (the net delta encodes `players[]`
    /// only — see `net/snapshot_delta.zig`).
    hit_spark_count: u32,
    _pad5: u32 = 0,
    hit_sparks: [limits.MAX_HIT_SPARKS]HitSparkSnapshot,

    // -------------------------------------------------------------
    // Pass 8.7.4 — stable peer identity per `players[]` entry.
    // -------------------------------------------------------------

    /// Stable identity of the peer that occupies each `players[]`
    /// slot. Valid only for `i < player_count`; producer writes
    /// `PLAYER_ID_NONE` into every trailing slot for hygiene.
    ///
    /// Values:
    ///   * `PLAYER_ID_HOST` (= 0xFE) — server's local player.
    ///     Always at `player_ids[0]` when `player_count > 0`.
    ///   * `0..MAX_NET_PLAYERS-1` — peer's connection slot index
    ///     on the *server*. Stable for the lifetime of the
    ///     transport connection.
    ///   * `PLAYER_ID_NONE` (= 0xFF) — trailing slots only.
    ///
    /// Why a parallel array (and not a field on `PlayerSnapshot`):
    /// keeping it parallel keeps `PlayerSnapshot`'s 64-byte size
    /// pin intact and lets the wire encoder send the whole 32-byte
    /// `player_ids` block as one fixed-position memcpy instead of
    /// one byte per per-player block. CLAUDE rule 8: control plane
    /// (identity) and data plane (state) are batched separately.
    ///
    /// At-rest size: 32 bytes (one byte per `MAX_PLAYERS` slot).
    /// The wire format ships them as a fixed 32-byte block right
    /// after the 16-byte header — see `net/snapshot_delta.zig`.
    ///
    /// 32 is itself a multiple of the struct's 16-byte alignment,
    /// so no explicit tail padding is needed — Zig rounds the
    /// `extern struct`'s size up to its own alignment.
    player_ids: [limits.MAX_PLAYERS]u8 = @splat(PLAYER_ID_NONE),
};

comptime {
    // Snapshot is multi-tens-of-KiB; assert it stays under 128 KiB
    // so three of them comfortably fit in any reasonable cache
    // working set during a sim → render handover.
    assert(@sizeOf(WorldSnapshot) < 128 * 1024);
    // Alignment ≥16 because every nested vector type expects it.
    assert(@alignOf(WorldSnapshot) >= 16);
}

// =============================================================================
// Triple-buffer ring
// =============================================================================

/// Number of snapshot buffers. Three is the minimum that lets sim
/// keep writing while render holds both `prev` and `latest`.
pub const N_SNAPSHOTS: u32 = 3;

/// Sentinel for "publish hasn't happened yet" inside `published_pair`.
/// We seed `published_pair` to `(0 << 16) | 1` at init, so a real
/// sentinel isn't strictly needed — but exposing it lets debug
/// tooling distinguish "fresh world" from "published once."
pub const PUBLISH_NONE: u32 = 0xFFFF_FFFF;

/// Decoded form of `published_pair`. Always 0..N_SNAPSHOTS for both
/// indices, and `prev != latest` after the first publish.
pub const PublishedPair = struct {
    prev: u8,
    latest: u8,
};

/// Triple-buffered snapshot ring. Owns three `WorldSnapshot`
/// buffers and the atomic publish handshake.
///
/// Heap-allocated by the engine because three full snapshots is
/// ~225 KiB inline (CLAUDE rule 14).
pub const Snapshots = struct {
    /// Three snapshot buffers, each cache-line aligned so writes by
    /// sim don't false-share with concurrent reads from render.
    buffers: [N_SNAPSHOTS]WorldSnapshot align(64),

    /// Packed `(latest << 16) | prev`, where each is a buffer index
    /// in `0..N_SNAPSHOTS`. Atomically updated by sim's publish
    /// step; read by render and audio with `.acquire`.
    published_pair: std.atomic.Value(u32),
};

/// Initialise a `Snapshots` ring in place. Out-pointer per CLAUDE
/// rule 13/14.
///
/// Initial state: `prev = 0`, `latest = 1`, sim's next write
/// target = 2. Buffers 0 and 1 are zero-filled (every count is 0,
/// every transform is the identity), so the first frame render
/// interpolates "nothing" between two empty worlds — a clean no-op
/// until sim catches up with real ticks.
pub noinline fn snapshotsInitInPlace(self: *Snapshots) void {
    var i: u32 = 0;
    while (i < N_SNAPSHOTS) : (i += 1) {
        zeroSnapshot(&self.buffers[i]);
    }
    // Pair: latest=1, prev=0. Pick whichever; the only invariant is
    // `prev != latest` so sim has a unique "third slot" to claim.
    const initial: u32 = (@as(u32, 1) << 16) | 0;
    self.published_pair = .init(initial);
    assert(decodePair(initial).prev != decodePair(initial).latest);
}

fn zeroSnapshot(s: *WorldSnapshot) void {
    s.* = std.mem.zeroes(WorldSnapshot);
}

inline fn decodePair(packed_pair: u32) PublishedPair {
    const pair: PublishedPair = .{
        .prev = @intCast(packed_pair & 0xFF),
        .latest = @intCast((packed_pair >> 16) & 0xFF),
    };
    // Centralise the bounds invariant here (rule 3) — every stored
    // pair came from `encodePair`/init, both of which guarantee
    // in-range indices, so any out-of-range decode means corruption.
    assert(pair.prev < N_SNAPSHOTS);
    assert(pair.latest < N_SNAPSHOTS);
    return pair;
}

inline fn encodePair(prev: u8, latest: u8) u32 {
    assert(prev < N_SNAPSHOTS);
    assert(latest < N_SNAPSHOTS);
    assert(prev != latest);
    return (@as(u32, latest) << 16) | @as(u32, prev);
}

// =============================================================================
// Sim side
// =============================================================================

/// Pick the buffer sim should write into next: the unique slot that
/// is neither `prev` nor `latest`. With `N_SNAPSHOTS = 3` and the
/// invariant `prev != latest`, the answer is `N - (prev + latest)`,
/// where `prev + latest` is in `[0+1, 1+2] = [1, 3]`.
pub fn simAcquireWriteIndex(self: *const Snapshots) u8 {
    const pair = decodePair(self.published_pair.load(.acquire));
    assert(pair.prev != pair.latest);
    assert(pair.prev < N_SNAPSHOTS);
    assert(pair.latest < N_SNAPSHOTS);
    // Compute `prev + latest` in u32 first so we never subtract a
    // larger u32 from a smaller one. Bounds: minimum is 0+1=1
    // (prev=0,latest=1 or vice versa); maximum is 1+2=3.
    const sum: u32 = @as(u32, pair.prev) + @as(u32, pair.latest);
    assert(sum >= 1);
    assert(sum <= (N_SNAPSHOTS - 1) + (N_SNAPSHOTS - 2));
    const free_index: u8 = @intCast(N_SNAPSHOTS - sum);
    assert(free_index < N_SNAPSHOTS);
    assert(free_index != pair.prev);
    assert(free_index != pair.latest);
    return free_index;
}

/// Hand sim a `*WorldSnapshot` for the slot it just claimed. Caller
/// is expected to fully populate the snapshot before calling
/// `simPublish` with the same index. Audio events are NOT part of
/// the snapshot any more (see `audio/event_ring.zig`); only the
/// player/projectile/decal/tracer arrays need filling.
pub fn simWriteBuffer(self: *Snapshots, write_index: u8) *WorldSnapshot {
    assert(write_index < N_SNAPSHOTS);
    // The slot handed back must be the free one — never part of the
    // currently-published pair (rule 11). Sim is the only writer, so
    // the pair can't have moved since `simAcquireWriteIndex`. Gated on
    // `runtime_safety` so the verifying atomic load is debug-only and
    // never costs the release sim path (rule 1) — the asserts it feeds
    // are stripped in `ReleaseFast` anyway, but the `.acquire` load
    // would otherwise survive for its ordering side effect.
    if (std.debug.runtime_safety) {
        const pair = decodePair(self.published_pair.load(.acquire));
        assert(write_index != pair.prev);
        assert(write_index != pair.latest);
    }
    return &self.buffers[write_index];
}

/// Publish the snapshot at `write_index` as the new `latest`. The
/// previously-`latest` snapshot becomes the new `prev`. The slot that
/// was previously `prev` is now free for the next sim tick to write
/// into.
///
/// Memory ordering: `release` so render's `.acquire` load
/// synchronises-with this store and observes a fully-written buffer.
pub fn simPublish(self: *Snapshots, write_index: u8) void {
    assert(write_index < N_SNAPSHOTS);
    const old = decodePair(self.published_pair.load(.monotonic));
    // The slot we're publishing must be the one we picked in
    // `simAcquireWriteIndex` — i.e. not currently part of the pair.
    // Asserting positively per CLAUDE rule 11.
    assert(write_index != old.prev);
    assert(write_index != old.latest);

    const new_pair = encodePair(old.latest, write_index);
    self.published_pair.store(new_pair, .release);
}

// =============================================================================
// Render side
// =============================================================================

/// View on the two snapshots render interpolates between. Returned
/// by `renderClaim`. Pointers are stable for the lifetime of the
/// caller's frame because sim won't touch either slot until render
/// claims a *different* pair on the next frame.
///
/// NOTE: "stable for the lifetime of the caller's frame" presumes
/// the caller holds the claim for that frame — i.e. doesn't race
/// itself. The Phase 4 single-render-thread setup makes that
/// trivial.
pub const RenderView = struct {
    prev: *const WorldSnapshot,
    latest: *const WorldSnapshot,
};

/// Claim the current `(prev, latest)` pair for render. Lock-free
/// `acquire` load — sim's publish synchronises-with this read.
pub fn renderClaim(self: *const Snapshots) RenderView {
    const pair = decodePair(self.published_pair.load(.acquire));
    // `decodePair` already asserts each index < N_SNAPSHOTS; here we
    // add the pair-distinctness invariant before indexing both slots
    // (rule 11): render must see two *different* buffers to lerp.
    assert(pair.prev != pair.latest);
    assert(pair.prev < N_SNAPSHOTS);
    assert(pair.latest < N_SNAPSHOTS);
    return .{
        .prev = &self.buffers[pair.prev],
        .latest = &self.buffers[pair.latest],
    };
}

/// Compute the interpolation alpha for a render at `tick_render`
/// nanoseconds (sim time, not wall clock). Returns a value in
/// `[0, 1]` clamped — render never extrapolates.
///
/// Returns 0 when both snapshots have the same tick (the first
/// frame after init, before sim has run twice).
pub fn computeAlpha(view: RenderView, tick_render_ns: u64, tick_period_ns: u64) f32 {
    assert(tick_period_ns > 0);
    const tp = view.prev.tick;
    const tl = view.latest.tick;
    if (tp == tl) return 0.0;
    assert(tl > tp);
    // tick_render lives in nanoseconds; tick_prev / tick_latest are
    // tick indices. Convert to nanoseconds for the lerp denominator.
    const t_prev_ns: u64 = tp * tick_period_ns;
    const t_latest_ns: u64 = tl * tick_period_ns;
    if (tick_render_ns <= t_prev_ns) return 0.0;
    if (tick_render_ns >= t_latest_ns) return 1.0;
    const num: f64 = @floatFromInt(tick_render_ns - t_prev_ns);
    const den: f64 = @floatFromInt(t_latest_ns - t_prev_ns);
    return @floatCast(num / den);
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

fn freshRing() !*Snapshots {
    const r = try testing.allocator.create(Snapshots);
    snapshotsInitInPlace(r);
    return r;
}

test "Snapshots init: pair is (latest=1, prev=0); slot 2 is free for sim" {
    const r = try freshRing();
    defer testing.allocator.destroy(r);
    const pair = decodePair(r.published_pair.load(.monotonic));
    try testing.expectEqual(@as(u8, 0), pair.prev);
    try testing.expectEqual(@as(u8, 1), pair.latest);
    try testing.expectEqual(@as(u8, 2), simAcquireWriteIndex(r));
}

test "simAcquireWriteIndex returns the unique non-pair slot" {
    const r = try freshRing();
    defer testing.allocator.destroy(r);

    // Cycle through publishes; each acquire must return the slot
    // that's neither prev nor latest.
    var i: u32 = 0;
    while (i < 10) : (i += 1) {
        const wi = simAcquireWriteIndex(r);
        const pair = decodePair(r.published_pair.load(.monotonic));
        try testing.expect(wi != pair.prev);
        try testing.expect(wi != pair.latest);
        const buf = simWriteBuffer(r, wi);
        buf.tick = i + 1;
        simPublish(r, wi);
    }
}

test "simPublish rotates: old latest becomes new prev" {
    const r = try freshRing();
    defer testing.allocator.destroy(r);

    const wi = simAcquireWriteIndex(r);
    simWriteBuffer(r, wi).tick = 42;
    simPublish(r, wi);

    const pair = decodePair(r.published_pair.load(.monotonic));
    try testing.expectEqual(@as(u8, 1), pair.prev); // old latest
    try testing.expectEqual(wi, pair.latest);
}

test "renderClaim sees both prev and latest after publish" {
    const r = try freshRing();
    defer testing.allocator.destroy(r);

    const wi = simAcquireWriteIndex(r);
    const sb = simWriteBuffer(r, wi);
    sb.tick = 100;
    sb.player_count = 7;
    simPublish(r, wi);

    const view = renderClaim(r);
    try testing.expectEqual(@as(u64, 100), view.latest.tick);
    try testing.expectEqual(@as(u32, 7), view.latest.player_count);
    try testing.expectEqual(@as(u64, 0), view.prev.tick); // initial empty
}

test "computeAlpha lerps between prev.tick and latest.tick" {
    const r = try freshRing();
    defer testing.allocator.destroy(r);

    // Publish two ticks: t=10, t=20.
    const w1 = simAcquireWriteIndex(r);
    simWriteBuffer(r, w1).tick = 10;
    simPublish(r, w1);
    const w2 = simAcquireWriteIndex(r);
    simWriteBuffer(r, w2).tick = 20;
    simPublish(r, w2);

    const view = renderClaim(r);
    try testing.expectEqual(@as(u64, 10), view.prev.tick);
    try testing.expectEqual(@as(u64, 20), view.latest.tick);

    const period_ns: u64 = 1_000_000; // 1 ms — arbitrary for the test.
    // Halfway between t=10ms and t=20ms is 15ms.
    const alpha = computeAlpha(view, 15 * period_ns, period_ns);
    try testing.expectApproxEqAbs(@as(f32, 0.5), alpha, 0.001);
    // Below prev clamps to 0; above latest clamps to 1.
    try testing.expectEqual(@as(f32, 0.0), computeAlpha(view, 5 * period_ns, period_ns));
    try testing.expectEqual(@as(f32, 1.0), computeAlpha(view, 100 * period_ns, period_ns));
}

test "AudioEvent quantize/unquantize round-trips within ±1 LSB" {
    // 1.5m → 384 steps; round-trip back to 1.5m exactly.
    try testing.expectEqual(@as(i16, 384), quantizePos(1.5));
    try testing.expectApproxEqAbs(@as(f32, 1.5), unquantizePos(384), 0.001);
    // The far end of the largest field, which has to stay where it is.
    try testing.expectApproxEqAbs(@as(f32, 72), unquantizePos(quantizePos(72)), 0.004);
    // Saturation: very large values clip, not wrap.
    try testing.expectEqual(@as(i16, std.math.maxInt(i16)), quantizePos(1000.0));
    try testing.expectEqual(@as(i16, std.math.minInt(i16)), quantizePos(-1000.0));
}

test "Snapshots: 100 publish/claim cycles never violate prev != latest" {
    // Stress the encode/decode invariants under many rotations.
    // Single-threaded — the pure SPSC ordering is exercised here;
    // the cross-thread acquire/release path is exercised by the
    // Phase 4 sim-tick test (Pass 2).
    const r = try freshRing();
    defer testing.allocator.destroy(r);

    var i: u32 = 0;
    while (i < 100) : (i += 1) {
        const wi = simAcquireWriteIndex(r);
        simWriteBuffer(r, wi).tick = @as(u64, i) + 1;
        simPublish(r, wi);
        const pair = decodePair(r.published_pair.load(.monotonic));
        try testing.expect(pair.prev != pair.latest);
        try testing.expect(pair.prev < N_SNAPSHOTS);
        try testing.expect(pair.latest < N_SNAPSHOTS);
    }
}

test "PLAYER_ID sentinels: HOST and NONE are distinct and outside the slot range" {
    // Pin the sentinel ordering so a future bump to MAX_NET_PLAYERS
    // that brushes against PLAYER_ID_HOST lights up here. The
    // sentinel values themselves are documented in their
    // declarations; this test surfaces the invariant at runtime
    // for a future bump to be visible in test output.
    try testing.expect(limits.MAX_NET_PLAYERS <= PLAYER_ID_HOST);
    try testing.expect(PLAYER_ID_HOST < PLAYER_ID_NONE);
    try testing.expectEqual(@as(u8, 0xFE), PLAYER_ID_HOST);
    try testing.expectEqual(@as(u8, 0xFF), PLAYER_ID_NONE);
}

test "WorldSnapshot.player_ids: default-init is PLAYER_ID_NONE everywhere" {
    // The struct's default field initializer fills the array with
    // the "unoccupied" sentinel, so a freshly-init snapshot that
    // skips `zeroSnapshot` still has a producer-correct
    // `player_ids[]` block. Pinned because `extern struct`'s
    // behaviour around default values has changed across Zig
    // versions and we want a regression here if it ever drops the
    // defaults.
    const ws: WorldSnapshot = .{
        .tick = 0,
        .player_count = 0,
        .players = std.mem.zeroes([limits.MAX_PLAYERS]PlayerSnapshot),
        .projectile_count = 0,
        .projectiles = std.mem.zeroes([limits.MAX_PROJECTILES]ProjectileSnapshot),
        .decal_count = 0,
        .decals = std.mem.zeroes([limits.MAX_DECALS]DecalSnapshot),
        .tracer_count = 0,
        .tracers = std.mem.zeroes([limits.MAX_TRACERS]TracerSnapshot),
        .hit_spark_count = 0,
        .hit_sparks = std.mem.zeroes([limits.MAX_HIT_SPARKS]HitSparkSnapshot),
    };
    var i: u32 = 0;
    while (i < limits.MAX_PLAYERS) : (i += 1) {
        try testing.expectEqual(PLAYER_ID_NONE, ws.player_ids[i]);
    }
}

test "WorldSnapshot.player_ids: alignment fits 16-byte struct alignment" {
    // The struct's own alignment is 16 (PlayerSnapshot align), and
    // we want `player_ids` (32 bytes, align 1) to slot in without
    // forcing an awkward trailing pad. With 32 being a multiple of
    // 16 the post-array struct size remains 16-aligned naturally.
    // CLAUDE rule 21: explicit pin.
    try testing.expect(@sizeOf(WorldSnapshot) % 16 == 0);
    try testing.expectEqual(@as(u32, limits.MAX_PLAYERS), @as(u32, @sizeOf(@TypeOf(@as(WorldSnapshot, undefined).player_ids))));
}
