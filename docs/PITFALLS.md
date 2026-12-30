# Things that bite

Rules of frag's code that you cannot guess from reading it. Each one cost
somebody a bug. Read the part you are about to touch.

## Platform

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

## Memory and jobs

- The sentinel allocator lives on `main`'s stack because the engine is
  allocated through it. CoreAudio init runs before the sentinel arms because
  AudioUnit allocates.
- `contextSwitch` must stay a file-level `asm()` symbol; simpler forms
  miscompile in at least one Release mode.
- The per-worker fiber cache is what keeps 8-worker scaling at 90%; without
  it scaling collapses to ~4%.

## Sim and determinism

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

## Geometry and render

- AO is a parallel buffer indexed by vertex id, not a `Vertex` field,
  because the vertex blob is `.rodata`.
- Uniform fields are all `float4`: MSL `float3` is 12 B with 16-byte
  alignment, Zig `Vec3` is 16 B.
- The HUD lives in 4 KiB of `setVertexBytes:`; every new element costs
  histogram bars. A test guards the budget.
- Tests and benches target `maps/test_arena.zig`, never the shipping map.

## Netcode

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
- The bots have two grounds (`frag/ai/architect.zig`): one for the layout being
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
- Enemies are solid (`sim/systems/bodies.zig`), so whatever moves a player
  with `pawn.update` in a match must call `bodies.block` after it. A client
  blocks against the people it shows, in the live tick and in a replay.
  VOPR fails when anyone gets deeper into an enemy (`bench/body_check.zig`).
- Only the server's word marks a hit online. `net/hit_feed.zig` repeats each
  hit at the end of every snapshot until the client confirms one. The client
  must read those hits even from a snapshot it cannot decode, because the
  server takes the packet itself as proof.
- A snapshot is a row of sections (`net/sections.zig`), and a client passes over
  a kind it does not know. Add at the end of a section, or add a section. Never
  move or reuse a byte, and never change the players' section, which cannot
  grow. `core/version.zig` says when to raise `SPEAKS` and `OLDEST`.
- `hunt/recording_test.zig` replays a game that each older version recorded. If
  it fails, builds that people have on their phones can no longer play with this
  one. A changed run speed or fire rate does that as surely as a moved byte.
- All 32 players, the board and the feed fill a packet. Only a game with fewer
  players has room for news and terrain, which `net/net.zig` proves when it
  compiles.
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
- Without display sync (`--no-sync`, `Y`), `drawThisRefresh` draws two
  evenly spaced frames and returns at each refresh, because AppKit needs its run
  loop to end the fullscreen switch. Drawing flat out looks faster on paper, but
  uses up both drawables and then waits up to 9 ms for one. Present with
  `presentDrawable:`; `atTime:`, even with 0, holds it to 120 fps. Never add the
  spare drawable here: up to a third of the frames were then never shown. When
  anything moves on a second screen, macOS returns drawables up to 25 ms late: a
  small animated window on the 6K cut the built-in screen from about 235 to 60
  fps. Sync on held 120 through the same test. Pause videos before measuring.
- On an iPhone, `presentDrawable:atTime:` with the display link's deadline held
  an iPhone 18 Pro to 60 fps while the link itself ran at 120. The same frames
  sent with `presentDrawable:` ran at 120.
- The iOS Simulator cannot run the game: its Metal has no tile shaders and no
  textures over shared buffers.
- A ray starting inside a capsule returns `t = 0`; callers treat
  `max_t == 0` as no hit.

## Zig 0.17

- Nothing in the sim, the renderer or the audio callback uses `std.Io`. It does
  not promise an order of execution, and the sim must repeat bit for bit. A
  function that takes an `io` runs at startup or on a background thread.
- `extern struct` can no longer hold `@Vector` fields. `Vec3`, `Vec4`, and
  `Quat` store `v: [4]f32 align(16)` and expose `vec()` for SIMD math. Size
  and alignment stay 16 (comptime-asserted), so GPU and wire layouts are
  unchanged. Write arithmetic as `a.vec() + b.vec()`, not `a.v + b.v`.
- Custom build steps are gone, so the layer checker is a small host tool
  (`tools/check_layers.zig`) run via `addRunArtifact`.
- `OptimizeMode` tags are lowercase (`.debug`, `.fast`, …); reflection uses
  `Fn.ParamAttributes` and `Struct.field_types`; extern structs cannot be
  `@bitCast`, so equality compares `std.mem.asBytes`.
