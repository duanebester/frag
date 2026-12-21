# frag competitive roadmap

Build a competitive shooter where a small description of the fight becomes a playable arena. Keep ranked layouts fixed and learnable. Use daily seeds, custom games and training to discover new layouts and tactics.

The first playable target is a rooftop duel: two protected starts, a fast exposed bridge and a longer covered flank. A bot should be able to take either route on command. A player should be able to read the routes, peek over cover and trust every shot at the edge of a wall.

## 1. Spend CPU time on the match

- [x] Remove the unused worker pool from the game. Keep the parallel benchmark independent. Only bring helpers back for measured work, with a way to sleep between batches.
- [x] Establish a rendered baseline. On an M2 Max, ReleaseFast, `--offline --bots 8`, 5120×2880 at 60 Hz, process CPU time over seconds 3–13 fell from 58.44 to 0.24 seconds. The engine reported zero over-budget CPU frames after warmup in both runs. Another frag instance was active. This short stationary run measures worker cost, not input latency or sustained FPS.
- [ ] Repeat under movement, firing and rapid turns for 15 minutes. Track p99 and p99.9 frame intervals, GPU time, misses and input-to-present samples. Test 8 bots and a full 32-player snapshot including the local player. Check that every active player appears: the CLI currently accepts 32 bots but the snapshot has only 31 peer slots.

## 2. Make every client agree about the match

- [ ] Replicate phase, scores, winner and respawn timing from the server. Read the local player's assigned slot on clients. Agree on wire compatibility before changing packets.
- [ ] Pick spawns deterministically. Reject occupied positions, prefer hidden candidates, then rank distance and recent use. Test simultaneous spawns and the case where every point is exposed.
- [ ] Add a scripted fight to the loopback soak. Require shield recharge, kills, respawns, victory and reset with 0% and 5% loss. Check both client views against the server. The current random-input soak passed both runs with zero respawns.

## 3. Compile a playable map once

- [ ] Feed the game and dedicated server the same versioned `MapDesc`. Verify map identity before play and keep the result immutable during the match.
- [ ] Extend the startup bake beyond bounds checks. Validate standing room, support, exits, independent routes, opening sightlines and time to first contact. Use capsule sweeps and actual movement limits to verify graph edges. Reject a sealed spawn and an unreachable catwalk in tests.
- [ ] Bake a bounded route graph with zone names and cover points. Prove it on the hand-built arena first. Keep fixed capacities, no post-init allocation and a 128 Hz simulation throughout.

## 4. Generate routes before architecture

- [ ] Turn a seeded arena specification (lanes, elevation, cover, connections) into brushes, zones and spawn poses. Reproduce each layout from its version and seed. Reject invalid layouts within a fixed attempt budget.
- [ ] Use white structure, grey recesses, red traversal routes, orange and blue orientation cues and contrasting player silhouettes. Keep skyline detail outside combat sightlines. Test the rooftop duel and a second layout with different engagement distances.

### Experiment: use fields to author geometry

[Mote](https://github.com/3merillon/mote/tree/bd31d2a4c35c494bd1c3c4315b0c4477aaa15176) samples a density field in blocks and emits surface splats. Borrow its separation of generation from drawing and its independent reference checks. A signed distance field measures clearance; an arbitrary density value only classifies solid and air by sign. Never use the latter as a safe movement step.

`zig build field-lab -Doptimize=ReleaseFast` compares a cut-through arch, curved parapet and box cover from one fixed camera. A 37×37 grid samples one quadrant at 5 cm spacing (5,476 bytes). Mirror and extrude the contour once for both Metal and collision. Keep flat faces exact. This tests a 2D profile, not a general 3D extractor or Mote's splat renderer.

| M2 Max, 16 warmups + 64 timed draws | 1440p GPU median / p99 | 5K GPU median / p99 | Mesh upload |
| --- | --- | --- | --- |
| Angular mesh | 0.182 / 0.189 ms | 0.199 / 0.201 ms | 71,064 B |
| Extracted mesh | 0.193 / 0.200 ms | 0.212 / 0.213 ms | 137,592 B |
| Direct Metal ray marching | 2.06 / 2.11 ms | 7.78 / 7.80 ms | None |

Prefer startup extraction for curved profiles. Each path agreed with all 72,000 sampled collision rays on hit status and depth within 1 cm across both sizes. Tests also check shots 1 mm either side of the arch, standing clearance and a jump into the crown. The timings exclude readback, gameplay and presentation. With 64 samples, p99 is the slowest draw.

Next, check thin walls and moving peeks in a playable arena before promoting a field brush. Reject openings that change who can see or shoot whom. Compare GPU splats with instanced meshes separately for distant scenery. No GPU readback in simulation.

## 5. Give bots destinations and opponents

- [ ] First script “hold catwalk” and “flank south.” Test from both sides with blocked paths. Choose visible opponents beyond the host, retreat to recharge and re-engage through ordinary player commands.
- [ ] Start with staggered 8 Hz tactics and 8–16 Hz path updates. Keep aim, movement and shooting at 128 Hz. Cap work per tick and test the busiest tick, not just the average.

## 6. Direct encounters outside ranked play

- [ ] Start with a deterministic 2 Hz director. Read zone pressure and issue expiring push, hold, regroup or flank orders. Train different skills by changing encounters rather than granting perfect aim or hidden information.
- [ ] Optionally accept external proposals through a bounded queue. Validate zone, slot and expiry. Apply accepted orders on tick boundaries, record them for replay and continue locally if a response never arrives.

## 7. Let people describe and evaluate arenas

- [ ] Accept structured specifications from people or an external model through the same compiler. Batch headless matches across seeds. Rank by side advantage, spawn deaths, engagement range, route use and tick cost. Require human playtests before promoting a layout to ranked.

## 8. Make matches reviewable

- [ ] Replay map identity, initial state, inputs and authoritative events. Verify matching fingerprints through a round reset. Build spectator views, kill cams, training ghosts and match analysis on that record. Reuse the same rules and maps for team and objective modes.
