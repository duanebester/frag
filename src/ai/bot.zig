//! AI bot module.
//!
//! Two surfaces under one roof:
//!
//!   1. **`BotDriver`** — deterministic synthetic input generator.
//!      The soak harness (`bench/soak_peer.zig`, `bot_soak.zig`)
//!      drives its peers off this. The driver's purpose is to
//!      exercise the sim+net surface with a reproducible random
//!      walk through `FrameCommand` space — it is *not* an AI.
//!
//!   2. **`Bot`** — actual gameplay AI: perception (BVH ray to the
//!      observer's eye), aim (yaw/pitch snap rate-limited so the
//!      snap isn't superhuman), patrol (pick random arena waypoints
//!      and drive `move_*` axes toward them), and shoot (hold the
//!      `fire` bit when aim is on-target and line-of-sight is
//!      clear). `botUpdate` returns one `FrameCommand` per tick.
//!
//!   3. **`BotContext` + `botContextLookup`** — adapter matching
//!      `sim/tick.zig`'s `PeerInputLookupFn` signature. The engine
//!      registers this as sim's per-peer input lookup in
//!      `--offline --bots N` mode; the same code path the network
//!      server uses (`net.netLookupInputForSim`) then feeds each
//!      tick's bot command into `applyOnePeerInput`. Zero new
//!      sim-side branches — bots ride the existing peer-apply
//!      machinery.
//!
//! Why this lives in `ai/`, not `bench/` or `game/`
//! ------------------------------------------------
//!
//!   * `bench/` is harness-only and the soak driver's purpose
//!     (deterministic stress-test inputs) is a degenerate case of
//!     the real bot's "drive the FrameCommand surface" — keeping
//!     them in one module makes the relationship visible.
//!   * `game/` is *local-player* state (`player.zig`,
//!     `input_state.zig`); a peer driven by AI is conceptually
//!     adjacent but not identical to the held-key state machine,
//!     so a sibling directory keeps the two surfaces from
//!     bleeding into each other's headers.
//!   * The PLAN.md §4 source tree calls out `src/ai/bot.zig` by
//!     name as the home for this code.
//!
//! Spawn / lifecycle
//! -----------------
//!
//! Bots use the same `peer_players` machinery the network server
//! does. The engine activates slots `[0, bot_count)` at init via
//! `peerActivate` and never deactivates them — bots in v1 are
//! permanent fixtures of the offline match. Spawn poses come from
//! `peer_players.peerSpawnForSlot`, which round-robins over the
//! box map's two opposing spawns.
//!
//! Engineering rules
//! -----------------
//!
//!   * Zero allocations after init (CLAUDE rule 2). The `Bot`
//!     array lives inline on `Engine`; the patrol target lives
//!     on `Bot`.
//!   * Hard caps (CLAUDE rule 4): bot_count <= `MAX_BOTS` =
//!     `MAX_NET_PLAYERS`. Patrol waypoint repath bounded by
//!     `PATROL_ARRIVE_RADIUS_M`. Aim rate-limited by
//!     `MAX_AIM_DELTA_POINTS_PER_TICK`.
//!   * Each public function under 70 lines (CLAUDE rule 5).
//!   * Two-plus assertions per function (CLAUDE rule 3).
//!   * Primitive args on hot leaves (CLAUDE rule 20):
//!     `checkLineOfSight`, `computeAimDeltas` take primitives
//!     rather than `*Bot` so the compiler can register-cache
//!     them.
//!   * Explicit `u32` ticks (CLAUDE rule 15).

const std = @import("std");
const assert = std.debug.assert;

const accel = @import("../core/bvh.zig");
const input_state = @import("../game/input_state.zig");
const limits = @import("../limits.zig");
const maps = @import("../maps/maps.zig");
const math = @import("../core/math.zig");
const peers = @import("../sim/peer_players.zig");
const pawn = @import("../game/player.zig");
const figure = @import("../geom/figure.zig");
const random = @import("../core/rng.zig");

// =============================================================================
// BotDriver tunables
// =============================================================================

/// Fire duty-cycle period in ticks. ~2 s at 128 Hz; the bot
/// holds the trigger for the first half of every period and
/// releases for the second half. The phase is offset by `slot`
/// so peers don't all fire on the same tick (which would amplify
/// peak per-tick cost in a way that's unrepresentative of a real
/// match).
const FIRE_PERIOD_TICKS: u32 = 256;

/// Half of `FIRE_PERIOD_TICKS`. Asserted to stay synchronised.
const FIRE_HOLD_TICKS: u32 = FIRE_PERIOD_TICKS / 2;

comptime {
    assert(FIRE_PERIOD_TICKS == FIRE_HOLD_TICKS * 2);
    // Period must be > the weapon's per-shot cooldown so a hold
    // window emits multiple shots — otherwise the duty cycle
    // collapses to one-shot-per-period and never exercises the
    // "held trigger" code path. Pass 7.3's `weapons.zig` ships
    // ~13 ticks of cooldown @ 128 Hz, so 128 hold ticks ≈ 10
    // shots per period.
    assert(FIRE_HOLD_TICKS > 13);
}

/// Mouse delta clamp, in points-per-tick. The look direction
/// rotates at most `MAX_MOUSE_DELTA_POINTS *
/// MOUSE_SENSITIVITY_RAD_PER_POINT` rad per tick — a tight
/// bound that keeps the bot's view stable enough for the
/// lag-comp rewind to consistently find peer capsules in its
/// field of view.
const MAX_MOUSE_DELTA_POINTS: f32 = 2.0;

/// IIR low-pass coefficient on the per-tick mouse delta. Each
/// tick: `delta_next = lerp(rng_raw, prev_delta, alpha)`. With
/// `alpha = 0.85` the corner is around `(1 - alpha) * 128 ≈
/// 19 Hz` — slow enough to feel like a human's wrist motion
/// rather than a Brownian-noise scrub.
const MOUSE_DELTA_LP_ALPHA: f32 = 0.85;

/// Movement axis change period in ticks. The driver re-rolls
/// `move_forward` and `move_right` from `{-1, 0, +1}` every
/// `MOVE_CHANGE_PERIOD_TICKS` ticks; in between the held axis
/// values are constant. ~0.5 s at 128 Hz.
const MOVE_CHANGE_PERIOD_TICKS: u32 = 64;

// =============================================================================
// BotDriver
// =============================================================================

/// Deterministic synthetic input generator used by the Pass 8.9
/// soak harness. Each call to `next` produces one `FrameCommand`
/// and is bit-deterministic in `(seed, slot, tick)`. Pass 7.6
/// keeps this surface intact — only its home moved.
///
/// `Bot` (below) wraps this driver and *replaces* its `next`
/// output with a perception-driven AI command on every tick.
/// The driver's RNG state is reused as the bot's source of
/// pseudo-randomness for patrol waypoint choice, so the
/// determinism property survives into AI mode for free.
pub const BotDriver = struct {
    rng: random.Rng,
    slot: u32,
    last_mouse_delta_x: f32,
    last_mouse_delta_y: f32,
    cached_move_forward: f32,
    cached_move_right: f32,
};

/// Initialise a driver in place. The seed is mixed with the
/// slot via splitmix64 so two drivers built from the same
/// `global_seed` with different slots produce *different*
/// streams (CLAUDE rule 11: positive statement of "(seed, slot)
/// is the unique stream key").
///
/// CLAUDE rule 5: 16 lines.
pub fn botDriverInitInPlace(
    self: *BotDriver,
    global_seed: u64,
    slot: u32,
) void {
    // Pre: slot is in the legal range for the bot soak. The
    // harness owns the cap (`MAX_BOTS`) and asserts it at the
    // SoakPeer layer; we mirror the assertion here in case a
    // future test driver passes a stray value.
    assert(slot < 64);

    var s = global_seed ^ (@as(u64, slot) *% 0x9E3779B97F4A7C15);
    s = random.splitMix64(&s);
    random.initInPlace(&self.rng, s);

    self.slot = slot;
    self.last_mouse_delta_x = 0;
    self.last_mouse_delta_y = 0;
    self.cached_move_forward = 0;
    self.cached_move_right = 0;

    // Post: subsequent reads see what we just stored.
    assert(self.slot == slot);
    assert(self.last_mouse_delta_x == 0);
}

/// Produce one synthetic `FrameCommand` for `tick`. Reads +
/// advances the driver's RNG state. Bit-deterministic in
/// `(driver_initial_state, tick)`.
///
/// Used by the Pass 8.9 soak harness directly. The new `Bot`
/// path in this module does *not* call `next` — perception +
/// aim produces a different command each tick. `next` is left
/// pub-exported only for the soak harness's continued use.
///
/// CLAUDE rule 5: 36 lines.
pub fn next(self: *BotDriver, tick: u32) input_state.FrameCommand {
    // 1. Movement axes — re-rolled every `MOVE_CHANGE_PERIOD_TICKS`,
    //    held constant in between.
    if (tick % MOVE_CHANGE_PERIOD_TICKS == 0) {
        self.cached_move_forward = nextAxis(&self.rng);
        self.cached_move_right = nextAxis(&self.rng);
    }

    // 2. Mouse delta — random raw value in [-MAX, +MAX] passed
    //    through a one-pole IIR low-pass.
    const raw_x = random.next_range_f32(
        &self.rng,
        -MAX_MOUSE_DELTA_POINTS,
        MAX_MOUSE_DELTA_POINTS,
    );
    const raw_y = random.next_range_f32(
        &self.rng,
        -MAX_MOUSE_DELTA_POINTS,
        MAX_MOUSE_DELTA_POINTS,
    );
    const dx = lowPass(self.last_mouse_delta_x, raw_x, MOUSE_DELTA_LP_ALPHA);
    const dy = lowPass(self.last_mouse_delta_y, raw_y, MOUSE_DELTA_LP_ALPHA);
    self.last_mouse_delta_x = dx;
    self.last_mouse_delta_y = dy;

    // 3. Fire bit — duty-cycle phased by `slot`.
    const phased_tick = tick +% (self.slot *% (FIRE_HOLD_TICKS / 4));
    const fire: f32 = if (phased_tick % FIRE_PERIOD_TICKS < FIRE_HOLD_TICKS) 1.0 else 0.0;

    // 4. Pack into a `FrameCommand`. `view_tick` stays at the
    //    default `0` — the harness stamps the real value before
    //    calling `clientSendInput`, matching the engine path.
    const cmd: input_state.FrameCommand = .{
        .move_forward = self.cached_move_forward,
        .move_right = self.cached_move_right,
        .jump = 0,
        .fire = fire,
        .mouse_delta_x = dx,
        .mouse_delta_y = dy,
    };

    assert(cmd.move_forward >= -1.0 and cmd.move_forward <= 1.0);
    assert(cmd.move_right >= -1.0 and cmd.move_right <= 1.0);
    assert(cmd.fire == 0.0 or cmd.fire == 1.0);
    assert(@abs(cmd.mouse_delta_x) <= MAX_MOUSE_DELTA_POINTS);
    assert(@abs(cmd.mouse_delta_y) <= MAX_MOUSE_DELTA_POINTS);
    return cmd;
}

// =============================================================================
// Bot AI tunables
// =============================================================================

/// Hard cap on the number of bots in offline mode. Equal to
/// `MAX_NET_PLAYERS` because bots occupy peer slots and there
/// are exactly that many slots. CLAUDE rule 4.
pub const MAX_BOTS: u32 = limits.MAX_NET_PLAYERS;

/// Bot can see at most this far. Beyond it, the bot patrols
/// regardless of true line-of-sight. Matches the v1 hitscan
/// range (`HITSCAN_MAX_RANGE_M = 100 m` in `weapons.zig`) but
/// trimmed to 60 m so the bot's perception envelope is slightly
/// smaller than its weapon's range — gives the host a beat to
/// duck behind cover before a bot pivots and fires.
pub const SIGHT_RANGE_M: f32 = 60.0;

/// When patrolling, the bot is "arrived" within this XY distance
/// of its current target. Below this it re-rolls a new target.
/// Tight enough that the bot doesn't dawdle near a corner; loose
/// enough that capsule sweep slop doesn't trap it in a perpetual
/// re-roll loop.
const PATROL_ARRIVE_RADIUS_M: f32 = 1.5;

/// Margin from arena wall for patrol target picking. The capsule
/// radius is 0.4 m and the BVH sweep handles wall contact, but
/// keeping targets a couple metres inside avoids the bot
/// constantly pathing into the wall.
const PATROL_MARGIN_M: f32 = 4.0;

/// Bot fires when the angle between aim and target is below this
/// threshold. ~3° total (yaw + pitch combined), tight enough that
/// blind firing is rare, loose enough that the rate-limited aim
/// snap can usually settle into the firing cone within a couple
/// of ticks.
pub const FIRE_ANGLE_THRESHOLD_RAD: f32 = 0.05;

/// Approach distance when chasing. Bot advances when target is
/// farther than this; holds position when closer. Stops the bot
/// from walking into the host's capsule on point-blank engagements.
const APPROACH_DISTANCE_M: f32 = 6.0;

/// Hard cap on per-tick mouse delta the AI emits. Equivalent to
/// 60 points × 0.0025 rad/point = 0.15 rad/tick = 19.2 rad/s,
/// or ~1100 deg/s. Fast enough to track a strafing target,
/// slow enough that the snap is not super-human (would otherwise
/// land in the firing cone in a single tick from any starting
/// orientation). CLAUDE rule 4: rate cap is the difference
/// between "AI" and "aimbot".
pub const MAX_AIM_DELTA_POINTS_PER_TICK: f32 = 60.0;

/// Patrol-mode aim is gentler — the bot rotates toward its
/// heading at this fraction of the chase rate. Without the
/// damping the bot would spin to face every patrol re-roll, which
/// looks twitchy. CLAUDE rule 11: positive form of "patrol is
/// 30% as fast as chase".
const PATROL_AIM_RATE_FRACTION: f32 = 0.30;

/// Minimum ticks between two bot shots. `SIM_HZ * 10 = 1280` →
/// one bullet every 10 seconds. The host's weapon is full-auto
/// (~10 rounds/s, `weapons.FIRE_COOLDOWN_TICKS = 13`); a bot
/// deliberately taps at this far slower cadence so a 4-bot arena
/// doesn't delete the player the instant they spawn. The AI still
/// *holds* the trigger whenever it's on target (see
/// `chaseAndShoot`); this interval is what collapses those held
/// ticks down to a single shot. Per-bot phase is offset by slot
/// (`botFirstFireOffset`) so the bots don't all fire on the same
/// tick and alpha-strike the player for 4×25 = 100 damage at
/// once. Tunable: raise for gentler bots, lower toward
/// `FIRE_COOLDOWN_TICKS` for something closer to full-auto.
pub const BOT_FIRE_INTERVAL_TICKS: u32 = limits.SIM_HZ * 10;

/// Ticks a bot must hold the host in *continuous* line of sight
/// before it is allowed to fire — a reaction / spawn-protection
/// window. `SIM_HZ * 3 / 2 = 192` → 1.5 s. This is the fix for the
/// "I spawn and instantly die" problem: at match start, and again
/// on every host respawn or corner-peek, the bot sees the host but
/// holds fire until it has tracked them this long — long enough for
/// the host to move off the spawn line. The streak resets whenever
/// line of sight breaks (host ducks behind cover, or respawns out
/// of view), so the window re-applies on every fresh engagement,
/// not just the opening one. CLAUDE rule 16: the *why* is
/// anti-spawn-kill, not realism for its own sake.
pub const BOT_SIGHT_ACQUIRE_TICKS: u32 = limits.SIM_HZ * 3 / 2;

/// Minimum distance (m) a fresh bot spawn keeps from the host. The
/// arena is 64 m wide; 24 m means even a bot running straight in
/// needs ~3 s to reach the host (move speed ~7 m/s) — comfortably
/// longer than `BOT_SIGHT_ACQUIRE_TICKS`. CLAUDE rule 7:
/// back-of-envelope keeps the opening fair.
pub const BOT_SPAWN_MIN_DISTANCE_M: f32 = 24.0;

/// Keep bot spawns this far inside the arena walls so the capsule
/// sweep never starts embedded in a wall brush. Mirrors
/// `PATROL_MARGIN_M`.
const BOT_SPAWN_MARGIN_M: f32 = 4.0;

/// Bounded rejection-sampling budget for a far-enough spawn.
/// CLAUDE rule 4: every loop is capped. If every candidate lands
/// inside the min-distance ring (only likely with the host dead
/// centre of a tiny arena), `botSpawnPose` keeps the farthest one
/// sampled rather than looping forever.
const BOT_SPAWN_MAX_ATTEMPTS: u32 = 32;

/// Bounded rejection-sampling budget for an open patrol waypoint. A map
/// with cover rejects points inside brushes; after this many misses
/// `pickPatrolTarget` falls back to a map spawn, which is open by design.
const PATROL_PICK_MAX_ATTEMPTS: u32 = 16;

/// Every `STUCK_CHECK_TICKS` (0.5 s) a patrolling bot compares its
/// position with the last checkpoint. Less than `STUCK_MIN_PROGRESS_M`
/// of movement means it is pinned against cover, so it re-rolls its
/// target instead of pushing into the wall forever. Walking speed is
/// ~7 m/s, so an unblocked bot covers ~3.5 m per check.
const STUCK_CHECK_TICKS: u32 = 64;
const STUCK_MIN_PROGRESS_M: f32 = 0.5;

/// Clearance used by `hasStandingRoom`, beyond the player capsule.
const STANDING_CLEARANCE_M: f32 = 0.3;

comptime {
    assert(SIGHT_RANGE_M > 0.0);
    assert(PATROL_ARRIVE_RADIUS_M > 0.0);
    assert(PATROL_MARGIN_M > 0.0);
    // `PATROL_MARGIN_M < (playable width)` used to be checked here
    // against `box_map.ARENA_HALF`, but docs/MILESTONE_MAPS.md §6.1
    // retires that scalar: the live map is `maps.active`, a runtime
    // pointer, so this isn't comptime-known even though today's box
    // map happens to bake at comptime. The equivalent check now runs
    // at the top of `pickPatrolTarget`, the one place that has both
    // the tunable and the live map in scope.
    assert(FIRE_ANGLE_THRESHOLD_RAD > 0.0);
    assert(APPROACH_DISTANCE_M > 0.0);
    assert(MAX_AIM_DELTA_POINTS_PER_TICK > 0.0);
    assert(PATROL_AIM_RATE_FRACTION > 0.0);
    assert(PATROL_AIM_RATE_FRACTION <= 1.0);
    // The tap cadence must be at least a second — the whole point
    // is a slow, deliberate shot, not a faster-than-the-gun cap
    // that would never bind. CLAUDE rule 11: positive form.
    assert(BOT_FIRE_INTERVAL_TICKS >= limits.SIM_HZ);
    assert(BOT_SIGHT_ACQUIRE_TICKS > 0);
    assert(BOT_SPAWN_MIN_DISTANCE_M > 0.0);
    assert(BOT_SPAWN_MARGIN_M > 0.0);
    // `BOT_SPAWN_MARGIN_M < (playable width)` and "the standoff fits
    // inside the playable rectangle" used to be checked here against
    // `box_map.ARENA_HALF`. Same reason as `PATROL_MARGIN_M` above:
    // `maps.active` is a runtime pointer, not comptime-known. Both
    // checks now run at the top of `botSpawnPose`, against the live
    // per-axis bounds.
    assert(BOT_SPAWN_MAX_ATTEMPTS > 0);
}

// =============================================================================
// Bot
// =============================================================================

/// One AI agent. Wraps a `BotDriver` (whose RNG state we reuse
/// for patrol waypoint picking) plus the perception / aim state
/// that the driver doesn't have. ~80 B, inlined in `Engine`.
///
/// Field ordering (CLAUDE rule 9): the driver comes first
/// because it's the largest contiguous block; per-tick scratch
/// follows in update order.
pub const Bot = struct {
    /// Source of pseudo-randomness for patrol waypoint picking.
    /// Driver's RNG is seeded from `(global_seed, slot)` so the
    /// AI's choices are reproducible from the engine seed alone
    /// — a future replay harness can re-derive an entire match
    /// from `(seed, bot_count, player_input_log)`.
    driver: BotDriver,

    /// Current patrol destination in world XY (z component is
    /// the bot's own z and is ignored). Valid iff `has_target`.
    patrol_target: math.Vec3,

    /// `true` once the bot has picked at least one patrol
    /// target. Starts `false` so the first `botUpdate` call
    /// rolls one rather than walking toward `(0, 0)`.
    has_target: bool,

    /// Last tick at which `checkLineOfSight` returned true.
    /// `0` is the "never seen" sentinel — fine because tick
    /// 0 is also the snapshot-history sentinel and bots can
    /// never legitimately fire on tick 0 (they spawn that
    /// tick and need at least one update to set up their aim).
    last_seen_player_tick: u32,

    /// First tick of the bot's *current* continuous line-of-sight
    /// streak on the host. `botUpdate` restarts it whenever the
    /// streak breaks (a gap since `last_seen_player_tick`) and
    /// suppresses fire until `tick >= sight_acquired_tick +
    /// BOT_SIGHT_ACQUIRE_TICKS` — the spawn / peek reaction window
    /// that stops a freshly-spawned host being deleted on sight.
    /// Pairs with `last_seen_player_tick`: the two bracket the
    /// streak (its first and latest tick).
    sight_acquired_tick: u32,

    /// Earliest tick at which this bot may fire again. Enforces
    /// the `BOT_FIRE_INTERVAL_TICKS` tap cadence: `botUpdate`
    /// suppresses the on-target fire bit until `tick` reaches
    /// this, then pushes it a full interval into the future on
    /// the shot. Seeded per-slot by `botFirstFireOffset` so the
    /// bots' opening shots are spread across the interval rather
    /// than landing on the same tick.
    next_fire_tick: u32,

    /// Stuck detection checkpoint (see `STUCK_CHECK_TICKS`).
    stuck_check_tick: u32,
    stuck_check_position: math.Vec3,
};

/// Initialise a bot in place. CLAUDE rule 13 — out-pointer.
/// Driver seeding follows the same `(seed, slot)` contract the
/// soak harness uses, so a `bot_count = 4, seed = X` run is
/// byte-deterministic in the AI's choices.
///
/// CLAUDE rule 5: 12 lines.
pub fn botInitInPlace(self: *Bot, global_seed: u64, slot: u32) void {
    assert(slot < MAX_BOTS);

    botDriverInitInPlace(&self.driver, global_seed, slot);
    self.patrol_target = math.Vec3.zero;
    self.has_target = false;
    self.last_seen_player_tick = 0;
    self.sight_acquired_tick = 0;
    self.next_fire_tick = botFirstFireOffset(slot);
    self.stuck_check_tick = 0;
    self.stuck_check_position = math.Vec3.zero;

    // Post: subsequent botUpdate sees the "no target yet" branch
    // on its first invocation. CLAUDE rule 11: positive form.
    assert(!self.has_target);
    // Post: the staggered first-fire offset lands within one
    // interval, so no bot waits more than 10 s for its first shot.
    assert(self.next_fire_tick < BOT_FIRE_INTERVAL_TICKS);
}

/// Deterministic per-slot offset in `[0, BOT_FIRE_INTERVAL_TICKS)`
/// for a bot's first shot. Multiplying the slot by the 32-bit
/// golden-ratio constant (Knuth multiplicative hash; odd, so a
/// bijection mod 2^32 that throws adjacent slots far apart) and
/// reducing mod the interval spreads the slots across the whole
/// window. Without it a freshly-spawned 4-bot arena would fire
/// all four opening shots on the same tick. Pure function of
/// `slot` (CLAUDE rule 20); deterministic, so a replay re-derives
/// the same opening cadence from the bot count alone.
fn botFirstFireOffset(slot: u32) u32 {
    assert(slot < MAX_BOTS);
    const scattered = slot *% 0x9E3779B1;
    const offset = scattered % BOT_FIRE_INTERVAL_TICKS;
    // Post: the offset stays inside one fire interval (CLAUDE rule 3).
    assert(offset < BOT_FIRE_INTERVAL_TICKS);
    return offset;
}

/// Pick a deterministic-random spawn pose for an offline bot,
/// biased far from the host. Rejection-samples up to
/// `BOT_SPAWN_MAX_ATTEMPTS` points in the arena's playable
/// rectangle, taking the first that clears `BOT_SPAWN_MIN_DISTANCE_M`
/// from `host_xy` (else the farthest sampled), and faces the host.
///
/// Why not `peer_players.peerSpawnForSlot`: that round-robins the
/// box map's two fixed spawns, which put bot slot 0 *on* the host's
/// own spawn and kept every bot ~20 m away on the same axis. This
/// scatters bots across the arena and guarantees a standoff so the
/// host isn't deleted before it can move (pairs with
/// `BOT_SIGHT_ACQUIRE_TICKS`). Seeded from `(global_seed, slot)` so
/// the opening layout replays from CLI args alone. The z component
/// is ignored downstream — `peerActivate` lifts the capsule to
/// `PLAYER_HEIGHT/2`.
///
/// CLAUDE rule 5: under 70 lines.
pub fn botSpawnPose(
    global_seed: u64,
    slot: u32,
    host_xy: math.Vec3,
    bvh: *const accel.Bvh,
) struct { xy: math.Vec3, yaw: f32 } {
    // Two preconditions per CLAUDE rule 3.
    assert(slot < MAX_BOTS);
    assert(std.math.isFinite(host_xy.x()));
    assert(std.math.isFinite(host_xy.y()));

    // Independent RNG stream from the patrol driver: salt the seed
    // with an arbitrary odd constant so a bot's spawn pick doesn't
    // consume bits from (or correlate with) its patrol stream
    // (CLAUDE rule 10 — keep the streams decoupled).
    var seed_state = global_seed ^
        (@as(u64, slot) *% 0x9E3779B97F4A7C15) ^ 0xD1B54A32D192ED03;
    const seed = random.splitMix64(&seed_state);
    var rng: random.Rng = undefined;
    random.initInPlace(&rng, seed);

    // Per-axis, per-side sampling bounds — §6.1 retires the old
    // square-and-centred `ARENA_HALF` scalar (CLAUDE rule 11).
    const min_x = maps.active.bounds_min.x() + BOT_SPAWN_MARGIN_M;
    const max_x = maps.active.bounds_max.x() - BOT_SPAWN_MARGIN_M;
    const min_y = maps.active.bounds_min.y() + BOT_SPAWN_MARGIN_M;
    const max_y = maps.active.bounds_max.y() - BOT_SPAWN_MARGIN_M;
    // Pair assertion (CLAUDE rule 3) replacing the old `max_xy > 0.0`.
    assert(min_x < max_x);
    assert(min_y < max_y);
    // Moved from the top-of-file comptime block: `maps.active` is a
    // runtime pointer, so this can't run at comptime (CLAUDE rule 16
    // — the check still exists, it just moved).
    assert(BOT_SPAWN_MIN_DISTANCE_M < @max(max_x - min_x, max_y - min_y));
    const min_dist_sq = BOT_SPAWN_MIN_DISTANCE_M * BOT_SPAWN_MIN_DISTANCE_M;

    // Fallback: the map spawn farthest from the host. Spawns are open
    // floor by design, so even if every sample lands in cover the bot
    // never starts embedded in a brush.
    const fallback = farthestSpawn(host_xy);
    var best_x: f32 = fallback.x();
    var best_y: f32 = fallback.y();
    // -1 so the first open sample always replaces the fallback; the
    // fallback is only for when no sample has standing room.
    var best_dist_sq: f32 = -1.0;

    var attempt: u32 = 0;
    while (attempt < BOT_SPAWN_MAX_ATTEMPTS) : (attempt += 1) {
        const x = random.next_range_f32(&rng, min_x, max_x);
        const y = random.next_range_f32(&rng, min_y, max_y);
        if (!hasStandingRoom(bvh, x, y)) continue;
        const dx = x - host_xy.x();
        const dy = y - host_xy.y();
        const dist_sq = dx * dx + dy * dy;
        if (dist_sq > best_dist_sq) {
            best_dist_sq = dist_sq;
            best_x = x;
            best_y = y;
        }
        // Positive form: stop as soon as we clear the standoff ring.
        if (dist_sq >= min_dist_sq) break;
    }

    // Face the host from the chosen spot.
    const yaw = std.math.atan2(host_xy.y() - best_y, host_xy.x() - best_x);
    assert(std.math.isFinite(yaw));
    // Post: inside the map (a sample is inside the margin rectangle;
    // the fallback is a validated spawn). Positive form, rule 11.
    assert(best_x >= maps.active.bounds_min.x());
    assert(best_x <= maps.active.bounds_max.x());
    assert(best_y >= maps.active.bounds_min.y());
    assert(best_y <= maps.active.bounds_max.y());
    return .{ .xy = math.Vec3.init(best_x, best_y, 0), .yaw = yaw };
}

/// True when a player could stand on the ground floor at `(x, y)`:
/// nothing solid above the floor within a player's height (an upward
/// ray from just above z = 0), and nothing within capsule radius plus
/// clearance at waist height (four horizontal rays). Rays are
/// two-sided, so a point inside a brush hits that brush from inside
/// and is rejected. Points on raised surfaces (the catwalk) also fail,
/// which only means bots never *target* them; they can still walk up.
///
/// Control plane, called a handful of times per waypoint pick — five
/// short BVH rays, a few microseconds.
pub fn hasStandingRoom(bvh: *const accel.Bvh, x: f32, y: f32) bool {
    assert(std.math.isFinite(x));
    assert(std.math.isFinite(y));

    // One long upward ray answers two questions. Its first hit must be
    // above head height, and must face *down* (toward the ray). A hit
    // facing up means the ray started inside a solid and is leaving
    // through its top: a point inside a pillar or block wider than the
    // side rays below. Brush normals all point outward, so this is exact.
    const floor_point = math.Vec3.init(x, y, 0.05);
    const up_length = maps.active.bounds_max.z() + 1.0;
    const up_hit = accel.traceRay(bvh, math.Ray.init(floor_point, math.Vec3.z_axis), up_length);
    if (up_hit.hit) {
        if (up_hit.t < figure.PLAYER_HEIGHT + STANDING_CLEARANCE_M) return false;
        if (faceNormal(up_hit.tri_id).z() > 0) return false;
    }

    // Four long horizontal rays at waist height, with the same facing
    // test: a wall within capsule reach rejects, and a first hit facing
    // away from the point means the point is inside that solid. The
    // upward test alone misses solids whose top is coplanar with the
    // ceiling (floor-to-ceiling pillars), so both are needed.
    const side_length = figure.PLAYER_RADIUS + STANDING_CLEARANCE_M;
    const map_span = maps.active.bounds_max.sub(maps.active.bounds_min).length();
    const waist = math.Vec3.init(x, y, figure.PLAYER_HEIGHT * 0.5);
    const directions = [_]math.Vec3{
        math.Vec3.init(1, 0, 0), math.Vec3.init(-1, 0, 0),
        math.Vec3.init(0, 1, 0), math.Vec3.init(0, -1, 0),
    };
    for (directions) |direction| {
        const hit = accel.traceRay(bvh, math.Ray.init(waist, direction), map_span);
        if (!hit.hit) continue;
        if (hit.t < side_length) return false;
        if (faceNormal(hit.tri_id).dot(direction) > 0) return false;
    }
    return true;
}

/// Outward normal of baked triangle `tri_id` in `maps.active`. Brushes
/// emit flat per-face normals, so the first vertex's normal is the
/// face's (cylinder sides are radial, still outward).
fn faceNormal(tri_id: u32) math.Vec3 {
    const first_index = tri_id * 3;
    assert(first_index + 2 < maps.active.indices.len); // BVH built from `maps.active`.
    const normal = maps.active.vertices[maps.active.indices[first_index]].normal;
    assert(std.math.isFinite(normal.x()));
    return normal;
}

fn horizontalDistanceSquared(a: math.Vec3, b: math.Vec3) f32 {
    const dx = a.x() - b.x();
    const dy = a.y() - b.y();
    const result = dx * dx + dy * dy;
    assert(std.math.isFinite(result));
    assert(result >= 0);
    return result;
}

/// The map spawn farthest from `from` in XY. Spawns are validated to
/// sit inside the map, and maps place them on open floor.
fn farthestSpawn(from: math.Vec3) math.Vec3 {
    const spawns = maps.active.spawns;
    assert(spawns.len > 0);
    var best = spawns[0];
    for (spawns[1..]) |spawn| {
        if (horizontalDistanceSquared(spawn, from) > horizontalDistanceSquared(best, from)) best = spawn;
    }
    assert(horizontalDistanceSquared(best, from) >= horizontalDistanceSquared(spawns[0], from));
    return best;
}

/// Produce one `FrameCommand` for this bot at `tick`. Three
/// behaviours:
///
///   * **Chase + shoot**: when line-of-sight to `observer` is
///     clear (BVH ray hits nothing before the observer's eye,
///     within `SIGHT_RANGE_M`), snap aim toward the observer
///     and hold fire when the aim error is small enough.
///   * **Patrol**: when LOS is blocked, walk toward the current
///     patrol target. Re-roll the target on arrival or when
///     none has been picked yet.
///   * (No third state in v1 — chase and patrol cover the PLAN
///     §7 Phase 7 "patrol + see-player + shoot" surface.)
///
/// CLAUDE rule 5: 22 lines.
pub fn botUpdate(
    self: *Bot,
    me: *const pawn.Player,
    observer: *const pawn.Player,
    bvh: *const accel.Bvh,
    tick_index: u32,
) input_state.FrameCommand {
    // Two preconditions per CLAUDE rule 3 — finite pose, finite
    // observer pose. The capsule sweep would already trip if
    // either were non-finite, but asserting at the AI entry
    // gives a clearer crash site.
    assert(std.math.isFinite(me.yaw));
    assert(std.math.isFinite(observer.yaw));

    if (checkLineOfSight(me, observer, bvh)) {
        // Track the continuous-sight streak. A gap since the last
        // seen tick — first acquisition, or re-acquisition after the
        // host broke line of sight / respawned out of view — restarts
        // the reaction window. CLAUDE rule 11: act on the implication
        // with a single-line `if`.
        const reacquired = (self.last_seen_player_tick +% 1 != tick_index);
        if (reacquired) self.sight_acquired_tick = tick_index;
        self.last_seen_player_tick = tick_index;

        var cmd = chaseAndShoot(me, observer);
        // Spawn / acquisition protection (see BOT_SIGHT_ACQUIRE_TICKS):
        // hold fire until the bot has tracked the host for the
        // reaction window. Positive form — fire is allowed once the
        // streak is old enough.
        const acquired = (tick_index >= self.sight_acquired_tick +% BOT_SIGHT_ACQUIRE_TICKS);
        if (!acquired) cmd.fire = 0;

        return throttleFire(&self.next_fire_tick, cmd, tick_index);
    }
    return patrol(self, me, bvh, tick_index);
}

/// Gate `cmd.fire` through the per-bot tap cadence. `chaseAndShoot`
/// sets `fire` on every on-target tick (the AI holds the trigger);
/// this lets that through only once per `BOT_FIRE_INTERVAL_TICKS`,
/// then pushes the next allowed shot a full interval out. A
/// suppressed tick leaves `next_fire_tick` untouched, so the bot
/// fires on the first on-target tick *after* the interval elapses
/// rather than needing to be aimed on one exact tick. Takes a
/// `*u32` rather than `*Bot` so the leaf stays primitive (CLAUDE
/// rule 20) and `botUpdate` keeps all bot-state mutation visible.
fn throttleFire(
    next_fire_tick: *u32,
    cmd: input_state.FrameCommand,
    tick: u32,
) input_state.FrameCommand {
    // Two preconditions per CLAUDE rule 3.
    assert(cmd.fire == 0.0 or cmd.fire == 1.0);
    assert(std.math.isFinite(cmd.mouse_delta_x));

    var out = cmd;
    if (out.fire > 0.5) {
        if (tick >= next_fire_tick.*) {
            next_fire_tick.* = tick +% BOT_FIRE_INTERVAL_TICKS;
        } else {
            out.fire = 0;
        }
    }

    // Post: still a clean 0/1 fire bit for the weapon gate.
    assert(out.fire == 0.0 or out.fire == 1.0);
    return out;
}

// =============================================================================
// BotContext — PeerInputLookupFn adapter
// =============================================================================

/// Adapter context the engine hands to sim alongside
/// `botContextLookup` in `--offline --bots N` mode. Holds the
/// borrowed pointers the AI needs per call.
///
/// Why a struct rather than four separate sim attach helpers:
/// `PeerInputLookupFn` takes a single `*anyopaque` ctx, and the
/// AI needs four pointers (bots, peer_players for self-pose,
/// observer, bvh). Bundling them keeps the adapter call shape
/// stable and the lookup function trivially testable.
///
/// Lifetime: borrowed for the engine's lifetime. The struct is
/// stored inline on `Engine` so its address is stable across
/// the run (engine itself is heap-allocated). CLAUDE rule 10
/// (shrink scope): no copies, no aliases.
pub const BotContext = struct {
    /// Per-slot AI state. Same indexing as `peer_players` — bot
    /// at slot N corresponds to peer slot N. The array is
    /// sized for `MAX_BOTS = MAX_NET_PLAYERS` slots and only
    /// `[0, bot_count)` are valid.
    bots: *[MAX_BOTS]Bot,

    /// Peer players ring. The bot reads its own pose from
    /// `peer_players.players[slot]`; the engine reads its
    /// output and applies the command via the same per-peer
    /// apply path the network server uses.
    peer_players: *const peers.PeerPlayers,

    /// The local player — the bot's perception target. v1 has
    /// exactly one observer (the host); a future cooperative
    /// mode would extend the AI to scan multiple targets.
    observer: *const pawn.Player,

    /// Static-level BVH for line-of-sight ray tests.
    bvh: *const accel.Bvh,

    /// Number of active bots. Slot indices `[0, bot_count)` are
    /// AI-driven; anything ≥ is unused and the adapter returns
    /// `null`, falling sim through to the carry-forward path
    /// (which for a slot the engine never activated is a no-op
    /// because `peer_players.state[slot] == .inactive`).
    bot_count: u32,
};

/// `PeerInputLookupFn`-shape adapter. Called once per active
/// peer slot per tick from `sim/tick.zig:applyOnePeerInput`.
///
/// Returns `null` when `slot >= bot_count`, matching the
/// "no input ring entry for this peer" semantic the network
/// server uses for a peer-with-no-recent-input. In bot mode
/// the only legitimate path through that branch is "slot
/// beyond bot_count", because we always have an AI command
/// to hand back for an active bot slot.
///
/// CLAUDE rule 5: 16 lines.
pub fn botContextLookup(
    ctx: *anyopaque,
    slot: u32,
    tick: u64,
) ?input_state.FrameCommand {
    const self: *BotContext = @ptrCast(@alignCast(ctx));
    // Two preconditions per CLAUDE rule 3.
    assert(slot < limits.MAX_NET_PLAYERS);
    assert(tick <= std.math.maxInt(u32));

    if (slot >= self.bot_count) return null;

    const me = &self.peer_players.players[slot];
    var cmd = botUpdate(
        &self.bots[slot],
        me,
        self.observer,
        self.bvh,
        @intCast(tick),
    );
    // Bots never lag-comp rewind — they fire against the live
    // host pose via the offline live-capsule fallback in
    // `buildLagcompCapsules`. Stamp 0 so the rewind path stays
    // on the "no rewind requested" branch (which the offline
    // engine's `player_history == null` also takes).
    cmd.view_tick = 0;
    return cmd;
}

// =============================================================================
// Internal AI helpers (CLAUDE rule 20: primitive-ish leaves)
// =============================================================================

/// Ray from `me`'s eye to `target`'s eye against the static BVH.
/// Returns true when the ray reaches the target without the BVH
/// reporting a hit at a smaller `t`. The 0.1 m tolerance below
/// the distance accounts for the target standing slightly past
/// a wall edge — without it, glancing geometry near the eye
/// trips a false-blocked.
///
/// Treats the target as a point (its eye position), not a
/// capsule — conservative toward "we can see them" which is the
/// right bias for AI perception: a partial line-of-sight to the
/// eye is good enough to take a shot. The shot itself goes
/// through the proper capsule trace in `weapons.update`.
///
/// CLAUDE rule 5: 22 lines.
fn checkLineOfSight(
    me: *const pawn.Player,
    target: *const pawn.Player,
    bvh: *const accel.Bvh,
) bool {
    const eye = pawn.eyePosition(me);
    const target_eye = pawn.eyePosition(target);
    const delta = target_eye.sub(eye);
    const dist_sq = delta.lengthSquared();

    // Two early-out branches: degenerate (target at our eye) and
    // out-of-range. CLAUDE rule 11 (positive form): both are
    // "no line of sight".
    if (dist_sq < 1e-6) return false;
    if (dist_sq > SIGHT_RANGE_M * SIGHT_RANGE_M) return false;

    const dist = std.math.sqrt(dist_sq);
    const dir = delta.scale(1.0 / dist);
    // `math.Ray.init` asserts unit length within 1e-3; the
    // explicit normalise above guarantees it within float
    // round-off.
    const ray = math.Ray.init(eye, dir);
    const hit = accel.traceRay(bvh, ray, dist);
    if (!hit.hit) return true;
    // Hit at a smaller `t` means a wall blocks the shot.
    return hit.t >= dist - 0.1;
}

/// Chase + shoot mode. Snap aim toward `target` at the rate-
/// limited speed; advance if far, hold position if close;
/// hold fire when aim is on-target.
///
/// `me` is read but never mutated — the caller (sim's
/// per-peer apply path) integrates the resulting command
/// through `pawn.update`.
///
/// CLAUDE rule 5: 38 lines.
fn chaseAndShoot(
    me: *const pawn.Player,
    target: *const pawn.Player,
) input_state.FrameCommand {
    // Aim at the target's body centre, not its eye. The eye line sits
    // in the head band of the two-cylinder model, so aiming there
    // would make the bot land one-tap headshots; the torso aim gives
    // the intended 4-shot body TTK. Perception (`checkLineOfSight`)
    // still probes the eye — that's a visibility question, not where
    // the shot lands.
    const aim = aimAt(me, pawn.bodyCenterPosition(target));
    assert(aim.fire == 0.0 or aim.fire == 1.0);
    assert(aim.horizontal_distance_m >= 0.0);

    // Approach: advance until close. Strafe is zero in chase
    // mode — straight-line approach simplifies the AI without
    // making it visibly trivial (the host can still juke
    // because the rate-limited aim doesn't track instantly).
    const move_forward: f32 = if (aim.horizontal_distance_m > APPROACH_DISTANCE_M) 1.0 else 0.0;

    return .{
        .move_forward = move_forward,
        .move_right = 0,
        .jump = 0,
        .fire = aim.fire,
        .mouse_delta_x = aim.dx,
        .mouse_delta_y = aim.dy,
    };
}

/// One tick of turning toward `aim_point` from `me`'s eye, rate-limited
/// like a human wrist, with the trigger pulled once the aim settles.
pub const Aim = struct {
    dx: f32,
    dy: f32,
    fire: f32,
    horizontal_distance_m: f32,
};

/// Turn toward `aim_point` and decide whether to fire. Shared by the
/// gameplay bot and the VOPR (`vopr.zig`), so the VOPR's fights use the
/// same aim the game does.
pub fn aimAt(me: *const pawn.Player, aim_point: math.Vec3) Aim {
    const delta = aim_point.sub(pawn.eyePosition(me));
    const dx = delta.x();
    const dy = delta.y();
    const dz = delta.z();
    assert(std.math.isFinite(dx));
    assert(std.math.isFinite(dz));

    const desired_yaw = std.math.atan2(dy, dx);
    const horizontal_distance = std.math.sqrt(dx * dx + dy * dy);
    const desired_pitch: f32 = if (horizontal_distance > 1e-6)
        std.math.atan2(dz, horizontal_distance)
    else
        0.0;

    const turn = computeAimDeltas(
        me.yaw,
        me.pitch,
        desired_yaw,
        desired_pitch,
        MAX_AIM_DELTA_POINTS_PER_TICK,
    );

    // Fire gate (see `fireGate`): the trigger is pulled the tick
    // the *pre-rotation* aim error first falls inside the
    // threshold, the same semantic as a player squeezing the
    // moment the reticle settles. CLAUDE rule 11: positive form.
    const yaw_err = wrapToPi(desired_yaw - me.yaw);
    const pitch_err = desired_pitch - me.pitch;
    return .{
        .dx = turn.dx,
        .dy = turn.dy,
        .fire = if (fireGate(yaw_err, pitch_err)) 1.0 else 0.0,
        .horizontal_distance_m = horizontal_distance,
    };
}

/// Fire-gate decision: true once both yaw and pitch errors fall
/// inside `FIRE_ANGLE_THRESHOLD_RAD`. Evaluated on the pre-rotation
/// error so the bot fires the tick it first lines up.
///
/// Why this gate matters beyond "bots can shoot": a missed shot
/// stamps a decal on whatever wall it hits, and decals are how the
/// level visually accumulates the firefight. With the gate disabled
/// bots became target dummies and the box-map walls stayed pristine
/// — "we lost bullet holes" was the symptom. Decals on `.capsule`
/// hits are suppressed elsewhere, so this only produces wall decals
/// from missed bot shots, never floating ones on the host capsule.
///
/// CLAUDE rule 20: primitive args, no `*Bot`.
fn fireGate(yaw_err: f32, pitch_err: f32) bool {
    assert(std.math.isFinite(yaw_err));
    assert(std.math.isFinite(pitch_err));
    return @abs(yaw_err) < FIRE_ANGLE_THRESHOLD_RAD and
        @abs(pitch_err) < FIRE_ANGLE_THRESHOLD_RAD;
}

/// Every `STUCK_CHECK_TICKS`, compare the bot's position with the last
/// checkpoint and move the checkpoint. Returns true when the bot moved
/// less than `STUCK_MIN_PROGRESS_M` since then. Tick-driven, so it is
/// deterministic like the rest of the bot.
fn patrolCheckStuck(self: *Bot, my_pos: math.Vec3, tick_index: u32) bool {
    assert(std.math.isFinite(my_pos.x()));
    assert(STUCK_CHECK_TICKS > 0);
    if (tick_index -% self.stuck_check_tick < STUCK_CHECK_TICKS) return false;

    const moved_sq = horizontalDistanceSquared(my_pos, self.stuck_check_position);
    self.stuck_check_tick = tick_index;
    self.stuck_check_position = my_pos;
    return moved_sq < STUCK_MIN_PROGRESS_M * STUCK_MIN_PROGRESS_M;
}

/// Patrol mode. Pick a new random arena waypoint when none is
/// set or the current one is reached; otherwise drive
/// `move_forward` / `move_right` toward the target and slowly
/// rotate facing.
///
/// CLAUDE rule 5: 38 lines.
fn patrol(
    self: *Bot,
    me: *const pawn.Player,
    bvh: *const accel.Bvh,
    tick_index: u32,
) input_state.FrameCommand {
    // Finite-pose precondition (CLAUDE rule 3): the projections
    // and the aim rotation below assume finite inputs.
    assert(std.math.isFinite(me.yaw));
    assert(std.math.isFinite(me.position.x()));
    const my_pos = me.position;
    const dx_t = self.patrol_target.x() - my_pos.x();
    const dy_t = self.patrol_target.y() - my_pos.y();
    const dist_sq = dx_t * dx_t + dy_t * dy_t;

    // Re-roll if no target yet or arrived. Re-roll is the only
    // RNG consumption in the AI path — kept here so the
    // determinism story is "one re-roll per arrival".
    // A bot pinned against cover (no progress since the last
    // checkpoint) re-rolls too, so it never pushes into a wall forever.
    const arrived = dist_sq < PATROL_ARRIVE_RADIUS_M * PATROL_ARRIVE_RADIUS_M;
    const stuck = patrolCheckStuck(self, my_pos, tick_index);
    if (!self.has_target or arrived or stuck) {
        pickPatrolTarget(self, my_pos, bvh);
    }

    // Re-read target after a possible re-roll, then compute the
    // direction. `dist_sq` may now be different.
    const tdx = self.patrol_target.x() - my_pos.x();
    const tdy = self.patrol_target.y() - my_pos.y();
    const tdist_sq = tdx * tdx + tdy * tdy;
    if (tdist_sq < 1e-6) {
        // Coincident — idle this tick. Next tick the arrive
        // branch re-rolls.
        return input_state.zero_command;
    }
    const tdist = std.math.sqrt(tdist_sq);
    const inv = 1.0 / tdist;
    const tx = tdx * inv;
    const ty = tdy * inv;

    // Project target unit direction onto the bot's forward /
    // right unit axes (XY only — pitch doesn't affect walking).
    // Matches the basis in `player.zig:update`:
    //   forward = (cos_y,  sin_y, 0)
    //   right   = (sin_y, -cos_y, 0)
    const cos_y = std.math.cos(me.yaw);
    const sin_y = std.math.sin(me.yaw);
    const forward_proj = tx * cos_y + ty * sin_y;
    const right_proj = tx * sin_y - ty * cos_y;

    // Gentle aim rotation toward heading.
    const desired_yaw = std.math.atan2(ty, tx);
    const patrol_aim = computeAimDeltas(
        me.yaw,
        0.0, // patrol levels pitch toward horizon — see below
        desired_yaw,
        0.0,
        MAX_AIM_DELTA_POINTS_PER_TICK * PATROL_AIM_RATE_FRACTION,
    );

    return .{
        .move_forward = std.math.clamp(forward_proj, -1.0, 1.0),
        .move_right = std.math.clamp(right_proj, -1.0, 1.0),
        .jump = 0,
        .fire = 0,
        .mouse_delta_x = patrol_aim.dx,
        .mouse_delta_y = patrol_aim.dy,
    };
}

/// Pick a new random patrol waypoint inside the arena's
/// playable XY rectangle. Consumes RNG bits from the bot's
/// driver — deterministic in `(global_seed, slot)` and the
/// per-bot arrival history.
fn pickPatrolTarget(self: *Bot, my_pos: math.Vec3, bvh: *const accel.Bvh) void {
    // Per-axis, per-side sampling bounds (CLAUDE rule 11 — same
    // rationale as `botSpawnPose`: docs/MILESTONE_MAPS.md §6.1 retires
    // the square-and-centred `box_map.ARENA_HALF` scalar).
    const min_x = maps.active.bounds_min.x() + PATROL_MARGIN_M;
    const max_x = maps.active.bounds_max.x() - PATROL_MARGIN_M;
    const min_y = maps.active.bounds_min.y() + PATROL_MARGIN_M;
    const max_y = maps.active.bounds_max.y() - PATROL_MARGIN_M;
    // Pair assertion (CLAUDE rule 3) replacing the old `max_xy > 0.0`,
    // and moved from the top-of-file comptime block: `maps.active` is
    // a runtime pointer, so the check can't run at comptime.
    assert(min_x < max_x);
    assert(min_y < max_y);
    // Rejection-sample an open point (`hasStandingRoom`). The fallback
    // is a map spawn, open by design, picked with the same RNG so the
    // choice stays deterministic.
    const spawns = maps.active.spawns;
    var target = spawns[random.next_u32_below(&self.driver.rng, @intCast(spawns.len))];
    var attempt: u32 = 0;
    while (attempt < PATROL_PICK_MAX_ATTEMPTS) : (attempt += 1) {
        const x = random.next_range_f32(&self.driver.rng, min_x, max_x);
        const y = random.next_range_f32(&self.driver.rng, min_y, max_y);
        if (hasStandingRoom(bvh, x, y)) {
            target = math.Vec3.init(x, y, 0);
            break;
        }
    }
    self.patrol_target = math.Vec3.init(target.x(), target.y(), my_pos.z());
    self.has_target = true;
    // Post: the new target is inside the map. Positive form, rule 11.
    assert(self.patrol_target.x() >= maps.active.bounds_min.x());
    assert(self.patrol_target.x() <= maps.active.bounds_max.x());
    assert(self.patrol_target.y() >= maps.active.bounds_min.y());
    assert(self.patrol_target.y() <= maps.active.bounds_max.y());
}

/// Rate-limited aim-delta computation. Returns the
/// `mouse_delta_x` / `mouse_delta_y` values that would rotate
/// `(current_yaw, current_pitch)` toward `(desired_yaw,
/// desired_pitch)` through `player.update`'s integration
/// (`yaw -= dx * SENS`), clamped at `±max_points` per axis.
///
/// CLAUDE rule 20: primitive args — no `*Bot` /
/// `*Player` so the compiler can register-cache. CLAUDE rule
/// 5: 14 lines.
fn computeAimDeltas(
    current_yaw: f32,
    current_pitch: f32,
    desired_yaw: f32,
    desired_pitch: f32,
    max_points: f32,
) struct { dx: f32, dy: f32 } {
    assert(max_points > 0.0);
    assert(std.math.isFinite(desired_yaw));

    var yaw_diff = desired_yaw - current_yaw;
    yaw_diff = wrapToPi(yaw_diff);
    const pitch_diff = desired_pitch - current_pitch;

    // `player.update`: yaw -= dx * SENS → dx = (current - desired) / SENS = -diff / SENS.
    const dx = -yaw_diff / pawn.MOUSE_SENSITIVITY_RAD_PER_POINT;
    const dy = -pitch_diff / pawn.MOUSE_SENSITIVITY_RAD_PER_POINT;
    return .{
        .dx = std.math.clamp(dx, -max_points, max_points),
        .dy = std.math.clamp(dy, -max_points, max_points),
    };
}

/// Wrap an angle difference into `(-π, π]`. Necessary because
/// `desired_yaw - current_yaw` can land at e.g. +π + ε when
/// the shortest rotation is actually -π + ε. CLAUDE rule 20:
/// primitive in, primitive out.
fn wrapToPi(a: f32) f32 {
    // Callers pass finite angle *differences*; a NaN/inf would make
    // the reduction below meaningless (CLAUDE rule 3).
    assert(std.math.isFinite(a));
    // O(1) reduction into [-π, π] via round-to-nearest, replacing
    // the old unbounded `while` subtract loops (CLAUDE rule 4: every
    // loop — here, none — has a hard bound). `@round` is
    // round-half-away-from-zero, deterministic across builds.
    const two_pi = 2.0 * std.math.pi;
    const x = a - two_pi * @round(a / two_pi);
    // Allow a hair of float slack at the rails (CLAUDE rule 3).
    assert(x >= -std.math.pi - 1e-4 and x <= std.math.pi + 1e-4);
    return x;
}

// =============================================================================
// BotDriver internal helpers
// =============================================================================

/// Pick one of {-1.0, 0.0, +1.0} uniformly at random.
fn nextAxis(r: *random.Rng) f32 {
    const v = random.next_u32_below(r, 3);
    assert(v < 3);
    const axis: f32 = switch (v) {
        0 => -1.0,
        1 => 0.0,
        2 => 1.0,
        else => unreachable, // `next_u32_below(_, 3)` returns 0..3.
    };
    // Post: exactly one of the three discrete axis values (rule 3).
    assert(axis == -1.0 or axis == 0.0 or axis == 1.0);
    return axis;
}

/// One-pole IIR low-pass: `y[n] = alpha * y[n-1] + (1 - alpha)
/// * x[n]`. Used to smooth the bench driver's mouse delta stream.
inline fn lowPass(prev: f32, raw: f32, alpha: f32) f32 {
    // A one-pole IIR coefficient is a convex weight (CLAUDE rule 3,
    // split per the one-assert-per-property guidance).
    assert(alpha >= 0.0);
    assert(alpha <= 1.0);
    return alpha * prev + (1.0 - alpha) * raw;
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;
const test_arena = @import("../maps/test_arena.zig");

// ---- BotDriver determinism tests ----

test "BotDriver: determinism over 1024 ticks" {
    var a: BotDriver = undefined;
    var b: BotDriver = undefined;
    botDriverInitInPlace(&a, 0xDEADBEEF, 3);
    botDriverInitInPlace(&b, 0xDEADBEEF, 3);

    var tick: u32 = 0;
    while (tick < 1024) : (tick += 1) {
        const cmd_a = next(&a, tick);
        const cmd_b = next(&b, tick);
        try testing.expectEqual(cmd_a, cmd_b);
    }
}

test "BotDriver: different slots produce different streams" {
    var a: BotDriver = undefined;
    var b: BotDriver = undefined;
    botDriverInitInPlace(&a, 0xC0FFEE_42, 0);
    botDriverInitInPlace(&b, 0xC0FFEE_42, 7);

    var any_differ = false;
    var tick: u32 = 0;
    while (tick < 64) : (tick += 1) {
        const cmd_a = next(&a, tick);
        const cmd_b = next(&b, tick);
        if (!std.meta.eql(cmd_a, cmd_b)) {
            any_differ = true;
            break;
        }
    }
    try testing.expect(any_differ);
}

test "BotDriver: fire duty cycle holds for FIRE_HOLD_TICKS, releases for FIRE_HOLD_TICKS" {
    var d: BotDriver = undefined;
    botDriverInitInPlace(&d, 1, 0);

    var tick: u32 = 0;
    while (tick < FIRE_PERIOD_TICKS) : (tick += 1) {
        const cmd = next(&d, tick);
        const expected: f32 = if (tick < FIRE_HOLD_TICKS) 1.0 else 0.0;
        try testing.expectEqual(expected, cmd.fire);
    }
}

test "BotDriver: bounds — every emitted axis is in [-1, +1]" {
    var d: BotDriver = undefined;
    botDriverInitInPlace(&d, 12345, 0);
    var tick: u32 = 0;
    while (tick < 2048) : (tick += 1) {
        const cmd = next(&d, tick);
        try testing.expect(cmd.move_forward >= -1.0 and cmd.move_forward <= 1.0);
        try testing.expect(cmd.move_right >= -1.0 and cmd.move_right <= 1.0);
        try testing.expect(@abs(cmd.mouse_delta_x) <= MAX_MOUSE_DELTA_POINTS);
        try testing.expect(@abs(cmd.mouse_delta_y) <= MAX_MOUSE_DELTA_POINTS);
        try testing.expect(cmd.jump == 0.0);
        try testing.expect(cmd.fire == 0.0 or cmd.fire == 1.0);
    }
}

test "BotDriver: view_tick is zero on driver output (harness stamps it)" {
    var d: BotDriver = undefined;
    botDriverInitInPlace(&d, 99, 1);
    var tick: u32 = 0;
    while (tick < 16) : (tick += 1) {
        const cmd = next(&d, tick);
        try testing.expectEqual(@as(u32, 0), cmd.view_tick);
    }
}

test "BotDriver: movement axes change at most once per MOVE_CHANGE_PERIOD ticks" {
    var d: BotDriver = undefined;
    botDriverInitInPlace(&d, 77, 0);
    const first: input_state.FrameCommand = next(&d, 0);
    var tick: u32 = 1;
    while (tick < MOVE_CHANGE_PERIOD_TICKS) : (tick += 1) {
        const cmd = next(&d, tick);
        try testing.expectEqual(first.move_forward, cmd.move_forward);
        try testing.expectEqual(first.move_right, cmd.move_right);
    }
}

// ---- Bot AI tests (Pass 7.6) ----

/// Build a BVH from the frozen test fixture (docs/MILESTONE_MAPS.md
/// §6.2) for tests that need real line-of-sight occlusion. Test
/// allocator is fine — the BVH is heap-allocated and freed in the
/// same scope.
fn testArenaBvhForTest() !*accel.Bvh {
    const bvh = try testing.allocator.create(accel.Bvh);
    accel.initInPlace(bvh);
    accel.buildFromMesh(bvh, test_arena.map.vertices, test_arena.map.indices);
    return bvh;
}

/// Build an empty BVH for tests that don't need wall occlusion.
/// Sweep / ray APIs short-circuit on `tri_count == 0`.
/// BVH of `maps.active` (the default arena), for tests whose sampling
/// must respect real cover.
fn activeMapBvhForTest() !*accel.Bvh {
    const bvh = try testing.allocator.create(accel.Bvh);
    accel.initInPlace(bvh);
    accel.buildFromMesh(bvh, maps.active.vertices, maps.active.indices);
    return bvh;
}

fn emptyBvhForTest() !*accel.Bvh {
    const bvh = try testing.allocator.create(accel.Bvh);
    accel.initInPlace(bvh);
    return bvh;
}

test "botInitInPlace: bot starts with no patrol target" {
    var bot: Bot = undefined;
    botInitInPlace(&bot, 0xAABBCCDD, 2);
    try testing.expect(!bot.has_target);
    try testing.expectEqual(@as(u32, 0), bot.last_seen_player_tick);
    // Driver was seeded — slot field matches.
    try testing.expectEqual(@as(u32, 2), bot.driver.slot);
}

test "checkLineOfSight: clear line on empty BVH returns true" {
    const bvh = try emptyBvhForTest();
    defer testing.allocator.destroy(bvh);

    var me: pawn.Player = undefined;
    var them: pawn.Player = undefined;
    pawn.initInPlace(&me, math.Vec3.init(-5, 0, 1), 0);
    pawn.initInPlace(&them, math.Vec3.init(5, 0, 1), std.math.pi);

    try testing.expect(checkLineOfSight(&me, &them, bvh));
}

test "checkLineOfSight: out-of-range targets are not visible" {
    const bvh = try emptyBvhForTest();
    defer testing.allocator.destroy(bvh);

    var me: pawn.Player = undefined;
    var them: pawn.Player = undefined;
    pawn.initInPlace(&me, math.Vec3.init(0, 0, 1), 0);
    // Place target well past SIGHT_RANGE_M.
    pawn.initInPlace(&them, math.Vec3.init(SIGHT_RANGE_M + 10, 0, 1), 0);

    try testing.expect(!checkLineOfSight(&me, &them, bvh));
}

test "checkLineOfSight: coincident eye positions are not visible" {
    // Degenerate case — `delta.length < 1e-3` would trip the
    // Ray.init assertion. The function must catch it before
    // constructing the ray.
    const bvh = try emptyBvhForTest();
    defer testing.allocator.destroy(bvh);

    var me: pawn.Player = undefined;
    var them: pawn.Player = undefined;
    pawn.initInPlace(&me, math.Vec3.init(0, 0, 1), 0);
    pawn.initInPlace(&them, math.Vec3.init(0, 0, 1), 0);

    try testing.expect(!checkLineOfSight(&me, &them, bvh));
}

test "computeAimDeltas: zero error produces zero delta" {
    const aim = computeAimDeltas(1.5, 0.1, 1.5, 0.1, 100.0);
    try testing.expectApproxEqAbs(@as(f32, 0.0), aim.dx, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.0), aim.dy, 1e-5);
}

test "computeAimDeltas: positive yaw error produces negative dx (player.update sign)" {
    // `player.update` does `yaw -= dx * SENS`. To increase yaw
    // (current → larger), dx must be negative.
    const sens = pawn.MOUSE_SENSITIVITY_RAD_PER_POINT;
    const aim = computeAimDeltas(0.0, 0.0, 0.1, 0.0, 1000.0);
    try testing.expect(aim.dx < 0.0);
    // Magnitude check: |dx * SENS| ≈ 0.1
    try testing.expectApproxEqAbs(@as(f32, 0.1), @abs(aim.dx) * sens, 1e-5);
}

test "computeAimDeltas: clamps at max_points per axis" {
    // 1 rad of yaw error / 0.0025 rad/point = 400 points raw; clamp at 50.
    const aim = computeAimDeltas(0.0, 0.0, 1.0, 0.0, 50.0);
    try testing.expectApproxEqAbs(@as(f32, -50.0), aim.dx, 1e-5);
}

test "computeAimDeltas: yaw wrap chooses shortest rotation" {
    // current_yaw = +π - 0.1, desired = -π + 0.1.
    // Raw diff = -2π + 0.2; wrap to +0.2 → dx < 0 (clamped).
    const current = std.math.pi - 0.1;
    const desired = -std.math.pi + 0.1;
    const aim = computeAimDeltas(current, 0.0, desired, 0.0, 1000.0);
    try testing.expect(aim.dx < 0.0);
}

test "wrapToPi: idempotent on values already in (-π, π]" {
    try testing.expectApproxEqAbs(@as(f32, 0.5), wrapToPi(0.5), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, -0.5), wrapToPi(-0.5), 1e-6);
}

test "wrapToPi: maps +3π/2 to -π/2" {
    const a = wrapToPi(1.5 * std.math.pi);
    try testing.expectApproxEqAbs(-0.5 * std.math.pi, a, 1e-5);
}

/// Test helper: the pitch that aims `me`'s eye straight at
/// `target`'s body-volume centre. The bot fires only when its pitch
/// error against this aim point is inside `FIRE_ANGLE_THRESHOLD_RAD`,
/// so the fire-gate tests pre-set `me.pitch` to this value to put the
/// bot on-target for a torso shot.
fn pitchOntoBody(me: *const pawn.Player, target: *const pawn.Player) f32 {
    const eye = pawn.eyePosition(me);
    const body = pawn.bodyCenterPosition(target);
    const d = body.sub(eye);
    return std.math.atan2(d.z(), std.math.sqrt(d.x() * d.x() + d.y() * d.y()));
}

test "botUpdate: when LOS clear, sets fire bit when aim is nearly on-target" {
    const bvh = try emptyBvhForTest();
    defer testing.allocator.destroy(bvh);

    // Bot at origin facing +X (yaw = 0). Target at +X, 5 m away.
    // The bot aims at the torso (below the eye line), so pre-pitch
    // it onto the body centre; with yaw error ~0 the fire bit sets.
    var me: pawn.Player = undefined;
    var them: pawn.Player = undefined;
    pawn.initInPlace(&me, math.Vec3.zero, 0); // yaw = 0 = +X
    pawn.initInPlace(&them, math.Vec3.init(5, 0, 0), std.math.pi);
    me.pitch = pitchOntoBody(&me, &them);

    var bot: Bot = undefined;
    botInitInPlace(&bot, 1, 0);
    // Put the bot past its spawn/acquire window: pretend it has
    // tracked the target continuously up to the previous tick, so
    // only the on-target aim gate decides the fire bit here (slot 0's
    // throttle offset is 0, so the cadence gate is already open).
    const fire_tick = BOT_SIGHT_ACQUIRE_TICKS;
    bot.sight_acquired_tick = 0;
    bot.last_seen_player_tick = fire_tick - 1;

    const cmd = botUpdate(&bot, &me, &them, bvh, fire_tick);
    try testing.expectEqual(@as(f32, 1.0), cmd.fire);
    // Last-seen-tick advanced to the call tick.
    try testing.expectEqual(fire_tick, bot.last_seen_player_tick);
}

test "botUpdate: when LOS clear but aim off, fire bit is zero" {
    const bvh = try emptyBvhForTest();
    defer testing.allocator.destroy(bvh);

    // Bot at origin facing +X. Target at +Y (perpendicular). Aim
    // error is ~π/2, well past the fire threshold → fire = 0.
    var me: pawn.Player = undefined;
    var them: pawn.Player = undefined;
    pawn.initInPlace(&me, math.Vec3.zero, 0);
    pawn.initInPlace(&them, math.Vec3.init(0, 5, 0), 0);

    var bot: Bot = undefined;
    botInitInPlace(&bot, 1, 0);

    const cmd = botUpdate(&bot, &me, &them, bvh, 100);
    try testing.expectEqual(@as(f32, 0.0), cmd.fire);
    // But aim rotates toward the target — mouse_delta_x non-zero.
    try testing.expect(@abs(cmd.mouse_delta_x) > 0.0);
}

test "botUpdate: when LOS blocked, falls into patrol mode" {
    const bvh = try testArenaBvhForTest();
    defer testing.allocator.destroy(bvh);

    // Bot outside the arena (no LOS to anywhere — ray escapes
    // through the wall and reports a hit immediately) shouldn't
    // be a great test. Instead, place both at legal poses with
    // a wall between them.
    // Target at one spawn, bot at the *opposite* spawn but with
    // yaw pointing away — wait, LOS doesn't depend on facing
    // direction, only the world geometry. The box map's two
    // spawns face each other across an open arena, no occlusion.
    // To get a blocked LOS we need the bot at +Z above the
    // ceiling — impossible in v1. So we use sight-range falloff
    // (a target beyond SIGHT_RANGE_M is "not visible" and the
    // bot falls into patrol).
    var me: pawn.Player = undefined;
    var them: pawn.Player = undefined;
    pawn.initInPlace(&me, math.Vec3.init(-10, 0, 1), 0);
    // Place them at the far corner — sight range = 60 m, the
    // arena diagonal is √(64² + 64²) ≈ 90 m. Past 60 m → patrol.
    // But spawn 1 is at (+10, 0, 1) which is only 20 m away.
    // For this test we synthesise an out-of-range target.
    pawn.initInPlace(&them, math.Vec3.init(SIGHT_RANGE_M + 10, 0, 1), 0);

    var bot: Bot = undefined;
    botInitInPlace(&bot, 42, 0);

    const cmd = botUpdate(&bot, &me, &them, bvh, 100);
    // Patrol never fires.
    try testing.expectEqual(@as(f32, 0.0), cmd.fire);
    // Patrol picked a target.
    try testing.expect(bot.has_target);
    // Last-seen tick was NOT bumped (LOS check failed).
    try testing.expectEqual(@as(u32, 0), bot.last_seen_player_tick);
}

test "botUpdate: throttles fire to one shot per BOT_FIRE_INTERVAL_TICKS" {
    // Goal: a bot with clear LOS and on-target aim would hold
    // full-auto without the cadence gate; verify it instead fires
    // exactly once, stays silent for the whole interval, then
    // fires again on the first tick past it. Methodology: empty
    // BVH (always-clear LOS), target dead ahead with the bot
    // pre-pitched onto the torso (yaw error ~0, pitch on the body
    // → chaseAndShoot wants to fire).
    const bvh = try emptyBvhForTest();
    defer testing.allocator.destroy(bvh);

    var me: pawn.Player = undefined;
    var them: pawn.Player = undefined;
    pawn.initInPlace(&me, math.Vec3.zero, 0); // yaw = 0 = +X
    pawn.initInPlace(&them, math.Vec3.init(5, 0, 0), std.math.pi);
    me.pitch = pitchOntoBody(&me, &them);

    var bot: Bot = undefined;
    botInitInPlace(&bot, 1, 0); // slot 0 → first-fire offset 0

    // Drive the *throttle* in isolation. Start past the spawn/acquire
    // window and re-stamp the sight streak before every call so the
    // reaction gate (BOT_SIGHT_ACQUIRE_TICKS) stays open and only the
    // tap cadence decides the fire bit — without the re-stamp each
    // tick jump below would read as a fresh acquisition and suppress.
    const start = BOT_SIGHT_ACQUIRE_TICKS;
    bot.next_fire_tick = start;

    // First on-target tick at/after the cadence window fires.
    bot.sight_acquired_tick = 0;
    bot.last_seen_player_tick = start - 1;
    try testing.expectEqual(@as(f32, 1.0), botUpdate(&bot, &me, &them, bvh, start).fire);

    // Every tick within the interval is suppressed.
    bot.sight_acquired_tick = 0;
    bot.last_seen_player_tick = start;
    try testing.expectEqual(@as(f32, 0.0), botUpdate(&bot, &me, &them, bvh, start + 1).fire);

    bot.sight_acquired_tick = 0;
    bot.last_seen_player_tick = start + BOT_FIRE_INTERVAL_TICKS - 2;
    try testing.expectEqual(
        @as(f32, 0.0),
        botUpdate(&bot, &me, &them, bvh, start + BOT_FIRE_INTERVAL_TICKS - 1).fire,
    );

    // The first tick past the interval fires again.
    bot.sight_acquired_tick = 0;
    bot.last_seen_player_tick = start + BOT_FIRE_INTERVAL_TICKS - 1;
    try testing.expectEqual(
        @as(f32, 1.0),
        botUpdate(&bot, &me, &them, bvh, start + BOT_FIRE_INTERVAL_TICKS).fire,
    );
}

test "botUpdate: holds fire through the spawn/acquire window, then fires" {
    // Goal: a bot with clear LOS and on-target aim still must track
    // the host for BOT_SIGHT_ACQUIRE_TICKS before it may shoot — the
    // anti-instant-spawn-kill gate. Methodology: empty BVH (always-
    // clear LOS), torso-pitched aim, slot 0 (throttle offset 0 so the
    // cadence gate is open), driving *continuous* sight from tick 2.
    const bvh = try emptyBvhForTest();
    defer testing.allocator.destroy(bvh);

    var me: pawn.Player = undefined;
    var them: pawn.Player = undefined;
    pawn.initInPlace(&me, math.Vec3.zero, 0);
    pawn.initInPlace(&them, math.Vec3.init(5, 0, 0), std.math.pi);
    me.pitch = pitchOntoBody(&me, &them);

    var bot: Bot = undefined;
    botInitInPlace(&bot, 1, 0);

    // Acquisition starts at tick 2 (the first tick with a gap from the
    // zero-initialised last_seen), so the earliest legal shot is
    // tick 2 + BOT_SIGHT_ACQUIRE_TICKS. Every earlier tick holds fire.
    const acquire_tick: u32 = 2;
    const expect_fire_tick = acquire_tick + BOT_SIGHT_ACQUIRE_TICKS;
    var fired_tick: u32 = 0;
    var tick: u32 = acquire_tick;
    while (tick <= expect_fire_tick) : (tick += 1) {
        if (botUpdate(&bot, &me, &them, bvh, tick).fire > 0.5) {
            fired_tick = tick;
            break;
        }
    }
    try testing.expectEqual(expect_fire_tick, fired_tick);
    try testing.expectEqual(acquire_tick, bot.sight_acquired_tick);
}

test "botFirstFireOffset: stays within one interval and staggers slots" {
    // Goal: the per-slot opening offset is always a legal phase
    // (< interval) and distinct slots don't all collapse to the
    // same tick (the alpha-strike the stagger exists to prevent).
    var slot: u32 = 0;
    while (slot < MAX_BOTS) : (slot += 1) {
        try testing.expect(botFirstFireOffset(slot) < BOT_FIRE_INTERVAL_TICKS);
    }
    // The first four arena bots (default `--bots 4`) land on four
    // different opening ticks.
    const a = botFirstFireOffset(0);
    const b = botFirstFireOffset(1);
    const c = botFirstFireOffset(2);
    const d = botFirstFireOffset(3);
    try testing.expect(a != b);
    try testing.expect(b != c);
    try testing.expect(c != d);
}

test "botSpawnPose: every spawn lands inside the playable rectangle" {
    const bvh = try activeMapBvhForTest();
    defer testing.allocator.destroy(bvh);
    // Sampling is clamped to [min_x, max_x] x [min_y, max_y] against
    // the live map (§6.1), so this holds for every slot regardless
    // of the draw; yaw is always finite.
    const host = math.Vec3.init(-10, 0, 1);
    const min_x = maps.active.bounds_min.x() + BOT_SPAWN_MARGIN_M;
    const max_x = maps.active.bounds_max.x() - BOT_SPAWN_MARGIN_M;
    const min_y = maps.active.bounds_min.y() + BOT_SPAWN_MARGIN_M;
    const max_y = maps.active.bounds_max.y() - BOT_SPAWN_MARGIN_M;
    var slot: u32 = 0;
    while (slot < MAX_BOTS) : (slot += 1) {
        const s = botSpawnPose(0xABCDEF, slot, host, bvh);
        try testing.expect(s.xy.x() >= min_x - 1e-3);
        try testing.expect(s.xy.x() <= max_x + 1e-3);
        try testing.expect(s.xy.y() >= min_y - 1e-3);
        try testing.expect(s.xy.y() <= max_y + 1e-3);
        try testing.expect(std.math.isFinite(s.yaw));
    }
}

test "botSpawnPose: keeps the standoff distance from the host" {
    const bvh = try activeMapBvhForTest();
    defer testing.allocator.destroy(bvh);
    // Host in a corner so the far region dominates the arena and the
    // 8-attempt budget reliably clears the 24 m ring — this pins the
    // standoff guarantee deterministically (fixed seed → fixed draw).
    const host = math.Vec3.init(
        maps.active.bounds_min.x() + BOT_SPAWN_MARGIN_M,
        maps.active.bounds_min.y() + BOT_SPAWN_MARGIN_M,
        1,
    );
    const min_sq = BOT_SPAWN_MIN_DISTANCE_M * BOT_SPAWN_MIN_DISTANCE_M;
    var slot: u32 = 0;
    while (slot < 8) : (slot += 1) {
        const s = botSpawnPose(0x13579B, slot, host, bvh);
        const dx = s.xy.x() - host.x();
        const dy = s.xy.y() - host.y();
        try testing.expect(dx * dx + dy * dy >= min_sq);
    }
}

test "botSpawnPose: deterministic in (seed, slot); distinct slots diverge" {
    const bvh = try activeMapBvhForTest();
    defer testing.allocator.destroy(bvh);
    const host = math.Vec3.init(-10, 0, 1);
    const a = botSpawnPose(0x1234, 2, host, bvh);
    const b = botSpawnPose(0x1234, 2, host, bvh);
    try testing.expectEqual(a.xy.x(), b.xy.x());
    try testing.expectEqual(a.xy.y(), b.xy.y());
    try testing.expectEqual(a.yaw, b.yaw);

    // A different slot draws an independent stream.
    const c = botSpawnPose(0x1234, 3, host, bvh);
    try testing.expect(a.xy.x() != c.xy.x() or a.xy.y() != c.xy.y());
}

test "botUpdate: patrol target stays inside the arena" {
    const bvh = try emptyBvhForTest();
    defer testing.allocator.destroy(bvh);

    var me: pawn.Player = undefined;
    var them: pawn.Player = undefined;
    pawn.initInPlace(&me, math.Vec3.zero, 0);
    // Force patrol via out-of-range target.
    pawn.initInPlace(&them, math.Vec3.init(1000, 0, 1), 0);

    var bot: Bot = undefined;
    botInitInPlace(&bot, 123, 0);

    // Run a few updates to exercise the re-roll path.
    var i: u32 = 0;
    while (i < 32) : (i += 1) {
        _ = botUpdate(&bot, &me, &them, bvh, i);
        if (bot.has_target) {
            try testing.expect(bot.patrol_target.x() > maps.active.bounds_min.x());
            try testing.expect(bot.patrol_target.x() < maps.active.bounds_max.x());
            try testing.expect(bot.patrol_target.y() > maps.active.bounds_min.y());
            try testing.expect(bot.patrol_target.y() < maps.active.bounds_max.y());
        }
    }
}

test "botContextLookup: returns command for in-range bot slot" {
    const bvh = try emptyBvhForTest();
    defer testing.allocator.destroy(bvh);

    var pp: peers.PeerPlayers = undefined;
    peers.peerPlayersInitInPlace(&pp);
    peers.peerActivate(&pp, 0, math.Vec3.init(-5, 0, 1), 0);

    var observer: pawn.Player = undefined;
    pawn.initInPlace(&observer, math.Vec3.init(5, 0, 1), std.math.pi);

    var bots: [MAX_BOTS]Bot = undefined;
    botInitInPlace(&bots[0], 0xDEAD, 0);

    var ctx: BotContext = .{
        .bots = &bots,
        .peer_players = &pp,
        .observer = &observer,
        .bvh = bvh,
        .bot_count = 1,
    };

    const got = botContextLookup(@ptrCast(&ctx), 0, 42);
    try testing.expect(got != null);
    // view_tick is stamped to 0 — bots never request rewind.
    try testing.expectEqual(@as(u32, 0), got.?.view_tick);
}

test "botContextLookup: returns null for slot beyond bot_count" {
    const bvh = try emptyBvhForTest();
    defer testing.allocator.destroy(bvh);

    var pp: peers.PeerPlayers = undefined;
    peers.peerPlayersInitInPlace(&pp);

    var observer: pawn.Player = undefined;
    pawn.initInPlace(&observer, math.Vec3.zero, 0);

    var bots: [MAX_BOTS]Bot = undefined;
    botInitInPlace(&bots[0], 1, 0);

    var ctx: BotContext = .{
        .bots = &bots,
        .peer_players = &pp,
        .observer = &observer,
        .bvh = bvh,
        .bot_count = 1, // Only slot 0 active.
    };

    // Slot 1 is past bot_count → null.
    const got = botContextLookup(@ptrCast(&ctx), 1, 42);
    try testing.expectEqual(@as(?input_state.FrameCommand, null), got);
}

test "Bot determinism: same seed + slot produces identical patrol target sequence" {
    const bvh = try emptyBvhForTest();
    defer testing.allocator.destroy(bvh);

    var me: pawn.Player = undefined;
    var them: pawn.Player = undefined;
    pawn.initInPlace(&me, math.Vec3.zero, 0);
    // Force patrol mode with out-of-range observer.
    pawn.initInPlace(&them, math.Vec3.init(1000, 0, 1), 0);

    var bot_a: Bot = undefined;
    var bot_b: Bot = undefined;
    botInitInPlace(&bot_a, 0xFEED, 5);
    botInitInPlace(&bot_b, 0xFEED, 5);

    var i: u32 = 0;
    while (i < 16) : (i += 1) {
        _ = botUpdate(&bot_a, &me, &them, bvh, i);
        _ = botUpdate(&bot_b, &me, &them, bvh, i);
        try testing.expectEqual(bot_a.patrol_target.x(), bot_b.patrol_target.x());
        try testing.expectEqual(bot_a.patrol_target.y(), bot_b.patrol_target.y());
    }
}

test "hasStandingRoom: rejects points inside or against arena geometry" {
    // Known points on the default arena. The pillar case is the one a
    // short-ray check gets wrong: it is wider than capsule reach and its
    // top is coplanar with the ceiling.
    const bvh = try activeMapBvhForTest();
    defer testing.allocator.destroy(bvh);
    try testing.expect(!hasStandingRoom(bvh, 0, 0)); // inside the mid pillar
    try testing.expect(!hasStandingRoom(bvh, -7, 4)); // inside a mid cover box
    try testing.expect(!hasStandingRoom(bvh, 0, 18)); // inside the catwalk block
    try testing.expect(!hasStandingRoom(bvh, -31.8, 0)); // touching the west wall
    try testing.expect(hasStandingRoom(bvh, 15, 0)); // open floor
    try testing.expect(hasStandingRoom(bvh, 0, 10)); // between the ramps
    for (maps.active.spawns) |spawn| try testing.expect(hasStandingRoom(bvh, spawn.x(), spawn.y()));
}

test "patrol: a bot that cannot move re-rolls its target" {
    // The bot's position never changes (as if pinned against cover). It
    // must pick new targets on the stuck checks instead of keeping one
    // target forever. 4 s of ticks covers several 0.5 s checks.
    const bvh = try emptyBvhForTest();
    defer testing.allocator.destroy(bvh);
    var me: pawn.Player = undefined;
    var them: pawn.Player = undefined;
    pawn.initInPlace(&me, math.Vec3.init(-20, 0, 1), 0);
    pawn.initInPlace(&them, math.Vec3.init(1000, 0, 1), 0);
    var bot: Bot = undefined;
    botInitInPlace(&bot, 99, 0);

    var changes: u32 = 0;
    var last_target = math.Vec3.zero;
    var tick: u32 = 1;
    while (tick < 128 * 4) : (tick += 1) {
        _ = botUpdate(&bot, &me, &them, bvh, tick);
        if (bot.patrol_target.x() != last_target.x()) changes += 1;
        last_target = bot.patrol_target;
    }
    try testing.expect(changes >= 4);
}
