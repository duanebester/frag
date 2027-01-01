# frag

**frag is a competitive 4v4 first-person shooter for Apple Silicon Macs.**
On Skyline, the fastest way across the roof is an exposed bridge. Take it
with a teammate covering you, slip underneath, or send two through the
tunnel to catch the other squad looking the wrong way.

The game is built for **four humans against four humans**. You can host a
match on a fixed arena today. The first team to 30 kills wins, or the team
ahead after ten minutes. A tie plays on until one team leads.

| | Play today | Where we're headed |
| --- | --- | --- |
| Practice | A director coordinates bot pushes, pincers and retreats. | Rehearse a bridge retake against four bots, then test it against another squad. |
| Moving arenas | Offline, ten parts of Skyline can rise, sink or slide during a fight. | A neutral director warns both human teams before a change so each can plan a response. |
| Map discovery | Share a rooftop by seed, simulate matches and score bot duels. | Play thousands of layouts with simulated 4v4 squads. Let people choose which finalists deserve a rematch. |

The [competitive roadmap](docs/ROADMAP.md) starts with eight people on
fixed Skyline. Underneath is a custom **Zig and Metal** engine with a
128 Hz simulation, client prediction, lag compensation and no third-party
libraries. The same geometry draws the wall and stops the shot.

---

## Requirements

- **Apple Silicon Mac** (M1 or newer). The build is hard-pinned to
  `aarch64-macos`; `zig build ios-device` also builds the game for an
  iPhone, and there is no other target.
- **macOS** with a current **Xcode** (or Command Line Tools) SDK — the
  build resolves Apple frameworks via `xcrun --show-sdk-path`.
- **Zig 0.17.1** (see `.minimum_zig_version` in `build.zig.zon`).

There is nothing else to install. `build.zig.zon` has no `.dependencies`
block, by design.

---

## One engine, two games

This repository holds two games on one engine:

| Game | Mac | iPhone | Entry point | Its own code |
| --- | --- | --- | --- | --- |
| frag | `zig build run` | `zig build ios-device` | `src/main.zig` | `src/frag/` |
| Hog Hunt | `zig build hunt` | `zig build ios-hunt` | `src/hunt.zig` | `src/hunt/` |

A game tells the engine what its characters, its world and its matches are like
(`src/engine/game.zig`). The engine never imports a game, and `zig build test`
checks that.

---

## Build & run

### Play 4v4 on a LAN

Use the same build on every Mac. Start one dedicated server. It runs the
match without taking a player slot on either team.

```sh
zig build server -Doptimize=ReleaseFast -- --map skyline
```

Each player runs one of these commands. Replace `192.168.1.20` with the
server's LAN address. Have one player from each side join in turn until
there are four per team. The server limits uneven teams but does not lock
the rosters at four.

```sh
zig build run -Doptimize=ReleaseFast -- --client 192.168.1.20:24816 --side blue
zig build run -Doptimize=ReleaseFast -- --client 192.168.1.20:24816 --side red
```

### Practise against bots

To play against a directed squad with friends, one player hosts the blue
team in the game window. Three others join blue with the client command
above. The four red bots run on the host. The arena stays fixed online.

```sh
zig build run -Doptimize=ReleaseFast -- --server --map skyline --bots 4 --director
```

### Play locally

```sh
# Debug build, four against four on Skyline by default
zig build run

# Optimized build (recommended for anything perf-related)
zig build run -Doptimize=ReleaseFast

# Four against four on Skyline: you and three blue bots against four red.
# N switches between night vision, thermal and your own eyes
zig build run -Doptimize=ReleaseFast -- --skyline --windowed

# Hunt a herd of hogs on a farm, in a marsh and in the snow, from day into the
# night: N switches between a flashlight, night vision, thermal and your own eyes
zig build hunt -Doptimize=ReleaseFast

# The same, and up to eight people on your network can join
zig build hunt -Doptimize=ReleaseFast -- --server

# Explore Skyline alone
zig build run -Doptimize=ReleaseFast -- --skyline --windowed --bots 0

# Fight on a Skyline that rearranges itself: ten parts rise, sink and slide
zig build run -Doptimize=ReleaseFast -- --director --windowed

# In that match, B adds a piece where you look, V picks its shape (cover, wall,
# steps, ramp or bridge) and X takes away an added piece you look at

# Four against four on a new rooftop; it prints the seed, so you can play it again
zig build run -Doptimize=ReleaseFast -- --map random --windowed

# Hold another gun: a built-in one, or your own .zon file. This one is a sniper
zig build run -Doptimize=ReleaseFast -- --gun fix --windowed

# Color the game your own way: edit the copy while you play and save it
cp src/looks/noir.metal my_look.metal
zig build run -Doptimize=ReleaseFast -- --look my_look.metal --windowed

# Print notes while you play: frame times, the director's orders, the network.
# A Debug build always does, a release build only with -Dlog
zig build run -Doptimize=ReleaseFast -Dlog -- --director --windowed

# Run the test suite (also enforces the source-tree layer DAG)
zig build test
```

### Play on an iPhone

It needs iOS 18 or newer, full Xcode, and a provisioning profile that covers
`com.duanebester.frag` and your phone. There is no simulator build, because
the simulator's Metal has no tile shaders.

1. Turn on Developer Mode on the phone, connect it and unlock it.
2. Get the profile: sign in under Xcode → Settings → Accounts, then build any
   iOS app with that bundle ID for the phone with automatic signing. The
   profile is `embedded.mobileprovision` inside the built app. With a free
   Apple account it lasts seven days.
3. Build, install and start the game. `xcrun devicectl list devices` shows the
   phone's identifier. Flags after `--` work as on the Mac.

```sh
zig build ios-device -Doptimize=ReleaseFast -Dios-profile=/path/to/embedded.mobileprovision -Dios-device-id=<id>
```

If iOS refuses to open it the first time, trust the developer on the phone
under Settings → General → VPN & Device Management.

The left thumb walks: a stick appears where it lands. Any other finger aims,
also while it holds a button, so the thumb that fires can follow a target.

`zig build ios-hunt` takes the same flags and installs the hog hunt as an app
of its own beside frag. Its bundle ID ends in `.fraghunt`, so it needs a
profile of its own. In the hunt, turning or tilting the phone aims as well:

- Drag on the open part of the right side to turn further than your arms do.
  The phone does not aim while that thumb is down, so swing it back to where it
  is comfortable and then lift the thumb.
- JUMP gets you out of the way of a charging hog.
- LOAD reloads early. An empty gun does it by itself.
- A thumb on FIRE does not stop the phone from aiming.
- A hard tap on the left or right side of the phone switches between bare eyes,
  a flashlight, night vision and thermal. Thermal finds hogs in the dark, but its
  picture is about a fifth of a second late and the crosshair is not, so hold
  still, or aim ahead of a hog that runs.
- A hard tap on its upper or lower edge changes between your two guns, at first
  the honey badger and the sniper. On a Mac, Q does.
- The gear in the upper left corner opens the settings, and the `i` in the upper
  right shows the score while you hold it.
- Flicking the phone's right side away from you swings the gun, like F on a Mac.
- A shot that narrowly misses a hog bends slightly onto it. To turn that off,
  open Settings → Apps → Hog Hunt → Aim help. A Mac never does it, and neither
  does a phone that joined somebody else's game.
- The phone taps when you hit a hog, thuds when you kill one and jolts hard when
  one gores you.

### Settings in the hunt

Tap the gear on an iPhone, or press `,` on a Mac. Offline, and while nobody has
joined your game, the hunt waits until you close the panel. With others in it, it
goes on.

- Level, 1 to 12. The one you pick starts when you close the panel, for your
  guests too, and the herd learns nothing from the one you left. Guests cannot
  pick.
- Sensitivity, for the mouse and for the thumb and the phone.
- Tilt to aim, only on an iPhone. Off, only your thumb aims. Taps on the phone and
  the flick still work.
- The two guns you carry, out of honey badger, sniper and pistol. The pistol holds
  twelve rounds.
- Suppressor, on whichever gun you hold. Off at first. A loud shot frightens every
  hog within five metres of the bullet and sends the herd into cover, which also
  keeps it off the farm. A suppressed one frightens only those within a metre and a
  half, so the others stay in the open and go on wrecking. It hits just as hard.
  A hog that a suppressed shot wounds cannot tell where you are: it runs off
  anywhere, and does not come for you unless you are within 16 metres. Everybody
  gets one suppressor for each day of four levels, and it muffles 60 shots. The line at the
  bottom shows how many are left, so save some for the night.
- Flashlight. Off, N and the side tap skip it.

People with different versions of the app can hunt together as long as both
versions play by the same rules. If they do not, the app says who has to update
before anybody joins. The very first versions have no such check, and need the
update.

### Hunting together

On an iPhone the app opens with a choice: start a game, or join one that
somebody on the same Wi-Fi has started. iOS asks once whether the app may use the
local network, and without that nobody finds anybody. Whoever starts the game
runs the herd for up to eight guests. All of you defend one farm, but watch your
fire: shots and swings hurt other hunters too, and killing one costs you a kill.
Hogs run from whoever shoots at them loudly and pay less heed to a hunter with a
suppressor, so one of you can drive them to the other.
You may join in the middle of a level.

A game lasts as long as its host's app is in front. Guests wait while it is not,
and join again by themselves. To leave, or to choose again, close the app.

A Mac hosts with `--server`, and iPhones see it like any other game. It joins with
`--client HOST:PORT`.

### Hog Hunt's flags

`zig build hunt` forwards what follows `--`. Without `--server` or `--client`
the hunt is offline. It is always on its own maps. It starts with eight hogs, or
fewer with `--bots N`, and on the first level, or on another with `--level N`. A
level lasts up to 12 minutes. The first starts by day, the second in the
afternoon, the third at sunset and the fourth at night. The fifth is the next
morning, and after the twelfth the hunt starts over at the first. Hold the `i`
on an iPhone or Tab on a Mac to see which level it is. Levels 1 to 4 are on the
farm. Levels 5 to 8 are in a marsh, with reeds for wheat, creeks for the mown
lanes and a fishing camp to guard. Levels 9 to 12 are at a logging camp in the
mountains, with frosted grass, straighter lanes of snow, and boulders for bales.
It snows there when it would rain elsewhere. All three play by the same rules,
and neither water nor snow slows anybody. The flashlight shows things in their
own colors, but only ahead of you and up to about 40 m, and nobody else sees it.

Levels 1 to 3, 5 to 7 and 9 to 11 are trails that you walk instead of a farm
that you guard. Each has four stretches. Three are fights on foot: hogs waiting
in the wheat, the reeds or the grass beside the track, a farm or a camp that is
being raided, and hogs in the creeks or lanes that the track crosses. The order
changes from trail to trail, none has fewer hogs than the one before, and all
end with a last stand. Levels 1 to 3 cross farm and marsh, 5 to 7 stay in the
marsh and 9 to 11 in the snow. The last of each three runs from sunset into the
night. The first three stretches have a gate at the far end. Walk up to it and
the next stretch takes this one's place at once. It is made up at that moment
and depends on how you did: a hog fewer if somebody died, a hog more if you
crossed unhurt in under 30 seconds. You need not shoot the hogs on the way, but
those on the last stretch you do. All hunters together have three deaths, and
the one who dies starts the stretch again. Half the farm or camp still standing
when you leave it gives a lost one back. The gate opens when every living hunter
is there, or 20 seconds after the first. The 12 minutes are for the whole trail.

From the second level on the weather changes too: a level may stay clear, cloud
over, turn foggy or rain, and that may start or pass while you play. It is the
same for everybody in a game. Fog hides the far lanes from your eyes, but not
from thermal. Bushes hide hogs from you and stop no shots.

You hold the `honey_badger` unless `--gun` names another. It fires for as long
as you hold the trigger, and 36 rounds last about three seconds. There are no
grenades and no radar. `--look`, `--screen`, `--windowed` and `--no-sync` work
as below.

Hogs are pests. Eight things stand in the lanes: crates, troughs, beehives and
pumpkins, in the marsh crates, boats, racks of fish and barrels, and in the snow
crates, sleds, woodpiles and tents. The herd wins the level when it has wrecked
five of them. You win when you have shot every hog, or if the farm still stands
when time runs out. Hogs come in several sizes. One round to the head kills any
of them but the boss, and so do two to the body, from any gun. After the first a
hog limps at half your speed. A hog you shoot stays dead until the next level,
and the last one comes for you instead of hiding. Every level is a new field,
made up while the scoreboard is showing.

The last level of each day, the 4th, 8th and 12th, has a boss hog. It is larger
than any other, black with a white ridge and long tusks, and its health shows at
the top of the screen. It does not hide or limp, and it never rests. It rams a
good twice, each time as hard as two others, and then charges you, up the
stand's ramp too. After that it is another good's turn. On foot it comes for you
from 30 m away. Four hits from its tusks kill you. Its hide stops most of a
bullet, so aim for the head. Five rounds there from the sniper kill it, 20 from
the pistol or 39 from the honey badger. To the body it takes about three times
as many.

Win all 12 levels, in any order, and the dead come back. Level 13 is a foggy night
on the farm with eight zombies that leave the farm alone and only want you. They
are a little slower than a hog that charges, but all of them come at once, and
they get faster each time they die. Each has to die three times: it lies there for
four seconds, and then its pieces find each other again. One round to the head is
a death, while the body takes six from the honey badger. The dead are cold, so
thermal hardly shows them. Four hits kill you, and the level is lost
with your second death, or the third of all of you together if you are not alone.
The result of each level says how many you have won, and that is kept in
`herd.zon` too. You need not wait for that: level 13 can be chosen in the settings
like any other, and on a Mac `--level 13` starts there at once.

The herd learns from the hogs you shoot, and one more lesson every two
minutes. After the first it hides behind the bales while you fire, and after
the second it raids the farm. After the third it also gathers out of your sight
and charges up the stand's ramp. Three hogs charge at a time and four raid, or
up to six once the herd is experienced. The others stay hidden. Eight hits from
their tusks kill you, and then nobody guards the farm.

On foot you are the prey. A hog that you walk up to turns on you, faster than
you can back away, and up to two more come to help it. On an iPhone it is only
one more, and they are slower. Before any charge a hog squeals and stands with its
head down for a moment, so turn to the side you hear it on. While you are off the
stand the others go for the farm.

The row of bars at the bottom is the farm, from west to east. A bar turns orange
while hogs ram that good, and red once it is wrecked. The good itself then has a
bar over it, or an orange arc says where to turn.

It takes what it learned into the next level: what it knows how to do, and what
raids and charges on each side gained and cost. That is kept in
`~/Library/Application Support/frag/herd.zon`. Delete the file for a naive herd.

`--adviser HOST:PORT` lets a local language model lead the herd, over the chat
protocol `llama-server` speaks. It picks when to hide, raid, gather and charge,
and on which side, but only among what the herd has learned. After each level it
writes itself a short plan, which it reads on the next. When it is slow or
missing, the herd leads itself from the same record, as it always does on an
iPhone. Build with `-Dlog` to see each order, the model's reasons and its plans.

```sh
zig build hunt -Doptimize=ReleaseFast -Dlog -- --adviser 127.0.0.1:8001
```

### Command-line flags

frag accepts a small set of flags (everything after `--` is forwarded
by `zig build run`):

```
frag [--offline | --server [PORT] | --client HOST:PORT] [--loss FRACTION] [--bots N] [--teammates N]
     [--side blue|red] [--map NAME | --map SEED | --skyline] [--gun NAME | --gun FILE]
     [--director] [--adviser HOST:PORT] [--drill PLACES] [--windowed]
     [--screen N] [--no-sync] [--look NAME | --look FILE | --tron]

  --map NAME           play another map, or serve it to the people who join:
                       skyline_shifting (offline only, because it moves),
                       aerie (three floors over open air, where falling
                       kills), lift_yard (a small roof with two lifts), or a
                       map from the scoring test, such as sniper_perch,
                       sky_perch or watched_door
  --map SEED           play or serve the generated rooftop with that
                       number. The same number always gives the same map;
                       random picks a new one
  --skyline            the default map, by name
  --gun NAME           hold battle_rifle (the default), carbine, honey_badger
                       or fix, a sniper rifle with a 10× scope: one shot
                       to the head or two to the body, four rounds
  --gun FILE           hold the gun described in a .zon file. Copy
                       src/guns/battle_rifle.zon to start one. Only you see
                       it, in any mode. It shoots like the battle rifle, or
                       like the sniper with .shoots = .sniper. It may set
                       its own scope zoom, up to 12×
  --director           let a director run the red bots as one team, offline
                       or on a server: they gather, then push, pincer, hold
                       or regroup together. It thinks on its own thread.
                       Offline it plays
                       skyline_shifting, where it also changes ten parts of
                       the map during the match, unless --map says otherwise.
                       There you can also build: B adds, V picks the shape,
                       X removes. Up to eight pieces stand at once
  --adviser HOST:PORT  let a local language model command the red team, over
                       the chat protocol llama-server speaks. It thinks
                       briefly, then picks the next team play and may change
                       up to three parts of the map. Offline on
                       skyline_shifting it can also add and remove pieces:
                       it looks at a place, proposes a piece, has it checked
                       and commits it. Build with -Dlog to see each step.
                       Turns the director on, which checks and runs each
                       play, and picks its own when the model is slow or
                       missing
  --drill PLACES       the bots walk this path together, over and over, and
                       shoot nobody: --drill bridge,tunnel,plaza. The
                       terminal prints when each one arrived. Offline only
  --windowed           stay in a window instead of going fullscreen
  --screen N           open on that screen. 1 has the menu bar; a number
                       that is not connected lists them all
  --no-sync            draw two frames per refresh of the screen and show
                       them at once. Aiming reaches the screen sooner,
                       but the picture can tear. Y switches in the game
  --look NAME          start in another look: tron (black glass, neon edges),
                       noir (black and white, but for the teams), zenith
                       (white concrete and blue shadows), sumi (ink and
                       winter mist), sumi-harvest (flat facets and a
                       cut-paper sky in Sumi's colors) or day+ (the usual
                       day with real surfaces, air and highlights).
                       L switches looks while playing. Only you see it
  --look FILE          start in the look described in a .metal file. Copy
                       src/looks/noir.metal to start one. Save it while
                       playing and the game changes at once
  --tron               the same as --look tron
  --offline            single-player (default)
  --server [PORT]      listen on UDP/IPv4 (default port)
  --client HOST:PORT   connect to a server (IPv4 dotted-decimal). Waits for
                       one that is not up yet, and reconnects by itself
  --loss FRACTION      synthetic send-side packet loss in [0.0, 1.0]
  --bots N             spawn N AI bots, offline (0–32) or on a server
                       (0–30, taken from the client slots). A client never
                       runs bots; it sees them as players
  --teammates N        N bots on your side: offline 3 by default on Skyline,
                       0 elsewhere. With any, there are two teams: each
                       spawns at its own end, you and your shots pass
                       through teammates but not through enemies,
                       and the first side to 30 kills wins, or whoever
                       leads after ten minutes. If that is a tie, they play
                       on until one side leads. The clock runs only while
                       both sides have players. A server
                       always has two teams: its own player is blue, --bots
                       are red, --teammates blue, and whoever joins gets the
                       smaller side unless they choose one
  --side blue|red      the side you want online, as a client or a server.
                       You get it unless it would then have over two players
                       more than the other. T changes your mind in the game
```

Examples:

```sh
zig build run -- --bots 8                 # offline deathmatch vs 8 bots
zig build run -- --server                 # host a LAN server
zig build run -- --server --bots 4 --teammates 1  # you and a bot, against four
zig build run -- --client 192.168.1.10:0  # connect to a server
zig build run -- --client 192.168.1.10:24816 --side red  # join the red side
zig build run -- --server --loss 0.05     # host with 5% synthetic loss
```

A bad flag prints a usage hint and exits before touching Metal or AppKit.

### Controls

| Input            | Action                          |
| ---------------- | ------------------------------- |
| `W` `A` `S` `D`  | Move                            |
| Mouse            | Look (yaw / pitch)              |
| Space            | Jump                            |
| Left mouse       | Fire a three-round burst, or one shot with the sniper |
| Mouse wheel click | Scope on or off: 2× zoom (10× on `fix`), slower look |
| Right mouse or `G` | Throw a grenade, two per life |
| `F`              | Melee, with a short lunge       |
| `R`              | Reload; an empty rifle reloads by itself |
| `L`              | Switch between the day look and the other one (Tron unless `--look`) |
| `Y`              | Display sync on or off, to compare tearing with input delay |
| `T`              | Online: switch sides at your next respawn; again to stay |
| `-` / `=`        | Mouse sensitivity down or up; hold to keep going |
| `Tab` (hold)     | Score, time left, players, kill feed and frame times |
| `Esc` / `Cmd+Q`  | Quit                            |

Sensitivity and the hunt's other settings are kept in `~/Library/Application Support/frag/settings.zon`,
with a sensitivity from 0.1 to 10 where 1 is the usual. You can edit the file while the game is
closed.

### Display sync

Display sync is on by default: each frame waits for the screen's next refresh,
so the picture never tears. Press `Y` in a match to turn it off or on, or start
with `--no-sync`. The game does not remember the choice.

Without sync, the game draws two evenly spaced frames per refresh and your aim
reaches the screen sooner. In 12 to 20-second fullscreen matches on an M2 Max,
with nothing moving on the other screen:

| Screen           | Frames per second, sync on → off | Age of the input in each picture |
| ---------------- | -------------------------------- | -------------------------------- |
| Built-in, 120 Hz | 120 → 230–238                    | 8 → 2 ms                         |
| 6K, 60 Hz        | 60 → 118                         | 33 → 3 ms                        |

A 60 Hz screen gains the most. The price is possible tearing, a sideways break
in the picture during fast turns, though it is hard to spot.

Leave sync on if something moves on a second screen, such as a video. Without
sync, a small moving window on the 6K cut the built-in screen from about 235 to
60 frames per second, with pauses of 25 ms. With sync it stayed at 120.

Key codes are keyed to physical key position (`[NSEvent keyCode]`), so they
are layout-independent.

---

## What's in the box

A walk through the source tree (`src/`):

| Layer         | Path             | What lives there                                                                 |
| ------------- | ---------------- | -------------------------------------------------------------------------------- |
| **Core**      | `src/core/`      | math, transforms, fixed pools, static BVH, capsule/frustum, mesh, RNG, snapshot, sentinel allocator |
| **Platform**  | `src/platform/`  | hand-rolled `objc_msgSend` glue, Metal, Cocoa, IOHID input, CoreAudio, display link, UDP sockets |
| **Jobs**      | `src/jobs/`      | work-stealing deques, fibers, atomic-counter sync, worker pool                   |
| **ECS**       | `src/ecs/`       | archetype ECS with SoA chunks                                                    |
| **Geometry**  | `src/geom/`      | comptime geometry generators, per-vertex AO bake, bot/figure proxies             |
| **Maps**      | `src/maps/`      | the map being played, how a rooftop is drawn and lit, and fixed test fixtures    |
| **Sim**       | `src/sim/`       | 128 Hz tick driver, physics (AABB sweep, capsule-vs-mesh), weapons, health, decal/tracer/spark rings, broadphase, history rings, replay |
| **Graphics**  | `src/gfx/`       | tiny render graph, pipelines, camera, HUD (system font, baked at startup), FX, peer proxies, night vision and thermal, GPU timers |
| **Audio**     | `src/audio/`     | comptime synth, mixer, SPSC event ring, sound table                              |
| **Net**       | `src/net/`       | UDP transport, connection table, handshake, snapshot delta encode/decode, baseline + history rings, client prediction, reconciliation, quantisation |
| **Telemetry** | `src/telemetry/` | frame/GPU/pass stats, hitch counter, latency stats                               |
| **Engine**    | `src/engine/`    | frame loop + diagnostics; `src/engine.zig` ties everything together              |
| **Looks**     | `src/looks/`     | restyled shaders that either game can wear                                       |
| **frag**      | `src/frag/`      | frag as a game: its maps and generator, the bots and their squad, the director on its own thread, its team plays, a language model as commander, building during play |
| **Hog Hunt**  | `src/hunt/`      | the hunt as a game: the herd and its mind, the farm, the fields, the weather     |
| **Benches**   | `src/bench/`     | the headless soak/stress harnesses (see below)                                   |

The overall dependency shape is a strict layer DAG — lower layers never
import higher ones, and `zig build check-layers` (folded into `zig build
test`) fails the build if that invariant is ever broken.

```mermaid
graph TD
    frag[frag]:::accent0 --> engine[engine]:::accent0
    hunt[hunt]:::accent0 --> engine
    engine --> gfx[gfx]:::accent1
    engine --> net[net]:::accent1
    engine --> telemetry[telemetry]:::accent1
    gfx --> sim[sim]:::accent2
    net --> sim
    sim --> geom[geom]:::accent3
    sim --> ecs[ecs]:::accent3
    sim --> audio[audio]:::accent3
    geom --> maps[maps]:::accent3
    bench --> jobs[jobs]:::accent4
    jobs --> platform[platform]:::accent5
    gfx --> platform
    net --> platform
    audio --> platform
    sim --> core[core]:::accent6
    platform --> core
```

---

## Simulate a match

VOPR explores an arena, then plays seeded matches without a window. Its online
mode exercises the real network code over a simulated connection. Team mode runs
the offline director and moving geometry. Hunt mode plays the hog hunt with up
to four people whose games crash and lose the host, often just as a field
changes. It then checks that every guest is in the host's hunt, down to the
walls and the words on the screen. The separate `map-score` tool compares bot
duels. A passing simulation tells you the rules held, not whether a team of four
can break a spawn trap.

```sh
# Replay a 4v4 on shifting Skyline with a fixed match seed
zig build vopr -Doptimize=ReleaseSafe -- --match teams --seed 1234 --ticks 15360

# Exercise disconnects and returns on the rooftop generated from seed 42
zig build vopr -Doptimize=ReleaseSafe -- --map 42 --connections messy --seed 1234

# Crowd people together among low steps, where enemies could sink into each other
zig build vopr -Doptimize=ReleaseSafe -- --scenario scenarios/step_fight.zon

# Hunt together on random levels while people crash, drop out and come back
zig build vopr -Doptimize=ReleaseSafe -- --match hunt --seeds 32

# Compare reference arenas with deliberately broken variants
zig build map-score -Doptimize=ReleaseFast
```

## Performance tooling

```sh
zig build bench      -Doptimize=ReleaseFast   # parallel_for job-system benchmark
zig build bot-soak   -Doptimize=ReleaseFast   # 8-bot LAN deathmatch soak (+ CSV)
zig build stress     -Doptimize=ReleaseFast   # offscreen render scaling sweep
zig build latency    -Doptimize=ReleaseFast   # deterministic click-to-photon model
zig build vopr       -Doptimize=ReleaseSafe   # seeded simulated matches; a failing seed replays exactly
zig build perf-gate  -Doptimize=ReleaseFast   # runs the above and FAILS on regression
```

`perf-gate` is the enforcement layer: each bench folds its results into a
verdict and exits non-zero if any gated row regresses past its target, so a
regression turns CI red rather than silently rotting.

Run `zig build field-lab -Doptimize=ReleaseFast` separately to compare a
parametric mesh, an extracted field mesh and direct Metal ray marching at
1440p and 5K. Pass `-- <existing-directory>` to save six raw BGRA8 images
with dimensions in their filenames. The lab checks color against the parametric
mesh and samples depth against collision rays outside the timed draws.
The [roadmap](docs/ROADMAP.md#carve-shapes-from-fields) has the results.

### Budget (targets for v1 on M-series Pro/Max)

| Metric                                       | Target        |
| -------------------------------------------- | ------------- |
| Frame at ProMotion 120 Hz                    | 8.33 ms total |
| GPU per frame                                | < 2 ms        |
| CPU sim (16 players + projectiles + AI bots) | < 2 ms        |
| CPU render submission                        | < 0.5 ms      |
| Click-to-photon (NSEvent path, v1)           | < 50 ms       |
| Triangles drawn                              | 30k–80k       |
| Draw calls                                   | 50–150        |
| Allocations after init                       | 0 (asserted)  |
| Cold start to first frame                    | < 200 ms      |

The "0 allocations after init" target has a runtime witness: a sentinel
allocator (`src/core/arena.zig`) aborts the process on any alloc/free once
the engine is armed.

---

## Design pillars

These are the load-bearing decisions. The engineering rules that govern every
line live in [`CLAUDE.md`](CLAUDE.md).

- **Apple Silicon only**, on the Mac and the iPhone. One GPU family, ruthless
  focus. TBDR fits the workload.
- **Metal directly**, via hand-rolled `objc_msgSend` glue. No abstraction
  layer.
- **Zero third-party libraries.** Zig + system frameworks, full stop.
- **Geometry only** — solid color per surface, no textures, materials, or
  asset importers. It all fits in tile memory.
- **Startup-triangulated maps**; BVH + per-vertex AO baked once at init
  into fixed pools.
- **Comptime-generated audio** — square waves + noise envelopes embedded as
  `const [N]i16`.
- **Static allocation only after init**, asserted at runtime.
- **Bit-deterministic simulation** at a fixed 128 Hz tick — the precondition
  for client prediction and lag compensation.
- **Cocoa display link on the main thread** drives simulation and render
  submission. Only the parallel benchmark and tests start job workers.

### What `frag` deliberately does **not** build

No texture/material/PBR system, no GLTF/OBJ importers, no skeletal animation,
no virtual texturing or Nanite-style clustering, no GPU-driven culling, no
GI/probe systems, no bindless argument buffers, no upscaling, no hot-reload
or scripting or editor, and nothing outside Apple's platforms.

---

## Documentation

- [`CLAUDE.md`](CLAUDE.md) — the 24 engineering rules every line of `frag`
  obeys (static allocation, assertion density, hard caps, 70-line functions,
  explicit control flow, naming discipline, …).
- [`docs/ROADMAP.md`](docs/ROADMAP.md) — the vision, what works and what comes
  next.
- [`docs/MAP_DESIGN.md`](docs/MAP_DESIGN.md) — the colors, heights and jumps
  that every map follows.
- [`docs/PITFALLS.md`](docs/PITFALLS.md) — what you cannot guess from the code.

---

## License

`frag` is licensed under the [Apache License 2.0](LICENSE).
