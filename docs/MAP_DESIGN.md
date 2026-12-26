# Map design language

**A player should be able to read any frag map in one second: white is structure, blue and red are sides, and yellow is the way up.** Skyline is the reference: the rules describe what already works there. This page turns that into rules for hand-made maps, generated maps and moving pieces.

A person can copy Skyline by eye. The generator can only follow a rule that is written down, and so can a language model that designs maps later. When a rule and Skyline disagree, question the rule first.

## Each color has one meaning

| Color | Means | Used on |
| --- | --- | --- |
| White and pale gray | Structure, no message | Walls, floors, ramps, bridges, cover in the middle |
| Blue | Blue's side | Blue's spawn walls and the cover in its half |
| Red | Red's side | Red's spawn walls and the cover in its half |
| Yellow | This way up, or the landmark in the middle | Arrows on ramps, the floor and air of a lift, the edge of a high route, the top of the one landmark |
| Dark gray with a bright visor | A person | Players only, never scenery |

Team color shows where you are on the map, so it must stay on its own half. A piece in the exact middle is white.

Keep yellow rare, because every extra patch weakens the arrows. Caps on cover, walls and roof vents are white. Skyline's small vent caps are the one exception, and they stay.

## Height tells you what you can do

A player is 1.8 m tall, sees from 1.6 m and gains about 1.65 m from a jump. Those three numbers give every object one of four heights:

| Height | Promise to the player |
| --- | --- |
| 1.1 m | Shoot over it, hide behind it when hurt, jump onto it |
| 3 m | Blocks the view, and nobody gets on top, even from low cover. Only a line of pillars leads up there |
| 3.25 to 3.75 m | A high route, always reached by a marked ramp |
| 1.9 m above the highest route | The edge of the map: nobody gets out |

New maps avoid anything between 1.2 and 3 m, except the round pillars below. It looks climbable, and whether it is depends on what stands next to it, which is how players escaped the early generated maps. Skyline has a few walls of 2.2 to 2.7 m. They stay, because the map explorer has checked every spot on it and nobody can get out.

## Good jumpers get shorter ways

**Everyone can walk everywhere that matters, and a player who jumps well gets there sooner.** Each generated map has a climb from the ground in the middle to the bridge: low cover, a pillar, the deck. It takes 1.3 to 2.1 s where the ramp takes 3.9 to 4.8 s (seeds 0 to 11).

- A round white pillar is always a place to land. Nothing else that low is round.
- A gap is as wide as a runner clears who jumps anywhere in the last metre, about a sixth of a second:

| Landing is | Gap, edge to edge | Perfect jump |
| --- | --- | --- |
| 0.5 m lower | 5.5 m | 6.5 m |
| Level | 5 m | 6 m |
| 0.5 m higher | 4.5 m | 5.4 m |
| 1 m higher | 3.75 m | 4.5 m |
| 1.3 m higher | 3.05 m | 3.8 m |

- A miss drops the player to the ground, never off the map or into a pit. A map may instead be built over open air, like Aerie, where a miss is death (`death_below`). Then every place that matters also has a way over solid floor, and bots only take jumps with room to spare.
- Pillars stay unmarked, because yellow is for the way that everyone can take.
- Beside a plaza the climb carries on across it. On other maps a second line runs over the open strip between two lanes.

## A lift is quick, loud and exposed

A lift is a column of air: step in, and it throws you onto a high floor. It takes under a second where a ramp takes three or four. The price is that everyone near hears it, and that you come out in the open with your feet a metre above the floor. Grenades ride it too.

- End the air 1.5 m below the high floor. Riders fly on for 3.4 m, so lower strands them and higher throws them over walls.
- Wall the shaft on every side but the way in. In an open one a quarter of the bots drifted out.
- Keep the edge of the map far from the top, because a rider flies farther than any jump from the ground. The map explorer rejects the map if somebody can get out.
- The game paints the square under it and draws the air in yellow by itself, on every map.

## Every map offers a real choice of routes

- Three lanes link the two ends, each a different kind: open, covered or high.
- The high route is fast and exposed. The covered route is safer and slower.
- You can change lanes in several places, never only at the ends.
- Nobody can see an enemy spawn from their own.
- Both halves mirror each other on ranked maps.
- One landmark stands in the middle, taller than the cover around it, so people can say where they are.

## Shapes repeat, so places become words

Each lane kind keeps one unmistakable shape: an arch over the bridge, a round-topped doorway for the tunnel, a row of archways for the walk, and a freestanding landmark for the plaza. A player who learns "the arch means a bridge" knows it on every map. New lane kinds need a new shape first.

Small detail stays above head height or flat against a wall, so nobody catches on it. What you see is always what stops a shot.

## Moving pieces warn first

Almost any part of a map may move, but the landmark, the ramps and the two ends stay put, so people can still say where they are. An alarm sounds for 1.5 seconds before anything moves, then the pieces slide for 2.5. At most three parts change at once, and the map then rests for at least 8 seconds, or nobody could learn a layout.

A piece is either low enough to stand on or it has a slanted top that slides people off. A tall flat top beside the edge of the roof is a way out. Yellow and dark gray stripes should mark the edge of a piece that can move, so you can spot it before the alarm; those are not drawn yet. A move may open or close a route but must never trap anyone or leave a side with a single way out. Ranked maps do not move.

A piece added during play follows the same rules. It rises from the floor through empty space, never touches where a part could move, and keeps out of both ends. Yellow tops mark steps, as they do everywhere.

## The rules can check themselves

Generated maps are already rejected if a player can escape, get stuck or see an enemy spawn. The generator's own test checks color and height the same way: one yellow landmark, team color only on its own half, nothing but pillars on the ground between 1.2 and 2.9 m. Every planned jump is also made with the real movement code: it must work 0.3 and 0.8 m before the edge, and a wide one must fail 2 m before it.

## Every map is a white rooftop by day, for now

Only the sun's direction varies. Dusk, night or indoor sets can come later under the same color rules.
