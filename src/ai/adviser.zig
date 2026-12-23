//! Asks a language model to command the bots: which team play comes next,
//! where, and whether the map moves.
//!
//! The model runs in another program that speaks the common chat protocol
//! over HTTP, such as `llama-server`. A thread of its own does the waiting,
//! so while a slow or missing model keeps it busy the director carries on
//! alone, and only ever sees a finished, checked answer.

const std = @import("std");
const assert = std.debug.assert;

const plays = @import("plays.zig");
const tactics = @import("tactics.zig");
const socket = @import("../platform/socket.zig");
const stream = @import("../platform/stream.zig");

pub const MAX_QUESTION_BYTES: u32 = 2048;
const MAX_REQUEST_BYTES: u32 = 8192;
const MAX_REPLY_BYTES: u32 = 32 * 1024;
const MAX_NAME_BYTES: u32 = 32;
const MAX_REASON_BYTES: u32 = 160;
/// A thinking model on this machine takes three to eight seconds.
const PATIENCE_S: u32 = 20;
/// Enough thought to weigh a plan. Without a cap it took up to half a
/// minute, and the fight had moved on.
const THINKING_TOKENS: u32 = 256;
/// The thoughts, and then an order of about 60 tokens.
const MAX_TOKENS: u32 = 600;
/// How often the thread looks for a question, in milliseconds.
const POLL_MS: u32 = 20;
/// Rest after a failure, so a missing server is not hammered.
const RETRY_MS: u32 = 3000;

const RULES =
    "You command the red team of bots in an arena shooter against blue. Lead them like a well drilled team and keep the match tense, varied and fair. " ++
    "Pick the next team play; the bots aim, dodge and shoot by themselves. Plays:\n" ++
    "regroup: all fall back home and wait for the dead. Use it after losses.\n" ++
    "push: all gather in the lane 'by', then storm 'place' together. Use it when blue is weak or few.\n" ++
    "pincer: half keep blue busy at 'place' while half come round through 'by', and both strike at once. Use it against someone who holds a place.\n" ++
    "hold: all take posts with crossing fire on 'place'. Use it when blue is coming, or to give blue room when red leads by a lot.\n" ++
    "hunt: each bot searches another lane. Use it when blue is not seen.\n" ++
    "'by' must differ from 'place'. Do not repeat a play that just failed. Set move_map to true only when changing the ground helps the plan. " ++
    "Give the reason in at most ten words.";

pub const Answer = struct {
    kind: plays.Kind,
    place: Name,
    by: Name,
    reason: [MAX_REASON_BYTES]u8,
    reason_len: u32,
    move_map: bool,
    /// Tick the question was about.
    asked: u32,

    pub fn why(self: *const Answer) []const u8 {
        assert(self.reason_len <= MAX_REASON_BYTES);
        return self.reason[0..self.reason_len];
    }
};

const Name = struct {
    bytes: [MAX_NAME_BYTES]u8,
    len: u32,

    fn init(name: []const u8) error{Refused}!Name {
        if (name.len > MAX_NAME_BYTES) return error.Refused;
        var self: Name = .{ .bytes = @splat(0), .len = @intCast(name.len) };
        @memcpy(self.bytes[0..name.len], name);
        assert(self.len <= MAX_NAME_BYTES);
        return self;
    }

    pub fn text(self: *const Name) []const u8 {
        assert(self.len <= MAX_NAME_BYTES);
        return self.bytes[0..self.len];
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
    /// The lanes the answer may name. The map owns the names.
    places: [tactics.MAX_LANES][]const u8,
    place_count: u32,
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
        self.place_count = 0;
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        assert(self.state.raw == .idle);
    }

    /// Ends the thread. A reply still on its way is dropped.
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

    /// Hand over a question about tick `t`. Only when `ready`. The names
    /// in `places` must outlive the adviser.
    pub fn ask(self: *Adviser, question: []const u8, places: []const []const u8, t: u32) void {
        assert(self.ready());
        assert(places.len > 0);
        @memcpy(self.places[0..places.len], places);
        self.place_count = @intCast(places.len);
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
    const places: []const []const u8 = self.places[0..self.place_count];
    var body: [MAX_REQUEST_BYTES - 512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&body);
    try std.json.Stringify.value(.{
        .messages = .{
            .{ .role = "system", .content = @as([]const u8, RULES) },
            .{ .role = "user", .content = @as([]const u8, self.question[0..self.question_len]) },
        },
        .max_tokens = MAX_TOKENS,
        .temperature = 0.7,
        .chat_template_kwargs = .{ .enable_thinking = true },
        .thinking_budget_tokens = THINKING_TOKENS,
        .response_format = .{ .type = "json_schema", .json_schema = .{ .name = "order", .schema = .{
            .type = "object",
            .properties = .{
                .play = .{ .type = "string", .@"enum" = std.meta.fieldNames(plays.Kind) },
                .place = .{ .type = "string", .@"enum" = places },
                .by = .{ .type = "string", .@"enum" = places },
                .move_map = .{ .type = "boolean" },
                .why = .{ .type = "string" },
            },
            .required = .{ "play", "place", "by", "move_map", "why" },
        } } },
    }, .{}, &writer);
    const text = writer.buffered();
    const request = try std.fmt.bufPrint(&self.request, "POST /v1/chat/completions HTTP/1.1\r\nHost: localhost\r\n" ++
        "Content-Type: application/json\r\nConnection: close\r\nContent-Length: {d}\r\n\r\n{s}", .{ text.len, text });
    const reply = try stream.exchange(self.endpoint, request, &self.reply, PATIENCE_S, &self.stopping);
    try read(reply, &self.scratch, &self.answer);
}

/// Take the order out of a whole HTTP reply.
fn read(reply: []const u8, scratch: []u8, answer: *Answer) !void {
    assert(scratch.len > 0);
    if (!std.mem.startsWith(u8, reply, "HTTP/1.1 200")) return error.Refused;
    const split = std.mem.indexOf(u8, reply, "\r\n\r\n") orelse return error.Refused;
    var memory: std.heap.FixedBufferAllocator = .init(scratch);
    const Chat = struct { choices: []const struct { message: struct { content: []const u8 } } };
    const Order = struct { play: plays.Kind, place: []const u8, by: []const u8, move_map: bool, why: []const u8 };
    const lenient: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const chat = try std.json.parseFromSliceLeaky(Chat, memory.allocator(), reply[split + 4 ..], lenient);
    if (chat.choices.len == 0) return error.Refused;
    const order = try std.json.parseFromSliceLeaky(Order, memory.allocator(), chat.choices[0].message.content, lenient);
    answer.kind = order.play;
    answer.place = try .init(order.place);
    answer.by = try .init(order.by);
    // The reason is only printed. Anything but plain text could garble it.
    const length = @min(order.why.len, MAX_REASON_BYTES);
    for (answer.reason[0..length], order.why[0..length]) |*out, char| out.* = if (std.ascii.isPrint(char)) char else ' ';
    answer.reason_len = @intCast(length);
    answer.move_map = order.move_map;
    assert(answer.reason_len <= MAX_REASON_BYTES);
}

const testing = std.testing;

test "adviser: reads an order out of a chat reply and refuses nonsense" {
    var scratch: [4096]u8 = undefined;
    var answer: Answer = undefined;
    const head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n";
    try read(head ++
        \\{"id":"x","choices":[{"index":0,"message":{"role":"assistant","reasoning_content":"push? no","content":"{\"play\":\"pincer\",\"place\":\"bridge\",\"by\":\"tunnel\",\"move_map\":true,\"why\":\"out of\\nsight\"}"}}]}
    , &scratch, &answer);
    try testing.expectEqual(.pincer, answer.kind);
    try testing.expectEqualStrings("bridge", answer.place.text());
    try testing.expectEqualStrings("tunnel", answer.by.text());
    try testing.expectEqualStrings("out of sight", answer.why());
    try testing.expect(answer.move_map);

    const tail = "\\\"by\\\":\\\"b\\\",\\\"move_map\\\":true,\\\"why\\\":\\\"\\\"}\"}}]}";
    const open = head ++ "{\"choices\":[{\"message\":{\"content\":\"{";
    const nonsense = [_][]const u8{
        "",
        "HTTP/1.1 503 Loading\r\n\r\n{}",
        head,
        head ++ "{\"choices\":[]}",
        head ++ "{\"choices\":[{\"message\":{\"content\":\"go left\"}}]}",
        open ++ "\\\"play\\\":\\\"surrender\\\",\\\"place\\\":\\\"a\\\"," ++ tail,
        open ++ "\\\"play\\\":\\\"push\\\",\\\"place\\\":3," ++ tail,
        open ++ "\\\"play\\\":\\\"push\\\",\\\"place\\\":\\\"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\\\"," ++ tail,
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
    adviser.ask("where is everyone?", &.{"bridge"}, 7);
    for (0..500) |_| {
        const answer = adviser.take() catch return;
        try testing.expectEqual(null, answer);
        nap(10);
    }
    return error.TestUnexpectedResult;
}
