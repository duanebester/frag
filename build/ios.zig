//! `zig build ios-device`: the game as an iPhone app. `zig build ios-hunt` is
//! the hog hunt, as an app beside it.
//!
//! It compiles a game's entry point for iOS, wraps it in an app with an Info.plist,
//! signs it, then installs and starts it with `xcrun`. There is no Xcode
//! project. The recipe comes from Gooey's `build/ios.zig`.
//!
//! There is no step for the iOS Simulator, because its Metal has no tile
//! shaders, and the effects read the scene's depth with one (`fx_depths` in
//! `gfx/shaders.zig`).

const std = @import("std");

/// An app of its own on the phone.
const App = struct {
    /// The step that builds it.
    step: []const u8,
    about: []const u8,
    id: []const u8,
    /// Its program.
    name: []const u8,
    /// Under its icon.
    title: []const u8,
    /// Its entry point.
    root: []const u8,
    /// More for its Info.plist.
    info: []const u8,
    /// Its page in the iPhone's settings, or null.
    settings: ?[]const u8,
};

const APPS = [_]App{
    .{
        .step = "ios-device",
        .about = "Build, sign and start the game on an iPhone (-Dios-profile, -Dios-device-id)",
        .id = "com.duanebester.frag",
        .name = "frag",
        .title = "frag",
        .root = "src/main.zig",
        .info = "",
        .settings = null,
    },
    .{
        .step = "ios-hunt",
        .about = "The same for the hog hunt, which is an app beside frag",
        .id = "com.duanebester.fraghunt",
        .name = "fraghunt",
        .title = "Hog Hunt",
        .root = "src/hunt.zig",
        .info = hunt_info,
        .settings = hunt_settings,
    },
};
const MINIMUM_IOS: std.SemanticVersion = .{ .major = 18, .minor = 0, .patch = 0 };

const FRAMEWORKS = [_][]const u8{ "UIKit", "Foundation", "QuartzCore", "Metal", "CoreGraphics", "CoreText", "CoreMotion", "AudioToolbox" };

pub fn addSteps(b: *std.Build, optimize: std.lang.Optimize, wants_log: bool) void {
    const profile = b.option([]const u8, "ios-profile", "The .mobileprovision for the iPhone app; it must cover its bundle ID and the phone");
    const identity = b.option([]const u8, "ios-identity", "Signing identity for the iPhone app (default: Apple Development)") orelse "Apple Development";
    const phone = b.option([]const u8, "ios-device-id", "Phone to install on, as `xcrun devicectl list devices` names it");

    for (&APPS) |*app| {
        const step = b.step(app.step, app.about);
        const signing_profile = profile orelse {
            step.dependOn(&b.addFail(b.fmt("{s}: pass -Dios-profile=<file.mobileprovision> for {s}", .{ app.step, app.id })).step);
            continue;
        };
        const id = phone orelse {
            step.dependOn(&b.addFail(b.fmt("{s}: pass -Dios-device-id=<id>; `xcrun devicectl list devices` lists them", .{app.step})).step);
            continue;
        };
        const options = b.addOptions();
        options.addOption(bool, "log", wants_log);
        addDevice(b, step, app, optimize, options, .{ .profile = signing_profile, .identity = identity, .phone = id });
    }
}

const Signing = struct { profile: []const u8, identity: []const u8, phone: []const u8 };

fn addDevice(b: *std.Build, step: *std.Build.Step, app: *const App, optimize: std.lang.Optimize, build_options: *std.Build.Step.Options, signing: Signing) void {
    const files = addBundle(b, app, optimize, build_options) orelse return step.dependOn(&b.addFail(b.fmt("{s}: no iPhoneOS SDK", .{app.step})).step);
    _ = files.addCopyFile(.{ .cwd_relative = signing.profile }, "embedded.mobileprovision");

    // A phone refuses an app whose signature claims anything but what its
    // profile grants, so the entitlements are taken from there.
    const decode = b.addSystemCommand(&.{ "security", "cms", "-D", "-i", signing.profile, "-o" });
    const plist = decode.addOutputFileArg("profile.plist");
    const extract = b.addSystemCommand(&.{ "plutil", "-extract", "Entitlements", "xml1", "-o" });
    const entitlements = extract.addOutputFileArg("entitlements.plist");
    extract.addFileArg(plist);
    const signed = addSignedCopy(b, app, files, signing.identity, entitlements);

    const install = b.addSystemCommand(&.{ "xcrun", "devicectl", "device", "install", "app", "--device", signing.phone });
    install.addDirectoryArg(signed);
    const launch = b.addSystemCommand(&.{ "xcrun", "devicectl", "device", "process", "launch", "--terminate-existing", "--device", signing.phone, app.id });
    launch.addPassthruArgs();
    launch.step.dependOn(&install.step);
    step.dependOn(&launch.step);
}

/// The app's files, unsigned. Null without the SDK, so that a Mac that has
/// only the command line tools still builds everything else.
fn addBundle(b: *std.Build, app: *const App, optimize: std.lang.Optimize, build_options: *std.Build.Step.Options) ?*std.Build.Step.WriteFile {
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .aarch64,
        .os_tag = .ios,
        .os_version_min = .{ .semver = MINIMUM_IOS },
        .abi = .none,
    });
    const sdk = std.zig.system.darwin.getSdk(b.allocator, b.graph.io, &target.result) orelse return null;
    const module = b.createModule(.{
        .root_source_file = b.path(app.root),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    module.addOptions("build_options", build_options);
    module.addSystemFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "System/Library/Frameworks" }) });
    module.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr/include" }) });
    module.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr/lib" }) });
    module.linkSystemLibrary("objc", .{});
    for (FRAMEWORKS) |framework| module.linkFramework(framework, .{});

    const files = b.addWriteFiles();
    _ = files.addCopyFile(link(b, app, module), app.name);
    _ = files.add("Info.plist", b.fmt(info_plist, .{
        .id = app.id,
        .name = app.name,
        .title = app.title,
        .info = app.info,
        .minimum = b.fmt("{d}.{d}", .{ MINIMUM_IOS.major, MINIMUM_IOS.minor }),
    }));
    if (app.settings) |page| _ = files.add("Settings.bundle/Root.plist", page);
    return files;
}

/// The phone's SDK lists libSystem for arm64e only, and Zig's linker then finds
/// none of it for arm64. Apple's linker accepts it, so it links for the phone.
fn link(b: *std.Build, app: *const App, module: *std.Build.Module) std.Build.LazyPath {
    const object = b.addObject(.{ .name = app.name, .root_module = module });
    object.bundle_compiler_rt = true;
    const clang = b.addSystemCommand(&.{ "xcrun", "--sdk", "iphoneos", "clang", "-arch", "arm64", "-lobjc" });
    clang.addArg(b.fmt("-miphoneos-version-min={d}.{d}", .{ MINIMUM_IOS.major, MINIMUM_IOS.minor }));
    for (FRAMEWORKS) |framework| clang.addArgs(&.{ "-framework", framework });
    clang.addFileArg(object.getEmittedBin());
    clang.addArg("-o");
    return clang.addOutputFileArg(app.name);
}

/// `codesign` changes the app, so it gets a copy outside the shared cache.
fn addSignedCopy(b: *std.Build, app: *const App, files: *std.Build.Step.WriteFile, identity: []const u8, entitlements: std.Build.LazyPath) std.Build.LazyPath {
    const copy = b.addSystemCommand(&.{"ditto"});
    copy.addDirectoryArg(files.getDirectory());
    const folder = b.fmt("{s}.app", .{app.name});
    const bundle = copy.addOutputDirectoryArg(folder);
    const sign = b.addSystemCommand(&.{ "codesign", "--force", "--sign", identity, "--entitlements" });
    sign.addFileArg(entitlements);
    sign.addDirectoryArg(bundle);
    // Whoever takes this waits for the signature as well.
    const signed = b.addWriteFiles();
    signed.step.dependOn(&sign.step);
    return signed.addCopyDirectory(bundle, folder, .{});
}

/// Landscape on an iPhone, at up to 120 Hz, with one scene whose delegate
/// `platform/uikit.zig` makes.
const info_plist =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    \\<plist version="1.0">
    \\<dict>
    \\    <key>CFBundleIdentifier</key><string>{[id]s}</string>
    \\    <key>CFBundleExecutable</key><string>{[name]s}</string>
    \\    <key>CFBundleName</key><string>{[title]s}</string>
    \\    <key>CFBundlePackageType</key><string>APPL</string>
    \\    <key>CFBundleVersion</key><string>1</string>
    \\    <key>CFBundleShortVersionString</key><string>0.1</string>
    \\    <key>CFBundleSupportedPlatforms</key><array><string>iPhoneOS</string></array>
    \\    <key>LSRequiresIPhoneOS</key><true/>
    \\    <key>MinimumOSVersion</key><string>{[minimum]s}</string>
    \\    <key>UIDeviceFamily</key><array><integer>1</integer></array>
    \\    <key>UILaunchScreen</key><dict/>
    \\    <key>UIRequiresFullScreen</key><true/>
    \\    <key>CADisableMinimumFrameDurationOnPhone</key><true/>
    \\    <key>UISupportedInterfaceOrientations</key>
    \\    <array>
    \\        <string>UIInterfaceOrientationLandscapeRight</string>
    \\        <string>UIInterfaceOrientationLandscapeLeft</string>
    \\    </array>
    \\    <key>UIApplicationSceneManifest</key>
    \\    <dict><key>UIApplicationSupportsMultipleScenes</key><false/></dict>
    \\{[info]s}
    \\</dict>
    \\</plist>
    \\
;

/// Without these iOS never asks the player about the local network, and nobody
/// finds anybody. The service is `SERVICE` in `src/hunt.zig`.
const hunt_info =
    \\    <key>NSLocalNetworkUsageDescription</key><string>Hunt together with people on the same Wi-Fi.</string>
    \\    <key>NSBonjourServices</key><array><string>_hoghunt._udp</string></array>
;

/// `engine.zig` reads the switch by its key when the app comes to the front.
const hunt_settings =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    \\<plist version="1.0">
    \\<dict>
    \\    <key>PreferenceSpecifiers</key>
    \\    <array>
    \\        <dict>
    \\            <key>Type</key><string>PSGroupSpecifier</string>
    \\            <key>FooterText</key><string>Bends a shot that narrowly misses a hog slightly onto it. When you join a game that someone else started, it is off.</string>
    \\        </dict>
    \\        <dict>
    \\            <key>Type</key><string>PSToggleSwitchSpecifier</string>
    \\            <key>Title</key><string>Aim help</string>
    \\            <key>Key</key><string>aim_help</string>
    \\            <key>DefaultValue</key><true/>
    \\        </dict>
    \\    </array>
    \\</dict>
    \\</plist>
    \\
;
