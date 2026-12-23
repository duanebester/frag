//! CLI parsing for the net plumbing.
//!
//! Three modes, mutually exclusive:
//!
//!   * `--offline`               — single-player, no socket. Default.
//!   * `--server [PORT]`         — bind UDP on `0.0.0.0:PORT`. PORT
//!                                 defaults to `DEFAULT_PORT` if
//!                                 omitted. Accepts up to
//!                                 `MAX_NET_CONNECTIONS` clients.
//!   * `--client HOST:PORT`      — bind ephemerally, connect to
//!                                 `HOST:PORT` (IPv4 dotted-decimal).
//!
//! Why a separate module
//! ---------------------
//! Argv parsing is one of those "trivial until it isn't" surfaces —
//! splitting it out lets us unit-test every input shape (good and
//! bad) without spinning up an `Engine`. Keeps `main.zig` short and
//! the argv → `Config` transformation auditable in one place.
//!
//! Why not a third-party arg parser (Zig has several): CLAUDE
//! rule 12 (zero dependencies). v1's CLI has exactly three flags;
//! a hand-rolled parser is ~80 lines and matches our engineering
//! discipline. A future debug HUD flag (`--no-vsync` etc.) plugs
//! in via the same `ParseError` shape.
//!
//! Allocator: zero. Caller hands in a `[]const []const u8` of argv
//! (typically from `init.minimal.args.toSlice(arena)` in
//! `main.zig`); this module reads it and returns a `Config` by
//! value. CLAUDE rule 2.
//!
//! Endianness: host order. `Endpoint.host_addr` is in host byte
//! order per `socket.zig`'s convention; the network-order swap
//! happens at the `sockaddr_in` boundary inside the socket layer,
//! never in CLI parsing.

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");
const socket = @import("../platform/socket.zig");

// =============================================================================
// Defaults
// =============================================================================

/// Default UDP port if `--server` is given without an explicit
/// port. Pinned here so a future tooling pass (firewall rules,
/// integration tests) has one place to change.
///
/// 24816 = arbitrary in the IANA-unassigned ephemeral range
/// (16384–49151 on macOS); chosen to be easy to remember
/// ("2-4-8-16") and unlikely to clash with common dev services.
pub const DEFAULT_PORT: u16 = 24816;

// =============================================================================
// Mode + Config
// =============================================================================

/// Top-level network role. `offline` is the only mode that runs
/// the engine with no socket; the other two install a transport
/// and start the handshake state machine.
pub const Mode = enum(u8) {
    offline,
    server,
    client,
};

/// Parsed argv result. Owned by the caller; carries no heap
/// pointers. Fields not relevant to the chosen mode are zeroed
/// (e.g. `connect_endpoint` is undefined for server / offline).
pub const Config = struct {
    mode: Mode,

    /// `--server` only. The listen address. Host part is always
    /// `INADDR_ANY` (0.0.0.0); we don't expose `--bind` in v1
    /// because the LAN use case never wants to bind to a specific
    /// interface. Port is `DEFAULT_PORT` unless the user passed
    /// `--server PORT`.
    listen_endpoint: socket.Endpoint,

    /// `--client` only. The remote server's `host_addr:host_port`.
    /// Host order; the socket layer swaps to network order at the
    /// `sockaddr_in` boundary.
    connect_endpoint: socket.Endpoint,

    /// `--loss FRACTION`. Synthetic send-side packet
    /// loss in `[0.0, 1.0]`. `0.0` disables loss (the transport's
    /// hot path branches on this being non-zero and stays at zero
    /// cost). `0.05` simulates 5% LAN drop — the PLAN §7 Phase 8
    /// done-when target. Both server and client modes honour the
    /// flag; offline mode ignores it (no transport to configure).
    ///
    /// Stored as a value (not a pointer) so the `Config` struct
    /// stays POD and the offline path doesn't have to think about
    /// an optional. The transport's `lossConfigFromFraction`
    /// helper handles the 0.0 case efficiently.
    ///
    /// Default is `0.0` so struct literals that omit the field
    /// continue to compile without an explicit value. This is
    /// load-bearing for `net/net.zig`'s test fixtures — 19 call
    /// sites construct `Config{...}` inline and we'd rather not
    /// touch every one for a backward-compatible CLI addition.
    loss_fraction: f32 = 0.0,

    /// `--bots N`. Number of AI-driven peer players to spawn, offline or
    /// on a server. Default 0 (single-player). `--client` rejects it with
    /// `ConflictingModes`: the server runs the bots, and a client only
    /// draws them.
    ///
    /// Capped at `ai/bot.zig:MAX_BOTS = MAX_NET_PLAYERS = 32` offline and
    /// `MAX_SERVER_BOTS` on a server; more is `BadBotCount`.
    /// Stored as a value (not optional) so the default `0`
    /// flows through the offline path with no extra branches.
    bot_count: u32 = 0,
    /// An empty rooftop is useful for inspecting routes and baked shadows.
    bots_explicit: bool = false,
    /// `--teammates N`: bots on the player's side, offline. With any, the
    /// match has two teams and `bot_count` is the other one.
    teammate_count: u32 = 0,
    teammates_explicit: bool = false,
    /// `--map NAME`, or null for the default map. `main` looks it up.
    map: ?[]const u8 = null,
    /// `--gun NAME` or `--gun FILE`, or null for the battle rifle. Any mode
    /// may have one, because it never leaves this machine.
    gun: ?[]const u8 = null,
    /// `--windowed`. Never enter native fullscreen.
    windowed: bool = false,
    /// `--director`: something runs the bots, and the map if it can move.
    director: bool = false,
    /// `--adviser HOST:PORT`: a language model the director may listen to.
    adviser: ?socket.Endpoint = null,
    /// `--drill PLACES`: the bots walk this path and nobody shoots. The
    /// engine reads the names once it knows the map.
    drill: ?[]const u8 = null,
};

/// A snapshot carries `MAX_PLAYERS` players. The host is one, and a server
/// needs room for at least one client.
pub const MAX_SERVER_BOTS: u32 = limits.MAX_PLAYERS - 2;
/// Both teams' bots together. The player is the last one in a snapshot.
pub const MAX_TEAM_BOTS: u32 = limits.MAX_PLAYERS - 1;

/// The first player slot that belongs to a bot. On a server, clients take
/// the slots below it, so every player still fits in a snapshot.
pub fn firstBotSlot(config: *const Config) u32 {
    assert(config.mode != .client);
    if (config.mode == .offline) return 0;
    if (config.bot_count == 0) return limits.MAX_NET_PLAYERS;
    assert(config.bot_count <= MAX_SERVER_BOTS);
    return limits.MAX_PLAYERS - 1 - config.bot_count;
}

/// Default `Config` for the offline path. Mirrors what `parseArgs`
/// returns when handed an argv with no flags.
pub const DEFAULT_CONFIG: Config = .{
    .mode = .offline,
    .listen_endpoint = .{ .host_addr = 0, .host_port = 0, ._pad = 0 },
    .connect_endpoint = .{ .host_addr = 0, .host_port = 0, ._pad = 0 },
    .loss_fraction = 0.0,
};

// =============================================================================
// Errors
// =============================================================================

pub const ParseError = error{
    /// `--server` or `--client` appeared more than once, or both
    /// appeared in the same argv.
    ConflictingModes,
    /// `--client` was given without a `HOST:PORT` argument, or
    /// `--server PORT` had a non-numeric port, or `--loss` was
    /// given without a fractional argument.
    MissingArgument,
    /// Unrecognised flag (catches typos like `--sever`).
    UnknownFlag,
    /// `--client HOST:PORT` couldn't be split on `:`.
    BadEndpointFormat,
    /// Bad IPv4 literal (e.g. "256.0.0.1" or "not-a-host").
    BadHostAddress,
    /// Port literal out of range (0 isn't usable for a client
    /// target; > 65535 doesn't fit u16).
    BadPort,
    /// `--loss FRACTION` had a non-numeric, non-finite, or out-
    /// of-range value. Valid range is `[0.0, 1.0]`.
    BadLossFraction,
    /// `--bots N` had a non-numeric value, was negative, or
    /// exceeded `MAX_BOTS = MAX_NET_PLAYERS`. Valid range is
    /// `[0, MAX_BOTS]`.
    BadBotCount,
};

// =============================================================================
// Endpoint parsing
// =============================================================================

/// Parse `HOST:PORT` into an `Endpoint` (host byte order).
///
/// `HOST` must be an IPv4 dotted-decimal literal (e.g. `127.0.0.1`,
/// `192.168.1.50`); we deliberately do not resolve DNS in v1
/// because (a) the LAN use case doesn't need it, and (b) a `getaddrinfo`
/// call is an allocator-touching syscall that would silently violate
/// CLAUDE rule 2 if invoked from a code path that's reachable
/// post-init. Pass 8.x can add an explicit `--dns` path that lives
/// at init time only.
///
/// `PORT` must be a decimal integer in `1..=65535`.
///
/// File-private: the only caller is `parseArgs` below (and this
/// module's own tests). CLAUDE rule 10.
fn parseEndpoint(text: []const u8) ParseError!socket.Endpoint {
    // Split on the last colon so a future IPv6-bracketed literal
    // (`[::1]:24816`) is straightforward to add without touching
    // the IPv4 path.
    const colon_index = std.mem.lastIndexOfScalar(u8, text, ':') orelse
        return ParseError.BadEndpointFormat;
    if (colon_index == 0 or colon_index == text.len - 1) {
        return ParseError.BadEndpointFormat;
    }

    const host_text = text[0..colon_index];
    const port_text = text[colon_index + 1 ..];

    const host_addr = parseIpv4(host_text) catch return ParseError.BadHostAddress;
    const port = std.fmt.parseInt(u16, port_text, 10) catch return ParseError.BadPort;
    if (port == 0) return ParseError.BadPort;

    assert(host_addr != 0 or std.mem.eql(u8, host_text, "0.0.0.0"));
    assert(port != 0);
    return .{
        .host_addr = host_addr,
        .host_port = port,
        ._pad = 0,
    };
}

/// Parse a dotted-decimal IPv4 literal into a `u32` in host byte
/// order. Returns `error.BadFormat` on any malformed input.
///
/// Why hand-rolled (vs. `std.net.Address.parseIp4`): the std lib
/// version returns a `net.Ip4Address` we'd have to transcode; this
/// returns the bare u32 in our chosen byte order.
fn parseIpv4(text: []const u8) error{BadFormat}!u32 {
    var octets: [4]u8 = .{ 0, 0, 0, 0 };
    var written: u32 = 0;
    var iter = std.mem.splitScalar(u8, text, '.');
    while (iter.next()) |part| {
        if (written >= 4) return error.BadFormat;
        if (part.len == 0 or part.len > 3) return error.BadFormat;
        // Reject leading zeros except the literal "0" itself —
        // matches `inet_pton` rejection of "010.0.0.1" (which
        // would historically have been interpreted as octal).
        if (part.len > 1 and part[0] == '0') return error.BadFormat;
        const v = std.fmt.parseInt(u16, part, 10) catch return error.BadFormat;
        if (v > 255) return error.BadFormat;
        octets[written] = @intCast(v);
        written += 1;
    }
    if (written != 4) return error.BadFormat;
    // Post: exactly four octets were written — the loop's
    // `written >= 4` guard plus this check bracket the count
    // (CLAUDE rule 3/11).
    assert(written == 4);
    // Pack as host-order u32: octet[0] is the most significant
    // byte (e.g. 127.0.0.1 → 0x7F000001).
    return (@as(u32, octets[0]) << 24) |
        (@as(u32, octets[1]) << 16) |
        (@as(u32, octets[2]) << 8) |
        @as(u32, octets[3]);
}

// =============================================================================
// Argv parser
// =============================================================================

/// Parse argv (typically `init.minimal.args.toSlice(arena)`) into a
/// `Config`. `args[0]` is the program name and is ignored; the rest
/// are scanned left-to-right.
///
/// Empty argv → `DEFAULT_CONFIG` (offline).
pub fn parseArgs(args: []const []const u8) ParseError!Config {
    var cfg: Config = DEFAULT_CONFIG;
    // Bit per mode flag seen, used to detect `--server --client`
    // and double flags. CLAUDE rule 11: positive form (one bit set
    // per kind of flag observed).
    var server_seen: bool = false;
    var client_seen: bool = false;

    var i: u32 = if (args.len > 0) 1 else 0;
    while (i < args.len) : (i += 1) {
        // Loop invariant: the cursor never passes the argv length
        // (CLAUDE rule 3/11), even when a flag consumes its value
        // arg via the `i += 1` arms below.
        assert(i <= args.len);
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--offline")) {
            // Explicit `--offline` is allowed but adds nothing on
            // top of the default; reject if combined with a mode.
            if (server_seen or client_seen) return ParseError.ConflictingModes;
            cfg.mode = .offline;
            continue;
        }
        if (std.mem.eql(u8, arg, "--server")) {
            if (server_seen or client_seen) return ParseError.ConflictingModes;
            server_seen = true;
            cfg.mode = .server;
            // Optional port; if the next argv looks like a number,
            // consume it. Otherwise fall back to DEFAULT_PORT.
            cfg.listen_endpoint = .{
                .host_addr = socket.INADDR_ANY,
                .host_port = DEFAULT_PORT,
                ._pad = 0,
            };
            if (i + 1 < args.len and isNumericPort(args[i + 1])) {
                const port = std.fmt.parseInt(u16, args[i + 1], 10) catch
                    return ParseError.BadPort;
                if (port == 0) return ParseError.BadPort;
                cfg.listen_endpoint.host_port = port;
                i += 1;
            }
            continue;
        }
        if (std.mem.eql(u8, arg, "--client")) {
            if (server_seen or client_seen) return ParseError.ConflictingModes;
            client_seen = true;
            cfg.mode = .client;
            if (i + 1 >= args.len) return ParseError.MissingArgument;
            cfg.connect_endpoint = try parseEndpoint(args[i + 1]);
            i += 1;
            continue;
        }
        if (std.mem.eql(u8, arg, "--loss")) {
            // `--loss FRACTION` is independent of mode — valid on
            // server, client, or offline (where it's stored but
            // ignored). The transport applies it at netInit; the
            // CLI just parses + validates.
            if (i + 1 >= args.len) return ParseError.MissingArgument;
            cfg.loss_fraction = try parseLossFraction(args[i + 1]);
            i += 1;
            continue;
        }
        if (std.mem.eql(u8, arg, "--windowed")) {
            cfg.windowed = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--director")) {
            cfg.director = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--adviser")) {
            if (i + 1 >= args.len) return ParseError.MissingArgument;
            cfg.adviser = try parseEndpoint(args[i + 1]);
            cfg.director = true;
            i += 1;
            continue;
        }
        if (std.mem.eql(u8, arg, "--drill")) {
            if (i + 1 >= args.len) return ParseError.MissingArgument;
            cfg.drill = args[i + 1];
            cfg.director = true;
            i += 1;
            continue;
        }
        if (std.mem.eql(u8, arg, "--skyline")) {
            cfg.map = "skyline";
            continue;
        }
        if (std.mem.eql(u8, arg, "--map")) {
            if (i + 1 >= args.len) return ParseError.MissingArgument;
            cfg.map = args[i + 1];
            i += 1;
            continue;
        }
        if (std.mem.eql(u8, arg, "--gun")) {
            if (i + 1 >= args.len) return ParseError.MissingArgument;
            cfg.gun = args[i + 1];
            i += 1;
            continue;
        }
        if (std.mem.eql(u8, arg, "--bots")) {
            // `--bots N`. Mode validation is
            // deferred to a post-loop check so the user can
            // type `--bots 4 --offline` or `--offline --bots 4`
            // in either order without the parser caring.
            if (i + 1 >= args.len) return ParseError.MissingArgument;
            cfg.bot_count = try parseBotCount(args[i + 1]);
            cfg.bots_explicit = true;
            i += 1;
            continue;
        }
        if (std.mem.eql(u8, arg, "--teammates")) {
            if (i + 1 >= args.len) return ParseError.MissingArgument;
            cfg.teammate_count = try parseBotCount(args[i + 1]);
            cfg.teammates_explicit = true;
            i += 1;
            continue;
        }
        return ParseError.UnknownFlag;
    }
    // Checked after the loop so that flags work in any order. The server
    // runs the bots and their director; a client stays slim.
    if (cfg.mode == .client and (cfg.bot_count > 0 or cfg.director)) return ParseError.ConflictingModes;
    if (cfg.mode == .server and cfg.bot_count > MAX_SERVER_BOTS) return ParseError.BadBotCount;
    // Clients could not tell the sides apart: snapshots do not carry them.
    if (cfg.teammate_count > 0 and cfg.mode != .offline) return ParseError.ConflictingModes;
    if (cfg.teammate_count > 0 and cfg.bot_count + cfg.teammate_count > MAX_TEAM_BOTS) return ParseError.BadBotCount;
    // A drill has one team and a fixed plan, so nobody else gives orders.
    if (cfg.drill != null and (cfg.mode != .offline or cfg.adviser != null or cfg.teammate_count > 0)) return ParseError.ConflictingModes;
    // Until the handshake includes map identity, peers must use the default map.
    if (cfg.map != null and cfg.mode != .offline) return ParseError.ConflictingModes;
    return cfg;
}

/// Parse `--loss FRACTION`'s argument. Accepts a decimal float
/// in `[0.0, 1.0]` (e.g. `0`, `0.05`, `1.0`). Rejects negative,
/// > 1.0, non-finite, or non-numeric inputs.
///
/// Why a fraction and not a percent: the engineering-facing
/// surface is `f32 ∈ [0, 1]`, matching `lossConfigFromFraction`.
/// Operators who think in percents can write `0.05` for 5%;
/// no separate parser is worth the surface area.
///
/// CLAUDE rule 5: 12 lines.
fn parseLossFraction(text: []const u8) ParseError!f32 {
    if (text.len == 0) return ParseError.BadLossFraction;
    const v = std.fmt.parseFloat(f32, text) catch return ParseError.BadLossFraction;
    if (!std.math.isFinite(v)) return ParseError.BadLossFraction;
    if (v < 0.0 or v > 1.0) return ParseError.BadLossFraction;
    return v;
}

/// Parse `--bots N`'s argument. Accepts a decimal integer in
/// `[0, MAX_BOTS]` (= `[0, MAX_NET_PLAYERS]`). Anything else is
/// rejected with `BadBotCount`.
///
/// Why bound here rather than at the cap-check site: the cap
/// must apply *before* the engine activates peer slots, and
/// the CLI is the earliest place that knows the value. CLAUDE
/// rule 4 — fail at the source.
///
/// CLAUDE rule 5: 10 lines.
fn parseBotCount(text: []const u8) ParseError!u32 {
    if (text.len == 0) return ParseError.BadBotCount;
    const v = std.fmt.parseInt(u32, text, 10) catch return ParseError.BadBotCount;
    if (v > limits.MAX_NET_PLAYERS) return ParseError.BadBotCount;
    return v;
}

/// Cheap predicate for "looks like a port literal". Used to decide
/// whether `--server` consumes the next argv as a port. We only
/// allow digits — anything else (including the empty string) falls
/// back to `DEFAULT_PORT`.
fn isNumericPort(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| {
        if (c < '0' or c > '9') return false;
    }
    return true;
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "parseArgs: empty argv → offline" {
    const cfg = try parseArgs(&.{});
    try testing.expectEqual(Mode.offline, cfg.mode);
}

test "parseArgs: program name only → offline" {
    const cfg = try parseArgs(&.{"frag"});
    try testing.expectEqual(Mode.offline, cfg.mode);
}

test "parseArgs: explicit --offline → offline" {
    const cfg = try parseArgs(&.{ "frag", "--offline" });
    try testing.expectEqual(Mode.offline, cfg.mode);
}

test "parseArgs: --server with no port → DEFAULT_PORT on INADDR_ANY" {
    const cfg = try parseArgs(&.{ "frag", "--server" });
    try testing.expectEqual(Mode.server, cfg.mode);
    try testing.expectEqual(@as(u32, socket.INADDR_ANY), cfg.listen_endpoint.host_addr);
    try testing.expectEqual(DEFAULT_PORT, cfg.listen_endpoint.host_port);
}

test "parseArgs: --server with explicit port" {
    const cfg = try parseArgs(&.{ "frag", "--server", "31337" });
    try testing.expectEqual(Mode.server, cfg.mode);
    try testing.expectEqual(@as(u16, 31337), cfg.listen_endpoint.host_port);
}

test "parseArgs: --client requires HOST:PORT" {
    try testing.expectError(ParseError.MissingArgument, parseArgs(&.{ "frag", "--client" }));
}

test "parseArgs: --client with valid HOST:PORT" {
    const cfg = try parseArgs(&.{ "frag", "--client", "127.0.0.1:24816" });
    try testing.expectEqual(Mode.client, cfg.mode);
    try testing.expectEqual(@as(u32, 0x7F000001), cfg.connect_endpoint.host_addr);
    try testing.expectEqual(DEFAULT_PORT, cfg.connect_endpoint.host_port);
}

test "parseArgs: --client with arbitrary IPv4" {
    const cfg = try parseArgs(&.{ "frag", "--client", "192.168.1.50:31337" });
    try testing.expectEqual(@as(u32, 0xC0A80132), cfg.connect_endpoint.host_addr);
    try testing.expectEqual(@as(u16, 31337), cfg.connect_endpoint.host_port);
}

test "parseArgs: --server and --client together → ConflictingModes" {
    try testing.expectError(
        ParseError.ConflictingModes,
        parseArgs(&.{ "frag", "--server", "--client", "127.0.0.1:1234" }),
    );
}

test "parseArgs: --server twice → ConflictingModes" {
    try testing.expectError(
        ParseError.ConflictingModes,
        parseArgs(&.{ "frag", "--server", "--server" }),
    );
}

test "parseArgs: unknown flag → UnknownFlag" {
    try testing.expectError(
        ParseError.UnknownFlag,
        parseArgs(&.{ "frag", "--sever" }),
    );
}

test "parseArgs: --server with bad port (zero)" {
    try testing.expectError(
        ParseError.BadPort,
        parseArgs(&.{ "frag", "--server", "0" }),
    );
}

test "parseEndpoint: rejects empty host" {
    try testing.expectError(ParseError.BadEndpointFormat, parseEndpoint(":1234"));
}

test "parseEndpoint: rejects empty port" {
    try testing.expectError(ParseError.BadEndpointFormat, parseEndpoint("127.0.0.1:"));
}

test "parseEndpoint: rejects missing colon" {
    try testing.expectError(ParseError.BadEndpointFormat, parseEndpoint("127.0.0.1-1234"));
}

test "parseEndpoint: rejects out-of-range octet" {
    try testing.expectError(ParseError.BadHostAddress, parseEndpoint("256.0.0.1:1234"));
}

test "parseEndpoint: rejects leading-zero octet (octal pretender)" {
    try testing.expectError(ParseError.BadHostAddress, parseEndpoint("010.0.0.1:1234"));
}

test "parseEndpoint: rejects port 0" {
    try testing.expectError(ParseError.BadPort, parseEndpoint("127.0.0.1:0"));
}

test "parseEndpoint: rejects port > 65535" {
    try testing.expectError(ParseError.BadPort, parseEndpoint("127.0.0.1:65536"));
}

test "parseEndpoint: 0.0.0.0 is a legal literal" {
    const ep = try parseEndpoint("0.0.0.0:1234");
    try testing.expectEqual(@as(u32, 0), ep.host_addr);
    try testing.expectEqual(@as(u16, 1234), ep.host_port);
}

test "parseEndpoint: 255.255.255.255 is a legal literal" {
    const ep = try parseEndpoint("255.255.255.255:1");
    try testing.expectEqual(@as(u32, 0xFFFFFFFF), ep.host_addr);
}

test "DEFAULT_CONFIG mirrors no-arg parseArgs" {
    const cfg = try parseArgs(&.{});
    try testing.expectEqual(DEFAULT_CONFIG.mode, cfg.mode);
    try testing.expectEqual(DEFAULT_CONFIG.listen_endpoint.host_addr, cfg.listen_endpoint.host_addr);
    try testing.expectEqual(DEFAULT_CONFIG.listen_endpoint.host_port, cfg.listen_endpoint.host_port);
    try testing.expectEqual(@as(f32, 0.0), cfg.loss_fraction);
}

// =============================================================================
// Pass 8.8 — --loss flag tests
// =============================================================================

test "parseArgs: --loss 0.05 sets loss_fraction" {
    const cfg = try parseArgs(&.{ "frag", "--loss", "0.05" });
    try testing.expectEqual(Mode.offline, cfg.mode);
    try testing.expectEqual(@as(f32, 0.05), cfg.loss_fraction);
}

test "parseArgs: --loss combines with --server" {
    const cfg = try parseArgs(&.{ "frag", "--server", "--loss", "0.10" });
    try testing.expectEqual(Mode.server, cfg.mode);
    try testing.expectEqual(@as(f32, 0.10), cfg.loss_fraction);
}

test "parseArgs: --loss combines with --client" {
    const cfg = try parseArgs(&.{ "frag", "--client", "127.0.0.1:24816", "--loss", "0.02" });
    try testing.expectEqual(Mode.client, cfg.mode);
    try testing.expectEqual(@as(f32, 0.02), cfg.loss_fraction);
}

test "parseArgs: --loss without argument → MissingArgument" {
    try testing.expectError(
        ParseError.MissingArgument,
        parseArgs(&.{ "frag", "--loss" }),
    );
}

test "parseArgs: --loss with non-numeric value → BadLossFraction" {
    try testing.expectError(
        ParseError.BadLossFraction,
        parseArgs(&.{ "frag", "--loss", "banana" }),
    );
}

test "parseArgs: --loss with negative value → BadLossFraction" {
    try testing.expectError(
        ParseError.BadLossFraction,
        parseArgs(&.{ "frag", "--loss", "-0.1" }),
    );
}

test "parseArgs: --loss > 1.0 → BadLossFraction" {
    try testing.expectError(
        ParseError.BadLossFraction,
        parseArgs(&.{ "frag", "--loss", "1.5" }),
    );
}

test "parseArgs: --loss with NaN → BadLossFraction" {
    try testing.expectError(
        ParseError.BadLossFraction,
        parseArgs(&.{ "frag", "--loss", "nan" }),
    );
}

test "parseArgs: --loss 0.0 is explicitly allowed (the default)" {
    const cfg = try parseArgs(&.{ "frag", "--loss", "0.0" });
    try testing.expectEqual(@as(f32, 0.0), cfg.loss_fraction);
}

test "parseArgs: --loss 1.0 is allowed (drop-all)" {
    const cfg = try parseArgs(&.{ "frag", "--loss", "1.0" });
    try testing.expectEqual(@as(f32, 1.0), cfg.loss_fraction);
}

// -----------------------------------------------------------------------------
// Pass 7.6 — --bots
// -----------------------------------------------------------------------------

test "parseArgs: --bots 4 implies offline mode" {
    const cfg = try parseArgs(&.{ "frag", "--bots", "4" });
    try testing.expectEqual(Mode.offline, cfg.mode);
    try testing.expectEqual(@as(u32, 4), cfg.bot_count);
}

test "parseArgs: --offline --bots 4 explicit" {
    const cfg = try parseArgs(&.{ "frag", "--offline", "--bots", "4" });
    try testing.expectEqual(Mode.offline, cfg.mode);
    try testing.expectEqual(@as(u32, 4), cfg.bot_count);
}

test "a chosen map is offline only and permits an empty inspection run" {
    // Reject mismatched collision maps in either argument order.
    const config = try parseArgs(&.{ "frag", "--skyline", "--bots", "0" });
    try testing.expectEqualStrings("skyline", config.map.?);
    try testing.expect(config.bots_explicit);
    try testing.expectEqual(null, DEFAULT_CONFIG.map);
    const named = try parseArgs(&.{ "frag", "--map", "sky_perch", "--windowed" });
    try testing.expectEqualStrings("sky_perch", named.map.?);
    try testing.expect(named.windowed);
    try testing.expectError(ParseError.MissingArgument, parseArgs(&.{ "frag", "--map" }));
    try testing.expectError(ParseError.MissingArgument, parseArgs(&.{ "frag", "--gun" }));
    // A gun is only a look, so a client may bring one.
    const armed = try parseArgs(&.{ "frag", "--client", "127.0.0.1:9000", "--gun", "my.zon" });
    try testing.expectEqualStrings("my.zon", armed.gun.?);
    try testing.expectError(ParseError.ConflictingModes, parseArgs(&.{ "frag", "--server", "--map", "sky_perch" }));
    try testing.expectError(ParseError.ConflictingModes, parseArgs(&.{ "frag", "--skyline", "--server" }));
    try testing.expectError(ParseError.ConflictingModes, parseArgs(&.{ "frag", "--client", "127.0.0.1:1234", "--skyline" }));
}

test "parseArgs: --bots 0 is the explicit default" {
    const cfg = try parseArgs(&.{ "frag", "--bots", "0" });
    try testing.expectEqual(@as(u32, 0), cfg.bot_count);
}

test "parseArgs: --bots without argument → MissingArgument" {
    try testing.expectError(
        ParseError.MissingArgument,
        parseArgs(&.{ "frag", "--bots" }),
    );
}

test "parseArgs: --bots with non-numeric value → BadBotCount" {
    try testing.expectError(
        ParseError.BadBotCount,
        parseArgs(&.{ "frag", "--bots", "four" }),
    );
}

test "parseArgs: --bots above MAX_NET_PLAYERS → BadBotCount" {
    try testing.expectError(
        ParseError.BadBotCount,
        parseArgs(&.{ "frag", "--bots", "999" }),
    );
}

test "parseArgs: a drill brings its own director and takes no other orders" {
    const cfg = try parseArgs(&.{ "frag", "--drill", "bridge,tunnel" });
    try testing.expectEqualStrings("bridge,tunnel", cfg.drill.?);
    try testing.expect(cfg.director);
    try testing.expectError(ParseError.MissingArgument, parseArgs(&.{ "frag", "--drill" }));
    try testing.expectError(ParseError.ConflictingModes, parseArgs(&.{ "frag", "--server", "--drill", "bridge" }));
    try testing.expectError(ParseError.ConflictingModes, parseArgs(&.{ "frag", "--drill", "bridge", "--adviser", "127.0.0.1:8001" }));
}

test "parseArgs: a server takes bots and a director, and keeps room for people" {
    const cfg = try parseArgs(&.{ "frag", "--bots", "4", "--director", "--server" });
    try testing.expectEqual(Mode.server, cfg.mode);
    try testing.expect(cfg.director);
    // Host, 27 clients and 4 bots fill the 32 players of a snapshot.
    try testing.expectEqual(27, firstBotSlot(&cfg));
    try testing.expectError(ParseError.BadBotCount, parseArgs(&.{ "frag", "--server", "--bots", "31" }));
    try testing.expectError(ParseError.ConflictingModes, parseArgs(&.{ "frag", "--client", "127.0.0.1:24816", "--director" }));
}

test "parseArgs: --bots with --client → ConflictingModes" {
    try testing.expectError(
        ParseError.ConflictingModes,
        parseArgs(&.{ "frag", "--client", "127.0.0.1:24816", "--bots", "4" }),
    );
}

test "parseArgs: --bots 0 + --server is allowed (no conflict at zero)" {
    // The conflict gate only fires when bot_count > 0 — the
    // default 0 must coexist with any mode. CLAUDE rule 11:
    // positive test of the gate's threshold.
    const cfg = try parseArgs(&.{ "frag", "--server", "--bots", "0" });
    try testing.expectEqual(Mode.server, cfg.mode);
    try testing.expectEqual(@as(u32, 0), cfg.bot_count);
}

test "parseArgs: --teammates fits beside the enemies and stays offline" {
    const cfg = try parseArgs(&.{ "frag", "--teammates", "15", "--bots", "16" });
    try testing.expectEqual(15, cfg.teammate_count);
    try testing.expectError(ParseError.BadBotCount, parseArgs(&.{ "frag", "--teammates", "16", "--bots", "16" }));
    try testing.expectError(ParseError.ConflictingModes, parseArgs(&.{ "frag", "--server", "--teammates", "1" }));
}

test "--windowed sets the flag in any position" {
    try testing.expect(!(try parseArgs(&.{"frag"})).windowed);
    try testing.expect((try parseArgs(&.{ "frag", "--windowed" })).windowed);
    try testing.expect((try parseArgs(&.{ "frag", "--bots", "2", "--windowed" })).windowed);
}
