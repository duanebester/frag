//! Looks: a second way to color the whole game, written in Metal and picked
//! by the player (`--look`). `L` changes between it and the usual day look.
//!
//! A look file holds up to six functions, one per layer. Each is given a
//! point and returns its color. Those left out keep their day colors:
//!
//!     float3 paint_map(MapPoint p)        the walls, floors and lamps
//!     float3 paint_city(MapPoint p)       the towers around the map
//!     float3 paint_sky(SkyPoint p)
//!     float3 paint_player(PlayerPoint p)
//!     float3 paint_gun(GunPoint p)        your own, without its ammo display
//!     float4 paint_smoke(SmokePoint p)    grenade blasts
//!
//! `look_types.metal` lists what each is given, and `src/looks/noir.metal` is
//! a short one to copy. The game reads a file again whenever it is saved. A
//! mistake in it is printed with its line, and the last good version stays.
//!
//! The entry points belong to the game (`look_entries.metal`), so a look can
//! change colors but not where or how far away anything is. It never leaves
//! the player's machine.
const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");
const objc = @import("../platform/objc.zig");
const cocoa = @import("../platform/cocoa.zig");
const pipelines = @import("pipelines.zig");
const shaders = @import("shaders.zig");
const smoke = @import("smoke.zig");

pub const Named = struct {
    name: []const u8,
    text: []const u8,
    /// Dark bullet holes would vanish on Tron's black glass, so looks show
    /// them as embers unless they are as bright as day.
    holes_glow: bool = true,
};

/// The built-in looks. `L` puts on the first one if nobody asked for another.
pub const named = [_]Named{
    .{ .name = "tron", .text = @embedFile("../looks/tron.metal") },
    .{ .name = "noir", .text = @embedFile("../looks/noir.metal") },
    .{ .name = "zenith", .text = @embedFile("../looks/zenith.metal") },
    .{ .name = "sumi", .text = @embedFile("../looks/sumi.metal") },
    .{ .name = "sumi-harvest", .text = @embedFile("../looks/sumi_harvest.metal") },
    .{ .name = "day+", .text = @embedFile("../looks/day_plus.metal"), .holes_glow = false },
};

pub fn find(name: []const u8) ?[]const u8 {
    comptime assert(named.len > 0);
    for (named) |entry| {
        assert(entry.text.len > 0);
        if (std.mem.eql(u8, entry.name, name)) return entry.text;
    }
    return null;
}

/// Whether `name` is a file rather than a built-in look.
pub fn isFile(name: []const u8) bool {
    assert(name.len > 0);
    return find(name) == null and std.mem.endsWith(u8, name, ".metal");
}

/// One draw, with a pipeline of its own.
pub const Layer = enum { map, player, gun, smoke };
const States = std.enums.EnumArray(Layer, objc.Id);

pub const Options = struct {
    io: std.Io,
    /// A built-in look or a path that ends in `.metal`. Must outlive the look.
    name: []const u8,
    worn: bool,
    device: objc.Id,
    formats: pipelines.Formats,
    /// The usual shaders of the map, or null if it cannot change its look.
    map_msl: ?[:0]const u8,
    player_msl: [:0]const u8,
    now_ns: u64,
};

pub const Look = struct {
    /// What a player with a file is told about it.
    pub const News = enum { none, reloaded, mistaken };

    options: Options,
    worn: bool,
    /// Null where the look has nothing to say.
    states: States,
    news: News,
    news_ns: u64,
    checked_ns: u64,
    /// The version of the file that was last read.
    stamp: Stamp,
    /// Builds pipelines while the game plays on, because Metal takes up to
    /// half a second. Until it is `finished`, it alone uses what follows.
    worker: ?std.Thread,
    finished: std.atomic.Value(bool),
    /// What it made, or null after a mistake.
    built: ?States,
    text: [limits.MAX_LOOK_FILE_BYTES]u8,
    /// One layer's shaders with the look in the middle.
    source: [limits.MAX_LOOK_SOURCE_BYTES]u8,

    /// The pipeline to draw `layer` with, or null for the usual one.
    pub fn stateFor(self: *const Look, layer: Layer) objc.Id {
        assert(self.options.device != null);
        return if (self.worn) self.states.get(layer) else null;
    }

    pub fn holesGlow(self: *const Look) bool {
        assert(self.options.name.len > 0);
        comptime assert(named.len > 0);
        if (!self.worn) return false;
        for (named) |entry| {
            if (std.mem.eql(u8, entry.name, self.options.name)) return entry.holes_glow;
        }
        return true;
    }
};

const Stamp = struct { modified_ns: i96, bytes: u64 };

/// A look that is worn from the start is ready on return. Another one is built
/// in the background. A file with a mistake is no reason to stop: the game
/// starts in the usual look and picks the file up once it is saved again.
pub noinline fn initInPlace(self: *Look, options: *const Options) !void {
    assert(options.device != null);
    assert(options.name.len > 0);
    self.options = options.*;
    self.worn = options.worn;
    self.states = .initFill(null);
    self.news = .none;
    self.news_ns = options.now_ns;
    self.checked_ns = options.now_ns;
    self.stamp = if (isFile(options.name)) try stampOf(options) else .{ .modified_ns = 0, .bytes = 0 };
    self.worker = null;
    self.finished = .init(false);
    self.built = null;
    if (!options.worn) return start(self);
    work(self);
    putOn(self);
    if (self.news == .reloaded) self.news = .none;
}

pub fn deinit(self: *Look) void {
    if (self.worker) |worker| {
        worker.join();
        if (self.built) |*built| releaseAll(built);
    }
    self.worker = null;
    releaseAll(&self.states);
    assert(self.states.get(.map) == null);
}

/// Read the file again if it was saved, and put on what has been built since
/// the last frame. No frame may be in flight, because the old pipelines go.
pub fn refresh(self: *Look, now_ns: u64) void {
    assert(now_ns >= self.checked_ns);
    if (self.worker) |worker| {
        if (!self.finished.load(.acquire)) return;
        worker.join();
        self.worker = null;
        self.news_ns = now_ns;
        putOn(self);
    }
    assert(self.worker == null);
    if (!isFile(self.options.name)) return;
    if (now_ns - self.checked_ns < CHECK_NS) return;
    self.checked_ns = now_ns;
    // Some editors replace the file, so for a moment there may be none.
    const stamp = stampOf(&self.options) catch return;
    if (std.meta.eql(stamp, self.stamp)) return;
    self.stamp = stamp;
    start(self) catch |err| std.debug.print("error: cannot reload {s}: {s}\n", .{ self.options.name, @errorName(err) });
}
const CHECK_NS: u64 = 250 * std.time.ns_per_ms;

fn start(self: *Look) !void {
    assert(self.worker == null);
    self.finished.store(false, .monotonic);
    self.worker = try std.Thread.spawn(.{ .stack_size = 512 * 1024 }, work, .{self});
    assert(self.worker != null);
}

fn work(self: *Look) void {
    assert(self.options.device != null);
    self.built = read(self) catch null;
    self.finished.store(true, .release);
}

/// All layers change at once, or none after a mistake.
fn putOn(self: *Look) void {
    assert(self.worker == null);
    assert(self.finished.load(.monotonic));
    const built = self.built orelse {
        self.news = .mistaken;
        return;
    };
    self.built = null;
    releaseAll(&self.states);
    self.states = built;
    if (isFile(self.options.name)) self.news = .reloaded;
}

/// What to show the player, or null. A mistake stays until it is mended.
pub fn notice(self: *const Look, now_ns: u64) ?[]const u8 {
    assert(now_ns >= self.news_ns);
    return switch (self.news) {
        .none => null,
        .reloaded => if (now_ns - self.news_ns < NEWS_NS) "LOOK RELOADED" else null,
        .mistaken => "THE LOOK FILE HAS A MISTAKE. SEE THE TERMINAL",
    };
}
const NEWS_NS: u64 = 1500 * std.time.ns_per_ms;

fn stampOf(options: *const Options) !Stamp {
    assert(isFile(options.name));
    const stat = try std.Io.Dir.cwd().statFile(options.io, options.name, .{});
    return .{ .modified_ns = stat.mtime.nanoseconds, .bytes = stat.size };
}

fn read(self: *Look) !States {
    if (find(self.options.name)) |text| return buildAll(self, text);
    const text = std.Io.Dir.cwd().readFile(self.options.io, self.options.name, &self.text) catch |err| {
        std.debug.print("error: cannot read {s}: {s}\n", .{ self.options.name, @errorName(err) });
        return err;
    };
    assert(text.len <= self.text.len);
    if (faultIn(text)) |reason| {
        std.debug.print("error: {s} {s}\n", .{ self.options.name, reason });
        return error.UnfitLook;
    }
    return buildAll(self, text) catch |err| {
        // Metal only misses a brace at the end of the game's own shaders, so
        // its message names a file that the player does not have.
        const open = openBraces(text);
        if (open != 0) std.debug.print("error: {s} has {d} {s}\n", .{ self.options.name, @abs(open), if (open > 0) "{ without a }" else "} without a {" });
        return err;
    };
}

/// How many `{` outside of `//` comments lack their `}`. Negative if there are
/// too many `}`.
fn openBraces(text: []const u8) i32 {
    assert(text.len < limits.MAX_LOOK_FILE_BYTES);
    var open: i32 = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const code = line[0 .. std.mem.indexOf(u8, line, "//") orelse line.len];
        open += @intCast(std.mem.countScalar(u8, code, '{'));
        open -= @intCast(std.mem.countScalar(u8, code, '}'));
    }
    assert(@abs(open) <= text.len);
    return open;
}

/// What is wrong with the file before Metal sees it, or null.
fn faultIn(text: []const u8) ?[]const u8 {
    if (text.len == limits.MAX_LOOK_FILE_BYTES) return std.fmt.comptimePrint("is {d} KB or more", .{limits.MAX_LOOK_FILE_BYTES / 1024});
    assert(text.len < limits.MAX_LOOK_FILE_BYTES);
    if (std.mem.indexOfScalar(u8, text, 0) != null) return "is not a text file";
    // Whoever cuts holes in walls sees through them.
    if (std.mem.indexOf(u8, text, "discard_fragment") != null) return "uses discard_fragment, but a look may only change colors";
    for (PAINTERS) |painter| {
        if (defines(text, painter.function)) return null;
    }
    return "has none of paint_map, paint_city, paint_sky, paint_player, paint_gun and paint_smoke";
}

const Painter = struct { function: []const u8, flag: []const u8, layer: Layer };
const PAINTERS = [_]Painter{
    .{ .function = "paint_map", .flag = "PAINTS_MAP", .layer = .map },
    .{ .function = "paint_city", .flag = "PAINTS_CITY", .layer = .map },
    .{ .function = "paint_sky", .flag = "PAINTS_SKY", .layer = .map },
    .{ .function = "paint_player", .flag = "PAINTS_PLAYER", .layer = .player },
    .{ .function = "paint_gun", .flag = "PAINTS_GUN", .layer = .gun },
    .{ .function = "paint_smoke", .flag = "PAINTS_SMOKE", .layer = .smoke },
};

/// Whether `text` has `function` outside of a `//` comment.
fn defines(text: []const u8, function: []const u8) bool {
    assert(function.len > 0);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const code = line[0 .. std.mem.indexOf(u8, line, "//") orelse line.len];
        const at = std.mem.indexOf(u8, code, function) orelse continue;
        const rest = std.mem.trimStart(u8, code[at + function.len ..], " ");
        if (std.mem.startsWith(u8, rest, "(")) return true;
    }
    return false;
}

fn buildAll(self: *Look, text: []const u8) !States {
    assert(text.len > 0);
    const pool = cocoa.pushAutoreleasePool();
    defer cocoa.popAutoreleasePool(pool);

    var states: States = .initFill(null);
    errdefer releaseAll(&states);
    for (std.enums.values(Layer)) |layer| states.set(layer, try build(self, layer, text));
    return states;
}

fn releaseAll(states: *States) void {
    for (&states.values) |*state| {
        if (state.* != null) objc.msg0(void, state.*, objc.sel("release"));
        state.* = null;
        assert(state.* == null);
    }
}

fn build(self: *Look, layer: Layer, text: []const u8) !objc.Id {
    const wanted = for (PAINTERS) |painter| {
        if (painter.layer == layer and defines(text, painter.function)) break true;
    } else false;
    if (!wanted) return null;
    const usual: [:0]const u8 = switch (layer) {
        .map => self.options.map_msl orelse return null,
        .player => self.options.player_msl,
        .gun => shaders.viewmodel_msl,
        .smoke => shaders.fx_msl,
    };
    const source = try assemble(&self.source, .{ .layer = layer, .usual = usual, .name = self.options.name, .text = text });
    const program: pipelines.Program = .{
        .msl = source,
        .vertex = switch (layer) {
            .map => shaders.opaque_vertex_fn_name,
            .player => shaders.peer_vertex_fn_name,
            .gun => shaders.viewmodel_vertex_fn_name,
            .smoke => shaders.fx_vertex_fn_name,
        },
        .fragment = switch (layer) {
            inline else => |which| "look_" ++ @tagName(which) ++ "_fragment",
        },
    };
    if (layer == .smoke) return try smoke.makeState(self.options.device, program);
    return try pipelines.solidState(self.options.device, program, self.options.formats);
}

/// The usual shaders of a layer, then the types, the look's text and the
/// entry points around it. `#line` makes Metal count lines from the text's
/// own first one.
fn assemble(buffer: []u8, parts: struct { layer: Layer, usual: []const u8, name: []const u8, text: []const u8 }) error{LookTooLong}![:0]const u8 {
    assert(parts.usual.len > 0);
    var writer: std.Io.Writer = .fixed(buffer);
    write(&writer, parts.layer, parts.text, .{ parts.usual, parts.name }) catch return error.LookTooLong;
    const source = writer.buffered();
    assert(source.len > parts.usual.len + parts.text.len);
    assert(source[source.len - 1] == 0);
    return source[0 .. source.len - 1 :0];
}

fn write(writer: *std.Io.Writer, layer: Layer, text: []const u8, usual_and_name: [2][]const u8) !void {
    for (PAINTERS) |painter| try writer.print("#define {s} {d}\n", .{ painter.flag, @intFromBool(defines(text, painter.function)) });
    try writer.print("#define READS_DAY {d}\n", .{@intFromBool(std.mem.indexOf(u8, text, ".day") != null)});
    try writer.writeAll("#define LOOK_MAP 1\n#define LOOK_PLAYER 2\n#define LOOK_GUN 3\n#define LOOK_SMOKE 4\n");
    try writer.print("#define LOOK_LAYER {d}\n", .{@as(u32, @backingInt(layer)) + 1});
    try writer.writeAll(usual_and_name[0]);
    try writer.writeAll(@embedFile("look_types.metal"));
    try writer.writeAll("\n#line 1 \"");
    for (std.fs.path.basename(usual_and_name[1])) |byte| try writer.writeByte(if (byte == '"' or byte == '\\') '_' else byte);
    try writer.writeAll("\"\n");
    try writer.writeAll(text);
    try writer.writeAll("\n}\n#line 1 \"look_entries.metal\"\n");
    try writer.writeAll(@embedFile("look_entries.metal"));
    try writer.writeByte(0);
}

const testing = std.testing;

test "a look only counts what it really defines" {
    // A function in a comment must not count, or Metal would miss it later
    // with a message about a file that the player did not write.
    try testing.expect(defines("float3 paint_map(MapPoint p) {", "paint_map"));
    try testing.expect(defines("float3\npaint_map (MapPoint p)", "paint_map"));
    try testing.expect(!defines("// float3 paint_map(MapPoint p)", "paint_map"));
    try testing.expect(!defines("float3 paint_map_dark(MapPoint p)", "paint_map"));
    try testing.expect(!defines("", "paint_map"));
}

test "a forgotten brace is counted, but not one in a comment" {
    try testing.expectEqual(0, openBraces("float3 f() { return 0; } // {"));
    try testing.expectEqual(1, openBraces("float3 f() {\n if (a) { b();\n}"));
    try testing.expectEqual(-1, openBraces("float3 f() { } }"));
}

test "a file that is no look is refused with a reason" {
    try testing.expectEqual(null, faultIn("float3 paint_sky(SkyPoint p) { return p.day; }"));
    try testing.expect(faultIn("float3 color() { return 1; }") != null);
    try testing.expect(faultIn("float3 paint_sky(SkyPoint p) { discard_fragment(); return 0; }") != null);
    try testing.expect(faultIn("float3 paint_sky(\x00") != null);
    const long: [limits.MAX_LOOK_FILE_BYTES]u8 = @splat(' ');
    try testing.expect(faultIn(&long) != null);
}

test "the longest file still fits around every layer" {
    // `assemble` would refuse it otherwise, though the file is within its cap.
    const text: [limits.MAX_LOOK_FILE_BYTES - 1]u8 = @splat(' ');
    const S = struct {
        var buffer: [limits.MAX_LOOK_SOURCE_BYTES]u8 = undefined;
    };
    const map = shaders.outdoorMap(true);
    for ([_][:0]const u8{ map, shaders.peer_outdoor_msl, shaders.viewmodel_msl, shaders.fx_msl }) |usual| {
        const source = try assemble(&S.buffer, .{ .layer = .map, .usual = usual, .name = "a\"b.metal", .text = &text });
        try testing.expect(std.mem.indexOf(u8, source, "#line 1 \"a_b.metal\"") != null);
    }
}
