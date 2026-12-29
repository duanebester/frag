//! Takes one question at a time to a language model and waits for the answer.
//!
//! The model runs in another program that speaks the common chat protocol
//! over HTTP, such as `llama-server`. Waiting takes seconds, so it happens on
//! a thread of its own, and the game carries on meanwhile. What is asked, and
//! what counts as an answer, is up to the owner's `consult`.

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");
const socket = @import("../platform/socket.zig");
const stream = @import("../platform/stream.zig");

/// A thinking model on this machine takes three to eight seconds.
const PATIENCE_S: u32 = 20;
/// How often the thread looks for a question, in milliseconds.
const POLL_MS: u32 = 20;
/// Rest after a failure, so a missing server is not hammered.
const RETRY_MS: u32 = 3000;

/// Who may touch what `consult` reads and writes: the owner in `idle` and
/// `answered`, the thread in `asked`.
const State = enum(u8) { idle, asked, answered, failed };

pub const Courier = struct {
    endpoint: socket.Endpoint,
    state: std.atomic.Value(State),
    stopping: std.atomic.Value(bool),
    thread: std.Thread,
    context: *anyopaque,
    /// Runs on the thread: ask with `post` and check the reply. An error is a
    /// failed answer.
    consult: *const fn (context: *anyopaque) anyerror!void,

    /// `self` and `context` must stay where they are until `stop`.
    pub fn start(self: *Courier, endpoint: socket.Endpoint, context: *anyopaque, consult: *const fn (context: *anyopaque) anyerror!void) !void {
        assert(endpoint.host_port != 0);
        self.endpoint = endpoint;
        self.state = .init(.idle);
        self.stopping = .init(false);
        self.context = context;
        self.consult = consult;
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        assert(self.state.raw == .idle);
    }

    /// Ends the thread. A reply still on its way is dropped.
    pub fn stop(self: *Courier) void {
        assert(!self.stopping.raw);
        self.stopping.store(true, .release);
        self.thread.join();
        assert(self.stopping.raw);
    }

    /// Whether a new question can be asked now.
    pub fn ready(self: *const Courier) bool {
        assert(!self.stopping.raw);
        return self.state.load(.acquire) == .idle;
    }

    /// Let the thread go with the question that the owner has written down.
    pub fn send(self: *Courier) void {
        assert(self.ready());
        self.state.store(.asked, .release);
    }

    /// True once per answer, which stays readable until the next `send`. An
    /// error means the model could not be reached or made no sense.
    pub fn arrived(self: *Courier) error{NoAnswer}!bool {
        assert(!self.stopping.raw);
        const state = self.state.load(.acquire);
        if (state == .idle or state == .asked) return false;
        self.state.store(.idle, .release);
        return if (state == .failed) error.NoAnswer else true;
    }

    /// Send `body` to the model and return the JSON of its reply, which lies
    /// in `reply`. Only for `consult`.
    pub fn post(self: *Courier, body: []const u8, request: *[limits.MAX_ADVISER_REQUEST_BYTES]u8, reply: *[limits.MAX_ADVISER_REPLY_BYTES]u8) ![]const u8 {
        assert(self.state.raw == .asked);
        assert(body.len > 0);
        const text = try std.fmt.bufPrint(request, "POST /v1/chat/completions HTTP/1.1\r\nHost: localhost\r\n" ++
            "Content-Type: application/json\r\nConnection: close\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body });
        return stream.exchange(self.endpoint, text, reply, PATIENCE_S, &self.stopping);
    }
};

fn run(self: *Courier) void {
    assert(self.endpoint.host_port != 0);
    var rest_ms: u32 = 0;
    while (!self.stopping.load(.acquire)) {
        nap(POLL_MS);
        rest_ms -|= POLL_MS;
        if (rest_ms > 0 or self.state.load(.acquire) != .asked) continue;
        self.consult(self.context) catch {
            rest_ms = RETRY_MS;
            self.state.store(.failed, .release);
            continue;
        };
        self.state.store(.answered, .release);
    }
}

pub fn nap(milliseconds: u32) void {
    assert(milliseconds > 0);
    assert(milliseconds < 1000);
    const request: std.c.timespec = .{ .sec = 0, .nsec = @as(isize, milliseconds) * std.time.ns_per_ms };
    _ = std.c.nanosleep(&request, null); // Waking early only means looking sooner.
}

/// The JSON of a whole HTTP reply.
pub fn bodyOf(reply: []const u8) error{Refused}![]const u8 {
    if (!std.mem.startsWith(u8, reply, "HTTP/1.1 200")) return error.Refused;
    const split = std.mem.indexOf(u8, reply, "\r\n\r\n") orelse return error.Refused;
    assert(split + 4 <= reply.len);
    return reply[split + 4 ..];
}

/// Copy what fits of a text that is only printed. Anything but plain
/// letters could garble the terminal, so it becomes a blank. A dash is three
/// such bytes, and a run of blanks would grow each time a model repeats its
/// own words, so only the first is kept.
pub fn plain(text: []const u8, out: *[limits.MAX_ADVISER_REASON_BYTES]u8) u32 {
    var length: u32 = 0;
    for (text) |char| {
        if (length == out.len) break;
        const kept = if (std.ascii.isPrint(char)) char else ' ';
        if (kept == ' ' and length > 0 and out[length - 1] == ' ') continue;
        out[length] = kept;
        length += 1;
    }
    assert(length <= text.len);
    assert(length <= out.len);
    return length;
}
