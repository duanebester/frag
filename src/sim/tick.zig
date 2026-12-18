//! Fixed-timestep sim tick driver — Phase 4 Pass 2 (PLAN.md §7).
//!
//! Drives the world forward at exactly `SIM_HZ = 128` ticks per
//! second, regardless of render cadence. Each tick:
//!
//!   1. Integrates motion + AABBs for every "moving collidable"
//!      entity (`Transform + Velocity + BoxBounds` archetype).
//!   2. Claims a snapshot buffer from the triple-buffered ring,
//!      writes the current world state into it, publishes.
//!
//! Render reads `(prev, latest)` and interpolates between them by
//! `alpha = (t_render - tick_prev) / (tick_latest - tick_prev)`,
//! never extrapolating (PLAN §7 Phase 4 "Done when").
//!
//! Where sim runs (Pass 2 vs the eventual shape)
//! ---------------------------------------------
//! PLAN §7 Phase 4 says sim runs "on a dedicated worker." Pass 2
//! defers that — sim runs on the calling thread (worker[0])
//! interleaved with the AppKit pump. Reasons:
//!
//!   1. Zero behaviour change for render: render is also on
//!      worker[0] in Phase 1–6 (Phase 6 introduces the display-link
//!      callback, at which point sim moves off worker[0] alongside).
//!   2. The Pass 3 budget gate — "4096 entities in < 1 ms across
//!      all P-cores" — measures *parallelism inside one tick*, not
//!      sim-vs-render concurrency. `tickOnce` calling `kick`/
//!      `waitForCounter` from worker[0] satisfies that gate;
//!      helpers steal in parallel.
//!   3. The current `EventRing` is plain non-atomic — making it
//!      cross-thread-safe is an orthogonal change we don't want to
//!      blend in here. Sim doesn't consume input in v1 (no player
//!      yet), so the ring stays main-thread-only for now.
//!
//! When Phase 6 lands the display-link split, sim moves to its own
//! pthread that registers as a JobSystem worker. The shape of
//! `tickOnce` doesn't change — only the loop that drives it.
//!
//! Substep cap (CLAUDE rule 4)
//! ---------------------------
//! `tickAdvance` runs as many ticks as fit in the elapsed wall
//! time, but caps at `MAX_SUBSTEPS_PER_FRAME = 4`. If real time
//! has run further ahead than 4 ticks (32 ms at 128 Hz — i.e. the
//! main thread paused for more than two render frames), we *skip*
//! the remaining time without ticking. Sim falls behind real time
//! but render still produces frames; the lost wall time is the
//! cost of survival under stalls (e.g. the user dragging the
//! window). Determinism (PLAN decision 11) is unaffected: replays
//! drive `tickAdvance` with synthetic times that never trigger the
//! cap.
//!
//! Determinism
//! -----------
//! Every quantity inside a tick — chunk iteration order, pair
//! iteration order, snapshot field write order — is fixed by the
//! ECS contract (Pass 1). `tickOnce` itself is a deterministic
//! function of `(world_state, dt)`; identical inputs produce
//! byte-identical published snapshots, which is the Pass 3 replay
//! gate.

const std = @import("std");
const assert = std.debug.assert;

const archetype = @import("../ecs/archetype.zig");
const audio_event_ring = @import("../audio/event_ring.zig");
const accel = @import("../core/bvh.zig");
const components = @import("components.zig");
const decal = @import("decal_ring.zig");
const hit_spark = @import("hit_spark_ring.zig");
const vitals = @import("health.zig");
const input_log = @import("input_history.zig");
const input_state = @import("../game/input_state.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const peers = @import("peer_players.zig");
const pose_history = @import("player_history.zig");
const pawn = @import("../game/player.zig");
// Milestone 1 — the pure deathmatch leaf (frag/death table, phase
// enum, `nextPhase` state machine). Imported downward (rank 2);
// the field `self.match` of type `match.MatchState` lives in the
// rank-3 `SimState` here, and the `sim/systems/match.zig` referee
// owns the per-tick wiring (round reset + victory check).
const match = @import("../game/match.zig");
const snapshot = @import("../core/snapshot.zig");
const tracer = @import("tracer_ring.zig");
const weapons = @import("weapons.zig");

// Per-tick systems extracted from this driver. `tickOnce` is the
// orchestrator that calls into these in a fixed order; the ordering
// is determinism-critical (PLAN decision 11) and is the single place
// it is encoded. Each system imports this module back for `SimState`
// (a file-level import cycle Zig resolves lazily — the systems only
// name `tick.SimState` inside fn bodies).
const movement = @import("systems/movement.zig");
const snapshot_write = @import("systems/snapshot_write.zig");
const peer_input = @import("systems/peer_input.zig");
const lagcomp = @import("systems/lagcomp.zig");
const damage = @import("systems/damage.zig");
const respawn = @import("systems/respawn.zig");
// Milestone 1 — the match "referee": the `SimState`-aware driver that
// advances the phase clock, stamps the winner, and runs the round
// reset. Named for what it does (a synonym for the bare `match`
// module above, which the field `self.match` already claims —
// CLAUDE rule 9: pick a distinct domain noun on collision).
const referee = @import("systems/match.zig");

// =============================================================================
// Constants
// =============================================================================

/// Tick period in nanoseconds. `SIM_HZ = 128` → 7_812_500 ns.
/// Computed as integer division so the value is exact (1 GHz / 128
/// is exactly representable; we'd lose precision floating it).
pub const TICK_PERIOD_NS: u64 = std.time.ns_per_s / limits.SIM_HZ;

/// Tick period in seconds, as `f32`. Used by `integrate_motion` and
/// `integrate_aabbs`. `1 / 128 = 0.0078125`, which is exact in
/// IEEE 754 because 128 is a power of two — so substep arithmetic
/// is bitwise-identical across runs (decision 11).
pub const TICK_PERIOD_S: f32 = 1.0 / @as(f32, @floatFromInt(limits.SIM_HZ));

comptime {
    // Pinned exact value; a future SIM_HZ change is a code-review
    // event because the substep budget downstream is sized for it.
    assert(TICK_PERIOD_NS == 7_812_500);
    assert(TICK_PERIOD_S == 1.0 / 128.0);
}

// =============================================================================
// SimState
// =============================================================================

/// Mutable state carried by the sim across ticks. Heap-allocated by
/// the engine (it's small — a few pointers + counters — but lives
/// alongside the larger World/Snapshots).
///
/// Field ordering (CLAUDE rule 9): the three big pointers that are
/// set once and never mutated come first; the per-tick counters
/// follow, grouped by what changes together.
pub const SimState = struct {
    // Set-once pointers.
    world: *archetype.World,
    snapshots: *snapshot.Snapshots,
    ids: components.Ids,

    /// Static-level BVH used by the player's capsule sweep (Pass 7.2)
    /// and Pass 7.3's hitscan. Borrowed; the engine owns the
    /// allocation. Empty (`tri_count == 0`) is a valid value — it
    /// short-circuits `capsule.moveAndSlide` to the no-collision
    /// pass-through. The replay determinism harness uses the real
    /// box-map BVH so its player path is bit-for-bit identical to
    /// the engine's.
    bvh: *const accel.Bvh,

    /// Local player capsule. Pass 7.1 owns one instance inline
    /// (single-player only); Phase 8 will move this into the ECS
    /// keyed by network entity id, sharing layout with
    /// `WorldSnapshot.players[]`. Pinned 64 B — one cache line,
    /// fits comfortably inside `SimState`.
    player: pawn.Player,

    /// Local player's weapon (Pass 7.3). Pinned 16 B inline. The
    /// engine never spawns a second weapon today; Phase 8 will move
    /// per-player weapons into the ECS keyed by network entity id.
    weapon: weapons.Weapon,

    /// Pass 8.7.10 — per-player HP table + respawn timing.
    /// Inlined (~360 B) for the same reason `weapon` is inlined:
    /// small, single-owner, mutated on every tick that has a
    /// peer-vs-peer hit. Indexed by `health.HOST_INDEX` for the
    /// local player and by peer connection-slot index for peers.
    /// In offline / client / test modes nothing ever fires a
    /// `.capsule` hit, so the table stays at `MAX_HP` across
    /// every slot — bit-for-bit identical snapshot output to
    /// Pass 8.7.9 (the determinism replay gate).
    health: vitals.HealthState,

    /// Milestone 1 — frag-limit deathmatch state: per-slot frag/death
    /// table, the phase clock (`warmup`/`live`/`over`), and the frag
    /// limit. Inlined (~140 B) beside `health` because the two are
    /// touched together on the kill chokepoint: a `.killed`
    /// `DamageOutcome` from `health` feeds `match.recordFrag` in the
    /// same breath (`sim/systems/damage.zig`). Keyed by the same
    /// health-slot index as `health`, so a frag row aligns with its
    /// HP row. In headless modes (replay / soak / tests) it advances
    /// the phase clock but never serialises into the snapshot, so the
    /// determinism replay gate is unaffected (§8 of the milestone doc).
    match: match.MatchState,

    /// Static-level decal ring (Pass 7.3). Borrowed pointer; the
    /// engine heap-allocates the 24 KB ring once at startup and
    /// hands the pointer in. Each tick, `weapons.update` may push
    /// onto it; `writeSnapshot` copies the live entries into the
    /// per-tick `WorldSnapshot.decals[]`.
    decal_ring: *decal.DecalRing,

    /// Static-level tracer ring (Pass 7.4). Borrowed pointer; the
    /// engine heap-allocates the ~6 KB ring once at startup. Each
    /// fired shot pushes one tracer; `writeSnapshot` copies live
    /// entries into the per-tick `WorldSnapshot.tracers[]`. The FX
    /// render pass fades them by age and skips entries older than
    /// `FX_TRACER_LIFETIME_TICKS`.
    tracer_ring: *tracer.TracerRing,

    /// Opponent hit-spark ring — the body-hit complement to
    /// `decal_ring`. `null` everywhere except the rendering engine
    /// (offline / soak / replay / tests never draw FX, so they skip
    /// the ~3 KiB allocation and leave this null). Attached via
    /// `simAttachHitSparkRing` after `simInitInPlace`. When set,
    /// `tickOnce` hands it to the *local* player's `weapons.update`
    /// only — a connecting `.capsule` shot pushes one spark, and
    /// `writeSnapshot` copies the live sparks into
    /// `WorldSnapshot.hit_sparks[]`. The peer/bot fire path never
    /// receives it, so a bot hitting the host can't park a flash in
    /// front of the host camera. CLAUDE rule 10: shrink scope — the
    /// pointer exists only where it's drawn.
    hit_spark_ring: ?*hit_spark.HitSparkRing,

    /// Accepted capsule hits, for a checker to validate (the VOPR).
    /// Null everywhere else. Attached via `simAttachHitLog`; written
    /// by `damage.applyDamageFromCapsuleHit`, the one place every
    /// host, peer, and bot hit passes through.
    hit_log: ?*damage.HitLog,

    /// Lock-free SPSC ring of audio events (Pass 7.5.1). Borrowed
    /// pointer; the engine heap-allocates the 12 KiB ring once at
    /// startup. Sim is the sole producer (writes happen here in
    /// `tickOnce`); the CoreAudio render callback's mixer is the
    /// sole consumer. Decoupled from the snapshot ring so events
    /// fired on a tick that's followed by another tick within one
    /// audio polling interval are never overwritten — the bug that
    /// motivated the refactor ("sound misses on rapid fire").
    audio_events: *audio_event_ring.AudioEventRing,

    /// Per-peer Player simulation state (Pass 8.7.2). `null` in
    /// offline + client modes; the engine wires this in server mode
    /// via `simAttachPeerPlayers` after `simInitInPlace`. When set,
    /// `tickOnce` walks active slots after the local player update
    /// and `writeSnapshot` packs active slots into
    /// `players[1..player_count]`.
    ///
    /// Optional rather than always-present because (a) test rigs
    /// shouldn't have to allocate a 3.3 KiB struct they never use,
    /// and (b) the offline path can stay bit-for-bit identical to
    /// Pass 7 without a sentinel "empty" `PeerPlayers`. CLAUDE
    /// rule 10: shrink scope — the pointer is only set when needed.
    peer_players: ?*peers.PeerPlayers,

    /// Per-peer input lookup callback (Pass 8.7.2). `null` unless
    /// the engine wired it (server mode only). When non-null,
    /// `tickOnce` invokes `lookup(ctx, slot, tick_index)` for each
    /// active peer slot to fetch that tick's `FrameCommand`; on
    /// `null` return (UDP drop, out-of-order arrival, peer
    /// stalled) sim falls back to the cached `last_input_cmd[slot]`.
    ///
    /// The pair `(peer_input_ctx, peer_input_lookup)` is set/cleared
    /// atomically by `simAttachPeerPlayers`. Asserted in pairs at
    /// the call site — either both are null or both are non-null,
    /// never one without the other.
    peer_input_ctx: ?*anyopaque,
    peer_input_lookup: ?PeerInputLookupFn,

    /// Respawn delay applied to active *peer* slots in
    /// `applyRespawns`. Defaults to `health.RESPAWN_DELAY_TICKS`
    /// (the human 4 s) so server / client / test paths are
    /// unchanged. The engine overrides it to
    /// `health.BOT_RESPAWN_DELAY_TICKS` (3 s) in offline `--bots`
    /// mode so AI opponents come back quickly and stay in the
    /// fight. The host always uses `RESPAWN_DELAY_TICKS`
    /// regardless — it is resolved separately in `applyRespawns`.
    peer_respawn_delay_ticks: u32,

    /// Client-side input + predicted-state history (Pass 8.7.3).
    /// `null` in server, offline, and test modes — only the client
    /// builds prediction history because only the client predicts
    /// (the server *is* authoritative; it has nothing to predict
    /// against). The engine wires this via `simAttachInputHistory`
    /// in client mode after `simInitInPlace`.
    ///
    /// When non-null, `tickOnce` records `(tick_index, cmd, player)`
    /// at the end of each tick (after `pawn.update` has run)
    /// so the reconciler can compare predicted vs. authoritative
    /// state when a server snapshot lands. The record skips
    /// `tick_index == 0` to preserve the ring's empty-slot
    /// sentinel.
    ///
    /// Optional rather than always-present because (a) test rigs
    /// shouldn't have to allocate a 7 KiB struct they never use,
    /// and (b) keeping the offline path bit-for-bit identical to
    /// Pass 7 simplifies the determinism replay harness — it
    /// builds a sim without a history attached and verifies the
    /// same byte-identical output. CLAUDE rule 10: shrink scope.
    input_history: ?*input_log.InputHistory,

    /// Per-tick server-side capsule history ring (Pass 8.7.6).
    /// `null` in client, offline, and test modes — only the
    /// server records, because the lag-comp rewind it feeds is
    /// server-only (the client never re-runs another player's
    /// hitscan). The engine wires this via
    /// `simAttachPlayerHistory` in server mode after
    /// `simInitInPlace`.
    ///
    /// When non-null, `tickOnce` records the just-published
    /// snapshot's player block keyed by `tick_index` (the same
    /// key the wire encoder uses), so a future client report of
    /// "I fired against the state I saw on tick T" lands on a
    /// byte-identical record on the server side. The recorder
    /// skips `tick_index == 0` to preserve the ring's empty-slot
    /// sentinel (mirroring `input_history`).
    ///
    /// Optional rather than always-present because (a) the ring
    /// is ~262 KiB and a test rig that never lag-comps shouldn't
    /// pay that, (b) the offline / client paths stay bit-for-bit
    /// identical to Pass 8.7.5 — `tickOnce`'s recording short-
    /// circuit on null is the single guard, no extra branches
    /// elsewhere.
    player_history: ?*pose_history.PlayerHistory,

    /// Hit-feedback #1 — cumulative count of the *local* player's
    /// shots that connected with an opponent `.capsule` volume.
    /// Bumped in `tickOnce` whenever the host's `weapons.update`
    /// reports `last_shot_kind == .capsule`; the peer/bot fire path
    /// never touches it, so a bot hitting the host can't raise the
    /// host's hit-marker (the same locality the hit-spark ring
    /// enforces). Monotonically non-decreasing for the whole
    /// session — unlike `Weapon.shots_fired`, respawn does NOT zero
    /// it (it lives in `SimState`, not the `Weapon` that
    /// `respawnHost` re-inits), so the render watcher only ever
    /// sees "unchanged" or "increased".
    ///
    /// Why this is determinism-safe: it's an ordinary tick output,
    /// a pure function of the same `(weapon, cmd, player, bvh,
    /// capsules)` the trace already runs on. Headless callers
    /// (replay / soak / tests) drive `cmd.fire = 0`, so no
    /// `.capsule` hit ever lands and the counter stays 0 — the
    /// per-tick fingerprint (which hashes the snapshot + world,
    /// not this scalar) is unaffected either way. The *decay* of
    /// the marker is render-side only (`Engine.last_hit_ns`),
    /// exactly like the muzzle flash off `shots_fired`.
    host_capsule_hits_landed: u32,

    /// Hit-feedback #1 — body region of the most-recent local
    /// connect, so the render side can pick the headshot vs body
    /// hit-marker variant. Only meaningful alongside an increase in
    /// `host_capsule_hits_landed`; defaults to `.body` and is
    /// inert on every no-connect tick (CLAUDE rule 21).
    host_last_hit_region: weapons.HitRegion,

    // Per-tick state.
    /// Sim's monotonic tick index. Starts at 0; incremented after
    /// each `tickOnce` returns. The published snapshot's `tick`
    /// field is set from this *before* increment, so the first
    /// published snapshot has tick=0.
    tick_index: u64,

    /// Wall-clock anchor for the fixed-timestep accumulator. ns
    /// since clock-init epoch (mach time, see `platform/clock.zig`).
    /// Set on the first `tickAdvance` call, advanced by exactly
    /// `TICK_PERIOD_NS` on each tick that runs.
    last_tick_ns: u64,

    /// Whether `last_tick_ns` has been seeded. The first
    /// `tickAdvance` call seeds it without running a tick (we don't
    /// know how long the engine took to start up; charging that
    /// time to sim would emit a giant first-frame substep).
    initialised: bool,
};

// =============================================================================
// Init
// =============================================================================

/// Signature for the per-peer input lookup callback the engine
/// hands to sim in server mode. `ctx` is the opaque pointer the
/// engine registered alongside the callback (typically the
/// `*NetState` adapter); `slot` is the net connection slot
/// (== peer-players slot, identity mapping); `tick` is the sim
/// tick whose input we want to apply (in v1 this is sim's
/// `tick_index` at the moment `tickOnce` runs).
///
/// Returns `null` when the input ring has no entry for that tick.
/// Sim's apply path treats that as "carry the last seen input
/// forward" — see `applyPeerInputs`.
pub const PeerInputLookupFn = *const fn (
    ctx: *anyopaque,
    slot: u32,
    tick: u64,
) ?input_state.FrameCommand;

/// Initialise a sim state in place. Out-pointer per CLAUDE rule 13.
/// Caller owns the `world`, `snapshots`, `ids`, and the three rings
/// — sim does not take ownership, only borrows the pointers for its
/// lifetime.
///
/// `spawn_xy` is the floor-level (x, y) at which to place the
/// player capsule (the engine reads this from the box map's
/// spawn 0). `spawn_yaw` is the initial yaw — a positive value
/// rotates the player's facing direction CCW around +Z (looking
/// down). Pass 0 to face +X.
///
/// Pass 8.7.2: the peer-players surface is *not* attached here —
/// the engine calls `simAttachPeerPlayers` after this returns in
/// server mode. Test rigs and the replay harness skip the attach,
/// leaving `peer_players` and the lookup callback null. The
/// `tickOnce` loop short-circuits on null, so non-server callers
/// see bit-for-bit identical behaviour to Pass 7.
pub fn simInitInPlace(
    self: *SimState,
    world: *archetype.World,
    snapshots: *snapshot.Snapshots,
    ids: components.Ids,
    bvh: *const accel.Bvh,
    decal_ring: *decal.DecalRing,
    tracer_ring: *tracer.TracerRing,
    audio_events: *audio_event_ring.AudioEventRing,
    spawn_xy: math.Vec3,
    spawn_yaw: f32,
) void {
    self.world = world;
    self.snapshots = snapshots;
    self.ids = ids;
    self.bvh = bvh;
    self.decal_ring = decal_ring;
    self.tracer_ring = tracer_ring;
    self.audio_events = audio_events;
    pawn.initInPlace(&self.player, spawn_xy, spawn_yaw);
    weapons.initInPlace(&self.weapon);
    // Pass 8.7.10 — every slot starts at MAX_HP. In offline /
    // client / test modes nothing ever fires a `.capsule` hit so
    // the table stays at MAX_HP forever, which keeps the snapshot
    // writer's `health` field bit-for-bit identical to the pre-
    // 8.7.10 hardcoded `100`.
    vitals.healthInitInPlace(&self.health);
    // Milestone 1 — start the match in `.warmup` at tick 0 with a
    // zeroed frag/death table and the default frag limit. `tick_index`
    // is also 0 here, so the warmup clock measures from the first
    // tick. Headless callers advance the clock but never score (no
    // `.capsule` kill ever lands under `cmd.fire = 0`), so the match
    // stays in warmup→live with an all-zero table — the snapshot
    // writer never reads `match`, keeping the replay gate byte-stable.
    self.match.initInPlace(limits.MATCH_FRAG_LIMIT_DEFAULT, 0);
    // Pass 8.7.2 fields default to "no peer players" — the engine
    // attaches the trio explicitly in server mode. Null trio is
    // the offline / client / test path.
    self.peer_players = null;
    self.peer_input_ctx = null;
    self.peer_input_lookup = null;
    // Default to the human respawn cadence; the engine overrides
    // this for offline bot peers via direct field assignment
    // after attaching the bot lookup. CLAUDE rule 19.
    self.peer_respawn_delay_ticks = vitals.RESPAWN_DELAY_TICKS;
    // Pass 8.7.3 — client wires this via `simAttachInputHistory`
    // after `simInitInPlace`. Server / offline / test paths leave
    // it null and skip the per-tick record.
    self.input_history = null;
    // Pass 8.7.6 — server wires this via `simAttachPlayerHistory`
    // after `simInitInPlace`. Client / offline / test paths leave
    // it null and skip the per-tick capsule record.
    self.player_history = null;
    // Opponent hit-spark FX ring — only the rendering engine
    // attaches one (via `simAttachHitSparkRing`). Null here keeps
    // headless callers (replay / soak / tests) byte-identical:
    // `weapons.update` skips the spark push when the ring is null,
    // and `writeSnapshot` writes `hit_spark_count = 0`.
    self.hit_spark_ring = null;
    self.hit_log = null;
    // Hit-feedback #1 — local-player connect counter starts at 0 so
    // the render watcher's first observation is a clean baseline,
    // and stays 0 across every headless run (no `.capsule` hit ever
    // lands under `cmd.fire = 0`), preserving the determinism gate.
    self.host_capsule_hits_landed = 0;
    self.host_last_hit_region = .body;
    self.tick_index = 0;
    self.last_tick_ns = 0;
    self.initialised = false;
}

/// Attach the per-peer simulation surface. Called by the engine
/// once after `simInitInPlace`, only in server mode. Detach by
/// passing `null` for both `ctx` and `lookup` (the engine never
/// detaches in v1, but the symmetric API matches the existing
/// `mouse.capture` / `mouse.release` shape).
///
/// Asserts the pair invariant: both `ctx` and `lookup` must be
/// null, or both non-null. A half-attached pair would either
/// crash on the first lookup (null `ctx` deref) or leak the
/// lookup pointer past the lifetime of the context it points at.
/// CLAUDE rule 3: two paired assertions enforce the invariant
/// at the attach site so the consumer in `applyPeerInputs` only
/// needs to test the non-null branch.
///
/// CLAUDE rule 5: 16 lines.
pub fn simAttachPeerPlayers(
    self: *SimState,
    peer_players: ?*peers.PeerPlayers,
    ctx: ?*anyopaque,
    lookup: ?PeerInputLookupFn,
) void {
    // Both-or-neither invariant on the (ctx, lookup) pair.
    if (ctx == null) assert(lookup == null);
    if (lookup == null) assert(ctx == null);

    self.peer_players = peer_players;
    self.peer_input_ctx = ctx;
    self.peer_input_lookup = lookup;
}

/// Attach (or detach) the client-side input history ring. Called
/// by the engine once after `simInitInPlace`, only in client mode.
/// Pass `null` to detach (the engine never detaches in v1, but the
/// symmetric API matches `simAttachPeerPlayers`).
///
/// No additional invariant beyond "borrowed pointer is live until
/// detach." The ring is single-writer (this sim) and single-reader
/// (the reconciler in `net/reconcile.zig`), both on the main
/// thread — no atomics required.
///
/// CLAUDE rule 5: 8 lines.
pub fn simAttachInputHistory(
    self: *SimState,
    history: ?*input_log.InputHistory,
) void {
    self.input_history = history;
    // Post: subsequent reads see what we just stored. Asserted
    // positively per CLAUDE rule 11.
    assert(self.input_history == history);
}

/// Attach (or detach) the server-side player capsule history
/// ring. Called by the engine once after `simInitInPlace`, only
/// in server mode. Pass `null` to detach (the engine never
/// detaches in v1, but the symmetric API matches the other
/// attach helpers).
///
/// No additional invariant beyond "borrowed pointer is live
/// until detach." The ring is single-writer (this sim) and
/// single-reader (the future lag-comp rewind in
/// `weapons.update`), both on the main thread — no atomics
/// required.
///
/// CLAUDE rule 5: 8 lines.
pub fn simAttachPlayerHistory(
    self: *SimState,
    history: ?*pose_history.PlayerHistory,
) void {
    self.player_history = history;
    // Post: subsequent reads see what we just stored. Asserted
    // positively per CLAUDE rule 11.
    assert(self.player_history == history);
}

/// Attach (or detach) the opponent hit-spark FX ring. Called by
/// the engine once after `simInitInPlace`; headless callers
/// (replay / soak / tests) leave it null. Pass `null` to detach
/// (the engine never detaches in v1, but the symmetric API
/// matches the other attach helpers).
///
/// Borrowed pointer, live until detach. Single-writer (this sim,
/// from the local player's `weapons.update`) and single-reader
/// (the snapshot writer copying into `WorldSnapshot.hit_sparks[]`),
/// both on the main thread — no atomics required.
///
/// CLAUDE rule 5: 8 lines.
pub fn simAttachHitSparkRing(
    self: *SimState,
    ring: ?*hit_spark.HitSparkRing,
) void {
    self.hit_spark_ring = ring;
    // Post: subsequent reads see what we just stored. Asserted
    // positively per CLAUDE rule 11.
    assert(self.hit_spark_ring == ring);
}

/// Attach (or detach, with null) the accepted-hit log. The reader
/// clears `count` after each tick; sim only appends.
pub fn simAttachHitLog(self: *SimState, log: ?*damage.HitLog) void {
    if (log) |l| assert(l.count == 0);
    self.hit_log = log;
    assert(self.hit_log == log);
}

// =============================================================================
// Per-tick step
// =============================================================================

/// Build the command that actually drives the local player this
/// tick from the raw input and the host's liveness. A live host
/// passes its input through untouched; a dead host is frozen --
/// every control axis zeroed -- so the corpse can't walk, jump,
/// look, or shoot during the respawn window. The non-input
/// carry-along fields (`view_tick`, padding) survive so the wire /
/// history shape stays byte-stable.
///
/// Pure function of `(raw, host_alive)` (CLAUDE rule 20): no
/// `self`, no hidden state, so the live tick and the client
/// reconciler's replay path can agree on the same frozen command.
/// Passed `*const` because `FrameCommand` is 32 B (CLAUDE rule 13).
///
/// `pub` solely so the liveness-freeze unit tests can drive it
/// directly from `tick_test.zig` (CLAUDE rule 24 split). It is not
/// part of the driver's call surface — `tickOnce` is the only
/// production caller, and it calls it as a file-local helper.
pub fn hostCommandForLiveness(
    raw: *const input_state.FrameCommand,
    host_alive: bool,
) input_state.FrameCommand {
    var out = raw.*;
    if (host_alive) {
        // Live: pure pass-through. The blatantly-true assert
        // documents that invariant (CLAUDE rule 16).
        assert(out.move_forward == raw.move_forward);
        return out;
    }
    // Dead: strip all body control.
    out.move_forward = 0;
    out.move_right = 0;
    out.jump = 0;
    out.fire = 0;
    out.mouse_delta_x = 0;
    out.mouse_delta_y = 0;
    // Negative space (CLAUDE rule 11): the carry-along fields are
    // untouched so `input_history` / the wire codec stay stable.
    assert(out.view_tick == raw.view_tick);
    return out;
}

/// Build the host's live-fire capsule targets for this tick, gated
/// on "the host may actually fire". Returns the count written into
/// `out`; 0 when the host can't fire (dead, no trigger, or on
/// cooldown), leaving the array untouched so `weapons.update` falls
/// through to the Pass 7.3 world-only hitscan.
///
/// The `<= 1` cooldown bound matches `weapons.update`'s post-
/// decrement `cooldown == 0` resolution: the decrement runs before
/// the fire gate, so entry values of 0 and 1 both fire this tick.
/// `host_cmd.fire` is already zeroed when the host is dead, so the
/// `host_alive` term is redundant but kept as an explicit gate
/// (CLAUDE rule 19). CLAUDE rule 8: control-plane gate up front, the
/// data-plane capsule build runs only when the host actually fires
/// — peers walking around without host fire pay zero. Extracted from
/// `tickOnce` to keep the orchestrator scannable (CLAUDE rule 5).
fn packHostFireCapsules(
    self: *SimState,
    host_alive: bool,
    host_cmd: *const input_state.FrameCommand,
    out: *[limits.MAX_HIT_CAPSULES]weapons.CapsuleTarget,
) u32 {
    const host_may_fire = host_alive and
        host_cmd.fire > 0.5 and
        self.weapon.fire_cooldown_ticks <= 1;
    // A corpse never builds fire targets: the death-freeze zeroed
    // `host_cmd.fire`, so `host_may_fire` implies `host_alive`.
    // CLAUDE rule 3: assert the implication (rule 11: positive form).
    if (host_may_fire) assert(host_alive);
    if (!host_may_fire) return 0;

    const count = lagcomp.packLivePeerCapsules(self, out);
    assert(count <= limits.MAX_HIT_CAPSULES);
    return count;
}

/// Run a single fixed-timestep tick.
///
/// Public so tests and the Pass 3 determinism harness can drive sim
/// without going through `tickAdvance`'s wall-clock path. Production
/// callers use `tickAdvance`.
///
/// Pre/post-conditions:
///   * Pre: every "moving collidable" archetype contains at least
///     `Transform + Velocity + BoxBounds`. Asserted by
///     `componentArrayT` inside the chunk callback.
///   * Post: a fresh snapshot is published (visible to render),
///     and `tick_index` has incremented by 1.
pub fn tickOnce(self: *SimState, dt_seconds: f32, cmd: *const input_state.FrameCommand) void {
    assert(dt_seconds > 0.0);
    // Two assertions per CLAUDE rule 3: (1) sane absolute upper
    // bound, (2) the substep budget never exceeded.
    assert(dt_seconds <= TICK_PERIOD_S * @as(f32, @floatFromInt(limits.MAX_SUBSTEPS_PER_FRAME)));

    // Pass 8.7.10 — walk the health table at the top of the tick
    // and respawn any slot whose death-tick + delay has elapsed.
    // Done first so this tick's player / peer input applies to
    // the freshly-respawned pose (and so the snapshot writer sees
    // the post-respawn state on the same tick). No-op in offline
    // / client / test modes where the health table stays at full
    // HP across every slot.
    respawn.applyRespawns(self);

    // Pass 7.7 follow-up (death freeze) — resolve the host's
    // liveness once, up front, and gate this tick's local input on
    // it. A dead host loses *all* body control: no movement, no
    // jump, no look, no fire (Halo / CS strip body control on
    // death; we mirror that). Gravity still runs through
    // `pawn.update`, so the corpse settles to the floor
    // rather than freezing mid-air, and `applyRespawns` (above)
    // restores control once the respawn delay elapses.
    //
    // The freeze is baked into the FrameCommand here -- *not*
    // hidden inside `pawn.update` -- because the client
    // reconciler (`net/reconcile.zig`) replays `pawn.update`
    // straight from `input_history`. If the command in the ring
    // still carried live movement, a replay would re-animate the
    // corpse and diverge from authoritative state. Recording
    // `host_cmd` (below) keeps the ring consistent with what
    // actually drove the capsule. CLAUDE rule 11: positive form
    // ("alive drives input").
    //
    // Milestone 1 — the freeze now also covers the post-victory
    // scoreboard. While the round is in play (`.warmup` countdown or
    // `.live`) input drives the pawn exactly as before; during `.over`
    // the host is frozen the same way a corpse is, so the player can't
    // run around behind the scoreboard. Warmup deliberately stays
    // live — players load in and move during the countdown, only
    // *scoring* is frozen (gated separately at the kill chokepoint in
    // `sim/systems/damage.zig`). Stated positively over a `!= .over`
    // negation via a total switch (CLAUDE rule 11).
    const host_alive = vitals.isAlive(&self.health, vitals.HOST_INDEX);
    const round_in_play = switch (self.match.phase) {
        .warmup, .live => true,
        .over => false,
    };
    const host_drives_input = host_alive and round_in_play;
    const host_cmd = hostCommandForLiveness(cmd, host_drives_input);

    // Player update first — the camera pose lives in the snapshot,
    // so the player must be advanced before `writeSnapshot` runs.
    // Order against the ECS integration is irrelevant in Pass 7.2
    // (the player's capsule sweep tests the static BVH only — the
    // moving-collidable archetype isn't part of that mesh).
    pawn.update(&self.player, &host_cmd, dt_seconds, self.bvh);

    // Pass 8.7.2 — advance every active peer player. No-op when
    // sim isn't attached to a `PeerPlayers` (offline / client /
    // tests). The apply path uses this tick's index to look up
    // each peer's input from its server-side ring; missing inputs
    // fall back to the per-slot `last_input_cmd` so a one-tick
    // UDP drop doesn't freeze the peer mid-stride. Done after
    // the local player update so the snapshot writer sees both
    // populated in the same step, and *before* the ECS
    // integration so a future shared-archetype pass that puts
    // peer players + projectiles in the same chunk integrates
    // them in one swing.
    peer_input.applyPeerInputs(self, dt_seconds);

    // Weapon next, after the player so the eye + look direction
    // reflect this tick's camera pose. `weapon_out` is a stack
    // value — the audio events live for the duration of
    // `writeSnapshot` only, then get copied into the snapshot's
    // ring under the snapshot writer's eyes.
    //
    // Pass 8.7.10 — the host's fire now resolves against the
    // *live* peer capsules (no rewind: the host's view IS the
    // authoritative state). Build the capsule array only when
    // the host may actually fire this tick — gated on the same
    // `(fire bit) and (cooldown == 0)` invariant `weapons.update`
    // would apply internally, so peers walking around without
    // host fire pay zero. CLAUDE rule 8: control plane gate +
    // tight data plane.
    //
    // Pass 7.7 follow-up — the death freeze above already zeroed
    // `host_cmd.fire` when the host is dead, so `weapons.update`
    // sees a clean "no trigger" command from a corpse. The gate
    // lives at the gameplay boundary (the FrameCommand) rather
    // than inside `weapons.update` so the weapon module stays a
    // pure function of `(weapon, cmd, player)` — tests don't need
    // to know about HP. Three load-bearing effects of the
    // fire-freeze:
    //   * `shots_fired` stops climbing during the dead window
    //     (otherwise it would drift up at ~9.85 Hz under held
    //     LMB and confuse render's `last_observed_shots_fired`
    //     watcher across the respawn boundary).
    //   * No tracer / decal / audio events are emitted from a
    //     corpse — the snapshot writer sees a clean "no shot"
    //     state and the FX pass renders nothing for this slot.
    //   * `event_flags` still gets cleared inside `weapons.update`'s
    //     entry path (it always clears on entry, fire or not),
    //     so a stale `FIRED_THIS_TICK` bit can't survive the
    //     death moment.
    // CLAUDE rule 11: positive form ("alive can fire").
    var host_capsules: [limits.MAX_HIT_CAPSULES]weapons.CapsuleTarget = undefined;
    const host_capsule_count = packHostFireCapsules(self, host_alive, &host_cmd, &host_capsules);

    var weapon_out: weapons.UpdateOutputs = undefined;
    weapons.update(
        &self.weapon,
        .{
            .player = &self.player,
            .cmd = &host_cmd,
            .bvh = self.bvh,
            .tick_index = self.tick_index,
            .capsules = host_capsules[0..host_capsule_count],
        },
        .{
            .decals = self.decal_ring,
            .tracers = self.tracer_ring,
            // Local player's fire only — a connecting `.capsule`
            // shot flashes a spark on the opponent. `null` in
            // headless modes (no FX drawn), in which case
            // `weapons.update` skips the push. The peer/bot fire
            // path (`peer_input.applyOnePeerInput`) deliberately
            // omits this so a bot hitting the host never parks a
            // flash on the host camera.
            .hit_sparks = self.hit_spark_ring,
        },
        &weapon_out,
    );
    // Pass 8.7.10 — apply damage from the host's shot, if it
    // landed on a peer capsule. The firer's id for damage
    // attribution is `PLAYER_ID_HOST` (sim's local player is the
    // host slot in `health`'s table; host can never hit itself
    // because `packLivePeerCapsules` walks only peer slots).
    // When dead the `host_cmd.fire = 0` override above leaves
    // `last_shot_kind == .miss`, so the call is a no-op.
    damage.applyDamageFromCapsuleHit(self, snapshot.PLAYER_ID_HOST, &weapon_out);

    // Hit-feedback #1 — record the local player's connect for the
    // render-side hit-marker. This is the *only* write site, and it
    // reads the host's own `weapon_out`, so the locality property
    // ("a bot shooting the host must never raise the host marker")
    // falls out for free: peer fire resolves in
    // `peer_input.applyOnePeerInput` against a separate `weapon_out`
    // that never reaches here. Gate on `.capsule` (an opponent
    // body/head connect) — `.world` wall hits and `.miss` leave the
    // counter untouched, mirroring the hit-spark trigger exactly.
    // CLAUDE rule 11: positive form on the connect.
    if (weapon_out.last_shot_kind == .capsule) {
        self.host_capsule_hits_landed +%= 1;
        self.host_last_hit_region = weapon_out.last_shot_region;

        // Hit-feedback #2 (hitsound) — same connect fact, second
        // channel. Retarget the host's own impact event from the
        // generic positional wall-thunk to a centred enemy-hit
        // confirm (body vs head → distinct pitch) before
        // `pushAudioEvents` drains `weapon_out` into the ring below.
        // Host-only by construction (this site reads the host's
        // `weapon_out`; peer fire resolves against a separate one in
        // `peer_input.applyOnePeerInput` that never reaches here), so
        // a bot shooting the host can't raise the host's confirm —
        // the same locality the hit-marker counter above enforces.
        // Centred on the host's own capsule centre (= the mixer's
        // listener position) so the confirm reads at full gain even
        // for a distant headshot. CLAUDE rule 11: positive form on
        // the connect.
        weapons.retargetHostHitConfirm(&weapon_out, self.player.position);
    }

    // Milestone 1 — advance the match phase clock now that *every*
    // kill this tick has been attributed (peer/bot fire resolved in
    // `applyPeerInputs` above, host fire in `applyDamageFromCapsuleHit`
    // just now). Done before the snapshot acquire so the published
    // snapshot reflects this tick's match state, and after damage so a
    // limit-reaching kill flips `.live → .over` on the same tick it
    // landed. O(1) bookkeeping on the common tick; the round reset on
    // the `.over → .warmup` edge is the only heavier path (re-poses
    // every slot, rare). No-op for the snapshot bytes — `match` is
    // never serialised — so the replay determinism gate is untouched.
    referee.advance(self);

    movement.integrateMovingCollidables(self.world, self.ids, dt_seconds);

    // Push this tick's audio events into the ring BEFORE the
    // snapshot publish. The ring is independent of the snapshot's
    // `published_pair`, but pushing first keeps the ordering
    // predictable: by the time render observes a snapshot at
    // tick T, every audio event with `tick_emitted == T` is
    // already drainable by the audio thread. The audio thread
    // doesn't actually wait for the snapshot — it polls the ring
    // every CoreAudio callback (~5–10 ms) regardless — but the
    // visible cause-and-effect of "snapshot says firing, audio
    // got fire event" is preserved for diagnostic clarity.
    pushAudioEvents(self.audio_events, &weapon_out);

    // Claim → write → publish. The release-store inside `simPublish`
    // is what makes the buffer visible to render under acquire.
    const write_index = snapshot.simAcquireWriteIndex(self.snapshots);
    const buf = snapshot.simWriteBuffer(self.snapshots, write_index);
    snapshot_write.writeSnapshot(self, buf, &weapon_out);
    snapshot.simPublish(self.snapshots, write_index);

    // Pass 8.7.3 — record the just-completed tick's (cmd, predicted
    // player) for the client-side reconciler. The published
    // snapshot's `tick` field carries `tick_index` (pre-increment),
    // so the history entry keys off that same value — a server
    // snapshot for tick T can be diffed against history slot T
    // directly.
    //
    // Skipping when `tick_index == 0` preserves the ring's empty-
    // slot sentinel; the cost is that the very first predicted
    // tick can't be reconciled, but the server also never
    // publishes tick 0 (the publish-side gate skips it for the
    // same reason), so this is a no-op gap in practice.
    //
    // Called only when a history is attached — server, offline,
    // and test paths short-circuit on null.
    //
    // Record `host_cmd` (the death-frozen command), not the raw
    // `cmd`: the reconciler replays this exact command through
    // `pawn.update`, so it must match what actually drove
    // the capsule this tick or a replay would diverge. On a live
    // host `host_cmd == cmd`; on a dead host the recorded command
    // is the zeroed freeze, keeping replay and live prediction in
    // lockstep.
    if (self.input_history) |history| {
        if (self.tick_index > 0) {
            _ = input_log.inputHistoryRecord(
                history,
                @intCast(self.tick_index),
                host_cmd,
                &self.player,
            );
        }
    }

    // Pass 8.7.6 — record the just-published player block for
    // server-side lag compensation. We read from `buf` rather
    // than re-materialising the capsule state because `buf` is
    // the exact byte-image every client received — keeping the
    // recorded poses bit-identical to what was on the wire is
    // the load-bearing invariant for the future rewind path.
    //
    // Same sentinel skip as `input_history`: `tick_index == 0`
    // is the empty-slot sentinel and never enters the ring. The
    // first lag-comp-able tick is therefore 1, which matches the
    // server's own first-published-on-the-wire tick (the delta
    // encoder gates on `> 0` for the same reason).
    //
    // Called only when a history is attached — client, offline,
    // and test paths short-circuit on null.
    if (self.player_history) |history| {
        if (self.tick_index > 0) {
            _ = pose_history.playerHistoryRecord(
                history,
                @intCast(self.tick_index),
                buf,
            );
        }
    }

    self.tick_index += 1;
}

/// Advance sim time using the wall-clock. Call once per render
/// frame from the main thread. Returns the number of ticks actually
/// run (0 if not enough time has elapsed since the last tick, up to
/// `MAX_SUBSTEPS_PER_FRAME` if we're catching up).
///
/// Behaviour on the first call: seeds `last_tick_ns` and returns 0.
/// This avoids charging engine startup time as sim time.
pub fn tickAdvance(self: *SimState, now_ns: u64, frame_cmd: *const input_state.FrameCommand) u32 {
    var per_tick_cmd: input_state.FrameCommand = undefined;
    const ticks_planned = tickPlan(self, now_ns, frame_cmd, &per_tick_cmd);
    var ticks_run: u32 = 0;
    while (ticks_run < ticks_planned) : (ticks_run += 1) tickRunOne(self, &per_tick_cmd);
    tickFinish(self, now_ns, ticks_run);
    return ticks_run;
}

/// The first third of `tickAdvance`, for a caller that needs to act
/// between ticks (the engine polls and publishes after each one on a
/// server). Returns how many ticks fit since the last one, capped at
/// `MAX_SUBSTEPS_PER_FRAME`, and writes the command each should run:
/// the frame's, with its mouse delta split evenly across them. Seeds
/// the clock and returns 0 on the first call, so engine startup is not
/// charged as sim time.
pub fn tickPlan(
    self: *SimState,
    now_ns: u64,
    frame_cmd: *const input_state.FrameCommand,
    per_tick_cmd: *input_state.FrameCommand,
) u32 {
    per_tick_cmd.* = frame_cmd.*;
    if (!self.initialised) {
        self.last_tick_ns = now_ns;
        self.initialised = true;
        return 0;
    }
    // Negative-delta branch (clock went backwards). Mach time is
    // monotonic, so this assertion is a "the clock contract held"
    // statement, not a defensive guard. CLAUDE rule 11.
    assert(now_ns >= self.last_tick_ns);

    // Divide the accumulated mouse delta evenly across substeps.
    // Without this, a 4-substep frame would apply the *same* mouse
    // delta four times — a jarring 4× rotation overshoot. Held WASD
    // bits don't have this problem (they apply the same desired
    // velocity each substep, which is what we want).
    const elapsed = now_ns - self.last_tick_ns;
    const fitting = @min(elapsed / TICK_PERIOD_NS, @as(u64, limits.MAX_SUBSTEPS_PER_FRAME));
    const ticks_planned: u32 = @intCast(fitting);
    if (ticks_planned > 0) {
        const denom: f32 = @floatFromInt(ticks_planned);
        per_tick_cmd.mouse_delta_x = frame_cmd.mouse_delta_x / denom;
        per_tick_cmd.mouse_delta_y = frame_cmd.mouse_delta_y / denom;
    }
    assert(ticks_planned <= limits.MAX_SUBSTEPS_PER_FRAME);
    return ticks_planned;
}

/// Run one planned tick and advance the sim clock by one period.
pub fn tickRunOne(self: *SimState, per_tick_cmd: *const input_state.FrameCommand) void {
    assert(self.initialised);
    tickOnce(self, TICK_PERIOD_S, per_tick_cmd);
    self.last_tick_ns += TICK_PERIOD_NS;
}

/// Close out a frame's ticks. If the substep cap was hit, snap
/// `last_tick_ns` forward to bound the next frame's catch-up: without
/// this, a multi-second pause would leave us trying to run thousands of
/// ticks over many frames and never recover. The lost time is the cost
/// of survival.
pub fn tickFinish(self: *SimState, now_ns: u64, ticks_run: u32) void {
    assert(ticks_run <= limits.MAX_SUBSTEPS_PER_FRAME);
    if (ticks_run == limits.MAX_SUBSTEPS_PER_FRAME) {
        const remaining = now_ns - self.last_tick_ns;
        if (remaining >= TICK_PERIOD_NS) {
            const skipped = remaining / TICK_PERIOD_NS;
            self.last_tick_ns += skipped * TICK_PERIOD_NS;
        }
    }
    if (self.initialised) assert(self.last_tick_ns <= now_ns);
}

// =============================================================================
// Internal: audio-event drain
// =============================================================================

/// Push this tick's weapon-emitted audio events into the SPSC ring
/// drained by the CoreAudio render callback. Pass 7.5.1's fix for
/// the "sound misses on rapid fire" bug: the ring is independent
/// of the snapshot triple-buffer, so events survive any number of
/// publish-overwrites and only get dropped if the audio thread
/// stalls long enough for the producer to fill 1024 slots
/// (`AUDIO_EVENT_RING_CAPACITY`) — which would mean ~5 seconds of
/// non-stop combat with the audio thread frozen, far past any
/// realistic stall.
///
/// Kept in the driver (rather than a `systems/` leaf) because both
/// fire paths drain through it: the host fire in `tickOnce` and the
/// peer fire in `peer_input.applyOnePeerInput`, which calls it as
/// `tick.pushAudioEvents`. It takes only `(ring, weapon_out)` — no
/// `SimState` — so it carries no upward coupling.
///
/// CLAUDE rule 17: `push` returns false on overrun. We honour the
/// signal by ignoring it here — the ring's own `overruns_total`
/// counter is the diagnostic, and dropping events is the right
/// behaviour when the audio thread can't keep up (better than
/// blocking sim).
pub fn pushAudioEvents(
    ring: *audio_event_ring.AudioEventRing,
    weapon_out: *const weapons.UpdateOutputs,
) void {
    assert(weapon_out.audio_event_count <= weapon_out.audio_events_out.len);
    assert(weapon_out.audio_event_count <= limits.MAX_AUDIO_EVENTS_PER_TICK);
    var i: u32 = 0;
    while (i < weapon_out.audio_event_count) : (i += 1) {
        _ = audio_event_ring.push(ring, weapon_out.audio_events_out[i]);
    }
}

// =============================================================================
// Tests
// =============================================================================
//
// The driver's tests live in `tick_test.zig` (CLAUDE rule 24: this file
// crossed ~1000 production lines, so the ~2600 lines of inline tests moved
// to a sibling to keep the orchestrator readable). Pulling them in here
// keeps them runnable under the same `zig build test`.

test {
    _ = @import("tick_test.zig");
}
