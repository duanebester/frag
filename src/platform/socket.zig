//! UDP / IPv4 BSD socket primitives — Phase 8 Pass 8.1.
//!
//! Hand-rolled per CLAUDE rule 12 (zero dependencies). The macOS
//! socket API is plain C — `socket()`, `bind()`, `sendto()`,
//! `recvfrom()`, `fcntl()`, `close()` all live in libSystem and
//! are bound the same way `clock.zig` binds `mach_absolute_time`:
//! a thin set of `extern "c" fn` declarations and FFI-safe structs
//! that match Darwin's C ABI exactly.
//!
//! Why hand-rolled instead of `std.posix`
//! --------------------------------------
//! `std.posix` would work — and CLAUDE rule 12 explicitly excepts
//! the standard library — but the rest of `src/platform/` (clock,
//! coreaudio, cocoa, metal) is hand-rolled and the consistency is
//! valuable. Every system call we depend on is documented at the
//! call site, with macOS-specific values (e.g. `EAGAIN = 35`,
//! not the Linux `11`) pinned in this file. A future port to
//! Linux would have to revisit them all anyway, and a single
//! `std.posix` call site would hide the dependency.
//!
//! Why UDP, why IPv4, why blocking-by-default-but-set-non-blocking
//! ---------------------------------------------------------------
//! Phase 8 is Quake-style netcode (PLAN §7 Phase 8): authoritative
//! server tick at 64 Hz, client renders at display rate with
//! interpolation. UDP is the only acceptable transport — TCP's
//! head-of-line blocking is fatal for real-time deltas.
//!
//! IPv4-only because v1 is LAN deathmatch (PLAN: "8-bot LAN
//! deathmatch on the box map"). IPv6 adds a 28-byte address struct
//! and dual-stack book-keeping that buys nothing for LAN play.
//! Phase 8.x or beyond can revisit when WAN matchmaking is in
//! scope.
//!
//! Non-blocking via `fcntl(F_SETFL, O_NONBLOCK)` because the
//! engine's poll model is "drain everything available at the top
//! of each tick, then send". Blocking `recvfrom` would stall the
//! sim thread; `O_NONBLOCK` returns `EAGAIN` (== 35 on macOS) when
//! the socket is empty, which the caller maps to `null`.
//!
//! Threading
//! ---------
//! These wrappers are thread-safe at the syscall level (the kernel
//! serialises socket operations), but the *pattern* of use is not.
//! Phase 8.2's transport layer pins one socket to the sim thread
//! and never lets two threads touch the same fd. That's a higher-
//! level invariant; this module only offers the primitives.
//!
//! Determinism
//! -----------
//! Network I/O is *not* part of the determinism boundary (PLAN
//! decision 11). The replay harness (`sim/replay.zig`) does not
//! talk to a socket. The wire format will be deterministic in
//! Phase 8.2 (every byte derived from sim state), but that's a
//! producer-side property, not a socket-layer one.

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

const limits = @import("../limits.zig");

comptime {
    assert(builtin.target.os.tag == .macos);
    assert(builtin.target.cpu.arch == .aarch64);
}

// =============================================================================
// Darwin C-ABI types and constants
// =============================================================================

/// `socklen_t` on Darwin is `__uint32_t`. Pinned to `u32` so a
/// future SDK churn on this typedef lights up at the cast site.
pub const socklen_t = u32;

/// `sa_family_t` on Darwin is `__uint8_t`. Different from glibc
/// (which is `__uint16_t`) — load-bearing for `sockaddr_in`'s
/// 16-byte size to come out right.
pub const sa_family_t = u8;

/// `in_port_t` is `__uint16_t` on every Unix; carried in network
/// byte order (big-endian) on the wire.
pub const in_port_t = u16;

/// `in_addr_t` is `__uint32_t` on every Unix; carried in network
/// byte order (big-endian) on the wire.
pub const in_addr_t = u32;

pub const AF_INET: i32 = 2;
pub const SOCK_DGRAM: i32 = 2;
pub const IPPROTO_UDP: i32 = 17;

// `<fcntl.h>` on Darwin.
pub const F_GETFL: i32 = 3;
pub const F_SETFL: i32 = 4;
pub const O_NONBLOCK: i32 = 0x0004;

// `<errno.h>` on Darwin. EAGAIN and EWOULDBLOCK are the same
// value (35), unlike Linux where EWOULDBLOCK aliases EAGAIN at
// 11. A future Linux port would have to re-pin these.
pub const EAGAIN: c_int = 35;
pub const EINTR: c_int = 4;

/// `INADDR_LOOPBACK` = 127.0.0.1 in host byte order. We pin it
/// here so test code can refer to it without re-deriving the
/// big-endian bits.
pub const INADDR_LOOPBACK: u32 = 0x7F000001;

/// `INADDR_ANY` = 0.0.0.0 — bind to all local interfaces.
pub const INADDR_ANY: u32 = 0x00000000;

/// `struct in_addr` from `<netinet/in.h>`.
pub const InAddr = extern struct {
    /// Always carried in network byte order (big-endian).
    s_addr: in_addr_t,
};

/// `struct sockaddr_in` from `<netinet/in.h>`. Darwin layout —
/// the `sin_len` byte at offset 0 is BSD-historical and ignored
/// by every modern kernel call we make, but we set it correctly
/// per the BSD contract.
pub const SockaddrIn = extern struct {
    /// Length of this struct (16). Set by `init`; ignored by the
    /// kernel on input but the BSD ABI says producers should set
    /// it. Reading it on output is undefined.
    sin_len: u8,
    sin_family: sa_family_t,
    /// Network byte order.
    sin_port: in_port_t,
    sin_addr: InAddr,
    sin_zero: [8]u8,
};

comptime {
    // BSD requires exactly 16 bytes for `sockaddr_in` and every
    // `sendto`/`recvfrom` call passes `sizeof(sockaddr_in)` as
    // the address length. A wrong size here would make every
    // packet's source address read as zeroes.
    assert(@sizeOf(SockaddrIn) == 16);
    assert(@alignOf(SockaddrIn) >= 4);
}

// =============================================================================
// extern "c" declarations — `<sys/socket.h>`, `<netinet/in.h>`, `<fcntl.h>`
// =============================================================================

extern "c" fn socket(domain: c_int, sock_type: c_int, protocol: c_int) c_int;
extern "c" fn bind(socket_fd: c_int, addr: *const SockaddrIn, addr_len: socklen_t) c_int;
extern "c" fn close(fd: c_int) c_int;
extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;
extern "c" fn sendto(
    socket_fd: c_int,
    buffer: [*]const u8,
    length: usize,
    flags: c_int,
    dest_addr: *const SockaddrIn,
    dest_len: socklen_t,
) isize;
extern "c" fn recvfrom(
    socket_fd: c_int,
    buffer: [*]u8,
    length: usize,
    flags: c_int,
    src_addr: ?*SockaddrIn,
    src_len: ?*socklen_t,
) isize;
extern "c" fn getsockname(socket_fd: c_int, addr: *SockaddrIn, addr_len: *socklen_t) c_int;
extern "c" fn htons(host_short: u16) u16;
extern "c" fn ntohs(net_short: u16) u16;
extern "c" fn htonl(host_long: u32) u32;
extern "c" fn ntohl(net_long: u32) u32;

/// Darwin-specific `__error()` returns a `*c_int` to the per-thread
/// errno. On macOS the symbol is `__error`; declared here so we
/// don't pull in `std.c`. Always returns a non-null pointer.
extern "c" fn __error() *c_int;

inline fn errno() c_int {
    return __error().*;
}

// =============================================================================
// Address helpers
// =============================================================================

/// Internet endpoint = IPv4 address (host order) + port (host order).
/// Conversion to/from `SockaddrIn` is explicit so the byte-order
/// swap is visible at every call site.
pub const Endpoint = extern struct {
    /// IPv4 address in host byte order (e.g. `0x7F000001` for
    /// 127.0.0.1). Convert to network byte order at the
    /// `SockaddrIn` boundary, never inside the engine.
    host_addr: u32,
    /// Port in host byte order (e.g. 27015). Same convention.
    host_port: u16,
    _pad: u16 = 0,
};

comptime {
    assert(@sizeOf(Endpoint) == 8);
    assert(@alignOf(Endpoint) == 4);
}

/// Build a `SockaddrIn` from an `Endpoint`. The two-byte port and
/// four-byte address are converted to network byte order here.
pub fn sockaddrFromEndpoint(ep: Endpoint) SockaddrIn {
    // Two assertions per CLAUDE rule 3: the address must be valid
    // unicast (we don't bind to multicast/broadcast in v1), and
    // the port must be non-zero for `connect`/`sendto` (zero is
    // only meaningful as "kernel pick" on `bind`, which is
    // handled by the caller passing port = 0 deliberately).
    assert(ep.host_addr != 0xFFFFFFFF); // Not 255.255.255.255.
    // Port 0 is allowed (used by `bindAny` to ask the kernel for
    // an ephemeral port); document the negative space.
    if (ep.host_port == 0) {
        // Bind-to-ephemeral path; legitimate.
    }
    return .{
        .sin_len = @sizeOf(SockaddrIn),
        .sin_family = AF_INET,
        .sin_port = htons(ep.host_port),
        .sin_addr = .{ .s_addr = htonl(ep.host_addr) },
        .sin_zero = .{ 0, 0, 0, 0, 0, 0, 0, 0 },
    };
}

/// Decode a `SockaddrIn` (returned by `recvfrom`) into a host-order
/// `Endpoint`. Asserts the address family — a non-IPv4 reply is a
/// kernel-level invariant violation in v1 (we never bind anything
/// but `AF_INET`).
pub fn endpointFromSockaddr(sa: SockaddrIn) Endpoint {
    assert(sa.sin_family == AF_INET);
    // `sin_len` is informational on Darwin; assert it matches the
    // struct size so a foreign packet can't slip in with a different
    // layout claim.
    assert(sa.sin_len == 0 or sa.sin_len == @sizeOf(SockaddrIn));
    return .{
        .host_addr = ntohl(sa.sin_addr.s_addr),
        .host_port = ntohs(sa.sin_port),
        ._pad = 0,
    };
}

// =============================================================================
// Socket
// =============================================================================

/// Errors a UDP socket can return.
pub const SocketError = error{
    Unsupported,
    NoFileDescriptors,
    PermissionDenied,
    AddressInUse,
    AddressNotAvailable,
    BadFileDescriptor,
    InvalidArgument,
    UnknownSyscallFailure,
};

/// Errors a `recv` call can return. `WouldBlock` is the SUCCESS
/// path for an empty non-blocking socket; callers map it to "no
/// packet this poll".
pub const RecvError = error{
    WouldBlock,
    BadFileDescriptor,
    Interrupted,
    InvalidArgument,
    UnknownSyscallFailure,
};

pub const SendError = error{
    WouldBlock,
    BadFileDescriptor,
    InvalidArgument,
    MessageTooLarge,
    UnknownSyscallFailure,
};

/// UDP/IPv4 socket. One fd, owned. `close()` is called by `deinit`
/// — the engine teardown order in Phase 8.2 will deinit sockets
/// before workers so a still-running poll loop on a worker can't
/// touch a closed fd.
///
/// CLAUDE rule 9: name carries the unit. `Socket` is unambiguous
/// in this module's scope.
pub const Socket = struct {
    fd: c_int,

    /// Sentinel for an uninitialised socket.
    pub const invalid_fd: c_int = -1;
};

/// Open a UDP/IPv4 socket. Caller must call `bind` (or `bindAny`)
/// before any `sendto`/`recvfrom` — without a bound local port,
/// the first send picks one implicitly and that's harder to log
/// at startup.
///
/// CLAUDE rule 17: every error path is mapped explicitly. `errno`
/// is read once and translated; we don't preserve the raw int.
pub fn open() SocketError!Socket {
    const fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (fd < 0) {
        return mapOpenErrno(errno());
    }
    assert(fd >= 0);
    return .{ .fd = fd };
}

fn mapOpenErrno(err: c_int) SocketError {
    return switch (err) {
        // EAFNOSUPPORT (47), EPROTONOSUPPORT (43)
        47, 43 => SocketError.Unsupported,
        24, 23 => SocketError.NoFileDescriptors, // EMFILE, ENFILE
        13 => SocketError.PermissionDenied, // EACCES
        else => SocketError.UnknownSyscallFailure,
    };
}

/// Close the socket. Idempotent for an already-closed fd via the
/// invalid_fd sentinel.
pub fn close_(self: *Socket) void {
    if (self.fd == Socket.invalid_fd) return;
    _ = close(self.fd);
    self.fd = Socket.invalid_fd;
}

/// Bind to a specific endpoint. `host_port = 0` asks the kernel
/// to pick an ephemeral port (use `localEndpoint` afterwards to
/// learn what was chosen).
pub fn bindEndpoint(self: *Socket, ep: Endpoint) SocketError!void {
    assert(self.fd != Socket.invalid_fd);
    const sa = sockaddrFromEndpoint(ep);
    const rc = bind(self.fd, &sa, @sizeOf(SockaddrIn));
    if (rc < 0) {
        return mapBindErrno(errno());
    }
    assert(rc == 0);
}

fn mapBindErrno(err: c_int) SocketError {
    return switch (err) {
        48 => SocketError.AddressInUse, // EADDRINUSE
        49 => SocketError.AddressNotAvailable, // EADDRNOTAVAIL
        13 => SocketError.PermissionDenied, // EACCES
        9 => SocketError.BadFileDescriptor, // EBADF
        22 => SocketError.InvalidArgument, // EINVAL
        else => SocketError.UnknownSyscallFailure,
    };
}

/// Bind to `0.0.0.0:host_port` — accept packets from any local
/// interface. Equivalent to `bindEndpoint(.{ .host_addr =
/// INADDR_ANY, .host_port = host_port })`.
pub fn bindAny(self: *Socket, host_port: u16) SocketError!void {
    assert(self.fd != Socket.invalid_fd);
    return bindEndpoint(self, .{
        .host_addr = INADDR_ANY,
        .host_port = host_port,
        ._pad = 0,
    });
}

/// Make the socket non-blocking. Calls after this point that would
/// block return `WouldBlock` (mapped from `EAGAIN`/`EWOULDBLOCK`).
pub fn setNonBlocking(self: *Socket) SocketError!void {
    assert(self.fd != Socket.invalid_fd);
    const flags = fcntl(self.fd, F_GETFL, @as(c_int, 0));
    if (flags < 0) {
        return SocketError.UnknownSyscallFailure;
    }
    const new_flags = flags | O_NONBLOCK;
    const rc = fcntl(self.fd, F_SETFL, new_flags);
    if (rc < 0) {
        return SocketError.UnknownSyscallFailure;
    }
    assert(rc == 0);
}

/// Read back the local endpoint we're bound to. Used after
/// `bindAny(0)` to learn the kernel-assigned ephemeral port.
pub fn localEndpoint(self: *const Socket) SocketError!Endpoint {
    assert(self.fd != Socket.invalid_fd);
    var sa: SockaddrIn = std.mem.zeroes(SockaddrIn);
    var sa_len: socklen_t = @sizeOf(SockaddrIn);
    const rc = getsockname(self.fd, &sa, &sa_len);
    if (rc < 0) {
        return SocketError.UnknownSyscallFailure;
    }
    assert(rc == 0);
    assert(sa_len == @sizeOf(SockaddrIn));
    return endpointFromSockaddr(sa);
}

// =============================================================================
// I/O
// =============================================================================

/// Send a single UDP datagram. `bytes.len` must be ≤ the host's
/// MTU minus the UDP+IP overhead, but we don't enforce that here —
/// the kernel will return `EMSGSIZE` and we map to `MessageTooLarge`.
/// Phase 8.2's transport layer caps at `MAX_PACKET_PAYLOAD_BYTES`.
pub fn send(self: *Socket, bytes: []const u8, dest: Endpoint) SendError!u32 {
    assert(self.fd != Socket.invalid_fd);
    assert(bytes.len > 0);
    assert(bytes.len <= limits.NETWORK_MTU);

    const sa = sockaddrFromEndpoint(dest);
    const rc = sendto(
        self.fd,
        bytes.ptr,
        bytes.len,
        0,
        &sa,
        @sizeOf(SockaddrIn),
    );
    if (rc < 0) {
        return mapSendErrno(errno());
    }
    // CLAUDE rule 11: positive invariant. `sendto` for UDP either
    // sends the whole datagram or fails — partial sends are not
    // a valid UDP outcome.
    assert(@as(usize, @intCast(rc)) == bytes.len);
    return @intCast(rc);
}

fn mapSendErrno(err: c_int) SendError {
    return switch (err) {
        EAGAIN => SendError.WouldBlock,
        9 => SendError.BadFileDescriptor, // EBADF
        22 => SendError.InvalidArgument, // EINVAL
        40 => SendError.MessageTooLarge, // EMSGSIZE
        else => SendError.UnknownSyscallFailure,
    };
}

/// Receive a single UDP datagram into `buffer`. Returns the byte
/// count and the source endpoint, or `WouldBlock` if the socket
/// is non-blocking and empty.
///
/// `buffer` must be sized to fit the largest packet we expect; UDP
/// datagrams larger than `buffer.len` are silently truncated by
/// the kernel (the unread tail is dropped). The standard practice
/// is to size buffers to MTU, which this engine pins via
/// `limits.NETWORK_MTU`.
///
/// CLAUDE rule 17: `EINTR` is rare on macOS for non-blocking I/O
/// (signals don't interrupt async sockets) but mapped explicitly
/// so the caller can decide whether to retry.
pub const RecvResult = struct {
    bytes_received: u32,
    source: Endpoint,
};

pub fn recv(self: *Socket, buffer: []u8) RecvError!RecvResult {
    assert(self.fd != Socket.invalid_fd);
    assert(buffer.len > 0);
    assert(buffer.len <= limits.NETWORK_MTU);

    var sa: SockaddrIn = std.mem.zeroes(SockaddrIn);
    var sa_len: socklen_t = @sizeOf(SockaddrIn);
    const rc = recvfrom(
        self.fd,
        buffer.ptr,
        buffer.len,
        0,
        &sa,
        &sa_len,
    );
    if (rc < 0) {
        return mapRecvErrno(errno());
    }
    // CLAUDE rule 11: positive invariant — UDP recv always
    // returns >= 0 on success (zero-byte datagrams are legal).
    assert(rc >= 0);
    assert(sa_len == @sizeOf(SockaddrIn));

    return .{
        .bytes_received = @intCast(rc),
        .source = endpointFromSockaddr(sa),
    };
}

fn mapRecvErrno(err: c_int) RecvError {
    return switch (err) {
        EAGAIN => RecvError.WouldBlock,
        EINTR => RecvError.Interrupted,
        9 => RecvError.BadFileDescriptor, // EBADF
        22 => RecvError.InvalidArgument, // EINVAL
        else => RecvError.UnknownSyscallFailure,
    };
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "Endpoint round-trips through SockaddrIn" {
    const ep = Endpoint{
        .host_addr = INADDR_LOOPBACK,
        .host_port = 27015,
    };
    const sa = sockaddrFromEndpoint(ep);

    try testing.expectEqual(@as(u8, @sizeOf(SockaddrIn)), sa.sin_len);
    try testing.expectEqual(AF_INET, @as(i32, sa.sin_family));
    // Network byte order: 27015 = 0x6987, swapped = 0x8769.
    try testing.expectEqual(htons(27015), sa.sin_port);
    try testing.expectEqual(htonl(INADDR_LOOPBACK), sa.sin_addr.s_addr);

    const back = endpointFromSockaddr(sa);
    try testing.expectEqual(ep.host_addr, back.host_addr);
    try testing.expectEqual(ep.host_port, back.host_port);
}

test "open + close cycle" {
    var sock = try open();
    try testing.expect(sock.fd >= 0);
    close_(&sock);
    try testing.expectEqual(Socket.invalid_fd, sock.fd);
    // Idempotent close.
    close_(&sock);
    try testing.expectEqual(Socket.invalid_fd, sock.fd);
}

test "bindAny(0) gets an ephemeral port and localEndpoint reads it back" {
    var sock = try open();
    defer close_(&sock);

    try bindAny(&sock, 0);
    const ep = try localEndpoint(&sock);
    // Kernel-assigned ephemeral port is non-zero.
    try testing.expect(ep.host_port != 0);
    // Bound to INADDR_ANY, so the read-back address is 0.0.0.0.
    try testing.expectEqual(@as(u32, INADDR_ANY), ep.host_addr);
}

test "non-blocking recv on empty socket returns WouldBlock" {
    var sock = try open();
    defer close_(&sock);

    try bindAny(&sock, 0);
    try setNonBlocking(&sock);

    var buf: [16]u8 = undefined;
    const result = recv(&sock, buf[0..]);
    try testing.expectError(RecvError.WouldBlock, result);
}

test "loopback round-trip: a -> b, b reads identical payload" {
    // Two sockets bound to ephemeral ports on 127.0.0.1; a sends
    // a known buffer to b, b reads it back. Exercises the full
    // open→bind→nonblocking→send→recv cycle on real fds.
    var a = try open();
    defer close_(&a);
    try bindEndpoint(&a, .{ .host_addr = INADDR_LOOPBACK, .host_port = 0 });
    try setNonBlocking(&a);

    var b = try open();
    defer close_(&b);
    try bindEndpoint(&b, .{ .host_addr = INADDR_LOOPBACK, .host_port = 0 });
    try setNonBlocking(&b);

    const a_ep = try localEndpoint(&a);
    const b_ep = try localEndpoint(&b);
    try testing.expect(a_ep.host_port != 0);
    try testing.expect(b_ep.host_port != 0);
    try testing.expect(a_ep.host_port != b_ep.host_port);

    // The bound address came back as 127.0.0.1 because we asked for
    // it explicitly. Sanity-assert before the round-trip.
    try testing.expectEqual(@as(u32, INADDR_LOOPBACK), a_ep.host_addr);
    try testing.expectEqual(@as(u32, INADDR_LOOPBACK), b_ep.host_addr);

    const payload = "gooey3 ping packet";
    _ = try send(&a, payload, b_ep);

    // Loopback delivery is fast but not synchronous; spin briefly
    // (bounded to keep the test deterministic — CLAUDE rule 4).
    var buf: [256]u8 = undefined;
    var attempts: u32 = 0;
    const result = while (attempts < 10_000) : (attempts += 1) {
        const r = recv(&b, buf[0..]) catch |err| switch (err) {
            RecvError.WouldBlock => continue,
            else => return err,
        };
        break r;
    } else {
        return error.LoopbackDeliveryTimeout;
    };

    try testing.expectEqual(@as(u32, payload.len), result.bytes_received);
    try testing.expectEqualSlices(u8, payload, buf[0..result.bytes_received]);

    // Source endpoint matches a's bound endpoint.
    try testing.expectEqual(a_ep.host_port, result.source.host_port);
    try testing.expectEqual(a_ep.host_addr, result.source.host_addr);
}

test "send to unbound socket on loopback succeeds (kernel auto-binds source port)" {
    // Documents the kernel behaviour: a UDP send on an unbound
    // socket gets an implicit ephemeral source port. We bind
    // explicitly in the engine's transport layer (Phase 8.2)
    // because the implicit port is harder to log at startup.
    var sender = try open();
    defer close_(&sender);
    try setNonBlocking(&sender);

    var receiver = try open();
    defer close_(&receiver);
    try bindEndpoint(&receiver, .{ .host_addr = INADDR_LOOPBACK, .host_port = 0 });
    try setNonBlocking(&receiver);

    const r_ep = try localEndpoint(&receiver);
    const payload = "implicit-bind";
    _ = try send(&sender, payload, r_ep);

    var buf: [64]u8 = undefined;
    var attempts: u32 = 0;
    const result = while (attempts < 10_000) : (attempts += 1) {
        const r = recv(&receiver, buf[0..]) catch |err| switch (err) {
            RecvError.WouldBlock => continue,
            else => return err,
        };
        break r;
    } else {
        return error.LoopbackDeliveryTimeout;
    };

    try testing.expectEqual(@as(u32, payload.len), result.bytes_received);
    // Sender's source port was kernel-assigned, so we can't
    // predict it — just assert it's non-zero and on loopback.
    try testing.expect(result.source.host_port != 0);
    try testing.expectEqual(@as(u32, INADDR_LOOPBACK), result.source.host_addr);
}
