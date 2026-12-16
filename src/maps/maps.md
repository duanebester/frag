# Maps Module Audit — frag

The per-module findings for the **rank 2 maps subsystem** (`src/maps/`), split
out of [`../../docs/MODULE_AUDIT.md`](../../docs/MODULE_AUDIT.md) so the findings
live next to the code they describe.

This is part of the rank 2 slice of the whole-tree audit. The methodology,
lenses, investigation commands, and progress tracker stay in the parent
[`MODULE_AUDIT.md`](../../docs/MODULE_AUDIT.md); only the filled-in maps findings
live here. Cleanup is graded against the 24 rules in
[`../../CLAUDE.md`](../../CLAUDE.md); when a finding cites a rule, use its number
(e.g. "rule 5: 70-line function limit").

Rank 2 = the `maps/`, `game/`, and `platform/` layer in `build.zig`. Every
module below is **CLEANED** (audited, with actions done or deliberately triaged).

---

## `maps/box_map.zig` (206 lines, rank 2)

- **Does:** Comptime-bakes the v1 64×64×8 m enclosed box arena (six axis-aligned brushes, two opposing spawns, fixed sun direction) entirely into `.rodata` via `geom.bake`, so map "loading" costs zero runtime bytes/allocation.
- **Interface:** consts `ARENA_HALF`, `ARENA_HEIGHT`, `WALL_THICK` (f32 geometry) and `map` (the baked result: `map.vertices`, `map.indices`, `map.spawns`, `map.sun_dir`). No `pub fn` — a data module. `ARENA_HALF` is heavily used (18 external refs); `ARENA_HEIGHT`/`WALL_THICK` have 0 external refs.
- **Used by:** Imported as `box_map` by `engine.zig`, `engine/frame_loop.zig`, `engine/diagnostics.zig`, `sim/{tick,weapons,peer_players}.zig`, `net/reconcile.zig`, `core/capsule.zig`, `ai/bot.zig`, `bench/soak_peer.zig`, `bot_soak.zig`, `game/player.zig` (tests). Production refs are almost entirely `map.*` and `ARENA_HALF`.
- **Cleanup:**
  - [x] (rule 16/24, S) LOC drift in the audit doc — `wc -l` reports 206, the tracker said 210; corrected in §7/§8.
  - [ ] (rule 10/16, S) Unrealized public surface — `ARENA_HEIGHT`/`WALL_THICK` are `pub` but grep confirms 0 external consumers; the header's Phase-7 spawn/camera promise is doc drift. Used internally by the bake, so not deletable — demote to private or fix the comment.
  - [ ] (rule 15, S) Type width in tests/asserts — index checks/count expectations use `usize`/`@as(usize, …)`; explicit `u32` reads more predictably for a wire/determinism mesh blob (test-local, minor).
  - Production side otherwise clean: three comptime sanity asserts pin vertex/index/spawn counts, fully static `.rodata` (rule 2), brush-thickness back-of-envelope present (rule 7).
- **Status:** CLEANED
