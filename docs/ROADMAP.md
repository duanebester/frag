# frag competitive roadmap

**Four humans against four humans.** A team wins by hitting shots, covering each other and reading the next rotation before their opponents do. When the bridge drops on Skyline, can you give up the high ground, cover a teammate crossing below and take the next angle together?

That fight sets the priorities. Players need to trust every shot. A squad needs opponents it can practise that rotation against. Both teams need to understand when the bridge can move. And we need to find out whether moving it makes the fight worth playing again.

## Next playtest: eight people on fixed Skyline

The server already hosts teams on fixed maps. The default local game is one human and seven bots. Moving geometry works offline. The map scorer runs duels, so it cannot tell us whether four people can break a coordinated hold.

- [ ] Put two intact squads on the same build, with the standard battle rifle, zoom and look. Play a full match, swap ends and play again. Keep the rosters together through the reset.
- [ ] Have one squad contest the bridge and the other try the underpass and tunnel. Can teammates trade a kill, escape to recharge, regroup after a wipe and break a hold more than one way?
- [ ] Check disputed shots at cover, spawn deaths, late hit feedback and frame stalls against the server record. Verify the score, winner and reset on all eight clients.
- [ ] Ask each squad independently where it lost control and what it would try in a rematch. Turn a repeatable mistake into the first bot drill and a suspected map exploit into a simulation case.

## Build order

| Priority | What earns the next step |
| --- | --- |
| 1. Movement and shooting | Players can repeat a jump, peek and burst under load. The visible edge of cover stops the shot. |
| 2. Online 4v4 and replay | Eight clients finish, reconnect and reset consistently. A disputed fight can be replayed from the server record. |
| 3. Practice against a squad | Four humans can rehearse a specific weakness against four directed bots, then use the counter against people. |
| 4. Evaluate whole teams | Side-swapped 4v4 simulations find known exploits on maps the bots were never tuned on. |
| 5. Move the arena online | Both teams can anticipate and counter one server-controlled change. Every client agrees about the moving cover. |
| 6. Search at scale | Compare thousands of layouts and transition sequences, then bring distinct finalists back to human squads. |

The sections below track work by system. Use fixed Skyline as the comparison throughout. Keep its white structure, coloured ends, yellow routes and clear silhouettes across [every arena](MAP_DESIGN.md). New shape tools, cosmetics and model experiments can wait unless a playtest needs them.

## Make movement and shooting repeatable

- [ ] Repeat a strafe out of cover, a three-round burst at the edge and a jump back to safety. Compare the shooter's view, the target's view and the server ruling under delay and loss. Include a grenade blast during the peek.
- [ ] Prioritise input age and the slowest frames in real fights over peak off-screen throughput. Target 1–2 ms of GPU work and keep simulation at 128 Hz.

- [x] Remove the unused worker pool from the game. Keep the parallel benchmark independent. Only bring helpers back for measured work, with a way to sleep between batches.
- [x] Establish a rendered baseline. On an M2 Max, ReleaseFast, `--offline --bots 8`, 5120×2880 at 60 Hz, process CPU time over seconds 3–13 fell from 58.44 to 0.24 seconds. The engine reported zero over-budget CPU frames after warmup in both runs. Another frag instance was active. This short stationary run measures worker cost, not input latency or sustained FPS.
- [ ] Hold 240 fps, which leaves 4.17 ms a frame. In a 100-second Skyline match capped at 240, on an M2 Max, 71 of about 24,000 frames took the GPU longer at 2560×1440, and 1,164 did at 5120×2880. Close grenade blasts are the slowest scenes. Since that match, giving each effect its own shader has cut six test views of them by about a quarter, and the slowest view at 5120×2880 from over 4.2 to 3.5 ms. The capped match has not been repeated.
- [ ] Reach 1,000 fps in the game. The renderer can: an off-screen benchmark of a 60-second Skyline 4v4 at 5120×2880 averaged 1,028 to 1,063 fps in three runs, and 2,936 at 2560×1440. It starts each frame about 0.1 ms before the GPU finishes the last one, which the game does not do yet. Without that, the same benchmark averaged 867 at 5120×2880. The game itself now has a mode without display sync (`--no-sync`, or `Y` while playing), but macOS hands back drawables too slowly to get near that. It draws two evenly spaced frames per refresh: in short fullscreen matches 230 to 238 fps on the built-in 120 Hz screen and 118 on a 60 Hz 6K. The input in each picture was 2 ms old instead of 8 on the first, and 3 instead of 33 on the second. Movement on a second screen, such as a video, makes the built-in stall for up to 25 ms at a time without sync.
- [ ] Repeat under movement, firing and rapid turns for 15 minutes. Track p99 and p99.9 frame intervals, GPU time, misses and input-to-present samples. Test 8 bots and a full 32-player snapshot including the local player. Check that every active player appears: the CLI currently accepts 32 bots but the snapshot has only 31 peer slots.

## Make all eight clients agree about the match

- [ ] Add a competitive ruleset with four locked places per side. Enforce the same weapon choices, scope limits and visibility rules for everyone. Keep unrestricted custom looks and weapons in practice until tested.
- [ ] Record the build, map version and seed, starting state, inputs and authoritative events. Replay through a round reset and compare fingerprints. Find the first divergent tick before building spectator views or training ghosts.
- [ ] Run the scripted fight below with eight clients. Include a one-way outage, a return during play and a tied finish. Reserve the returning player's side and score rather than moving an opponent to fill the gap.

- [x] Send sides, phase, scores and the winner to clients. Each snapshot carries all but the score table, which goes around every nine snapshots (70 ms), so a lost packet needs no repeat. Someone who joins gets the smaller side unless they ask for one, and the kills of someone who leaves stay with theirs. VOPR compares every client's match with the server's on every tick. Server and clients must be the same build.
- [x] Show other people's grenades on a client. The server reports each throw in 15 bytes, repeated until it is confirmed, and the client flies it bounce for bounce to the same blast. VOPR checks that nobody is hurt by a grenade they were not shown.
- [x] Pick spawns deterministically (`systems/respawn.zig`). Nobody returns where somebody stands or where an enemy can see them, if there is another spot. Then the furthest from the nearest enemy wins, up to 20 m, and equally good spots take turns. In simulated matches, 11 of 604 returns were in an enemy's sight, where the fixed order gave 126.
- [x] Cap how far back a shot is checked: 195 ms, where a client could claim up to a second. The claim must also fit the snapshots that the client has confirmed, so someone with a short delay is held to about that delay.
- [x] End a round after ten minutes. Whoever leads wins, and a tie plays on until one side leads. The clock runs only while both sides have players, and every client shows the server's.
- [ ] Add a scripted fight to the loopback soak. Require shield recharge, kills, respawns, victory and reset with 0% and 5% loss. Check both client views against the server. The current random-input soak passed both runs with zero respawns.
- [x] Teach VOPR the offline game: teams, the director, the moving map, victory and round reset (`--match teams`).
- [x] Teach VOPR messy connections: late joins, crashes, outages, returns, damaged and forged packets, up to 31 clients (`--connections messy`).
- [x] Reconnect by itself. After 5 s of silence the game says so, asks for a new place until it gets one, and joins as a new player: fresh spawn, full health. It also waits for a server that is restarting or not started yet.
- [x] Draw the other players on a client, with their dots on the radar and their footsteps. They are shown 16 ms behind the newest news from the server, which hides uneven delivery, and the server checks each shot against that same moment.
- [x] Show the fight on a client: other people's tracers, bullet holes and gunshots, a mark and a sound for your own hits, an arc towards whoever hits you, and who killed whom. The server reports every hit until the client confirms it, so a mark never lies, and only a long outage can lose one. Other people's shots cost no bandwidth: the client fires them again from where it draws their shooter.
- [x] Show your own death on a client: the rifle drops, the view dims, and a bar counts down the four seconds. The client takes its health from the server and never heals or revives itself. VOPR checks each client's deaths against the server's.
- [ ] Keep a returning player's place. The server cannot tell who came back, so kills and deaths start over, and after a one-way outage the old body stands there until it times out.

## Check every arena with VOPR, the seeded match simulator

### One map, everywhere

- [x] Run VOPR on Skyline. All 200 seeds passed.
- [x] Load maps from ZON files, the data format Zig already parses, and select them by name. VOPR does this today (`--map`); the game and server take built-in maps and seeds.
- [x] Play every still map online (`net/map_card.zig`). A client asks the server for its map before it joins, builds the same one, and both compare a hash of the finished map. If the two differ, the client stays out and says so.
- [ ] Change the map between matches without a restart. A process installs one map when it starts, so a client whose server comes back with another map has to be started again. Files from `--map` do not reach the game or its clients yet either.
- [x] Honour each spawn's height. A map gives a spawn one metre above the floor it belongs to, on any storey.

### The map explorer

- [x] Start at every spawn and try walking and jumping with the real movement code. Record everywhere a player can reach. Fail on a way off the map, a sealed spawn or a named zone nobody can reach.
- [ ] Extend the startup bake beyond bounds checks. Validate standing room, support, exits, independent routes, opening sightlines and time to first contact. Reject a sealed spawn and an unreachable catwalk in tests.
- [ ] Bake a bounded route graph from the explorer's result, with zone names and cover points. Prove it on the hand-built arena first. Keep fixed capacities, no post-init allocation and a 128 Hz simulation throughout.

### The VOPR API

- [x] Expose `vopr.run(course, scenario, seed)`, which plays one match and returns the result. A course is a baked map with its explored routes. The command line and `zig build test` call it, and the map search will. A process plays one map, so a search runs one process per map.
- [x] Describe scenarios in ZON with `go_to` and `fight` steps. The file says what must happen and the seed varies the network, player count, routes and timing. Keep the steps to a short fixed list with no loops or conditions, so a failure is easy to read and replay.
- [x] Send bots along explored routes, including high ones and jumps.
- [x] Check positions on every map without anyone writing a scenario: no player leaves the map or enters a wall.
- [x] Report the share of reachable space and the zones visited. Fail a batch that misses a required zone.
- [ ] Add disconnect and full-round steps for the eight-client fight.

A scenario looks like this:

```zig
.{
    .map = "skyline",
    .clients = .{ .min = 2, .max = 7 },
    .steps = .{
        .{ .go_to = "bridge" },
        .{ .fight = .{ .seconds = 10 } },
    },
    .must_visit = .{ "bridge", "underpass" },
}
```

## Generate routes before architecture

- [x] Turn a seeded arena specification (lanes, elevation, cover, connections) into brushes, zones and spawn poses. Reproduce each layout from its version and seed. Reject invalid layouts within a fixed attempt budget. `frag/maps/generate.zig` turns a seed into a plan and a plan into brushes. `frag/ai/drafts.zig` explores each layout with the real movement code, and tries the next one if a player could leave the roof, get stuck, miss a zone or see an enemy spawn from their own. Of 360 seeds, 88% passed with their first layout and none needed more than three of the 16 allowed. A test holds every layout to the color and height rules in `docs/MAP_DESIGN.md`.
- [x] Reward good jumping. Every generated map has a climb from the middle to the bridge that takes about a third of the ramp's time, and a second line of pillars across a plaza or between two lanes. `drafts.leapFault` makes each jump with the real movement code and turns down a layout where one is out of reach or too easy.
- [x] Add lifts (`core/updraft.zig`). A map lists columns of air that carry players, bots and grenades up to a high floor. The rule is part of the shared movement code, so the server, clients, bots and the map explorer agree without a byte on the network. `--map lift_yard` is a small roof to try them on.
- [x] Let people start on any floor, and let a map kill whoever falls off it (`MapDesc.death_below`). The kill goes to whoever hurt them in the three seconds before; falling alone costs a kill, like dying by your own grenade.
- [ ] Finish Aerie (`--map aerie`), a map on three floors in the spirit of Lockout. The plain blocks, the lift and seven jumps over open air stand, and tests make each jump with the real movement code. People still have to judge the jumps, its routes are used unevenly, and sides should swap every round because the ends differ.
- [ ] Give Skyline lines of its own, and have people judge whether the gaps feel right.
- [ ] Generate more than one family of maps. Every layout has three straight lanes between two ends, so they differ in what fills the lanes, not in how the routes connect.
- [ ] Use white structure, grey recesses, yellow arrows and trims on traversal routes, blue and red team ends and contrasting player silhouettes. Keep skyline detail outside combat sightlines. Test the rooftop duel and a second layout with different engagement distances.

### Carve shapes from fields

A field is a formula that says how far any point is from a surface. Carve a tunnel once and use the same edges for rendering, movement and shots.

- [x] Compare baked and live fields in the field lab. Baking won: 0.21 ms against 7.78 ms at 5K.
- [x] Carve a tunnel and windows out of one solid wall in 3D, bake it and make it playable. Edges must stay sharp and thin walls must hold. Shots and sightlines must match what players see, including moving peeks. GPU time must stay within 1–2 ms per frame.
- [x] Add the carved wall to `MapDesc` as a brush, so built-in, file and generated maps can use it.
- [ ] Blend shapes into each other, once a map or an avatar needs it. The exact method below only handles cuts with flat or evenly curved sides; a blend needs a sampled grid.

`geom/carve.zig` keeps the field as the definition of the wall and finds its surface exactly instead of sampling it. Every cut is convex, so the surface is made of flat pieces: split each face where a cut crosses it, then keep the pieces with solid behind them. A 2 cm partition survives and corners stay sharp. Bullets, players and the GPU use the same triangles.

Skyline's service block is the first one: a 13 × 3.6 × 3.1 m wall with a tunnel, a crossing doorway, four windows on each side and a light shaft. Tests check that no edge is open, that shots 1 mm either side of the openings go the right way, and that 60,000 shots from a moving eye match the formula. At 5120×2880 with four bots, alternating runs against the solid block all fell between 0.9 and 2.1 ms with no measurable difference. The two carved brushes take 32 ms to bake at startup and raise Skyline from 3,156 to 13,652 collision triangles.

[Mote](https://github.com/3merillon/mote/tree/bd31d2a4c35c494bd1c3c4315b0c4477aaa15176) samples a density field in blocks and emits surface splats. Borrow its separation of generation from drawing and its independent reference checks. A signed distance field measures clearance; an arbitrary density value only classifies solid and air by sign. Never use the latter as a safe movement step.

`zig build field-lab -Doptimize=ReleaseFast` compares a cut-through arch, curved parapet and box cover from one fixed camera. A 37×37 grid samples one quadrant at 5 cm spacing (5,476 bytes). Mirror and extrude the contour once for both Metal and collision. Keep flat faces exact. This tests a 2D profile, not a general 3D extractor or Mote's splat renderer.

| M2 Max, 16 warmups + 64 timed draws | 1440p GPU median / p99 | 5K GPU median / p99 | Mesh upload |
| --- | --- | --- | --- |
| Angular mesh | 0.182 / 0.189 ms | 0.199 / 0.201 ms | 71,064 B |
| Extracted mesh | 0.193 / 0.200 ms | 0.212 / 0.213 ms | 137,592 B |
| Direct Metal ray marching | 2.06 / 2.11 ms | 7.78 / 7.80 ms | None |

Prefer startup extraction for curved profiles. Each path agreed with all 72,000 sampled collision rays on hit status and depth within 1 cm across both sizes. Tests also check shots 1 mm either side of the arch, standing clearance and a jump into the crown. The timings exclude readback, gameplay and presentation. With 64 samples, p99 is the slowest draw.

Reject openings that change who can see or shoot whom. Compare GPU splats with instanced meshes separately for distant scenery. No GPU readback in simulation.

## Give squads opponents worth practising against

First drill: four humans have to retake Skyline's bridge. Two bots hold crossing angles, one watches the tunnel and one rotates when a teammate calls contact. Reset the same opening until the squad can break it. Then vary the rotation so memorising the script stops working.

- [ ] Give the director a repeatable opening, a fallback and a seed. Run the drill from either end. Keep the map fixed until the squad asks to practise a transition.
- [ ] Limit calls to what a teammate could see or hear. Test a silent flank behind a wall and an old sighting after the player changes direction. Neither should give the bots a live target.
- [ ] Raise difficulty through spacing, coordinated bursts, trades, retreats and regrouping. Compare the current two-shooter cap with human focus fire before using these bots to judge maps.
- [ ] Report time to retake, isolated deaths and trades. Replay the first missed opportunity. Test the counter against a different human squad and feed failures back into the drill.

### Bot foundations

- [x] Pin a player in place while another bot takes the most sheltered route round.
- [ ] Script “hold catwalk” and “flank south.” Test from both sides with blocked paths. Choose visible opponents beyond the host, retreat to recharge and re-engage through ordinary player commands.
- [ ] Start with staggered 8 Hz tactics and 8–16 Hz path updates. Keep aim, movement and shooting at 128 Hz. Cap work per tick and test the busiest tick, not just the average.
- [x] Give simulated bots distinct styles: rusher, flanker and holder (`bench/duel.zig`). They see only what is in front of them, react late, miss more at range and run to cover when hurt.
- [x] Give the same styles to the bots people play against (`frag/ai/tactics.zig`). They take turns to shoot, two at a time, and share where they last saw the player (`frag/ai/squad.zig`).
- [x] Make them fight more like people. Their aim speeds up, overshoots and settles like a hand on a mouse. They watch where someone went out of sight and never know where that person really is, turn to shots and footsteps nearby, dodge without a rhythm, reload in cover and run from a grenade that lands beside them.

## Give the director two distinct jobs

In practice the director coaches the opposing bots and can deliberately attack a weakness. In human 4v4 it controls **only the arena**, even with zero bots. Never use the practice rule that helps a struggling bot team to decide a competitive match.

| Format | Rule to test |
| --- | --- |
| Fixed | Play the same layout throughout. Use this as the baseline for every comparison. |
| Scheduled | Publish the sequence and timing before play. Start with one bridge change and give both teams the same warning. |
| Adaptive | Choose among tested moves using public, side-neutral conditions. Swapping team labels must leave the decision unchanged. Never use the score to help a trailing team. |

- [ ] Test the scheduled bridge first. Check the whole path for trapping, crushing, blocked exits and exposed spawns. Give both teams the same cue if an occupied space delays or cancels a move.
- [ ] Have the server announce the move and its start tick, replicate progress and record each decision for replay. Test riders, grenades, shots past moving cover, late joins and packet loss. Prediction and shot rewind must use the geometry at the relevant tick.
- [ ] Play the same squads on fixed and scheduled Skyline, swap sides and reverse the order. Can each squad explain the cue and name a counterplay? Reject changes that routinely decide a fight before either side can react.
- [ ] Test adaptive rules only after scheduled play passes. Keep new sequences out of ranked play until simulations and human rematches show both sides have viable responses.

### What the practice director can do today

- [x] Run the director on its own thread (`--director`). Twice a second the game hands it a copy of the match and carries out the orders from the last one. It reads how long each person stays in each zone and gives orders that expire. The bots keep their aim, reactions and eyesight. If it is late, the game plays on. A slower thinker, such as a decision model, can take its place.
- [x] Run the bots and the director on the server (`--server --bots 4 --director`). Clients only receive the results.
- [x] Run the bots as one team (`frag/ai/plays.zig`): push, pincer, hold, hunt and regroup. In simulated matches against a player who camps the bridge, the red team went from 0.62 to 0.85 kills per death. Against equal bots it stayed even, partly because only two bots may shoot at one player.
- [x] Move the map during play. An alarm warns for 1.5 seconds, then the pieces slide for 2.5. People and bullet holes ride along, and a move waits rather than crush anyone.
- [x] Make all of Skyline dynamic, offline (`skyline_shifting`). Ten parts, made of 24 pieces, change on their own: the bridge, its barricades, two lifts, a pier, the plaza, the underpass, the tunnel, the service run, the north lane and the screens. The landmark, the ramps and the block around the tunnel stay, so people can still find their way. The director picks among equally good changes at random, anew in every match.
- [x] Try out every layout before the map goes there (`frag/ai/architect.zig`). Two background threads explore it with the real movement code, teach it to the bots and light it, while the match goes on. On an M2 Max that takes about 5 seconds beside a running game, so the map moves 6 seconds after the director asks.
- [x] Add pieces to the map during play and take them away, offline (`geom/addition.zig`). A map keeps eight empty slots in its floor, so nothing is allocated during play, and taking a piece over costs the match under half a millisecond, once. Each new piece goes through the same trial, about 5 seconds, then rises like any other. A refusal says why: no room, too close to a base, someone could leave the map, or someone could get stuck.
- [x] Give the language model tools for that (`frag/ai/mason.zig`): look at a place, propose a piece in words, have it checked, and commit it. It never names a coordinate; the game finds the nearest spot with room. Only a proposal that passed its trial can be built, and a player who wants to build goes first.
- [ ] Find places for larger pieces on Skyline. A 2.2 m ramp or an 8 m bridge almost always lets someone jump over the edge, so the ready-made ones are 1.4 m high and 4.5 m long.
- [x] Let a language model on this machine command the red team (`--adviser HOST:PORT`). It thinks for up to 256 tokens, then picks a play, its places and up to three changes to the map. Every order is checked, and the director picks for itself if none comes.
- [ ] Try a small decision model as commander. These models pick from a list in well under a second, without writing text. Reading only the first token of an untrained Qwen4 took 0.33 s, but its pick changed with the order of the list in 7 of 8 test situations, so it needs training on recorded matches first.
- [ ] Record accepted advice, so a match with an adviser can be replayed.
- [ ] Have people play it and tune it. The five seconds before a flank, the nine before the map moves and the alarm's volume are guesses.

## Judge arenas by the fights they produce

### Build a 4v4 benchmark before searching at scale

Duels cheaply expose a bare lane. They cannot tell us whether a crossfire locks all four opponents in spawn. Keep map scoring separate from VOPR's checks that the game runs correctly.

- [ ] Run full rounds with eight bots under the same movement, damage, respawn and scoring rules as people. Pair each matchup with a side swap. Vary match seeds independently of the layout seed.
- [ ] Cross a coordinated rush, a split push and a patient hold against each other. Compare equally skilled teams for side bias, then give one squad better aim or coordination to test whether skill wins from either end.
- [ ] Measure opening routes, time to contact, trades, spawn traps, recovery after a wipe and how long a team can hold high ground. Compare each transition with the same opening on a fixed map. Report sample counts and uncertainty alongside win rates.
- [ ] Reserve unseen broken maps and harmless variants. Require the benchmark to flag the broken ones without penalising the controls across seeds. Check the perch cases with people before trusting bot rankings.

### Existing team rules and duel experiments

- [ ] Accept structured specifications from people or an external model through the same compiler.
- [x] Put two teams at opposite ends of the map, offline (`sim/teams.zig`). Each side respawns at home, cannot hurt its own and wins on its combined kills. A tie at the limit plays on until one side leads.
- [x] Send the sides to clients, so a server can host teams.
- [x] Let people choose a side online, with `--side` or `T` in the game. A move waits for the next respawn, so it is no way out of a fight, and no side may get more than two players larger. The kills stay with the side they were made for.
- [ ] In casual games only, rebalance when people leave. Keep competitive squads intact.
- [ ] Add a duel mode with sides, so a match can show whether one side of a map wins more.
- [x] Build the scoring and a test for it. `zig build map-score -Doptimize=ReleaseFast` plays duels between every pairing of styles on the arena, Skyline and 14 deliberately broken copies. The broken maps must rank last, or the search would optimize for the wrong thing.
- [x] Teach the duel bots to use cover. Once their shield is gone they run to the nearest place the other player cannot see, heal there, then come back. Every style sidesteps in close fights; when only rushers did, holders lost two fights in three on Skyline.
- [ ] Pass that test. A broken map is caught when it ranks below both built-in maps, overall and for its own fault. Nine of 14 are caught:

| Fault | Caught | Missed |
| --- | --- | --- |
| No cover, or only low cover | All four | |
| A lane that wastes time | All three | |
| Spawns too close or camped | Skyline camped, arena close | Arena camped (overall caught, fairness not), Skyline close |
| A perch over a lane or a door | | All three |

Six of the 14 were built before the bots learned cover and scored once, after bots and limits were final; four of those were caught. Two harmless changes were not marked down. Skyline itself scored 0.62 and 0.76 on two seeds, so a gap smaller than about 0.15 means nothing.

That table is from before melee. With melee, and bots that stay in a fight until their shield is gone, 12 of 14 are caught on one seed; the older bots catch 11 on the same seed. The misses move to the camped arena and its dead end. All three perches are caught, but by less than 0.15, so do not count on it. Pacing fell on every sound map, from 0.73 to 0.43 on the arena, because fewer hurt bots get away: 61% against 68%. The healing limits were chosen for the older bots and need a fresh look, with new broken maps.

With magazines and reloading, 13 of 14 are caught on that seed, all but the watched door, and pacing on the arena is back to 0.50. The dead end passes by less than 0.01, so read this as no worse, not as progress.

With bots that aim, listen and remember more like people, fights end sooner and fewer hurt bots get away: 55% on the arena against 63%. Pacing falls to 0.22 there and 0.17 on Skyline, so compare scores only between maps scored by the same bots. The scoring test still fails, on three checks where it failed on six just before.

Use the score to reject maps with no cover or a useless lane. It cannot yet judge high ground: bots gain little from a perch, and nobody has checked whether people would gain more. Playtest the three perch maps before changing the bots or the limits for them. All 14 maps have now been seen, so new limits need new broken maps.

### Search many maps for good ones

- [x] Generate a map from a seed, then reject bad layouts with the explorer before playing a match. `map-score` and `vopr` accept seeds as map names. Seeds 1 to 16 score 0.33 to 0.61, where Skyline scores 0.59; pacing is almost always the lowest part. Fairness runs from 0.75 to 0.99 although the halves mirror each other. Much of that number is chance, so the search must score a map on several seeds.
- [ ] Start with a reproducible batch of 1,000 layout seeds. Log the generator version, rejection reasons, match seeds, bot policies, transition schedule, elapsed time and games per core-hour. Make interrupted batches resumable.
- [ ] Reject unsafe layouts with the explorer, screen cheap faults with duels, then spend repeated 4v4 matches on promising or uncertain cases. Run VOPR with network faults on finalists. Keep a replay for every unexpected result.
- [ ] Keep the best of each kind, such as tight, open and vertical, then vary those and repeat. One overall score would return many copies of the same map.
- [ ] Give squads finalists and a familiar control without showing scores. Swap ends and ask which map they want to replay and why. Turn exploits the bots missed into new tests. Freeze the chosen layout, rules and transitions for competitive play.

| Score | Question it answers |
| --- | --- |
| Fairness | Does either side win more often? |
| Route balance | Is every route used, and does one dominate? |
| Style balance | Does one way of playing always win? |
| Pacing | How soon is first contact, how far apart are fights, how often do players die just after spawning, and can a hurt player get away to heal? |
| Comebacks | Does the first kill decide the match? |
| Cost | Does the busiest tick stay within budget? |

Duels run without the network, because hosting and lag would bias every balance number. A map takes 11 to 19 seconds for 1,800 two-minute duels on eight cores. Fairness, route balance, style balance and pacing are scored; comebacks and cost are not yet. Fairness is judged at best play: a spot that wins every time decides few fights between bots that choose at random.

## Keep customisation fair and readable

- [ ] Describe an avatar as a short list of shapes. The bots' bodies already work this way, with 65 plates each. Bake it once when the player joins, into memory reserved at startup, so a late join never causes a hitch.
- [ ] Keep the same two hit cylinders for every body. Limit how far shapes can extend past them or fall short, so an avatar can neither hide its hitbox nor mislead a shooter.
- [ ] Keep silhouettes readable and team colours visible. Cap the shape count so a full server stays within the GPU budget.
- [ ] Send the description when a player joins and validate it on the server like any untrusted input.
- [x] Load gun looks from files (`--gun my_gun.zon`). A file lists boxes and rods, colours, the scope's zoom, and where the muzzle, scope, ammo display and front hand are. A part that covers the crosshair is refused. Only its owner sees it and the look never crosses the network. The zoom does help its owner see further; ranked play needs a rule for it. Everyone else sees the standard rifle.
- [x] Add a sniper with its own rules: one shot to the head or two to the body, four rounds, 1.5 seconds between shots. A gun file picks `.rifle` or `.sniper`, the choice travels with every input, and the server applies the damage and the ammo. It holds from the first shot until death.
- [ ] Teach bots the sniper, show others which weapon a player holds, and check the balance with people. Ranked play must also decide who may bring one.
- [x] Give the whole game a second look, picked per layer (`--tron`, or `L` while playing): map, city and sky, players, rifle, and blasts each have their own shader for it (`looks/tron.metal`). It never leaves the player's machine.
- [x] Load a look from a file, so players can write their own (`--look my_look.metal`). It holds up to six short Metal functions, one per layer, and those it leaves out keep their usual colors. The game picks up every save during a match without a pause. A mistake is reported with its line, and the last good version stays. A look can change colors but not shapes or depth. It can still make players stand out more, so ranked play needs a rule for it.
- [ ] Reload a gun file when it is saved, so a player can shape it while looking at it. Then build an editor in the game.
