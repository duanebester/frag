# Game Module Audit — frag

The per-module findings for the **rank 2 game subsystem** (`src/game/`), split
out of [`../../docs/MODULE_AUDIT.md`](../../docs/MODULE_AUDIT.md) so the findings
live next to the code they describe.

This is part of the rank 2 slice of the whole-tree audit. The methodology,
lenses, investigation commands, and progress tracker stay in the parent
[`MODULE_AUDIT.md`](../../docs/MODULE_AUDIT.md); only the filled-in game findings
live here. Cleanup is graded against the 24 rules in
[`../../CLAUDE.md`](../../CLAUDE.md); when a finding cites a rule, use its number
(e.g. "rule 5: 70-line function limit").

Rank 2 = the `maps/`, `game/`, and `platform/` layer in `build.zig`. Every
module below is **CLEANED** (audited, with actions done or deliberately triaged).

---

## `game/input_state.zig` (551 lines, rank 2)

- **Does:** Bridges the discrete AppKit `input.Event` stream into the sim's two consumption shapes: `InputState` (live held-key flags + accumulated mouse delta, mutated by `applyEvent`) and `FrameCommand` (a per-frame value snapshot from `takeFrame`, mouse delta moved out/zeroed). `FrameCommand` is the pinned 32-byte Phase 8 wire payload.
- **Interface:** `InputState` (held bits + mouse delta + `quit_requested`); `FrameCommand` (`extern struct`, 32 B, offsets pinned by comptime asserts incl. `view_tick`@24); `zero_command`; fns `initInPlace`, `applyEvent`, `takeFrame`. Private helpers `applyKeyDown`/`applyKeyUp`/`oneIfHeld`/`signedHeld` + key-code consts. Clean returns (`void`/`FrameCommand`); all functions well under 70 lines; dispatch pushed up, leaves pure (rule 6).
- **Used by:** Imported as `commands` by `engine.zig` and `engine/frame_loop.zig` (`takeFrame`, `applyEvent`, `drainInputRingIntoState`); as `input_state` by `sim/{tick,weapons,peer_players,input_history,replay}.zig`, `net/{input_packet,reconcile,server,input_ring,client}.zig`, `ai/bot.zig`, `game/player.zig`. `zero_command` (154 refs), `FrameCommand` (61). No dead public symbols.
- **Cleanup:**
  - [ ] (rule 3, M) Assertion gaps — `initInPlace`, `applyEvent`, `applyKeyDown`, `applyKeyUp` each have 0 assertions (only `takeFrame` clears the bar with 5). Assert event/key-code domain in `applyEvent`/`applyKeyDown`; post-assert the zeroed invariant in `initInPlace`.
  - [ ] (rule 16, S) Doc drift on `fire`/`held_mouse_left` — comments call them "reserved for Pass 7.2," but both are live (`takeFrame` sets `fire = oneIfHeld(held_mouse_left)`; `sim/weapons.zig` consumes `cmd.fire`). Drop the "reserved" framing.
  - [ ] (rule 16, S) Header still reads "Phase 7 Pass 7.1" while the body grew Pass 8.7.7 (`view_tick`) wire semantics.
  - Buffer-bleed handling correct (rule 21): `_pad1` explicit/zeroed, comptime asserts pin size 32/align 4/`view_tick`@24/`_pad1`@28. `view_tick: u32` is the right wire choice (rule 15). Otherwise clean.
- **Status:** CLEANED

## `game/player.zig` (692 lines, rank 2)

- **Does:** Kinematic first-person player capsule controller — integrates yaw/pitch from mouse delta, builds WASD walk velocity relative to yaw, applies gravity/jump, and resolves motion via `capsule.moveAndSlide` against the static BVH. `capsule.snapToGround` keeps a walker's feet on a ramp on the way down. A jump press waits 94 ms for the ground, and works for 94 ms after a ledge with the speed an on-time jump would have left, so it never reaches farther. A hard landing dips `eyePosition`, which the camera and the shots share (`landingDip`). `update` is a pure function of `(Player, FrameCommand, dt, bvh)` so two clients on the same input stream produce bit-identical state.
- **Interface:** `Player` (`extern struct`, 64 B, layout pinned by comptime asserts); figure re-exports (`PLAYER_HEIGHT`, `PLAYER_RADIUS`, `HEAD_RADIUS_M`, `HEAD_HEIGHT_M`, `BODY_RADIUS_M`, `BODY_HEIGHT_M`, `BODY_CENTER_Z_OFFSET_M`, `HEAD_CENTER_Z_OFFSET_M`); tunables (`EYE_HEIGHT_FROM_CENTER`, `WALK_SPEED_M_S`, `GROUND_ACCEL_M_S2`, `AIR_ACCEL_M_S2`, `JUMP_SPEED_M_S`, `GRAVITY_M_S2`, `MAX_PITCH_RAD`, `MOUSE_SENSITIVITY_RAD_PER_POINT`); fns `initInPlace`, `update`, `eyePosition`, `bodyCenterPosition`, `lookDirection`, `integrateLook`, `lookDirectionFromAngles`. Returns clean (`void`/`Vec3`). Confirmed: no `sim/` import (capsule lives in `core/capsule.zig`).
- **Used by:** Imported as `pawn` by `sim/tick.zig`, `sim/weapons.zig`, `sim/peer_players.zig`, `sim/player_history.zig`, `sim/input_history.zig`, `sim/systems/{respawn,snapshot_write,peer_input,lagcomp}.zig`, `net/{reconcile,client}.zig`, `ai/bot.zig`, `gfx/camera.zig`, `engine/frame_loop.zig`; `engine/diagnostics.zig` reads `PLAYER_HEIGHT`/`PLAYER_RADIUS`. Hot symbols: `Player`/`update`/`initInPlace`/`eyePosition` (7), `HEAD_RADIUS_M` (7), `HEAD_CENTER_Z_OFFSET_M` (6).
- **Cleanup:**
  - [ ] (rule 16, S) Header doc drift — L1-16 still describe collision as an "AABB clamp … placeholder … lands in Pass 7.2," and field comments use future tense, but `update` step 6 calls `capsule.moveAndSlide`. Move to present tense.
  - [ ] (rule 3, M) Assertion gaps — `eyePosition`, `bodyCenterPosition`, `lookDirection`, `lookDirectionFromAngles`, `wrapYaw`, `horizontalVelocity` each have 0 assertions. Pure read helpers should assert finite inputs/outputs (e.g. unit-length post-condition on `lookDirectionFromAngles`).
  - [ ] (rule 5, S) `update` at the 70-line ceiling — compliant but no margin; the next added step (fire wiring already in `FrameCommand`) should trigger a helper extraction, not a quiet overrun.
  - [ ] (rule 10, S) Leaky tunables — `WALK_SPEED_M_S`/`JUMP_SPEED_M_S`/`GRAVITY_M_S2` are `pub` with 0 external consumers (grep). Demote to private unless the settings-menu surface is imminent.
  - Note: top-level `const box_map` (L40) is referenced only by in-file tests, not production — acceptable (shared file), not a production dependency.
- **Status:** CLEANED
