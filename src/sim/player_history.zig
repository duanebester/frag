//! Per-tick player capsule history — Phase 8 Pass 8.7.6.
//!
//! Records every published snapshot's player capsule poses
//! (position + look angles + on_ground flag + stable identity)
//! into a fixed-cap, tick-keyed ring sized to
//! `SNAPSHOT_HISTORY_TICKS = 128 ticks ≈ 1 s @ 128 Hz`. The server
//! consumes this in the lag-compensation path: when a client fires
//! and reports the view-tick they were rendering at the moment of
//! the shot, the server rewinds every other player to that tick
//! before running the peer hitscan against capsule targets.
//!
//! This pass (8.7.6) builds the data structure and wires the
//! recording side into sim's `tickOnce` — it does **not** yet
//! consume the ring for hit registration. A subsequent pass
//! (8.7.7) will plumb the client's reported view-tick into the
//! weapon update, rewind capsules via this ring, and add capsule
//! targets to the hitscan path. Splitting the work that way keeps
//! each pass focused on one moving part — the same shape Pass 8.5
//! used for `BaselineRing` + `SnapshotHistory` before the delta
//! encoder in 8.6 consumed them.
//!
//! Why a separate ring (and not "rummage through `SnapshotHistory`")
//! ---------------------------------------------------------------
//!
//! `net/snapshot_history.zig` already records published
//! `WorldSnapshot`s for the delta-encode baseline path. Two
//! reasons we don't reuse it:
//!
//!   * **Different sizing.** `SnapshotHistory` is capped at 32
//!     slots (~250 ms @ 128 Hz) because each slot is a full
//!     `WorldSnapshot` (~75 KiB) and 32 × 75 KiB ≈ 2.4 MiB is
//!     already the upper bound the comptime cap guard in
//!     `net/snapshot_history.zig` allows. Lag compensation needs
//!     a full second of history (a 200 ms RTT plus a 200 ms
//!     interpolation buffer plus jitter is comfortably under
//!     1 s; CS-class FPS lag-comp typically caps at 200–250 ms,
//!     but the doubled budget gives us slack for satellite-class
//!     RTTs without re-tuning). 128 slots @ 32 × ~64 B per
//!     capsule = ~256 KiB — an order of magnitude cheaper than
//!     bumping `SnapshotHistory` to 128 slots would be.
//!
//!   * **Different access pattern.** The delta encoder reads
//!     *one* whole snapshot per ack, then iterates every byte to
//!     build the delta. The lag-comp path reads *one capsule per
//!     player* keyed by both tick and stable identity — a far
//!     smaller working set per lookup, which favours a tight
//!     per-tick array of just-the-capsules over a fat per-tick
//!     `WorldSnapshot`.
//!
//! Why store the full `Player` per slot (rather than just position)
//! ----------------------------------------------------------------
//!
//! A capsule hit-test against another peer needs only `position`
//! — the capsule is a fixed-height, fixed-radius vertical cylinder
//! centred on `position`. So the minimum-information form would
//! be `Vec3 + u8` per occupied entry (~20 B), and the per-slot
//! footprint would shrink ~3×.
//!
//! We carry the whole `Player` (64 B) instead because:
//!
//!   * The *firing* peer's eye position + look direction at the
//!     rewound tick is read from `position + yaw + pitch + …`.
//!     Reconstructing those from a position-only record would
//!     require a second per-peer ring (yaw + pitch history),
//!     doubling the bookkeeping. Storing the whole `Player`
//!     keeps the ring one structure.
//!
//!   * `on_ground` matters for a future "headshot stance"
//!     adjustment (crouched players have a shorter capsule), so
//!     pruning it now would force a re-add later.
//!
//!   * The 3× memory difference is 256 KiB → ~85 KiB. In context
//!     (`SnapshotHistory` = 2.4 MiB, `World` ≈ 2 MiB) neither
//!     figure is decisive; correctness and a single-source-of-
//!     truth shape win.
//!
//! Storage layout
//! --------------
//! Per slot:
//!   * `tick: u32` (4 B; 0 = empty-slot sentinel)
//!   * `player_count: u32` (4 B)
//!   * `_pad0: u64` (8 B; aligns `players[]` to 16)
//!   * `players: [MAX_PLAYERS]Player` (32 × 64 = 2048 B)
//!   * `player_ids: [MAX_PLAYERS]u8` (32 B; parallel to `players`)
//!
//! Total = 4 + 4 + 8 + 2048 + 32 = 2096 B per slot, 16-byte
//! aligned. × 128 slots = ~262 KiB. Heap-allocated per CLAUDE
//! rule 14 (no >50 KiB structs on the stack).
//!
//! Why a `tick == 0` sentinel
//! --------------------------
//! Matches `InputHistory`, `SnapshotHistory`, `BaselineRing`, and
//! `InputRing`. Sim's first published snapshot has `tick == 0`
//! (the publish-side `tick` is `tick_index` *before* the post-
//! tick increment), so the recorder side skips `tick_index == 0`
//! exactly as `InputHistory` does. The cost is that the very
//! first tick is never lag-comp-rewindable — but the server also
//! doesn't send tick-0 over the wire (the delta encoder gates on
//! `tick > 0`), so a client whose only acked baseline is tick 0
//! is going to get a full-snapshot encode anyway. No real-world
//! lag-comp scenario can land on tick 0.
//!
//! Allocator
//! ---------
//! Zero post-init. The ring is value-typed; the engine heap-
//! allocates it once at startup (server mode only) and the
//! pointer lives for the engine's lifetime. `record` and
//! `lookup` are pure functions over the ring.
//!
//! Threading
//! ---------
//! Single-threaded — sim writes from `tickOnce`; the lag-comp
//! rewind (a future pass) reads from sim's per-tick weapon
//! update on the same thread. Both run on the main thread today
//! (Phase 4 sim topology); no atomics required.

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const pawn = @import("../game/player.zig");
const snapshot = @import("../core/snapshot.zig");

// =============================================================================
// Mask
// =============================================================================

/// Power-of-two mask used by `tick & MASK` indexing.
/// `SNAPSHOT_HISTORY_TICKS = 128 → MASK = 127`. CLAUDE rule 3:
/// restated locally so a future change to the limit that breaks
/// the mask lights up here, where the indexing math lives.
pub const PLAYER_HISTORY_MASK: u32 = limits.SNAPSHOT_HISTORY_TICKS - 1;

comptime {
    assert(limits.SNAPSHOT_HISTORY_TICKS > 0);
    assert((limits.SNAPSHOT_HISTORY_TICKS & PLAYER_HISTORY_MASK) == 0);
    // Defensive bound — we sized memory for 128. A future bump
    // would inflate this ring linearly (~2 KiB per slot); make
    // the bump a code-review event.
    assert(limits.SNAPSHOT_HISTORY_TICKS <= 256);
}

// =============================================================================
// Wire layout
// =============================================================================

/// One snapshot of every active player's capsule pose at a single
/// tick. Stored at index `tick & PLAYER_HISTORY_MASK`. The slot is
/// *empty* iff `tick == 0`.
///
/// `extern struct` so the layout is pinned across Zig versions —
/// symmetric with `HistorySlot` in `input_history.zig`. No wire
/// path crosses this struct (the history is server-local), but
/// the pin gives the comptime-size assert below something to bite
/// on if a future field add silently grows the slot.
///
/// Field order: `tick` first (so a slot-empty test is one
/// 32-bit load at offset 0); `player_count` second (paired with
/// `tick` on the same cache line for the lookup hot path); pad to
/// 16 so `players[]` aligns; then the bulk `players` array, with
/// `player_ids` trailing (one byte per slot; small enough to
/// share the tail cache line with the array end).
pub const PlayerHistorySlot = extern struct {
    /// Tick this entry applies to. 0 = empty-slot sentinel.
    /// Set by `playerHistoryRecord`; read by `playerHistoryLookup`.
    tick: u32,

    /// Number of valid entries in `players[]` / `player_ids[]`
    /// this tick. `0..player_count` are live; trailing slots are
    /// zero / `PLAYER_ID_NONE` for hygiene.
    player_count: u32,

    /// Explicit pad to align `players[]` to 16 — `Player` is
    /// 16-aligned, and `extern struct` does not insert implicit
    /// pads between fields. CLAUDE rule 21 (buffer bleeds):
    /// initialised to 0 by `playerHistoryInitInPlace` and never
    /// touched again.
    _pad0: u64 = 0,

    /// Capsule poses, ordered exactly the same as the matching
    /// `WorldSnapshot.players[]`: slot 0 is the host, slots
    /// `1..player_count` are peers in connection-slot-ascending
    /// order. The future lag-comp rewind matches by stable id
    /// (next field), so a peer that reconnects into a different
    /// slot mid-session is still identifiable.
    players: [limits.MAX_PLAYERS]pawn.Player,

    /// Parallel stable identity, exactly mirroring
    /// `WorldSnapshot.player_ids[]`: `PLAYER_ID_HOST` for slot 0,
    /// each peer's connection-slot index for the rest,
    /// `PLAYER_ID_NONE` in trailing slots.
    player_ids: [limits.MAX_PLAYERS]u8,
};

comptime {
    // 4 (tick) + 4 (player_count) + 8 (_pad0) + 2048 (players) +
    // 32 (player_ids) = 2096. Pinned so a future field add lights
    // up here.
    assert(@sizeOf(PlayerHistorySlot) == 2096);
    // Player has 16-byte alignment, so the slot must too.
    assert(@alignOf(PlayerHistorySlot) >= 16);
}

// =============================================================================
// Ring
// =============================================================================

/// Per-tick player capsule history ring. Indexed by
/// `tick & PLAYER_HISTORY_MASK`; caller looks up by the tick the
/// entry applies to.
///
/// Field ordering: hot path (the slots array) first, then
/// bookkeeping (`latest_tick`), then diagnostic counters. CLAUDE
/// rule 9: nouns over participles.
///
/// Total size: ~262 KiB at 128 slots. Heap-allocated; CLAUDE rule
/// 14 (no >50 KiB structs on the stack).
pub const PlayerHistory = struct {
    /// The actual slot storage. Index `i` holds the entry for any
    /// tick `t` with `t & PLAYER_HISTORY_MASK == i`. Only one
    /// such tick is live per slot at a time — when sim records a
    /// new tick at the same slot index, the older entry is
    /// overwritten. That's fine because the older entry is also
    /// out of the lag-comp window (the firer's reported view-
    /// tick cannot be more than `SNAPSHOT_HISTORY_TICKS - 1`
    /// behind sim's current tick without producing a stale-tick
    /// drop on the input ring first).
    slots: [limits.SNAPSHOT_HISTORY_TICKS]PlayerHistorySlot,

    /// Highest tick ever recorded. Read by the lag-comp path to
    /// clamp the firer's reported view-tick into the live window
    /// and by the `[net]` diagnostic surface.
    latest_tick: u32,

    /// Diagnostic counters — monotonic, never reset. Surface in
    /// the server's `[net]` line.
    /// Total entries successfully recorded into the ring (slot
    /// tick set or updated). Should equal sim's `tick_index`
    /// minus one (the first tick — `tick_index == 0` — is skipped
    /// to preserve the empty-slot sentinel).
    recorded_total: u64,

    /// Records skipped because the caller passed `tick == 0` —
    /// the empty-slot sentinel. Sim's wiring in `tickOnce` filters
    /// this at the source, so this should stay at 0 in normal
    /// play. A non-zero value means a caller bypassed the
    /// sentinel guard.
    skipped_tick_zero_total: u64,

    /// Pass 8.7.9 — peer fires for which the rewind path ran
    /// (i.e. the firer's reported `view_tick > 0` resolved to a
    /// valid in-window slot and a capsule target array was
    /// built). Bumped once per fire that consults the ring; does
    /// not count fires where `view_tick == 0` (no rewind
    /// requested — peer never received a snapshot to anchor
    /// against). Surfaced in the server's `[net]` line as
    /// `lagcomp.rewound`.
    rewound_fires_total: u64,

    /// Pass 8.7.9 — peer fires that, after the capsule-aware
    /// hitscan resolved, hit a capsule target (`shot.kind ==
    /// .capsule`). The numerator to `rewound_fires_total`'s
    /// denominator on the diagnostic line. On a healthy LAN with
    /// active combat this should track the firer's actual
    /// peer-vs-peer hit rate. Surfaced as `lagcomp.capsule_hits`.
    capsule_hits_total: u64,

    /// Pass 8.7.9 — peer fires whose reported `view_tick` fell
    /// outside the ring's `[latest_tick - (TICKS-1), latest_tick]`
    /// window. These fires fall back to world-only hit-testing
    /// (the peer cannot hit another peer when the rewind is
    /// stale); a sustained non-zero value means a peer's
    /// round-trip latency exceeds the 1-second history budget
    /// — a server-side bandwidth or per-peer stall, not a
    /// client-side bug. Surfaced as `lagcomp.out_of_window`.
    out_of_window_drops_total: u64,
};

comptime {
    // 2096 × 128 = 268_288 (slots) + 4 (latest_tick) + 4 (pad to
    // u64 align) + 8 + 8 + 8 + 8 + 8 (five counters) = 268_336
    // → rounded to next 16-byte boundary = 268_336 exactly (the
    // five u64s align cleanly). Asserted as a range to absorb
    // a future counter add without pinning the exact value.
    assert(@sizeOf(PlayerHistory) >= 268_288);
    assert(@sizeOf(PlayerHistory) < 270_000);
    // Player has 16-byte alignment which propagates through the
    // slot to the ring.
    assert(@alignOf(PlayerHistory) >= 16);
}

// =============================================================================
// Init
// =============================================================================

/// Reset every slot to "empty" and zero every counter. Out-pointer
/// per CLAUDE rule 13 — the struct is ~262 KiB, never copied
/// through registers. `noinline` to prevent ReleaseFast from
/// combining the per-slot memset frames into the caller's stack
/// (CLAUDE rule 14).
///
/// Field-by-field over `SNAPSHOT_HISTORY_TICKS` so a future
/// `PlayerHistorySlot` field addition with a non-zero default is
/// a code-review event rather than a silent miss via `@memset`.
///
/// Cost: ~262 KiB of writes at startup, one-shot. Apple-Silicon
/// NEON memset hits ~40 GiB/s — under 10 µs total.
///
/// CLAUDE rule 5: 28 lines.
pub noinline fn playerHistoryInitInPlace(self: *PlayerHistory) void {
    var i: u32 = 0;
    while (i < limits.SNAPSHOT_HISTORY_TICKS) : (i += 1) {
        self.slots[i].tick = 0;
        self.slots[i].player_count = 0;
        self.slots[i]._pad0 = 0;
        // Zero each `Player` slot via `initInPlace` so the
        // resulting struct has a well-defined zero pose (unit
        // body rotation, on_ground bit clear, pads zeroed). A
        // bare `@memset` would zero `on_ground` *and* the trailing
        // pads, but a future `Player` whose default body rotation
        // is non-identity would silently regress. CLAUDE rule 21.
        var pi: u32 = 0;
        while (pi < limits.MAX_PLAYERS) : (pi += 1) {
            pawn.initInPlace(&self.slots[i].players[pi], math.Vec3.z_axis, 0);
            self.slots[i].player_ids[pi] = snapshot.PLAYER_ID_NONE;
        }
    }
    self.latest_tick = 0;
    self.recorded_total = 0;
    self.skipped_tick_zero_total = 0;
    // Pass 8.7.9 — lag-comp diagnostic counters. Zeroed at init
    // so a fresh ring reports the unambiguous "nothing has ever
    // been rewound on this server" state in the `[net]` line.
    self.rewound_fires_total = 0;
    self.capsule_hits_total = 0;
    self.out_of_window_drops_total = 0;

    // Two assertions per CLAUDE rule 3 — one at each end of the
    // array, plus the counters.
    assert(self.slots[0].tick == 0);
    assert(self.slots[limits.SNAPSHOT_HISTORY_TICKS - 1].tick == 0);
    assert(self.latest_tick == 0);
}

// =============================================================================
// Record
// =============================================================================

/// Outcome of `playerHistoryRecord`. The caller (sim's
/// `tickOnce`) bumps no counter directly — the ring's own
/// `recorded_total` / `skipped_tick_zero_total` counters track
/// outcomes internally.
pub const RecordOutcome = enum(u8) {
    /// Entry written to the ring. Slot at `tick & MASK` now holds
    /// this tick's capsule poses. Any older entry that previously
    /// occupied the slot is overwritten — fine, because it was
    /// already out of the lag-comp window.
    recorded = 0,
    /// `tick == 0`. The sentinel value never enters the ring;
    /// caller bug if seen (sim's `tickOnce` filters at the
    /// source). Surfaced as an outcome rather than asserted so a
    /// debug build that hits the case fails visibly via the
    /// counter without panicking the entire server.
    tick_zero = 1,
};

/// Record the per-player capsule snapshot for `tick`. Reads the
/// player block directly from the just-published `WorldSnapshot`
/// so the recorded poses are byte-identical to what the wire
/// encoder will emit — keeping the lag-comp rewind path in lock-
/// step with what every client received.
///
/// Updates `latest_tick` if `tick > latest_tick` (tick numbers are
/// monotonically increasing within a session and never wrap
/// inside any realistic uptime — straight-line comparison is
/// correct).
///
/// Cost: ~2 KiB memcpy per call (one slot's worth of capsules +
/// the parallel ids). Caller invokes once per published tick —
/// at 128 Hz that's ~256 KiB/s sustained, well under any cache or
/// bandwidth threshold.
///
/// CLAUDE rule 5: 32 lines.
pub fn playerHistoryRecord(
    self: *PlayerHistory,
    tick: u32,
    src: *const snapshot.WorldSnapshot,
) RecordOutcome {
    // Sentinel guard — `tick == 0` is the empty-slot marker and
    // must never enter the ring. CLAUDE rule 11 (positive form):
    // "tick must be in the valid range."
    if (tick == 0) {
        self.skipped_tick_zero_total += 1;
        return RecordOutcome.tick_zero;
    }
    assert(tick > 0);
    // Cross-check against the producer's contract — `writePlayers`
    // caps at `MAX_PLAYERS` and never publishes 0.
    assert(src.player_count >= 1);
    assert(src.player_count <= limits.MAX_PLAYERS);

    const slot_index: u32 = tick & PLAYER_HISTORY_MASK;
    assert(slot_index < limits.SNAPSHOT_HISTORY_TICKS);

    self.slots[slot_index].tick = tick;
    self.slots[slot_index].player_count = src.player_count;
    self.slots[slot_index]._pad0 = 0;

    // The lag-comp rewind doesn't need the full `PlayerSnapshot`
    // (it operates on capsule poses, not on the wire-shaped
    // serialised form); reconstruct each `Player` from the
    // snapshot fields the recorder cares about. The cost is one
    // small struct write per active player — under a microsecond
    // on the hot path.
    var i: u32 = 0;
    while (i < src.player_count) : (i += 1) {
        playerFromSnapshot(&src.players[i], &self.slots[slot_index].players[i]);
        self.slots[slot_index].player_ids[i] = src.player_ids[i];
    }
    // Trailing-slot hygiene: stamp `PLAYER_ID_NONE` everywhere the
    // producer didn't write a real id, so a future consumer that
    // walks the whole array (rather than `[0..player_count)`) sees
    // the sentinel rather than a stale id from a prior recording.
    // CLAUDE rule 21.
    while (i < limits.MAX_PLAYERS) : (i += 1) {
        self.slots[slot_index].player_ids[i] = snapshot.PLAYER_ID_NONE;
    }

    if (tick > self.latest_tick) {
        self.latest_tick = tick;
    }
    self.recorded_total += 1;

    // Post: slot now records the source's tick and count.
    assert(self.slots[slot_index].tick == tick);
    assert(self.slots[slot_index].player_count == src.player_count);
    return RecordOutcome.recorded;
}

/// Reconstruct a `Player` from a `PlayerSnapshot` for the
/// recorder. The snapshot writer is the inverse of this — see
/// `tick.writePlayerZero` / `tick.writePeerSnapshotSlot`. Kept
/// here (rather than in `snapshot.zig`) because the only caller
/// is the history recorder and the function depends on `Player`'s
/// layout, which the snapshot module deliberately doesn't import.
///
/// CLAUDE rule 20: primitive args (two pointers, no `self`).
/// CLAUDE rule 5: 16 lines.
pub fn playerFromSnapshot(
    src: *const snapshot.PlayerSnapshot,
    out: *pawn.Player,
) void {
    out.position = src.transform.position;
    out.velocity = src.velocity.linear;
    out.yaw = src.look_yaw;
    out.pitch = src.look_pitch;
    out.on_ground = (src.flags & snapshot.PLAYER_FLAG_ON_GROUND) != 0;
    // Pads — explicitly zeroed (CLAUDE rule 21: buffer bleeds).
    // `Player` carries trailing padding to round its size to 64;
    // those bytes must be deterministic for the future lag-comp
    // rewind's bit-identical replay path.
    out.melee_ticks = 0;
    out.melee_spent = false;
    out.jump_wait_ticks = 0;
    out.ledge_ticks = 0;
    out.land_ticks = 0;
    out.land_drop_mm = 0;
    out._pad1 = 0;
    out._pad3 = 0;
    out._pad4 = 0;
}

// =============================================================================
// Lookup
// =============================================================================

/// Return a pointer to the slot recorded for `tick`, or `null` if
/// the ring doesn't have one (slot empty or holds a different
/// tick). Pointer is stable until the next `playerHistoryRecord`
/// at the matching slot — the lag-comp rewind holds the pointer
/// only for the duration of one hitscan and then discards it.
///
/// CLAUDE rule 5: 12 lines.
pub fn playerHistoryLookup(
    self: *const PlayerHistory,
    tick: u32,
) ?*const PlayerHistorySlot {
    if (tick == 0) return null; // sentinel
    const slot_index: u32 = tick & PLAYER_HISTORY_MASK;
    assert(slot_index < limits.SNAPSHOT_HISTORY_TICKS);
    const slot = &self.slots[slot_index];
    if (slot.tick != tick) return null;
    return slot;
}

/// Return the highest tick ever recorded, or 0 if the ring is
/// empty. Used by the future lag-comp rewind to clamp the
/// firer's reported view-tick into the live window, and by the
/// `[net]` diagnostic surface.
pub inline fn playerHistoryLatestTick(self: *const PlayerHistory) u32 {
    return self.latest_tick;
}

// =============================================================================
// Lag-comp rewind (Pass 8.7.9)
// =============================================================================

/// Result of `playerHistoryRewind` — either a valid slot the
/// caller should rewind to, or one of the explicit fall-back
/// reasons. CLAUDE rule 11: every variant carries a positive
/// meaning rather than `null` + counter-bookkeeping at the call
/// site.
pub const RewindOutcome = union(enum) {
    /// A valid in-window slot was found. The carried pointer is
    /// stable until the next `playerHistoryRecord` at the matching
    /// ring slot, which is the next tick boundary at the earliest.
    /// The lag-comp consumer reads through it once per shot and
    /// discards immediately — no aliasing risk.
    slot: *const PlayerHistorySlot,
    /// `view_tick == 0` — the peer never reported a view tick.
    /// Pass 7.3-equivalent behaviour: hit-test against world
    /// geometry only. Not counted as a fire by the lag-comp
    /// counters (the rewind wasn't actually attempted).
    no_request,
    /// `view_tick < latest_tick - (TICKS-1)`. The peer is firing
    /// against data older than the server's history budget can
    /// reproduce. The caller bumps `out_of_window_drops_total`
    /// and falls back to world-only hit-testing.
    out_of_window,
    /// `view_tick > latest_tick`. Treated as an in-window hit
    /// after clamping to `latest_tick` — a peer one or two ticks
    /// ahead of the server is normal on a sub-100 ms RTT (their
    /// view of the world is rooted in the *future-most* server
    /// snapshot they've acked, not the one the server is about
    /// to publish). The clamp resolves to the most-recent
    /// recorded slot. The caller treats this as a `slot` outcome
    /// for counter purposes.
    clamped: *const PlayerHistorySlot,
};

/// Resolve a firer's reported `view_tick` to a `PlayerHistorySlot`
/// for capsule rewind, applying the window-clamp policy in one
/// place so the call site reads as a flat `switch` on the
/// outcome. Pure function; no counter bumps here (the caller
/// owns the diagnostic surface so the same `RewindOutcome` can
/// be returned with or without bumping).
///
/// Window contract: `[latest_tick - (SNAPSHOT_HISTORY_TICKS - 1),
/// latest_tick]`. Below the lower bound → `.out_of_window`; above
/// the upper bound → `.clamped`; otherwise → `.slot` if the
/// matching ring entry exists. If `view_tick > 0` but the ring
/// is empty (`latest_tick == 0`, i.e. before sim has published
/// its first non-sentinel tick), we report `.out_of_window`
/// because the caller has nothing to rewind to.
///
/// CLAUDE rule 5: 26 lines.
pub fn playerHistoryRewind(
    self: *const PlayerHistory,
    view_tick: u32,
) RewindOutcome {
    if (view_tick == 0) return .no_request;
    // Ring empty — sim has not published a non-sentinel tick yet.
    // Treat as out-of-window so the caller's drop counter
    // captures the symptom (peer fired before the server's first
    // publish round-trip completed).
    if (self.latest_tick == 0) return .out_of_window;

    // Clamp the view-tick upward: a peer one or two ticks ahead
    // of the server's most recent publish is the steady-state
    // case on sub-100 ms RTTs and is not an error.
    if (view_tick > self.latest_tick) {
        const slot = playerHistoryLookup(self, self.latest_tick) orelse {
            return .out_of_window; // ring inconsistency — defensive
        };
        return .{ .clamped = slot };
    }

    // In-window check uses the saturating-subtract pattern so a
    // `latest_tick < TICKS - 1` early-session ring still behaves
    // sensibly (oldest valid tick is 1, the first non-sentinel).
    const window: u32 = limits.SNAPSHOT_HISTORY_TICKS - 1;
    const oldest: u32 = if (self.latest_tick > window)
        self.latest_tick - window
    else
        1;
    if (view_tick < oldest) return .out_of_window;

    // In-window: the requested slot must be present (the ring
    // never overwrites an in-window tick because the window is
    // exactly the ring's capacity).
    if (playerHistoryLookup(self, view_tick)) |slot| {
        assert(view_tick <= self.latest_tick);
        assert(self.latest_tick - view_tick < limits.SNAPSHOT_HISTORY_TICKS);
        return .{ .slot = slot };
    }
    // Defensive: an in-window tick missing the lookup means a
    // gap in the recording (sim was attached partway into the
    // session). Treat as out-of-window so the caller's counter
    // captures it rather than silently routing the fire through
    // world-only.
    return .out_of_window;
}

// =============================================================================
// Tests
// =============================================================================
//
// These tests build a `PlayerHistory` on the heap (~262 KiB —
// well past the test runner's stack budget, so heap-allocated by
// every test) and drive it directly. No sim, no net — just the
// ring.

const testing = std.testing;

fn freshHistory(allocator: std.mem.Allocator) !*PlayerHistory {
    const h = try allocator.create(PlayerHistory);
    playerHistoryInitInPlace(h);
    return h;
}

/// Build a minimal `WorldSnapshot` for the recorder tests. Only
/// the fields the recorder reads (`tick`, `player_count`,
/// `players[0..count]`, `player_ids[0..count]`) are populated;
/// the rest is left zero-init.
fn makeSnapshot(
    allocator: std.mem.Allocator,
    tick: u64,
    host_x: f32,
    peer_count: u32,
) !*snapshot.WorldSnapshot {
    const ws = try allocator.create(snapshot.WorldSnapshot);
    ws.* = std.mem.zeroes(snapshot.WorldSnapshot);
    ws.tick = tick;
    ws.player_count = 1 + peer_count;
    ws.players[0] = .{
        .transform = .{
            .position = math.Vec3.init(host_x, 0, 0.9),
            .rotation = math.Quat.identity,
        },
        .velocity = .{ .linear = math.Vec3.zero },
        .health = 100,
        .flags = snapshot.PLAYER_FLAG_ON_GROUND,
        .look_yaw = 0,
        .look_pitch = 0,
        .shots_fired = 0,
    };
    ws.player_ids[0] = snapshot.PLAYER_ID_HOST;
    var pi: u32 = 0;
    while (pi < peer_count) : (pi += 1) {
        ws.players[1 + pi] = .{
            .transform = .{
                .position = math.Vec3.init(host_x + @as(f32, @floatFromInt(pi + 1)), 0, 0.9),
                .rotation = math.Quat.identity,
            },
            .velocity = .{ .linear = math.Vec3.zero },
            .health = 100,
            .flags = snapshot.PLAYER_FLAG_ON_GROUND,
            .look_yaw = std.math.pi,
            .look_pitch = 0,
            .shots_fired = 0,
        };
        ws.player_ids[1 + pi] = @intCast(pi);
    }
    // Fill trailing ids with the sentinel — matches what the real
    // `writePlayers` does.
    var trailing: u32 = 1 + peer_count;
    while (trailing < limits.MAX_PLAYERS) : (trailing += 1) {
        ws.player_ids[trailing] = snapshot.PLAYER_ID_NONE;
    }
    return ws;
}

test "init: every slot is empty (tick == 0) and counters are zero" {
    const gpa = testing.allocator;
    const h = try freshHistory(gpa);
    defer gpa.destroy(h);

    try testing.expectEqual(@as(u32, 0), h.latest_tick);
    try testing.expectEqual(@as(u64, 0), h.recorded_total);
    try testing.expectEqual(@as(u64, 0), h.skipped_tick_zero_total);

    var i: u32 = 0;
    while (i < limits.SNAPSHOT_HISTORY_TICKS) : (i += 1) {
        try testing.expectEqual(@as(u32, 0), h.slots[i].tick);
        try testing.expectEqual(@as(u32, 0), h.slots[i].player_count);
        try testing.expectEqual(snapshot.PLAYER_ID_NONE, h.slots[i].player_ids[0]);
        try testing.expectEqual(
            snapshot.PLAYER_ID_NONE,
            h.slots[i].player_ids[limits.MAX_PLAYERS - 1],
        );
    }
}

test "record/lookup round-trip: a fresh entry is readable by tick" {
    const gpa = testing.allocator;
    const h = try freshHistory(gpa);
    defer gpa.destroy(h);

    const ws = try makeSnapshot(gpa, 7, 3.5, 0);
    defer gpa.destroy(ws);

    const outcome = playerHistoryRecord(h, 7, ws);
    try testing.expectEqual(RecordOutcome.recorded, outcome);

    const slot = playerHistoryLookup(h, 7);
    try testing.expect(slot != null);
    try testing.expectEqual(@as(u32, 7), slot.?.tick);
    try testing.expectEqual(@as(u32, 1), slot.?.player_count);
    try testing.expectEqual(@as(f32, 3.5), slot.?.players[0].position.x());
    try testing.expectEqual(snapshot.PLAYER_ID_HOST, slot.?.player_ids[0]);

    try testing.expectEqual(@as(u64, 1), h.recorded_total);
    try testing.expectEqual(@as(u32, 7), h.latest_tick);
}

test "record copies the player block (mutating src after record does not change history)" {
    // The recorder takes the source by const-pointer and copies
    // every field it reads. Mutating the source after the call
    // must not leak through to the stored slot — otherwise the
    // future lag-comp rewind would see whatever the next sim
    // tick's snapshot looks like, not the snapshot of the
    // recorded tick.
    const gpa = testing.allocator;
    const h = try freshHistory(gpa);
    defer gpa.destroy(h);

    const ws = try makeSnapshot(gpa, 11, 1.0, 2);
    defer gpa.destroy(ws);

    _ = playerHistoryRecord(h, 11, ws);
    // Mutate the source after recording.
    ws.players[0].transform.position = math.Vec3.init(99, 99, 99);
    ws.player_ids[0] = 0xAB;

    const slot = playerHistoryLookup(h, 11);
    try testing.expect(slot != null);
    try testing.expectEqual(@as(f32, 1.0), slot.?.players[0].position.x());
    try testing.expectEqual(snapshot.PLAYER_ID_HOST, slot.?.player_ids[0]);
}

test "record reconstructs Player.on_ground from PLAYER_FLAG_ON_GROUND" {
    // The recorder lowers a `PlayerSnapshot` (flags-based) back
    // to a `Player` (bool-based). Verify the bit -> bool mapping
    // round-trips so the future rewind sees the same
    // `on_ground` state the wire encoder shipped.
    const gpa = testing.allocator;
    const h = try freshHistory(gpa);
    defer gpa.destroy(h);

    const ws = try makeSnapshot(gpa, 13, 0, 0);
    defer gpa.destroy(ws);

    // Case 1: flag set → on_ground = true.
    _ = playerHistoryRecord(h, 13, ws);
    try testing.expect(playerHistoryLookup(h, 13).?.players[0].on_ground);

    // Case 2: flag cleared → on_ground = false.
    ws.tick = 14;
    ws.players[0].flags = 0;
    _ = playerHistoryRecord(h, 14, ws);
    try testing.expect(!playerHistoryLookup(h, 14).?.players[0].on_ground);
}

test "record/multi-peer: every active slot lands in the stored block" {
    const gpa = testing.allocator;
    const h = try freshHistory(gpa);
    defer gpa.destroy(h);

    const ws = try makeSnapshot(gpa, 21, 10.0, 3);
    defer gpa.destroy(ws);

    _ = playerHistoryRecord(h, 21, ws);
    const slot = playerHistoryLookup(h, 21);
    try testing.expect(slot != null);
    try testing.expectEqual(@as(u32, 4), slot.?.player_count); // 1 host + 3 peers

    // Host at slot 0.
    try testing.expectEqual(snapshot.PLAYER_ID_HOST, slot.?.player_ids[0]);
    try testing.expectEqual(@as(f32, 10.0), slot.?.players[0].position.x());

    // Peers in slots 1..3 with x = 11, 12, 13 and stable id = 0, 1, 2.
    try testing.expectEqual(@as(u8, 0), slot.?.player_ids[1]);
    try testing.expectEqual(@as(f32, 11.0), slot.?.players[1].position.x());
    try testing.expectEqual(@as(u8, 1), slot.?.player_ids[2]);
    try testing.expectEqual(@as(f32, 12.0), slot.?.players[2].position.x());
    try testing.expectEqual(@as(u8, 2), slot.?.player_ids[3]);
    try testing.expectEqual(@as(f32, 13.0), slot.?.players[3].position.x());

    // Trailing ids are the sentinel.
    try testing.expectEqual(snapshot.PLAYER_ID_NONE, slot.?.player_ids[4]);
    try testing.expectEqual(
        snapshot.PLAYER_ID_NONE,
        slot.?.player_ids[limits.MAX_PLAYERS - 1],
    );
}

test "lookup of empty slot returns null" {
    const gpa = testing.allocator;
    const h = try freshHistory(gpa);
    defer gpa.destroy(h);

    try testing.expect(playerHistoryLookup(h, 1) == null);
    try testing.expect(playerHistoryLookup(h, 99) == null);
}

test "lookup of tick 0 returns null (sentinel)" {
    const gpa = testing.allocator;
    const h = try freshHistory(gpa);
    defer gpa.destroy(h);

    // Even after recording entries at non-zero ticks, lookup(0)
    // returns null because 0 is the empty-slot sentinel.
    const ws = try makeSnapshot(gpa, 5, 0, 0);
    defer gpa.destroy(ws);
    _ = playerHistoryRecord(h, 5, ws);
    try testing.expect(playerHistoryLookup(h, 0) == null);
}

test "record rejects tick 0 as the empty-slot sentinel" {
    const gpa = testing.allocator;
    const h = try freshHistory(gpa);
    defer gpa.destroy(h);

    const ws = try makeSnapshot(gpa, 0, 0, 0);
    defer gpa.destroy(ws);
    const outcome = playerHistoryRecord(h, 0, ws);
    try testing.expectEqual(RecordOutcome.tick_zero, outcome);

    try testing.expectEqual(@as(u64, 0), h.recorded_total);
    try testing.expectEqual(@as(u64, 1), h.skipped_tick_zero_total);
}

test "record/wrap: ticks at the modular boundary land in distinct slots" {
    // tick N and tick N+CAPACITY map to the same slot index. The
    // newer one overwrites — the older entry was already out of
    // the lag-comp window by the time the newer one came in.
    const gpa = testing.allocator;
    const h = try freshHistory(gpa);
    defer gpa.destroy(h);

    const ws_a = try makeSnapshot(gpa, 5, 1.0, 0);
    defer gpa.destroy(ws_a);
    _ = playerHistoryRecord(h, 5, ws_a);

    const overwriting_tick: u32 = 5 + limits.SNAPSHOT_HISTORY_TICKS;
    const ws_b = try makeSnapshot(gpa, overwriting_tick, 2.0, 0);
    defer gpa.destroy(ws_b);
    _ = playerHistoryRecord(h, overwriting_tick, ws_b);

    // The old tick (5) is gone; the new tick occupies the slot.
    try testing.expect(playerHistoryLookup(h, 5) == null);
    const newer = playerHistoryLookup(h, overwriting_tick);
    try testing.expect(newer != null);
    try testing.expectEqual(@as(f32, 2.0), newer.?.players[0].position.x());

    try testing.expectEqual(@as(u64, 2), h.recorded_total);
    try testing.expectEqual(overwriting_tick, h.latest_tick);
}

test "record/duplicate: same tick re-recorded overwrites in place" {
    const gpa = testing.allocator;
    const h = try freshHistory(gpa);
    defer gpa.destroy(h);

    const ws_a = try makeSnapshot(gpa, 10, 1.0, 0);
    defer gpa.destroy(ws_a);
    _ = playerHistoryRecord(h, 10, ws_a);

    const ws_b = try makeSnapshot(gpa, 10, 99.0, 0);
    defer gpa.destroy(ws_b);
    _ = playerHistoryRecord(h, 10, ws_b);

    const slot = playerHistoryLookup(h, 10);
    try testing.expect(slot != null);
    try testing.expectEqual(@as(f32, 99.0), slot.?.players[0].position.x());
    try testing.expectEqual(@as(u64, 2), h.recorded_total);
    try testing.expectEqual(@as(u32, 10), h.latest_tick);
}

test "latest_tick reflects the maximum recorded, not the most-recent call" {
    const gpa = testing.allocator;
    const h = try freshHistory(gpa);
    defer gpa.destroy(h);

    const ws10 = try makeSnapshot(gpa, 10, 0, 0);
    defer gpa.destroy(ws10);
    const ws5 = try makeSnapshot(gpa, 5, 0, 0);
    defer gpa.destroy(ws5);
    const ws7 = try makeSnapshot(gpa, 7, 0, 0);
    defer gpa.destroy(ws7);

    _ = playerHistoryRecord(h, 10, ws10);
    _ = playerHistoryRecord(h, 5, ws5);
    _ = playerHistoryRecord(h, 7, ws7);

    // Even though the last call was for tick 7, latest_tick
    // reflects the max ever recorded.
    try testing.expectEqual(@as(u32, 10), h.latest_tick);
}

test "playerHistoryLatestTick: 0 when empty, matches latest_tick after records" {
    const gpa = testing.allocator;
    const h = try freshHistory(gpa);
    defer gpa.destroy(h);

    try testing.expectEqual(@as(u32, 0), playerHistoryLatestTick(h));

    const ws = try makeSnapshot(gpa, 42, 0, 0);
    defer gpa.destroy(ws);
    _ = playerHistoryRecord(h, 42, ws);
    try testing.expectEqual(@as(u32, 42), playerHistoryLatestTick(h));
}

test "long run: 4× capacity of inserts keeps the most-recent CAPACITY ticks" {
    // Insert 4× the ring capacity. The most-recent CAPACITY ticks
    // must be readable; everything older is evicted.
    const gpa = testing.allocator;
    const h = try freshHistory(gpa);
    defer gpa.destroy(h);

    const ws = try makeSnapshot(gpa, 1, 0, 0);
    defer gpa.destroy(ws);

    const total: u32 = 4 * limits.SNAPSHOT_HISTORY_TICKS;
    var t: u32 = 1;
    while (t <= total) : (t += 1) {
        ws.tick = t;
        ws.players[0].transform.position = math.Vec3.init(@floatFromInt(t), 0, 0.9);
        _ = playerHistoryRecord(h, t, ws);
    }

    // Recent window: [total - CAPACITY + 1, total] is live.
    var probe: u32 = total - limits.SNAPSHOT_HISTORY_TICKS + 1;
    while (probe <= total) : (probe += 1) {
        const slot = playerHistoryLookup(h, probe);
        try testing.expect(slot != null);
        try testing.expectEqual(@as(f32, @floatFromInt(probe)), slot.?.players[0].position.x());
    }
    // Everything older is gone — probe just past the live edge.
    try testing.expect(playerHistoryLookup(h, total - limits.SNAPSHOT_HISTORY_TICKS) == null);
    try testing.expect(playerHistoryLookup(h, 1) == null);
}

test "PlayerHistorySlot size and alignment are pinned" {
    try testing.expectEqual(@as(usize, 2096), @sizeOf(PlayerHistorySlot));
    try testing.expect(@alignOf(PlayerHistorySlot) >= 16);
}

test "PlayerHistory size pin: under 270 KiB, above 262 KiB algebraic minimum" {
    try testing.expect(@sizeOf(PlayerHistory) >= 268_288);
    try testing.expect(@sizeOf(PlayerHistory) < 270_000);
}

// =============================================================================
// Pass 8.7.9 — playerHistoryRewind tests
// =============================================================================
//
// Each test builds a small ring of recordings via `makeSnapshot`
// + `playerHistoryRecord`, then exercises one branch of the
// `RewindOutcome` decision tree. The counters are *not* bumped
// by `playerHistoryRewind` itself — the caller (sim's
// `applyOnePeerInput`) owns that policy — so we read the outcome
// variant directly.

test "rewind: view_tick = 0 returns .no_request" {
    // The "peer never reported a view-tick" sentinel. The rewind
    // path must not consult the ring at all; the caller routes
    // the shot through the world-only path.
    const h = try freshHistory(testing.allocator);
    defer testing.allocator.destroy(h);

    const snap = try makeSnapshot(testing.allocator, 5, 1.0, 0);
    defer testing.allocator.destroy(snap);
    _ = playerHistoryRecord(h, 5, snap);

    const outcome = playerHistoryRewind(h, 0);
    try testing.expect(outcome == .no_request);
}

test "rewind: empty ring returns .out_of_window even for valid view_tick" {
    // A fresh ring has `latest_tick == 0`. A peer firing before
    // sim's first non-sentinel publish has nothing to rewind to;
    // the caller bumps the drop counter and falls back to
    // world-only hit-testing.
    const h = try freshHistory(testing.allocator);
    defer testing.allocator.destroy(h);

    const outcome = playerHistoryRewind(h, 42);
    try testing.expect(outcome == .out_of_window);
}

test "rewind: in-window view_tick returns .slot with the matching pointer" {
    // Happy path. Record ticks 1..10, then rewind to tick 7 and
    // verify we get back a pointer to the recorded slot for that
    // tick. The pointer must satisfy `slot.tick == 7` — the
    // invariant the lag-comp consumer relies on.
    const h = try freshHistory(testing.allocator);
    defer testing.allocator.destroy(h);

    var t: u32 = 1;
    while (t <= 10) : (t += 1) {
        const snap = try makeSnapshot(testing.allocator, t, @floatFromInt(t), 0);
        defer testing.allocator.destroy(snap);
        _ = playerHistoryRecord(h, t, snap);
    }

    const outcome = playerHistoryRewind(h, 7);
    try testing.expect(outcome == .slot);
    try testing.expectEqual(@as(u32, 7), outcome.slot.tick);
    try testing.expectEqual(@as(f32, 7), outcome.slot.players[0].position.x());
}

test "rewind: view_tick > latest_tick returns .clamped to most-recent slot" {
    // The steady-state "peer is one or two ticks ahead" case.
    // Latest recorded is 10; peer reports 13. We expect a
    // `.clamped` outcome pointing at tick 10.
    const h = try freshHistory(testing.allocator);
    defer testing.allocator.destroy(h);

    var t: u32 = 1;
    while (t <= 10) : (t += 1) {
        const snap = try makeSnapshot(testing.allocator, t, @floatFromInt(t), 0);
        defer testing.allocator.destroy(snap);
        _ = playerHistoryRecord(h, t, snap);
    }

    const outcome = playerHistoryRewind(h, 13);
    try testing.expect(outcome == .clamped);
    try testing.expectEqual(@as(u32, 10), outcome.clamped.tick);
}

test "rewind: view_tick below window returns .out_of_window" {
    // Fill the ring with 130 ticks so `latest_tick = 130` and
    // the live window is `[3, 130]`. A peer firing against tick
    // 2 has fallen ~128 ticks (= 1 second) behind — out of
    // window. The caller bumps the drop counter.
    const h = try freshHistory(testing.allocator);
    defer testing.allocator.destroy(h);

    var t: u32 = 1;
    while (t <= 130) : (t += 1) {
        const snap = try makeSnapshot(testing.allocator, t, @floatFromInt(t), 0);
        defer testing.allocator.destroy(snap);
        _ = playerHistoryRecord(h, t, snap);
    }

    // Tick 2 was overwritten by tick 130 (`2 & MASK == 130 & MASK
    // because TICKS = 128`); rewind must report out-of-window.
    const outcome = playerHistoryRewind(h, 2);
    try testing.expect(outcome == .out_of_window);
}

test "rewind: in-window oldest boundary is inclusive (tick = latest - (TICKS-1))" {
    // The lower-bound edge case. `latest = 130` → oldest = 3.
    // A peer firing against tick 3 must succeed; tick 2 must not.
    const h = try freshHistory(testing.allocator);
    defer testing.allocator.destroy(h);

    var t: u32 = 1;
    while (t <= 130) : (t += 1) {
        const snap = try makeSnapshot(testing.allocator, t, @floatFromInt(t), 0);
        defer testing.allocator.destroy(snap);
        _ = playerHistoryRecord(h, t, snap);
    }

    const oldest = playerHistoryRewind(h, 3);
    try testing.expect(oldest == .slot);
    try testing.expectEqual(@as(u32, 3), oldest.slot.tick);

    const beyond = playerHistoryRewind(h, 2);
    try testing.expect(beyond == .out_of_window);
}

test "rewind: latest_tick is the upper boundary (inclusive)" {
    // Rewinding to the most-recent recorded tick returns a real
    // `.slot` (not `.clamped`). The `.clamped` variant is reserved
    // for `view_tick > latest_tick`.
    const h = try freshHistory(testing.allocator);
    defer testing.allocator.destroy(h);

    var t: u32 = 1;
    while (t <= 50) : (t += 1) {
        const snap = try makeSnapshot(testing.allocator, t, @floatFromInt(t), 0);
        defer testing.allocator.destroy(snap);
        _ = playerHistoryRecord(h, t, snap);
    }

    const outcome = playerHistoryRewind(h, 50);
    try testing.expect(outcome == .slot);
    try testing.expectEqual(@as(u32, 50), outcome.slot.tick);
}

test "rewind: early-session ring (latest < TICKS-1) keeps oldest = 1" {
    // Saturating-subtract case. With only 5 ticks recorded,
    // `latest_tick = 5` and the saturating-subtract gives
    // `oldest = 1` (the first non-sentinel). Tick 1 must be in
    // window; tick 0 is the sentinel and returns .no_request.
    const h = try freshHistory(testing.allocator);
    defer testing.allocator.destroy(h);

    var t: u32 = 1;
    while (t <= 5) : (t += 1) {
        const snap = try makeSnapshot(testing.allocator, t, @floatFromInt(t), 0);
        defer testing.allocator.destroy(snap);
        _ = playerHistoryRecord(h, t, snap);
    }

    try testing.expect(playerHistoryRewind(h, 1) == .slot);
    try testing.expect(playerHistoryRewind(h, 5) == .slot);
    try testing.expect(playerHistoryRewind(h, 0) == .no_request);
}

test "rewind: gap in recordings (mid-window tick missing) returns .out_of_window" {
    // Simulate a sim that attached the history partway in:
    // ticks 1..3 are missing because attach happened at tick 4.
    // The window now includes [1, 4], but tick 2's slot is
    // empty. A rewind for tick 2 returns `.out_of_window` (the
    // defensive branch) so the caller's drop counter captures
    // the symptom.
    const h = try freshHistory(testing.allocator);
    defer testing.allocator.destroy(h);

    // Only record tick 4.
    const snap = try makeSnapshot(testing.allocator, 4, 4.0, 0);
    defer testing.allocator.destroy(snap);
    _ = playerHistoryRecord(h, 4, snap);

    // Tick 2: within the window `[1, 4]` but the slot is empty.
    const outcome = playerHistoryRewind(h, 2);
    try testing.expect(outcome == .out_of_window);
}
