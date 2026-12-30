//! Games on the same Wi-Fi: a host announces its game, and everybody else
//! sees it by name and learns its address.
//!
//! This is Bonjour (`dns_sd.h`), which every Mac and iPhone has. Asking around
//! with a broadcast of our own would need a permission that Apple hands out one
//! app at a time. An iPhone asks its owner before any of this works, and
//! Info.plist has to name the service (`build/ios.zig`).
//!
//! The system answers over a socket for each question. `Search.look` reads
//! what has arrived and never waits, so it can run between frames.

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

const limits = @import("../limits.zig");
const socket = @import("socket.zig");
const versions = @import("../core/version.zig");

comptime {
    assert(builtin.target.os.tag.isDarwin());
}

const Ref = ?*anyopaque;
const OK: i32 = 0;
const FLAG_ADD: u32 = 1 << 1;
const PROTOCOL_IPV4: u32 = 1;
const POLL_IN: c_short = 1;

const PollFd = extern struct { fd: c_int, events: c_short, revents: c_short };

const RegisterReply = fn (ref: Ref, flags: u32, fault: i32, name: [*:0]const u8, kind: [*:0]const u8, domain: [*:0]const u8, context: ?*anyopaque) callconv(.c) void;
const BrowseReply = fn (ref: Ref, flags: u32, interface: u32, fault: i32, name: [*:0]const u8, kind: [*:0]const u8, domain: [*:0]const u8, context: ?*anyopaque) callconv(.c) void;
const ResolveReply = fn (ref: Ref, flags: u32, interface: u32, fault: i32, full_name: [*:0]const u8, host: [*:0]const u8, port_be: u16, text_len: u16, text: ?[*]const u8, context: ?*anyopaque) callconv(.c) void;
const AddressReply = fn (ref: Ref, flags: u32, interface: u32, fault: i32, host: [*:0]const u8, address: ?*const socket.SockaddrIn, lifetime_s: u32, context: ?*anyopaque) callconv(.c) void;

extern "c" fn DNSServiceRegister(ref: *Ref, flags: u32, interface: u32, name: ?[*:0]const u8, kind: [*:0]const u8, domain: ?[*:0]const u8, host: ?[*:0]const u8, port_be: u16, text_len: u16, text: ?*const anyopaque, reply: ?*const RegisterReply, context: ?*anyopaque) i32;
extern "c" fn DNSServiceBrowse(ref: *Ref, flags: u32, interface: u32, kind: [*:0]const u8, domain: ?[*:0]const u8, reply: *const BrowseReply, context: ?*anyopaque) i32;
extern "c" fn DNSServiceResolve(ref: *Ref, flags: u32, interface: u32, name: [*:0]const u8, kind: [*:0]const u8, domain: [*:0]const u8, reply: *const ResolveReply, context: ?*anyopaque) i32;
extern "c" fn DNSServiceGetAddrInfo(ref: *Ref, flags: u32, interface: u32, protocol: u32, host: [*:0]const u8, reply: *const AddressReply, context: ?*anyopaque) i32;
extern "c" fn DNSServiceRefSockFD(ref: Ref) c_int;
extern "c" fn DNSServiceProcessResult(ref: Ref) i32;
extern "c" fn DNSServiceRefDeallocate(ref: Ref) void;
extern "c" fn poll(entries: [*]PollFd, count: c_uint, timeout_ms: c_int) c_int;

/// A game of ours that others can see. It is visible until `stop`.
pub const Announcement = struct {
    ref: Ref = null,

    /// Announce a game under this device's own name. A second one with the same
    /// name gets a number. Starting again replaces what was announced before,
    /// which an iPhone forgets while the app is in the background.
    pub fn start(self: *Announcement, kind: [:0]const u8, port: u16) error{NotAnnounced}!void {
        assert(kind.len > 0);
        assert(port != 0);
        self.stop();
        const fault = DNSServiceRegister(&self.ref, 0, 0, null, kind, null, null, std.mem.nativeToBig(u16, port), versions.record.len, versions.record.ptr, null, null);
        if (fault == OK) return;
        self.ref = null;
        return error.NotAnnounced;
    }

    pub fn stop(self: *Announcement) void {
        if (self.ref) |ref| DNSServiceRefDeallocate(ref);
        self.ref = null;
        assert(self.ref == null);
    }
};

/// Longest name of a service, by the standard.
const NAME_BYTES: u32 = 63;

const Game = struct {
    /// What is being asked about it. Null in a free place, and once all is
    /// known.
    ref: Ref,
    used: bool,
    interface: u32,
    name: [NAME_BYTES:0]u8,
    /// Port 0 until it is known.
    endpoint: socket.Endpoint,
    /// Set by an answer, for `advance` to act on: a question cannot be put
    /// away while it is being answered.
    host: ?[limits.MAX_HOST_NAME_BYTES:0]u8,
    port: u16,
    /// Which builds its host plays with, once `host` is known.
    version: versions.Version,
    failed: bool,
};

pub const Found = struct { name: [:0]const u8, endpoint: socket.Endpoint, version: versions.Version };

/// Looks for games. It must stay where it is, because the system's answers
/// come to its address.
pub const Search = struct {
    kind: [:0]const u8,
    ref: Ref,
    games: [limits.MAX_NEARBY_GAMES]Game,
    /// The system would not look, as when the owner said no.
    refused: bool,

    pub fn initInPlace(self: *Search, kind: [:0]const u8) void {
        assert(kind.len > 0);
        self.kind = kind;
        self.ref = null;
        self.refused = false;
        for (&self.games) |*game| clear(game);
        assert(!self.games[0].used);
    }

    pub fn deinit(self: *Search) void {
        if (self.ref) |ref| DNSServiceRefDeallocate(ref);
        self.ref = null;
        for (&self.games) |*game| drop(game);
        assert(self.ref == null);
    }

    /// Take in what has arrived. Call a few times a second. After a failure it
    /// starts over, because the owner may only now have said yes.
    pub fn look(self: *Search) void {
        if (self.ref == null) {
            const fault = DNSServiceBrowse(&self.ref, 0, 0, self.kind, null, onBrowse, self);
            if (fault != OK) {
                self.ref = null;
                self.refused = true;
                return;
            }
        }
        self.refused = false;
        for (0..limits.MAX_NEARBY_ANSWERS) |_| {
            if (!hasAnswer(self.ref)) break;
            if (DNSServiceProcessResult(self.ref) != OK) self.refused = true;
            if (self.refused) break;
        }
        if (self.refused) return self.deinit();
        for (&self.games) |*game| advance(self, game);
    }

    /// Game number `index` of those that can be joined, or null.
    pub fn found(self: *const Search, index: u32) ?Found {
        assert(index < limits.MAX_NEARBY_GAMES);
        var before = index;
        for (&self.games) |*game| {
            if (!game.used or game.endpoint.host_port == 0) continue;
            if (before == 0) return .{ .name = std.mem.sliceTo(&game.name, 0), .endpoint = game.endpoint, .version = game.version };
            before -= 1;
        }
        return null;
    }
};

fn clear(game: *Game) void {
    game.ref = null;
    game.used = false;
    game.interface = 0;
    game.name = @splat(0);
    game.endpoint = .{ .host_addr = 0, .host_port = 0, ._pad = 0 };
    game.host = null;
    game.port = 0;
    game.version = versions.none;
    game.failed = false;
    assert(!game.used);
}

fn drop(game: *Game) void {
    if (game.ref) |ref| DNSServiceRefDeallocate(ref);
    clear(game);
    assert(game.ref == null);
}

fn hasAnswer(ref: Ref) bool {
    assert(ref != null);
    var entry = [1]PollFd{.{ .fd = DNSServiceRefSockFD(ref), .events = POLL_IN, .revents = 0 }};
    assert(entry[0].fd >= 0);
    return poll(&entry, 1, 0) > 0;
}

/// Read what came about one game, then ask the next question about it: first
/// its host and port, then the host's address.
fn advance(self: *const Search, game: *Game) void {
    assert(self.ref != null);
    if (!game.used) return;
    const ref = game.ref orelse return;
    if (!hasAnswer(ref)) return;
    if (DNSServiceProcessResult(ref) != OK or game.failed) return drop(game);
    if (game.endpoint.host_port != 0) {
        DNSServiceRefDeallocate(ref);
        game.ref = null;
        return;
    }
    const host = game.host orelse return;
    game.host = null;
    DNSServiceRefDeallocate(ref);
    game.ref = null;
    if (DNSServiceGetAddrInfo(&game.ref, 0, game.interface, PROTOCOL_IPV4, &host, onAddress, game) != OK) {
        game.ref = null;
        drop(game);
    }
}

fn onBrowse(_: Ref, flags: u32, interface: u32, fault: i32, name: [*:0]const u8, kind: [*:0]const u8, domain: [*:0]const u8, context: ?*anyopaque) callconv(.c) void {
    const self: *Search = @ptrCast(@alignCast(context.?));
    if (fault != OK) {
        self.refused = true;
        return;
    }
    const text = std.mem.span(name);
    if (text.len == 0 or text.len > NAME_BYTES) return;
    const known = for (&self.games) |*game| {
        if (game.used and std.mem.eql(u8, std.mem.sliceTo(&game.name, 0), text)) break game;
    } else null;
    if (flags & FLAG_ADD == 0) {
        const game = known orelse return;
        if (game.interface == interface) drop(game);
        return;
    }
    // A Mac on Wi-Fi and on a cable has the same game twice.
    if (known != null) return;
    const game = for (&self.games) |*game| {
        if (!game.used) break game;
    } else return;
    game.used = true;
    game.interface = interface;
    @memcpy(game.name[0..text.len], text);
    if (DNSServiceResolve(&game.ref, 0, interface, name, kind, domain, onResolve, game) != OK) {
        game.ref = null;
        drop(game);
    }
}

fn onResolve(_: Ref, _: u32, _: u32, fault: i32, _: [*:0]const u8, host: [*:0]const u8, port_be: u16, text_len: u16, record: ?[*]const u8, context: ?*anyopaque) callconv(.c) void {
    const game: *Game = @ptrCast(@alignCast(context.?));
    assert(game.used);
    const text = std.mem.span(host);
    game.port = std.mem.bigToNative(u16, port_be);
    if (fault != OK or text.len == 0 or text.len > limits.MAX_HOST_NAME_BYTES or game.port == 0) {
        game.failed = true;
        return;
    }
    game.version = versions.readRecord(if (record) |bytes| bytes[0..text_len] else "");
    game.host = @splat(0);
    @memcpy(game.host.?[0..text.len], text);
}

fn onAddress(_: Ref, flags: u32, _: u32, fault: i32, _: [*:0]const u8, address: ?*const socket.SockaddrIn, _: u32, context: ?*anyopaque) callconv(.c) void {
    const game: *Game = @ptrCast(@alignCast(context.?));
    assert(game.used);
    assert(game.port != 0);
    if (fault != OK or address == null) {
        game.failed = true;
        return;
    }
    if (flags & FLAG_ADD == 0) return;
    game.endpoint = .{ .host_addr = std.mem.bigToNative(u32, address.?.sin_addr.s_addr), .host_port = game.port, ._pad = 0 };
}

test "nearby: only games whose address is known can be joined, in order" {
    const testing = std.testing;
    var search: Search = undefined;
    search.initInPlace("_test._udp");
    try testing.expectEqual(null, search.found(0));
    for ([_]usize{ 0, 2 }, [_]u16{ 0, 24816 }) |index, port| {
        search.games[index].used = true;
        search.games[index].name[0] = 'A' + @as(u8, @intCast(index));
        search.games[index].endpoint.host_port = port;
    }
    try testing.expectEqualStrings("C", search.found(0).?.name);
    try testing.expectEqual(null, search.found(1));
}
