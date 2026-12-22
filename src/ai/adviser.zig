//! Asks a language model what the director should do next.
//!
//! The model runs in another program that speaks the common chat protocol
//! over HTTP, such as `llama-server`. A thread of its own does the waiting,
//! so while a slow or missing model keeps it busy the director carries on
//! alone, and only ever sees a finished, checked answer.

const std = @import("std");
const assert = std.debug.assert;

const socket = @import("../platform/socket.zig");
const stream = @import("../platform/stream.zig");

pub const MAX_QUESTION_BYTES: u32 = 2048;
const MAX_REQUEST_BYTES: u32 = 8192;
const MAX_REPLY_BYTES: u32 = 32 * 1024;
const MAX_NAME_BYTES: u32 = 32;
const MAX_REASON_BYTES: u32 = 160;
const PATIENCE_S: u32 = 4;
/// How often the thread looks for a question, in milliseconds.
const POLL_MS: u32 = 20;
/// Rest after a failure, so a missing server is not hammered.
const RETRY_MS: u32 = 3000;

const RULES =
    "You direct enemy bots in a fast arena shooter so that the fight stays tense and fair. " ++
    "Pick the lane one bot takes to flank the player. Prefer a lane the player is not in or near, and vary your choice. " ++
    "Set shift to true to move the map when the player has held one spot too long. " ++
    "Give the reason in at most eight words.";

pub const Answer = struct {
    name: [MAX_NAME_BYTES]u8,
    name_len: u32,
    reason: [MAX_REASON_BYTES]u8,
    reason_len: u32,
    shift: bool,
    /// Tick the question was about.
    asked: u32,

    pub fn flank(self: *const Answer) []const u8 {
        assert(self.name_len <= MAX_NAME_BYTES);
        return self.name[0..self.name_len];
    }

    pub fn why(self: *const Answer) []const u8 {
        assert(self.reason_len <= MAX_REASON_BYTES);
        return self.reason[0..self.reason_len];
    }
};

/// Who may touch the shared fields: the director in `idle` and `answered`, the
/// thread in `asked`.
const State = enum(u8) { idle, asked, answered, failed };

/// ~46 KiB. Heap-allocate it.
pub const Adviser = struct {
    endpoint: socket.Endpoint,
    state: std.atomic.Value(State),
    stopping: std.atomic.Value(bool),
    thread: std.Thread,
    question: [MAX_QUESTION_BYTES]u8,
    question_len: u32,
    answer: Answer,
    request: [MAX_REQUEST_BYTES]u8,
    reply: [MAX_REPLY_BYTES]u8,
    scratch: [MAX_REPLY_BYTES]u8,

    pub fn start(self: *Adviser, endpoint: socket.Endpoint) !void {
        assert(endpoint.host_port != 0);
        self.endpoint = endpoint;
        self.state = .init(.idle);
        self.stopping = .init(false);
        self.question_len = 0;
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        assert(self.state.raw == .idle);
    }

    /// Ends the thread. Waits for a reply still on its way.
    pub fn stop(self: *Adviser) void {
        assert(!self.stopping.raw);
        self.stopping.store(true, .release);
        self.thread.join();
        assert(self.stopping.raw);
    }

    /// Whether a new question can be asked now.
    pub fn ready(self: *const Adviser) bool {
        assert(!self.stopping.raw);
        return self.state.load(.acquire) == .idle;
    }

    /// Hand over a question about tick `t`. Only when `ready`.
    pub fn ask(self: *Adviser, question: []const u8, t: u32) void {
        assert(self.ready());
        assert(question.len <= self.question.len);
        @memcpy(self.question[0..question.len], question);
        self.question_len = @intCast(question.len);
        self.answer.asked = t;
        self.state.store(.asked, .release);
    }

    /// The answer, once. An error means the model could not be reached or
    /// made no sense.
    pub fn take(self: *Adviser) error{NoAnswer}!?Answer {
        const state = self.state.load(.acquire);
        assert(!self.stopping.raw);
        switch (state) {
            .idle, .asked => return null,
            .answered => {
                const answer = self.answer;
                self.state.store(.idle, .release);
                return answer;
            },
            .failed => {
                self.state.store(.idle, .release);
                return error.NoAnswer;
            },
        }
    }
};

fn run(self: *Adviser) void {
    assert(self.endpoint.host_port != 0);
    var rest_ms: u32 = 0;
    while (!self.stopping.load(.acquire)) {
        nap(POLL_MS);
        rest_ms -|= POLL_MS;
        if (rest_ms > 0 or self.state.load(.acquire) != .asked) continue;
        consult(self) catch {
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

fn consult(self: *Adviser) !void {
    assert(self.state.raw == .asked);
    assert(self.question_len > 0);
    var body: [MAX_REQUEST_BYTES - 512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&body);
    try std.json.Stringify.value(.{
        .messages = .{
            .{ .role = "system", .content = @as([]const u8, RULES) },
            .{ .role = "user", .content = @as([]const u8, self.question[0..self.question_len]) },
        },
        .max_tokens = 80,
        .temperature = 0.7,
        // Thinking first would take longer than the moment lasts.
        .chat_template_kwargs = .{ .enable_thinking = false },
        .response_format = .{ .type = "json_schema", .json_schema = .{ .name = "order", .schema = .{
            .type = "object",
            .properties = .{ .flank = .{ .type = "string" }, .shift = .{ .type = "boolean" }, .why = .{ .type = "string" } },
            .required = .{ "flank", "shift", "why" },
        } } },
    }, .{}, &writer);
    const text = writer.buffered();
    const request = try std.fmt.bufPrint(&self.request, "POST /v1/chat/completions HTTP/1.1\r\nHost: localhost\r\n" ++
        "Content-Type: application/json\r\nConnection: close\r\nContent-Length: {d}\r\n\r\n{s}", .{ text.len, text });
    const reply = try stream.exchange(self.endpoint, request, &self.reply, PATIENCE_S);
    try read(reply, &self.scratch, &self.answer);
}

/// Take the order out of a whole HTTP reply.
fn read(reply: []const u8, scratch: []u8, answer: *Answer) !void {
    assert(scratch.len > 0);
    if (!std.mem.startsWith(u8, reply, "HTTP/1.1 200")) return error.Refused;
    const split = std.mem.indexOf(u8, reply, "\r\n\r\n") orelse return error.Refused;
    var memory: std.heap.FixedBufferAllocator = .init(scratch);
    const Chat = struct { choices: []const struct { message: struct { content: []const u8 } } };
    const Order = struct { flank: []const u8, shift: bool, why: []const u8 };
    const lenient: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const chat = try std.json.parseFromSliceLeaky(Chat, memory.allocator(), reply[split + 4 ..], lenient);
    if (chat.choices.len == 0) return error.Refused;
    const order = try std.json.parseFromSliceLeaky(Order, memory.allocator(), chat.choices[0].message.content, lenient);
    if (order.flank.len > MAX_NAME_BYTES) return error.Refused;
    @memcpy(answer.name[0..order.flank.len], order.flank);
    answer.name_len = @intCast(order.flank.len);
    // The reason is only printed. Anything but plain text could garble it.
    const length = @min(order.why.len, MAX_REASON_BYTES);
    for (answer.reason[0..length], order.why[0..length]) |*out, char| out.* = if (std.ascii.isPrint(char)) char else ' ';
    answer.reason_len = @intCast(length);
    answer.shift = order.shift;
    assert(answer.name_len <= MAX_NAME_BYTES);
}

const testing = std.testing;

test "adviser: reads an order out of a chat reply and refuses nonsense" {
    var scratch: [4096]u8 = undefined;
    var answer: Answer = undefined;
    const head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n";
    try read(head ++
        \\{"id":"x","choices":[{"index":0,"message":{"role":"assistant","content":"{\"flank\":\"tunnel\",\"shift\":true,\"why\":\"out of\\nsight\"}"}}]}
    , &scratch, &answer);
    try testing.expectEqualStrings("tunnel", answer.flank());
    try testing.expectEqualStrings("out of sight", answer.why());
    try testing.expect(answer.shift);

    const nonsense = [_][]const u8{
        "",
        "HTTP/1.1 503 Loading\r\n\r\n{}",
        head,
        head ++ "{\"choices\":[]}",
        head ++ "{\"choices\":[{\"message\":{\"content\":\"go left\"}}]}",
        head ++ "{\"choices\":[{\"message\":{\"content\":\"{\\\"flank\\\":3,\\\"shift\\\":true,\\\"why\\\":\\\"\\\"}\"}}]}",
        head ++ "{\"choices\":[{\"message\":{\"content\":\"{\\\"flank\\\":\\\"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\\\",\\\"shift\\\":true,\\\"why\\\":\\\"\\\"}\"}}]}",
    };
    for (nonsense) |reply| {
        if (read(reply, &scratch, &answer)) |_| return error.TestUnexpectedResult else |_| {}
    }
}

test "adviser: nobody listening is a failed answer, not a hang" {
    const adviser = try testing.allocator.create(Adviser);
    defer testing.allocator.destroy(adviser);
    // Port 1 is reserved and closed.
    try adviser.start(.{ .host_addr = socket.INADDR_LOOPBACK, .host_port = 1 });
    defer adviser.stop();
    adviser.ask("where is everyone?", 7);
    for (0..500) |_| {
        const answer = adviser.take() catch return;
        try testing.expectEqual(null, answer);
        nap(10);
    }
    return error.TestUnexpectedResult;
}
