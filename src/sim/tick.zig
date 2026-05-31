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
const box_map = @import("../maps/box_map.zig");
const accel = @import("../core/bvh.zig");
const components = @import("components.zig");
const decal = @import("decal_ring.zig");
const vitals = @import("health.zig");
const input_log = @import("input_history.zig");
const input_state = @import("../game/input_state.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const peers = @import("peer_players.zig");
const pose_history = @import("player_history.zig");
const pawn = @import("../game/player.zig");
const snapshot = @import("snapshot.zig");
const tracer = @import("tracer_ring.zig");
const weapons = @import("weapons.zig");

// Per-tick systems extracted from this driver (Architecture Cleanup
// item 3). `tickOnce` is the orchestrator that calls into these in a
// fixed order; the ordering is determinism-critical (PLAN decision
// 11) and is the single place it is encoded. Each system imports this
// module back for `SimState` (a file-level import cycle Zig resolves
// lazily — the systems only name `tick.SimState` inside fn bodies).
const movement = @import("systems/movement.zig");
const snapshot_write = @import("systems/snapshot_write.zig");
const peer_input = @import("systems/peer_input.zig");
const lagcomp = @import("systems/lagcomp.zig");
const damage = @import("systems/damage.zig");
const respawn = @import("systems/respawn.zig");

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
fn hostCommandForLiveness(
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
    const host_alive = vitals.isAlive(&self.health, vitals.HOST_INDEX);
    const host_cmd = hostCommandForLiveness(cmd, host_alive);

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
    var host_capsule_count: u32 = 0;
    // Same `<= 1` bound as the per-peer gate — the cooldown
    // decrement inside `weapons.update` happens before the
    // fire gate, so entry cooldown values of 0 and 1 both
    // resolve to "fires this tick". `host_cmd.fire` is already
    // zero when dead, so the `host_alive` term is redundant but
    // kept as an explicit gate at the call site (CLAUDE rule 19).
    const host_may_fire = host_alive and
        host_cmd.fire > 0.5 and
        self.weapon.fire_cooldown_ticks <= 1;
    if (host_may_fire) {
        host_capsule_count = lagcomp.packLivePeerCapsules(self, &host_capsules);
    }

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
    if (!self.initialised) {
        self.last_tick_ns = now_ns;
        self.initialised = true;
        return 0;
    }
    // Negative-delta branch (clock went backwards). Mach time is
    // monotonic, so this assertion is a "the clock contract held"
    // statement, not a defensive guard. CLAUDE rule 11.
    assert(now_ns >= self.last_tick_ns);

    // Pre-compute how many ticks we'll run so we can divide the
    // accumulated mouse delta evenly across substeps. Without this,
    // a 4-substep frame would apply the *same* mouse delta four
    // times — a jarring 4× rotation overshoot. Held WASD bits
    // don't have this problem (they apply the same desired-velocity
    // each substep, which is what we want).
    const elapsed = now_ns - self.last_tick_ns;
    const fitting = @min(elapsed / TICK_PERIOD_NS, @as(u64, limits.MAX_SUBSTEPS_PER_FRAME));
    const ticks_planned: u32 = @intCast(fitting);

    var per_tick_cmd: input_state.FrameCommand = frame_cmd.*;
    if (ticks_planned > 0) {
        const denom: f32 = @floatFromInt(ticks_planned);
        per_tick_cmd.mouse_delta_x = frame_cmd.mouse_delta_x / denom;
        per_tick_cmd.mouse_delta_y = frame_cmd.mouse_delta_y / denom;
    }

    var ticks_run: u32 = 0;
    while (ticks_run < ticks_planned) : (ticks_run += 1) {
        tickOnce(self, TICK_PERIOD_S, &per_tick_cmd);
        self.last_tick_ns += TICK_PERIOD_NS;
    }

    // If we hit the substep cap, snap `last_tick_ns` forward to
    // bound the next-frame catch-up. Without this, a multi-second
    // pause would leave us trying to run thousands of ticks over
    // many frames; we'd never recover. The lost time is the cost
    // of survival.
    if (ticks_run == limits.MAX_SUBSTEPS_PER_FRAME) {
        const remaining = now_ns - self.last_tick_ns;
        if (remaining >= TICK_PERIOD_NS) {
            const skipped = remaining / TICK_PERIOD_NS;
            self.last_tick_ns += skipped * TICK_PERIOD_NS;
        }
    }
    return ticks_run;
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
// These tests build a real `World` + `Snapshots` ring, wire sim
// onto them, and drive ticks directly via `tickOnce` (no clock).
// `tickAdvance` is tested separately with synthetic time.

const testing = std.testing;

const TestRig = struct {
    world: *archetype.World,
    snapshots: *snapshot.Snapshots,
    bvh: *accel.Bvh,
    decal_ring: *decal.DecalRing,
    tracer_ring: *tracer.TracerRing,
    audio_events: *audio_event_ring.AudioEventRing,
    ids: components.Ids,
    sim: SimState,

    fn init(allocator: std.mem.Allocator) !TestRig {
        const w = try allocator.create(archetype.World);
        errdefer allocator.destroy(w);
        archetype.worldInitInPlace(w);

        const s = try allocator.create(snapshot.Snapshots);
        errdefer allocator.destroy(s);
        snapshot.snapshotsInitInPlace(s);

        // Pass 7.2: SimState carries a BVH pointer so the player's
        // capsule sweep can push out of walls. We build a real
        // BVH from the box map so player grounding works — with
        // an empty BVH `on_ground` would never re-derive (no
        // contact => no push-out => `on_ground=false` forever),
        // breaking the `PLAYER_FLAG_ON_GROUND` assertions below.
        // Build cost is ~tens of µs for 72 tris; tests stay fast.
        const b = try allocator.create(accel.Bvh);
        errdefer allocator.destroy(b);
        accel.initInPlace(b);
        accel.buildFromMesh(b, box_map.map.vertices, box_map.map.indices);

        // Pass 7.3: SimState carries a DecalRing pointer for the
        // hitscan decal accumulator. Tests don't fire by default
        // (`zero_command.fire == 0`) so the ring stays empty unless
        // a test explicitly sets `cmd.fire = 1`.
        const dr = try allocator.create(decal.DecalRing);
        errdefer allocator.destroy(dr);
        decal.initInPlace(dr);

        // Pass 7.4: SimState carries a TracerRing pointer for the
        // hitscan tracer streak accumulator. Same lifetime contract
        // as the decal ring — the test rig owns it for the rig's
        // lifetime and frees it in `deinit`.
        const tr = try allocator.create(tracer.TracerRing);
        errdefer allocator.destroy(tr);
        tracer.initInPlace(tr);

        // Pass 7.5.1: SimState carries an AudioEventRing pointer
        // for the lock-free SPSC handoff to the CoreAudio mixer.
        // Tests don't fire by default (`zero_command.fire == 0`),
        // so the ring stays empty unless a test explicitly pulls
        // the trigger.
        const ar = try allocator.create(audio_event_ring.AudioEventRing);
        errdefer allocator.destroy(ar);
        audio_event_ring.initInPlace(ar);

        const ids = components.register(w);

        var rig: TestRig = undefined;
        rig.world = w;
        rig.snapshots = s;
        rig.bvh = b;
        rig.decal_ring = dr;
        rig.tracer_ring = tr;
        rig.audio_events = ar;
        rig.ids = ids;
        // Tests spawn the player at the origin facing +X. With the
        // box-map BVH the capsule rests on the floor at z=0.9 after
        // the first push-out and stays grounded.
        simInitInPlace(&rig.sim, w, s, ids, b, dr, tr, ar, math.Vec3.zero, 0);
        return rig;
    }

    fn deinit(self: *TestRig, allocator: std.mem.Allocator) void {
        allocator.destroy(self.audio_events);
        allocator.destroy(self.tracer_ring);
        allocator.destroy(self.decal_ring);
        allocator.destroy(self.bvh);
        allocator.destroy(self.snapshots);
        allocator.destroy(self.world);
    }
};

test "tickOnce: empty world publishes a snapshot with tick=0 and players[0]" {
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    try testing.expectEqual(@as(u64, 1), rig.sim.tick_index);
    const view = snapshot.renderClaim(rig.snapshots);
    // First tick: tick_index was 0 when written, latest.tick == 0.
    try testing.expectEqual(@as(u64, 0), view.latest.tick);
    // Pass 7.1: the local player is always published as players[0].
    try testing.expectEqual(@as(u32, 1), view.latest.player_count);
    try testing.expectEqual(@as(u16, 100), view.latest.players[0].health);
    try testing.expect((view.latest.players[0].flags & snapshot.PLAYER_FLAG_ON_GROUND) != 0);
}

test "tickOnce: tick index advances and is reflected in published snapshots" {
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    const view = snapshot.renderClaim(rig.snapshots);
    // After three ticks, the most recent published snapshot has
    // tick = 2 (the second-most has tick = 1).
    try testing.expectEqual(@as(u64, 2), view.latest.tick);
    try testing.expectEqual(@as(u64, 1), view.prev.tick);
}

test "tickOnce: player input drives players[0] motion in the snapshot" {
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    var cmd = input_state.zero_command;
    cmd.move_forward = 1; // W held — walk along +X (initial yaw = 0)
    // 16 ticks at 1/128 s = 0.125 s; expected motion 0.125 * WALK_SPEED.
    var i: u32 = 0;
    while (i < 16) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &cmd);

    const view = snapshot.renderClaim(rig.snapshots);
    try testing.expect(view.latest.players[0].transform.position.x() > 0.5);
    // y stays at the spawn (no A/D held).
    try testing.expectApproxEqAbs(@as(f32, 0), view.latest.players[0].transform.position.y(), 1e-3);
}

test "hostCommandForLiveness: a live host passes its input through untouched" {
    const cmd = input_state.FrameCommand{
        .move_forward = 1.0,
        .move_right = -1.0,
        .jump = 1.0,
        .fire = 1.0,
        .mouse_delta_x = 5.0,
        .mouse_delta_y = -3.0,
        .view_tick = 42,
    };
    const out = hostCommandForLiveness(&cmd, true);
    try testing.expectEqual(cmd.move_forward, out.move_forward);
    try testing.expectEqual(cmd.move_right, out.move_right);
    try testing.expectEqual(cmd.jump, out.jump);
    try testing.expectEqual(cmd.fire, out.fire);
    try testing.expectEqual(cmd.mouse_delta_x, out.mouse_delta_x);
    try testing.expectEqual(cmd.mouse_delta_y, out.mouse_delta_y);
    try testing.expectEqual(cmd.view_tick, out.view_tick);
}

test "hostCommandForLiveness: a dead host freezes every control axis but keeps carry-along" {
    const cmd = input_state.FrameCommand{
        .move_forward = 1.0,
        .move_right = -1.0,
        .jump = 1.0,
        .fire = 1.0,
        .mouse_delta_x = 5.0,
        .mouse_delta_y = -3.0,
        .view_tick = 42,
    };
    const out = hostCommandForLiveness(&cmd, false);
    try testing.expectEqual(@as(f32, 0), out.move_forward);
    try testing.expectEqual(@as(f32, 0), out.move_right);
    try testing.expectEqual(@as(f32, 0), out.jump);
    try testing.expectEqual(@as(f32, 0), out.fire);
    try testing.expectEqual(@as(f32, 0), out.mouse_delta_x);
    try testing.expectEqual(@as(f32, 0), out.mouse_delta_y);
    // Carry-along fields survive so `input_history` / the wire
    // codec stay byte-stable across the freeze.
    try testing.expectEqual(@as(u32, 42), out.view_tick);
}

test "tickOnce: a dead host is frozen — movement + look input never moves the capsule" {
    // The death freeze (Pass 7.7 follow-up): a host at hp == 0
    // loses all body control. We run a few idle ticks (so the
    // capsule settles and `tick_index` advances past 0 — the
    // health module requires `death_tick >= 1` while dead), kill
    // the host directly in the health table, then hold
    // W+D+jump+look for far less than the respawn delay and assert
    // the published capsule never advances. A live host would walk
    // ~WALK_SPEED * dt per tick along its facing.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    var settle: u32 = 0;
    while (settle < 4) : (settle += 1) {
        tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    }

    const frozen_x = rig.sim.player.position.x();
    const frozen_y = rig.sim.player.position.y();
    const frozen_yaw = rig.sim.player.yaw;

    // Kill the host. `death_tick = current tick` keeps the 512-tick
    // (4 s) respawn delay nowhere near elapsed across this test, so
    // the host stays dead the whole time. `tick_index == 4` here,
    // satisfying the health invariant `death_tick >= 1 while dead`.
    const now_tick: u32 = @intCast(rig.sim.tick_index & 0xFFFF_FFFF);
    assert(now_tick >= 1);
    rig.sim.health.hp[vitals.HOST_INDEX] = 0;
    rig.sim.health.death_tick[vitals.HOST_INDEX] = now_tick;

    var cmd = input_state.zero_command;
    cmd.move_forward = 1; // W
    cmd.move_right = 1; // D
    cmd.jump = 1; // Space
    cmd.mouse_delta_x = 50; // try to turn, too

    var i: u32 = 0;
    while (i < 64) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &cmd);

    // Still dead (delay not elapsed) and never moved.
    try testing.expectEqual(@as(u16, 0), rig.sim.health.hp[vitals.HOST_INDEX]);
    const view = snapshot.renderClaim(rig.snapshots);
    try testing.expectApproxEqAbs(frozen_x, view.latest.players[0].transform.position.x(), 1e-4);
    try testing.expectApproxEqAbs(frozen_y, view.latest.players[0].transform.position.y(), 1e-4);
    // Look is frozen as well — yaw is untouched by the dead mouse
    // delta.
    try testing.expectApproxEqAbs(frozen_yaw, rig.sim.player.yaw, 1e-6);
}

test "tickOnce: integrates motion across the moving-collidable archetype" {
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const arch_idx = archetype.createArchetype(
        rig.world,
        components.movingCollidableMask(rig.ids),
    );

    // Two entities with known initial state. Velocity 128 m/s on x
    // makes the per-tick advance exactly 1.0 metre — easy to read.
    const e0 = archetype.createEntity(rig.world, arch_idx);
    archetype.componentPtr(rig.world, e0, components.Transform, rig.ids.transform).* = .{
        .position = math.Vec3.init(0, 0, 0),
        .rotation = math.Quat.identity,
    };
    archetype.componentPtr(rig.world, e0, components.Velocity, rig.ids.velocity).* = .{
        .linear = math.Vec3.init(128, 0, 0),
    };
    archetype.componentPtr(rig.world, e0, components.BoxBounds, rig.ids.box_bounds).* = .{
        .min = math.Vec3.init(-1, -1, -1),
        .max = math.Vec3.init(1, 1, 1),
    };

    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    // 128 m/s * (1/128) s = 1.0 m exactly (TICK_PERIOD_S is exact).
    const t = archetype.componentPtr(rig.world, e0, components.Transform, rig.ids.transform).*;
    try testing.expectEqual(@as(f32, 1.0), t.position.x());

    // AABB tracks the position.
    const b = archetype.componentPtr(rig.world, e0, components.BoxBounds, rig.ids.box_bounds).*;
    try testing.expectEqual(@as(f32, 0.0), b.min.x()); // -1 + 1
    try testing.expectEqual(@as(f32, 2.0), b.max.x()); //  1 + 1
}

test "tickAdvance: first call seeds the clock and runs zero ticks" {
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const ran = tickAdvance(&rig.sim, 1_000_000, &input_state.zero_command);
    try testing.expectEqual(@as(u32, 0), ran);
    try testing.expect(rig.sim.initialised);
    try testing.expectEqual(@as(u64, 1_000_000), rig.sim.last_tick_ns);
    try testing.expectEqual(@as(u64, 0), rig.sim.tick_index);
}

test "tickAdvance: runs exactly one tick when one period has elapsed" {
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    _ = tickAdvance(&rig.sim, 1_000_000, &input_state.zero_command); // seed
    const ran = tickAdvance(&rig.sim, 1_000_000 + TICK_PERIOD_NS, &input_state.zero_command);

    try testing.expectEqual(@as(u32, 1), ran);
    try testing.expectEqual(@as(u64, 1), rig.sim.tick_index);
}

test "tickAdvance: runs multiple ticks when several periods have elapsed" {
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    _ = tickAdvance(&rig.sim, 0, &input_state.zero_command); // seed
    // Three full periods have elapsed.
    const ran = tickAdvance(&rig.sim, 3 * TICK_PERIOD_NS, &input_state.zero_command);

    try testing.expectEqual(@as(u32, 3), ran);
    try testing.expectEqual(@as(u64, 3), rig.sim.tick_index);
}

test "tickAdvance: caps at MAX_SUBSTEPS_PER_FRAME and snaps last_tick forward" {
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    _ = tickAdvance(&rig.sim, 0, &input_state.zero_command);

    // Pretend 100 ticks of real time elapsed (≫ the 4-tick cap).
    const ran = tickAdvance(&rig.sim, 100 * TICK_PERIOD_NS, &input_state.zero_command);
    try testing.expectEqual(@as(u32, limits.MAX_SUBSTEPS_PER_FRAME), ran);
    try testing.expectEqual(@as(u64, limits.MAX_SUBSTEPS_PER_FRAME), rig.sim.tick_index);

    // After the cap, last_tick_ns should be snapped close to `now`
    // — within one tick period. Otherwise the next frame would
    // run another cap-full of ticks.
    const remaining = (100 * TICK_PERIOD_NS) - rig.sim.last_tick_ns;
    try testing.expect(remaining < TICK_PERIOD_NS);
}

test "tickAdvance: divides accumulated mouse delta evenly across substeps" {
    // Yaw should advance by exactly `total_dx * sensitivity` regardless
    // of how many substeps the frame splits into. Without the
    // pre-divide, three substeps would apply the full delta thrice
    // (3× over-rotation).
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    _ = tickAdvance(&rig.sim, 0, &input_state.zero_command);

    var cmd = input_state.zero_command;
    cmd.mouse_delta_x = 90; // 90 points right
    const ran = tickAdvance(&rig.sim, 3 * TICK_PERIOD_NS, &cmd);
    try testing.expectEqual(@as(u32, 3), ran);

    const expected: f32 = -90 * pawn.MOUSE_SENSITIVITY_RAD_PER_POINT;
    try testing.expectApproxEqAbs(expected, rig.sim.player.yaw, 1e-5);
}

test "tickOnce: published snapshot is a real triple-buffer rotation" {
    // Sanity: after three ticks we should see latest != prev and
    // both pointing at distinct buffer slots. The published_pair
    // invariant is `prev != latest` (snapshot.zig); this asserts
    // tickOnce honours it.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    const v1 = snapshot.renderClaim(rig.snapshots);
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    const v2 = snapshot.renderClaim(rig.snapshots);

    try testing.expect(v1.prev != v1.latest);
    try testing.expect(v2.prev != v2.latest);
    // The latest of v1 should have rotated into prev of v2.
    try testing.expectEqual(v1.latest, v2.prev);
}

// =============================================================================
// Pass 8.7.2 — peer-player tests
// =============================================================================
//
// These tests drive `tickOnce` with an attached `PeerPlayers` plus a
// stub input lookup. The stub either returns a synthetic command or
// `null`, letting us exercise the carry-forward path without a real
// `NetState` / input ring.
//
// The harness reuses the existing `TestRig` (real BVH, sim wired) and
// pairs it with a heap-allocated `PeerPlayers` plus a small mutable
// `StubLookup` carrying the canned response.

/// Stub state for the test input lookup callback. The closure can't
/// capture locals (function-pointer signature), so we route through
/// this struct via the `ctx` pointer.
const StubLookup = struct {
    /// Slot we respond to; lookups for any other slot return null.
    target_slot: u32,
    /// Tick (inclusive lower bound) at which to start returning input.
    /// Lookups for ticks below this return null — lets a test mix
    /// "early miss, late hit" patterns into one rig.
    start_tick: u64,
    /// Tick (inclusive upper bound) at which to stop returning input.
    /// `std.math.maxInt(u64)` means "forever".
    end_tick: u64,
    /// Command to return for in-range lookups.
    cmd: input_state.FrameCommand,
    /// Diagnostic counter: incremented every time the callback runs,
    /// regardless of outcome. Lets tests assert the apply loop
    /// invokes the lookup once per active slot per tick.
    calls_total: u32,
};

fn stubLookupFn(
    ctx: *anyopaque,
    slot: u32,
    tick: u64,
) ?input_state.FrameCommand {
    const stub: *StubLookup = @ptrCast(@alignCast(ctx));
    stub.calls_total += 1;
    if (slot != stub.target_slot) return null;
    if (tick < stub.start_tick) return null;
    if (tick > stub.end_tick) return null;
    return stub.cmd;
}

fn allocPeerPlayers(allocator: std.mem.Allocator) !*peers.PeerPlayers {
    const pp = try allocator.create(peers.PeerPlayers);
    peers.peerPlayersInitInPlace(pp);
    return pp;
}

test "peer apply: no peer_players attached → player_count stays 1" {
    // The default attach state is null, so sim should behave exactly
    // like Pass 7. This is the offline / client / pre-attach
    // regression guard.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    const view = snapshot.renderClaim(rig.snapshots);
    try testing.expectEqual(@as(u32, 1), view.latest.player_count);
    try testing.expectEqual(@as(?*peers.PeerPlayers, null), rig.sim.peer_players);
}

test "peer apply: attached but no active slots → player_count stays 1" {
    // Attached, but every peer slot is inactive. The apply loop
    // walks 32 slots, finds nothing live, and the snapshot writer
    // emits only the local player.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    var stub: StubLookup = .{
        .target_slot = 0,
        .start_tick = 0,
        .end_tick = std.math.maxInt(u64),
        .cmd = input_state.zero_command,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stubLookupFn);

    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    const view = snapshot.renderClaim(rig.snapshots);
    try testing.expectEqual(@as(u32, 1), view.latest.player_count);
    try testing.expectEqual(@as(u32, 0), stub.calls_total); // no active slots
}

test "peer apply: active slot with fresh input advances the peer player" {
    // The happy path. Activate slot 3 at spawn 1, return a W-held
    // FrameCommand for slot 3, run 16 ticks; the peer's snapshot
    // entry should be visible at players[1] with x > spawn.x.
    // Note: slot 1's facing yaw is π (face −X), so "W" should
    // move the player toward −X.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    const spawn = peers.peerSpawnForSlot(3); // slot 3 → spawn 1, yaw π
    peers.peerActivate(pp, 3, spawn.xy, spawn.yaw);
    const start_x = pp.players[3].position.x();

    var w_cmd = input_state.zero_command;
    w_cmd.move_forward = 1;
    var stub: StubLookup = .{
        .target_slot = 3,
        .start_tick = 0,
        .end_tick = std.math.maxInt(u64),
        .cmd = w_cmd,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stubLookupFn);

    var i: u32 = 0;
    while (i < 16) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    // Slot 3 faces −X (yaw = π), so W moves −X. The motion is at
    // least 0.5 m over 0.125 s of 6 m/s walking minus collision
    // overhead — expect a measurable drop in x.
    try testing.expect(pp.players[3].position.x() < start_x - 0.3);

    // Snapshot side: player_count == 2 (local + slot 3); the peer
    // is packed at players[1].
    const view = snapshot.renderClaim(rig.snapshots);
    try testing.expectEqual(@as(u32, 2), view.latest.player_count);
    try testing.expect(view.latest.players[1].transform.position.x() < start_x - 0.3);
    // Stub called once per tick (one active slot).
    try testing.expectEqual(@as(u32, 16), stub.calls_total);
}

test "peer apply: null lookup result carries forward last_input_cmd" {
    // Set up a stub that returns a W-held command for ticks 1..5
    // (sim's tick_index is 0 at the first tickOnce; it increments
    // post-publish so the first lookup uses tick=0 — we make the
    // stub miss tick 0 deliberately to verify the carry-forward
    // path handles the first-tick case too).
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    const spawn = peers.peerSpawnForSlot(0); // slot 0 → spawn 0, yaw 0
    peers.peerActivate(pp, 0, spawn.xy, spawn.yaw);
    const start_x = pp.players[0].position.x();

    var w_cmd = input_state.zero_command;
    w_cmd.move_forward = 1;
    var stub: StubLookup = .{
        .target_slot = 0,
        .start_tick = 1,
        .end_tick = 5, // ticks 6+ return null → carry-forward
        .cmd = w_cmd,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stubLookupFn);

    var i: u32 = 0;
    while (i < 16) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    // Slot 0 at spawn 0 faces +X (yaw=0), so W moves +X. With
    // 16 ticks of forward motion (5 fresh, 11 carry-forward),
    // x should have advanced from −10 by a measurable amount.
    try testing.expect(pp.players[0].position.x() > start_x + 0.3);

    // `last_input_tick` records the last *fresh* application;
    // the stub's last hit is tick 5, so this should be 5 even
    // after 16 ticks total.
    try testing.expectEqual(@as(u32, 5), pp.last_input_tick[0]);
    // The cached command is the W-held one (carry-forward leaves
    // it intact).
    try testing.expectEqual(@as(f32, 1), pp.last_input_cmd[0].move_forward);
}

test "peer apply: snapshot packs active slots compactly in ascending order" {
    // Activate slots 2 and 7 (not 0/1). After one tick the snapshot's
    // `players[1]` should be slot 2 and `players[2]` should be slot 7
    // — compact packing per the snapshot-slot-mapping doc.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    // Distinct yaws so we can fingerprint each slot in the snapshot.
    peers.peerActivate(pp, 2, math.Vec3.init(5, 5, 1), 0.1);
    peers.peerActivate(pp, 7, math.Vec3.init(-5, -5, 1), 0.7);

    var stub: StubLookup = .{
        .target_slot = 999, // matches no slot
        .start_tick = 0,
        .end_tick = std.math.maxInt(u64),
        .cmd = input_state.zero_command,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stubLookupFn);

    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    const view = snapshot.renderClaim(rig.snapshots);
    try testing.expectEqual(@as(u32, 3), view.latest.player_count);
    // Slot 2 (yaw 0.1) lands at snapshot index 1.
    try testing.expectApproxEqAbs(@as(f32, 0.1), view.latest.players[1].look_yaw, 1e-6);
    // Slot 7 (yaw 0.7) lands at snapshot index 2.
    try testing.expectApproxEqAbs(@as(f32, 0.7), view.latest.players[2].look_yaw, 1e-6);
    // Stub was called for both active slots every tick.
    try testing.expectEqual(@as(u32, 2), stub.calls_total);
}

test "peer apply: deactivate mid-run removes the peer from subsequent snapshots" {
    // Activate a peer, tick a few times, deactivate, tick again.
    // The post-deactivate snapshot should drop the peer's slot.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 4, math.Vec3.init(5, 0, 1), 0);
    var stub: StubLookup = .{
        .target_slot = 4,
        .start_tick = 0,
        .end_tick = std.math.maxInt(u64),
        .cmd = input_state.zero_command,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stubLookupFn);

    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    try testing.expectEqual(@as(u32, 2), snapshot.renderClaim(rig.snapshots).latest.player_count);

    peers.peerDeactivate(pp, 4);
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    try testing.expectEqual(@as(u32, 1), snapshot.renderClaim(rig.snapshots).latest.player_count);
}

test "peer apply: detach via null re-enables the offline path" {
    // After detaching, sim behaves like Pass 7 — even an
    // already-active peer slot is invisible because the snapshot
    // writer short-circuits on `peer_players == null`.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 1, math.Vec3.init(5, 0, 1), 0);
    var stub: StubLookup = .{
        .target_slot = 1,
        .start_tick = 0,
        .end_tick = std.math.maxInt(u64),
        .cmd = input_state.zero_command,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stubLookupFn);
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    try testing.expectEqual(@as(u32, 2), snapshot.renderClaim(rig.snapshots).latest.player_count);

    // Detach by clearing all three pointers.
    simAttachPeerPlayers(&rig.sim, null, null, null);
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    try testing.expectEqual(@as(u32, 1), snapshot.renderClaim(rig.snapshots).latest.player_count);
    // Stub call count didn't bump on the second tick (no apply).
    try testing.expectEqual(@as(u32, 1), stub.calls_total);
}

// =============================================================================
// Pass 8.7.4 — player_ids writer
// =============================================================================
//
// These tests verify that `writePlayers` populates the
// `player_ids[]` parallel array correctly:
//
//   * Slot 0 is always `PLAYER_ID_HOST`.
//   * Active peer slots get their connection-slot index.
//   * Trailing slots get `PLAYER_ID_NONE`.
//
// The identity producer feeds the wire-format `player_ids` block
// and ultimately the client's reconcile lookup. A miss here would
// silently corrupt multi-peer slot identification on the client.

test "player_ids: offline (no peer_players) writes HOST at slot 0 and NONE elsewhere" {
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    const view = snapshot.renderClaim(rig.snapshots);
    try testing.expectEqual(@as(u32, 1), view.latest.player_count);
    try testing.expectEqual(snapshot.PLAYER_ID_HOST, view.latest.player_ids[0]);
    // Every trailing slot is the producer-hygiene sentinel.
    var i: u32 = 1;
    while (i < limits.MAX_PLAYERS) : (i += 1) {
        try testing.expectEqual(snapshot.PLAYER_ID_NONE, view.latest.player_ids[i]);
    }
}

test "player_ids: active peers get their connection slot index in ascending order" {
    // Activate connection slots 2 and 7. After one tick the
    // snapshot's `player_ids[1] = 2` and `player_ids[2] = 7` —
    // mirroring the compact packing in `players[]`.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 2, math.Vec3.init(5, 5, 1), 0.0);
    peers.peerActivate(pp, 7, math.Vec3.init(-5, -5, 1), 0.0);

    var stub: StubLookup = .{
        .target_slot = 999,
        .start_tick = 0,
        .end_tick = std.math.maxInt(u64),
        .cmd = input_state.zero_command,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stubLookupFn);

    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    const view = snapshot.renderClaim(rig.snapshots);
    try testing.expectEqual(@as(u32, 3), view.latest.player_count);
    try testing.expectEqual(snapshot.PLAYER_ID_HOST, view.latest.player_ids[0]);
    // Compact packing preserves connection-slot ascending order.
    try testing.expectEqual(@as(u8, 2), view.latest.player_ids[1]);
    try testing.expectEqual(@as(u8, 7), view.latest.player_ids[2]);
    // Trailing slots zeroed out.
    try testing.expectEqual(snapshot.PLAYER_ID_NONE, view.latest.player_ids[3]);
    try testing.expectEqual(
        snapshot.PLAYER_ID_NONE,
        view.latest.player_ids[limits.MAX_PLAYERS - 1],
    );
}

test "player_ids: deactivate shifts ids down and clears the freed slot" {
    // Activate connection slots 1 and 4. Tick once: ids = [HOST, 1, 4].
    // Deactivate slot 1. Tick again: ids = [HOST, 4, NONE, ...].
    // This is the multi-peer regression the whole pass exists for —
    // a cached "my slot = 2" would now point at NONE (or wrap to a
    // newly-joined peer); the per-snapshot id scan keeps the client
    // looking at the right entry.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 1, math.Vec3.init(5, 0, 1), 0.0);
    peers.peerActivate(pp, 4, math.Vec3.init(-5, 0, 1), 0.0);

    var stub: StubLookup = .{
        .target_slot = 999,
        .start_tick = 0,
        .end_tick = std.math.maxInt(u64),
        .cmd = input_state.zero_command,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stubLookupFn);

    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    {
        const view = snapshot.renderClaim(rig.snapshots);
        try testing.expectEqual(@as(u8, 1), view.latest.player_ids[1]);
        try testing.expectEqual(@as(u8, 4), view.latest.player_ids[2]);
    }

    // Connection slot 1 drops; only slot 4 remains active.
    peers.peerDeactivate(pp, 1);
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    {
        const view = snapshot.renderClaim(rig.snapshots);
        try testing.expectEqual(@as(u32, 2), view.latest.player_count);
        try testing.expectEqual(snapshot.PLAYER_ID_HOST, view.latest.player_ids[0]);
        try testing.expectEqual(@as(u8, 4), view.latest.player_ids[1]);
        // Old slot index 2 (where peer 4 used to be) is now NONE.
        try testing.expectEqual(snapshot.PLAYER_ID_NONE, view.latest.player_ids[2]);
    }
}

// =============================================================================
// Pass 8.7.5 — per-peer weapon state
// =============================================================================
//
// These tests pin three invariants:
//
//   1. A peer holding fire produces a non-zero `shots_fired` and
//      the one-tick `PLAYER_FLAG_FIRING` in its snapshot block.
//   2. The peer's hitscan output (tracer + audio events + decals
//      on hit) flows into the *shared* rings owned by sim — so
//      remote clients see the peer's shot through the same render
//      and audio paths that the host's own shot uses.
//   3. A re-activation (respawn) clears the peer's weapon state
//      so `shots_fired` does not appear to jump backwards from
//      a remote client's viewpoint after a reconnect.
//
// Each test pulls a stub `FrameCommand` with `fire = 1` through
// the lookup callback. Sim's tick order (player → peer player +
// peer weapon → local weapon) is exercised end-to-end — the same
// path the engine uses in server mode.

test "peer fire: held trigger increments shots_fired and sets FIRING flag" {
    // The peer pulls the trigger on every tick. With the weapon's
    // 13-tick cooldown (FIRE_COOLDOWN_TICKS), 16 ticks at
    // 128 Hz yields exactly 2 fires — first tick (fresh weapon,
    // cooldown=0) + tick 13 (cooldown returns to 0).
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    // Slot 3 sits at spawn 1 facing −X — the shot ray will hit
    // the box-map's −X wall and emit a decal + an impact audio
    // event. We don't read those here; the next test verifies
    // them. This one fingerprints `shots_fired` only.
    peers.peerActivate(pp, 3, math.Vec3.init(10, 0, 1), std.math.pi);
    // Nudge the host off the peer's y=0 firing line so the level
    // shot hits the wall (the test's intent) instead of the host's
    // head — a headshot would one-tap the host at tick 0 and the
    // respawn check would assert on the tick-0 death_tick.
    rig.sim.player.position = math.Vec3.init(0, 5, pawn.PLAYER_HEIGHT * 0.5);

    var fire_cmd = input_state.zero_command;
    fire_cmd.fire = 1;
    var stub: StubLookup = .{
        .target_slot = 3,
        .start_tick = 0,
        .end_tick = std.math.maxInt(u64),
        .cmd = fire_cmd,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stubLookupFn);

    var i: u32 = 0;
    while (i < 16) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    // 16 ticks / 13-tick cooldown → first tick fires (cooldown=0)
    // then tick 13 fires (cooldown returns to 0). Ticks 14-15
    // wait for cooldown. So `shots_fired == 2`.
    try testing.expectEqual(@as(u32, 2), pp.weapons[3].shots_fired);

    // The most recent snapshot reflects the peer's counter at
    // `players[1]`. The local player owns slot 0 and has zero
    // shots (no fire on the *frame* command we passed to
    // `tickOnce`).
    const view = snapshot.renderClaim(rig.snapshots);
    try testing.expectEqual(@as(u32, 2), view.latest.player_count);
    try testing.expectEqual(@as(u32, 0), view.latest.players[0].shots_fired);
    try testing.expectEqual(@as(u32, 2), view.latest.players[1].shots_fired);
}

test "peer fire: FIRING flag pulses on the fire tick, clears on the cooldown tick" {
    // Tick 0: cooldown=0, fire pulled → FIRES, flag set in
    // snapshot. Tick 1: cooldown=12, fire still held but gated —
    // the flag must be cleared. The flag is one-tick (Pass 7.3
    // semantics) and the snapshot writer reads it post-update.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 0, math.Vec3.init(-10, 0, 1), 0);
    // Keep the host off the peer's y=0 ray so the level shot doesn't
    // headshot (one-tap) the host at tick 0. This test only cares
    // about the FIRING flag pulse, not damage.
    rig.sim.player.position = math.Vec3.init(0, 5, pawn.PLAYER_HEIGHT * 0.5);

    var fire_cmd = input_state.zero_command;
    fire_cmd.fire = 1;
    var stub: StubLookup = .{
        .target_slot = 0,
        .start_tick = 0,
        .end_tick = std.math.maxInt(u64),
        .cmd = fire_cmd,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stubLookupFn);

    // Tick 0 fires.
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    {
        const view = snapshot.renderClaim(rig.snapshots);
        try testing.expectEqual(@as(u32, 1), view.latest.players[1].shots_fired);
        try testing.expect(
            (view.latest.players[1].flags & snapshot.PLAYER_FLAG_FIRING) != 0,
        );
    }

    // Tick 1: still holding fire but cooldown blocks — FIRING bit
    // clears, shots_fired stays at 1.
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    {
        const view = snapshot.renderClaim(rig.snapshots);
        try testing.expectEqual(@as(u32, 1), view.latest.players[1].shots_fired);
        try testing.expectEqual(
            @as(u16, 0),
            view.latest.players[1].flags & snapshot.PLAYER_FLAG_FIRING,
        );
    }
}

test "peer fire: pushes tracer + audio events into the shared rings" {
    // The peer fires once; verify both the shared tracer ring and
    // the shared audio-event SPSC ring received the corresponding
    // entries. CLAUDE rule 8 — control plane (player + weapon)
    // and data plane (tracer + audio) are batched separately.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    // Spawn the peer at the +X spawn point (facing −X). The shot
    // ray will travel toward the −X wall — a finite hit on the
    // box-map BVH. That gives us a decal + an impact audio event
    // in addition to the always-emitted tracer + fire event.
    peers.peerActivate(pp, 1, math.Vec3.init(10, 0, 1), std.math.pi);

    // Pass 7.7 follow-up: decals are now only emitted on
    // `kind == .world` hits (capsule hits used to also stamp
    // decals, leaving floating bullet holes when the target
    // moved). The host's default spawn is `(-10, 0, 0.9)` —
    // exactly on the peer's line of fire to the −X wall — so
    // the peer's ray would resolve to a `.capsule` hit on the
    // host and produce zero decals. Nudge the host off-axis to
    // preserve the test's intent ("peer fires, hits the wall,
    // stamps a decal") without coupling to the box-map's exact
    // geometry. CLAUDE rule 11: positive form on the post-move
    // invariant — the host's new y=5 places it well clear of
    // any +X → −X ray.
    rig.sim.player.position = math.Vec3.init(-10, 5, pawn.PLAYER_HEIGHT * 0.5);

    var fire_cmd = input_state.zero_command;
    fire_cmd.fire = 1;
    var stub: StubLookup = .{
        .target_slot = 1,
        .start_tick = 0,
        .end_tick = std.math.maxInt(u64),
        .cmd = fire_cmd,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stubLookupFn);

    // Pre-tick: rings are empty.
    try testing.expectEqual(@as(u64, 0), audio_event_ring.pendingCount(rig.audio_events));

    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    // Peer's `shots_fired == 1`.
    try testing.expectEqual(@as(u32, 1), pp.weapons[1].shots_fired);

    // Tracer ring: the peer pushed one tracer this tick. The
    // snapshot's `tracer_count` reflects the same — sim writes
    // them out from the live ring inside `writeSnapshot`.
    const view = snapshot.renderClaim(rig.snapshots);
    try testing.expectEqual(@as(u32, 1), view.latest.tracer_count);

    // Audio ring: at minimum a fire event, plus an impact event
    // when the shot lands on geometry. The box-map's −X wall is
    // ~22 m away from the +10 spawn, so the ray hits within
    // `HITSCAN_MAX_RANGE_M = 128 m` and an impact event fires.
    try testing.expectEqual(@as(u64, 2), audio_event_ring.pendingCount(rig.audio_events));

    // Decal: the impact left a mark on the −X wall.
    try testing.expect(view.latest.decal_count >= 1);
}

test "peer fire: deactivate + reactivate clears shots_fired (respawn)" {
    // The reconnect / respawn invariant. A peer fires a shot;
    // its `shots_fired` reads 1 in the snapshot. The peer drops
    // (deactivate), reconnects (activate again), the snapshot
    // must show `shots_fired = 0` so remote clients' muzzle-flash
    // diff logic ("counter went up since last frame → flash")
    // doesn't see a phantom shot from before the reconnect.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 6, math.Vec3.init(-10, 0, 1), 0);
    // Host off the peer's y=0 ray — avoids a tick-0 headshot kill
    // that's irrelevant to this respawn/counter test.
    rig.sim.player.position = math.Vec3.init(0, 5, pawn.PLAYER_HEIGHT * 0.5);

    var fire_cmd = input_state.zero_command;
    fire_cmd.fire = 1;
    var stub: StubLookup = .{
        .target_slot = 6,
        .start_tick = 0,
        .end_tick = std.math.maxInt(u64),
        .cmd = fire_cmd,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stubLookupFn);

    // Fire one shot.
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    try testing.expectEqual(@as(u32, 1), pp.weapons[6].shots_fired);

    // Drop the peer, then bring it back up. The reactivate must
    // reset the weapon — the peer_players test pins that, this
    // test pins the snapshot-visible consequence.
    peers.peerDeactivate(pp, 6);
    peers.peerActivate(pp, 6, math.Vec3.init(-10, 0, 1), 0);
    try testing.expectEqual(@as(u32, 0), pp.weapons[6].shots_fired);

    // Tick once more without firing (stub still returns fire=1,
    // but now the cooldown is fresh — the *first* tick after
    // reactivate fires again, so the snapshot reads 1 again).
    // Override the stub to return *not firing* this time so we
    // can assert the post-respawn snapshot starts at 0.
    stub.cmd = input_state.zero_command;
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    const view = snapshot.renderClaim(rig.snapshots);
    try testing.expectEqual(@as(u32, 2), view.latest.player_count);
    try testing.expectEqual(@as(u32, 0), view.latest.players[1].shots_fired);
    try testing.expectEqual(
        @as(u16, 0),
        view.latest.players[1].flags & snapshot.PLAYER_FLAG_FIRING,
    );
}

test "peer fire: two peers firing land independent shots_fired in slot order" {
    // Activate two peers, both firing. After one tick each
    // increments its own counter to 1; their snapshot slots
    // (compact-packed by ascending connection slot) reflect that.
    // Audio ring should hold their fire events plus any impacts —
    // we just assert the count is non-zero and the per-peer
    // counters are independent.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    // Two distinct spawn positions — the box-map BVH catches
    // each shot at a different wall, so the rays produce
    // independent decals + impact events.
    peers.peerActivate(pp, 2, math.Vec3.init(-10, 0, 1), 0);
    peers.peerActivate(pp, 5, math.Vec3.init(10, 0, 1), std.math.pi);

    // Custom stub that fires for *both* target slots. The
    // existing `StubLookup` only matches a single slot, so we
    // route through a slightly more general stub below.
    var fire_stub: TwoSlotFireStub = .{
        .slot_a = 2,
        .slot_b = 5,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&fire_stub), twoSlotFireLookupFn);

    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    // Each peer fired exactly once.
    try testing.expectEqual(@as(u32, 1), pp.weapons[2].shots_fired);
    try testing.expectEqual(@as(u32, 1), pp.weapons[5].shots_fired);

    const view = snapshot.renderClaim(rig.snapshots);
    try testing.expectEqual(@as(u32, 3), view.latest.player_count);
    // Slot 2 lands at snapshot index 1, slot 5 at index 2 —
    // compact-packed ascending order.
    try testing.expectEqual(@as(u32, 1), view.latest.players[1].shots_fired);
    try testing.expectEqual(@as(u32, 1), view.latest.players[2].shots_fired);
    // Both FIRING bits set this tick.
    try testing.expect(
        (view.latest.players[1].flags & snapshot.PLAYER_FLAG_FIRING) != 0,
    );
    try testing.expect(
        (view.latest.players[2].flags & snapshot.PLAYER_FLAG_FIRING) != 0,
    );
    // Two tracers in flight (one per peer).
    try testing.expectEqual(@as(u32, 2), view.latest.tracer_count);
}

/// Stub state for `twoSlotFireLookupFn` — returns a fire-held
/// command for two specific slots, null for everything else.
/// Used by the multi-peer firing test above.
const TwoSlotFireStub = struct {
    slot_a: u32,
    slot_b: u32,
    /// Incremented every callback invocation regardless of outcome.
    calls_total: u32,
};

fn twoSlotFireLookupFn(
    ctx: *anyopaque,
    slot: u32,
    tick: u64,
) ?input_state.FrameCommand {
    _ = tick;
    const s: *TwoSlotFireStub = @ptrCast(@alignCast(ctx));
    s.calls_total += 1;
    if (slot != s.slot_a and slot != s.slot_b) return null;
    var cmd = input_state.zero_command;
    cmd.fire = 1;
    return cmd;
}

// =============================================================================
// Pass 8.7.6 — player history recording tests
// =============================================================================
//
// These tests build a sim, attach a `PlayerHistory` ring, drive a
// few `tickOnce` calls, and verify the ring fills in step with
// publish. No lag-comp consumption yet (that lands in 8.7.7);
// this pass is the data-substrate-plus-wiring half of the
// rewind path.

fn allocPlayerHistory(allocator: std.mem.Allocator) !*pose_history.PlayerHistory {
    const h = try allocator.create(pose_history.PlayerHistory);
    pose_history.playerHistoryInitInPlace(h);
    return h;
}

test "player_history: no attach → ring stays empty (regression guard)" {
    // The default attach state is null. Sim should behave exactly
    // like Pass 8.7.5 — no recording on either side, regardless
    // of how many ticks run.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    // Allocate a ring but *don't* attach it. The ring's counters
    // must stay at zero.
    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);

    var i: u32 = 0;
    while (i < 4) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    try testing.expectEqual(@as(u64, 0), h.recorded_total);
    try testing.expectEqual(@as(u32, 0), h.latest_tick);
}

test "player_history: attached → records once per tick keyed by published tick" {
    // Drive sim through N ticks with the history attached, then
    // walk the ring and verify each published tick is found at
    // the matching key. The very first tick (`tick_index == 0`)
    // is skipped (sentinel preservation); subsequent ticks land
    // monotonically in the ring.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    // 5 ticks: publishes carry tick = 0, 1, 2, 3, 4 (pre-increment).
    var i: u32 = 0;
    while (i < 5) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    // Tick 0 is the sentinel — not recorded. The filter sits in
    // `tickOnce` (the outer `if (tick_index > 0)`), so the
    // recorder is never even called for tick 0 — hence
    // `skipped_tick_zero_total` stays at 0. A test that bypasses
    // `tickOnce` and calls `playerHistoryRecord(h, 0, ...)`
    // directly *does* bump that counter (see
    // `player_history.zig`'s own test suite).
    try testing.expect(pose_history.playerHistoryLookup(h, 0) == null);
    try testing.expectEqual(@as(u64, 0), h.skipped_tick_zero_total);

    // Ticks 1..4 land.
    try testing.expectEqual(@as(u64, 4), h.recorded_total);
    try testing.expectEqual(@as(u32, 4), h.latest_tick);
    var t: u32 = 1;
    while (t <= 4) : (t += 1) {
        const slot = pose_history.playerHistoryLookup(h, t);
        try testing.expect(slot != null);
        try testing.expectEqual(t, slot.?.tick);
        // Local player only — host at slot 0, no peers.
        try testing.expectEqual(@as(u32, 1), slot.?.player_count);
        try testing.expectEqual(snapshot.PLAYER_ID_HOST, slot.?.player_ids[0]);
    }
}

test "player_history: recorded pose tracks the local player's motion" {
    // Drive sim with W held; the player walks along +X. The
    // recorded `players[0].position.x` for each tick must reflect
    // the published x at that tick — the rewind path's whole
    // reason to exist is that the recorded pose is the wire-image
    // pose, not a stale or future one.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    var cmd = input_state.zero_command;
    cmd.move_forward = 1;
    var i: u32 = 0;
    while (i < 8) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &cmd);

    // First recorded tick is 1 (tick 0 is the sentinel).
    const t1 = pose_history.playerHistoryLookup(h, 1);
    try testing.expect(t1 != null);
    const t7 = pose_history.playerHistoryLookup(h, 7);
    try testing.expect(t7 != null);

    // Monotonic x-position: a later tick must be further along
    // than an earlier one. (Exact values depend on the player
    // capsule's sweep; the monotonic property is the invariant.)
    try testing.expect(t7.?.players[0].position.x() > t1.?.players[0].position.x());
}

test "player_history: recorded entry matches the published snapshot byte-for-byte for the player block" {
    // The recorder reads from the same `buf` the publish path
    // hands to render. After publish, the renderer's view of
    // `players[0]` and the history's record for that same tick
    // must agree on every field — otherwise the future lag-comp
    // rewind would be operating on a different image than the
    // client saw.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    var cmd = input_state.zero_command;
    cmd.move_forward = 1;
    cmd.move_right = 0.5;
    var i: u32 = 0;
    while (i < 3) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &cmd);

    // Latest published is tick 2.
    const view = snapshot.renderClaim(rig.snapshots);
    try testing.expectEqual(@as(u64, 2), view.latest.tick);
    const recorded = pose_history.playerHistoryLookup(h, 2);
    try testing.expect(recorded != null);

    // Fields that the recorder reads must match the snapshot.
    const snap_p0 = &view.latest.players[0];
    const rec_p0 = &recorded.?.players[0];
    try testing.expectEqual(snap_p0.transform.position.x(), rec_p0.position.x());
    try testing.expectEqual(snap_p0.transform.position.y(), rec_p0.position.y());
    try testing.expectEqual(snap_p0.transform.position.z(), rec_p0.position.z());
    try testing.expectEqual(snap_p0.look_yaw, rec_p0.yaw);
    try testing.expectEqual(snap_p0.look_pitch, rec_p0.pitch);
    const expected_on_ground = (snap_p0.flags & snapshot.PLAYER_FLAG_ON_GROUND) != 0;
    try testing.expectEqual(expected_on_ground, rec_p0.on_ground);
}

test "player_history: with peers attached, recorded entry carries every active peer" {
    // Stand up two active peer slots, drive one tick, and verify
    // the recorded slot reflects the same compact packing the
    // snapshot writer produced: host at slot 0, peers in
    // connection-slot ascending order at 1..count.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);
    peers.peerActivate(pp, 2, math.Vec3.init(5, 0, 1), 0);
    peers.peerActivate(pp, 7, math.Vec3.init(-5, 0, 1), 0);

    var stub: StubLookup = .{
        .target_slot = 999, // no slot matches; all peers carry forward zero_command
        .start_tick = 0,
        .end_tick = std.math.maxInt(u64),
        .cmd = input_state.zero_command,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stubLookupFn);

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    // Two ticks so we record at least one non-sentinel slot.
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    const slot = pose_history.playerHistoryLookup(h, 1);
    try testing.expect(slot != null);
    try testing.expectEqual(@as(u32, 3), slot.?.player_count); // host + 2 peers
    try testing.expectEqual(snapshot.PLAYER_ID_HOST, slot.?.player_ids[0]);
    try testing.expectEqual(@as(u8, 2), slot.?.player_ids[1]);
    try testing.expectEqual(@as(u8, 7), slot.?.player_ids[2]);
    try testing.expectEqual(snapshot.PLAYER_ID_NONE, slot.?.player_ids[3]);
}

test "player_history: detach via null re-enables the no-record path mid-run" {
    // After detaching, subsequent ticks must not record. The
    // already-recorded entries stay in the ring (the detach is a
    // no-op on the stored slots), but the counters stop
    // advancing. CLAUDE rule 11: positive invariant on the
    // post-detach side.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command); // tick 0 (sentinel; no record)
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command); // tick 1 → recorded
    try testing.expectEqual(@as(u64, 1), h.recorded_total);

    // Detach and run more ticks. The counter must not advance.
    simAttachPlayerHistory(&rig.sim, null);
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    try testing.expectEqual(@as(u64, 1), h.recorded_total);
}

// -----------------------------------------------------------------------------
// Pass 8.7.7 — view_tick capture tests
// -----------------------------------------------------------------------------
//
// These tests verify the firer's reported `view_tick` rides through
// sim's per-peer apply path and lands in
// `pp.last_input_view_tick[slot]` exactly when a fresh input
// arrives. A carry-forward tick (lookup returned null) must NOT
// touch the field — the previous fresh value is the rewind target
// for the next shot. CLAUDE rule 11 (positive form): each test
// pins one half of the invariant explicitly.

test "view_tick: fresh peer input refreshes pp.last_input_view_tick" {
    // Stub returns a command with view_tick = 7 for every tick.
    // After one tick of apply, slot 4's view_tick field should
    // hold exactly 7 — the wire value, not the sim tick.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    const spawn = peers.peerSpawnForSlot(4);
    peers.peerActivate(pp, 4, spawn.xy, spawn.yaw);

    var fresh = input_state.zero_command;
    fresh.view_tick = 7;
    var stub: StubLookup = .{
        .target_slot = 4,
        .start_tick = 0,
        .end_tick = std.math.maxInt(u64),
        .cmd = fresh,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stubLookupFn);

    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    try testing.expectEqual(@as(u32, 7), pp.last_input_view_tick[4]);
    // Last-input-tick is the sim tick the apply ran at (0 here,
    // before sim's post-publish increment), distinct from
    // view_tick (the *peer's* reported snapshot tick).
    try testing.expectEqual(@as(u32, 0), pp.last_input_tick[4]);
}

test "view_tick: carry-forward tick does NOT overwrite stored view_tick" {
    // Stub returns a command with view_tick = 42 for ticks 0..0
    // only; subsequent ticks return null. The fresh-hit on tick 0
    // should set `pp.last_input_view_tick[1] = 42`; subsequent
    // carry-forward ticks must leave the field alone (the peer's
    // last *stated* view tick is still 42 — the rewind target
    // for the next shot fired during the streak).
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    const spawn = peers.peerSpawnForSlot(1);
    peers.peerActivate(pp, 1, spawn.xy, spawn.yaw);

    var fresh = input_state.zero_command;
    fresh.view_tick = 42;
    var stub: StubLookup = .{
        .target_slot = 1,
        .start_tick = 0,
        .end_tick = 0, // fresh-hit only at tick_index == 0
        .cmd = fresh,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stubLookupFn);

    // Tick 0: fresh hit.
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    try testing.expectEqual(@as(u32, 42), pp.last_input_view_tick[1]);

    // Ticks 1..4: stub returns null → carry-forward. The view_tick
    // field must remain 42 — not get overwritten with 0 or with
    // the carried-forward `last_input_cmd[1].view_tick` (which is
    // 42 anyway, but the test pins the no-overwrite invariant).
    var i: u32 = 0;
    while (i < 4) : (i += 1) {
        tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
        try testing.expectEqual(@as(u32, 42), pp.last_input_view_tick[1]);
    }
}

test "view_tick: starts at 0 and stays at 0 with no fresh input" {
    // A peer that connects but never sends a packet (or whose
    // packets all drop) must leave `last_input_view_tick` at 0
    // — the rewind path's "no rewind requested" sentinel.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    const spawn = peers.peerSpawnForSlot(0);
    peers.peerActivate(pp, 0, spawn.xy, spawn.yaw);

    // Stub returns null for every tick (target_slot mismatched).
    var stub: StubLookup = .{
        .target_slot = 99, // never matches slot 0
        .start_tick = 0,
        .end_tick = std.math.maxInt(u64),
        .cmd = input_state.zero_command,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stubLookupFn);

    var i: u32 = 0;
    while (i < 8) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    try testing.expectEqual(@as(u32, 0), pp.last_input_view_tick[0]);
}

test "view_tick: peer respawn (re-activate) zeroes the stored view_tick" {
    // After a fresh hit sets `last_input_view_tick[2] = 100`, a
    // re-activate (respawn semantics) must zero the field. A peer
    // that disconnects + reconnects into the same slot must not
    // carry their previous session's last view_tick — it would
    // fall outside the new session's rewind window and produce
    // out-of-window-drops on every shot.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    const spawn = peers.peerSpawnForSlot(2);
    peers.peerActivate(pp, 2, spawn.xy, spawn.yaw);

    var fresh = input_state.zero_command;
    fresh.view_tick = 100;
    var stub: StubLookup = .{
        .target_slot = 2,
        .start_tick = 0,
        .end_tick = std.math.maxInt(u64),
        .cmd = fresh,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stubLookupFn);

    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    try testing.expectEqual(@as(u32, 100), pp.last_input_view_tick[2]);

    // Re-activate: zeroes view_tick along with last_input_cmd /
    // last_input_tick / weapon state.
    peers.peerActivate(pp, 2, spawn.xy, spawn.yaw);
    try testing.expectEqual(@as(u32, 0), pp.last_input_view_tick[2]);
}

test "view_tick: multiple peers carry independent view_tick values" {
    // Two peers, two different reported view_ticks. The capture
    // path must keep them in their own slots; a future bug that
    // swapped indices or aliased the field would silently route
    // peer A's hitscan against peer B's rewind target.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    const sa = peers.peerSpawnForSlot(0);
    peers.peerActivate(pp, 0, sa.xy, sa.yaw);
    const sb = peers.peerSpawnForSlot(5);
    peers.peerActivate(pp, 5, sb.xy, sb.yaw);

    // Stub that returns slot-dependent view_ticks. Re-implement
    // the dispatch inline because `StubLookup` only carries one
    // canned cmd; the simpler approach is a dedicated stub.
    const TwoSlot = struct {
        cmd_for_slot_0: input_state.FrameCommand,
        cmd_for_slot_5: input_state.FrameCommand,
        calls_total: u32,
    };
    const ts_fn = struct {
        fn lookup(ctx: *anyopaque, slot: u32, _: u64) ?input_state.FrameCommand {
            const s: *TwoSlot = @ptrCast(@alignCast(ctx));
            s.calls_total += 1;
            if (slot == 0) return s.cmd_for_slot_0;
            if (slot == 5) return s.cmd_for_slot_5;
            return null;
        }
    };

    var cmd_a = input_state.zero_command;
    cmd_a.view_tick = 11;
    var cmd_b = input_state.zero_command;
    cmd_b.view_tick = 22;
    var ts: TwoSlot = .{
        .cmd_for_slot_0 = cmd_a,
        .cmd_for_slot_5 = cmd_b,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&ts), ts_fn.lookup);

    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    try testing.expectEqual(@as(u32, 11), pp.last_input_view_tick[0]);
    try testing.expectEqual(@as(u32, 22), pp.last_input_view_tick[5]);
    // The unrelated slots stay at the init-time 0.
    try testing.expectEqual(@as(u32, 0), pp.last_input_view_tick[1]);
    try testing.expectEqual(@as(u32, 0), pp.last_input_view_tick[31]);
    // Two active slots → two lookup calls.
    try testing.expectEqual(@as(u32, 2), ts.calls_total);
}

// -----------------------------------------------------------------------------
// Pass 8.7.9 — lag-comp rewind orchestration tests
// -----------------------------------------------------------------------------
//
// These tests sit at the seam between sim's per-peer apply loop
// and the new capsule-aware hitscan path. The substrate (the
// `PlayerHistory` ring + the `rayIntersectCapsule` primitive +
// the `traceShotWithCapsules` wrapper) is already tested in its
// own files; here we verify the *wiring* through
// `applyOnePeerInput` (rewind → build capsules → weapons.update
// → counter bumps).
//
// Each test follows the same shape: build a rig, attach a
// `PlayerHistory`, activate one or more peers, run a few ticks
// to fill the ring, then drive a fire-tick with a chosen
// `view_tick` and inspect the resulting counter state.

/// Stub that returns a fire-held command for one slot with a
/// configurable `view_tick`. Lets each test pin one specific
/// view-tick scenario without a parallel state machine.
const FireWithViewTickStub = struct {
    target_slot: u32,
    view_tick: u32,
    fire_value: f32,
    calls_total: u32,
};

fn fireWithViewTickLookupFn(
    ctx: *anyopaque,
    slot: u32,
    _: u64,
) ?input_state.FrameCommand {
    const s: *FireWithViewTickStub = @ptrCast(@alignCast(ctx));
    s.calls_total += 1;
    if (slot != s.target_slot) return null;
    var cmd = input_state.zero_command;
    cmd.fire = s.fire_value;
    cmd.view_tick = s.view_tick;
    return cmd;
}

/// World-space centre of a standing player's *body* hit-volume,
/// given its spawn xy. Players auto-lift their capsule centre to
/// `PLAYER_HEIGHT/2`, and the body volume sits `BODY_CENTER_Z_OFFSET_M`
/// below that. Test helper for aiming a firer squarely at the torso
/// (a body shot) rather than the head — the eye line (1.6 m) falls in
/// the head band, so a *level* shot between equal-height players is a
/// headshot.
fn bodyCentreWorld(spawn_x: f32, spawn_y: f32) math.Vec3 {
    return math.Vec3.init(
        spawn_x,
        spawn_y,
        pawn.PLAYER_HEIGHT * 0.5 + pawn.BODY_CENTER_Z_OFFSET_M,
    );
}

/// Point `firer`'s look direction (yaw + pitch) straight at
/// `target_world` from its eye. Test helper used by the body-damage
/// tests to aim down into the torso; with zero mouse delta in the
/// stub command, `player.update` preserves the angles set here.
fn aimLookAt(firer: *pawn.Player, target_world: math.Vec3) void {
    const eye = pawn.eyePosition(firer);
    const dx = target_world.x() - eye.x();
    const dy = target_world.y() - eye.y();
    const dz = target_world.z() - eye.z();
    const horiz = std.math.sqrt(dx * dx + dy * dy);
    assert(horiz > 0.0); // Test geometry never fires straight up/down.
    firer.yaw = std.math.atan2(dy, dx);
    firer.pitch = std.math.atan2(dz, horiz);
}

test "lagcomp: no player_history attached → fires route through world-only path" {
    // The pre-8.7.9 regression guard. With no history attached,
    // peers still fire — they just can't hit other peers because
    // the capsule path is never built. Every counter on a
    // freshly-allocated (but un-attached) history stays at 0.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    // Peer at the +X spawn facing −X → shots travel toward the
    // −X wall. Without history, the capsule list is empty so
    // the fire takes the world-only path and lands on the wall.
    peers.peerActivate(pp, 1, math.Vec3.init(10, 0, 1), std.math.pi);
    // Host off the peer's y=0 ray so the no-history live-capsule
    // fire lands on the wall, not the host's head — a headshot
    // would one-tap the host at tick 0 and trip the respawn check.
    // The lag-comp counters this test asserts are unaffected.
    rig.sim.player.position = math.Vec3.init(0, 5, pawn.PLAYER_HEIGHT * 0.5);

    var stub: FireWithViewTickStub = .{
        .target_slot = 1,
        .view_tick = 5, // would be a valid rewind if attached
        .fire_value = 1,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);

    // Allocate — but DO NOT attach — a history. The counters must
    // not advance.
    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);

    var i: u32 = 0;
    while (i < 4) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    try testing.expectEqual(@as(u64, 0), h.rewound_fires_total);
    try testing.expectEqual(@as(u64, 0), h.capsule_hits_total);
    try testing.expectEqual(@as(u64, 0), h.out_of_window_drops_total);
}

test "lagcomp: view_tick = 0 (no rewind requested) → no counter bumps" {
    // Even with history attached, a peer that hasn't reported a
    // view_tick yet (just connected, no snapshot decoded) must
    // not bump any lag-comp counter. The fire still happens; it
    // just goes through the world-only path. CLAUDE rule 11:
    // positive form ("only fires with a real rewind request
    // bump the counter").
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 1, math.Vec3.init(10, 0, 1), std.math.pi);

    var stub: FireWithViewTickStub = .{
        .target_slot = 1,
        .view_tick = 0, // peer never reported a view_tick
        .fire_value = 1,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    // Run enough ticks that the peer fires at least once (the
    // 13-tick cooldown means the first tick fires).
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    // Peer fired once — verify by checking shots_fired.
    try testing.expectEqual(@as(u32, 1), pp.weapons[1].shots_fired);
    // No rewind counter touched.
    try testing.expectEqual(@as(u64, 0), h.rewound_fires_total);
    try testing.expectEqual(@as(u64, 0), h.capsule_hits_total);
    try testing.expectEqual(@as(u64, 0), h.out_of_window_drops_total);
}

test "lagcomp: in-window view_tick → rewound_fires_total bumps once per fire" {
    // The happy path. Fill the ring with a few ticks of
    // recordings, then have the peer fire with a view_tick
    // inside the window. Each fire bumps `rewound_fires_total`
    // exactly once.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 1, math.Vec3.init(10, 0, 1), std.math.pi);

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    // Phase 1: 5 ticks with no firing to fill the ring.
    var stub: FireWithViewTickStub = .{
        .target_slot = 1,
        .view_tick = 0,
        .fire_value = 0, // no fire yet
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);
    var i: u32 = 0;
    while (i < 5) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    // Sanity: ring has recordings for ticks 1..4 (tick 0 sentinel).
    try testing.expect(h.latest_tick >= 1);
    const before_rewound = h.rewound_fires_total;

    // Phase 2: fire once with a valid in-window view_tick.
    stub.view_tick = 2;
    stub.fire_value = 1;
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    try testing.expectEqual(@as(u32, 1), pp.weapons[1].shots_fired);
    try testing.expectEqual(before_rewound + 1, h.rewound_fires_total);
}

test "lagcomp: capsule hit bumps capsule_hits_total" {
    // Activate two peers facing each other. The firer's view_tick
    // points at a recent recording where the target was visible.
    // The shot should resolve to a capsule hit; verify the
    // counter bumps.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    // Place peer 1 firing along +X (yaw=0) at z = capsule centre.
    // Place peer 2 along its line of fire so the capsule lies
    // between firer and the far wall. Yaw=0 with no pitch makes
    // the look direction +X; eye z = centre + EYE_HEIGHT_FROM_CENTER.
    peers.peerActivate(pp, 1, math.Vec3.init(-5, 0, 1), 0);
    peers.peerActivate(pp, 2, math.Vec3.init(5, 0, 1), 0);

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    var stub: FireWithViewTickStub = .{
        .target_slot = 1,
        .view_tick = 0,
        .fire_value = 0,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);

    // 4 ticks no-fire to fill the ring; ring records ticks 1..3.
    var i: u32 = 0;
    while (i < 4) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    // Tick 4: peer 1 fires with view_tick = 3 (most-recent
    // recording). The capsule for peer 2 sits ~10 m away along
    // the +X axis; the shot must hit it.
    stub.view_tick = 3;
    stub.fire_value = 1;
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    try testing.expectEqual(@as(u32, 1), pp.weapons[1].shots_fired);
    // Counter contract: at least one rewind bump and at least
    // one capsule hit. Exact-equality would over-constrain the
    // test against the fire cadence; ‘>= 1’ is the load-bearing
    // invariant.
    try testing.expect(h.rewound_fires_total >= 1);
    try testing.expect(h.capsule_hits_total >= 1);
}

test "lagcomp: view_tick below window → out_of_window_drops_total bumps" {
    // Fill the ring with 130 ticks so the live window is
    // `[3, 130]`. A peer firing with `view_tick = 2` is out of
    // window — the counter must bump and the fire falls back to
    // world-only hit-testing.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 1, math.Vec3.init(10, 0, 1), std.math.pi);

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    // Phase 1: drive 130 no-fire ticks to fill the ring. The
    // FIRE_COOLDOWN_TICKS = 13 means a held fire still fits at
    // most 10 fires across this span; we use no-fire to keep
    // the test focused on the out-of-window drop counter.
    var stub: FireWithViewTickStub = .{
        .target_slot = 1,
        .view_tick = 0,
        .fire_value = 0,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);
    var i: u32 = 0;
    while (i < 130) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    // Ring full. latest_tick should be 129 (ticks 1..129
    // recorded; tick 0 is the sentinel).
    try testing.expectEqual(@as(u32, 129), h.latest_tick);
    const before_oow = h.out_of_window_drops_total;
    const before_rewound = h.rewound_fires_total;

    // Phase 2: peer fires with a view_tick that's out of window.
    // The window is `[latest - 127, latest] = [2, 129]`. Use
    // view_tick = 1 to fall below it.
    stub.view_tick = 1;
    stub.fire_value = 1;
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    try testing.expect(pp.weapons[1].shots_fired > 0);
    try testing.expectEqual(before_oow + 1, h.out_of_window_drops_total);
    // Rewound counter is NOT bumped on the out-of-window path.
    try testing.expectEqual(before_rewound, h.rewound_fires_total);
}

test "lagcomp: firer's own slot is excluded from the capsule target list" {
    // A peer firing inside its own capsule must NOT register as
    // a self-hit. The capsule-builder skips the firer's row in
    // the rewound `player_ids[]` array; without that skip, the
    // shot's eye would be inside the firer's own capsule and
    // `rayIntersectCapsule` would report `t = 0` — every shot
    // would self-hit.
    //
    // Layout: place the peer 5 m off the host's spawn so the
    // host (always at slot 0 of the history) is *not* in the
    // peer's line of fire. That way a non-zero `capsule_hits`
    // counter can only come from a self-hit on the firer's own
    // row — the property under test.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    // Peer at (5, 0, *) facing +X. Host stays at the default
    // origin spawn (0, 0, ~0.9). The peer's shot heads toward
    // +X (the far wall), away from the host — host can't
    // intercept it. Only the peer's *own* row in the rewound
    // slot sits at (5, 0, ~0.9), inside the peer's eye position
    // — a failed self-exclusion would surface as a t=0 self-hit.
    peers.peerActivate(pp, 1, math.Vec3.init(5, 0, 1), 0);

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    var stub: FireWithViewTickStub = .{
        .target_slot = 1,
        .view_tick = 0,
        .fire_value = 0,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);

    var i: u32 = 0;
    while (i < 4) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    // Peer 1 fires against its own rewound slot (view_tick = 3).
    stub.view_tick = 3;
    stub.fire_value = 1;
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    try testing.expectEqual(@as(u32, 1), pp.weapons[1].shots_fired);
    // Rewind path ran (view_tick was in-window).
    try testing.expect(h.rewound_fires_total >= 1);
    // No capsule hit — self-exclusion worked. If it had failed,
    // the firer's own row in the rewound slot would have
    // produced a `t = 0` self-hit (origin inside capsule).
    try testing.expectEqual(@as(u64, 0), h.capsule_hits_total);
}

test "lagcomp: local player fire never bumps lag-comp counters" {
    // The local player runs through the same `weapons.update`
    // path but with `capsules = &.{}` (empty). Verify the
    // counters stay at 0 regardless of how often the local
    // player fires. The lag-comp orchestration lives strictly
    // inside `applyOnePeerInput`; the local player's tick site
    // (`tickOnce`) never touches the player history for capsules.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    var cmd = input_state.zero_command;
    cmd.fire = 1;
    var i: u32 = 0;
    while (i < 16) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &cmd);

    // Local player fires 2 times in 16 ticks (13-tick cooldown).
    try testing.expect(rig.sim.weapon.shots_fired >= 1);
    // No lag-comp counter touched — local player is never lag-
    // comped.
    try testing.expectEqual(@as(u64, 0), h.rewound_fires_total);
    try testing.expectEqual(@as(u64, 0), h.capsule_hits_total);
    try testing.expectEqual(@as(u64, 0), h.out_of_window_drops_total);
}

// -----------------------------------------------------------------------------
// Pass 8.7.10 — damage application + respawn loop tests
// -----------------------------------------------------------------------------
//
// These tests exercise the full damage → death → respawn pipeline
// end-to-end through `tickOnce`. They build on the 8.7.9 stubs
// (`FireWithViewTickStub` for one-peer fires) and the 8.7.6
// `allocPlayerHistory` helper.
//
// Setup convention for peer-vs-peer tests: peer 1 sits at
// (-10, 5, 1) facing +X (yaw=0); peer 2 sits at (10, 5, 1).
// Peer 1's ray is at y=5, well outside the host's 0.4 m capsule
// radius (host stays at the origin) — so the rewound capsule list
// (which includes the host's row alongside peer 2's) resolves to
// peer 2 alone. The 8.7.9 test "capsule hit bumps
// capsule_hits_total" used the on-axis (-5,0,*) / (5,0,*) layout
// because it only checked `>= 1` and didn't care *which* capsule
// got hit; the strict `damage_applied_total == 1` asserts here
// need the firer’s shot to land specifically on peer 2.
//
// All tests gate on `health.damage_applied_total`, `deaths_total`,
// `respawns_total`, or `hp[slot]` rather than reaching into the
// snapshot, so they’re robust against future snapshot-format
// changes. The "snapshot HP reflects damage" test is the one
// exception — it deliberately asserts on the wire-format byte
// `PlayerSnapshot.health` to pin the producer contract.

test "damage: peer 1 hits peer 2 once → hp[2] = MAX_HP - DAMAGE_PER_HIT" {
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    // Off-axis layout — see file-header note above. Host at
    // origin is NOT on peer 1's +X ray (y=5 is 5 m off-axis).
    peers.peerActivate(pp, 1, math.Vec3.init(-10, 5, 1), 0);
    peers.peerActivate(pp, 2, math.Vec3.init(10, 5, 1), 0);
    // Aim into peer 2's torso — a level shot would clip the head
    // band (eye line 1.6 m) and one-tap, defeating the body-TTK
    // assertion below.
    aimLookAt(&pp.players[1], bodyCentreWorld(10, 5));

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    var stub: FireWithViewTickStub = .{
        .target_slot = 1,
        .view_tick = 0,
        .fire_value = 0,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);

    // 4 ticks of no-fire to fill the player-history ring.
    var i: u32 = 0;
    while (i < 4) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    // Tick 4: peer 1 fires with view_tick = 3 (most-recent
    // recording). Single shot — sub-lethal at 25 dmg.
    stub.view_tick = 3;
    stub.fire_value = 1;
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    try testing.expectEqual(@as(u32, 1), pp.weapons[1].shots_fired);
    try testing.expectEqual(@as(u16, vitals.MAX_HP - vitals.DAMAGE_PER_HIT), rig.sim.health.hp[2]);
    try testing.expectEqual(@as(u64, 1), rig.sim.health.damage_applied_total);
    // Untouched slots stay at MAX_HP.
    try testing.expectEqual(vitals.MAX_HP, rig.sim.health.hp[1]);
    try testing.expectEqual(vitals.MAX_HP, rig.sim.health.hp[vitals.HOST_INDEX]);
    // No kills yet.
    try testing.expectEqual(@as(u64, 0), rig.sim.health.deaths_total);
}

test "damage: a single headshot one-taps peer 2 (HEADSHOT_DAMAGE)" {
    // The two-cylinder model's headshot path. Peer 1 fires a
    // *level* shot at peer 2 (both standing, equal height): the
    // eye line (1.6 m) falls in peer 2's head band, so the ray
    // resolves to the narrow head volume and applies
    // `HEADSHOT_DAMAGE == MAX_HP` — a one-tap kill from full HP,
    // versus the 4-hit body TTK exercised by the test above.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 1, math.Vec3.init(-10, 5, 1), 0);
    peers.peerActivate(pp, 2, math.Vec3.init(10, 5, 1), 0);
    // Deliberately do NOT re-aim: the spawn pose (pitch 0, yaw 0)
    // sends the ray level down the +X axis at eye height, straight
    // into peer 2's head.

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    var stub: FireWithViewTickStub = .{
        .target_slot = 1,
        .view_tick = 0,
        .fire_value = 0,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);

    // 4 ticks of no-fire to fill the player-history ring.
    var i: u32 = 0;
    while (i < 4) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    // One shot, in-window rewind — a headshot kill from full HP.
    stub.view_tick = 3;
    stub.fire_value = 1;
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    try testing.expectEqual(@as(u32, 1), pp.weapons[1].shots_fired);
    // One hit drove peer 2 from MAX_HP straight to 0.
    try testing.expectEqual(@as(u16, 0), rig.sim.health.hp[2]);
    try testing.expectEqual(@as(u64, 1), rig.sim.health.damage_applied_total);
    try testing.expectEqual(@as(u64, 1), rig.sim.health.deaths_total);
    // Shooter + host untouched.
    try testing.expectEqual(vitals.MAX_HP, rig.sim.health.hp[1]);
    try testing.expectEqual(vitals.MAX_HP, rig.sim.health.hp[vitals.HOST_INDEX]);
}

test "damage: held fire kills peer 2 after 4 hits; death_tick stamped" {
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 1, math.Vec3.init(-10, 5, 1), 0);
    peers.peerActivate(pp, 2, math.Vec3.init(10, 5, 1), 0);
    // Body shots only — aim at the torso so this exercises the
    // 4-hit body TTK rather than a one-tap headshot.
    aimLookAt(&pp.players[1], bodyCentreWorld(10, 5));

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    var stub: FireWithViewTickStub = .{
        .target_slot = 1,
        .view_tick = 0,
        .fire_value = 0,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);

    // Pre-fill ring with 4 no-fire ticks.
    var i: u32 = 0;
    while (i < 4) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    // Hold fire continuously, using a stale-but-in-window
    // view_tick. At 13-tick cooldown, 60 held-fire ticks land
    // ~4 shots — enough to kill at 25 dmg/shot.
    stub.view_tick = 3;
    stub.fire_value = 1;
    i = 0;
    while (i < 60) : (i += 1) {
        // Refresh view_tick to a recent in-window tick so the
        // capsule path keeps firing; the lag-comp window is
        // [latest - 127, latest] and `latest` advances each
        // tick, so a fixed `view_tick = 3` would drop out of
        // window after ~127 ticks. Use the most-recent
        // recorded tick.
        if (h.latest_tick >= 2) stub.view_tick = h.latest_tick - 1;
        tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
        if (rig.sim.health.hp[2] == 0) break;
    }

    // Peer 2 must be dead.
    try testing.expectEqual(@as(u16, 0), rig.sim.health.hp[2]);
    try testing.expectEqual(@as(u64, 1), rig.sim.health.deaths_total);
    // death_tick was stamped to a non-sentinel value.
    try testing.expect(rig.sim.health.death_tick[2] >= 1);
    // Total damage applied is exactly 4 hits to reach 0 from
    // 100 at 25/hit; further shots on the corpse are
    // `already_dead` no-ops and don't bump the counter.
    try testing.expectEqual(@as(u64, 4), rig.sim.health.damage_applied_total);
}

test "respawn: peer respawns at MAX_HP after RESPAWN_DELAY_TICKS" {
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 1, math.Vec3.init(-10, 5, 1), 0);
    peers.peerActivate(pp, 2, math.Vec3.init(10, 5, 1), 0);
    // Aim at the torso so the kill takes the body's 4-hit TTK.
    aimLookAt(&pp.players[1], bodyCentreWorld(10, 5));

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    var stub: FireWithViewTickStub = .{
        .target_slot = 1,
        .view_tick = 0,
        .fire_value = 0,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);

    // Pre-fill, then kill peer 2.
    var i: u32 = 0;
    while (i < 4) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    stub.view_tick = 3;
    stub.fire_value = 1;
    i = 0;
    while (i < 60) : (i += 1) {
        if (h.latest_tick >= 2) stub.view_tick = h.latest_tick - 1;
        tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
        if (rig.sim.health.hp[2] == 0) break;
    }
    try testing.expectEqual(@as(u16, 0), rig.sim.health.hp[2]);
    const death_tick_2 = rig.sim.health.death_tick[2];

    // Stop firing so peer 2 stays at 0 HP without respawn yet.
    stub.fire_value = 0;

    // Tick until tick_index reaches death + delay (exclusive
    // loop — see comment below for the off-by-one rationale).
    while (rig.sim.tick_index < death_tick_2 + vitals.RESPAWN_DELAY_TICKS) {
        tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    }
    // `applyRespawns` runs at the TOP of `tickOnce`, while
    // `tick_index` increments at the BOTTOM. After the loop,
    // `tick_index == death + delay` but no `tickOnce` has yet
    // *observed* that value at its top. One more tick is
    // needed for the respawn check `tick >= death + delay` to
    // see a true predicate. CLAUDE rule 18: explicit
    // index/observation ordering.
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    try testing.expectEqual(vitals.MAX_HP, rig.sim.health.hp[2]);
    try testing.expectEqual(@as(u32, 0), rig.sim.health.death_tick[2]);
    try testing.expectEqual(@as(u32, 1), rig.sim.health.respawn_count[2]);
    try testing.expectEqual(@as(u64, 1), rig.sim.health.respawns_total);
    // Peer is back to active state with a fresh weapon.
    try testing.expectEqual(peers.PeerSlotState.active, pp.state[2]);
    try testing.expectEqual(@as(u32, 0), pp.weapons[2].shots_fired);
}

test "damage: corpse absorbs further shots without bumping damage_applied_total" {
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 1, math.Vec3.init(-10, 5, 1), 0);
    peers.peerActivate(pp, 2, math.Vec3.init(10, 5, 1), 0);
    // Aim at the torso so the kill takes exactly 4 body hits.
    aimLookAt(&pp.players[1], bodyCentreWorld(10, 5));

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    var stub: FireWithViewTickStub = .{
        .target_slot = 1,
        .view_tick = 0,
        .fire_value = 0,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);

    // Pre-fill + kill peer 2.
    var i: u32 = 0;
    while (i < 4) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    stub.view_tick = 3;
    stub.fire_value = 1;
    i = 0;
    while (i < 60) : (i += 1) {
        if (h.latest_tick >= 2) stub.view_tick = h.latest_tick - 1;
        tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
        if (rig.sim.health.hp[2] == 0) break;
    }
    const dmg_at_death = rig.sim.health.damage_applied_total;
    try testing.expectEqual(@as(u64, 4), dmg_at_death);
    const death_tick_2 = rig.sim.health.death_tick[2];

    // Keep firing for a few more cooldown cycles, but stop
    // *before* the respawn delay elapses so peer 2 stays dead.
    // 30 ticks * 13-cooldown = ~2 more cooldown-gated fires.
    i = 0;
    while (i < 30 and rig.sim.tick_index < death_tick_2 + vitals.RESPAWN_DELAY_TICKS - 1) : (i += 1) {
        if (h.latest_tick >= 2) stub.view_tick = h.latest_tick - 1;
        tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    }

    // Peer 2 still dead. Damage counter is unchanged — corpse
    // doesn't accumulate. (Peer 1 still fired some shots; the
    // capsule list still includes peer 2; the resolver returned
    // a capsule hit; `applyDamage` saw hp == 0 and short-
    // circuited to `.already_dead` without bumping the counter.)
    try testing.expectEqual(@as(u16, 0), rig.sim.health.hp[2]);
    try testing.expectEqual(dmg_at_death, rig.sim.health.damage_applied_total);
    try testing.expectEqual(@as(u64, 1), rig.sim.health.deaths_total);
    try testing.expectEqual(@as(u64, 0), rig.sim.health.respawns_total);
}

test "damage: host fires at peer and applies damage via live-capsule path" {
    // The host runs through `weapons.update` with the live peer
    // capsules (not a rewound slot), so this exercises the
    // pre-rewind direct path. The host is at the origin facing
    // +X (TestRig.init's spawn); a peer placed at (5, 0, 1)
    // sits in its line of fire.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 3, math.Vec3.init(5, 0, 1), 0);
    // Host aims into peer 3's torso (the eye-level shot would be a
    // headshot one-tap; this test pins the single body hit).
    aimLookAt(&rig.sim.player, bodyCentreWorld(5, 0));

    // No player-history needed for the host's path — host doesn't
    // rewind. But peer 3 won't fire either, so we can wire the
    // stub with `fire_value = 0`.
    var stub: FireWithViewTickStub = .{
        .target_slot = 999, // no peer matches — always returns null
        .view_tick = 0,
        .fire_value = 0,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);

    // Host fires. cmd.fire = 1 on the local command.
    var cmd = input_state.zero_command;
    cmd.fire = 1;
    tickOnce(&rig.sim, TICK_PERIOD_S, &cmd);

    // Host's first tick fires (cooldown was 0). Peer 3 takes one
    // hit; `damage_applied_total == 1`; `hp[3] == MAX_HP -
    // DAMAGE_PER_HIT`.
    try testing.expectEqual(@as(u32, 1), rig.sim.weapon.shots_fired);
    try testing.expectEqual(@as(u16, vitals.MAX_HP - vitals.DAMAGE_PER_HIT), rig.sim.health.hp[3]);
    try testing.expectEqual(@as(u64, 1), rig.sim.health.damage_applied_total);
    // Host's own HP untouched.
    try testing.expectEqual(vitals.MAX_HP, rig.sim.health.hp[vitals.HOST_INDEX]);
}

test "damage: peer fires at host → host HP decreases" {
    // Mirror of the host-fires-at-peer test. Peer 1 sits at
    // (-5, 0, 1) facing +X; the host (TestRig) is at the origin
    // — right in peer 1's line of fire. View_tick points at a
    // valid in-window history slot.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 1, math.Vec3.init(-5, 0, 1), 0);
    // Aim into the host's torso for a single body hit (a level
    // shot would clip the head band and one-tap).
    aimLookAt(&pp.players[1], bodyCentreWorld(0, 0));

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    var stub: FireWithViewTickStub = .{
        .target_slot = 1,
        .view_tick = 0,
        .fire_value = 0,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);

    // Pre-fill history with 4 no-fire ticks.
    var i: u32 = 0;
    while (i < 4) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    // Peer fires; view_tick = 3 (in-window) targets the host's
    // recorded pose at tick 3.
    stub.view_tick = 3;
    stub.fire_value = 1;
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    try testing.expectEqual(@as(u32, 1), pp.weapons[1].shots_fired);
    // Host HP drops by exactly DAMAGE_PER_HIT.
    try testing.expectEqual(@as(u16, vitals.MAX_HP - vitals.DAMAGE_PER_HIT), rig.sim.health.hp[vitals.HOST_INDEX]);
    try testing.expectEqual(@as(u64, 1), rig.sim.health.damage_applied_total);
    // Lag-comp counter on the player_history bumped too.
    try testing.expect(h.capsule_hits_total >= 1);
}

test "snapshot: PlayerSnapshot.health reflects the live HP table" {
    // Wire-format contract pin: the published snapshot's
    // `health` field must match `sim.health.hp[slot]` for every
    // active slot on the same tick. Pre-8.7.10 these were
    // hardcoded to 100; verify they now reflect the table.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 1, math.Vec3.init(-10, 5, 1), 0);
    peers.peerActivate(pp, 2, math.Vec3.init(10, 5, 1), 0);
    // Body shot — aim at the torso so the HP drops by one
    // `DAMAGE_PER_HIT`, not a one-tap headshot.
    aimLookAt(&pp.players[1], bodyCentreWorld(10, 5));

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    var stub: FireWithViewTickStub = .{
        .target_slot = 1,
        .view_tick = 0,
        .fire_value = 0,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);

    // Pre-fill + fire one shot at peer 2.
    var i: u32 = 0;
    while (i < 4) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    stub.view_tick = 3;
    stub.fire_value = 1;
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    stub.fire_value = 0;
    // Tick once more so the snapshot reflects the post-damage HP.
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    const view = snapshot.renderClaim(rig.snapshots);
    // Find peer 2's slot in the player_ids[] array.
    var peer2_snap_idx: ?u32 = null;
    var idx: u32 = 0;
    while (idx < view.latest.player_count) : (idx += 1) {
        if (view.latest.player_ids[idx] == 2) {
            peer2_snap_idx = idx;
            break;
        }
    }
    try testing.expect(peer2_snap_idx != null);
    // Snapshot HP must match the live table.
    try testing.expectEqual(
        rig.sim.health.hp[2],
        view.latest.players[peer2_snap_idx.?].health,
    );
    try testing.expectEqual(
        @as(u16, vitals.MAX_HP - vitals.DAMAGE_PER_HIT),
        view.latest.players[peer2_snap_idx.?].health,
    );
    // Host slot 0 also reads from the table (still at MAX_HP).
    try testing.expectEqual(vitals.MAX_HP, view.latest.players[0].health);
}

test "determinism: offline sim keeps every slot at MAX_HP for the run" {
    // The Phase 4 Pass 3 determinism replay gate: no peer
    // attached, no peer fires, no `.capsule` hits ever — the
    // health table must stay at the init value for every tick.
    // This is the load-bearing invariant that keeps the
    // determinism snapshot bytes unchanged across 8.7.10.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    var cmd = input_state.zero_command;
    cmd.fire = 1; // hold fire — should still never damage anyone
    var i: u32 = 0;
    while (i < 200) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &cmd);

    // Local player fired some shots, but with no peers attached
    // there's no capsule list — every shot resolves to `.miss`
    // or `.world`. No damage ever applied.
    try testing.expect(rig.sim.weapon.shots_fired >= 1);
    try testing.expectEqual(@as(u64, 0), rig.sim.health.damage_applied_total);
    try testing.expectEqual(@as(u64, 0), rig.sim.health.deaths_total);
    try testing.expectEqual(@as(u64, 0), rig.sim.health.respawns_total);
    // Every slot still at MAX_HP.
    var slot: u32 = 0;
    while (slot < vitals.HEALTH_TABLE_SIZE) : (slot += 1) {
        try testing.expectEqual(vitals.MAX_HP, rig.sim.health.hp[slot]);
    }
}

test "respawn: host respawns after being killed by a peer" {
    // Symmetric to the peer-respawn test. Peer 1 kills the host
    // (4 hits at 25 dmg each); after RESPAWN_DELAY_TICKS the
    // host’s pose is reset and HP is back at MAX_HP.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 1, math.Vec3.init(-5, 0, 1), 0);
    // Aim at the host's torso so the kill takes the body's 4-hit TTK.
    aimLookAt(&pp.players[1], bodyCentreWorld(0, 0));

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    var stub: FireWithViewTickStub = .{
        .target_slot = 1,
        .view_tick = 0,
        .fire_value = 0,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);

    // Pre-fill + kill host.
    var i: u32 = 0;
    while (i < 4) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    stub.view_tick = 3;
    stub.fire_value = 1;
    i = 0;
    while (i < 60) : (i += 1) {
        if (h.latest_tick >= 2) stub.view_tick = h.latest_tick - 1;
        tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
        if (rig.sim.health.hp[vitals.HOST_INDEX] == 0) break;
    }
    try testing.expectEqual(@as(u16, 0), rig.sim.health.hp[vitals.HOST_INDEX]);
    const host_death_tick = rig.sim.health.death_tick[vitals.HOST_INDEX];

    // Stop the peer from firing, then tick until the respawn
    // delay elapses. Same off-by-one as the peer-respawn test:
    // need one more tick after the loop for `applyRespawns`
    // to observe `tick_index >= death + delay` at the top of
    // its run.
    stub.fire_value = 0;
    while (rig.sim.tick_index < host_death_tick + vitals.RESPAWN_DELAY_TICKS) {
        tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    }
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    // Host is alive again with full HP and a fresh weapon.
    try testing.expectEqual(vitals.MAX_HP, rig.sim.health.hp[vitals.HOST_INDEX]);
    try testing.expectEqual(@as(u32, 0), rig.sim.health.death_tick[vitals.HOST_INDEX]);
    try testing.expectEqual(@as(u32, 1), rig.sim.health.respawn_count[vitals.HOST_INDEX]);
    try testing.expectEqual(@as(u32, 0), rig.sim.weapon.shots_fired);
    try testing.expect(rig.sim.player.on_ground);
}

test "healthResetSlot via re-activate: peer's HP resets even mid-damage" {
    // Simulates the engine's `reconcilePeerPlayers` flow: a peer
    // disconnects mid-damage (HP < MAX_HP), then a fresh
    // connection re-uses the same slot. The engine calls
    // `healthResetSlot` next to `peerActivate`. After the
    // reset, the slot reads at MAX_HP regardless of what it
    // held before. Tests here invoke `healthResetSlot`
    // directly because the test rig bypasses the engine.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 1, math.Vec3.init(-10, 5, 1), 0);
    peers.peerActivate(pp, 2, math.Vec3.init(10, 5, 1), 0);

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    var stub: FireWithViewTickStub = .{
        .target_slot = 1,
        .view_tick = 0,
        .fire_value = 0,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);

    // Apply one hit's worth of damage to peer 2.
    var i: u32 = 0;
    while (i < 4) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    stub.view_tick = 3;
    stub.fire_value = 1;
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    try testing.expect(rig.sim.health.hp[2] < vitals.MAX_HP);

    // Simulate disconnect + fresh connect: engine would call
    // `peerActivate` followed by `healthResetSlot`.
    peers.peerDeactivate(pp, 2);
    peers.peerActivate(pp, 2, math.Vec3.init(10, 5, 1), 0);
    vitals.healthResetSlot(&rig.sim.health, 2);

    // Slot 2 is back at MAX_HP.
    try testing.expectEqual(vitals.MAX_HP, rig.sim.health.hp[2]);
    try testing.expectEqual(@as(u32, 0), rig.sim.health.death_tick[2]);
    // respawn_count is preserved (still 0 here because no death
    // happened, but the contract is "reset preserves").
    try testing.expectEqual(@as(u32, 0), rig.sim.health.respawn_count[2]);
}
