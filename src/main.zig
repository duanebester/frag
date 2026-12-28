//! Entry point for frag.
//!
//! Phase 1 wired `std.process.Init` ("juicy main") into the engine.
//! Phase 2 adds the sentinel allocator (`core/arena.zig`): every alloc/free after
//! `Engine.initInPlace` returns trips a panic with context. Phase 1's
//! "zero allocations after init" gate now has a runtime witness.
//!
//! Phase 8 Pass 8.6 wires argv into a `cli.Config` that selects the
//! offline / server / client network role. Parsing happens before
//! `Engine.initInPlace` so a bad flag prints a usage hint and exits
//! without touching Metal / AppKit.
//!
//! Threading: this function runs on thread 0, which is exactly where
//! AppKit needs to live. The engine's
//! `run()` method is the Cocoa pump.

const std = @import("std");
const assert = std.debug.assert;

const arena = @import("core/arena.zig");
const choice = @import("map_choice.zig");
const engine = @import("engine.zig");
const guns = @import("guns/guns.zig");
const limits = @import("limits.zig");
const looks = @import("gfx/look.zig");
const map_bake = @import("geom/bake.zig");
const map_card = @import("net/map_card.zig");
const maps = @import("maps/maps.zig");
const net_cli = @import("net/cli.zig");
const rifle = @import("geom/rifle.zig");
const settings = @import("game/settings.zig");
const socket = @import("platform/socket.zig");

/// Default AI bot population for a plain offline launch (no `--bots`
/// flag). The arena is populated the moment
/// you run `zig build run` with no arguments.
///
/// A server gets them only with `--director`, which needs someone to
/// lead; a client never does. Set this to `0` (or comment out the override block
/// in `main`) to restore pure single-player on a flagless launch; an
/// explicit `--bots N` always wins regardless of this value.
const BOTS_DEFAULT: u32 = 4;
/// On Skyline the player joins these against the bots: four a side.
const SKYLINE_TEAMMATES_DEFAULT: u32 = 3;

pub fn main(init: std.process.Init) !void {
    // Parse argv first so a bad flag fails fast without firing up
    // the engine. `init.minimal.args.toSlice(arena)` uses the
    // init-time arena, not the gpa — perfect for transient strings
    // we don't need post-init.
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var net_config = net_cli.parseArgs(args) catch |err| {
        printNetCliUsage(args, err);
        return err;
    };

    if (net_config.director and net_config.mode == .offline and net_config.map == null) net_config.map = "skyline_shifting";
    // Nobody can pass a flag to an app they open from the home screen.
    if (net_config.map == null) net_config.map = @import("build_options").map;
    const map = (try chooseMap(init.gpa, init.arena.allocator(), &net_config)).desc;

    if (maps.isHunt(map)) try fillHunt(&net_config);

    const gun = try loadGun(init.io, init.gpa, init.arena.allocator(), net_config.gun orelse guns.named[0].name);

    if (net_config.look) |name| try checkLook(init.io, name);

    try fillTeams(&net_config, map);

    const home = init.environ_map.get("HOME") orelse "";
    const saved: settings.Settings = if (home.len > 0) try settings.load(init.io, init.gpa, init.arena.allocator(), home) else .{};

    // Wrap `init.gpa` in a sentinel that traps post-init allocations.
    // We don't store the sentinel inside `Engine` because the engine
    // is itself heap-allocated *through* the sentinel's allocator —
    // the wrapper has to outlive every allocation made through it,
    // and `main`'s stack is the most natural owner.
    var sentinel: arena.Sentinel = undefined;
    sentinel.initInPlace(init.gpa);
    const gpa = sentinel.allocator();

    const eng = try gpa.create(engine.Engine);
    defer gpa.destroy(eng);

    var game: Game = .{ .engine = eng, .sentinel = &sentinel, .io = init.io, .net_config = net_config, .map = map, .gun = &gun, .saved = &saved };
    // An iPhone has no window yet. UIKit calls back once it does, and this
    // stack stays underneath, because `launch` never returns.
    if (engine.on_phone) @import("platform/uikit.zig").launch(.{ .context = &game, .start = startOnPhone });
    try start(&game);
    // Note: `engine.deinit` is called *after* the disarm below; we
    // can't `defer` it ahead of `sentinel.armed = false` because
    // teardown frees memory and a still-armed sentinel would abort.

    // Disarm before any teardown frees runs. Tearing the engine
    // down is the inverse of init: we *want* to free what we allocated.
    sentinel.armed = false;
    const chosen = engine.currentSettings(eng);
    engine.deinit(eng);
    if (home.len > 0 and !std.meta.eql(chosen, saved)) {
        settings.save(init.io, home, &chosen) catch |err| std.debug.print("warning: cannot save the settings: {s}\n", .{@errorName(err)});
    }
}

/// A hunt starts with one boar and the honey badger, and is offline only:
/// clients would draw and hit people instead of boars.
fn fillHunt(net_config: *net_cli.Config) !void {
    if (net_config.mode != .offline) {
        std.debug.print("error: the hog field only works offline so far\n", .{});
        return error.HuntOnline;
    }
    if (net_config.director or net_config.teammate_count > 0) {
        std.debug.print("error: boars take no orders and no sides; leave out --director, --drill, --adviser and --teammates\n", .{});
        return error.HuntWithTeams;
    }
    if (net_config.bot_count > limits.MAX_HOGS) {
        std.debug.print("error: at most {d} boars on the hog field\n", .{limits.MAX_HOGS});
        return error.TooManyBots;
    }
    if (!net_config.bots_explicit) net_config.bot_count = 1;
    net_config.bots_explicit = true;
    if (net_config.gun == null) net_config.gun = "honey_badger";
    net_config.phone = @import("game/touch.zig").HUNT;
    assert(net_config.bot_count <= limits.MAX_HOGS);
    assert(net_config.gun != null);
}

/// Everything that is settled before there is a window.
const Game = struct {
    engine: *engine.Engine,
    sentinel: *arena.Sentinel,
    io: std.Io,
    net_config: net_cli.Config,
    map: *const map_bake.MapDesc,
    gun: *const rifle.Gun,
    saved: *const settings.Settings,
};

/// Build the engine and run it: on a Mac until the player quits.
fn start(game: *const Game) !void {
    try engine.initInPlace(game.engine, game.sentinel.allocator(), game.io, game.net_config, game.map, game.gun);
    engine.useSettings(game.engine, game.saved);

    // From here on, any alloc/free through the sentinel aborts the process.
    // The engine's frame loop touches no allocator — `runOneFrame`
    // only walks pre-allocated pools, the AppKit autorelease pool,
    // and Metal's command-buffer pool (which is owned by Metal, not
    // by us). Phase 4 Pass 2's sim runs on the calling thread and
    // also never reaches it.
    game.sentinel.arm();
    engine.run(game.engine);
}

fn startOnPhone(context: *anyopaque) void {
    const game: *const Game = @ptrCast(@alignCast(context));
    start(game) catch |err| std.debug.panic("cannot start: {s}", .{@errorName(err)});
}

/// Fill in the bots the command line left open, and refuse teams that do
/// not fit.
fn fillTeams(net_config: *net_cli.Config, map: *const map_bake.MapDesc) !void {
    // Populate the offline map with bots by default. Without this,
    // a flagless launch is single-player (CLI default `bot_count = 0`)
    // and you'd have to type `--bots N` every time. We only fill in a
    // default when the user passed no `--bots` flag
    // *and* we're offline or directed, so other networked modes and an
    // explicit `--bots 0` are left exactly as parsed.
    //
    // Comment out this block to keep flagless launches single-player.
    // A director needs someone to direct, on a server too.
    if ((net_config.mode == .offline or net_config.director) and !net_config.bots_explicit) {
        net_config.bot_count = BOTS_DEFAULT;
    }
    // On a server the people who join are the teammates, so it adds no bots
    // to their side by itself.
    net_config.has_teams = net_config.mode == .server and maps.hasTwoEnds(map);
    if (net_config.mode == .offline and maps.hasTwoEnds(map) and net_config.drill == null and net_config.bot_count > 0 and !net_config.teammates_explicit) {
        net_config.teammate_count = @min(SKYLINE_TEAMMATES_DEFAULT, net_cli.MAX_TEAM_BOTS -| net_config.bot_count);
    }
    if (net_config.teammate_count > 0 and net_config.bot_count + net_config.teammate_count > net_cli.MAX_TEAM_BOTS) {
        std.debug.print("error: at most {d} bots in both teams together\n", .{net_cli.MAX_TEAM_BOTS});
        return error.TooManyBots;
    }
    // `net_cli.parseArgs` caps `--bots` and rejects bots on a client, and
    // the default is well under the caps.
    assert(net_config.bot_count <= limits.MAX_NET_PLAYERS);
    if (net_config.bot_count > 0) assert(net_config.mode != .client);
    if (net_config.director and net_config.bot_count == 0) {
        std.debug.print("error: --director needs at least one bot\n", .{});
        return error.DirectorNeedsBots;
    }
}

/// Long enough to start a server after its clients: ten minutes.
const MAP_ASK_ROUNDS: u32 = 600;

/// The map named on the command line or, for a client, by its server.
fn chooseMap(gpa: std.mem.Allocator, init_arena: std.mem.Allocator, net_config: *net_cli.Config) !choice.Choice {
    if (net_config.mode == .client) {
        const card = try askServer(net_config.connect_endpoint);
        std.debug.print("the server plays {s}\n", .{card.text()});
        net_config.map = try init_arena.dupe(u8, card.text());
    }
    const map = try choice.choose(gpa, init_arena, net_config.map);
    if (net_config.mode == .offline) return map;
    if (map.desc.parts.len > 0) {
        std.debug.print("error: {s} moves during a match, which only works offline so far\n", .{map.name});
        return error.MovingMapOnline;
    }
    net_config.map_card.setName(map.name);
    return map;
}

fn askServer(server: socket.Endpoint) !map_card.MapCard {
    assert(server.host_port != 0);
    for (0..MAP_ASK_ROUNDS) |round| {
        return map_card.ask(server, 4) catch |err| {
            if (err != error.NoAnswer) return err;
            if (round == 0) std.debug.print("no answer from the server yet; still asking (Ctrl+C stops)\n", .{});
            continue;
        };
    }
    std.debug.print("error: the server never answered\n", .{});
    return error.NoAnswer;
}

/// The gun called `name`, or the one in the file `name` if it ends in
/// `.zon`. Prints what is wrong before it returns an error.
fn loadGun(io: std.Io, gpa: std.mem.Allocator, gun_arena: std.mem.Allocator, name: []const u8) !rifle.Gun {
    const source = guns.find(name) orelse source: {
        if (!std.mem.endsWith(u8, name, ".zon")) {
            std.debug.print("error: no gun named {s}\nguns: any .zon file,", .{name});
            for (guns.named) |entry| std.debug.print(" {s}", .{entry.name});
            std.debug.print("\n", .{});
            return error.UnknownGun;
        }
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, name, gun_arena, .limited(limits.MAX_GUN_FILE_BYTES)) catch |err| {
            std.debug.print("error: cannot read {s}\n", .{name});
            return err;
        };
        break :source try gun_arena.dupeSentinel(u8, bytes, 0);
    };
    assert(source.len == 0 or source[source.len] == 0);
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    var fault: guns.Fault = undefined;
    return guns.parse(gpa, gun_arena, source, &diagnostics, &fault) catch |err| {
        if (err == error.ParseZon) diagnostics.log(name);
        if (err == error.UnfitGun and fault.part == 0) std.debug.print("error: {s}: the gun {s}\n", .{ name, fault.reason });
        if (err == error.UnfitGun and fault.part > 0) std.debug.print("error: {s}: part {d} {s}\n", .{ name, fault.part, fault.reason });
        return err;
    };
}

/// Refuse a look that is neither built in nor a file. A mistake inside the
/// file is for the running game to report, where it can still be mended.
fn checkLook(io: std.Io, name: []const u8) !void {
    if (looks.find(name) != null) return;
    if (name.len == 0 or !looks.isFile(name)) {
        std.debug.print("error: no look named {s}\nlooks: any .metal file,", .{name});
        for (looks.named) |entry| std.debug.print(" {s}", .{entry.name});
        std.debug.print("\n", .{});
        return error.UnknownLook;
    }
    std.Io.Dir.cwd().access(io, name, .{}) catch |err| {
        std.debug.print("error: cannot read {s}\n", .{name});
        return err;
    };
}

/// One-shot usage hint printed when argv parsing fails. Kept tiny
/// — the binary's `--help` surface lives in this comment block
/// rather than a dedicated flag, because we'd otherwise have to
/// route every flag through it (and v1 has three).
fn printNetCliUsage(args: []const []const u8, err: net_cli.ParseError) void {
    const program = if (args.len > 0) args[0] else "frag";
    std.debug.print(
        "error: {s}\nusage: {s} [--offline | --server [PORT] | --client HOST:PORT] [--loss FRACTION] [--bots N] [--teammates N] [--side blue|red] [--map NAME | --skyline] [--gun NAME] [--director]\n" ++
            "  --adviser HOST:PORT       --director, with a local language model's advice (llama-server)\n" ++
            "  --director                offline or server: bots are led; offline, Skyline splits its bridge\n" ++
            "  --drill PLACES            bots only walk this path, such as bridge,tunnel,plaza; nobody shoots\n" ++
            "  --gun NAME                hold another gun: battle_rifle, carbine, honey_badger, fix (10x scope) or your own .zon file\n" ++
            "  --look NAME               start in another look: tron, noir or your own .metal file; L switches\n" ++
            "  --map NAME                play or serve another map; a wrong name lists them all\n" ++
            "  --map hog_field           hunt a boar from dusk into the night; --bots N for up to 8, N for night vision and thermal\n" ++
            "  --map SEED                play or serve the generated map with that number; random picks one\n" ++
            "  --teammates N             N bots on your side (3 offline on Skyline and generated maps, 0 elsewhere)\n" ++
            "  --side blue|red           the side you want, online; T switches in the game\n" ++
            "  --screen N                open on that screen; 1 has the menu bar\n" ++
            "  --no-sync                 two frames per refresh, shown at once; may tear; Y switches\n" ++
            "  --skyline                 the same as --map skyline\n" ++
            "  --offline                 single-player (default)\n" ++
            "  --server [{d}]            listen on UDP/IPv4 (default port {d})\n" ++
            "  --client HOST:PORT        connect to a server (IPv4 dotted-decimal) and play its map\n" ++
            "  --loss FRACTION           synthetic send-side packet loss in [0.0, 1.0]\n" ++
            "                            (e.g. 0.05 = 5% drop)\n" ++
            "  --bots N                  spawn N AI bots, offline or on a server\n" ++
            "                            (0 to 32 offline, 0 to 30 on a server; never on a client)\n",
        .{ @errorName(err), program, net_cli.DEFAULT_PORT, net_cli.DEFAULT_PORT },
    );
}

// Pull leaf-module tests into the root test binary. `zig test` only
// walks tests reachable from the root source file, so without these
// `_ = @import(...)` statements the leaf modules' tests sit unrun.
// `comptime` so the imports survive in `ReleaseFast` test builds where
// dead-code elimination is more aggressive.
comptime {
    _ = @import("limits.zig");
    _ = @import("telemetry/frame_stats.zig");
    // perf tier 2 click-to-photon ring. Pure CPU tests (correlation,
    // percentiles); the live NSEvent / present wiring lives in
    // `platform/input.zig` + `gfx/present_timer.zig`.
    _ = @import("telemetry/latency_stats.zig");
    _ = @import("telemetry/drawable_pacing.zig");
    // The present-handler half of Tier 2. Its tests are device-free
    // (Block-ABI layout, bind/unbind, the unbound no-op paths) — the
    // real `addPresentedHandler:` dispatch needs a drawable, which is
    // integration territory like the rest of `gfx/frame.zig`.
    _ = @import("gfx/present_timer.zig");
    _ = @import("platform/clock.zig");
    _ = @import("platform/metal_api.zig");
    _ = @import("platform/objc.zig");
    // lever 5a: the `dispatch` seam (deadline forwarding +
    // the one-shot stop) is device-free — it drives the `Owner` callback
    // with synthetic `targetTimestamp`s, no live CADisplayLink needed.
    // The ObjC `step:` / `createForView` half stays integration territory.
    _ = @import("platform/display_link.zig");
    // `cocoa.zig`, `metal.zig`, `input.zig`, `app_delegate.zig` have
    // no unit tests today — every test in them would need a live
    // NSApplication / Metal device, which is integration territory.
    // Listed here so the next person sees the omission is deliberate.

    // Phase 2 — core/*.
    _ = @import("core/rng.zig");
    _ = @import("core/pool.zig");
    _ = @import("core/math.zig");
    _ = @import("core/frustum.zig");
    _ = @import("core/arena.zig");
    _ = @import("core/log.zig");

    // Phase 3 — jobs/*. Lock-free primitives, the fiber substrate,
    // and the pthread worker pool plus the locked public surface.
    _ = @import("jobs/counter.zig");
    _ = @import("jobs/deque.zig");
    _ = @import("jobs/fiber.zig");
    _ = @import("jobs/workers.zig");
    _ = @import("jobs/jobs.zig");

    // Phase 4 — ECS + simulation. The archetype/world tests cover
    // create/destroy/swap-remove/iteration; the components tests
    // cover the v1 component layout + registration order; the
    // snapshot tests cover the triple-buffered sim/render handshake
    // and the audio-events ring's SPSC drain.
    _ = @import("ecs/archetype.zig");
    _ = @import("core/transform.zig");
    _ = @import("sim/components.zig");
    _ = @import("core/snapshot.zig");

    // Phase 4 Pass 2 — the hot-loop physics (integrate_motion,
    // integrate_aabbs, aabb_overlap_count) and the fixed-timestep
    // sim driver (tickOnce / tickAdvance) that wires the ECS into
    // the snapshot ring.
    _ = @import("sim/physics.zig");
    _ = @import("sim/tick.zig");

    // Phase 4 Pass 4.4 — sweep-and-prune broadphase. Replaces the
    // N² broadphase from `physics.zig` for the Phase 4 sim budget
    // gate (4096 entities in < 1 ms). The N² code stays in
    // `physics.zig` as the oracle the SAP tests below compare
    // against. Bench drives SAP; `physics.zig`'s N² is reachable
    // only through unit tests now.
    _ = @import("sim/broadphase.zig");

    // Phase 4 Pass 3 — the replay determinism harness. Two runs
    // from a fixed seed must produce byte-identical snapshots and
    // byte-identical world component data, every tick. Catches any
    // future drift before it reaches Phase 8's net-reconciliation
    // path (where a single-bit drift would cost a full snapshot
    // resync per tick across every connected client).
    _ = @import("sim/replay.zig");

    // Phase 5 — comptime geometry, BVH, AO, baked map. The bake
    // happens in `maps/box_map.zig` and produces `.rodata` slices;
    // the BVH and AO modules build their fixed-cap pools at init
    // from those slices. Tests cover generators, the SAH-BVH
    // builder + traversal, the AO baker, and the box-map blob
    // sanity (vertex/index counts, spawns inside the arena).
    _ = @import("core/mesh.zig");
    _ = @import("geom/primitives.zig");
    _ = @import("geom/comptime.zig");
    _ = @import("geom/bake.zig");
    _ = @import("geom/carve.zig");
    _ = @import("core/bvh.zig");
    _ = @import("core/updraft.zig");
    _ = @import("geom/ao.zig");
    _ = @import("maps/box_map.zig");
    _ = @import("map_choice.zig");
    _ = @import("gfx/look.zig");
    _ = @import("net/map_card.zig");

    // Maps — the
    // `maps.active` indirection every other production site now reads
    // through, and the frozen fixture the test suite + benches target
    // instead of the (now free-to-change) shipping map.
    _ = @import("maps/maps.zig");
    _ = @import("maps/test_arena.zig");
    _ = @import("maps/arena.zig");
    _ = @import("maps/skyline.zig");
    _ = @import("maps/hog_field.zig");
    _ = @import("maps/generate.zig");
    _ = @import("gfx/sun_map.zig");

    // Phase 6.1 — lit static-mesh rendering. `shaders.zig` and
    // `camera.zig` carry pure tests (FrameUniforms ABI; view/proj
    // sanity); `buffers.zig` has one arithmetic test. `pipelines.zig`
    // and `frame.zig` have no unit tests — they need a Metal device,
    // which is integration territory (consistent with `platform/metal.zig`).
    _ = @import("gfx/shaders.zig");
    _ = @import("gfx/camera.zig");
    _ = @import("gfx/buffers.zig");

    // Phase 6.2 — render graph + HUD. `rg.zig` carries pure CPU tests
    // (graph bookkeeping, compile() validation -- the execute path
    // needs a live command buffer and is integration territory).
    // `hud.zig` carries pure CPU tests (instance generation from
    // recorded FrameStats, no Metal device needed).
    _ = @import("gfx/rg.zig");
    _ = @import("gfx/hud.zig");

    // Phase 7 Pass 7.1 — first-person FPS foundation. Held-state
    // input + per-frame command (`game/input_state.zig`), kinematic
    // player capsule controller (`game/player.zig`), and the camera's
    // snapshot-interp factory (already covered by `gfx/camera.zig`'s
    // tests added alongside it).
    _ = @import("game/input_state.zig");
    _ = @import("game/player.zig");
    _ = @import("game/settings.zig");
    _ = @import("game/motion.zig");
    _ = @import("game/touch.zig");

    // Milestone 1 — frag-limit deathmatch. `game/match.zig` is a pure
    // rank-2 leaf (no `sim/` import): the frag/death table, phase enum,
    // and the `nextPhase` state machine, all keyed by health-slot index.
    // Its inline tests are device-free and join the suite here.
    _ = @import("game/match.zig");
    // ...and its `SimState`-aware driver — the match "referee" that
    // advances the phase clock, stamps the winner, and runs the round
    // reset. Its inline tests build a minimal `SimState` (no Metal
    // device), covering the phase walk + reset + a referee-level
    // determinism check (milestone doc §8).
    _ = @import("sim/systems/match.zig");

    // Phase 7 Pass 7.2 — capsule-vs-mesh sweep + mouse capture. The
    // capsule module carries closest-point primitives and the
    // iterative move-and-slide; it lives in `core/` beside its BVH +
    // math deps (it is a pure geometric primitive — see its header).
    // The mouse module owns the CGEvent calls to hide the cursor and
    // decouple it from physical motion.
    _ = @import("core/capsule.zig");
    _ = @import("platform/mouse.zig");

    // Phase 7 Pass 7.3 — hitscan + crosshair. The weapons module
    // owns the fire-rate gate and runs `bvh.traceRay` from the
    // player's eye in the look direction; the decal ring is the
    // SimState-owned accumulator (24 KiB heap allocation) that the
    // snapshot writer copies into `WorldSnapshot.decals[]` every
    // tick. The crosshair lives in `gfx/hud.zig` (already imported
    // above), driven by the `PLAYER_FLAG_FIRING` flag.
    _ = @import("sim/weapons.zig");
    _ = @import("sim/decal_ring.zig");
    _ = @import("sim/stage.zig");
    _ = @import("geom/addition.zig");

    // Phase 7 Pass 7.4 — FX render pass (decals + tracers + muzzle
    // flash). The tracer ring is the SimState-owned accumulator
    // (~6 KiB heap allocation) that mirrors the decal ring; the FX
    // producer + render pass live in `gfx/fx.zig`.
    _ = @import("sim/tracer_ring.zig");
    _ = @import("gfx/fx.zig");

    // Phase 7 Pass 7.5 — audio. The synth (`audio/synth.zig`) bakes
    // PCM blobs into `.rodata` at comptime; the sound table
    // (`audio/sounds.zig`) indexes them by `sim/weapons.zig`'s
    // `SOUND_ID_*` constants. Sim emits per-shot events into the
    // lock-free SPSC ring (`audio/event_ring.zig`); the mixer
    // (`audio/mixer.zig`) drains the ring on every CoreAudio
    // render callback and produces stereo f32 output
    // (`platform/coreaudio.zig`). The ring decouples sim from
    // audio so events are never lost when sim publishes two
    // snapshots between audio polls (the bug that motivated the
    // 7.5.1 refactor; see `audio/event_ring.zig`'s doc-comment).
    // The mixer's tests cover the voice pool in isolation; the
    // ring's tests cover the SPSC handoff in isolation; CoreAudio
    // init is integration territory.
    _ = @import("audio/synth.zig");
    _ = @import("audio/sounds.zig");
    _ = @import("audio/event_ring.zig");
    _ = @import("audio/mixer.zig");
    _ = @import("audio/steps.zig");
    _ = @import("platform/coreaudio.zig");

    // Phase 8 Pass 8.1 — UDP socket primitives + packet header +
    // ack tracker. `platform/socket.zig` carries the BSD socket
    // wrappers (open/bind/sendto/recvfrom/non-blocking via fcntl)
    // with localhost round-trip tests. `net/packet.zig` carries
    // the 24-byte wire header, the four-error deserialiser, the
    // wrap-aware sequence comparison, and Glenn-Fiedler's 32-bit
    // ack-bitmask tracker.
    _ = @import("platform/socket.zig");
    _ = @import("net/packet.zig");

    // Phase 8 Pass 8.2 — connection table + UDP transport layer.
    // `net/connection.zig` carries the per-peer record (endpoint,
    // ack tracker, sequence counter, freshness ticks, lifecycle
    // state) and pure helpers — no I/O. `net/transport.zig` owns
    // the socket, the fixed-cap connection table, the bounded
    // recv-drain loop, and the send path that wraps payloads with
    // a header carrying the current sequence + per-peer ack pair.
    // Mechanism only — handshake **policy** lives in Pass 8.3.
    _ = @import("net/connection.zig");
    _ = @import("net/transport.zig");
    _ = @import("net/sim_network.zig");

    // Phase 8 Pass 8.3 — handshake state machine + heartbeat
    // scheduler. `net/handshake.zig` carries the four-message
    // protocol that drives a `pending → connected` transition:
    // server-side `serverHandlePacket` accepts a new peer on a
    // `handshake_request` and replies with `handshake_response`;
    // client-side `clientHandlePacket` parses the response and
    // promotes the slot. `serverTick` / `clientTick` drive
    // periodic work (retransmits, heartbeats, promotions). Tests
    // cover the encode/decode payload, full localhost
    // round-trip, retransmit, abort-after-max-attempts,
    // heartbeat scheduling, table-full rejection, and the
    // foreign-source / wrong-type filters on both sides.
    _ = @import("net/handshake.zig");

    // Phase 8 Pass 8.4 — snapshot delta encoder. `net/quantise.zig`
    // owns the wire-format primitives (position i32 @ 1/4096 m,
    // velocity i16 @ 1/256 m/s, angles i16 @ π/32768 rad, quat
    // smallest-three packed in u64). `net/snapshot_delta.zig`
    // builds on those: a 16-byte delta header + per-player blocks
    // with field-level change masks, encoded against an optional
    // baseline snapshot. Tests cover quantise round-trips,
    // full-snapshot and delta encode/decode, and a localhost
    // transport round-trip that exercises `transportSendTo` /
    // `transportPollOnce` with a real UDP socket carrying the
    // encoded delta as the packet payload.
    _ = @import("net/quantise.zig");
    _ = @import("net/snapshot_delta.zig");

    // Phase 8 Pass 8.5 — per-connection (sequence, tick) baseline
    // ring + engine-level snapshot history ring. The two rings
    // join at `pickBaseline` in `net/snapshot_delta.zig`: when a
    // peer's ack arrives carrying their latest received sequence,
    // we look it up in the per-connection ring to recover the
    // tick we sent it for, then look that tick up in the engine
    // history to recover the snapshot. The encoder uses that
    // snapshot as its baseline; on lookup miss (eviction or never
    // recorded), we fall back to a full-snapshot encode. Tests
    // cover init/record/lookup/wrap on both rings plus the
    // composition path (ring + history + connection ack pair).
    _ = @import("net/baseline_ring.zig");
    _ = @import("net/snapshot_history.zig");

    // Phase 8 Pass 8.6 — engine net plumbing. `net/cli.zig` parses
    // argv into a `Config` (offline / server / client); `net/net.zig`
    // owns `NetState` (transport + handshake + baseline rings +
    // snapshot history + per-tick poll/send pipeline). The engine
    // creates `NetState` only when `config.mode != .offline` and
    // calls `netTick` from inside the sim driver loop.
    _ = @import("net/cli.zig");
    _ = @import("net/net.zig");
    _ = @import("net/playback.zig");
    _ = @import("net/gunfire.zig");
    _ = @import("net/hit_feed.zig");
    _ = @import("net/match_board.zig");

    // Zig runs a file's tests only when a test block refers to it, and for
    // these none did.
    _ = @import("gfx/gpu_counters.zig");
    _ = @import("gfx/gpu_timer.zig");
    _ = @import("telemetry/gpu_stats.zig");
    _ = @import("telemetry/hitch_counter.zig");
    _ = @import("telemetry/pass_stats.zig");
    // Unnamed test blocks elsewhere refer to these, but `-Dtest-filter` skips
    // such blocks, and the tests with them.
    _ = @import("net/reconcile.zig");
    _ = @import("sim/hit_spark_ring.zig");
    _ = @import("sim/input_history.zig");
    _ = @import("sim/player_history.zig");

    // Phase 8 Pass 8.7.1 — client input packet flow. `net/input_packet.zig`
    // owns the 32-byte wire format for `FrameCommand`; `net/input_ring.zig`
    // owns the per-peer tick-keyed ring the server records into. The
    // client send path + the server record path live in `net/net.zig`.
    _ = @import("net/input_packet.zig");
    _ = @import("net/input_ring.zig");

    // Phase 8 Pass 8.7.2 — server-side input application. `sim/peer_players.zig`
    // owns one `Player` per net connection slot plus a lifecycle state and a
    // cached `last_input_cmd` so a single dropped UDP datagram doesn't freeze
    // a peer. The apply path + snapshot-writeback live in `sim/tick.zig`; the
    // engine wires the per-frame lifecycle reconciliation against the
    // transport's connection table.
    _ = @import("sim/peer_players.zig");

    // Phase 7 Pass 7.7 — peer/bot render proxies.
    // `geom/bot_proxy.zig` bakes the static plate-figure
    // mesh into `.rodata` at comptime; `gfx/peers.zig` walks the
    // snapshot's peer slots each frame to produce one `PeerInstance`
    // per visible remote player or bot, uploads to a triple-buffered
    // ring, and draws via `drawIndexedPrimitives:instanceCount:`.
    // The PSO + render-graph pass live in `gfx/pipelines.zig` and
    // `gfx/frame.zig` (already imported above).
    _ = @import("geom/bot_proxy.zig");
    _ = @import("geom/hog.zig");
    _ = @import("gfx/peers.zig");

    // The first-person rifle: its mesh, and the recoil and sway that move it.
    _ = @import("geom/rifle.zig");
    _ = @import("guns/guns.zig");
    _ = @import("gfx/viewmodel.zig");

    // AI bots for offline play. `ai/bot.zig` owns the `BotDriver`
    // deterministic input generator plus the `Bot` / `BotContext` /
    // `botUpdate` AI surface that the engine wires into sim's per-peer
    // apply path in `--offline --bots N` mode; the soak harness drives
    // its peers off the same `BotDriver`.
    _ = @import("ai/bot.zig");
    _ = @import("ai/adviser.zig");
    _ = @import("ai/mason.zig");
    _ = @import("ai/director.zig");
    _ = @import("ai/architect.zig");
    _ = @import("ai/dispatch.zig");
    _ = @import("ai/plays.zig");
    _ = @import("ai/squad.zig");
    _ = @import("ai/boar.zig");
    _ = @import("hunt/rules.zig");
    _ = @import("sim/teams.zig");
    _ = @import("sim/combat_log.zig");
    _ = @import("sim/systems/bodies.zig");
    _ = @import("sim/systems/melee.zig");
    _ = @import("sim/systems/grenade.zig");
    _ = @import("gfx/glyphs.zig");
    _ = @import("gfx/combat_hud.zig");

    // Phase 8 Pass 8.9 — ECS-driven 8-bot LAN deathmatch soak test.
    // The shared bench timing reducer lifted from `parallel_for_bench.zig`,
    // the deterministic synthetic-input generator, and the per-peer state
    // bundle the soak harness drives. The `bot_soak.zig` binary itself is
    // its own executable and not reachable from the test runner.
    _ = @import("bench/util.zig");
    _ = @import("bench/soak_peer.zig");
}
