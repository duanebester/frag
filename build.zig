//! Build script for gooey3.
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
        .name = "gooey3",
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
    const run_step = b.step("run", "Run the gooey3 executable");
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
