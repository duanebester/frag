//! Build script for frag.
//!
//! Locked decisions:
//!   1. Apple Silicon only — we do not honour `-Dtarget=...`. Everything runs
//!      on macOS; `build/ios.zig` also builds the games for an iPhone.
//!   2. Hand-rolled bindings to AppKit / Metal / QuartzCore via
//!      `objc_msgSend`. There is no `build.zig.zon` `.dependencies` block.
//!   3. One engine and one executable per game, `frag` and `fraghunt`, from a
//!      single source tree under `src/`.
//!
//! The frameworks list is intentionally minimal — every link line is a
//! supply chain risk in spirit (CLAUDE.md rule 12 + 23). We only add
//! frameworks we already use.

const std = @import("std");
const assert = std.debug.assert;

pub fn build(b: *std.Build) void {
    // Force aarch64-macos. We do not call `b.standardTargetOptions(...)`
    // because the engine runs on nothing else but an iPhone, which has a step
    // of its own (`build/ios.zig`). A bad `-Dtarget=...` should never silently
    // produce a binary that won't run on Apple Silicon.
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .aarch64,
        .os_tag = .macos,
    });

    // Optimization is left to the user (`-Doptimize=ReleaseFast` for perf
    // builds, default Debug for development).
    const optimize = b.standardOptimizeOption(.{});

    // Players get a quiet game: `core/log.zig` compiles its notes away in
    // every release build that does not ask for them.
    const wants_log = b.option(bool, "log", "Print notes for developers, such as frame times and the director's orders (default: only in Debug)") orelse (optimize == .debug);

    const exe = b.addExecutable(.{
        .name = "frag",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    linkGame(b, exe.root_module);
    b.installArtifact(exe);

    // `zig build run`
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run the frag executable");
    run_step.dependOn(&run_cmd.step);

    // `zig build hunt`: the hog hunt, a second game on the same engine.
    const hunt_exe = b.addExecutable(.{
        .name = "fraghunt",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/hunt.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    linkGame(b, hunt_exe.root_module);
    b.installArtifact(hunt_exe);
    const run_hunt = b.addRunArtifact(hunt_exe);
    run_hunt.step.dependOn(b.getInstallStep());
    run_hunt.addPassthruArgs();
    b.step("hunt", "Run the hog hunt").dependOn(&run_hunt.step);

    // `zig build test` — only the executable's root module has tests in
    // Phase 1. Future phases will add test-only modules under `src/core/`
    // and `src/jobs/`.
    // `-Dtest-filter=name` runs only matching tests, to isolate one
    // module's suite (Zig bakes filters into the test binary).
    const test_filters = b.option([]const []const u8, "test-filter", "Run only tests whose name contains this") orelse &.{};
    const exe_tests = b.addTest(.{ .root_module = exe.root_module, .filters = test_filters });
    const run_exe_tests = b.addRunArtifact(exe_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_exe_tests.step);
    const hunt_tests = b.addTest(.{ .root_module = hunt_exe.root_module, .filters = test_filters });
    test_step.dependOn(&b.addRunArtifact(hunt_tests).step);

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
    // that shouldn't pollute `zig build run`. The header of
    // `src/bot_soak.zig` says what the harness measures.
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
    run_bot_soak.addPassthruArgs();
    const bot_soak_step = b.step("bot-soak", "Run the Pass 8.9 8-bot LAN deathmatch soak");
    bot_soak_step.dependOn(&run_bot_soak.step);

    // `frag-server` — the headless dedicated server. Installed next to
    // `frag` so `zig build` produces both; no AppKit or Metal, so it
    // runs from a terminal at exactly the sim rate.
    const server_exe = b.addExecutable(.{
        .name = "frag-server",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/dedicated_server.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    server_exe.root_module.link_libc = true;
    b.installArtifact(server_exe);
    const run_server = b.addRunArtifact(server_exe);
    run_server.addPassthruArgs();
    const server_step = b.step("server", "Run the headless dedicated server");
    server_step.dependOn(&run_server.step);
    const server_tests = b.addTest(.{ .root_module = server_exe.root_module, .filters = test_filters });
    test_step.dependOn(&b.addRunArtifact(server_tests).step);

    // `zig build vopr` — the deterministic simulation tester. Plays
    // seeded matches over the simulated network (`net/sim_network.zig`)
    // and prints a replay command for any seed that fails. CPU-only.
    const vopr_exe = b.addExecutable(.{
        .name = "vopr",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/vopr.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    vopr_exe.root_module.link_libc = true;
    const run_vopr = b.addRunArtifact(vopr_exe);
    run_vopr.step.dependOn(b.getInstallStep());
    run_vopr.addPassthruArgs();
    const vopr_step = b.step("vopr", "Run the deterministic simulation tester over random seeds");
    vopr_step.dependOn(&run_vopr.step);

    // `zig build map-score` — plays duels between bot styles and scores the
    // map. Without a map it checks the scoring on deliberately broken ones.
    const score_exe = b.addExecutable(.{
        .name = "map-score",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/map_score.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    score_exe.root_module.link_libc = true;
    const run_score = b.addRunArtifact(score_exe);
    run_score.addPassthruArgs();
    const score_step = b.step("map-score", "Score maps by playing duels on them, or test the scoring");
    score_step.dependOn(&run_score.step);

    // One fixed seed of the VOPR runs under `zig build test`. Exploring a
    // map takes 2 s with optimization and 50 s without, so a Debug build
    // tests this in ReleaseSafe, which keeps every assert.
    const vopr_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/vopr.zig"),
            .target = target,
            .optimize = if (optimize == .debug) .safe else optimize,
        }),
        .filters = test_filters,
    });
    vopr_tests.root_module.link_libc = true;
    const run_vopr_tests = b.addRunArtifact(vopr_tests);
    test_step.dependOn(&run_vopr_tests.step);

    // Playing duels explores a map too, so these tests are optimized as well.
    const score_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/map_score.zig"),
            .target = target,
            .optimize = if (optimize == .debug) .safe else optimize,
        }),
        .filters = test_filters,
    });
    score_tests.root_module.link_libc = true;
    test_step.dependOn(&b.addRunArtifact(score_tests).step);

    // `zig build stress` — the perf tier 3 render stress-scene sweep.
    // Unlike the two CPU benches above, this one *does* link the Metal /
    // Foundation frameworks: it drives the production render graph against
    // an offscreen `MTLTexture` to find render-scaling cliffs (draw calls,
    // instances, triangles). It stays headless — no Cocoa/AppKit window,
    // no CoreVideo display link, no audio — so it runs in CI like
    // `bot-soak`, just with a GPU.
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
    run_stress.addPassthruArgs();
    const stress_step = b.step("stress", "Run the perf tier 3 render stress-scene sweep");
    stress_step.dependOn(&run_stress.step);

    const field_lab = b.addRunArtifact(stress_exe);
    field_lab.addArg("--field-lab");
    field_lab.addPassthruArgs();
    b.step("field-lab", "Compare rasterized and direct field rendering offscreen").dependOn(&field_lab.step);

    // Fold the stress harness's pure-helper tests (grid geometry counts,
    // `buildGrid`, `isCliff`) into `zig build test`. Reusing
    // `stress_exe.root_module` inherits its framework/SDK link config, so
    // the Metal-touching imports still compile even though the tests
    // themselves exercise only the device-free helpers (CLAUDE rule 23:
    // an unrun test is a latent bug report).
    const stress_tests = b.addTest(.{ .root_module = stress_exe.root_module });
    const run_stress_tests = b.addRunArtifact(stress_tests);
    test_step.dependOn(&run_stress_tests.step);

    // `zig build latency` — the perf tier 2 deterministic
    // click-to-photon harness. CPU-only like `bench` / `bot-soak`: it
    // models the input→present pipeline depth from `limits.zig` +
    // `platform/clock.zig` and feeds a synthetic distribution through
    // the production `telemetry/latency_stats.zig` correlation, gating
    // the worst-case against the 50 ms NSEvent budget. No Metal,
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
    run_latency.addPassthruArgs();
    const latency_step = b.step("latency", "Run the perf tier 2 deterministic click-to-photon harness");
    latency_step.dependOn(&run_latency.step);

    // Fold the latency harness's tests (the model bounds, the synthetic
    // distribution, the end-to-end correlation) into `zig build test`.
    const latency_tests = b.addTest(.{ .root_module = latency_exe.root_module });
    const run_latency_tests = b.addRunArtifact(latency_tests);
    test_step.dependOn(&run_latency_tests.step);

    // `zig build perf-gate` — the perf tier 5 regression gate. Runs
    // the three headless benches (`bench`, `bot-soak`, `stress`) and
    // fails the build (non-zero exit) the moment any gated row regresses
    // past its target. Each bench folds its `printRow` verdicts
    // into a `bench/util.zig` `Verdict` and calls `exitOnFailure`, so a
    // FAIL row exits the process non-zero; `addRunArtifact` then treats
    // that as a step failure and the whole gate goes red. This is the
    // build-time enforcement: numbers written down by hand fail nothing.
    //
    // Run it in CI with `-Doptimize=ReleaseFast`: the gates encode
    // ReleaseFast budgets, and a Debug build is 5–10× slower (the
    // benches print that warning themselves), so a Debug `perf-gate`
    // will FAIL by design. Fresh run artifacts (not the `bench` /
    // `bot-soak` / `stress` step instances) keep `perf-gate` from
    // double-running when a dev invokes those steps directly.
    //
    // The tier 5 hitch gate is deliberately *not* here: it instruments
    // the live windowed engine (`zig build run`) and reports its
    // PASS/FAIL at shutdown — it has no headless, CI-runnable form.
    const perf_gate_step = b.step("perf-gate", "Run the perf tier 5 regression gate (bench + bot-soak + stress + latency + vopr; non-zero exit on any [FAIL])");

    const pg_bench = b.addRunArtifact(bench_exe);
    pg_bench.step.dependOn(b.getInstallStep());
    perf_gate_step.dependOn(&pg_bench.step);

    const pg_bot_soak = b.addRunArtifact(bot_soak_exe);
    pg_bot_soak.step.dependOn(b.getInstallStep());
    perf_gate_step.dependOn(&pg_bot_soak.step);

    const pg_stress = b.addRunArtifact(stress_exe);
    pg_stress.step.dependOn(b.getInstallStep());
    perf_gate_step.dependOn(&pg_stress.step);

    // The perf tier 2 deterministic click-to-photon gate joins the
    // headless gate: it is CPU-only and needs no display, so unlike the
    // live NSEvent witness (`zig build run` shutdown summary) it runs in
    // CI. A constant deepening the modelled pipeline past the 50 ms
    // budget turns this row red.
    const pg_latency = b.addRunArtifact(latency_exe);
    pg_latency.step.dependOn(b.getInstallStep());
    perf_gate_step.dependOn(&pg_latency.step);

    // The VOPR over a fixed batch: 32 seeds from one pinned base, so a
    // red gate names a seed that replays exactly. `zig build vopr` keeps
    // exploring fresh seeds; this keeps known ground from regressing.
    // Built for speed even in a debug gate, but with every assertion: half
    // of what it finds is an assertion that fails.
    const pg_vopr_exe = b.addExecutable(.{
        .name = "vopr-gate",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/vopr.zig"),
            .target = target,
            .optimize = .safe,
        }),
    });
    pg_vopr_exe.root_module.link_libc = true;
    const pg_vopr = b.addRunArtifact(pg_vopr_exe);
    pg_vopr.step.dependOn(b.getInstallStep());
    pg_vopr.addArgs(&.{ "--base-seed", "0xF4A6", "--seeds", "32" });
    perf_gate_step.dependOn(&pg_vopr.step);
    const pg_teams = b.addRunArtifact(pg_vopr_exe);
    pg_teams.step.dependOn(b.getInstallStep());
    pg_teams.addArgs(&.{ "--match", "teams", "--base-seed", "0xF4A6", "--seeds", "16" });
    perf_gate_step.dependOn(&pg_teams.step);
    const pg_messy = b.addRunArtifact(pg_vopr_exe);
    pg_messy.step.dependOn(b.getInstallStep());
    pg_messy.addArgs(&.{ "--connections", "messy", "--base-seed", "0xF4A6", "--seeds", "16" });
    perf_gate_step.dependOn(&pg_messy.step);
    const pg_steps = b.addRunArtifact(pg_vopr_exe);
    pg_steps.step.dependOn(b.getInstallStep());
    pg_steps.addArgs(&.{ "--scenario", "scenarios/step_fight.zon", "--base-seed", "0xF4A6", "--seeds", "16" });
    // It names its map by a path from here.
    pg_steps.setCwd(b.path("."));
    perf_gate_step.dependOn(&pg_steps.step);
    const pg_hunt = b.addRunArtifact(pg_vopr_exe);
    pg_hunt.step.dependOn(b.getInstallStep());
    pg_hunt.addArgs(&.{ "--match", "hunt", "--base-seed", "0xF4A6", "--seeds", "32" });
    perf_gate_step.dependOn(&pg_hunt.step);
    // Team matches try out every new layout of the map on all cores, which
    // would spoil anything measured meanwhile. The timings go first.
    for ([_]*std.Build.Step{ &pg_vopr.step, &pg_teams.step, &pg_messy.step, &pg_steps.step, &pg_hunt.step }) |played| {
        for ([_]*std.Build.Step{ &pg_bench.step, &pg_bot_soak.step, &pg_stress.step, &pg_latency.step }) |timed| played.dependOn(timed);
    }

    // The games and the server follow `-Dlog`. The rest are tools that people
    // run to read what they print, so they always print all of it.
    const game_options = b.addOptions();
    game_options.addOption(bool, "log", wants_log);
    for ([_]*std.Build.Module{ exe.root_module, hunt_exe.root_module, server_exe.root_module }) |module| module.addOptions("build_options", game_options);
    @import("build/ios.zig").addSteps(b, optimize, wants_log);
    const tool_options = b.addOptions();
    tool_options.addOption(bool, "log", true);
    for ([_]*std.Build.Module{
        bench_exe.root_module,   bot_soak_exe.root_module, score_exe.root_module,
        score_tests.root_module, stress_exe.root_module,   latency_exe.root_module,
    }) |module| module.addOptions("build_options", tool_options);
    // The VOPR plays whole games for its own few lines, and theirs would bury
    // them.
    const quiet_options = b.addOptions();
    quiet_options.addOption(bool, "log", false);
    for ([_]*std.Build.Module{ vopr_exe.root_module, vopr_tests.root_module, pg_vopr_exe.root_module }) |module| module.addOptions("build_options", quiet_options);

    // `zig build check-layers` — architectural rot insurance. Scans every
    // `@import` under `src/` and fails if a lower layer reaches up into a
    // higher one. This is
    // the build-time analogue of `core/arena.zig`'s sentinel allocator: the
    // allocator catches alloc-after-init rot at runtime; this catches
    // architectural rot at build time. It runs as a host tool (Zig 0.17
    // removed custom `makeFn` steps) so the file walk only happens when this
    // step is in the graph — i.e. on `zig build check-layers` and
    // `zig build test`, never on `run`.
    const check_layers_exe = b.addExecutable(.{
        .name = "check_layers",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/check_layers.zig"),
            .target = b.graph.host,
            .optimize = .debug,
        }),
    });
    const run_check_layers = b.addRunArtifact(check_layers_exe);
    run_check_layers.addDirectoryArg(b.path("src"));
    const check_layers = &run_check_layers.step;
    const check_layers_step = b.step("check-layers", "Enforce the source-tree layer DAG (no lower layer imports a higher one)");
    check_layers_step.dependOn(check_layers);

    // Fold the check into `zig build test` so CI enforces it for free — the
    // guardrail is worthless if nobody remembers to run it (CLAUDE rule 8).
    test_step.dependOn(check_layers);
}

/// Link what every game needs from macOS.
fn linkGame(b: *std.Build, mod: *std.Build.Module) void {
    // Apple system frameworks. Phase 1 needs:
    //   - Cocoa:       NSApplication, NSWindow, NSEvent, autorelease pool
    //   - Foundation:  NSString, NSDate, NSDefaultRunLoopMode
    //   - QuartzCore:  CAMetalLayer
    //   - Metal:       MTLDevice, MTLCommandQueue, MTLRenderPassDescriptor
    //   - CoreGraphics:CGMainDisplayID, CGSize / CGRect (via Foundation)
    //   - CoreVideo:   CVDisplayLink (Phase 6 will use it; harmless to link)
    //   - IOKit:       IOHIDManager (NOT used in Phase 1, deferred to §10
    //                  until it is needed). Excluded from the link line for now.
    //   - AppKit:      pulled in transitively by Cocoa, listed for clarity
    //
    // libc gives us libSystem and the macOS dynamic linker. Without it
    // we can't resolve any Apple framework symbols.
    mod.link_libc = true;

    // The Zig compiler ships frameworks/headers stubs only for libc;
    // anything else (libobjc, the AppKit/Metal frameworks) lives in
    // the active Xcode SDK. Resolve it via `xcrun --show-sdk-path` and
    // hand the framework / library / include search paths to the
    // module. This is the same trick `zig_objc/build.zig` uses; we
    // inline a copy here per CLAUDE rule 12 (zero dependencies).
    addAppleSdkPaths(b, mod) catch |err| {
        std.debug.panic("failed to locate Xcode SDK: {s}", .{@errorName(err)});
    };

    // ObjC runtime (`-lobjc`) is required for `objc_msgSend`,
    // `sel_registerName`, and friends.
    mod.linkSystemLibrary("objc", .{});
    mod.linkFramework("Cocoa", .{});
    mod.linkFramework("AppKit", .{});
    mod.linkFramework("Foundation", .{});
    mod.linkFramework("QuartzCore", .{});
    mod.linkFramework("Metal", .{});
    mod.linkFramework("CoreGraphics", .{});
    mod.linkFramework("CoreText", .{});
    mod.linkFramework("CoreVideo", .{});
    // Phase 7 Pass 7.5 — audio. AudioToolbox is the umbrella
    // framework that exports the AU C API (AudioComponentFindNext,
    // AudioUnitSetProperty, AudioOutputUnitStart, ...). CoreAudio
    // is needed for AudioStreamBasicDescription's struct types and
    // the OSStatus error codes. AudioUnit.framework is a symlink to
    // AudioToolbox on modern macOS so we don't link it separately.
    mod.linkFramework("AudioToolbox", .{});
    mod.linkFramework("CoreAudio", .{});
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
