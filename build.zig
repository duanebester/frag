//! Build script for frag.
//!
//! Locked decisions (see docs/PLAN.md §1):
//!   1. macOS + Apple Silicon only — we do not honour `-Dtarget=...`.
//!   2. Hand-rolled bindings to AppKit / Metal / QuartzCore via
//!      `objc_msgSend`. There is no `build.zig.zon` `.dependencies` block.
//!   3. Single executable, single source tree under `src/`.
//!
//! The frameworks list is intentionally minimal — every link line is a
//! supply chain risk in spirit (CLAUDE.md rule 12 + 23). We only add
//! frameworks we already use.

const std = @import("std");
const assert = std.debug.assert;

pub fn build(b: *std.Build) void {
    // Force aarch64-macos. We do not call `b.standardTargetOptions(...)`
    // because cross-compiling this engine is explicitly out of scope —
    // see PLAN decision 1. A bad `-Dtarget=...` should never silently
    // produce a binary that won't run on Apple Silicon.
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .aarch64,
        .os_tag = .macos,
    });

    // Optimization is left to the user (`-Doptimize=ReleaseFast` for perf
    // builds, default Debug for development).
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "frag",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    // Apple system frameworks. Phase 1 needs:
    //   - Cocoa:       NSApplication, NSWindow, NSEvent, autorelease pool
    //   - Foundation:  NSString, NSDate, NSDefaultRunLoopMode
    //   - QuartzCore:  CAMetalLayer
    //   - Metal:       MTLDevice, MTLCommandQueue, MTLRenderPassDescriptor
    //   - CoreGraphics:CGMainDisplayID, CGSize / CGRect (via Foundation)
    //   - CoreVideo:   CVDisplayLink (Phase 6 will use it; harmless to link)
    //   - IOKit:       IOHIDManager (NOT used in Phase 1, deferred to §10
    //                  in PLAN.md). Excluded from the link line for now.
    //   - AppKit:      pulled in transitively by Cocoa, listed for clarity
    //
    // libc gives us libSystem and the macOS dynamic linker. Without it
    // we can't resolve any Apple framework symbols.
    exe.root_module.link_libc = true;

    // The Zig compiler ships frameworks/headers stubs only for libc;
    // anything else (libobjc, the AppKit/Metal frameworks) lives in
    // the active Xcode SDK. Resolve it via `xcrun --show-sdk-path` and
    // hand the framework / library / include search paths to the
    // module. This is the same trick `zig_objc/build.zig` uses; we
    // inline a copy here per CLAUDE rule 12 (zero dependencies).
    addAppleSdkPaths(b, exe.root_module) catch |err| {
        std.debug.panic("failed to locate Xcode SDK: {s}", .{@errorName(err)});
    };

    // ObjC runtime (`-lobjc`) is required for `objc_msgSend`,
    // `sel_registerName`, and friends.
    exe.root_module.linkSystemLibrary("objc", .{});
    exe.root_module.linkFramework("Cocoa", .{});
    exe.root_module.linkFramework("AppKit", .{});
    exe.root_module.linkFramework("Foundation", .{});
    exe.root_module.linkFramework("QuartzCore", .{});
    exe.root_module.linkFramework("Metal", .{});
    exe.root_module.linkFramework("CoreGraphics", .{});
    exe.root_module.linkFramework("CoreVideo", .{});
    // Phase 7 Pass 7.5 — audio. AudioToolbox is the umbrella
    // framework that exports the AU C API (AudioComponentFindNext,
    // AudioUnitSetProperty, AudioOutputUnitStart, ...). CoreAudio
    // is needed for AudioStreamBasicDescription's struct types and
    // the OSStatus error codes. AudioUnit.framework is a symlink to
    // AudioToolbox on modern macOS so we don't link it separately.
    exe.root_module.linkFramework("AudioToolbox", .{});
    exe.root_module.linkFramework("CoreAudio", .{});

    b.installArtifact(exe);

    // `zig build run`
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Run the frag executable");
    run_step.dependOn(&run_cmd.step);

    // `zig build test` — only the executable's root module has tests in
    // Phase 1. Future phases will add test-only modules under `src/core/`
    // and `src/jobs/`.
    const exe_tests = b.addTest(.{ .root_module = exe.root_module });
    const run_exe_tests = b.addRunArtifact(exe_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_exe_tests.step);

    // `zig build bench` — the Phase 3 `parallel_for` benchmark.
    // Lives as its own executable because it (1) needs no AppKit /
    // Metal frameworks (it's a CPU-only timing harness), (2) wants
    // to be run under `-Doptimize=ReleaseFast` separately from the
    // main exe, and (3) prints a budget-table verdict that we don't
    // want polluting `zig build run`.
    const bench_exe = b.addExecutable(.{
        .name = "parallel_for_bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/parallel_for_bench.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    bench_exe.root_module.link_libc = true;
    const run_bench = b.addRunArtifact(bench_exe);
    run_bench.step.dependOn(b.getInstallStep());
    const bench_step = b.step("bench", "Run the Phase 3 parallel_for benchmark");
    bench_step.dependOn(&run_bench.step);

    // `zig build bot-soak` — the Phase 8 Pass 8.9 ECS-driven
    // 8-bot LAN deathmatch soak. Its own executable for the same
    // reasons as `parallel_for_bench`: no AppKit / Metal
    // dependency, wants `-Doptimize=ReleaseFast` separately from
    // the main exe, and prints + writes CSV verdict artifacts
    // that shouldn't pollute `zig build run`. See
    // `docs/PROGRESS.md` Pass 8.9 for what the harness measures.
    const bot_soak_exe = b.addExecutable(.{
        .name = "bot_soak",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bot_soak.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    bot_soak_exe.root_module.link_libc = true;
    const run_bot_soak = b.addRunArtifact(bot_soak_exe);
    run_bot_soak.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_bot_soak.addArgs(args);
    const bot_soak_step = b.step("bot-soak", "Run the Pass 8.9 8-bot LAN deathmatch soak");
    bot_soak_step.dependOn(&run_bot_soak.step);

    // `zig build stress` — the PERF.md Tier 3 render stress-scene sweep.
    // Unlike the two CPU benches above, this one *does* link the Metal /
    // Foundation frameworks: it drives the production render graph against
    // an offscreen `MTLTexture` to find render-scaling cliffs (draw calls,
    // instances, triangles). It stays headless — no Cocoa/AppKit window,
    // no CoreVideo display link, no audio — so it runs in CI like
    // `bot-soak`, just with a GPU. See `docs/PERF.md` Tier 3 / §9 item 3.
    const stress_exe = b.addExecutable(.{
        .name = "stress_bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/stress_bench.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    stress_exe.root_module.link_libc = true;
    addAppleSdkPaths(b, stress_exe.root_module) catch |err| {
        std.debug.panic("failed to locate Xcode SDK: {s}", .{@errorName(err)});
    };
    // The transitive imports (gfx/rg, gfx/pipelines, platform/objc) need
    // the ObjC runtime + Foundation (NSString) + Metal. CoreGraphics
    // carries the CGSize/CGRect struct types. We deliberately omit Cocoa,
    // AppKit, CoreVideo, and the audio frameworks: the offscreen harness
    // creates no window and plays no sound.
    stress_exe.root_module.linkSystemLibrary("objc", .{});
    stress_exe.root_module.linkFramework("Foundation", .{});
    stress_exe.root_module.linkFramework("QuartzCore", .{});
    stress_exe.root_module.linkFramework("Metal", .{});
    stress_exe.root_module.linkFramework("CoreGraphics", .{});
    const run_stress = b.addRunArtifact(stress_exe);
    run_stress.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_stress.addArgs(args);
    const stress_step = b.step("stress", "Run the PERF.md Tier 3 render stress-scene sweep");
    stress_step.dependOn(&run_stress.step);

    // Fold the stress harness's pure-helper tests (grid geometry counts,
    // `buildGrid`, `isCliff`) into `zig build test`. Reusing
    // `stress_exe.root_module` inherits its framework/SDK link config, so
    // the Metal-touching imports still compile even though the tests
    // themselves exercise only the device-free helpers (CLAUDE rule 23:
    // an unrun test is a latent bug report).
    const stress_tests = b.addTest(.{ .root_module = stress_exe.root_module });
    const run_stress_tests = b.addRunArtifact(stress_tests);
    test_step.dependOn(&run_stress_tests.step);

    // `zig build latency` — the PERF.md Tier 2 deterministic
    // click-to-photon harness. CPU-only like `bench` / `bot-soak`: it
    // models the input→present pipeline depth from `limits.zig` +
    // `platform/clock.zig` and feeds a synthetic distribution through
    // the production `telemetry/latency_stats.zig` correlation, gating
    // the worst-case against PLAN §6's 50 ms NSEvent budget. No Metal,
    // no window, no display — the live NSEvent measurement is the
    // `zig build run` shutdown summary; this is its CI-runnable form.
    const latency_exe = b.addExecutable(.{
        .name = "latency_bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/latency_bench.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    latency_exe.root_module.link_libc = true;
    const run_latency = b.addRunArtifact(latency_exe);
    run_latency.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_latency.addArgs(args);
    const latency_step = b.step("latency", "Run the PERF.md Tier 2 deterministic click-to-photon harness");
    latency_step.dependOn(&run_latency.step);

    // Fold the latency harness's tests (the model bounds, the synthetic
    // distribution, the end-to-end correlation) into `zig build test`.
    const latency_tests = b.addTest(.{ .root_module = latency_exe.root_module });
    const run_latency_tests = b.addRunArtifact(latency_tests);
    test_step.dependOn(&run_latency_tests.step);

    // `zig build perf-gate` — the PERF.md Tier 5 regression gate. Runs
    // the three headless benches (`bench`, `bot-soak`, `stress`) and
    // fails the build (non-zero exit) the moment any gated row regresses
    // past its PLAN §6 target. Each bench folds its `printRow` verdicts
    // into a `bench/util.zig` `Verdict` and calls `exitOnFailure`, so a
    // FAIL row exits the process non-zero; `addRunArtifact` then treats
    // that as a step failure and the whole gate goes red. This is the
    // build-time enforcement of what `PROGRESS.md` records by hand —
    // "verdict numbers are pasted in by hand; nothing fails a build on
    // regression" (PERF.md §2) is exactly the blind spot this closes.
    //
    // Run it in CI with `-Doptimize=ReleaseFast`: the gates encode
    // ReleaseFast budgets, and a Debug build is 5–10× slower (the
    // benches print that warning themselves), so a Debug `perf-gate`
    // will FAIL by design. Fresh run artifacts (not the `bench` /
    // `bot-soak` / `stress` step instances) keep `perf-gate` from
    // double-running when a dev invokes those steps directly.
    //
    // The Tier 5 hitch gate is deliberately *not* here: it instruments
    // the live windowed engine (`zig build run`) and reports its
    // PASS/FAIL at shutdown — it has no headless, CI-runnable form.
    const perf_gate_step = b.step("perf-gate", "Run the PERF.md Tier 5 regression gate (bench + bot-soak + stress + latency; non-zero exit on any [FAIL])");

    const pg_bench = b.addRunArtifact(bench_exe);
    pg_bench.step.dependOn(b.getInstallStep());
    perf_gate_step.dependOn(&pg_bench.step);

    const pg_bot_soak = b.addRunArtifact(bot_soak_exe);
    pg_bot_soak.step.dependOn(b.getInstallStep());
    perf_gate_step.dependOn(&pg_bot_soak.step);

    const pg_stress = b.addRunArtifact(stress_exe);
    pg_stress.step.dependOn(b.getInstallStep());
    perf_gate_step.dependOn(&pg_stress.step);

    // The PERF.md Tier 2 deterministic click-to-photon gate joins the
    // headless gate: it is CPU-only and needs no display, so unlike the
    // live NSEvent witness (`zig build run` shutdown summary) it runs in
    // CI. A constant deepening the modelled pipeline past the 50 ms
    // budget turns this row red.
    const pg_latency = b.addRunArtifact(latency_exe);
    pg_latency.step.dependOn(b.getInstallStep());
    perf_gate_step.dependOn(&pg_latency.step);

    // `zig build check-layers` — architectural rot insurance. Scans every
    // `@import` under `src/` and fails if a lower layer reaches up into a
    // higher one (PLAN.md §4 / docs/ARCHITECTURE_CLEANUP.md item 8). This is
    // the build-time analogue of `core/arena.zig`'s sentinel allocator: the
    // allocator catches alloc-after-init rot at runtime; this catches
    // architectural rot at build time. It runs a `makeFn` (not inline build
    // logic) so the file walk only happens when this step is in the graph —
    // i.e. on `zig build check-layers` and `zig build test`, never on `run`.
    const check_layers = b.allocator.create(std.Build.Step) catch @panic("OOM");
    check_layers.* = std.Build.Step.init(.{
        .id = .custom,
        .name = "check source-tree layer DAG",
        .owner = b,
        .makeFn = checkLayerDag,
    });
    const check_layers_step = b.step("check-layers", "Enforce the source-tree layer DAG (no lower layer imports a higher one)");
    check_layers_step.dependOn(check_layers);

    // Fold the check into `zig build test` so CI enforces it for free — the
    // guardrail is worthless if nobody remembers to run it (CLAUDE rule 8).
    test_step.dependOn(check_layers);
}

/// Resolve the active Xcode SDK via `xcrun` and add its framework /
/// include / library search paths to `mod`. Cached per (arch, os, abi).
fn addAppleSdkPaths(b: *std.Build, mod: *std.Build.Module) !void {
    const target = &mod.resolved_target.?.result;
    const sdk = std.zig.system.darwin.getSdk(b.allocator, b.graph.io, target) orelse
        return error.XcodeMacOSSDKNotFound;
    mod.addSystemFrameworkPath(.{
        .cwd_relative = b.pathJoin(&.{ sdk, "/System/Library/Frameworks" }),
    });
    mod.addSystemIncludePath(.{
        .cwd_relative = b.pathJoin(&.{ sdk, "/usr/include" }),
    });
    mod.addLibraryPath(.{
        .cwd_relative = b.pathJoin(&.{ sdk, "/usr/lib" }),
    });
}

// =============================================================================
// Layer-DAG checker (docs/ARCHITECTURE_CLEANUP.md item 8)
// =============================================================================
//
// The engine has an implicit dependency layering. Lower layers are closer to
// the kernel; a file may import its own layer or any *lower* layer, but never
// a higher one. We assign each `src/` directory a numeric rank and reject any
// import that climbs:
//
//   rank 0  core                                     (leaf kernel)
//   rank 1  jobs, ecs, geom, audio                     (depend only on core)
//   rank 2  maps, game, platform                       (acyclic mid-tier)
//   rank 3  sim, gfx, telemetry                         (sim core + sim-free consumers)
//   rank 4  net, ai                                     (consumers that import sim)
//   rank 5  engine, bench, main/bot_soak/bench mains  (top-level orchestration)
//
// `geom` now sits at rank 1 with `jobs`/`ecs`: it depends only on `core` +
// `limits`. It earned the promotion when the lone `geom → game` edge was cut
// — `geom/bot_proxy.zig` used to climb into `game/player.zig` for the player's
// body/head dimensions, which are pure geometry. Those constants moved to
// `geom/figure.zig` (the lowest layer the render mesh, the hit volumes, the
// FX, and the controller can all reach *downward*), so the render mesh no
// longer reaches up. This is the first concrete cut of PLAN §4's aspirational
// `core ← geom ← sim ← …` chain.
//
// Second cut — `game → sim` removed. `game/player.zig` was the lone edge from
// the mid-tier *down-and-back-up* into `sim`: it climbed into `sim/capsule.zig`
// for the move-and-slide sweep. But `capsule.zig` is a pure geometric primitive
// over `core/bvh.zig` + `core/math.zig` (no `sim` file even imported it), so it
// moved down to `core/capsule.zig` beside its deps and its sibling
// `core/frustum.zig`. That deleted the `sim ↔ game` cycle: `sim → game` is now
// one-way (the higher layer reaching down), which is exactly what the layering
// wants.
//
// Third cut — `audio → sim` removed, and with it the last mid-tier cycles.
// `audio` reached up into `sim` for exactly one thing: the shared wire/interp
// contract `sim/snapshot.zig` (the mixer reads `players[0]` for the listener
// pose; the SPSC ring stores `AudioEvent`, which lived in the same file). But
// the snapshot is *data*, not sim logic — its only tie to `sim` was embedding
// `components.{Transform,Velocity}`. Those two PODs moved to `core/transform.zig`
// (re-exported by `sim/components.zig` so call sites are unchanged), and the
// contract itself moved to `core/snapshot.zig`, beside the other shared
// stateful primitives (`pool`/`arena`/`bvh`). With no `sim` import left,
// `audio` depends only on `core` + `limits`, so it joins rank 1. Severing that
// single edge breaks *both* remaining cycles at once: `sim ↔ audio` is gone,
// and `platform → audio → sim → game → platform` no longer closes (the
// `audio → sim` link is the one that's cut). The whole mid-tier is now a DAG.
//
// Fourth cut — `sim` promoted to its own rank. With the mid-tier acyclic, the
// only thing keeping `sim` lumped with `maps`/`game`/`platform` was numbering:
// the consumers `net` and `ai` import `sim` *downward*, so lifting `sim` above
// the old rank 2 forced a renumber of everything above it. That renumber is
// now done, and it cost no code movement — only rank assignments changed.
// `sim` moves to rank 3; the consumers that *don't* touch it (`gfx` draws from
// `game`/`platform`, `telemetry` instruments `platform`) stay at rank 3 as its
// peers, while the two that *do* (`net`, `ai`) move to rank 4, and the
// top-level orchestration (`engine` + bench mains) follows to rank 5. The
// checker now *enforces* that nothing below `sim` reaches up into it — the
// concrete payoff of PLAN §4's `core ← geom ← sim ← …` chain.
//
// The rank-2 group (`maps, game, platform`) stays coarsely grouped at one
// rank: it is acyclic (`game → platform`, `game → maps`; `maps`/`platform` are
// sources that reach only *down* to rank 1), and same-rank imports are legal,
// so no cycle forces them together — only the choice not to spend further
// ranks splitting a three-node tier. `maps` (core+geom) and `platform`
// (core+audio) are each promotable below `game`, but that would introduce
// intra-rank-1 edges (`maps → geom`, `platform → audio`) and break rank 1's
// honest "depends only on core" invariant, so the finer split is deliberately
// left for a future longest-path renumber if it ever earns its keep. The
// checker enforces the boundaries that hold: the `core` kernel imports nothing
// upward, `geom`/`audio` import nothing above rank 1, `sim` sits strictly
// above the mid-tier, and `net`/`ai`/`engine` may reach down into `sim` but
// never the reverse.

/// Layer rank for a directory directly under `src/`. Returns null for an
/// unrecognised directory so the checker fails loudly — a new top-level module
/// must be classified here before it can build, which is the point: the
/// failure forces a deliberate layering decision (CLAUDE rule 4 / 11).
fn rankForDir(dir: []const u8) ?u8 {
    const table = [_]struct { name: []const u8, rank: u8 }{
        .{ .name = "core", .rank = 0 },
        .{ .name = "jobs", .rank = 1 },
        .{ .name = "ecs", .rank = 1 },
        // `geom` is pure comptime mesh/figure geometry over `core` only, so it
        // ranks with the other core-only utility layers (item 7's first cut;
        // see the rank table above for why it left the mid-tier).
        .{ .name = "geom", .rank = 1 },
        // `audio` is the synth/mixer/SPSC-ring stack; after the wire contract
        // (`snapshot.zig`) moved down to `core`, it imports only `core` +
        // `limits` (third cut — see the rank table above), so it joins the
        // core-only utility layers at rank 1.
        .{ .name = "audio", .rank = 1 },
        .{ .name = "maps", .rank = 2 },
        .{ .name = "game", .rank = 2 },
        .{ .name = "platform", .rank = 2 },
        // `sim` is the simulation core (tick, snapshot interp, broadphase).
        // With the mid-tier acyclic it earns its own rank above
        // `maps`/`game`/`platform` (fourth cut — see the rank table above), so
        // the checker enforces that nothing below `sim` reaches up into it.
        .{ .name = "sim", .rank = 3 },
        // `gfx` draws from `game`/`platform`; `telemetry` is the instrumentation
        // layer (frame_stats today; GpuStats / click-to-photon / hitch-counter
        // from PERF.md land here) over platform/clock. Both are sim-free, so
        // they sit at rank 3 as `sim`'s peers, not above it.
        .{ .name = "gfx", .rank = 3 },
        .{ .name = "telemetry", .rank = 3 },
        // `net` (snapshot replication) and `ai` (bot control) both import `sim`
        // downward, so they rank one above it.
        .{ .name = "net", .rank = 4 },
        .{ .name = "ai", .rank = 4 },
        // `engine/` does not exist yet; pre-classified for item 4's split so
        // the extracted frame_loop / diagnostics land at the right rank. It
        // wires `net`/`ai` (rank 4), so it tops the DAG at rank 5.
        .{ .name = "engine", .rank = 5 },
        .{ .name = "bench", .rank = 5 },
    };
    for (table) |row| {
        if (std.mem.eql(u8, dir, row.name)) return row.rank;
    }
    return null;
}

/// Layer rank for a file living directly in `src/` (no sub-directory). The
/// three load-bearing files plus the two bench mains. `frame_stats.zig` moved
/// to `telemetry/` in item 5; the bench mains stay at root because they are
/// executable module roots — a Zig module's `@import` sandbox is the directory
/// of its root source file, so a bench main in `src/bench/` could not reach up
/// into `sim/`, `core/`, `net/`, … the way its helpers already do (item 5).
fn rankForRootFile(name: []const u8) ?u8 {
    const table = [_]struct { name: []const u8, rank: u8 }{
        .{ .name = "limits.zig", .rank = 0 }, // pure caps, imported everywhere
        .{ .name = "engine.zig", .rank = 5 },
        .{ .name = "main.zig", .rank = 5 },
        .{ .name = "bot_soak.zig", .rank = 5 },
        .{ .name = "parallel_for_bench.zig", .rank = 5 },
        .{ .name = "stress_bench.zig", .rank = 5 },
        .{ .name = "latency_bench.zig", .rank = 5 },
    };
    for (table) |row| {
        if (std.mem.eql(u8, name, row.name)) return row.rank;
    }
    return null;
}

/// Rank for a `src/`-relative path. A path with a slash is keyed on its first
/// component (the layer directory); a bare filename is a root file. This keys
/// on the *first* component so a future `sim/systems/movement.zig` (item 3)
/// inherits `sim`'s rank automatically.
fn rankForPath(src_rel: []const u8) ?u8 {
    assert(src_rel.len > 0);
    if (std.mem.indexOfScalar(u8, src_rel, '/')) |slash| {
        assert(slash > 0);
        return rankForDir(src_rel[0..slash]);
    } else {
        return rankForRootFile(src_rel);
    }
}

/// The `src/`-relative directory containing `src_rel`, or "" for a root file.
fn dirOf(src_rel: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, src_rel, '/')) |slash| return src_rel[0..slash];
    return "";
}

/// Known, deliberate upward edges that are *not* rot. Each entry is
/// `.{ importer, target }` in `src/`-relative form and must carry a reason in a
/// comment (CLAUDE rule 16: always say why).
fn isAllowedException(importer_rel: []const u8, target_rel: []const u8) bool {
    const exceptions = [_][2][]const u8{
        // core/bvh.zig's *tests* bake fixture meshes via geom.bake(). This is a
        // test-only edge: production bvh never imports geom, so the kernel stays
        // pure at runtime (see core/mesh.zig's header, which states the rule).
        .{ "core/bvh.zig", "geom/comptime.zig" },
        // core/capsule.zig's *tests* build a fixture BVH from the box map to
        // exercise move-and-slide against real walls/floor. Test-only edge,
        // same shape as the bvh one above: production capsule imports only
        // core/bvh.zig + core/math.zig (see core/capsule.zig's header).
        .{ "core/capsule.zig", "maps/box_map.zig" },
    };
    for (exceptions) |pair| {
        const importer_match = std.mem.eql(u8, importer_rel, pair[0]);
        const target_match = std.mem.eql(u8, target_rel, pair[1]);
        if (importer_match and target_match) return true;
    }
    return false;
}

/// Resolve an `@import` path string against the importer's directory, folding
/// `.` and `..` segments, into a `src/`-relative path. Pure string work — no
/// filesystem touch, so it cannot depend on cwd.
fn resolveImport(
    gpa: std.mem.Allocator,
    importer_dir: []const u8,
    import_path: []const u8,
) ![]u8 {
    assert(import_path.len > 0);
    var comps: [32][]const u8 = undefined;
    var count: u32 = 0;

    var base_it = std.mem.tokenizeScalar(u8, importer_dir, '/');
    while (base_it.next()) |segment| {
        assert(count < comps.len);
        comps[count] = segment;
        count += 1;
    }
    var import_it = std.mem.tokenizeScalar(u8, import_path, '/');
    while (import_it.next()) |segment| {
        if (std.mem.eql(u8, segment, ".")) continue;
        if (std.mem.eql(u8, segment, "..")) {
            if (count > 0) count -= 1;
            continue;
        }
        assert(count < comps.len);
        comps[count] = segment;
        count += 1;
    }
    return std.mem.join(gpa, "/", comps[0..count]);
}

/// True if the `@import` token at `hit` sits behind a `//` line comment. Cheap
/// guard so a path mentioned in a comment cannot trip a false violation.
fn isCommented(content: []const u8, hit: usize) bool {
    assert(hit <= content.len);
    var line_start = hit;
    while (line_start > 0 and content[line_start - 1] != '\n') line_start -= 1;
    assert(line_start <= hit);
    return std.mem.indexOf(u8, content[line_start..hit], "//") != null;
}

/// Scan one file's source for `@import("….zig")` edges and report any that
/// climb to a higher rank. Returns the violation count; pushes a precise
/// message per violation onto the step. Pure leaf over primitives so the loop
/// reads cleanly (CLAUDE rule 20).
fn scanImports(
    step: *std.Build.Step,
    gpa: std.mem.Allocator,
    importer_rel: []const u8,
    importer_dir: []const u8,
    importer_rank: u8,
    content: []const u8,
) !u32 {
    assert(importer_rel.len > 0);
    assert(importer_rank <= 5);
    const needle = "@import(\"";
    var violations: u32 = 0;
    var search_from: usize = 0;
    while (std.mem.indexOfPos(u8, content, search_from, needle)) |hit| {
        const path_start = hit + needle.len;
        const close = std.mem.indexOfScalarPos(u8, content, path_start, '"') orelse break;
        const import_str = content[path_start..close];
        search_from = close + 1;

        if (!std.mem.endsWith(u8, import_str, ".zig")) continue; // std / builtin
        if (isCommented(content, hit)) continue;

        const target_rel = try resolveImport(gpa, importer_dir, import_str);
        const target_rank = rankForPath(target_rel) orelse continue; // out of tree
        if (target_rank <= importer_rank) continue; // same or lower layer: fine
        if (isAllowedException(importer_rel, target_rel)) continue;

        try step.addError(
            "layer violation: {s} (rank {d}) imports {s} (rank {d}) — a lower layer must not import a higher one",
            .{ importer_rel, importer_rank, target_rel, target_rank },
        );
        violations += 1;
    }
    return violations;
}

/// `makeFn` for the `check-layers` step. Walks `src/`, classifies each `.zig`
/// file's rank, and scans its imports. Fails the build on the first
/// unclassified file or any upward import. Uses `b.graph.io` + the build-root
/// handle so it is independent of the invoking cwd.
fn checkLayerDag(step: *std.Build.Step, options: std.Build.Step.MakeOptions) anyerror!void {
    _ = options;
    const b = step.owner;
    const io = b.graph.io;
    const gpa = b.allocator;

    var src_dir = b.build_root.handle.openDir(io, "src", .{ .iterate = true }) catch |err|
        return step.fail("cannot open src/: {s}", .{@errorName(err)});
    defer src_dir.close(io);

    var walker = try src_dir.walk(gpa);
    defer walker.deinit();

    var violations: u32 = 0;
    var files_scanned: u32 = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.path, ".zig")) continue;

        // `entry.path` is `src/`-relative and valid only until the next
        // `walker.next`; everything below consumes it synchronously.
        const importer_rel = entry.path;
        const importer_rank = rankForPath(importer_rel) orelse return step.fail(
            "unclassified source '{s}' — add its directory to rankForDir/rankForRootFile in build.zig (ARCHITECTURE_CLEANUP item 8)",
            .{importer_rel},
        );

        const content = try src_dir.readFileAlloc(io, importer_rel, gpa, .limited(8 << 20));
        violations += try scanImports(step, gpa, importer_rel, dirOf(importer_rel), importer_rank, content);
        files_scanned += 1;
    }

    assert(files_scanned > 0); // src/ is never empty
    if (violations > 0) {
        return step.fail("layer DAG: {d} upward import(s) found (see errors above)", .{violations});
    }
}
