# Milestone 1 — Frag-limit deathmatch

> **Status:** 🟡 in progress. This is the first "engine → game" milestone: it
> turns the existing tech demo (a lit box you can run and shoot bots in) into a
> _match_ with stakes — a frag limit, a winner, and a scoreboard.
>
> **Progress:** The deterministic match core has landed. On top of piece 1
> (the pure `game/match.zig` leaf — frag/death table, `MatchPhase`,
> `recordFrag`/`victorySlot`/`nextPhase`) and the `limits.zig` caps, the sim is
> now wired end-to-end: `SimState.match` is initialised in `simInitInPlace`;
> kill attribution is captured at the single `applyDamageFromCapsuleHit`
> chokepoint (host + peer + bot in one edit) and gated to `.live`; the
> `sim/systems/match.zig` **referee** advances the phase clock each tick, stamps
> the winner, and runs the round reset (re-pose every slot via
> `respawn.respawnAllSlots` + zero the frag table); and the host pawn is frozen
> during `.over`. Green on `zig build test` (incl. a referee-level determinism
> test) and `zig build check-layers` (no `sim/` import); `zig build bot-soak
-Doptimize=ReleaseFast` PASSes all rows (8-bot `sim` p99 ≈ 5 µs, budget 5 ms —
> no regression). Task-order steps 1–6 + 8 done; **step 7 (HUD scoreboard)
> remains** — see the note in §7 and §11.
>
> **Changed since:** the warmup phase is gone. A match starts `.live`, and
> `.over` resets the round straight back to `.live`. Mentions of warmup below
> record the original design.

This doc is the design source of truth for the milestone. It obeys the 24
rules in [`../CLAUDE.md`](../CLAUDE.md); rule citations below use the rule
number (e.g. "rule 5: 70-line function limit"). Phase/done-when conventions
follow [`PLAN.md`](./PLAN.md) §7 and the build log in
[`PROGRESS.md`](./PROGRESS.md).

---

## 1. Why this milestone (and not maps or weapons)

The kill → death → respawn loop **already runs**. What's missing is
_aggregation and termination_: nothing turns the per-slot death counters into
a score, declares a winner, or resets the round.

Three facts make this the cheapest high-value slice:

- **The scoring substrate exists.** `sim/health.zig` already tracks
  `deaths_total`, `damage_applied_total`, and `respawns_total` per slot, and
  `applyDamage` returns a `DamageOutcome{.alive, .killed, .already_dead}`. The
  `.killed` outcome is the natural kill _event_ a frag table feeds on.
- **The kill chokepoint exists.** Both fire paths — host fire in
  `sim/tick.zig` and peer/bot fire in `sim/systems/peer_input.zig` — funnel
  through **one** function, `damage.applyDamageFromCapsuleHit`. Today it
  discards the outcome with `_ = vitals.applyDamage(...)`. Capturing that
  return value gives us kill attribution for free at a single site.
- **Respawn reset exists.** `sim/systems/respawn.zig:applyRespawns` already
  re-poses and re-arms any slot via `completeRespawn`; a round reset is the
  same machinery applied to every slot at once.

By contrast, a **weapon roster** needs a new `Player.equipped_weapon_id` field
threaded through the pinned 64-byte `Player` wire struct, and a **second map**
needs a map interface to replace the 11 direct `@import("box_map.zig")`
constant references. Both cross the wire-format / determinism boundary and are
deferred to their own milestones (§9).

This milestone is mostly **pure, deterministic, fixed-cap** code — exactly the
shape this codebase is built for.

---

## 2. Scope

### In scope (v1)

- A `game/match.zig` module: `MatchState` enum, a fixed-cap frag table, and
  pure transition/query functions.
- New hard caps in `src/limits.zig` (frag limit, warmup/over durations, time
  limit).
- Kill attribution wired into the existing `applyDamageFromCapsuleHit`
  chokepoint.
- A per-tick match driver hooked into `sim/tick.zig:tickOnce`, after damage
  resolves and before the snapshot is published.
- Round reset: on victory, re-pose + re-arm every slot (reusing respawn) and
  zero the frag table.
- A HUD scoreboard drawn with the existing 5×7 bitmap font in `gfx/hud.zig`.
- Offline / host-authoritative play (host + bots). This is enough to make the
  demo a _game_.

### Out of scope (explicit non-goals — see §9)

- **Networked scoreboard sync.** Showing live frag counts on remote _clients_
  requires putting the frag table in the snapshot — a wire-format change.
  v1 renders the scoreboard from local authoritative state only.
- Weapon roster / ammo / switching.
- A second map or any map abstraction.
- Team modes, objectives, kill feed scroll, spectator, end-of-match camera.

---

## 3. Architecture & layering (read this first)

There is a **layer-DAG constraint** that shapes the whole design, enforced by
`zig build check-layers` (folded into `zig build test`):

- `game/` is a **rank-2** layer. `game/player.zig` is a pure leaf — the audit
  explicitly confirms it has _no `sim/` import_ (its collision lives in
  `core/capsule.zig`). `sim/` sits **above** `game/` and imports it downward
  (`sim/tick.zig` imports `game/player.zig` as `pawn`).
- Therefore **`game/match.zig` must not import `sim/health.zig`** (that would
  be an upward import and fail the layer check).

The resolution mirrors the existing `player.zig` (pure leaf) + `tick.zig`
(driver) split:

```mermaid
graph TD
    tick[sim/tick.zig - driver]:::accent0 --> sysmatch[sim/systems/match.zig - SimState wiring]:::accent1
    damage[sim/systems/damage.zig - kill chokepoint]:::accent1 --> gamematch[game/match.zig - pure types and fns]:::accent2
    sysmatch --> gamematch
    sysmatch --> health[sim/health.zig - DamageOutcome, slot ids]:::accent1
    tick --> health
```

- **`game/match.zig`** — pure. Value types + functions over **primitives and
  its own value types only**. It is keyed by _health-slot index_ (a `u32`), so
  it never needs the `id → slot` mapping that lives in `sim/health.zig`. This
  keeps it a rank-2 leaf, unit-testable with zero sim setup, exactly like
  `player.zig`.
- **`sim/systems/match.zig`** _(optional, recommended)_ — the thin
  `SimState`-aware driver: reads liveness / tick / config from `SimState`,
  translates wire ids to slots via `vitals.healthIndexForId`, and calls into
  `game/match.zig`. Mirrors `damage.zig` / `respawn.zig`. If the wiring stays
  under ~20 lines it may instead live inline in `tick.zig`; prefer the system
  file once it grows a second responsibility (round reset + victory check).

This is rule 10 (shrink scope) at module granularity and rule 20 (hot-loop /
leaf extraction): the pure leaf does the computation; the parent keeps the
state.

---

## 4. New module — `game/match.zig` (pure leaf)

Sketch of the public surface. Fields first, then types, then methods (rule 9);
in-place init (rule 13); ≥2 assertions/fn (rule 3); ≤70 lines/fn (rule 5);
units-last names (rule 9); explicitly-sized types (rule 15).

```zig
//! Frag-limit deathmatch match state — Milestone 1.
//!
//! A pure leaf (rank 2): no `sim/` import. Keyed by health-slot index
//! so the `id -> slot` mapping stays in `sim/health.zig`. The sim
//! driver (`sim/systems/match.zig`) owns the `SimState` wiring and
//! feeds kill events in; this module only counts, compares, and
//! transitions. Deterministic: every function is pure in its args.

const limits = @import("../limits.zig");

/// One score row per health slot (peers + host), matching
/// `vitals.HEALTH_TABLE_SIZE = MAX_NET_PLAYERS + 1`.
pub const FRAG_TABLE_SIZE: u32 = limits.MAX_NET_PLAYERS + 1;

pub const MatchPhase = enum(u8) {
    warmup = 0, // pre-match countdown; input live, scoring frozen
    live = 1,   // frags count; victory check armed
    over = 2,   // winner decided; scoreboard frozen, then round reset
};

/// Fixed-cap, fully inline. No allocation, ever (rule 2).
pub const MatchState = struct {
    // Fields first (rule 9), important things near the top.
    phase: MatchPhase,
    phase_started_tick: u32,
    frags: [FRAG_TABLE_SIZE]u16,
    deaths: [FRAG_TABLE_SIZE]u16,
    leader_slot: u32, // valid iff phase == .over
    frag_limit: u16,

    pub fn initInPlace(self: *MatchState, frag_limit: u16, now_tick: u32) void { ... }

    /// Record one kill. Called only on a `.killed` DamageOutcome, with
    /// slot indices already resolved by the caller. Suicide / world
    /// death uses `firer_slot == victim_slot` and scores -1 (or no-op);
    /// negative-space handled explicitly (rule 11).
    pub fn recordFrag(self: *MatchState, firer_slot: u32, victim_slot: u32) void { ... }

    /// Pure query: has anyone reached the limit? Returns the winning
    /// slot or null. Simpler return type would be `void`/`bool`, but
    /// the caller needs the slot for the scoreboard (rule 10 tradeoff).
    pub fn victorySlot(self: *const MatchState) ?u32 { ... }
};

/// Hot leaf, primitive args (rule 20): advance the phase clock by one
/// tick and return the next phase. Pure — the driver applies the
/// transition and runs any side effect (round reset) itself.
pub fn nextPhase(
    phase: MatchPhase,
    phase_started_tick: u32,
    now_tick: u32,
    victory_reached: bool,
    options: PhaseDurations,
) MatchPhase { ... }

pub const PhaseDurations = struct { // named args (rule 9): two u32s, easy to swap
    warmup_ticks: u32,
    over_ticks: u32,
    time_limit_ticks: u32, // 0 = no time limit
};
```

Notes:

- **Why slot-indexed, not id-indexed:** the host is `HOST_INDEX =
MAX_NET_PLAYERS` in the health table while peers are `0..MAX_NET_PLAYERS`.
  The driver calls `vitals.healthIndexForId(firer_id)` once and passes the
  resolved slot, so the frag row always aligns with the health row. Keeps the
  id math out of the pure leaf.
- **Why `nextPhase` is a free function, not a method:** rule 20 — primitive
  args make the state machine trivially testable and let the driver own the
  side effect (round reset) rather than the leaf reaching into sim.
- **Buffer bleed (rule 21):** `frags`/`deaths` are fully sized and
  `@memset(..., 0)` on init and on round reset — no uninitialized rows.

---

## 5. `limits.zig` additions

All caps in one place (rule 4). Proposed entries, units-last (rule 9),
explicitly typed (rule 15):

```zig
pub const MATCH_FRAG_LIMIT_DEFAULT: u16 = 30;        // frags to win
pub const MATCH_WARMUP_TICKS: u32      = SIM_HZ * 5;  // 5 s pre-match
pub const MATCH_OVER_TICKS: u32        = SIM_HZ * 8;  // 8 s scoreboard hold
pub const MATCH_TIME_LIMIT_TICKS: u32  = 0;           // 0 = disabled in v1
```

`MAX_NET_PLAYERS` (= 32) already bounds the frag table via `FRAG_TABLE_SIZE`;
no new player cap is needed. Each constant gets a positive-form comptime
assert in `limits.zig`'s assert block (rule 11), e.g.
`assert(MATCH_FRAG_LIMIT_DEFAULT > 0)`.

---

## 6. Wiring into the sim

### 6.1 Kill attribution — the single chokepoint

Both fire paths already call `damage.applyDamageFromCapsuleHit`:

- host fire: `sim/tick.zig` ~L752 — `applyDamageFromCapsuleHit(self,
snapshot.PLAYER_ID_HOST, &weapon_out)`
- peer/bot fire: `sim/systems/peer_input.zig:applyPeerHit` ~L242 —
  `applyDamageFromCapsuleHit(self, firer_id_u8, weapon_out)`

`applyDamageFromCapsuleHit` currently throws away the outcome
(`_ = vitals.applyDamage(...)`). Change it to capture the result and, on
`.killed`, record the frag — translating ids to slots right here, where both
`firer_id` and `target_id` are already in scope:

```zig
const outcome = vitals.applyDamage(&self.health, target_id, damage, tick_u32);
if (outcome == .killed) {
    const firer_slot = vitals.healthIndexForId(firer_id);
    const victim_slot = vitals.healthIndexForId(target_id);
    self.match.recordFrag(firer_slot, victim_slot); // game/match.zig
}
```

This is the whole point of the milestone living here: **one** edit covers
host, peer, and bot kills, because all three already converge on this
function (rule 8 — assert on the control plane, batch on the data plane; this
is the control-plane site).

### 6.2 Per-tick match driver — the hook point

`tickOnce` (`sim/tick.zig`) runs in this order today:

```
applyRespawns → host liveness/freeze → pawn.update → applyPeerInputs
→ weapons.update → applyDamageFromCapsuleHit → movement → pushAudioEvents
→ snapshot acquire/write/publish
```

Insert the match-phase advance **after `applyDamageFromCapsuleHit` (~L752) and
before the snapshot acquire (~L801)**, so the published snapshot reflects this
tick's match state:

```zig
const winner = self.match.victorySlot();
const next = match.nextPhase(
    self.match.phase,
    self.match.phase_started_tick,
    @intCast(self.tick_index & 0xFFFF_FFFF),
    winner != null,
    .{ .warmup_ticks = limits.MATCH_WARMUP_TICKS,
       .over_ticks = limits.MATCH_OVER_TICKS,
       .time_limit_ticks = limits.MATCH_TIME_LIMIT_TICKS }, // explicit opts (rule 19)
);
if (next != self.match.phase) applyMatchTransition(self, next, winner);
```

`applyMatchTransition` is a small `sim/systems/match.zig` helper: on entering
`.over` it stamps `leader_slot`; on leaving `.over` back to `.warmup`/`.live`
it runs the **round reset**.

### 6.3 Round reset

A round reset is `applyRespawns`'s machinery applied to _every_ slot
unconditionally, plus a frag-table clear:

- for each peer slot: `respawnPeerSlot` + `vitals.completeRespawn`
- host: `respawnHost` + `vitals.completeRespawn`
- `@memset(self.match.frags, 0)` and `@memset(self.match.deaths, 0)` (rule 21)

Those reset leaves already exist in `respawn.zig`; expose them (or a
`resetAllSlots(self)` wrapper) and call from `applyMatchTransition`. No new
collision/pose code.

### 6.4 Liveness gating during `.over`

During `.over`, freeze input the same way the existing **death freeze** does:
`tickOnce` already computes `host_cmd = hostCommandForLiveness(cmd,
host_alive)`. Extend that gate so the post-victory scoreboard also yields a
zeroed command. As landed, `tickOnce` computes a total switch over the phase:

```zig
const round_in_play = switch (self.match.phase) {
    .warmup, .live => true,
    .over => false,
};
const host_drives_input = host_alive and round_in_play;
const host_cmd = hostCommandForLiveness(cmd, host_drives_input);
```

**Resolved scope (warmup stays live).** An earlier draft of this section said
"a non-`.live` phase yields a zeroed command," which would also freeze the
warmup countdown. That contradicts the `MatchPhase.warmup` doc (§4: "input
live, scoring frozen") **and** the existing tick test `tickOnce: player input
drives players[0] motion`, which drives the host from tick 0 — i.e. during
warmup — and asserts the capsule moves. So only `.over` freezes the pawn;
warmup keeps input live and freezes only _scoring_ (the `.live` gate at the
kill chokepoint, §6.1). Stated positively: "alive **and** the round is in play
(warmup or live) ⇒ input drives the pawn" (rule 11).

This keeps replay/reconcile consistent because the _recorded_ command in the
input ring matches what drove the capsule — the same invariant the death
freeze protects. (Peers/bots are not frozen here; their scoring is still
frozen outside `.live` by the same §6.1 gate, so a bot firing during the
scoreboard cannot move the table.)

---

## 7. HUD scoreboard

> **Status: ✅ done.** Landed in `gfx/hud.zig` (seven-segment table
> `DIGIT_SEGMENTS: [10]u7` + comptime `DIGIT_TEMPLATE` rect layout,
> `appendScoreboard`/`appendScoreNumber`/`appendSevenSegDigit`/
> `appendScoreSeparator`, a `HUD_SCOREBOARD_CAPACITY = 45` reservation
> carved out of the 128 with `HUD_BAR_CAPACITY` shrunk 115→70) and
> plumbed through `engine/frame_loop.zig:runRenderPhase`
> (`scoreboardReadout` resolves your frags, your deaths, and the
> leader's frags off `SimState.match`; `match_phase` drives the
> non-textual phase pip). The always-on kills | deaths | leader readout
> coexists with the histogram, so the mutual-exclusion gate stays a
> `show_scoreboard` hook for the deferred full board (§9). A correction
> to the premise below: `gfx/hud.zig` does **not** ship any font — it draws
> only solid axis-aligned quads (histogram bars, crosshair, hit-marker, flash,
> death overlay), where each `HudInstance` is just a `rect` (x, y, w, h) plus a
> `color`, with **no texture, sampler, or UV** in the shader path. v1
> therefore renders the score as a **seven-segment ("alarm-clock") digit
> display**, not a font: each segment is one axis-aligned rect, i.e. exactly
> the `HudInstance` the renderer already draws. No new GPU resources, no new
> shader path, no asset. The match state is all-numeric anyway (`frags`,
> `deaths`, `leader_slot` are counts; `phase` is one enum), so digits cover
> the content; the `phase` is signalled non-textually (see below). A real
> bitmap/atlas font is deferred to the follow-up that actually needs words —
> kill feed, player names (§9). This step needs (a) a tiny comptime
> seven-segment table (`[10]u7` segment masks + a per-segment rect template),
> (b) a `gfx/hud.zig` append routine that lays out a number as segment quads,
> and (c) plumbing `SimState.match` (phase, `leader_slot`, `frags`) from
> `engine/frame_loop.zig:runRenderPhase` into `gfx_hud.update` — the same path
> that already feeds `dead`/`respawn_remaining`. It is render-only: no
> determinism or layer-DAG impact, which is why it was deferred to land after
> the deterministic core. The `HUD_INSTANCE_CAPACITY` budget reasoning below
> still holds.

`gfx/hud.zig` builds a fixed list of `HudInstance` quads (value type, inline
array, no per-frame allocation). There is a **hard ceiling worth respecting**:
`HUD_INSTANCE_CAPACITY = 128`, because `setVertexBytes:` caps at 4 KiB
(128 × 32 B) and overflowing it drops the entire HUD draw. The frame-time
histogram already claims up to 127 bars.

Why seven-segment over a bitmap font (rule 16 — say why): a 5×7 bitmap
rendered in this solid-quad-only model costs **~1 quad per lit pixel**
(~12–18 quads per digit), so a 40-glyph board is ~600 quads and blows the 128
ceiling six times over. Getting to 1 quad/glyph would require a texture atlas,
a sampler, and a new pipeline-state path — a new GPU subsystem, against the
grain of the quad-only HUD and out of scope here. Seven-segment is the
in-spirit fit: it reuses the exact primitive the HUD already emits.

Design implications:

- The scoreboard is **seven-segment digit quads**. Each digit is capped at 7
  segments (rule 4 — budget the worst case, not the average ~5 lit). A digit
  cell lays out as 3 horizontal rects (top/middle/bottom) and 4 vertical rects
  (the two left and two right strokes); the comptime `[10]u7` table selects
  which of the 7 are lit per digit `0`–`9`. Optional `:` / `-` separators are
  one extra rect each.
- A small **always-on** element — your kills, your deaths, and the leader's
  frags — is 3 numbers × up to 2 digits (frag limit is 30) × 7 segments =
  **42 quads** worst case, plus two separators and a phase pip (**45** total,
  `HUD_SCOREBOARD_CAPACITY`). It stays up every frame and coexists with the
  histogram comfortably (the bar history shrank 115→70 to make room).
- A full **"top N + you" board** of 4 rows × (2-digit slot id + 2-digit score
  = 4 digits) × 7 = **112 quads** fits under 128 _only_ when the histogram is
  off. So gate the histogram and the full board as **mutually exclusive**
  (board shown during `.over`, or while a `Tab`-style key is held), or shrink
  the histogram bar budget while the board is up. Carve an explicit
  `HUD_SCOREBOARD_CAPACITY` out of the 128 and assert the running instance
  count stays `<= HUD_INSTANCE_CAPACITY` at append (the producer already
  asserts at append — extend the budget reasoning in the header comment,
  rule 16).
- **Phase is signalled without glyphs** (seven-segment is digits only): reuse
  the existing death-overlay dim for `.over`, and/or tint the crosshair during
  `.warmup`, or draw a small colored phase pip. No letters required for v1.

Back-of-envelope (rule 7): the always-on kills | deaths | leader readout is
~45 quads × 32 B ≈ 1.4 KiB; the full board worst case is 112 quads × 32 B =
3584 B, under the 4 KiB ceiling on its own. The binding constraint is purely
_coexistence_ with the histogram — hence the mutual-exclusion gate above.

---

## 8. Determinism & networking

- **Deterministic.** `game/match.zig` is pure in its args; `recordFrag` fires
  only on the deterministic `.killed` outcome the sim already produces. The
  phase clock keys off `tick_index`. Two replays of the same input stream
  produce identical match state (rule 11). Add a replay-determinism assertion
  alongside the existing snapshot determinism gate.
- **Offline-first by design.** v1 scores on the **authoritative** side (the
  host) and renders the board locally. Remote clients do **not** see live
  frag counts in v1, because that requires serializing the frag table into the
  snapshot — a wire-format change (`net/`, `core/snapshot.zig`,
  quantisation). That is a deliberate follow-up (§9), kept out so this
  milestone stays inside the `game`/`sim` layers and off the wire contract.

---

## 9. Follow-ups (separate milestones)

1. **Networked scoreboard.** Put the frag/death table (or a compact delta) in
   `WorldSnapshot`; extend delta encode/decode + quantisation; render the
   board on clients. Wire-format change — its own milestone.
2. **Weapon roster.** Add `Player.equipped_weapon_id` (pinned-struct change),
   a comptime weapon-data table, ammo, switching. `weapons.zig` already
   anticipates the table keying off this field.
3. **Second map + map interface.** Replace the 11 direct
   `@import("box_map.zig")` constant refs with a map handle; `ARENA_HALF` is
   currently baked into AI patrol bounds and audio attenuation, so this is a
   refactor, not an addition.
4. **Kill feed, time-limit win-by-frags tiebreak, team modes.**

---

## 10. Done-when (gates for this milestone)

> The milestone is **done** when:
>
> 1. `zig build run -- --bots 8` plays a full match: frags accrue on kills,
>    the match ends at `MATCH_FRAG_LIMIT_DEFAULT`, a winner is declared, the
>    scoreboard shows, and the round resets to warmup and replays — with **zero
>    allocations after init** (the sentinel allocator stays silent).
> 2. A bot or the host reaching the frag limit ends the match identically
>    (the kill chokepoint is shared).
> 3. `zig build test` is green, including new inline tests in `game/match.zig`
>    (warmup→live→over→reset transitions; frag-limit edge at limit-1 / limit;
>    suicide/self-hit negative space; table size pin) and a replay-determinism
>    test for match state.
> 4. `zig build check-layers` passes — `game/match.zig` has **no `sim/`
>    import** (proves the layering in §3).
> 5. `zig build perf-gate -Doptimize=ReleaseFast` shows no regression: the
>    per-tick match advance is O(1) bookkeeping and must not move the sim row.
> 6. HUD instance count stays `<= HUD_INSTANCE_CAPACITY` in every frame
>    (asserted at append).

---

## 11. Suggested task order

1. ✅ `game/match.zig` pure module + inline tests (no sim deps — fast to land).
2. ✅ `limits.zig` caps + comptime asserts.
3. ✅ Add `match: MatchState` to `SimState`; init in `simInitInPlace`.
4. ✅ Capture the `DamageOutcome` in `applyDamageFromCapsuleHit`; call
   `recordFrag` on `.killed`, gated to `.live` (covers host + peer + bot in
   one edit).
5. ✅ `sim/systems/match.zig` driver (the "referee"): `applyTransition` +
   `roundReset` (delegates to `respawn.respawnAllSlots`); hook `advance` into
   `tickOnce` after damage, before snapshot.
6. ✅ Extend the liveness gate to freeze the host pawn during `.over` (warmup
   stays live — only scoring is frozen there; see §6.4).
7. ✅ HUD scoreboard quads + histogram/scoreboard coexistence budget.
   Seven-segment digit display, no font/texture needed (see §7): comptime
   `[10]u7` segment table + a number-layout append routine, then plumbed
   `SimState.match` through `runRenderPhase` into `gfx_hud.update`.
8. ✅ Determinism test (referee-level, `sim/systems/match.zig`) + `PROGRESS.md`
   entry with verdict numbers.
