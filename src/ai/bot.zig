//! AI bot module — Phase 7 Pass 7.6.
//!
//! Two surfaces under one roof:
//!
//!   1. **`BotDriver`** — deterministic synthetic input generator,
//!      lifted from the old `bench/bot_driver.zig` as part of
//!      Pass 7.6's de-duplication. The Pass 8.9 soak harness still
//!      drives its peers off this; `bench/bot_driver.zig` survives
//!      as a thin re-export shim so nothing in the harness moves.
//!      The driver's purpose is to exercise the sim+net surface
//!      with a reproducible random walk through `FrameCommand`
//!      space — it is *not* an AI.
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
//!     name as Phase 7's home for this code; Pass 7.6 just
//!     closes the previously-deferred placeholder.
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

const box_map = @import("../maps/box_map.zig");
const bvh_mod = @import("../core/bvh.zig");
const input_state = @import("../game/input_state.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const peer_players_mod = @import("../sim/peer_players.zig");
const player_mod = @import("../game/player.zig");
const rng_mod = @import("../core/rng.zig");

// =============================================================================
// BotDriver tunables (was bench/bot_driver.zig, lifted in Pass 7.6)
// =============================================================================

/// Fire duty-cycle period in ticks. ~2 s at 128 Hz; the bot
/// holds the trigger for the first half of every period and
/// releases for the second half. The phase is offset by `slot`
/// so peers don't all fire on the same tick (which would amplify
/// peak per-tick cost in a way that's unrepresentative of a real
/// match).
pub const FIRE_PERIOD_TICKS: u32 = 256;

/// Half of `FIRE_PERIOD_TICKS`. Asserted to stay synchronised.
pub const FIRE_HOLD_TICKS: u32 = FIRE_PERIOD_TICKS / 2;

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
pub const MAX_MOUSE_DELTA_POINTS: f32 = 2.0;

/// IIR low-pass coefficient on the per-tick mouse delta. Each
/// tick: `delta_next = lerp(rng_raw, prev_delta, alpha)`. With
/// `alpha = 0.85` the corner is around `(1 - alpha) * 128 ≈
/// 19 Hz` — slow enough to feel like a human's wrist motion
/// rather than a Brownian-noise scrub.
pub const MOUSE_DELTA_LP_ALPHA: f32 = 0.85;

/// Movement axis change period in ticks. The driver re-rolls
/// `move_forward` and `move_right` from `{-1, 0, +1}` every
/// `MOVE_CHANGE_PERIOD_TICKS` ticks; in between the held axis
/// values are constant. ~0.5 s at 128 Hz.
pub const MOVE_CHANGE_PERIOD_TICKS: u32 = 64;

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
    rng: rng_mod.Rng,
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
    s = rng_mod.splitMix64(&s);
    rng_mod.initInPlace(&self.rng, s);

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
    const raw_x = rng_mod.next_range_f32(
        &self.rng,
        -MAX_MOUSE_DELTA_POINTS,
        MAX_MOUSE_DELTA_POINTS,
    );
    const raw_y = rng_mod.next_range_f32(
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
// Bot AI tunables (Pass 7.6)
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
pub const PATROL_ARRIVE_RADIUS_M: f32 = 1.5;

/// Margin from arena wall for patrol target picking. The capsule
/// radius is 0.4 m and the BVH sweep handles wall contact, but
/// keeping targets a couple metres inside avoids the bot
/// constantly pathing into the wall.
pub const PATROL_MARGIN_M: f32 = 4.0;

/// Bot fires when the angle between aim and target is below this
/// threshold. ~3° total (yaw + pitch combined), tight enough that
/// blind firing is rare, loose enough that the rate-limited aim
/// snap can usually settle into the firing cone within a couple
/// of ticks.
pub const FIRE_ANGLE_THRESHOLD_RAD: f32 = 0.05;

/// Approach distance when chasing. Bot advances when target is
/// farther than this; holds position when closer. Stops the bot
/// from walking into the host's capsule on point-blank engagements.
pub const APPROACH_DISTANCE_M: f32 = 6.0;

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
pub const PATROL_AIM_RATE_FRACTION: f32 = 0.30;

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

comptime {
    assert(SIGHT_RANGE_M > 0.0);
    assert(PATROL_ARRIVE_RADIUS_M > 0.0);
    assert(PATROL_MARGIN_M > 0.0);
    assert(PATROL_MARGIN_M < box_map.ARENA_HALF);
    assert(FIRE_ANGLE_THRESHOLD_RAD > 0.0);
    assert(APPROACH_DISTANCE_M > 0.0);
    assert(MAX_AIM_DELTA_POINTS_PER_TICK > 0.0);
    assert(PATROL_AIM_RATE_FRACTION > 0.0);
    assert(PATROL_AIM_RATE_FRACTION <= 1.0);
    // The tap cadence must be at least a second — the whole point
    // is a slow, deliberate shot, not a faster-than-the-gun cap
    // that would never bind. CLAUDE rule 11: positive form.
    assert(BOT_FIRE_INTERVAL_TICKS >= limits.SIM_HZ);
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

    /// Earliest tick at which this bot may fire again. Enforces
    /// the `BOT_FIRE_INTERVAL_TICKS` tap cadence: `botUpdate`
    /// suppresses the on-target fire bit until `tick` reaches
    /// this, then pushes it a full interval into the future on
    /// the shot. Seeded per-slot by `botFirstFireOffset` so the
    /// bots' opening shots are spread across the interval rather
    /// than landing on the same tick.
    next_fire_tick: u32,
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
    self.next_fire_tick = botFirstFireOffset(slot);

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
    const scattered = slot *% 0x9E3779B1;
    return scattered % BOT_FIRE_INTERVAL_TICKS;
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
    me: *const player_mod.Player,
    observer: *const player_mod.Player,
    bvh: *const bvh_mod.Bvh,
    tick_index: u32,
) input_state.FrameCommand {
    // Two preconditions per CLAUDE rule 3 — finite pose, finite
    // observer pose. The capsule sweep would already trip if
    // either were non-finite, but asserting at the AI entry
    // gives a clearer crash site.
    assert(std.math.isFinite(me.yaw));
    assert(std.math.isFinite(observer.yaw));

    if (checkLineOfSight(me, observer, bvh)) {
        self.last_seen_player_tick = tick_index;
        const cmd = chaseAndShoot(me, observer);
        return throttleFire(&self.next_fire_tick, cmd, tick_index);
    }
    return patrol(self, me);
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
    peer_players: *const peer_players_mod.PeerPlayers,

    /// The local player — the bot's perception target. v1 has
    /// exactly one observer (the host); a future cooperative
    /// mode would extend the AI to scan multiple targets.
    observer: *const player_mod.Player,

    /// Static-level BVH for line-of-sight ray tests.
    bvh: *const bvh_mod.Bvh,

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
    me: *const player_mod.Player,
    target: *const player_mod.Player,
    bvh: *const bvh_mod.Bvh,
) bool {
    const eye = player_mod.eyePosition(me);
    const target_eye = player_mod.eyePosition(target);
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
    const hit = bvh_mod.traceRay(bvh, ray, dist);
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
/// through `player_mod.update`.
///
/// CLAUDE rule 5: 38 lines.
fn chaseAndShoot(
    me: *const player_mod.Player,
    target: *const player_mod.Player,
) input_state.FrameCommand {
    const eye = player_mod.eyePosition(me);
    // Aim at the target's body centre, not its eye. The eye line sits
    // in the head band of the two-cylinder model, so aiming there
    // would make the bot land one-tap headshots; the torso aim gives
    // the intended 4-shot body TTK. Perception (`checkLineOfSight`)
    // still probes the eye — that's a visibility question, not where
    // the shot lands.
    const target_aim = player_mod.bodyCenterPosition(target);
    const delta = target_aim.sub(eye);
    const dx = delta.x();
    const dy = delta.y();
    const dz = delta.z();
    const horizontal_dist_sq = dx * dx + dy * dy;
    // Two assertions per CLAUDE rule 3.
    assert(std.math.isFinite(dx));
    assert(std.math.isFinite(dz));

    const desired_yaw = std.math.atan2(dy, dx);
    const horizontal_dist = std.math.sqrt(horizontal_dist_sq);
    const desired_pitch: f32 = if (horizontal_dist > 1e-6)
        std.math.atan2(dz, horizontal_dist)
    else
        0.0;

    const aim = computeAimDeltas(
        me.yaw,
        me.pitch,
        desired_yaw,
        desired_pitch,
        MAX_AIM_DELTA_POINTS_PER_TICK,
    );

    // Fire gate: bot pulls the trigger once both yaw and pitch
    // errors fall inside `FIRE_ANGLE_THRESHOLD_RAD`. The check
    // runs against the *pre-rotation* error (i.e. before this
    // tick's `aim.dx`/`aim.dy` is applied next tick by
    // `player.update`), so the bot fires the tick it first lines
    // up on the host — same semantic as a real player squeezing
    // the trigger the moment the reticle settles. CLAUDE rule 11:
    // positive form ("aim is on target").
    //
    // Why this gate matters beyond "bots can shoot": a missed
    // shot stamps a decal on whatever wall it hits, and decals
    // are how the level visually accumulates the firefight
    // (Pass 7.3 / Pass 7.4). With the gate disabled bots became
    // target dummies and the box-map walls stayed pristine —
    // "we lost bullet holes" was the symptom. The Pass 7.7
    // follow-up that suppresses decals on `.capsule` hits is
    // still in force, so this re-enable only restores wall
    // decals from missed bot shots, not floating ones against
    // the host capsule.
    var yaw_err = desired_yaw - me.yaw;
    yaw_err = wrapToPi(yaw_err);
    const pitch_err = desired_pitch - me.pitch;
    const aimed = @abs(yaw_err) < FIRE_ANGLE_THRESHOLD_RAD and
        @abs(pitch_err) < FIRE_ANGLE_THRESHOLD_RAD;
    const fire: f32 = if (aimed) 1.0 else 0.0;
    // Two assertions per CLAUDE rule 3.
    assert(fire == 0.0 or fire == 1.0);
    assert(std.math.isFinite(yaw_err));

    // Approach: advance until close. Strafe is zero in chase
    // mode — straight-line approach simplifies the AI without
    // making it visibly trivial (the host can still juke
    // because the rate-limited aim doesn't track instantly).
    const move_forward: f32 = if (horizontal_dist > APPROACH_DISTANCE_M) 1.0 else 0.0;

    return .{
        .move_forward = move_forward,
        .move_right = 0,
        .jump = 0,
        .fire = fire,
        .mouse_delta_x = aim.dx,
        .mouse_delta_y = aim.dy,
    };
}

/// Patrol mode. Pick a new random arena waypoint when none is
/// set or the current one is reached; otherwise drive
/// `move_forward` / `move_right` toward the target and slowly
/// rotate facing.
///
/// CLAUDE rule 5: 38 lines.
fn patrol(
    self: *Bot,
    me: *const player_mod.Player,
) input_state.FrameCommand {
    const my_pos = me.position;
    const dx_t = self.patrol_target.x() - my_pos.x();
    const dy_t = self.patrol_target.y() - my_pos.y();
    const dist_sq = dx_t * dx_t + dy_t * dy_t;

    // Re-roll if no target yet or arrived. Re-roll is the only
    // RNG consumption in the AI path — kept here so the
    // determinism story is "one re-roll per arrival".
    if (!self.has_target or dist_sq < PATROL_ARRIVE_RADIUS_M * PATROL_ARRIVE_RADIUS_M) {
        pickPatrolTarget(self, my_pos);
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
fn pickPatrolTarget(self: *Bot, my_pos: math.Vec3) void {
    const max_xy = box_map.ARENA_HALF - PATROL_MARGIN_M;
    assert(max_xy > 0.0);
    const x = rng_mod.next_range_f32(&self.driver.rng, -max_xy, max_xy);
    const y = rng_mod.next_range_f32(&self.driver.rng, -max_xy, max_xy);
    self.patrol_target = math.Vec3.init(x, y, my_pos.z());
    self.has_target = true;
    // Post: the new target is inside the playable rectangle.
    assert(@abs(self.patrol_target.x()) <= box_map.ARENA_HALF);
    assert(@abs(self.patrol_target.y()) <= box_map.ARENA_HALF);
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
    const dx = -yaw_diff / player_mod.MOUSE_SENSITIVITY_RAD_PER_POINT;
    const dy = -pitch_diff / player_mod.MOUSE_SENSITIVITY_RAD_PER_POINT;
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
    var x = a;
    while (x > std.math.pi) x -= 2.0 * std.math.pi;
    while (x < -std.math.pi) x += 2.0 * std.math.pi;
    return x;
}

// =============================================================================
// BotDriver internal helpers (lifted from bench/bot_driver.zig)
// =============================================================================

/// Pick one of {-1.0, 0.0, +1.0} uniformly at random.
fn nextAxis(r: *rng_mod.Rng) f32 {
    const v = rng_mod.next_u32_below(r, 3);
    return switch (v) {
        0 => -1.0,
        1 => 0.0,
        2 => 1.0,
        else => unreachable, // `next_u32_below(_, 3)` returns 0..3.
    };
}

/// One-pole IIR low-pass: `y[n] = alpha * y[n-1] + (1 - alpha)
/// * x[n]`. Used to smooth the bench driver's mouse delta stream.
inline fn lowPass(prev: f32, raw: f32, alpha: f32) f32 {
    return alpha * prev + (1.0 - alpha) * raw;
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

// ---- BotDriver determinism tests (lifted from bench/bot_driver.zig) ----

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

/// Build a BVH from the box map for tests that need real
/// line-of-sight occlusion. Test allocator is fine — the BVH
/// is heap-allocated and freed in the same scope.
fn boxMapBvhForTest() !*bvh_mod.Bvh {
    const bvh = try testing.allocator.create(bvh_mod.Bvh);
    bvh_mod.initInPlace(bvh);
    bvh_mod.buildFromMesh(bvh, box_map.map.vertices, box_map.map.indices);
    return bvh;
}

/// Build an empty BVH for tests that don't need wall occlusion.
/// Sweep / ray APIs short-circuit on `tri_count == 0`.
fn emptyBvhForTest() !*bvh_mod.Bvh {
    const bvh = try testing.allocator.create(bvh_mod.Bvh);
    bvh_mod.initInPlace(bvh);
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

    var me: player_mod.Player = undefined;
    var them: player_mod.Player = undefined;
    player_mod.initInPlace(&me, math.Vec3.init(-5, 0, 1), 0);
    player_mod.initInPlace(&them, math.Vec3.init(5, 0, 1), std.math.pi);

    try testing.expect(checkLineOfSight(&me, &them, bvh));
}

test "checkLineOfSight: out-of-range targets are not visible" {
    const bvh = try emptyBvhForTest();
    defer testing.allocator.destroy(bvh);

    var me: player_mod.Player = undefined;
    var them: player_mod.Player = undefined;
    player_mod.initInPlace(&me, math.Vec3.init(0, 0, 1), 0);
    // Place target well past SIGHT_RANGE_M.
    player_mod.initInPlace(&them, math.Vec3.init(SIGHT_RANGE_M + 10, 0, 1), 0);

    try testing.expect(!checkLineOfSight(&me, &them, bvh));
}

test "checkLineOfSight: coincident eye positions are not visible" {
    // Degenerate case — `delta.length < 1e-3` would trip the
    // Ray.init assertion. The function must catch it before
    // constructing the ray.
    const bvh = try emptyBvhForTest();
    defer testing.allocator.destroy(bvh);

    var me: player_mod.Player = undefined;
    var them: player_mod.Player = undefined;
    player_mod.initInPlace(&me, math.Vec3.init(0, 0, 1), 0);
    player_mod.initInPlace(&them, math.Vec3.init(0, 0, 1), 0);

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
    const sens = player_mod.MOUSE_SENSITIVITY_RAD_PER_POINT;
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
fn pitchOntoBody(me: *const player_mod.Player, target: *const player_mod.Player) f32 {
    const eye = player_mod.eyePosition(me);
    const body = player_mod.bodyCenterPosition(target);
    const d = body.sub(eye);
    return std.math.atan2(d.z(), std.math.sqrt(d.x() * d.x() + d.y() * d.y()));
}

test "botUpdate: when LOS clear, sets fire bit when aim is nearly on-target" {
    const bvh = try emptyBvhForTest();
    defer testing.allocator.destroy(bvh);

    // Bot at origin facing +X (yaw = 0). Target at +X, 5 m away.
    // The bot aims at the torso (below the eye line), so pre-pitch
    // it onto the body centre; with yaw error ~0 the fire bit sets.
    var me: player_mod.Player = undefined;
    var them: player_mod.Player = undefined;
    player_mod.initInPlace(&me, math.Vec3.zero, 0); // yaw = 0 = +X
    player_mod.initInPlace(&them, math.Vec3.init(5, 0, 0), std.math.pi);
    me.pitch = pitchOntoBody(&me, &them);

    var bot: Bot = undefined;
    botInitInPlace(&bot, 1, 0);

    const cmd = botUpdate(&bot, &me, &them, bvh, 100);
    try testing.expectEqual(@as(f32, 1.0), cmd.fire);
    // Last-seen-tick was just set.
    try testing.expectEqual(@as(u32, 100), bot.last_seen_player_tick);
}

test "botUpdate: when LOS clear but aim off, fire bit is zero" {
    const bvh = try emptyBvhForTest();
    defer testing.allocator.destroy(bvh);

    // Bot at origin facing +X. Target at +Y (perpendicular). Aim
    // error is ~π/2, well past the fire threshold → fire = 0.
    var me: player_mod.Player = undefined;
    var them: player_mod.Player = undefined;
    player_mod.initInPlace(&me, math.Vec3.zero, 0);
    player_mod.initInPlace(&them, math.Vec3.init(0, 5, 0), 0);

    var bot: Bot = undefined;
    botInitInPlace(&bot, 1, 0);

    const cmd = botUpdate(&bot, &me, &them, bvh, 100);
    try testing.expectEqual(@as(f32, 0.0), cmd.fire);
    // But aim rotates toward the target — mouse_delta_x non-zero.
    try testing.expect(@abs(cmd.mouse_delta_x) > 0.0);
}

test "botUpdate: when LOS blocked, falls into patrol mode" {
    const bvh = try boxMapBvhForTest();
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
    var me: player_mod.Player = undefined;
    var them: player_mod.Player = undefined;
    player_mod.initInPlace(&me, math.Vec3.init(-10, 0, 1), 0);
    // Place them at the far corner — sight range = 60 m, the
    // arena diagonal is √(64² + 64²) ≈ 90 m. Past 60 m → patrol.
    // But spawn 1 is at (+10, 0, 1) which is only 20 m away.
    // For this test we synthesise an out-of-range target.
    player_mod.initInPlace(&them, math.Vec3.init(SIGHT_RANGE_M + 10, 0, 1), 0);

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

    var me: player_mod.Player = undefined;
    var them: player_mod.Player = undefined;
    player_mod.initInPlace(&me, math.Vec3.zero, 0); // yaw = 0 = +X
    player_mod.initInPlace(&them, math.Vec3.init(5, 0, 0), std.math.pi);
    me.pitch = pitchOntoBody(&me, &them);

    var bot: Bot = undefined;
    botInitInPlace(&bot, 1, 0); // slot 0 → first-fire offset 0
    const start = bot.next_fire_tick; // 0 for slot 0

    // First on-target tick at/after the offset fires.
    try testing.expectEqual(@as(f32, 1.0), botUpdate(&bot, &me, &them, bvh, start).fire);

    // Every tick within the interval is suppressed.
    try testing.expectEqual(@as(f32, 0.0), botUpdate(&bot, &me, &them, bvh, start + 1).fire);
    try testing.expectEqual(
        @as(f32, 0.0),
        botUpdate(&bot, &me, &them, bvh, start + BOT_FIRE_INTERVAL_TICKS - 1).fire,
    );

    // The first tick past the interval fires again.
    try testing.expectEqual(
        @as(f32, 1.0),
        botUpdate(&bot, &me, &them, bvh, start + BOT_FIRE_INTERVAL_TICKS).fire,
    );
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

test "botUpdate: patrol target stays inside the arena" {
    const bvh = try emptyBvhForTest();
    defer testing.allocator.destroy(bvh);

    var me: player_mod.Player = undefined;
    var them: player_mod.Player = undefined;
    player_mod.initInPlace(&me, math.Vec3.zero, 0);
    // Force patrol via out-of-range target.
    player_mod.initInPlace(&them, math.Vec3.init(1000, 0, 1), 0);

    var bot: Bot = undefined;
    botInitInPlace(&bot, 123, 0);

    // Run a few updates to exercise the re-roll path.
    var i: u32 = 0;
    while (i < 32) : (i += 1) {
        _ = botUpdate(&bot, &me, &them, bvh, i);
        if (bot.has_target) {
            try testing.expect(@abs(bot.patrol_target.x()) < box_map.ARENA_HALF);
            try testing.expect(@abs(bot.patrol_target.y()) < box_map.ARENA_HALF);
        }
    }
}

test "botContextLookup: returns command for in-range bot slot" {
    const bvh = try emptyBvhForTest();
    defer testing.allocator.destroy(bvh);

    var pp: peer_players_mod.PeerPlayers = undefined;
    peer_players_mod.peerPlayersInitInPlace(&pp);
    peer_players_mod.peerActivate(&pp, 0, math.Vec3.init(-5, 0, 1), 0);

    var observer: player_mod.Player = undefined;
    player_mod.initInPlace(&observer, math.Vec3.init(5, 0, 1), std.math.pi);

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

    var pp: peer_players_mod.PeerPlayers = undefined;
    peer_players_mod.peerPlayersInitInPlace(&pp);

    var observer: player_mod.Player = undefined;
    player_mod.initInPlace(&observer, math.Vec3.zero, 0);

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

    var me: player_mod.Player = undefined;
    var them: player_mod.Player = undefined;
    player_mod.initInPlace(&me, math.Vec3.zero, 0);
    // Force patrol mode with out-of-range observer.
    player_mod.initInPlace(&them, math.Vec3.init(1000, 0, 1), 0);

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
