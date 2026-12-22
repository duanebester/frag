//! One question and one answer over TCP, for a helper program on this
//! machine. It blocks, so it belongs on a thread of its own.

const std = @import("std");
const assert = std.debug.assert;

const datagram = @import("socket.zig");

const AF_INET: c_int = 2;
const SOCK_STREAM: c_int = 1;
const SOL_SOCKET: c_int = 0xFFFF;
const SO_SNDTIMEO: c_int = 0x1005;
const SO_RCVTIMEO: c_int = 0x1006;
/// Without it, writing to a server that hung up would end the process.
const SO_NOSIGPIPE: c_int = 0x1022;
const Timeval = extern struct { seconds: i64, microseconds: i32, _pad: i32 = 0 };

const c = struct {
    extern "c" fn socket(domain: c_int, kind: c_int, protocol: c_int) c_int;
    extern "c" fn connect(fd: c_int, address: *const datagram.SockaddrIn, length: u32) c_int;
    extern "c" fn setsockopt(fd: c_int, level: c_int, name: c_int, value: *const anyopaque, length: u32) c_int;
    extern "c" fn write(fd: c_int, bytes: [*]const u8, length: usize) isize;
    extern "c" fn read(fd: c_int, bytes: [*]u8, length: usize) isize;
    extern "c" fn close(fd: c_int) c_int;
};

pub const Error = error{ Unreachable, Broken, TooLong };

/// Send `request` and read until the other side closes. No single read or
/// write waits longer than `patience_s`.
pub fn exchange(endpoint: datagram.Endpoint, request: []const u8, reply: []u8, patience_s: u32) Error![]const u8 {
    assert(request.len > 0);
    assert(patience_s > 0);
    const fd = c.socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return error.Unreachable;
    defer _ = c.close(fd); // Nothing useful is left to do if this fails.

    const patience: Timeval = .{ .seconds = patience_s, .microseconds = 0 };
    const on: c_int = 1;
    for ([_]c_int{ SO_SNDTIMEO, SO_RCVTIMEO }) |option| {
        if (c.setsockopt(fd, SOL_SOCKET, option, &patience, @sizeOf(Timeval)) != 0) return error.Broken;
    }
    if (c.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, @sizeOf(c_int)) != 0) return error.Broken;
    const address = datagram.sockaddrFromEndpoint(endpoint);
    if (c.connect(fd, &address, @sizeOf(datagram.SockaddrIn)) != 0) return error.Unreachable;

    var sent: usize = 0;
    while (sent < request.len) {
        const count = c.write(fd, request.ptr + sent, request.len - sent);
        if (count <= 0) return error.Broken;
        sent += @intCast(count);
    }
    var received: usize = 0;
    while (received < reply.len) {
        const count = c.read(fd, reply.ptr + received, reply.len - received);
        if (count < 0) return error.Broken;
        if (count == 0) return reply[0..received];
        received += @intCast(count);
    }
    return error.TooLong;
}
