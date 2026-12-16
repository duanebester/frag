# ECS Module Audit — frag

The per-module findings for the **rank 1 ECS subsystem** (`src/ecs/`), split out
of [`../../docs/MODULE_AUDIT.md`](../../docs/MODULE_AUDIT.md) so the findings live
next to the code they describe.

This is part of the rank 1 slice of the whole-tree audit. The methodology,
lenses, investigation commands, and progress tracker stay in the parent
[`MODULE_AUDIT.md`](../../docs/MODULE_AUDIT.md); only the filled-in ECS findings
live here. Cleanup is graded against the 24 rules in
[`../../CLAUDE.md`](../../CLAUDE.md); when a finding cites a rule, use its number
(e.g. "rule 5: 70-line function limit").

Rank 1 = the layer directly above the rank 0 core kernel in `build.zig`. Every
module below is **CLEANED** (audited, with actions done or deliberately triaged).

---

## `ecs/archetype.zig` (1025 lines, rank 1)

- **Does:** Archetype ECS with SoA-per-archetype, chunked storage. Each unique
  component-mask owns a set of fixed-size chunks drawn from one global chunk
  pool; entities are handed out from a deterministic free-list and accessed by
  generation-checked handle. Iteration is deterministic (chunk-ascending,
  slot-ascending) for replay parity.
- **Interface:** Types — `Entity` (`packed struct(u32)`, `index:u24`/`generation:u8`,
  `none`, `isNone()`), `ComponentId = u8`, `ComponentMask = u32` (comptime-pinned
  `MAX_COMPONENT_TYPES <= @bitSizeOf(mask)`), `ComponentDescriptor`,
  `EntityRecord`, `Chunk` (`align(64)` storage, comptime `@alignOf >= 64`),
  `ChunkLayout`, `Archetype`, `World` (multi-MiB inline pool), `ChunkView`,
  consts `FREE_LIST_END`/`CHUNK_FREE`. Pub fns: `worldInitInPlace` (L237,
  `noinline`, ~52), `registerComponent`/`registerComponentT`/`componentDescriptor`,
  `createArchetype` (L345, ~45), `createEntity` (L416, ~54), `destroyEntity`
  (L521, →`bool`), `isAlive`/`entityArchetype`, `componentPtr` (→`*T`),
  `componentBytes` (→`[]u8`), `componentArrayT` (→`[*]T`), `forEachChunk`
  (callback last, rule 9 OK), `chunkCount`/`archetypeEntityCount`, `maskOf`.
  Return shapes are simple per rule 10 (`void`/`bool`/`*T`). No pub fn exceeds
  the rule-5 70-line cap.
- **Used by:** `engine.zig` (L50), `sim/tick.zig` (L63), `sim/replay.zig` (L57),
  `sim/components.zig` (L45, `maskOf`), `sim/systems/movement.zig` (L17,
  `componentArrayT`), `bench/soak_peer.zig` (L65); `componentPtr` is reached from
  `sim/components.zig`, `sim/replay.zig`, `sim/tick_test.zig`. `main.zig` only
  test-references it.
- **Cleanup:**
  - [x] (rule 10, S) `componentBytes` (L660) is `pub` but has no external caller
        — only `componentPtr` and inline tests use it, and its own doc calls it
        "the (currently-unused) untyped path." **Done:** grep-confirmed no
        external user; demoted to non-`pub` and reworded its doc.
  - [x] (rule 9, S) `world_chunk_entity_count` (L786) is snake_case, breaking the
        file's camelCase fn convention (`acquireFreeChunk`, `buildChunkView`, …);
        it is also a one-line wrapper over `self.chunks[ci].entity_count` — a
        borderline shim (rule 10) that could be inlined at its sole caller
        `archetypeEntityCount`. **Done:** inlined at the sole caller and deleted.
  - [x] (rule 16, S) `maskOf` (L791) doc says "comptime list of `ComponentId`
        values," but the signature takes a runtime `[]const ComponentId` and the
        production callers in `sim/components.zig` (L126/L132) pass runtime ids.
        **Done:** reworded the doc to "runtime slice."
  - [x] (rule 3, S) Thin getters fall below the 2-assert minimum:
        `entityArchetype` (1), `chunkCount` (1), `world_chunk_entity_count` (0),
        `roundUpPow2` (0 — relies on a call-site pow2 assert). The hot mutators
        (`createEntity`, `destroyEntity`, `swapRemoveFromChunk`,
        `acquireSlotInArchetype`) are well-asserted; gap is confined to the leaf
        accessors. **Done:** added paired bounds to `entityArchetype` and
        `chunkCount`; gave `roundUpPow2` precondition (nonzero pow2 alignment)
        and postcondition (`result >= value`, `a`-aligned) asserts — note the
        result is a multiple of the alignment, not itself a power of two, so the
        audit's "power-of-two result" hint was corrected to the true invariant.
  - (Note OK: rule 24) 814 production lines — under the ~1000 split threshold;
    no split needed.
  - (Note OK) Every loop/buffer is capped from `limits.zig` (`MAX_ENTITIES`,
    `MAX_CHUNKS_TOTAL`, `ENTITIES_PER_CHUNK`, `MAX_ARCHETYPES`,
    `MAX_COMPONENT_TYPES`, `CHUNK_STORAGE_BYTES`); `acquireFreeChunk` fails fast
    with `@panic` at the cap (rule 4). Explicit widths throughout
    (`u8`/`u16`/`u24`/`u32`, no `usize`) (rule 15). `worldInitInPlace` is
    out-pointer + `noinline` (rule 13/14). Buffer bleed handled: `zeroEntitySlot`
    on create, free-pool non-init documented as safe because hot loops read only
    `0..entity_count` (rule 21).
- **Status:** CLEANED
