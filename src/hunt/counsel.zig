//! Asks a language model what the herd should do next.
//!
//! The model only picks from the orders that `orders.zig` allows, and the
//! boars carry them out by themselves, so a strange answer is at worst a poor
//! plan. A courier (`ai/courier.zig`) waits for the reply, and the game never
//! does.

const std = @import("std");
const assert = std.debug.assert;

const couriers = @import("../ai/courier.zig");
const limits = @import("../limits.zig");
const orders = @import("orders.zig");
const socket = @import("../platform/socket.zig");

/// One order and a few words. A charge that comes ten seconds late is no use,
/// so the model neither thinks nor writes at length.
const TOKENS: u32 = 90;
const REASON_CHARS: u32 = 80;

const RULES =
    "You lead a herd of wild boars in a wheat field at nightfall. A hunter with a rifle shoots from a wooden stand at the south end. " ++
    "Outwit the hunter: lose few boars, and gore the hunter when you can. Orders:\n" ++
    "forage: graze in the open and calm down. Good when the hunter has been quiet for long.\n" ++
    "hide: each boar stands still behind a bale of hay, out of sight. Good under fire, but it wins nothing.\n" ++
    "gather: the herd bands together unseen behind the rows of bales on 'side'. Pick the side the hunter does not look at, or both. Every charge starts with it, so give it whenever it is possible, unless the herd is badly thinned.\n" ++
    "charge: every boar in cover rushes up the stand at once. The only way to win. Possible after gather, once three are in cover. Give it as soon as most are in cover; waiting gets boars killed.\n" ++
    "Pick one of the orders that are possible now. Give the reason in at most ten words.";

pub const Answer = struct {
    order: orders.Order,
    /// Only printed.
    reason: [limits.MAX_ADVISER_REASON_BYTES]u8,
    reason_len: u32,
    /// Tick the question was about.
    asked: u32,

    pub fn why(self: *const Answer) []const u8 {
        assert(self.reason_len <= self.reason.len);
        return self.reason[0..self.reason_len];
    }
};

/// ~85 KiB. Heap-allocate it.
pub const Counsel = struct {
    courier: couriers.Courier,
    question: [limits.MAX_ADVISER_QUESTION_BYTES]u8,
    question_len: u32,
    kinds: orders.Kinds,
    answer: Answer,
    request: [limits.MAX_ADVISER_REQUEST_BYTES]u8,
    reply: [limits.MAX_ADVISER_REPLY_BYTES]u8,
    scratch: [limits.MAX_ADVISER_REPLY_BYTES]u8,

    pub fn start(self: *Counsel, endpoint: socket.Endpoint) !void {
        assert(endpoint.host_port != 0);
        self.question_len = 0;
        try self.courier.start(endpoint, self, consult);
        assert(self.courier.ready());
    }

    /// Ask for the next order at `sight`. Only when the courier is ready.
    pub fn ask(self: *Counsel, leader: *const orders.Leader, sight: *const orders.Sight) void {
        assert(self.courier.ready());
        var writer: std.Io.Writer = .fixed(&self.question);
        // The text is short and its numbers are bounded.
        orders.describe(leader, sight, &writer) catch @panic("MAX_ADVISER_QUESTION_BYTES is too small for the herd");
        self.question_len = @intCast(writer.buffered().len);
        self.kinds = leader.allowed(sight);
        self.answer.asked = sight.tick;
        assert(self.question_len > 0);
        self.courier.send();
    }
};

fn consult(context: *anyopaque) !void {
    const self: *Counsel = @ptrCast(@alignCast(context));
    assert(self.question_len > 0);
    var body: [limits.MAX_ADVISER_QUESTION_BYTES * 2]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&body);
    try write(self, &writer);
    const reply = try self.courier.post(writer.buffered(), &self.request, &self.reply);
    try read(reply, &self.scratch, self.kinds, &self.answer);
}

fn write(self: *const Counsel, writer: *std.Io.Writer) !void {
    assert(self.question_len > 0);
    assert(self.kinds.count() > 0);
    var names: [std.enums.values(orders.Kind).len][]const u8 = undefined;
    var count: usize = 0;
    var kinds = self.kinds.iterator();
    while (kinds.next()) |kind| : (count += 1) names[count] = @tagName(kind);
    try std.json.Stringify.value(.{
        .messages = .{
            .{ .role = "system", .content = @as([]const u8, RULES) },
            .{ .role = "user", .content = @as([]const u8, self.question[0..self.question_len]) },
        },
        .max_tokens = TOKENS,
        .temperature = 0.7,
        .chat_template_kwargs = .{ .enable_thinking = false },
        .response_format = .{ .type = "json_schema", .json_schema = .{ .name = "order", .schema = .{
            .type = "object",
            .properties = .{
                .order = .{ .type = "string", .@"enum" = @as([]const []const u8, names[0..count]) },
                .side = .{ .type = "string", .@"enum" = std.meta.fieldNames(orders.Side) },
                .why = .{ .type = "string", .maxLength = REASON_CHARS },
            },
            .required = .{ "order", "side", "why" },
        } } },
    }, .{}, writer);
}

/// Take the order out of a whole HTTP reply.
fn read(reply: []const u8, scratch: []u8, kinds: orders.Kinds, answer: *Answer) !void {
    assert(scratch.len > 0);
    assert(kinds.count() > 0);
    var memory: std.heap.FixedBufferAllocator = .init(scratch);
    const Chat = struct { choices: []const struct { message: struct { content: []const u8 } } };
    const Wish = struct { order: orders.Kind, side: orders.Side, why: []const u8 };
    const lenient: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const chat = try std.json.parseFromSliceLeaky(Chat, memory.allocator(), try couriers.bodyOf(reply), lenient);
    if (chat.choices.len == 0) return error.Refused;
    const wish = try std.json.parseFromSliceLeaky(Wish, memory.allocator(), chat.choices[0].message.content, lenient);
    if (!kinds.contains(wish.order)) return error.Refused;
    answer.order = .{ .kind = wish.order, .side = wish.side };
    answer.reason_len = couriers.plain(wish.why, &answer.reason);
}

const testing = std.testing;

test "counsel: reads an order out of a chat reply, and refuses nonsense and what was not offered" {
    var scratch: [4096]u8 = undefined;
    var answer: Answer = undefined;
    const kinds = orders.Kinds.initMany(&.{ .hide, .gather });
    const head = "HTTP/1.1 200 OK\r\n\r\n{\"choices\":[{\"message\":{\"content\":\"";
    const tail = "\"}}]}";
    try read(head ++ "{\\\"order\\\":\\\"gather\\\",\\\"side\\\":\\\"east\\\",\\\"why\\\":\\\"he looks\\\\nwest\\\"}" ++ tail, &scratch, kinds, &answer);
    try testing.expectEqual(orders.Order{ .kind = .gather, .side = .east }, answer.order);
    try testing.expectEqualStrings("he looks west", answer.why());
    for ([_][]const u8{
        "",
        "HTTP/1.1 503 Loading\r\n\r\n{}",
        "HTTP/1.1 200 OK\r\n\r\n{\"choices\":[]}",
        head ++ "run" ++ tail,
        head ++ "{\\\"order\\\":\\\"charge\\\",\\\"side\\\":\\\"east\\\",\\\"why\\\":\\\"\\\"}" ++ tail,
        head ++ "{\\\"order\\\":\\\"hide\\\",\\\"side\\\":\\\"up\\\",\\\"why\\\":\\\"\\\"}" ++ tail,
    }) |reply| {
        if (read(reply, &scratch, kinds, &answer)) |_| return error.TestUnexpectedResult else |_| {}
    }
}
