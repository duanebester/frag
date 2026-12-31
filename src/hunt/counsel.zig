//! Asks a language model what the herd should do next, and after each level
//! what it has learned.
//!
//! The model only picks from the orders that `orders.zig` allows, and the
//! hogs carry them out by themselves, so a strange answer is at worst a poor
//! plan. Its lesson is only text, which it gets to read again on the next
//! level (`memory.zig`). A courier (`platform/courier.zig`) waits for the reply, and
//! the game never does.

const std = @import("std");
const assert = std.debug.assert;

const couriers = @import("../platform/courier.zig");
const farms = @import("farm.zig");
const limits = @import("../limits.zig");
const memories = @import("memory.zig");
const orders = @import("orders.zig");
const plans = @import("plan.zig");
const socket = @import("../platform/socket.zig");

/// One order and a few words. A charge that comes ten seconds late is no use,
/// so the model neither thinks nor writes at length.
const TOKENS: u32 = 90;
const REASON_CHARS: u32 = 80;

const SETTING = "You lead a herd of wild hogs, a pest on a farm, in the marsh beside it and at a logging camp in the snow. A hunter with a rifle guards it from a wooden stand at the south end. " ++
    std.fmt.comptimePrint("The herd wins a level when it has wrecked {d} of the {d} farm goods that stand in the lanes. It loses when time runs out or the last hog is dead, and a hog that was shot does not come back on this level, so do not waste lives. ", .{ farms.WRECKS_TO_WIN, plans.GOODS });
const ORDERS = "Orders:\n" ++
    "forage: graze in the open and calm down. A stray hog may still break something.\n" ++
    "hide: each hog stands still behind a bale of hay, out of sight. Good under fire, but it wins nothing.\n" ++
    "raid: four hogs, or six once the herd is experienced, run to the goods on 'side' and ram them, while the others stay hidden. A raid ends after two wrecks or three losses. The way to win. Pick the side the hunter does not look at, or where raids cost the fewest hogs. Best while the hunter is down.\n" ++
    "gather: the herd bands together unseen behind the rows of bales on 'side'. Every charge starts with it.\n" ++
    "charge: up to three of the hogs in cover rush up the stand and gore the hunter, and the others stay hidden. It takes many gores to bring him down, but then he cannot guard the farm for a while. The last hog always charges. A hog that the hunter walks up to on the ground turns on him without an order, and while he is down there nobody watches the rest of the farm. Possible after gather, once three are in cover. Give it as soon as most are in cover.\n";
const RULES = SETTING ++ ORDERS ++
    "Use what earlier levels taught you, and follow your plan unless it fails. Pick one of the orders that are possible now. Give the reason in at most ten words.";
const REVIEW = SETTING ++ ORDERS ++
    "A level has just ended. The next field is laid out differently, but the hunter is the same. Write a plan for yourself for the next level, in at most 25 words: " ++
    "which orders, in which order, on which side, and what to avoid. Base it on the record, and change what did not work.";

/// Both a reason and a plan.
pub const Text = [limits.MAX_ADVISER_REASON_BYTES]u8;

/// What the model was asked, and so what the answer holds.
pub const Topic = enum { order, plan };

pub const Answer = struct {
    /// Only for the topic `order`.
    order: orders.Order,
    /// Why, which is only printed, or the plan.
    text: Text,
    text_len: u32,
    /// Tick the question was about.
    asked: u32,

    pub fn words(self: *const Answer) []const u8 {
        assert(self.text_len <= self.text.len);
        return self.text[0..self.text_len];
    }
};

/// How a level went.
pub const Outcome = struct { won: bool, kills: u32, wrecked: u32, gored: u32, seconds: u32 };

/// ~85 KiB. Heap-allocate it.
pub const Counsel = struct {
    courier: couriers.Courier,
    question: [limits.MAX_ADVISER_QUESTION_BYTES]u8,
    question_len: u32,
    topic: Topic,
    kinds: orders.Kinds,
    answer: Answer,
    request: [limits.MAX_ADVISER_REQUEST_BYTES]u8,
    reply: [limits.MAX_ADVISER_REPLY_BYTES]u8,
    scratch: [limits.MAX_ADVISER_REPLY_BYTES]u8,

    pub fn start(self: *Counsel, endpoint: socket.Endpoint) !void {
        assert(endpoint.host_port != 0);
        self.question_len = 0;
        self.topic = .order;
        try self.courier.start(endpoint, self, consult);
        assert(self.courier.ready());
    }

    /// Ask for the next order at `sight`. Only when the courier is ready.
    pub fn ask(self: *Counsel, leader: *const orders.Leader, sight: *const orders.Sight) void {
        assert(self.courier.ready());
        var writer: std.Io.Writer = .fixed(&self.question);
        // The text is short and its numbers are bounded.
        orders.describe(leader, sight, &writer) catch @panic("MAX_ADVISER_QUESTION_BYTES is too small for the herd");
        self.kinds = leader.allowed(sight);
        self.send(.order, writer.buffered().len, sight.tick);
    }

    /// Ask for a plan after a level. Only when the courier is ready.
    pub fn review(self: *Counsel, outcome: *const Outcome, memory: *const memories.Memory, tick: u32) void {
        assert(self.courier.ready());
        var writer: std.Io.Writer = .fixed(&self.question);
        report(outcome, memory, &writer) catch @panic("MAX_ADVISER_QUESTION_BYTES is too small for the herd");
        self.send(.plan, writer.buffered().len, tick);
    }

    fn send(self: *Counsel, topic: Topic, length: usize, tick: u32) void {
        assert(length > 0);
        assert(length <= self.question.len);
        self.topic = topic;
        self.question_len = @intCast(length);
        self.answer.asked = tick;
        self.courier.send();
    }
};

fn report(outcome: *const Outcome, memory: *const memories.Memory, writer: *std.Io.Writer) !void {
    assert(outcome.wrecked <= plans.GOODS);
    try writer.print("You {s} this level after {d} seconds: {d} goods wrecked, {d} hogs lost, the hunter gored {d} times. ", .{ if (outcome.won) "won" else "lost", outcome.seconds, outcome.wrecked, outcome.kills, outcome.gored });
    try orders.remember(memory, writer);
}

fn consult(context: *anyopaque) !void {
    const self: *Counsel = @ptrCast(@alignCast(context));
    assert(self.question_len > 0);
    var body: [limits.MAX_ADVISER_QUESTION_BYTES * 2]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&body);
    try write(self, &writer);
    const reply = try self.courier.post(writer.buffered(), &self.request, &self.reply);
    switch (self.topic) {
        .order => try readOrder(reply, &self.scratch, self.kinds, &self.answer),
        .plan => try readPlan(reply, &self.scratch, &self.answer),
    }
}

fn write(self: *const Counsel, writer: *std.Io.Writer) !void {
    assert(self.question_len > 0);
    const question: []const u8 = self.question[0..self.question_len];
    if (self.topic == .plan) return writeChat(writer, REVIEW, question, .{
        .type = "object",
        .properties = .{ .plan = .{ .type = "string", .maxLength = @as(u32, @typeInfo(Text).array.len) } },
        .required = .{"plan"},
    });
    assert(self.kinds.count() > 0);
    var names: [std.enums.values(orders.Kind).len][]const u8 = undefined;
    var count: usize = 0;
    var kinds = self.kinds.iterator();
    while (kinds.next()) |kind| : (count += 1) names[count] = @tagName(kind);
    try writeChat(writer, RULES, question, .{
        .type = "object",
        .properties = .{
            .order = .{ .type = "string", .@"enum" = @as([]const []const u8, names[0..count]) },
            .side = .{ .type = "string", .@"enum" = std.meta.fieldNames(orders.Side) },
            .why = .{ .type = "string", .maxLength = REASON_CHARS },
        },
        .required = .{ "order", "side", "why" },
    });
}

fn writeChat(writer: *std.Io.Writer, rules: []const u8, question: []const u8, schema: anytype) !void {
    assert(rules.len > 0);
    assert(question.len > 0);
    try std.json.Stringify.value(.{
        .messages = .{
            .{ .role = "system", .content = rules },
            .{ .role = "user", .content = question },
        },
        .max_tokens = TOKENS,
        .temperature = 0.7,
        .chat_template_kwargs = .{ .enable_thinking = false },
        .response_format = .{ .type = "json_schema", .json_schema = .{ .name = "answer", .schema = schema } },
    }, .{}, writer);
}

/// What the model wrote, out of a whole HTTP reply.
fn read(comptime Wish: type, reply: []const u8, scratch: []u8) !Wish {
    assert(scratch.len > 0);
    var memory: std.heap.FixedBufferAllocator = .init(scratch);
    const Chat = struct { choices: []const struct { message: struct { content: []const u8 } } };
    const lenient: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const chat = try std.json.parseFromSliceLeaky(Chat, memory.allocator(), try couriers.bodyOf(reply), lenient);
    if (chat.choices.len == 0) return error.Refused;
    return std.json.parseFromSliceLeaky(Wish, memory.allocator(), chat.choices[0].message.content, lenient);
}

fn readOrder(reply: []const u8, scratch: []u8, kinds: orders.Kinds, answer: *Answer) !void {
    assert(kinds.count() > 0);
    const wish = try read(struct { order: orders.Kind, side: orders.Side, why: []const u8 }, reply, scratch);
    if (!kinds.contains(wish.order)) return error.Refused;
    answer.order = .{ .kind = wish.order, .side = wish.side };
    answer.text_len = couriers.plain(wish.why, &answer.text);
}

fn readPlan(reply: []const u8, scratch: []u8, answer: *Answer) !void {
    const wish = try read(struct { plan: []const u8 }, reply, scratch);
    // An empty plan would wipe out the last one.
    if (wish.plan.len == 0) return error.Refused;
    answer.text_len = couriers.plain(wish.plan, &answer.text);
    assert(answer.text_len > 0);
}

const testing = std.testing;
const head = "HTTP/1.1 200 OK\r\n\r\n{\"choices\":[{\"message\":{\"content\":\"";
const tail = "\"}}]}";

test "counsel: reads an order out of a chat reply, and refuses nonsense and what was not offered" {
    var scratch: [4096]u8 = undefined;
    var answer: Answer = undefined;
    const kinds = orders.Kinds.initMany(&.{ .hide, .gather });
    try readOrder(head ++ "{\\\"order\\\":\\\"gather\\\",\\\"side\\\":\\\"east\\\",\\\"why\\\":\\\"he looks\\\\nwest\\\"}" ++ tail, &scratch, kinds, &answer);
    try testing.expectEqual(orders.Order{ .kind = .gather, .side = .east }, answer.order);
    try testing.expectEqualStrings("he looks west", answer.words());
    for ([_][]const u8{
        "",
        "HTTP/1.1 503 Loading\r\n\r\n{}",
        "HTTP/1.1 200 OK\r\n\r\n{\"choices\":[]}",
        head ++ "run" ++ tail,
        head ++ "{\\\"order\\\":\\\"charge\\\",\\\"side\\\":\\\"east\\\",\\\"why\\\":\\\"\\\"}" ++ tail,
        head ++ "{\\\"order\\\":\\\"hide\\\",\\\"side\\\":\\\"up\\\",\\\"why\\\":\\\"\\\"}" ++ tail,
    }) |reply| {
        if (readOrder(reply, &scratch, kinds, &answer)) |_| return error.TestUnexpectedResult else |_| {}
    }
}

test "counsel: a plan is kept as plain text, and an empty one is refused" {
    var scratch: [4096]u8 = undefined;
    var answer: Answer = undefined;
    try readPlan(head ++ "{\\\"plan\\\":\\\"Raid east.\\\\nThen — hide.\\\"}" ++ tail, &scratch, &answer);
    try testing.expectEqualStrings("Raid east. Then hide.", answer.words());
    try testing.expectError(error.Refused, readPlan(head ++ "{\\\"plan\\\":\\\"\\\"}" ++ tail, &scratch, &answer));
}

test "counsel: the question after a level holds the record and the last plan" {
    // Otherwise nothing would pass from one level to the next.
    var memory: memories.Memory = .{};
    memory.note(.raid, &.{.east}, .{ .gained = 2, .lost = 1 });
    memory.closeLevel(.{ .won = false, .kills = 6 });
    memory.setPlan("Raid the east twice.");
    var buffer: [limits.MAX_ADVISER_QUESTION_BYTES]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try report(&.{ .won = false, .kills = 6, .wrecked = 3, .gored = 1, .seconds = 720 }, &memory, &writer);
    for ([_][]const u8{ "lost this level after 720 seconds", "played 1 levels against this hunter and won 0", "Raids in the east so far: 1 tried, 2 goods wrecked, 1 hogs lost", "Raid the east twice." }) |part| {
        try testing.expect(std.mem.find(u8, writer.buffered(), part) != null);
    }
}
