//! Asks a language model to command the bots: which team play comes next,
//! where, and what changes on the map. In between, the model may build on the
//! map itself with the tools of `mason.zig`, one call per question.
//!
//! The model runs in another program that speaks the common chat protocol
//! over HTTP, such as `llama-server`. A thread of its own does the waiting,
//! so while a slow or missing model keeps it busy the director carries on
//! alone, and only ever sees a finished, checked answer.

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");

const masons = @import("mason.zig");
const plays = @import("plays.zig");
const tactics = @import("tactics.zig");
const socket = @import("../platform/socket.zig");
const stream = @import("../platform/stream.zig");

/// A thinking model on this machine takes three to eight seconds.
const PATIENCE_S: u32 = 20;
/// Enough thought to weigh a plan. Without a cap it took up to half a
/// minute, and the fight had moved on.
const THINKING_TOKENS: u32 = 256;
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
    "'by' must differ from 'place'. Do not repeat a play that just failed.\n" ++
    "The map is your weapon too. 'changes' names up to three parts to change together, such as bridge=split. " ++
    "Use it to help the play: cover where red goes in, a wall across blue's view, or the ground gone from under someone who holds a place. " ++
    "It happens about ten seconds later, for both teams. Leave it empty when the map suits you. " ++
    "Give the reason in at most ten words.";

pub const Answer = struct {
    kind: plays.Kind,
    place: Name,
    by: Name,
    reason: [limits.MAX_ADVISER_REASON_BYTES]u8,
    reason_len: u32,
    /// In words such as `bridge=split`.
    changes: [limits.MAX_PART_CHANGES]Name,
    change_count: u32,
    /// Tick the question was about.
    asked: u32,

    pub fn why(self: *const Answer) []const u8 {
        assert(self.reason_len <= limits.MAX_ADVISER_REASON_BYTES);
        return self.reason[0..self.reason_len];
    }
};

/// What a model with tools did.
pub const Reply = struct {
    /// Null when it is content with the map.
    call: ?masons.Call,
    /// What it said about it. Only printed.
    words: [limits.MAX_ADVISER_REASON_BYTES]u8,
    word_count: u32,

    pub fn said(self: *const Reply) []const u8 {
        assert(self.word_count <= self.words.len);
        return self.words[0..self.word_count];
    }
};

/// What a question is about.
pub const Subject = enum { order, map };

pub const Finished = union(Subject) { order: Answer, map: Reply };

const Name = struct {
    bytes: [limits.MAX_ADVISER_NAME_BYTES]u8,
    len: u32,

    fn init(name: []const u8) error{Refused}!Name {
        if (name.len > limits.MAX_ADVISER_NAME_BYTES) return error.Refused;
        var self: Name = .{ .bytes = @splat(0), .len = @intCast(name.len) };
        @memcpy(self.bytes[0..name.len], name);
        assert(self.len <= limits.MAX_ADVISER_NAME_BYTES);
        return self;
    }

    pub fn text(self: *const Name) []const u8 {
        assert(self.len <= limits.MAX_ADVISER_NAME_BYTES);
        return self.bytes[0..self.len];
    }
};

/// Who may touch the shared fields: the director in `idle` and `answered`, the
/// thread in `asked`.
const State = enum(u8) { idle, asked, answered, failed };

/// ~92 KiB. Heap-allocate it.
pub const Adviser = struct {
    endpoint: socket.Endpoint,
    state: std.atomic.Value(State),
    stopping: std.atomic.Value(bool),
    thread: std.Thread,
    /// What the last question was about.
    subject: Subject,
    /// The question, or the messages of a conversation as JSON.
    question: [limits.MAX_ADVISER_TALK_BYTES]u8,
    question_len: u32,
    /// The lanes the answer may name. The map owns the names.
    places: [limits.MAX_LANES][]const u8,
    place_count: u32,
    /// The changes it may name. None on a map that stays still.
    choices: [limits.MAX_MAP_PARTS * limits.MAX_PART_STATES][]const u8,
    choice_count: u32,
    answer: Answer,
    reply_to_map: Reply,
    request: [limits.MAX_ADVISER_REQUEST_BYTES]u8,
    reply: [limits.MAX_ADVISER_REPLY_BYTES]u8,
    scratch: [limits.MAX_ADVISER_REPLY_BYTES]u8,

    pub fn start(self: *Adviser, endpoint: socket.Endpoint) !void {
        assert(endpoint.host_port != 0);
        self.endpoint = endpoint;
        self.state = .init(.idle);
        self.stopping = .init(false);
        self.subject = .order;
        self.question_len = 0;
        self.place_count = 0;
        self.choice_count = 0;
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
    /// in `places` and `choices` must outlive the adviser.
    pub fn ask(self: *Adviser, question: []const u8, places: []const []const u8, choices: []const []const u8, t: u32) void {
        assert(self.ready());
        assert(places.len > 0);
        @memcpy(self.places[0..places.len], places);
        self.place_count = @intCast(places.len);
        @memcpy(self.choices[0..choices.len], choices);
        self.choice_count = @intCast(choices.len);
        self.answer.asked = t;
        self.send(.order, question);
    }

    /// Let the model use the next tool. `messages` is the inside of a JSON
    /// list. Only when `ready`. The names must outlive the adviser.
    pub fn converse(self: *Adviser, messages: []const u8, places: []const []const u8) void {
        assert(self.ready());
        assert(places.len > 0);
        @memcpy(self.places[0..places.len], places);
        self.place_count = @intCast(places.len);
        self.send(.map, messages);
    }

    fn send(self: *Adviser, subject: Subject, question: []const u8) void {
        assert(question.len > 0);
        assert(question.len <= self.question.len);
        self.subject = subject;
        @memcpy(self.question[0..question.len], question);
        self.question_len = @intCast(question.len);
        self.state.store(.asked, .release);
    }

    /// The answer, once. An error means the model could not be reached or
    /// made no sense; `subject` still says what it was asked about.
    pub fn take(self: *Adviser) error{NoAnswer}!?Finished {
        const state = self.state.load(.acquire);
        assert(!self.stopping.raw);
        switch (state) {
            .idle, .asked => return null,
            .answered => {
                const finished: Finished = switch (self.subject) {
                    .order => .{ .order = self.answer },
                    .map => .{ .map = self.reply_to_map },
                };
                self.state.store(.idle, .release);
                return finished;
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
    var body: [limits.MAX_ADVISER_REQUEST_BYTES - 512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&body);
    switch (self.subject) {
        .order => try writeOrder(self, &writer),
        .map => try writeTools(self, &writer),
    }
    const text = writer.buffered();
    const request = try std.fmt.bufPrint(&self.request, "POST /v1/chat/completions HTTP/1.1\r\nHost: localhost\r\n" ++
        "Content-Type: application/json\r\nConnection: close\r\nContent-Length: {d}\r\n\r\n{s}", .{ text.len, text });
    const reply = try stream.exchange(self.endpoint, request, &self.reply, PATIENCE_S, &self.stopping);
    switch (self.subject) {
        .order => try read(reply, &self.scratch, &self.answer),
        .map => try readCall(reply, &self.scratch, self.places[0..self.place_count], &self.reply_to_map),
    }
}

fn writeOrder(self: *const Adviser, writer: *std.Io.Writer) !void {
    assert(self.subject == .order);
    assert(self.place_count > 0);
    const places: []const []const u8 = self.places[0..self.place_count];
    // A list of nothing is no valid schema, so a still map offers one name
    // and room for none of it.
    const still = [_][]const u8{"nothing"};
    const choices: []const []const u8 = if (self.choice_count > 0) self.choices[0..self.choice_count] else &still;
    const changes_max: u32 = if (self.choice_count > 0) limits.MAX_PART_CHANGES else 0;
    try std.json.Stringify.value(.{
        .messages = .{
            .{ .role = "system", .content = @as([]const u8, RULES) },
            .{ .role = "user", .content = @as([]const u8, self.question[0..self.question_len]) },
        },
        .max_tokens = limits.MAX_ADVISER_TOKENS,
        .temperature = 0.7,
        .chat_template_kwargs = .{ .enable_thinking = true },
        .thinking_budget_tokens = THINKING_TOKENS,
        .response_format = .{ .type = "json_schema", .json_schema = .{ .name = "order", .schema = .{
            .type = "object",
            .properties = .{
                .play = .{ .type = "string", .@"enum" = std.meta.fieldNames(plays.Kind) },
                .place = .{ .type = "string", .@"enum" = places },
                .by = .{ .type = "string", .@"enum" = places },
                .changes = .{ .type = "array", .maxItems = changes_max, .items = .{ .type = "string", .@"enum" = choices } },
                .why = .{ .type = "string" },
            },
            .required = .{ "play", "place", "by", "changes", "why" },
        } } },
    }, .{}, writer);
}

/// Ask for the next tool call. Without thinking: with it Qwen4 took twice as
/// long for the same calls.
fn writeTools(self: *const Adviser, writer: *std.Io.Writer) !void {
    assert(self.subject == .map);
    assert(self.place_count > 0);
    const place = .{ .type = "string", .@"enum" = @as([]const []const u8, self.places[0..self.place_count]) };
    const nothing = .{ .type = "object", .properties = struct {}{} };
    var json: std.json.Stringify = .{ .writer = writer };
    try json.beginObject();
    try json.objectField("messages");
    try json.beginWriteRaw();
    try writer.print("[{s}]", .{self.question[0..self.question_len]});
    json.endWriteRaw();
    try json.objectField("tools");
    try json.write(.{
        tool("look", "See one place: its size, who is there, and what stands there.", .{ .type = "object", .properties = .{ .place = place }, .required = .{"place"} }),
        tool("propose", "Pick one piece to add, or an added piece to remove. Finds the free spot nearest to the middle of that side and answers at once. Replaces your last proposal.", .{
            .type = "object",
            .properties = .{
                .what = .{ .type = "string", .@"enum" = std.meta.fieldNames(masons.What) },
                .place = place,
                .side = .{ .type = "string", .@"enum" = std.meta.fieldNames(masons.Side) },
                .facing = .{ .type = "string", .@"enum" = std.meta.fieldNames(masons.Way), .description = "Cover and walls shield against shots from there. Steps, ramps and bridges lead up that way." },
            },
            .required = .{ "what", "place", "side", "facing" },
        }),
        tool("check", "Try the proposal out on a copy of the map. Takes about five seconds. Refused when someone could leave the map or get stuck.", nothing),
        tool("commit", "Build the proposal that passed the check. An alarm warns everyone first.", nothing),
    });
    try json.objectField("tool_choice");
    try json.write("auto");
    try json.objectField("parallel_tool_calls");
    try json.write(false);
    try json.objectField("max_tokens");
    try json.write(limits.MAX_ADVISER_CALL_TOKENS);
    try json.objectField("temperature");
    try json.write(0.7);
    try json.objectField("chat_template_kwargs");
    try json.write(.{ .enable_thinking = false });
    try json.endObject();
}

fn Declared(comptime Parameters: type) type {
    return struct { type: []const u8 = "function", function: struct { name: []const u8, description: []const u8, parameters: Parameters } };
}

fn tool(name: []const u8, description: []const u8, parameters: anytype) Declared(@TypeOf(parameters)) {
    assert(std.meta.stringToEnum(masons.Tool, name) != null);
    assert(description.len > 0);
    return .{ .function = .{ .name = name, .description = description, .parameters = parameters } };
}

/// The JSON of a whole HTTP reply.
fn bodyOf(reply: []const u8) error{Refused}![]const u8 {
    if (!std.mem.startsWith(u8, reply, "HTTP/1.1 200")) return error.Refused;
    const split = std.mem.indexOf(u8, reply, "\r\n\r\n") orelse return error.Refused;
    assert(split + 4 <= reply.len);
    return reply[split + 4 ..];
}

/// Copy what fits of a text that is only printed. Anything but plain
/// letters could garble the terminal.
fn plain(text: []const u8, out: *[limits.MAX_ADVISER_REASON_BYTES]u8) u32 {
    const length = @min(text.len, out.len);
    for (out[0..length], text[0..length]) |*to, char| to.* = if (std.ascii.isPrint(char)) char else ' ';
    assert(length <= out.len);
    return @intCast(length);
}

/// Take the tool call out of a whole HTTP reply. An answer without one means
/// that the map may stay as it is.
fn readCall(reply: []const u8, scratch: []u8, places: []const []const u8, out: *Reply) !void {
    assert(scratch.len > 0);
    assert(places.len > 0);
    var memory: std.heap.FixedBufferAllocator = .init(scratch);
    const Use = struct { function: struct { name: masons.Tool, arguments: []const u8 } };
    const Chat = struct { choices: []const struct { message: struct { content: ?[]const u8 = null, tool_calls: []const Use = &.{} } } };
    const lenient: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const chat = try std.json.parseFromSliceLeaky(Chat, memory.allocator(), try bodyOf(reply), lenient);
    if (chat.choices.len == 0) return error.Refused;
    const message = &chat.choices[0].message;
    out.word_count = plain(message.content orelse "", &out.words);
    out.call = null;
    if (message.tool_calls.len == 0) return;
    const use = &message.tool_calls[0].function;
    const arguments = use.arguments;
    out.call = switch (use.name) {
        .check => .check,
        .commit => .commit,
        .look => look: {
            const Look = struct { place: []const u8 };
            const wanted = try std.json.parseFromSliceLeaky(Look, memory.allocator(), arguments, lenient);
            break :look .{ .look = try placeNamed(places, wanted.place) };
        },
        .propose => propose: {
            const Proposal = struct { what: masons.What, place: []const u8, side: masons.Side, facing: masons.Way };
            const wanted = try std.json.parseFromSliceLeaky(Proposal, memory.allocator(), arguments, lenient);
            break :propose .{ .propose = .{ .what = wanted.what, .place = try placeNamed(places, wanted.place), .side = wanted.side, .facing = wanted.facing } };
        },
    };
}

fn placeNamed(places: []const []const u8, name: []const u8) error{Refused}!u32 {
    assert(places.len > 0);
    assert(places.len <= limits.MAX_LANES);
    for (places, 0..) |place, index| if (std.mem.eql(u8, place, name)) return @intCast(index);
    return error.Refused;
}

/// Take the order out of a whole HTTP reply.
fn read(reply: []const u8, scratch: []u8, answer: *Answer) !void {
    assert(scratch.len > 0);
    var memory: std.heap.FixedBufferAllocator = .init(scratch);
    const Chat = struct { choices: []const struct { message: struct { content: []const u8 } } };
    const Order = struct { play: plays.Kind, place: []const u8, by: []const u8, changes: []const []const u8, why: []const u8 };
    const lenient: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const chat = try std.json.parseFromSliceLeaky(Chat, memory.allocator(), try bodyOf(reply), lenient);
    if (chat.choices.len == 0) return error.Refused;
    const order = try std.json.parseFromSliceLeaky(Order, memory.allocator(), chat.choices[0].message.content, lenient);
    answer.kind = order.play;
    answer.place = try .init(order.place);
    answer.by = try .init(order.by);
    answer.reason_len = plain(order.why, &answer.reason);
    if (order.changes.len > answer.changes.len) return error.Refused;
    for (order.changes, answer.changes[0..order.changes.len]) |change, *out| out.* = try .init(change);
    answer.change_count = @intCast(order.changes.len);
    assert(answer.reason_len <= limits.MAX_ADVISER_REASON_BYTES);
}

const testing = std.testing;

test "adviser: reads an order out of a chat reply and refuses nonsense" {
    var scratch: [4096]u8 = undefined;
    var answer: Answer = undefined;
    const head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n";
    try read(head ++
        \\{"id":"x","choices":[{"index":0,"message":{"role":"assistant","reasoning_content":"push? no","content":"{\"play\":\"pincer\",\"place\":\"bridge\",\"by\":\"tunnel\",\"changes\":[\"bridge=split\"],\"why\":\"out of\\nsight\"}"}}]}
    , &scratch, &answer);
    try testing.expectEqual(.pincer, answer.kind);
    try testing.expectEqualStrings("bridge", answer.place.text());
    try testing.expectEqualStrings("tunnel", answer.by.text());
    try testing.expectEqualStrings("out of sight", answer.why());
    try testing.expectEqual(1, answer.change_count);
    try testing.expectEqualStrings("bridge=split", answer.changes[0].text());

    const tail = "\\\"by\\\":\\\"b\\\",\\\"changes\\\":[],\\\"why\\\":\\\"\\\"}\"}}]}";
    const open = head ++ "{\"choices\":[{\"message\":{\"content\":\"{";
    const nonsense = [_][]const u8{
        "",
        "HTTP/1.1 503 Loading\r\n\r\n{}",
        head,
        head ++ "{\"choices\":[]}",
        head ++ "{\"choices\":[{\"message\":{\"content\":\"go left\"}}]}",
        open ++ "\\\"play\\\":\\\"surrender\\\",\\\"place\\\":\\\"a\\\"," ++ tail,
        open ++ "\\\"play\\\":\\\"push\\\",\\\"place\\\":3," ++ tail,
        open ++ "\\\"play\\\":\\\"push\\\",\\\"place\\\":\\\"a\\\",\\\"by\\\":\\\"b\\\",\\\"changes\\\":[\\\"a\\\",\\\"b\\\",\\\"c\\\",\\\"d\\\"],\\\"why\\\":\\\"\\\"}\"}}]}",
        open ++ "\\\"play\\\":\\\"push\\\",\\\"place\\\":\\\"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\\\"," ++ tail,
    };
    for (nonsense) |reply| {
        if (read(reply, &scratch, &answer)) |_| return error.TestUnexpectedResult else |_| {}
    }
}

test "adviser: reads a tool call out of a chat reply and refuses unknown words" {
    var scratch: [4096]u8 = undefined;
    var reply: Reply = undefined;
    const places = [_][]const u8{ "plaza", "north" };
    const head = "HTTP/1.1 200 OK\r\n\r\n{\"choices\":[{\"message\":{\"content\":";
    const use = ",\"tool_calls\":[{\"id\":\"x\",\"function\":{\"name\":";
    try readCall(head ++ "\"Block\\nit.\"" ++ use ++
        \\"propose","arguments":"{\"what\":\"wall\",\"place\":\"north\",\"side\":\"east\",\"facing\":\"south\"}"}}]}}]}
    , &scratch, &places, &reply);
    const wish = reply.call.?.propose;
    try testing.expectEqual(.wall, wish.what);
    try testing.expectEqual(1, wish.place);
    try testing.expectEqual(.east, wish.side);
    try testing.expectEqual(.south, wish.facing);
    try testing.expectEqualStrings("Block it.", reply.said());
    try readCall(head ++ "null" ++ use ++ "\"check\",\"arguments\":\"{}\"}}]}}]}", &scratch, &places, &reply);
    try testing.expectEqual(masons.Call.check, reply.call.?);
    try readCall(head ++ "\"leave it\"}}]}", &scratch, &places, &reply);
    try testing.expectEqual(null, reply.call);

    const nonsense = [_][]const u8{
        "\"explode\",\"arguments\":\"{}\"}}]}}]}",
        "\"look\",\"arguments\":\"{}\"}}]}}]}",
        "\"look\",\"arguments\":\"{\\\"place\\\":\\\"moon\\\"}\"}}]}}]}",
        "\"propose\",\"arguments\":\"{\\\"what\\\":\\\"wall\\\",\\\"place\\\":\\\"plaza\\\"}\"}}]}}]}",
    };
    inline for (nonsense) |tail| {
        if (readCall(head ++ "null" ++ use ++ tail, &scratch, &places, &reply)) |_| return error.TestUnexpectedResult else |_| {}
    }
}

test "adviser: nobody listening is a failed answer, not a hang" {
    const adviser = try testing.allocator.create(Adviser);
    defer testing.allocator.destroy(adviser);
    // Port 1 is reserved and closed.
    try adviser.start(.{ .host_addr = socket.INADDR_LOOPBACK, .host_port = 1 });
    defer adviser.stop();
    adviser.ask("where is everyone?", &.{"bridge"}, &.{}, 7);
    for (0..500) |_| {
        const answer = adviser.take() catch return;
        try testing.expectEqual(null, answer);
        nap(10);
    }
    return error.TestUnexpectedResult;
}
