# AI Module Audit — frag

The per-module findings for the **rank 4 AI subsystem** (`src/ai/`), split out
of [`../../docs/MODULE_AUDIT.md`](../../docs/MODULE_AUDIT.md) so the findings
live next to the code they describe.

This is part of the rank 4 slice of the whole-tree audit. The methodology,
lenses, investigation commands, and progress tracker stay in the parent
[`MODULE_AUDIT.md`](../../docs/MODULE_AUDIT.md); only the filled-in `ai/`
findings live here (the sibling `net/` findings are in
[`../net/net.md`](../net/net.md)). Cleanup is graded against the 24 rules in
[`../../CLAUDE.md`](../../CLAUDE.md); when a finding cites a rule, use its number
(e.g. "rule 5: 70-line function limit").

Rank 4 = the `net/` + `ai/` layer in `build.zig` — the consumers that import
`sim` _downward_ but sit below `engine`/`bench`. The single module below is
**CLEANED\*** (in-file findings + shim deletion executed; the file split and
dependent rename deferred).

> **Cleanup executed.** The in-file `ai/bot.zig` findings shipped and were
> validated (`zig build test` + `-Doptimize=ReleaseFast` green, `bot-soak`
> compiles): the `//!` header and section banners were rewritten to present
> tense (Pass/Phase scaffolding stripped, PLAN pointers kept); the
> `chaseAndShoot` fire-gate decision + its rationale were lifted into a
> primitive-arg `fireGate` leaf (rule 5/20); `wrapToPi`'s two unbounded
> `while` loops became an O(1) round-to-nearest reduction (rule 4); leaf
> assertions were added to `patrol`, `botFirstFireOffset`, `nextAxis`, and
> `lowPass` (rule 3); and the 11 grep-verified internal-only `pub const`
> tunables were demoted to private (rule 10). Separately, the
> `bench/bot_driver.zig` re-export shim was **deleted** and its two soak-harness
> importers repointed at `ai/bot.zig` (cross-cutting §6 item).
>
> **Deferred (recommended-not-required).** The rule-24 `BotDriver`/`Bot` file
> split into `ai/bot_driver.zig` + sibling `*_test.zig` files, and the
> rule-9 `bot*` → bare-verb rename it unblocks (`botUpdate` → `update`, etc.),
> are left for a dedicated commit: production is ~995 lines (under the ~1000
> rule-24 threshold), and the split fans out into the rank-5
> `engine`/`diagnostics`/soak consumers, so per §2 it belongs in its own
> focused change rather than bundled with the in-file cleanup. The per-finding
> checkboxes below are retained as the original record.

> **Since the audit.** The gameplay AI (`Bot`, `BotContext`, `botUpdate`,
> patrol and the fire throttle) has left `bot.zig`, so the deferred split and
> rename below no longer apply. `bot.zig` keeps the random-input `BotDriver`,
> the shared `aimAt` and spawn picking, including the spots each team starts
> from. The entry below is the original record.
> The layer now also holds:
>
> - `drafts.zig`: turns a seed into a map worth playing. It explores each
>   generated layout and takes the first one without a fault.
> - `routes.zig`: explores a map with the real movement code, then plans and
>   walks routes over the result. A walker heads straight for the
>   furthest step it can reach over floor the explorer walked, instead of
>   zigzagging from cell to cell.
> - `tactics.zig`: one bot's mind. The offline game and the map scoring share
>   it, so maps are scored by the bots people meet. With half a magazine or
>   less and nobody in view, it reloads.
> - `squad.zig`: the bots as a group, offline or on a server, with limited
>   shooters per person. Bots share sightings only with their own side, and
>   sides come from `sim/teams.zig`. Each side throws a grenade about every
>   five seconds, at someone 8 to 14 m away. It feeds `sim/tick.zig` through
>   `lookup`.
> - `plays.zig`: the team plays: regroup, push, pincer, hold and hunt. A push
>   or a pincer gathers first, then everyone goes at once: when all are in
>   place, after 7 s, or as soon as one of them is in trouble. Whoever dies
>   during a strike waits at home for the next play.
> - `director.zig`: keeps one play going, from a copy of the match, and moves
>   the map. It only aims plays at enemies a bot has seen, and never gathers
>   on the enemy's spawn. It touches nothing the game owns.
> - `drill.zig`: a fixed path the bots walk instead of fighting (`--drill`),
>   to check that they follow the director's orders.
> - `dispatch.zig`: runs the director on its own thread. Twice a second it
>   carries out the last orders and hands over a new copy of the match.
> - `adviser.zig`: asks a local language model for the next play on a third
>   thread, every 15 s or 6 s after a run of deaths. The model may think for
>   256 tokens. The director only sees finished, checked answers. Anything
>   that picks one play from the list could take its place, such as a small
>   decision model.

---

## `ai/bot.zig` (1543 lines, rank 4)

- **Does:** Two surfaces under one roof (per the `//!` header): (1) `BotDriver` — a deterministic synthetic _input_ generator that random-walks `FrameCommand` space, bit-deterministic in `(seed, slot, tick)`, used by the soak harness to stress the sim+net surface (it is explicitly _not_ an AI); and (2) the gameplay AI `Bot` — perception (BVH eye-ray LOS), rate-limited aim snap, arena patrol, and a throttled fire gate, emitting one `FrameCommand` per tick. A third piece, `BotContext` + `botContextLookup`, adapts the AI to `sim/tick.zig`'s `PeerInputLookupFn` so `--offline --bots N` rides the same per-peer apply path the net server uses.
- **Interface:** Types `BotDriver` (L147), `Bot` (L387, ~80 B inline on `Engine`), `BotContext` (L642). Driver fns: `botDriverInitInPlace` (L163, `void`, ~36), `next` (L199, `→FrameCommand`, ~56). AI fns: `botInitInPlace` (L437, `void`), `botSpawnPose` (L486, `→struct{xy,yaw}`, 67), `botUpdate` (L555, `→FrameCommand`, ~46), `botContextLookup` (L682, `→?FrameCommand`, ~47). Private leaves: `botFirstFireOffset`, `throttleFire`, `checkLineOfSight`, `chaseAndShoot` (**L766, 87 lines incl. signature+comments — over the rule-5 ceiling**), `patrol` (L853, ~65), `pickPatrolTarget`, `computeAimDeltas` (`→struct{dx,dy}`), `wrapToPi`, `nextAxis`, `lowPass`. ~22 `pub const` tunables (L96–L350). Returns are mostly clean (`void`/`FrameCommand`); the two anonymous-struct returns (`botSpawnPose`, `computeAimDeltas`) and the `?FrameCommand` on `botContextLookup` are higher-dimensional than rule 10's ideal but each genuinely needs its shape (two values / the lookup-contract optional).
- **Used by:** `engine.zig` (imported as `ai_bot`) owns `bots: [MAX_BOTS]Bot` + `bot_context: BotContext`, registers `botContextLookup` as sim's lookup fn (L1097), and calls `botInitInPlace`/`botSpawnPose`/`MAX_BOTS`/`Bot`/`BotContext`; `engine/diagnostics.zig` (also `ai_bot`) reads six tunables for its bot-config print (`SIGHT_RANGE_M`, `FIRE_ANGLE_THRESHOLD_RAD`, `MAX_AIM_DELTA_POINTS_PER_TICK`, `BOT_FIRE_INTERVAL_TICKS`, `BOT_SIGHT_ACQUIRE_TICKS`, `BOT_SPAWN_MIN_DISTANCE_M`). The `BotDriver` surface (`BotDriver`/`botDriverInitInPlace`/`next`) is consumed **only** by the soak harness (`bench/soak_peer.zig`, `bot_soak.zig`) via the `bench/bot_driver.zig` re-export shim. `botUpdate` has **no cross-module production caller** — its only production caller is `botContextLookup` in this same file (rest is tests); pub is justified as the per-tick unit-test seam but it is a rule-10 demotion candidate. Grep-verified leaky surface: 11 of ~22 `pub const`s have **zero** external consumers — the 5 driver tunables (`FIRE_PERIOD_TICKS`, `FIRE_HOLD_TICKS`, `MAX_MOUSE_DELTA_POINTS`, `MOUSE_DELTA_LP_ALPHA`, `MOVE_CHANGE_PERIOD_TICKS`; the shim re-exports them but the harness never reads them) plus 6 AI tunables (`PATROL_ARRIVE_RADIUS_M`, `PATROL_MARGIN_M`, `APPROACH_DISTANCE_M`, `PATROL_AIM_RATE_FRACTION`, `BOT_SPAWN_MARGIN_M`, `BOT_SPAWN_MAX_ATTEMPTS`).
- **Cleanup:**
  - [ ] (rule 24, L) **Deferred to a dedicated commit (see the Cleanup-executed note above).** Split along the **BotDriver/Bot seam**, not just by test extraction. Production is ~995 lines (inline `test`/test-helper blocks begin at L1002, ~542 test lines) — borderline-under the ~1000 bar by line count, but the file holds two conceptually distinct surfaces. Extract `ai/bot_driver.zig` (the deterministic input-gen: `BotDriver`, `botDriverInitInPlace`, `next`, `nextAxis`, `lowPass`, and the `FIRE_*`/`MOUSE_*`/`MOVE_*` consts at L96–L131) and leave the gameplay AI (`Bot`, `BotContext`, `botUpdate`, perception/aim/patrol leaves) in `ai/bot.zig` importing it. The seam is clean — `Bot` only touches the driver via `driver.rng` (RNG reuse) and `botDriverInitInPlace`. This _also_ lets the soak harness import `ai/bot_driver.zig` directly and deletes the bench shim (below). Pair each new module with a sibling `*_test.zig` wired via `test { _ = @import("..._test.zig"); }` so the ~542 test lines stop fronting the production logic.
  - [x] (rule 1/10, S) Delete the `bench/bot_driver.zig` 32-line re-export shim (cross-cutting §6 item). It forwards `BotDriver`/`botDriverInitInPlace`/`next` (+ 5 consts the harness never reads) to `ai/bot.zig`; its only importers are `bench/soak_peer.zig` (L85, plus the `driver: bot_driver.BotDriver` field at L159 and `next` calls at L728/L738), `bot_soak.zig` (L81/L403/L449), and the `_ = @import("bench/bot_driver.zig")` test-aggregator line in `main.zig` (L385). Repoint the two harness imports at the canonical module and drop the `main.zig` line (the shim carries no tests of its own — they live in `ai/bot.zig`, already pulled in at `main.zig:377`). The shim's stated rationale — keep the Pass 7.6 move out of harness `git blame` — has expired now that the move has long landed; per the §5 deletion policy a pure re-export with a live direct target is a delete, not an annotate.
  - [x] (rule 5, M) `chaseAndShoot` (L766) is 87 lines including signature and internal comments — over the hard 70-line ceiling (the doc-comment's "38 lines" counts code only). The ~22-line fire-gate rationale block (L805–L826) is the bulk; lift the gate decision into a primitive-arg leaf (`fireGate(yaw_err, pitch_err) bool`, rule 20) and move the prose with it so the parent drops back under 70.
  - [ ] (rule 9, S) **Deferred (unblocked by the rule-24 split above).** The `bot`-prefixed free functions (`botUpdate`, `botInitInPlace`, `botSpawnPose`, `botContextLookup`) stutter against the module namespace — `ai_bot.botUpdate` reads "bot bot update," where telemetry siblings use bare `pushSampleNs`/`drainAndReport`. Drop the prefix to `update`/`initInPlace`/`spawnPose`/`contextLookup`. The blocker today is that `botInitInPlace` and `botDriverInitInPlace` would both collapse to `initInPlace` — which the rule-24 split resolves cleanly (`bot.initInPlace` vs `bot_driver.initInPlace`). Engine importing as `ai_bot` rather than the bare singular `bot` is a minor drift from the singular-module/plural-instance convention but is _not_ a banned `_mod` form, so it is defensible as a directory-qualified noun.
  - [x] (rule 10, S) **Executed; `botUpdate` kept pub as the documented per-tick AI seam.** Demote the 11 grep-verified internal-only `pub const`s to private (5 driver tunables L96–L131, 6 AI tunables among L270–L350); keep the six diagnostics-consumed ones public. Consider demoting `botUpdate` to private as well (no cross-module production caller — only `botContextLookup` here + tests), or keep it pub as the documented per-tick AI seam the unit tests drive directly.
  - [x] (rule 3, S) Assertion gaps against the header's own "two-plus per function" promise: `patrol` (L853, ~65 lines) carries **0** assertions — add a finite-pose precondition and post-assert the returned axes are in `[-1, +1]`; `botFirstFireOffset` (L464) has 0; the `nextAxis`/`lowPass`/`wrapToPi` leaves have 0 (the `else => unreachable` in `nextAxis` is a negative-space assert, but `lowPass`/`wrapToPi` have none).
  - [x] (rule 4, S) `wrapToPi` (L966) normalises with two **uncapped** `while` loops (L968–L969) — rule 4 wants a hard bound on every loop. For a large-magnitude (but finite) input this iterates unboundedly; replace with an `@mod`/`@rem`-based reduction or assert `std.math.isFinite(a)` and bound the iteration count. The spawn loop (L517) and `MAX_BOTS` cap are correctly bounded by contrast.
  - [x] (rule 16, M) Doc drift — same class the telemetry/`frame_stats` Phase scaffolding fix targeted. The `//!` header opens "Phase 7 Pass 7.6" and the file is threaded with dead pass tags (`Pass 8.9`, `Pass 7.3`, `Pass 7.4`, `Pass 7.7`, L6–L46, L820–L824) plus `PLAN.md §4`/`PLAN §7 Phase 7` pointers (L41–L44, L548). Rewrite to present tense and strip the `Pass N.M`/`PLAN §N` scaffolding, keeping the real _why_ the comments already carry.
  - Clean elsewhere: zero allocation after init — the `Bot` array is inline on `Engine` and all RNG state is inline (rule 2); explicit `u32` ticks / `u64` seeds throughout with **no `usize`** on the production path, and the `tick: u64 → @intCast(u32)` in `botContextLookup` is guarded by a `tick <= maxInt(u32)` precondition (rule 15); `MAX_BOTS = MAX_NET_PLAYERS` and `BOT_SPAWN_MAX_ATTEMPTS` are real `limits.zig`-anchored caps (rule 4); the comptime block at L100–L350 positively asserts every tunable's invariants (rule 11); the `(seed, slot)`-keyed determinism and decoupled spawn/patrol RNG streams (L508–L513) are documented with their _why_ (rule 16); and the hot leaves (`checkLineOfSight`, `computeAimDeltas`, `throttleFire`) already take primitives over `*Bot` per rule 20.
- **Status:** CLEANED\* (in-file findings + shim deletion done; rule-24 split and rule-9 rename deferred — see the executed note above)
