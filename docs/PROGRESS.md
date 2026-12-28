# frag — Progress

The engine is complete through networking (PLAN Phases 1–8). Milestone 1
(frag-limit deathmatch) is functionally done. Milestone 2 (maps) is in
progress: maps are data, baked and validated at startup, with named zones.
The default map is Skyline (`maps/skyline.zig`), offline and online. The older
arena is only a fixture for tests and the scoring test.
The [competitive roadmap](ROADMAP.md) tracks the next milestones and measurements.

This page is the current state, not a log. Git history holds the old
13,700-line pass-by-pass log (`git show HEAD:docs/PROGRESS.md`). Design lives
in [`PLAN.md`](./PLAN.md), [`MILESTONE_DEATHMATCH.md`](./MILESTONE_DEATHMATCH.md),
and [`MILESTONE_MAPS.md`](./MILESTONE_MAPS.md).

---

## 1. Toolchain and checks

Zig **0.17.1** (Homebrew, `/opt/homebrew/bin/zig`). The 0.16 build API lacks
`addPassthruArgs`, so the manifest now requires the tested toolchain.

Every change must keep these green:

```
zig build
zig build test                  # also runs the layer-DAG checker
zig build -Doptimize=ReleaseFast
zig build check-layers          # tools/check_layers.zig
zig fmt --check src/ tools/ build.zig
```

Local multiplayer: `zig-out/bin/frag-server` is the headless dedicated
server (128 Hz, default port 24816; idle host slot at spawn 0), and
`zig-out/bin/frag --client 127.0.0.1:24816 --windowed` joins it. Escape
frees the mouse, a click recaptures, a second Escape quits.

Benchmarks and soaks, run on demand rather than per change:

```
zig build bench          # job system + sim gate (parallel_for_bench.zig)
zig build bot-soak       # 8-bot LAN deathmatch, 0% and 5% loss
zig build stress         # render stress sweep
zig build latency        # click-to-photon model
zig build vopr           # seeded simulated matches (fresh seeds each run)
zig build vopr -- --map skyline  # another built-in map, or the path of a .zon map file
zig build vopr -- --scenario scenarios/skyline_crossing.zon  # scripted steps instead of one long fight
zig build vopr -- --match teams  # two teams of bots with the director and the moving map, instead of online players
zig build vopr -- --connections messy  # people join late, crash, drop out and return; add -Doptimize=ReleaseSafe to keep the assertions
zig build perf-gate      # all of the above, VOPR on 32 pinned online, 16 messy and 16 team seeds; non-zero exit on any [FAIL]
```

### Zig 0.17 port notes

- `extern struct` can no longer hold `@Vector` fields. `Vec3`, `Vec4`, and
  `Quat` store `v: [4]f32 align(16)` and expose `vec()` for SIMD math. Size
  and alignment stay 16 (comptime-asserted), so GPU and wire layouts are
  unchanged. Write arithmetic as `a.vec() + b.vec()`, not `a.v + b.v`.
- Custom build steps are gone, so the layer checker is a small host tool
  (`tools/check_layers.zig`) run via `addRunArtifact`.
- `OptimizeMode` tags are lowercase (`.debug`, `.fast`, …); reflection uses
  `Fn.ParamAttributes` and `Struct.field_types`; extern structs cannot be
  `@bitCast`, so equality compares `std.mem.asBytes`.

---

## 2. What exists

| Area | Status | Main files |
| --- | --- | --- |
| Platform (Cocoa, Metal, input, CADisplayLink) | ✅ | `src/platform/*` |
| Core math, pools, rings, RNG, sentinel allocator | ✅ | `src/core/*` |
| Job system (work-stealing, fibers, P-core pinning) | ✅ | `src/jobs/*` |
| Archetype ECS + triple-buffered snapshot | ✅ | `src/ecs/archetype.zig`, `src/core/snapshot.zig` |
| 128 Hz fixed-step sim, determinism replay | ✅ | `src/sim/tick.zig`, `src/sim/systems/*`, `src/sim/replay.zig` |
| Sweep-and-prune broadphase | ✅ bench only | `src/sim/broadphase.zig` |
| Comptime geometry + brushes (box, cylinder, wedge) | ✅ | `src/geom/comptime.zig`, `src/geom/primitives.zig` |
| BVH + per-vertex AO baked at init | ✅ | `src/core/bvh.zig`, `src/geom/ao.zig` |
| Render graph, opaque/peer/FX/HUD passes | ✅ | `src/gfx/*` |
| Player capsule, mouse look, capsule-vs-mesh | ✅ | `src/game/player.zig`, `src/core/capsule.zig` |
| Hitscan, decals, tracers, head + body hitboxes | ✅ | `src/sim/weapons.zig`, `src/sim/health.zig` |
| Audio (comptime synth, 64-voice mixer, SPSC ring) | ✅ | `src/audio/*`, `src/platform/coreaudio.zig` |
| Offline bots | ✅ | `src/ai/bot.zig` |
| UDP transport, handshake, snapshot deltas | ✅ | `src/net/*` |
| Client prediction + reconciliation | ✅ | `src/net/reconcile.zig`, `src/sim/input_history.zig` |
| Server lag compensation | ✅ | `src/sim/player_history.zig`, `src/sim/systems/lagcomp.zig` |
| Damage, respawn, frag-limit match | ✅ | `src/sim/health.zig`, `src/game/match.zig` |
| Telemetry (frame, GPU, per-pass, latency, hitches) | ✅ | `src/telemetry/*`, `src/gfx/gpu_*.zig` |
| Maps milestone | 🟡 steps 1–4 of 7 | `src/maps/*` |

---

## 3. Measured numbers

Dev machine, ReleaseFast unless noted. Re-measure after any change to the
code that owns a row.

| What | Measured | Budget |
| --- | --- | --- |
| Frame pacing, 120 Hz ProMotion | 120.0 fps, 0 hitches / 2060 frames | 120 fps |
| GPU frame | ~0.2 ms | < 1 ms |
| Click-to-photon, continuous aim | median 11.95 ms, p99 16.23 ms, worst 16.68 ms | < 12.5 ms stretch |
| Sim gate, 4096 entities | 722.88 µs median, 793.83 µs p99 | 1 ms / 4 ms |
| Server tick, 8 bots | 32.88 µs median, 45.54 µs p99 | 1 ms / 5 ms |
| Server tick, 8 bots, 5% loss | 31.58 µs median, 43.21 µs p99 | 1 ms / 5 ms |
| Worst tick, 32 peers all firing | ~50 µs | 7.8 ms |
| BVH build + AO bake (box map) | 0.02 ms + 1.24 ms | 50 ms |
| Job push `kick(1)` | 0 ns median, 42 ns p99 | 50 / 200 ns |
| 256 no-op jobs, 8 workers | 47.7 µs median, 54 µs p99 | 50 / 200 µs |
| `parallel_for` scaling | 96% / 94% / 90% at 2 / 4 / 8 workers | — |

### Latency levers (all landed)

Click-to-photon went from a windowed ~41 ms model worst case to ~17 ms
measured, one removed frame at a time:

1. Input stamped with the newest event, not the oldest.
2. CADisplayLink pacing, at most one frame in flight on the GPU
   (`MAX_FRAMES_IN_FLIGHT`), and 2 drawables. A 60 Hz 6K panel in
   fullscreen returns buffers late and stuttered at 38–55 fps with 2;
   3 everywhere cost the 120 Hz panel a frame (median 12 → 20.6 ms). So
   the layer starts at 2, and `telemetry/drawable_pacing.zig` raises it to
   3 once when frames keep slipping a vsync while the CPU and GPU idle.
   The latency gate is 3.5 refresh intervals (29.2 ms at 120 Hz, 58.3 ms
   at 60 Hz) instead of a flat 50 ms.
3. Native fullscreen, removing the compositor frame.
4. View angle rotates at render rate, decoupled from the 128 Hz tick.
5. Present-at-time (5a) and a bounded late-latch event pump after
   drawable acquisition (5b).

Three follow-up fixes landed with the 0.17 port:

- Frames that run no sim tick now hand their mouse delta back to the input
  accumulator. Before, the turn reached the camera but never the
  authoritative angle, and the next tick snapped the view back. This hit
  about half of all frames on panels faster than 128 Hz.
- `stepThunk` refuses to re-enter `runOneFrame`. The late-latch pump can
  dispatch a title-bar or menu click, which starts AppKit's nested tracking
  loop, and the display link (common modes) fires inside it.
- `display_link.step` no longer asserts the deadline is in the future; a
  late OS delivery crashed Debug builds.

None of the three has been re-measured on device yet.

---

## 4. Milestones

### Milestone 1 — Frag-limit deathmatch: ✅ functionally done

Deterministic match core (`game/match.zig`): live and over phases, so kills
count from the first tick and the next round follows the result; frag table;
kill attribution only in `damage.strike`, where bullets, melee and blasts all
end, and only while `.live`. The HUD shows score, health, kill feed, hit
direction and result in the system font (`gfx/combat_hud.zig`, `gfx/glyphs.zig`).

Remaining: re-run the full perf gate with the scoreboard on and record the
result here.

### Milestone 2 — Maps: 🟡 in progress

Design: [`MILESTONE_MAPS.md`](./MILESTONE_MAPS.md). The level bakes once at
startup and stays frozen for the match; anything dynamic is an entity.

| Step | What | Status |
| --- | --- | --- |
| 1 | `maps.active` indirection; AABB bounds replace `ARENA_HALF` | ✅ |
| 2 | Frozen comptime fixture `maps/test_arena.zig` for tests and benches | ✅ |
| 3 | Shared ring/cap helpers; `cylinder` and `wedge` brushes | ✅ |
| 4 | Runtime-callable `bake()`, pool-backed, validated at init, plus named zones | ✅ |
| 5 | Seeded generator + `--seed` | ⬜ deferred (casual mode) |
| 6 | Map seed + blob hash in the handshake | ⬜ deferred |
| 7 | Brush lists as external data (file or LLM-emitted) | ⬜ later |

The hand-built arena (`maps/arena.zig`) has mirrored spawn walls, mid cover,
a catwalk on two ramps and five named zones. Use it to validate navigation
before generating more layouts. See [roadmap stages 3–6](ROADMAP.md).

Step 4 shipped: maps are `MapDesc` data (`geom/bake.zig`). The engine
validates and bakes `maps.default_desc` at init into a heap pool, then
`maps.activate` installs it once; `comptimeBake` expands the same description
into `.rodata` for tests, through the same emitters. The box arena has three
zones (`west`, `mid`, `east`). The box-map bake takes under 0.01 ms.

### Optional external game master

An external LLM reads a compact match summary every few seconds and returns
orders from a fixed vocabulary (flank, hold, fall back). The server validates
them into a bounded queue applied on tick boundaries; bots execute them in
deterministic code. Ranked play stays LLM-free. Needs a milestone doc.

---

## 5. Open items

Grouped by area, most game-relevant first. None blocks Milestone 2.

### Gameplay

- Bots perceive only the host, not each other.
- Bots patrol to random open floor points (`hasStandingRoom`) and re-roll
  when stuck; they have no pathfinding, so they never deliberately use
  the catwalk.
- Bots fire once per 10 s (a tuning placeholder), so they are not a fight.
- Respawn invulnerability, friendly fire, kill-confirm feedback.
- Weapon spread and recoil pattern.
- Step-up for ledges (ramps work; a player cannot step onto a box edge).
- Capsule-vs-capsule collision: players walk through each other.
- Window-focus-aware mouse capture (pause on Cmd+Tab).

### Netcode

- Reconcile snaps look angles along with position; it should keep local
  angles and snap only position and velocity. Open since Pass 8.7.3.
- Decals and tracers have no wire format; clients make their own from the
  shots and throws they hear of.
- Server sends one delta per render frame; PLAN budgets 64 Hz.
- No `pong`, no handshake flood limiting, no `lagcomp_clamps_total` counter.
- Peer poses snap to the latest snapshot without interpolation.

### Render

- Display P3, shadow cascade, and MSAA (planned Pass 6.3) never landed.
- Remote-peer muzzle flash, death pose, health feedback.

### Engine and tooling

- Live sim does not use the SAP broadphase (bench only).
- Fibers cannot suspend mid-job; `waitForCounter` supports only target 0.
- Replay harness drives a zero command, not a recorded input stream.
- `bot-soak` had failed since the arena became the default map: it built
  its BVH and host spawn from the test arena while peers spawned on the
  arena, so no shot ever landed. It now uses `maps.active` throughout.
- The job deque could hand the same job to the owner and a thief, which
  wrapped the counter and hung `waitForCounter` (the bench hung about one
  run in eight). `pop`'s Store→Load ordering assumed acquire loads compile
  to `LDAR`; on Apple Silicon LLVM emits `LDAPR`, which can pass the
  preceding `STLR`. The index accesses are now `seq_cst` (still `STLR`/`LDAR`,
  no `DMB`), and a threaded race test in `jobs/deque.zig` catches the bug.
- `zig build vopr` first explores the map: from every spawn it walks and
  jumps with the real movement code (`ai/routes.zig`) and refuses a map with
  a way off, a cut-off spawn, a pit nobody can leave or an unreachable zone.
  Then it plays seeded matches (1–7 bot clients, latency, jitter, loss,
  duplicates) twice per seed and checks they replay identically, stay
  connected, decode cleanly, and never put a player off the map or inside a
  wall. Bots follow the explored routes, jumps included, and aim at the
  nearest live player in their own view with the gameplay bot's aim, so
  every seed has kills that go through lag-comp and respawn. A batch of 16
  or more must visit every zone. `vopr.run` in `bench/vopr.zig` is the API;
  `bench/scenario.zig` and `maps/file.zig` describe the two file formats.
  After a settle phase each client's prediction must sit within 1 cm of
  the server. Bugs it found, both fixed: a late (reordered) snapshot
  rewound the client's view and could fail to decode; and reconcile's
  "in sync" band was ~22 cm, not the 5 cm its comment claimed, leaving
  clients parked up to 22 cm off. The band is now 1 cm.
- `zig build vopr -- --match teams` (`bench/team_match.zig`) plays the offline
  game instead: the squad, the director and the moving map, with no network.
  The seed picks team sizes, a kill limit of 3 to 12, a person who roams or
  camps, and a commander that gives late and nonsensical orders. The checks
  keep their own score, clock and sides and compare them every tick, so a
  match covers wins, the result screen and the next round. They also catch
  hits on teammates, spawns at the wrong end, stuck bots and a map that never
  finishes its move. Once a second they also check that everyone stands where
  the trial of the current layout said people can be. A batch of 16 or more
  must see every play, a finished round, and every part of the map in all of
  its states. It found that anyone standing in one tight corner of Skyline
  stopped the bridge from moving; the stage now only waits for people its
  pieces can reach.
- `zig build vopr -- --connections messy` (`bench/crowd.zig`) plays online
  matches in which people come late, crash and start the game again, or lose
  their line in one or both directions. A client that lost the server must find
  its own way back. One in four had the game open before the server started, so
  its clock is ahead. Up to 31 play, packets arrive damaged, and in half the
  seeds one client sends forged packets. Only an outage of about 5 s may cost
  somebody the connection. Everyone must be back and in step at the end, and
  must have heard of exactly the hits they dealt and took (steady matches
  check that too). On maps with two ends both kinds have teams and rounds to 2
  to 7 kills. Every client's sides, phase, leader and limit must match the
  server's for that very snapshot, and its score table must match at the end. People keep asking for a side, and `bench/side_check.zig`
  holds every move and refusal against the rules. It found a server crash from one forged input,
  a client crash from one damaged snapshot, and a client that jumped twice to
  the server's clock and ended 36 s ahead because its line failed just after it
  joined. It does not restart the server in the middle of a match; a test in
  `net_test.zig` does.
- `net_test` and `handshake.zig` tests run on the seeded simulated network
  (`net/sim_network.zig`) and no longer flake. `transport.zig` tests still
  use loopback UDP on purpose: they are the real socket path's coverage.
- `--bot-seed` and `--loss-seed` flags; a 32-peer soak.
- Bump `minimum_zig_version` to 0.17.

---

## 6. Things that bite

Non-obvious rules learned the hard way. Read before touching these areas.

**Platform**

- `mouseMoved:` needs an `NSTrackingArea`; `keyDown:` needs
  `makeFirstResponder`, or macOS beeps.
- Never let AppKit call `exit(0)`: `applicationShouldTerminate:` cancels and
  flips `engine.running` so teardown runs through `main`.
- Native fullscreen must be requested from the first display-link tick, not
  during init, and the tracking area, first responder, drawable size, and
  display link must all be rebuilt on `windowDidEnterFullScreen:`.
- Drawables can go unpresented (at launch and during the Space switch). Their
  handler still fires with `presentedTime == 0`, and `latency_stats` must see
  that 0 or every later sample pairs with an input one frame too old.

**Memory and jobs**

- The sentinel allocator lives on `main`'s stack because the engine is
  allocated through it. CoreAudio init runs before the sentinel arms because
  AudioUnit allocates.
- `contextSwitch` must stay a file-level `asm()` symbol; simpler forms
  miscompile in at least one Release mode.
- The per-worker fiber cache is what keeps 8-worker scaling at 90%; without
  it scaling collapses to ~4%.

**Sim and determinism**

- A jump climbs 1.75 m, not the 1.40 m it rises: the capsule's rounded foot
  slides up over an edge it meets. Walls meant to hold players must be higher.
- A jump pressed up to 94 ms after a ledge gets the speed an on-time jump
  would have left. At full speed it reached half a metre farther, and from
  Skyline's gate that was enough to leave the roof.
- Anything that moves the picture up, down or sideways also has to move
  `pawn.eyePosition`, or shots miss the crosshair. Rolling and zooming the
  camera is free.
- Component IDs come from `register` call order; keep that order stable.
- Mouse delta is split evenly across substeps; never apply it per substep.
- `TICK_PERIOD_S = 1/128` is exactly representable; keep it that way.
- A peer's weapon update runs inside `applyOnePeerInput`, after its
  movement and before the local player's weapon. The order is part of
  determinism.
- Render detects events with monotonic counters (`shots_fired`), never
  one-tick flags: the latest-wins snapshot drops flags on multi-substep
  frames. Data that must not be lost needs its own ring (as audio has).

**Geometry and render**

- AO is a parallel buffer indexed by vertex id, not a `Vertex` field,
  because the vertex blob is `.rodata`.
- Uniform fields are all `float4`: MSL `float3` is 12 B with 16-byte
  alignment, Zig `Vec3` is 16 B.
- The HUD lives in 4 KiB of `setVertexBytes:`; every new element costs
  histogram bars. A test guards the budget.
- Tests and benches target `maps/test_arena.zig`, never the shipping map.

**Netcode**

- `serverTick` runs before `transportPollOnce` each tick, or handshakes
  anchor to a stale tick.
- `tick == 0` marks empty slots in the baseline and history rings.
- Sim asserts the range of every input, so `decodeInput` must refuse what
  no client can send. A finite but huge mouse delta once stopped the server.
- Every packet starts with a checksum of the rest, seeded with `PROTOCOL_ID`.
  A damaged packet therefore counts as lost, before any decoder sees it.
- After a clock jump, only an input sent since the jump may measure the
  client's lead. An older one still carries the old numbers.
- A server takes at most 31 clients, because a snapshot holds 32 players and
  the host is one. A new client's slot starts with empty input and ack rings.
- Peer slots in the snapshot are compact-packed; find players by
  `player_ids`, never by slot index.
- The bots have two grounds (`ai/architect.zig`): one for the layout being
  played and one learning the next. They trade places when a move starts, so
  never keep a pointer to a ground across a move; ask `architect.ground()`.
- A part of a map may not carry people somewhere they can jump off the roof.
  Tall pieces have slanted tops that shed people (`sheds`), and the architect
  refuses whatever still leads out.
- The view tick is stamped on a copy of the frame command after
  `tickAdvance`, so prediction history keeps the unstamped value.
- A client draws the others from `net/playback.zig`, two ticks behind the
  newest snapshot, and sends that tick as its view tick. Change one and the
  other must follow, or shots miss what the player sees.
- That tick comes from the client, so the server bounds it twice: against the
  snapshots the client has confirmed (`net/server.zig`), and at 25 ticks back
  (`limits.MAX_REWIND_TICKS`). Playback that ran further behind than
  `MAX_VIEW_LAG_TICKS` would make honest shots miss.
- Only the server's word marks a hit online. `net/hit_feed.zig` repeats each
  hit at the end of every snapshot until the client confirms one. The client
  must read those hits even from a snapshot it cannot decode, because the
  server takes the packet itself as proof. The largest snapshot, the board and
  the feed leave 28 bytes of the packet.
- Grenades are not sent, throws are, in the same feed. A throw starts on a
  grid that fits in the packet, so client and server fly it alike to the last
  bit. Anything that changes `grenade.fly` or the map on one side only breaks
  that, and VOPR then finds people hurt by grenades their client did not show.
- A client's own health, death and return are the server's word
  (`respawn.adoptOwnPlayer`). It never heals or revives itself. A blast can
  kill someone in the tick they return, so no snapshot shows them alive:
  still dead 512 ticks after the first dead snapshot means a new death.
- A `handshake_request` carries no usable ack: its sender has received
  nothing. Reading one promoted clients whose answer was lost, and they kept
  snapshots and hit numbers from a stay the server had already ended.
- The match rides between the snapshot and the hit feed (`net/match_board.zig`):
  state, repeated every time. A client never runs the referee. It takes phase,
  sides and score over with `referee.adopt`. The score table arrives four rows
  at a time, so it can trail the kill feed by 70 ms.
- `respawn.admitPeer` and `retirePeer` are the only way into and out of a
  match. They pick the side, empty the slot's row and bank its kills.
- The side a player wishes for is one byte after the command in every input
  packet, so losing packets cannot lose it. The server grants it in
  `respawn.zig`: on joining, on a respawn, at a new round, or at once while
  nobody is on the other side. The wish stands until the player changes it,
  also through a reconnect.
- Nobody plays the host on a dedicated server. `respawn.benchHost` keeps it
  dead, and its snapshot id is `PLAYER_ID_NONE`.
- Other people's shots are not sent. `net/gunfire.zig` fires a copy when a
  shown player's `shots_fired` rises. It must never hurt anyone.
- On a client `HOST_INDEX` means its own player, and on the wire the
  server's. Hits and shown players both swap the two slots.
- A client bakes the server's map before it joins, and joins only if both
  hashes match (`maps.fingerprint`). Anything new that changes where people
  can walk, start or die belongs in that hash.
- The figures' shadow image is only read in the cells `sun_map.markFigures`
  sets. A figure that reaches further than `FIGURE_REACH_M` loses part of its
  shadow.
- Colour, depth and `surface` have `limits.EDGE_SAMPLES` samples and live only
  in tile memory, so the whole frame has to stay in one encoder.
- Smoke and light must never read `surface` as a `[[color(1)]]` input. That runs
  their shader once per sample, which made smoke four times as expensive.
  `fx_depths` puts one depth per pixel into tile memory for them, and only runs
  when a frame has smoke or light. Bullet holes do read `surface` directly:
  they are cheap, they last 30 seconds, and the copy costs 0.08 ms at 5120x2880.
  Do not take `fwidth` of anything made from that value: it left light specks in
  the rims.
- Each effect shape has its own pipeline, built from `fx_fragment` with the
  `SHAPE` constant. One pipeline for all shapes made blast scenes cost a third
  more. Effects cover each other, so they are still drawn in order.
- `surface` is 0 for the sky and negative on players and the rifle: bullet
  holes skip those, and smoke takes the absolute value.
- Smoke is drawn into its own small image before the scene (`gfx/smoke.zig`)
  and laid over it once. A new kind of smoke belongs in there, because each
  full-screen layer at 5120x2880 costs 0.15 ms or more before it does any maths.
- A look (`gfx/look.zig`) is a player's own text, so it only returns colors. The
  entry points in `look_entries.metal` set the depths; one that a look could
  write would let it hide walls. A look must keep players easy to see.
- Metal takes up to half a second to compile a look. That happens on a thread,
  and the pipelines change between two frames.
- Compare builds only at the same load. The same match took 0.9 ms a frame with
  the GPU kept busy and 2 to 3 ms when capped at 120 or 240 fps. A GPU that
  slows its clock when it has time to spare would explain that, but nobody has
  measured the clock.
- Without display sync (`--no-sync`, `Y`), `drawThisRefresh` draws frame after
  frame and returns at each refresh, because AppKit needs its run loop to end
  the fullscreen switch. Present with `presentDrawable:`; `atTime:`, even with
  0, holds it to 120 fps. The built-in screen then stalls for 24 ms at a time
  on some runs. `drawable_pacing` adds the spare drawable for that, and leaves
  the 6K at two, where a third would double the age of the input.
- A ray starting inside a capsule returns `t = 0`; callers treat
  `max_t == 0` as no hit.
