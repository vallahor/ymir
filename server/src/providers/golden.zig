//! The golden cases of the provider library, in the six groups of its design: request bodies,
//! prefix stability, stream replays, usage mapping, error mapping and quirks. None needs the
//! network: streams are recorded files and HTTP goes to the fake provider on 127.0.0.1.
//!
//! A golden that differs writes the actual bytes to `.zig-cache/golden/` and fails. Review the
//! difference, then copy the file over the golden in `testdata/`.

const std = @import("std");
const assert = std.debug.assert;
const metric = @import("../metric.zig");
const testing = std.testing;
const types = @import("types.zig");
const descriptor = @import("descriptor.zig");
const adapter = @import("adapter.zig");
const recover = @import("recover.zig");
const anthropic = @import("anthropic.zig");
const stream_mod = @import("stream.zig");
const chat = @import("chat.zig");
const responses = @import("responses.zig");
const transport = @import("transport.zig");
const fake = @import("fake.zig");
const FakeClock = @import("../clock.zig").FakeClock;
const Document = @import("../wire/document.zig");

const Block = types.Block;
const Message = types.Message;
const Request = types.Request;
const Descriptor = descriptor.Descriptor;

fn golden_matches(name: []const u8, expected: []const u8, actual: []const u8) !bool {
    if (std.mem.eql(u8, expected, actual)) return true;
    const io = testing.io;
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, ".zig-cache/golden");
    var path_buffer: [256]u8 = undefined;
    const path = try std.mem.print(&path_buffer, ".zig-cache/golden/{s}", .{name});
    try cwd.writeFile(io, .{ .sub_path = path, .data = actual });
    std.debug.print("golden {s} differs; the actual bytes are in {s}\n", .{ name, path });
    return false;
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.find(u8, haystack, needle) != null;
}

fn count_of(haystack: []const u8, needle: []const u8) usize {
    return std.mem.count(u8, haystack, needle);
}

// Fixtures

const BASH_SCHEMA =
    \\{"type":"object","properties":{"command":{"type":"string"}},"required":["command"],"additionalProperties":false}
;
const READ_SCHEMA =
    \\{"type":"object","properties":{"path":{"type":"string"}},"required":["path"],"additionalProperties":false}
;
const TOOLS = [_]types.ToolSchema{
    .{
        .name = "bash",
        .description = "Run a shell command.",
        .schema = BASH_SCHEMA,
        .strict = true,
    },
    .{ .name = "read", .description = "Read a file.", .schema = READ_SCHEMA, .strict = true },
};
const SYSTEM: types.System = .{
    .head = "You are ymir, a coding agent.\n",
    .tail = "Working directory: /work\n",
};
/// A Responses reasoning item; other wires carry it as an opaque signature.
const REASONING_ITEM =
    \\{"type":"reasoning","id":"rs_1","encrypted_content":"gAAAAB-x","summary":[]}
;
const PNG = "iVBORw0KGgo=";

fn tool_call(id: []const u8, name: []const u8, args: []const u8) Block {
    return .{ .tool_call = .{ .id = id, .name = name, .args_json = args } };
}

fn text_result(id: []const u8, comptime text: []const u8) Block {
    return .{ .tool_result = .{ .call_id = id, .parts = &.{.{ .text = text }} } };
}

const LOOP = [_]Message{
    .{ .role = .user, .blocks = &.{.{ .text = "List the files, then read a.txt." }} },
    .{ .role = .assistant, .blocks = &.{ .{ .text = "Listing." }, tool_call(
        "call_1",
        "bash",
        "{\"command\":\"ls\"}",
    ) } },
    .{ .role = .user, .blocks = &.{text_result("call_1", "a.txt\nb.txt")} },
    .{ .role = .assistant, .blocks = &.{tool_call("call_2", "read", "{\"path\":\"a.txt\"}")} },
    .{ .role = .user, .blocks = &.{text_result("call_2", "hello \"world\"")} },
};

const THINKING = [_]Message{
    .{ .role = .user, .blocks = &.{.{ .text = "What is in this folder?" }} },
    .{ .role = .assistant, .blocks = &.{
        .{ .thinking = .{ .text = "I list the folder first.", .signature = REASONING_ITEM } },
        tool_call("call_1", "bash", "{\"command\":\"ls\"}"),
    } },
    .{ .role = .user, .blocks = &.{text_result("call_1", "a.txt")} },
};

const IMAGE = [_]Message{
    .{ .role = .user, .blocks = &.{.{ .text = "Look at shot.png." }} },
    .{ .role = .assistant, .blocks = &.{tool_call("call_1", "read", "{\"path\":\"shot.png\"}")} },
    .{ .role = .user, .blocks = &.{.{ .tool_result = .{ .call_id = "call_1", .parts = &.{
        .{ .text = "shot.png (1x1)" },
        .{ .image = .{ .media_type = "image/png", .data = PNG } },
    } } }} },
};

const FOLD = [_]Message{
    .{
        .role = .user,
        .blocks = &.{
            .{ .text = "Summary of the earlier work: the tests pass; the docs are open." },
        },
    },
    .{ .role = .assistant, .blocks = &.{.{ .text = "Understood. I continue with the docs." }} },
    .{ .role = .user, .blocks = &.{.{ .text = "Write the providers doc." }} },
};

const Fixture = struct {
    name: []const u8,
    messages: []const Message,
    cache_marks: []const u32 = &.{},
    cache_long: bool = false,
};

const FIXTURES = [_]Fixture{
    .{ .name = "plain", .messages = LOOP[0..1] },
    .{ .name = "tool_loop", .messages = &LOOP, .cache_marks = &.{2} },
    .{ .name = "thinking_signature", .messages = &THINKING },
    .{ .name = "image_in_tool_result", .messages = &IMAGE },
    .{ .name = "long_session_1h", .messages = &LOOP, .cache_marks = &.{2}, .cache_long = true },
    .{ .name = "after_fold", .messages = &FOLD, .cache_marks = &.{1} },
};

fn model_of(id: []const u8) []const u8 {
    const models = [_][2][]const u8{
        .{ "anthropic", "claude-opus-4-7" },
        .{ "claude-subscription", "claude-opus-4-7" },
        .{ "openai-chatgpt", "gpt-5.1-codex" },
        .{ "openai", "gpt-4.1" },
        .{ "openrouter", "anthropic/claude-sonnet-4.5" },
        .{ "google", "gemini-2.5-pro" },
        .{ "deepseek", "deepseek-chat" },
        .{ "mistral", "mistral-large-latest" },
        .{ "groq", "llama-3.3-70b-versatile" },
        .{ "cerebras", "gpt-oss-120b" },
        .{ "fireworks", "accounts/fireworks/models/kimi-k2" },
        .{ "together", "Qwen/Qwen3-Coder-480B" },
        .{ "xai", "grok-4" },
        .{ "nvidia", "nvidia/nemotron-super" },
        .{ "vercel-ai-gateway", "openai/gpt-5" },
        .{ "moonshotai", "kimi-k2-turbo" },
        .{ "zai", "glm-5.3" },
        .{ "zai-api", "glm-5.3" },
    };
    for (models) |pair| {
        if (std.mem.eql(u8, pair[0], id)) return pair[1];
    }
    return "model-x";
}

fn request_of(entry: *const Descriptor, fixture: Fixture) Request {
    return .{
        .model = model_of(entry.id),
        .system = SYSTEM,
        .messages = fixture.messages,
        .tools = &TOOLS,
        .cache_marks = fixture.cache_marks,
        .cache_long = fixture.cache_long,
        .cache_key = "session-1",
    };
}

fn body_of(gpa: std.mem.Allocator, request: Request, entry: *const Descriptor) ![]u8 {
    return adapter.body_alloc(gpa, &request, entry);
}

// 1. Request bodies

test "providers golden 1: request bodies are byte-equal for every provider and fixture" {
    const gpa = testing.allocator;
    var all_match = true;
    inline for (descriptor.BUILT_IN) |entry| {
        const expected = @embedFile("testdata/bodies/" ++ entry.id ++ ".txt");
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        for (FIXTURES) |fixture| {
            const body = try body_of(gpa, request_of(&entry, fixture), &entry);
            defer gpa.free(body);
            try out.writer.print("== {s}\n{s}\n", .{ fixture.name, body });
            // Every body is valid JSON.
            var doc = try Document.parse(gpa, body);
            doc.deinit(gpa);
        }
        if (!try golden_matches("bodies_" ++ entry.id ++ ".txt", expected, out.written()))
            all_match = false;
    }
    try testing.expect(all_match);
}

test "providers golden 1: the same request gives the same bytes" {
    const gpa = testing.allocator;
    for (&descriptor.BUILT_IN) |*entry| {
        for (FIXTURES) |fixture| {
            const first = try body_of(gpa, request_of(entry, fixture), entry);
            defer gpa.free(first);
            const second = try body_of(gpa, request_of(entry, fixture), entry);
            defer gpa.free(second);
            try testing.expectEqualStrings(first, second);
        }
    }
}

test "providers golden: skill provenance does not change wire bytes" {
    const gpa = testing.allocator;
    const plain: Block = .{ .text = "Use the demo skill." };
    const tagged: Block = .{ .skill_text = .{
        .text = plain.text,
        .provenance = .{ .name = "not on wire", .action = .again },
    } };
    const image: Block = .{ .image = .{ .media_type = "image/png", .data = PNG } };
    const plain_blocks = [_]Block{ plain, image };
    const tagged_blocks = [_]Block{ tagged, image };
    for (&descriptor.BUILT_IN) |*entry| {
        for (1..plain_blocks.len + 1) |count| {
            const expected = try body_of(gpa, .{
                .model = model_of(entry.id),
                .messages = &.{.{ .role = .user, .blocks = plain_blocks[0..count] }},
            }, entry);
            defer gpa.free(expected);
            const actual = try body_of(gpa, .{
                .model = model_of(entry.id),
                .messages = &.{.{ .role = .user, .blocks = tagged_blocks[0..count] }},
            }, entry);
            defer gpa.free(actual);
            try testing.expectEqualStrings(expected, actual);
        }
    }
}

// 2. Prefix stability

const TURNS_MAX = 8;

const Loop = struct {
    ids: [TURNS_MAX][16]u8 = undefined,
    texts: [TURNS_MAX][32]u8 = undefined,
    parts: [TURNS_MAX][1]types.ResultPart = undefined,
    blocks: [2 * TURNS_MAX + 1][1]Block = undefined,
    messages: [2 * TURNS_MAX + 1]Message = undefined,

    fn fill(loop: *Loop) !void {
        loop.blocks[0][0] = .{ .text = "Run the checks until they pass." };
        loop.messages[0] = .{ .role = .user, .blocks = &loop.blocks[0] };
        for (0..TURNS_MAX) |turn| {
            const id = try std.mem.print(&loop.ids[turn], "call_{d}", .{turn});
            const text = try std.mem.print(&loop.texts[turn], "result of turn {d}", .{turn});
            loop.parts[turn][0] = .{ .text = text };
            loop.blocks[1 + 2 * turn][0] = tool_call(
                id,
                "bash",
                "{\"command\":\"zig build check\"}",
            );
            loop.blocks[2 + 2 * turn][0] = .{
                .tool_result = .{ .call_id = id, .parts = &loop.parts[turn] },
            };
            loop.messages[1 + 2 * turn] = .{
                .role = .assistant,
                .blocks = &loop.blocks[1 + 2 * turn],
            };
            loop.messages[2 + 2 * turn] = .{ .role = .user, .blocks = &loop.blocks[2 + 2 * turn] };
        }
    }

    /// The request after `turns` tool turns. The mark goes on the last message of the turn
    /// before, where the last request's final breakpoint was.
    fn request(loop: *const Loop, entry: *const Descriptor, turns: usize, mark: *[1]u32) Request {
        var out = request_of(
            entry,
            .{ .name = "loop", .messages = loop.messages[0 .. 1 + 2 * turns] },
        );
        if (turns > 1) {
            mark[0] = @intCast(2 * (turns - 1));
            out.cache_marks = mark;
        }
        return out;
    }
};

/// The body without its `cache_control` members (frees `body`). A breakpoint marks where a
/// prefix ends; it is not part of the cached prefix, and with at most four breakpoints the
/// older ones move to newer messages.
fn without_marks(gpa: std.mem.Allocator, body: []u8) ![]u8 {
    defer gpa.free(body);
    const long = try std.mem.replaceOwned(
        u8,
        gpa,
        body,
        ",\"cache_control\":{\"type\":\"ephemeral\",\"ttl\":\"1h\"}",
        "",
    );
    defer gpa.free(long);
    assert(long.len <= body.len);
    return std.mem.replaceOwned(u8, gpa, long, ",\"cache_control\":{\"type\":\"ephemeral\"}", "");
}

test "providers golden 2: body N+1 starts with body N up to its last cache mark" {
    const gpa = testing.allocator;
    var loop: Loop = .{};
    try loop.fill();
    for (&descriptor.BUILT_IN) |*entry| {
        for (1..TURNS_MAX) |turns| {
            var mark_now: [1]u32 = undefined;
            var mark_next: [1]u32 = undefined;
            const now = try without_marks(
                gpa,
                try body_of(gpa, loop.request(entry, turns, &mark_now), entry),
            );
            defer gpa.free(now);
            const next = try without_marks(
                gpa,
                try body_of(gpa, loop.request(entry, turns + 1, &mark_next), entry),
            );
            defer gpa.free(next);
            // The last breakpoint of body N sits on its last part, the last result.
            const text = loop.texts[turns - 1][0 .. "result of turn ".len + 1];
            const stable_end = std.mem.findLast(u8, now, text).? + text.len;
            const common = std.mem.findDiff(u8, now, next) orelse now.len;
            if (common < stable_end) {
                std.debug.print(
                    "{s}: turn {d} breaks the prefix at byte {d} of {d}\n",
                    .{ entry.id, turns, common, stable_end },
                );
                return error.PrefixBreak;
            }
        }
    }
}

// 3. Stream replays

const Stream =
    struct { name: []const u8, wire: descriptor.Wire, bytes: []const u8, events: []const u8 };

fn recorded(comptime name: []const u8, wire: descriptor.Wire) Stream {
    return .{
        .name = name,
        .wire = wire,
        .bytes = @embedFile("testdata/" ++ name ++ ".sse"),
        .events = @embedFile("testdata/events/" ++ name ++ ".txt"),
    };
}

const STREAMS = [_]Stream{
    recorded("anthropic_read", .anthropic),
    recorded("anthropic_thinking_write", .anthropic),
    recorded("anthropic_text", .anthropic),
    recorded("chat_text", .chat),
    recorded("chat_tool", .chat),
    recorded("glm_reasoning", .chat),
    recorded("responses_tool", .responses),
    recorded("responses_text", .responses),
};

fn drain(parser: *adapter.Parser, out: *std.Io.Writer) !void {
    while (try parser.next()) |events| {
        for (events) |event| try out.print("{f}\n", .{event});
    }
}

/// The events of a stream as text lines; the bytes go in two pieces split at `split`.
fn replay(gpa: std.mem.Allocator, wire: descriptor.Wire, bytes: []const u8, split: usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var parser: adapter.Parser = .init(gpa, wire);
    defer parser.deinit();
    assert(split <= bytes.len);
    try parser.push(bytes[0..split]);
    try drain(&parser, &out.writer);
    try parser.push(bytes[split..]);
    try drain(&parser, &out.writer);
    parser.end_input();
    try drain(&parser, &out.writer);
    for (try parser.finish()) |event| try out.writer.print("{f}\n", .{event});
    return out.toOwnedSlice();
}

fn events_of(gpa: std.mem.Allocator, wire: descriptor.Wire, bytes: []const u8) ![]u8 {
    return replay(gpa, wire, bytes, bytes.len);
}

test "providers golden 3: recorded streams give the stored events" {
    const gpa = testing.allocator;
    var all_match = true;
    for (STREAMS) |entry| {
        const events = try events_of(gpa, entry.wire, entry.bytes);
        defer gpa.free(events);
        var name_buffer: [64]u8 = undefined;
        const name = try std.mem.print(&name_buffer, "events_{s}.txt", .{entry.name});
        if (!try golden_matches(name, entry.events, events)) all_match = false;
    }
    try testing.expect(all_match);
}

const CompactStream = struct { wire: descriptor.Wire, bytes: []const u8 };

/// Compact fixtures covering every wire with multibyte UTF-8, JSON escapes, and SSE `\n\n` breaks
/// so 1-byte chunking exercises every byte boundary in both LF and CRLF forms.
const COMPACT_STREAMS = [_]CompactStream{
    .{
        .wire = .anthropic,
        .bytes = "event: message_start\n" ++
            "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m1\"," ++
            "\"model\":\"claude-haiku-5-5\",\"role\":\"assistant\",\"content\":[]," ++
            "\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
            "event: content_block_start\n" ++
            "data: {\"type\":\"content_block_start\",\"index\":0," ++
            "\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
            "event: content_block_delta\n" ++
            "data: {\"type\":\"content_block_delta\",\"index\":0," ++
            "\"delta\":{\"type\":\"text_delta\",\"text\":\"é日🙂\\\"\\\\\\n\"}}\n\n" ++
            "event: content_block_stop\n" ++
            "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
            "event: message_delta\n" ++
            "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}," ++
            "\"usage\":{\"output_tokens\":2}}\n\n" ++
            "event: message_stop\n" ++
            "data: {\"type\":\"message_stop\"}\n\n",
    },
    .{
        .wire = .chat,
        .bytes = "data: {\"id\":\"c1\",\"choices\":[{\"index\":0," ++
            "\"delta\":{\"role\":\"assistant\",\"content\":\"é日🙂\\\"\\\\\\n\"}," ++
            "\"finish_reason\":null}]}\n\n" ++
            "data: {\"id\":\"c1\",\"choices\":[{\"index\":0,\"delta\":{}," ++
            "\"finish_reason\":\"stop\"}]}\n\n" ++
            "data: [DONE]\n\n",
    },
    .{
        .wire = .responses,
        .bytes = "event: response.created\n" ++
            "data: {\"type\":\"response.created\",\"response\":{\"id\":\"r1\"," ++
            "\"status\":\"in_progress\",\"output\":[]}}\n\n" ++
            "event: response.output_text.delta\n" ++
            "data: {\"type\":\"response.output_text.delta\",\"item_id\":\"m1\"," ++
            "\"output_index\":0,\"content_index\":0,\"delta\":\"é日🙂\\\"\\\\\\n\"}\n\n" ++
            "event: response.completed\n" ++
            "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r1\"," ++
            "\"status\":\"completed\",\"output\":[]}}\n\n",
    },
};

const ReplayError = adapter.Parser.Error || std.Io.Writer.Error || std.mem.Allocator.Error;

/// Feeds a stream one byte at a time so every UTF-8, escape, line, and SSE boundary splits.
fn replay_by_byte(
    gpa: std.mem.Allocator,
    wire: descriptor.Wire,
    bytes: []const u8,
) ReplayError![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var parser: adapter.Parser = .init(gpa, wire);
    defer parser.deinit();
    for (0..bytes.len) |i| {
        try parser.push(bytes[i .. i + 1]);
        try drain(&parser, &out.writer);
    }
    parser.end_input();
    try drain(&parser, &out.writer);
    for (try parser.finish()) |event| try out.writer.print("{f}\n", .{event});
    return out.toOwnedSlice();
}

const BoundarySet = struct {
    items: [48]usize = undefined,
    len: usize = 0,

    fn add(set: *BoundarySet, split: usize, total: usize) void {
        if (split == 0 or split >= total) return;
        for (set.items[0..set.len]) |existing| {
            if (existing == split) return;
        }
        if (set.len < set.items.len) {
            set.items[set.len] = split;
            set.len += 1;
        }
    }

    fn slice(set: *const BoundarySet) []const usize {
        return set.items[0..set.len];
    }
};

/// Picks the critical structural boundaries of a stream: ends, midpoint, SSE `\n\n` breaks,
/// line ends, JSON delimiters, JSON escapes, and multibyte UTF-8 sequences (first and last each).
fn critical_splits(bytes: []const u8) BoundarySet {
    var splits: BoundarySet = .{};
    const n = bytes.len;
    splits.add(1, n);
    splits.add(n / 2, n);
    splits.add(n -| 1, n);
    if (std.mem.find(u8, bytes, "\n\n")) |idx| {
        splits.add(idx + 1, n);
        splits.add(idx + 2, n);
    }
    if (std.mem.findLast(u8, bytes, "\n\n")) |idx| {
        splits.add(idx + 1, n);
        splits.add(idx + 2, n);
    }
    for ([_]u8{ '\n', '{', '}', '"', '\\' }) |ch| {
        if (std.mem.findScalar(u8, bytes, ch)) |idx| {
            splits.add(idx, n);
            splits.add(idx + 1, n);
        }
        if (std.mem.findScalarLast(u8, bytes, ch)) |idx| {
            splits.add(idx, n);
            splits.add(idx + 1, n);
        }
    }
    var first_utf8: ?usize = null;
    var last_utf8: ?usize = null;
    for (bytes, 0..) |b, idx| {
        if (b >= 0xC0) {
            if (first_utf8 == null) first_utf8 = idx;
            last_utf8 = idx;
        }
    }
    if (first_utf8) |idx| {
        splits.add(idx, n);
        splits.add(idx + 1, n);
    }
    if (last_utf8) |idx| {
        splits.add(idx, n);
        splits.add(idx + 1, n);
    }
    return splits;
}

/// Picks CRLF split points: between `\r` and `\n` on line ends and inside `\r\n\r\n` SSE breaks.
fn crlf_splits(crlf: []const u8) BoundarySet {
    var splits: BoundarySet = .{};
    const n = crlf.len;
    if (std.mem.find(u8, crlf, "\r\n")) |idx| splits.add(idx + 1, n);
    if (std.mem.findLast(u8, crlf, "\r\n")) |idx| splits.add(idx + 1, n);
    if (std.mem.find(u8, crlf, "\r\n\r\n")) |idx| {
        splits.add(idx + 1, n);
        splits.add(idx + 2, n);
        splits.add(idx + 3, n);
    }
    if (std.mem.findLast(u8, crlf, "\r\n\r\n")) |idx| {
        splits.add(idx + 1, n);
        splits.add(idx + 2, n);
        splits.add(idx + 3, n);
    }
    return splits;
}

test "providers golden 3: a split at each boundary offset and CRLF lines give the same events" {
    const gpa = testing.allocator;
    for (STREAMS) |entry| {
        const whole = try events_of(gpa, entry.wire, entry.bytes);
        defer gpa.free(whole);
        const splits = critical_splits(entry.bytes);
        for (splits.slice()) |split| {
            const events = try replay(gpa, entry.wire, entry.bytes, split);
            defer gpa.free(events);
            try testing.expectEqualStrings(whole, events);
        }
        const crlf = try std.mem.replaceOwned(u8, gpa, entry.bytes, "\n", "\r\n");
        defer gpa.free(crlf);
        const events = try events_of(gpa, entry.wire, crlf);
        defer gpa.free(events);
        try testing.expectEqualStrings(whole, events);
        const crlf_points = crlf_splits(crlf);
        for (crlf_points.slice()) |split| {
            const split_events = try replay(gpa, entry.wire, crlf, split);
            defer gpa.free(split_events);
            try testing.expectEqualStrings(whole, split_events);
        }
    }
    for (COMPACT_STREAMS) |compact| {
        const whole = try events_of(gpa, compact.wire, compact.bytes);
        defer gpa.free(whole);
        const by_byte = try replay_by_byte(gpa, compact.wire, compact.bytes);
        defer gpa.free(by_byte);
        try testing.expectEqualStrings(whole, by_byte);
        const crlf = try std.mem.replaceOwned(u8, gpa, compact.bytes, "\n", "\r\n");
        defer gpa.free(crlf);
        const crlf_by_byte = try replay_by_byte(gpa, compact.wire, crlf);
        defer gpa.free(crlf_by_byte);
        try testing.expectEqualStrings(whole, crlf_by_byte);
    }
}

// 4. Usage mapping

fn expect_events(wire: descriptor.Wire, bytes: []const u8, needle: []const u8) !void {
    const events = try events_of(testing.allocator, wire, bytes);
    defer testing.allocator.free(events);
    if (!contains(events, needle)) {
        std.debug.print("expected {s}\nin:\n{s}\n", .{ needle, events });
        return error.TestExpectedEvent;
    }
}

test "providers golden 4: Anthropic usage: message_start plus message_delta" {
    try expect_events(.anthropic,
        \\data: {"type":"message_start","message":{"usage":{"input_tokens":12,"cache_read_input_tokens":3000,"cache_creation_input_tokens":500,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":500},"output_tokens":1}}}
        \\
        \\data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":42}}
        \\
        \\
    , "usage input=12 output=42 cache_read=3000 cache_write=500 cache_write_1h=500\nstop " ++
        "end_turn\n");
}

const CHUNK_HEAD =
    "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ok\"},\"finish_reason\":\"stop\"}" ++
    "]}\n\n";

test "providers golden 4: OpenAI chat usage: prompt_tokens_details.cached_tokens" {
    try expect_events(.chat, CHUNK_HEAD ++
        \\data: {"choices":[],"usage":{"prompt_tokens":2000,"completion_tokens":30,"prompt_tokens_details":{"cached_tokens":1536}}}
        \\
        \\data: [DONE]
        \\
        \\
    , "usage input=464 output=30 cache_read=1536 cache_write=0 cache_write_1h=0\nstop end_turn\n");
}

test "providers golden 4: DeepSeek usage: prompt_cache_hit_tokens" {
    try expect_events(.chat, CHUNK_HEAD ++
        \\data: {"choices":[],"usage":{"prompt_tokens":1000,"completion_tokens":5,"prompt_cache_hit_tokens":900,"prompt_cache_miss_tokens":100}}
        \\
        \\data: [DONE]
        \\
        \\
    , "usage input=100 output=5 cache_read=900 ");
}

test "providers golden 4: Moonshot usage: cached_tokens" {
    try expect_events(.chat, CHUNK_HEAD ++
        \\data: {"choices":[],"usage":{"prompt_tokens":1000,"completion_tokens":5,"cached_tokens":600}}
        \\
        \\data: [DONE]
        \\
        \\
    , "usage input=400 output=5 cache_read=600 ");
}

test "providers golden 4: Responses usage: completed and incomplete" {
    try expect_events(.responses,
        \\data: {"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":5000,"input_tokens_details":{"cached_tokens":4096},"output_tokens":80}}}
        \\
        \\
    , "usage input=904 output=80 cache_read=4096 cache_write=0 cache_write_1h=0\nstop end_turn\n");
    try expect_events(.responses,
        \\data: {"type":"response.incomplete","response":{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"usage":{"input_tokens":300,"input_tokens_details":{"cached_tokens":256},"output_tokens":16}}}
        \\
        \\
    , "usage input=44 output=16 cache_read=256 cache_write=0 cache_write_1h=0\nstop length\n");
}

test "providers golden 4: input is uncached in every recorded stream" {
    // Each recorded usage line has input + cache_read equal to the provider's prompt count.
    const cases = [_]struct { name: []const u8, line: []const u8 }{
        .{ .name = "chat_tool", .line = "usage input=464 output=30 cache_read=1536 " },
        .{ .name = "glm_reasoning", .line = "usage input=65 output=40 cache_read=768 " },
        .{ .name = "responses_tool", .line = "usage input=904 output=80 cache_read=4096 " },
    };
    for (cases) |case| {
        for (STREAMS) |entry| {
            if (!std.mem.eql(u8, entry.name, case.name)) continue;
            try expect_events(entry.wire, entry.bytes, case.line);
        }
    }
}

// 5. Error mapping

test "providers golden 5: HTTP failures keep the provider's text, status and class" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body =
        \\{"type":"error","error":{"type":"rate_limit_error","message":"slow down"}}
    ;
    const limited = try adapter.failure_of(arena, 429, body, .{ .wait_ms = 3000 }, 0);
    try testing.expectEqual(types.FailClass.transient, limited.class);
    try testing.expectEqualStrings("HTTP 429: slow down", limited.message);
    try testing.expectEqual(@as(u16, 429), limited.status);
    try testing.expectEqual(@as(u32, 3000), limited.wait_ms);
    try testing.expectEqual(@as(i64, 0), limited.reset_ms);
    const statuses = [_]struct { status: u16, class: types.FailClass }{
        .{ .status = 529, .class = .transient },
        .{ .status = 500, .class = .transient },
        .{ .status = 400, .class = .permanent },
        // A 401 is a refused login or key on every auth; only a login renews it.
        .{ .status = 401, .class = .auth },
    };
    for (statuses) |case| {
        const failure = try adapter.failure_of(arena, case.status, "{}", .{}, 0);
        try testing.expectEqual(case.class, failure.class);
    }
    const quota = try adapter.failure_of(
        arena,
        429,
        "{\"error\":{\"type\":\"usage_limit_reached\",\"resets_in_seconds\":60}}",
        .{},
        1_000,
    );
    try testing.expectEqual(types.FailClass.quota, quota.class);
    try testing.expectEqual(@as(i64, 61_000), quota.reset_ms);
    const plain = try adapter.failure_of(arena, 502, "<html>Bad gateway</html>", .{}, 0);
    try testing.expectEqualStrings("HTTP 502: <html>Bad gateway</html>", plain.message);
}

test "providers golden 5: error events on every wire" {
    try expect_events(.anthropic,
        \\event: error
        \\data: {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}
        \\
        \\
    , "error transient \"overloaded_error: Overloaded\"\n");
    try expect_events(.anthropic,
        \\data: {"type":"error","error":{"type":"invalid_request_error","message":"bad"}}
        \\
        \\
    , "error permanent \"invalid_request_error: bad\"\n");
    try expect_events(.anthropic,
        \\data: {"type":"message_delta","delta":{"stop_reason":"refusal"}}
        \\
        \\
    , "error permanent \"refusal: the model refused to complete the request\"\n");
    try expect_events(.chat,
        \\data: {"error":{"message":"Rate limit reached","type":"requests","code":429}}
        \\
        \\
    , "error transient \"Rate limit reached\"\n");
    try expect_events(.chat,
        \\data: {"error":{"message":"Invalid model","type":"invalid_request_error"}}
        \\
        \\
    , "error permanent \"Invalid model\"\n");
    try expect_events(.responses,
        \\data: {"type":"response.failed","response":{"status":"failed","error":{"code":"server_error","message":"try again"}}}
        \\
        \\
    , "error transient \"try again\"\n");
    try expect_events(.responses,
        \\data: {"type":"error","error":{"code":"invalid_prompt","message":"bad input"}}
        \\
        \\
    , "error permanent \"bad input\"\n");
}

test "providers golden 5: a stream without a terminal event is fatal on every wire" {
    const missing = "error permanent \"the stream ended without a terminal event\"\n";
    try expect_events(.anthropic,
        \\data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hel"}}
        \\
        \\
    , "text_delta \"Hel\"\n" ++ missing);
    try expect_events(
        .chat,
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Hel\"}}]}\n\n",
        "text_delta \"Hel\"\n" ++ missing,
    );
    try expect_events(.responses,
        \\data: {"type":"response.output_text.delta","delta":"Hel"}
        \\
        \\
    , "text_delta \"Hel\"\n" ++ missing);
}

test "providers golden 5: a cancel ends with one stop and nothing after it" {
    var parser: adapter.Parser = .init(testing.allocator, .anthropic);
    defer parser.deinit();
    try parser.push("data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"t" ++
        "ext_delta\",\"text\":\"a\"}}\n\n");
    try testing.expect((try parser.next()) != null);
    const events = try parser.cancel();
    try testing.expectEqual(@as(usize, 1), events.len);
    try testing.expectEqual(types.StopReason.cancelled, events[0].stop);
}

// 6. Quirks and flags

fn fixture_body(
    gpa: std.mem.Allocator,
    entry: *const Descriptor,
    fixture_index: usize,
    model: []const u8,
) ![]u8 {
    var request = request_of(entry, FIXTURES[fixture_index]);
    request.model = model;
    return body_of(gpa, request, entry);
}

const THINKING_FIXTURE = 2;
const IMAGE_FIXTURE = 3;

test "providers golden 6: glm: thinking with clear_thinking false, tool_stream, reasoning_content" {
    const gpa = testing.allocator;
    const entry = descriptor.find("zai").?;
    var request = request_of(entry, FIXTURES[THINKING_FIXTURE]);
    request.effort = .high;
    const body = try body_of(gpa, request, entry);
    defer gpa.free(body);
    try testing.expect(
        contains(body, "\"thinking\":{\"type\":\"enabled\",\"clear_thinking\":false}"),
    );
    try testing.expect(contains(body, "\"tool_stream\":true"));
    try testing.expect(contains(body, "\"reasoning_content\":\"I list the folder first.\""));
    try testing.expect(contains(body, "\"max_tokens\":65536"));
    try testing.expect(!contains(body, "reasoning_effort"));
    // Other chat providers take no thinking back.
    const groq = try fixture_body(gpa, descriptor.find("groq").?, THINKING_FIXTURE, "m");
    defer gpa.free(groq);
    try testing.expect(!contains(groq, "reasoning_content"));
}

/// An Anthropic thinking signature: opaque base64.
const ANTHROPIC_SIGNATURE = "EqQBCkYIBxgCKkDsig";

/// A history whose model changed from an OpenAI Responses model to Claude.
const MIXED_THINKING = [_]Message{
    .{ .role = .user, .blocks = &.{.{ .text = "Read a.txt, then b.txt." }} },
    .{ .role = .assistant, .blocks = &.{
        .{ .thinking = .{ .text = "OpenAI thought.", .signature = REASONING_ITEM } },
        tool_call("call_1", "read", "{\"path\":\"a.txt\"}"),
    } },
    .{ .role = .user, .blocks = &.{text_result("call_1", "a")} },
    .{ .role = .assistant, .blocks = &.{
        .{ .thinking = .{ .text = "Claude thought.", .signature = ANTHROPIC_SIGNATURE } },
        tool_call("call_2", "read", "{\"path\":\"b.txt\"}"),
    } },
    .{ .role = .user, .blocks = &.{text_result("call_2", "b")} },
};

test "providers golden 6: thinking goes back only to the wire that signed it" {
    const gpa = testing.allocator;
    const fixture: Fixture = .{ .name = "mixed_thinking", .messages = &MIXED_THINKING };
    for (&descriptor.BUILT_IN) |*entry| {
        const body = try body_of(gpa, request_of(entry, fixture), entry);
        defer gpa.free(body);
        // A foreign signature is refused by the provider: no body carries both.
        try testing.expect(!(contains(body, "gAAAAB-x") and contains(body, ANTHROPIC_SIGNATURE)));
        // The text and the tool calls and results stay.
        try testing.expect(contains(body, "Read a.txt, then b.txt."));
        try testing.expect(contains(body, "call_1"));
        try testing.expect(contains(body, "call_2"));
    }
    const anthropic_api = descriptor.find("anthropic") orelse return error.MissingProvider;
    for ([_]*const Descriptor{ anthropic_api, &descriptor.test_claude_subscription }) |entry| {
        const body = try body_of(gpa, request_of(entry, fixture), entry);
        defer gpa.free(body);
        try testing.expect(contains(
            body,
            "{\"type\":\"thinking\",\"thinking\":\"Claude thought.\"," ++
                "\"signature\":\"" ++ ANTHROPIC_SIGNATURE ++ "\"}",
        ));
        try testing.expect(!contains(body, "gAAAAB-x"));
        try testing.expect(!contains(body, "OpenAI thought."));
    }
    const chatgpt = &descriptor.test_chatgpt_direct;
    const body = try body_of(gpa, request_of(chatgpt, fixture), chatgpt);
    defer gpa.free(body);
    try testing.expect(contains(body, REASONING_ITEM));
    try testing.expect(!contains(body, ANTHROPIC_SIGNATURE));
    try testing.expect(!contains(body, "Claude thought."));
}

test "providers golden 6: cross-provider thinking drops foreign producer and keeps own" {
    const gpa = testing.allocator;
    const redacted = "opaque-redacted-block";
    const gemini_sig = "CiQBCmVtaW5pVGhvdWdodFNpZw==";
    const anthropic_api = descriptor.find("anthropic") orelse return error.MissingProvider;
    const openai_api = descriptor.find("openai") orelse return error.MissingProvider;
    const zai = descriptor.find("zai") orelse return error.MissingProvider;
    const zai_api = descriptor.find("zai-api") orelse return error.MissingProvider;
    const claude_sub = &descriptor.test_claude_subscription;
    const chatgpt = &descriptor.test_chatgpt_direct;

    const anth_messages = [_]Message{
        .{ .role = .user, .blocks = &.{.{ .text = "Read a.txt." }} },
        .{
            .role = .assistant,
            .producer = types.Producer.from_model("anthropic/claude-opus-4-7"),
            .blocks = &.{
                .{ .thinking = .{ .text = "Claude thought.", .signature = ANTHROPIC_SIGNATURE } },
                .{ .redacted_thinking = redacted },
                tool_call("call_1", "read", "{\"path\":\"a.txt\"}"),
            },
        },
        .{ .role = .user, .blocks = &.{text_result("call_1", "a")} },
    };

    // Same provider + same model family keeps Anthropic thinking and redacted_thinking verbatim.
    const anth_same = try body_of(
        gpa,
        .{ .model = "claude-opus-4-7", .messages = &anth_messages },
        anthropic_api,
    );
    defer gpa.free(anth_same);
    try testing.expect(contains(
        anth_same,
        "{\"type\":\"thinking\",\"thinking\":\"Claude thought.\"," ++
            "\"signature\":\"" ++ ANTHROPIC_SIGNATURE ++ "\"}",
    ));
    try testing.expect(contains(
        anth_same,
        "{\"type\":\"redacted_thinking\",\"data\":\"" ++ redacted ++ "\"}",
    ));

    // Anthropic -> OpenAI Responses, OpenAI Chat, GLM, Claude Subscription, and Claude Sonnet.
    const anth_to_chatgpt = try body_of(
        gpa,
        .{ .model = "gpt-6.2-sol", .messages = &anth_messages },
        chatgpt,
    );
    defer gpa.free(anth_to_chatgpt);
    try testing.expect(!contains(anth_to_chatgpt, ANTHROPIC_SIGNATURE));
    try testing.expect(!contains(anth_to_chatgpt, "Claude thought."));
    try testing.expect(!contains(anth_to_chatgpt, redacted));
    try testing.expect(contains(anth_to_chatgpt, "call_1"));

    const anth_to_chat = try body_of(
        gpa,
        .{ .model = "gpt-4.1", .messages = &anth_messages },
        openai_api,
    );
    defer gpa.free(anth_to_chat);
    try testing.expect(!contains(anth_to_chat, ANTHROPIC_SIGNATURE));
    try testing.expect(!contains(anth_to_chat, "Claude thought."));
    try testing.expect(contains(anth_to_chat, "call_1"));

    const anth_to_glm = try body_of(
        gpa,
        .{ .model = "glm-5.3", .messages = &anth_messages },
        zai,
    );
    defer gpa.free(anth_to_glm);
    try testing.expect(!contains(anth_to_glm, "reasoning_content"));
    try testing.expect(!contains(anth_to_glm, "Claude thought."));
    try testing.expect(contains(anth_to_glm, "call_1"));

    const anth_to_sub = try body_of(
        gpa,
        .{ .model = "claude-opus-4-7", .messages = &anth_messages },
        claude_sub,
    );
    defer gpa.free(anth_to_sub);
    try testing.expect(!contains(anth_to_sub, ANTHROPIC_SIGNATURE));
    try testing.expect(!contains(anth_to_sub, redacted));
    try testing.expect(contains(anth_to_sub, "call_1"));

    const anth_to_sonnet = try body_of(
        gpa,
        .{ .model = "claude-sonnet-4-6", .messages = &anth_messages },
        anthropic_api,
    );
    defer gpa.free(anth_to_sonnet);
    try testing.expect(!contains(anth_to_sonnet, ANTHROPIC_SIGNATURE));
    try testing.expect(!contains(anth_to_sonnet, redacted));
    try testing.expect(contains(anth_to_sonnet, "call_1"));

    // Reverse: OpenAI Responses encrypted reasoning.
    const resp_messages = [_]Message{
        .{ .role = .user, .blocks = &.{.{ .text = "Read b.txt." }} },
        .{
            .role = .assistant,
            .producer = types.Producer.from_model("openai-chatgpt/gpt-6.2-sol"),
            .blocks = &.{
                .{ .thinking = .{ .text = "OpenAI thought.", .signature = REASONING_ITEM } },
                tool_call("call_2", "read", "{\"path\":\"b.txt\"}"),
            },
        },
        .{ .role = .user, .blocks = &.{text_result("call_2", "b")} },
    };

    // Same provider + same model family keeps encrypted reasoning byte for byte.
    const resp_same = try body_of(
        gpa,
        .{ .model = "gpt-6.2-sol", .messages = &resp_messages },
        chatgpt,
    );
    defer gpa.free(resp_same);
    try testing.expect(contains(resp_same, REASONING_ITEM));

    // Responses -> Anthropic, OpenAI API Responses, ChatGPT different family, and GLM.
    const resp_to_anth = try body_of(
        gpa,
        .{ .model = "claude-opus-4-7", .messages = &resp_messages },
        anthropic_api,
    );
    defer gpa.free(resp_to_anth);
    try testing.expect(!contains(resp_to_anth, "gAAAAB-x"));
    try testing.expect(!contains(resp_to_anth, "OpenAI thought."));
    try testing.expect(contains(resp_to_anth, "call_2"));

    var openai_responses = openai_api.*;
    openai_responses.wire = .responses;
    const resp_to_openai = try body_of(
        gpa,
        .{ .model = "gpt-6.2-sol", .messages = &resp_messages },
        &openai_responses,
    );
    defer gpa.free(resp_to_openai);
    try testing.expect(!contains(resp_to_openai, "gAAAAB-x"));
    try testing.expect(contains(resp_to_openai, "call_2"));

    const resp_to_astra = try body_of(
        gpa,
        .{ .model = "gpt-6.2-astra", .messages = &resp_messages },
        chatgpt,
    );
    defer gpa.free(resp_to_astra);
    try testing.expect(!contains(resp_to_astra, "gAAAAB-x"));
    try testing.expect(contains(resp_to_astra, "call_2"));

    const resp_to_glm = try body_of(
        gpa,
        .{ .model = "glm-5.3", .messages = &resp_messages },
        zai,
    );
    defer gpa.free(resp_to_glm);
    try testing.expect(!contains(resp_to_glm, "reasoning_content"));
    try testing.expect(contains(resp_to_glm, "call_2"));

    // GLM same provider keeps reasoning_content; other GLM provider drops it.
    const glm_messages = [_]Message{
        .{ .role = .user, .blocks = &.{.{ .text = "Check." }} },
        .{
            .role = .assistant,
            .producer = types.Producer.from_model("zai/glm-5.3"),
            .blocks = &.{
                .{ .thinking = .{ .text = "GLM thought." } },
                .{ .text = "GLM reply." },
            },
        },
    };
    const glm_same = try body_of(
        gpa,
        .{ .model = "glm-5.3", .messages = &glm_messages },
        zai,
    );
    defer gpa.free(glm_same);
    try testing.expect(contains(glm_same, "\"reasoning_content\":\"GLM thought.\""));
    const glm_other = try body_of(
        gpa,
        .{ .model = "glm-5.3", .messages = &glm_messages },
        zai_api,
    );
    defer gpa.free(glm_other);
    try testing.expect(!contains(glm_other, "reasoning_content"));

    // Foreign non-JSON signature (Google Gemini) is dropped on Anthropic.
    const gem_messages = [_]Message{
        .{ .role = .user, .blocks = &.{.{ .text = "Check." }} },
        .{
            .role = .assistant,
            .producer = types.Producer.from_model("google/gemini-3-pro"),
            .blocks = &.{
                .{ .thinking = .{ .text = "Gemini thought.", .signature = gemini_sig } },
                .{ .text = "Gemini reply." },
            },
        },
    };
    const gem_to_anth = try body_of(
        gpa,
        .{ .model = "claude-opus-4-7", .messages = &gem_messages },
        anthropic_api,
    );
    defer gpa.free(gem_to_anth);
    try testing.expect(!contains(gem_to_anth, gemini_sig));
    try testing.expect(!contains(gem_to_anth, "Gemini thought."));
    try testing.expect(contains(gem_to_anth, "Gemini reply."));
}

test "providers golden 6: completion_tokens_field" {
    const gpa = testing.allocator;
    const openai = try fixture_body(gpa, descriptor.find("openai").?, 0, "gpt-4.1");
    defer gpa.free(openai);
    try testing.expect(contains(openai, "\"max_completion_tokens\":8192"));
    const groq = try fixture_body(gpa, descriptor.find("groq").?, 0, "m");
    defer gpa.free(groq);
    try testing.expect(contains(groq, "\"max_tokens\":8192"));
}

fn headers_text(
    arena: std.mem.Allocator,
    entry: *const Descriptor,
    secret: []const u8,
) ![]const u8 {
    var buffer: [adapter.HEADERS_MAX]adapter.Header = undefined;
    const request = request_of(entry, FIXTURES[0]);
    const list = try adapter.headers(arena, &buffer, &request, entry, .{ .secret = secret });
    var out: std.Io.Writer.Allocating = .init(arena);
    for (list) |header| try out.writer.print("{s}: {s}\n", .{ header.name, header.value });
    return out.written();
}

test "providers golden 6: router_headers, session_header and codex_headers" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const router = try headers_text(a, descriptor.find("openrouter").?, "k");
    try testing.expect(contains(router, "HTTP-Referer: "));
    try testing.expect(contains(router, "X-Title: ymir\n"));
    try testing.expect(contains(router, "Authorization: Bearer k\n"));
    const openai = try headers_text(a, descriptor.find("openai").?, "k");
    try testing.expect(!contains(openai, "X-Title"));
    const claude = try headers_text(a, descriptor.find("anthropic").?, "k");
    try testing.expect(contains(claude, "x-api-key: k\nanthropic-version: 2023-06-01\n"));

    var session = descriptor.find("openai").?.*;
    session.quirks.session_header = true;
    try testing.expect(contains(try headers_text(a, &session, "k"), "session_id: session-1\n"));

    const payload = "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct_9\"}}";
    var encoded: [std.base64.url_safe_no_pad.Encoder.calcSize(payload.len)]u8 = undefined;
    _ = std.base64.url_safe_no_pad.Encoder.encode(&encoded, payload);
    const token = try a.print("e30.{s}.sig", .{encoded});
    var codex = descriptor.test_chatgpt_direct;
    codex.quirks.codex_headers = true;
    const codex_text = try headers_text(a, &codex, token);
    try testing.expect(contains(codex_text, "OpenAI-Beta: responses=experimental\n"));
    try testing.expect(contains(codex_text, "ChatGPT-Account-Id: acct_9\n"));
}

test "providers golden 6: no_max_output and no_cache_key" {
    const gpa = testing.allocator;
    var entry = descriptor.test_chatgpt_direct;
    entry.quirks.no_max_output = false;
    entry.quirks.no_cache_key = false;
    var request = request_of(&entry, FIXTURES[0]);
    request.max_output = 1000;
    const with = try body_of(gpa, request, &entry);
    defer gpa.free(with);
    try testing.expect(contains(with, "\"max_output_tokens\":1000"));
    try testing.expect(contains(with, "\"prompt_cache_key\":\"session-1\""));
    entry.quirks.no_max_output = true;
    entry.quirks.no_cache_key = true;
    const without = try body_of(gpa, request, &entry);
    defer gpa.free(without);
    try testing.expect(!contains(without, "max_output_tokens"));
    try testing.expect(!contains(without, "prompt_cache_key"));
}

test "providers golden 6: images: all, none and glm_vision" {
    const gpa = testing.allocator;
    var entry = descriptor.find("groq").?.*;
    entry.quirks.images = .all;
    const all = try fixture_body(gpa, &entry, IMAGE_FIXTURE, "m");
    defer gpa.free(all);
    try testing.expect(contains(all, "Image output of tool call call_1:"));
    try testing.expect(contains(all, "data:image/png;base64," ++ PNG));
    entry.quirks.images = .none;
    const none = try fixture_body(gpa, &entry, IMAGE_FIXTURE, "m");
    defer gpa.free(none);
    try testing.expect(contains(none, chat.IMAGE_OMITTED));
    try testing.expect(!contains(none, PNG));
    const glm = descriptor.find("zai").?;
    try testing.expectEqual(descriptor.Images.glm_vision, glm.quirks.images);
    try testing.expect(chat.takes_images(glm, "glm-5v-turbo"));
    try testing.expect(chat.takes_images(glm, "glm-4.5v"));
    try testing.expect(!chat.takes_images(glm, "glm-5.3"));
}

test "providers golden 6: strict tools on Anthropic, at most four" {
    const gpa = testing.allocator;
    const entry = descriptor.find("anthropic").?;
    const body = try fixture_body(gpa, entry, 0, "claude-opus-4-7");
    defer gpa.free(body);
    try testing.expectEqual(@as(usize, 2), count_of(body, "\"strict\":true"));
    try testing.expectEqual(@as(usize, 2), count_of(body, "\"eager_input_streaming\":true"));
    var many: [6]types.ToolSchema = undefined;
    for (&many) |*tool| tool.* = TOOLS[0];
    var request = request_of(entry, FIXTURES[0]);
    request.tools = &many;
    const six = try body_of(gpa, request, entry);
    defer gpa.free(six);
    try testing.expectEqual(
        @as(usize, anthropic.STRICT_TOOLS_MAX),
        count_of(six, "\"strict\":true"),
    );
    // Responses sends tools non-strict.
    const responses_body = try fixture_body(gpa, &descriptor.test_chatgpt_direct, 0, "gpt-5.1");
    defer gpa.free(responses_body);
    try testing.expect(!contains(responses_body, "\"strict\":true"));
}

fn anthropic_tools_body(
    gpa: std.mem.Allocator,
    model: []const u8,
    tools: []const types.ToolSchema,
    strict_tools: anthropic.StrictTools,
) ![]u8 {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const request: Request = .{ .model = model, .tools = tools };
    const target = types.Producer.from_parts("anthropic", request.model);
    try anthropic.build_body(
        &out.writer,
        scratch.allocator(),
        &request,
        .api,
        target,
        if (strict_tools == .refused) .initOne(.strict_tools) else .empty,
    );
    return out.toOwnedSlice();
}

// A tool whose schema is strict as it is goes strict (with additionalProperties false); one
// with an optional argument, a refused keyword or a nested object does not; nor any for a
// model without strict tools or after a refusal.
test "providers golden 6: a tool whose schema is strict as it is goes strict on Anthropic" {
    const gpa = testing.allocator;
    const code: types.ToolSchema = .{
        .name = "codemode",
        .description = "Run Lua",
        .schema = "{\"type\":\"object\",\"properties\":{\"code\":{\"type\":\"string\"," ++
            "\"description\":\"Lua\"}},\"required\":[\"code\"]}",
    };
    const read: types.ToolSchema = .{
        .name = "read",
        .description = "Read",
        .schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}," ++
            "\"limit\":{\"type\":\"integer\"}},\"required\":[\"path\"]}",
    };
    const ranged: types.ToolSchema = .{
        .name = "ranged",
        .description = "Ranged",
        .schema = "{\"type\":\"object\",\"properties\":{\"n\":{\"type\":\"integer\"," ++
            "\"minimum\":1}},\"required\":[\"n\"]}",
    };
    const nested: types.ToolSchema = .{
        .name = "nested",
        .description = "Nested",
        .schema = "{\"type\":\"object\",\"properties\":{\"o\":{\"type\":\"object\"," ++
            "\"properties\":{}}},\"required\":[\"o\"]}",
    };
    const paths: types.ToolSchema = .{
        .name = "check",
        .description = "Check",
        .schema = "{\"type\":\"object\",\"properties\":{\"paths\":{\"type\":\"array\"," ++
            "\"items\":{\"type\":\"string\"}}},\"required\":[\"paths\"]," ++
            "\"additionalProperties\":false}",
    };
    const tools = [_]types.ToolSchema{ code, read, ranged, nested, paths };
    const body = try anthropic_tools_body(gpa, "claude-opus-5-5", &tools, .offered);
    defer gpa.free(body);
    try testing.expect(contains(body, "{\"name\":\"codemode\",\"description\":\"Run Lua\"," ++
        "\"eager_input_streaming\":true,\"strict\":true,\"input_schema\":" ++
        "{\"additionalProperties\":false,\"type\":\"object\""));
    // Its own additionalProperties: unchanged.
    try testing.expect(contains(body, "{\"name\":\"check\",\"description\":\"Check\"," ++
        "\"eager_input_streaming\":true,\"strict\":true,\"input_schema\":" ++
        "{\"type\":\"object\",\"properties\":{\"paths\""));
    try testing.expectEqual(@as(usize, 2), count_of(body, "\"strict\":true"));
    try testing.expect(contains(body, "{\"name\":\"read\",\"description\":\"Read\"," ++
        "\"eager_input_streaming\":true,\"input_schema\":{\"type\":\"object\""));
    // The same bytes each time (the cache).
    const again = try anthropic_tools_body(gpa, "claude-opus-5-5", &tools, .offered);
    defer gpa.free(again);
    try testing.expectEqualStrings(body, again);
    const refused = try anthropic_tools_body(gpa, "claude-opus-5-5", &tools, .refused);
    defer gpa.free(refused);
    try testing.expect(!contains(refused, "\"strict\""));
    const older = try anthropic_tools_body(gpa, "claude-3-7-sonnet", &tools, .offered);
    defer gpa.free(older);
    try testing.expect(!contains(older, "\"strict\""));
    // Not in the listed models: no eager_input_streaming.
    try testing.expect(!contains(older, "eager_input_streaming"));
    try testing.expectEqual(tools.len, count_of(body, "\"eager_input_streaming\":true"));
    const many: [6]types.ToolSchema = @splat(code);
    const six = try anthropic_tools_body(gpa, "claude-opus-5-5", &many, .offered);
    defer gpa.free(six);
    try testing.expectEqual(
        @as(usize, anthropic.STRICT_TOOLS_MAX),
        count_of(six, "\"strict\":true"),
    );
    const bad = [_][]const u8{
        "{}",
        "[]",
        \\{"type":"object","properties":{"x":{"type":["string","null"]}},"required":["x"]}
        ,
        \\{"type":"object","additionalProperties":true}
        ,
        "not json",
    };
    for (bad) |schema| try testing.expect(try anthropic.strict_schema(gpa, schema) == null);
    const empty = (try anthropic.strict_schema(gpa, "{\"type\":\"object\",\"properties\":{}}")).?;
    defer gpa.free(empty);
    try testing.expectEqualStrings(
        "{\"additionalProperties\":false,\"type\":\"object\",\"properties\":{}}",
        empty,
    );
}

test "providers golden 6: adaptive thinking, budget models and side calls off" {
    const gpa = testing.allocator;
    const claude = descriptor.find("anthropic").?;
    const adaptive = try fixture_body(gpa, claude, 0, "claude-opus-4-7");
    defer gpa.free(adaptive);
    try testing.expect(
        contains(adaptive, "\"thinking\":{\"type\":\"adaptive\",\"display\":\"omitted\"}"),
    );
    try testing.expect(!contains(adaptive, "budget_tokens"));
    const budget = try fixture_body(gpa, claude, 0, "claude-sonnet-4-5");
    defer gpa.free(budget);
    try testing.expect(contains(budget, "\"budget_tokens\":10000"));

    const entries = [_]*const Descriptor{
        descriptor.find("anthropic").?,
        &descriptor.test_chatgpt_direct,
        descriptor.find("openai").?,
        descriptor.find("zai").?,
    };
    for (entries) |entry| {
        var request = request_of(entry, FIXTURES[0]);
        request.thinking = .off;
        request.effort = .high;
        const body = try body_of(gpa, request, entry);
        defer gpa.free(body);
        switch (entry.wire) {
            .anthropic => try testing.expect(
                !contains(body, "\"thinking\"") and !contains(body, "effort"),
            ),
            .responses => try testing.expect(!contains(body, "\"reasoning\"")),
            .chat => if (entry.quirks.glm) {
                try testing.expect(contains(body, "\"thinking\":{\"type\":\"disabled\""));
            } else try testing.expect(!contains(body, "reasoning_effort")),
            .custom => unreachable,
        }
    }
}

test "providers golden 6: gpt-6.3-astra efforts, off clamping, and cross-family isolation" {
    const gpa = testing.allocator;
    const chatgpt = &descriptor.test_chatgpt_direct;

    try testing.expect(responses.model_on_wire("gpt-6.3-astra"));
    try testing.expect(responses.model_on_wire("gpt-6-3-astra"));

    for ([_]types.Effort{ .low, .medium, .high, .xhigh }) |effort| {
        var req = request_of(chatgpt, FIXTURES[0]);
        req.model = "gpt-6.3-astra";
        req.thinking = .adaptive;
        req.effort = effort;
        const body = try body_of(gpa, req, chatgpt);
        defer gpa.free(body);
        var needle_buf: [64]u8 = undefined;
        const needle = try std.fmt.bufPrint(
            &needle_buf,
            "\"reasoning\":{{\"effort\":\"{t}\",\"summary\":\"auto\"}}",
            .{effort},
        );
        try testing.expect(contains(body, needle));
    }

    // Thinking off is unavailable on gpt-6.3-astra and clamps to `low` (never `none`/`minimal`).
    var req_off = request_of(chatgpt, FIXTURES[0]);
    req_off.model = "gpt-6.3-astra";
    req_off.thinking = .off;
    req_off.effort = .high;
    const body_off = try body_of(gpa, req_off, chatgpt);
    defer gpa.free(body_off);
    const low_reasoning = "\"reasoning\":{\"effort\":\"low\",\"summary\":\"auto\"}";
    try testing.expect(contains(body_off, low_reasoning));
    try testing.expect(!contains(body_off, "\"effort\":\"minimal\""));

    // Signed reasoning from gpt-6.2-astra does not carry into gpt-6.3-astra; gpt-6-3-astra keeps.
    const astra_63_messages = [_]Message{
        .{ .role = .user, .blocks = &.{.{ .text = "Read c.txt." }} },
        .{
            .role = .assistant,
            .producer = types.Producer.from_model("openai-chatgpt/gpt-6.3-astra"),
            .blocks = &.{
                .{ .thinking = .{ .text = "Astra thought.", .signature = REASONING_ITEM } },
                tool_call("call_1", "read", "{\"path\":\"c.txt\"}"),
            },
        },
        .{ .role = .user, .blocks = &.{text_result("call_1", "c")} },
    };
    const same_canonical = try body_of(
        gpa,
        .{ .model = "gpt-6-3-astra", .messages = &astra_63_messages },
        chatgpt,
    );
    defer gpa.free(same_canonical);
    try testing.expect(contains(same_canonical, REASONING_ITEM));

    const to_62 = try body_of(
        gpa,
        .{ .model = "gpt-6.2-astra", .messages = &astra_63_messages },
        chatgpt,
    );
    defer gpa.free(to_62);
    try testing.expect(!contains(to_62, REASONING_ITEM));
}

test "providers golden 6: llama.cpp metadata caps and enable_thinking with reasoning_effort" {
    const gpa = testing.allocator;
    const local_llama: Descriptor = .{
        .id = "llama-cpp",
        .base_url = "http://127.0.0.1:8080/v1",
        .auth = .none,
        .wire = .chat,
    };

    const models_body =
        \\{"object":"list","models":[{
        \\  "name":"qwen-3.5-coder",
        \\  "chat_template_caps":{"reasoning_effort_levels":["none","low","medium","high"]}
        \\}]}
    ;
    const parsed = try chat.parse_reasoning_effort_levels(gpa, models_body, "qwen-3-5-coder");
    try testing.expect(parsed == .found);
    try testing.expect(parsed.found.allows_off);
    try testing.expect(parsed.found.supports_effort(.low));
    try testing.expect(parsed.found.supports_effort(.medium));
    try testing.expect(parsed.found.supports_effort(.high));
    try testing.expect(!parsed.found.supports_effort(.xhigh));

    var req = request_of(&local_llama, FIXTURES[0]);
    req.model = "qwen-3.5-coder";
    req.thinking = .adaptive;
    req.effort = .medium;
    const body = try body_of(gpa, req, &local_llama);
    defer gpa.free(body);
    try testing.expect(
        contains(body, "\"reasoning_effort\":\"medium\",\"enable_thinking\":true"),
    );

    // Valid JSON output.
    var doc = try Document.parse(gpa, body);
    doc.deinit(gpa);

    // Thinking off omits both fields.
    req.thinking = .off;
    const off_body = try body_of(gpa, req, &local_llama);
    defer gpa.free(off_body);
    try testing.expect(!contains(off_body, "reasoning_effort"));
    try testing.expect(!contains(off_body, "enable_thinking"));

    // Built-in remote OpenAI chat route does not emit enable_thinking.
    const openai = descriptor.find("openai").?;
    var remote_req = request_of(openai, FIXTURES[0]);
    remote_req.thinking = .adaptive;
    remote_req.effort = .medium;
    const remote_body = try body_of(gpa, remote_req, openai);
    defer gpa.free(remote_body);
    try testing.expect(contains(remote_body, "\"reasoning_effort\":\"medium\""));
    try testing.expect(!contains(remote_body, "enable_thinking"));
}

test "providers golden 6: canonical response model comparison avoids false mismatches" {
    const gpa = testing.allocator;

    // Recorded Anthropic stream reports `claude-haiku-5-5`; requesting `claude-haiku-5.5` matches.
    var anth: adapter.Parser = .init(gpa, .anthropic);
    defer anth.deinit();
    try anth.push(@embedFile("testdata/anthropic_text.sse"));
    anth.end_input();
    while (try anth.next()) |_| {}
    _ = try anth.finish();
    try testing.expectEqualStrings("claude-haiku-5-5", anth.response_model().?);
    try testing.expect(anth.check_response_model("claude-haiku-5.5") == .canonical);
    try testing.expect(!anth.check_response_model("claude-haiku-5.5").is_mismatch());
    try testing.expect(anth.check_response_model("claude-haiku-5-5") == .exact);
    try testing.expect(anth.check_response_model("claude-opus-5.5").is_mismatch());

    // Recorded Chat stream reports `gpt-4.1-mini`; requesting `gpt-4-1-mini` matches canonically.
    var chat_p: adapter.Parser = .init(gpa, .chat);
    defer chat_p.deinit();
    try chat_p.push(@embedFile("testdata/chat_text.sse"));
    chat_p.end_input();
    while (try chat_p.next()) |_| {}
    _ = try chat_p.finish();
    try testing.expectEqualStrings("gpt-4.1-mini", chat_p.response_model().?);
    try testing.expect(chat_p.check_response_model("gpt-4-1-mini") == .canonical);
    try testing.expect(!chat_p.check_response_model("gpt-4-1-mini").is_mismatch());
    try testing.expect(chat_p.check_response_model("gpt-4.1").is_mismatch());
}
test "providers golden 6: keepwarm only where the descriptor sets it" {
    const request = request_of(descriptor.find("anthropic").?, FIXTURES[1]);
    const ping = try transport.request_for(&request, descriptor.find("anthropic").?, .ping);
    try testing.expectEqual(@as(?u32, 1), ping.max_output);
    try testing.expectEqual(request.thinking, ping.thinking);
    try testing.expectEqual(request.effort, ping.effort);
    try testing.expectEqual(request.messages.len, ping.messages.len);
    for (&descriptor.BUILT_IN) |*entry| {
        if (entry.flags.keepwarm) continue;
        try testing.expectError(
            error.KeepwarmNotOffered,
            transport.request_for(&request, entry, .ping),
        );
    }
}

// Body build time

/// A long session: 200 tool turns with 2 KiB results, about 500 KiB of body.
const LONG_TURNS = 200;
const LONG_RESULT_BYTES = 2048;
/// The request build time to stay under, per call (the p50 of the measured agent before).
const BUILD_NS_P50_MAX: u64 = 13 * std.time.ns_per_ms;
const BUILD_RUNS = 41;

test "providers bench: the body of a long session builds in under 13 ms at p50" {
    const gpa = testing.allocator;
    const io = testing.io;
    const result_text = try gpa.alloc(u8, LONG_RESULT_BYTES);
    defer gpa.free(result_text);
    for (result_text, 0..) |*byte, index|
        byte.* = if (index % 64 == 63) '\n' else 'a' + @as(u8, @intCast(index % 26));
    const parts = [_]types.ResultPart{.{ .text = result_text }};
    var blocks: [2 * LONG_TURNS + 1][1]Block = undefined;
    var messages: [2 * LONG_TURNS + 1]Message = undefined;
    blocks[0][0] = .{ .text = "Fix the failing tests." };
    messages[0] = .{ .role = .user, .blocks = &blocks[0] };
    for (0..LONG_TURNS) |turn| {
        blocks[1 + 2 * turn][0] = tool_call("call_x", "bash", "{\"command\":\"zig build test\"}");
        blocks[2 + 2 * turn][0] = .{ .tool_result = .{ .call_id = "call_x", .parts = &parts } };
        messages[1 + 2 * turn] = .{ .role = .assistant, .blocks = &blocks[1 + 2 * turn] };
        messages[2 + 2 * turn] = .{ .role = .user, .blocks = &blocks[2 + 2 * turn] };
    }
    const entries = [_]*const Descriptor{
        descriptor.find("anthropic").?,
        &descriptor.test_chatgpt_direct,
        descriptor.find("openai").?,
        descriptor.find("zai").?,
    };
    for (entries) |entry| {
        var request = request_of(
            entry,
            .{ .name = "long", .messages = &messages, .cache_marks = &.{ 200, 398 } },
        );
        request.cache_long = true;
        var times: [BUILD_RUNS]u64 = undefined;
        var bytes: usize = 0;
        for (&times) |*time| {
            const start = std.Io.Timestamp.now(io, .awake);
            const body = try body_of(gpa, request, entry);
            time.* = @intCast(start.untilNow(io, .awake).toNanoseconds());
            bytes = body.len;
            gpa.free(body);
        }
        std.mem.sort(u64, &times, {}, std.sort.asc(u64));
        const p50 = times[BUILD_RUNS / 2];
        try metric.line("body build {s}: {d} bytes, p50 {d} us, max {d} us\n", .{
            entry.id, bytes, p50 / std.time.ns_per_us, times[BUILD_RUNS - 1] / std.time.ns_per_us,
        });
        try testing.expect(p50 <= BUILD_NS_P50_MAX);
    }
}

// The fake provider and the host transport

const Collector = struct {
    out: std.Io.Writer.Allocating,
    abort: transport.Abort = .{},
    /// Sets the abort flag after this many content events (0: never).
    abort_after: u32 = 0,
    /// Sets `signal` after this many content events (0: never), for a cancel from another thread.
    signal_after: u32 = 0,
    signal: std.Io.Event = .unset,
    content: u32 = 0,

    fn sink(collector: *Collector) transport.Sink {
        return .{ .context = collector, .function = receive };
    }

    fn receive(context: *anyopaque, event: types.Event) void {
        const collector: *Collector = @ptrCast(@alignCast(context));
        collector.out.writer.print(
            "{f}\n",
            .{event},
        ) catch @panic("the test collector ran out of memory");
        if (!event.is_content()) return;
        collector.content += 1;
        if (collector.content == collector.abort_after) collector.abort.set(testing.io);
        if (collector.content == collector.signal_after) collector.signal.set(testing.io);
    }
};

const Harness = struct {
    server: fake.Server,
    client: std.http.Client,
    url_buffer: [64]u8 = undefined,

    fn base_url(harness: *Harness) []const u8 {
        return harness.server.url(&harness.url_buffer);
    }
};

// Read the bytes directly. An HTTP parser can hide a malformed header line.
fn receive_raw_request(
    listener: *std.Io.net.Server,
    head: []u8,
    body: []u8,
) !usize {
    const io = testing.io;
    const connection = try listener.accept(io);
    defer connection.close(io);
    var input_buffer: [4096]u8 = undefined;
    var input = connection.reader(io, &input_buffer);
    const reader = &input.interface;
    for (head, 1..) |*byte, length| {
        byte.* = try reader.takeByte();
        if (!std.mem.endsWith(u8, head[0..length], "\r\n\r\n")) continue;
        try reader.readSliceAll(body);
        var output_buffer: [128]u8 = undefined;
        var output = connection.writer(io, &output_buffer);
        // A terminal status keeps retries out of the wire test.
        try output.interface.writeAll(
            "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        );
        try output.interface.flush();
        return length;
    }
    return error.RequestHeadTooLong;
}

fn expect_raw_provider_request(
    entry: *const Descriptor,
    endpoint: []const u8,
    expected_headers: []const u8,
    secret: []const u8,
) !void {
    try expect_raw_request_at(entry, endpoint, "", "", expected_headers, secret);
}

/// `url_user` goes into the base URL as its user info (`u:p@`); `expected_basic` is the
/// whole line expected after Host for it.
fn expect_raw_request_at(
    entry: *const Descriptor,
    endpoint: []const u8,
    url_user: []const u8,
    expected_basic: []const u8,
    expected_headers: []const u8,
    secret: []const u8,
) !void {
    const gpa = testing.allocator;
    const io = testing.io;
    const request = request_of(entry, FIXTURES[0]);
    const expected_body = try body_of(gpa, request, entry);
    defer gpa.free(expected_body);
    const body = try gpa.alloc(u8, expected_body.len);
    defer gpa.free(body);

    const loopback = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try loopback.listen(io, .{});
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();
    var url_buffer: [64]u8 = undefined;
    const base = try std.mem.print(&url_buffer, "http://{s}127.0.0.1:{d}/v1", .{ url_user, port });
    var head: [4096]u8 = undefined;
    var receiver = try io.concurrent(receive_raw_request, .{ &listener, &head, body });
    defer if (receiver.cancel(io)) |_| {} else |err| std.log.debug("raw receiver: {t}", .{err});

    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var detached: std.Io.Group = .init;
    defer detached.cancel(io);
    var lookups: transport.Lookups = .{};
    var collector: Collector = .{ .out = .init(gpa) };
    defer collector.out.deinit();
    const outcome = try transport.call(
        &client,
        &detached,
        &lookups,
        gpa,
        &request,
        entry,
        .{ .secret = secret },
        &collector.abort,
        collector.sink(),
        .{ .base_url = base },
    );
    try testing.expectEqual(400, outcome.status);
    try testing.expectEqual(1, outcome.attempts);
    const length = try receiver.await(io);

    var expected_buffer: [4096]u8 = undefined;
    const expected_head = try std.mem.print(
        &expected_buffer,
        "POST /v1/{s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n{s}Content-Type: application/json\r\n" ++
            "Accept: text/event-stream\r\n{s}Content-Length: {d}\r\n\r\n",
        .{ endpoint, port, expected_basic, expected_headers, expected_body.len },
    );
    try testing.expectEqualStrings(expected_head, head[0..length]);
    var lines = std.mem.splitSequence(u8, head[0 .. length - 4], "\r\n");
    _ = lines.next(); // Request line.
    while (lines.next()) |line| {
        const colon = std.mem.findScalar(u8, line, ':') orelse return error.HeaderMissingColon;
        try testing.expect(colon > 0);
        try testing.expect(std.mem.startsWith(u8, line[colon..], ": "));
    }
    try testing.expectEqualStrings(expected_body, body);
}

test "providers http: raw request heads and bodies match for each provider" {
    try expect_raw_provider_request(
        descriptor.find("anthropic").?,
        "messages",
        "x-api-key: fixture-only\r\nanthropic-version: 2023-06-01\r\n",
        "fixture-only",
    );
    try expect_raw_provider_request(
        &descriptor.test_claude_subscription,
        "messages",
        "Authorization: Bearer fixture-only\r\nanthropic-version: 2023-06-01\r\n" ++
            "anthropic-beta: claude-code-20250219,oauth-2025-04-20\r\nx-app: cli\r\n" ++
            "user-agent: claude-cli/2.1.322\r\n",
        "fixture-only",
    );
    try expect_raw_provider_request(
        descriptor.find("openai").?,
        "chat/completions",
        "Authorization: Bearer fixture-only\r\n",
        "fixture-only",
    );
    try expect_raw_provider_request(
        &descriptor.test_chatgpt_direct,
        "responses",
        "Authorization: Bearer fixture-only\r\nsession_id: session-1\r\n",
        "fixture-only",
    );

    // The optional Codex headers also keep their order on the Responses wire.
    var codex = descriptor.test_chatgpt_direct;
    codex.quirks.codex_headers = true;
    const payload = "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct_9\"}}";
    const encoder = std.base64.url_safe_no_pad.Encoder;
    var encoded: [encoder.calcSize(payload.len)]u8 = undefined;
    var token_buffer: [encoded.len + "e30..sig".len]u8 = undefined;
    const token = try std.mem.print(&token_buffer, "e30.{s}.sig", .{
        encoder.encode(&encoded, payload),
    });
    var headers_buffer: [256]u8 = undefined;
    const codex_headers = try std.mem.print(
        &headers_buffer,
        "Authorization: Bearer {s}\r\nOpenAI-Beta: responses=experimental\r\n" ++
            "originator: ymir\r\n" ++
            "ChatGPT-Account-Id: acct_9\r\nsession_id: session-1\r\n",
        .{token},
    );
    try expect_raw_provider_request(&codex, "responses", codex_headers, token);
}

test "providers http: a URL with user info sends its credential as Basic after Host" {
    // libcurl takes the URL's user info: `Authorization: Basic base64(u:p)` after Host. The
    // Host line has no user info.
    try expect_raw_request_at(
        descriptor.find("anthropic").?,
        "messages",
        "u:p@",
        "Authorization: Basic dTpw\r\n",
        "x-api-key: fixture-only\r\nanthropic-version: 2023-06-01\r\n",
        "fixture-only",
    );
    // A provider Authorization header goes alone: libcurl writes no Basic line then.
    try expect_raw_request_at(
        descriptor.find("openai").?,
        "chat/completions",
        "u:p@",
        "",
        "Authorization: Bearer fixture-only\r\n",
        "fixture-only",
    );
}

test "providers http: an empty key sends no Authorization line; a key sends exactly one" {
    // The exact head of `expect_raw_request_at` holds every line: an empty key gives none.
    try expect_raw_provider_request(descriptor.find("openai").?, "chat/completions", "", "");
    try expect_raw_provider_request(
        descriptor.find("openai").?,
        "chat/completions",
        "Authorization: Bearer k\r\n",
        "k",
    );
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const uri = try std.Uri.parse("http://h:1/v1");
    const keys = [_][]const u8{ "", "k" };
    for (keys, [_]u32{ 0, 1 }) |key, expected| {
        const provider = [_]adapter.Header{.{ .name = "Authorization", .value = "Bearer k" }};
        const given: []const adapter.Header = if (key.len == 0) &.{} else &provider;
        var count: u32 = 0;
        for (try transport.wire_headers_of(a, uri, given, 7)) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "authorization")) count += 1;
        }
        try testing.expectEqual(expected, count);
    }
}

test "providers http: the URL credential is percent-decoded; any case of Authorization wins" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plain = [_]adapter.Header{.{ .name = "x-api-key", .value = "k" }};
    const tail = "Content-Type: application/json\nAccept: text/event-stream\nx-api-key: k\n" ++
        "Content-Length: 7\n";
    // base64("u@x:p:q"): libcurl decodes the user and the password before it encodes them.
    const decoded = try std.Uri.parse("http://u%40x:p%3Aq@h:1/v1");
    try testing.expectEqualStrings(
        "Host: h:1\nAuthorization: Basic dUB4OnA6cQ==\n" ++ tail,
        try header_lines(a, try transport.wire_headers_of(a, decoded, &plain, 7)),
    );
    // A user with no password still sends `user:`.
    const user_only = try std.Uri.parse("http://u@h:1/v1");
    try testing.expectEqualStrings(
        "Host: h:1\nAuthorization: Basic dTo=\n" ++ tail,
        try header_lines(a, try transport.wire_headers_of(a, user_only, &plain, 7)),
    );
    const bearer = [_]adapter.Header{.{ .name = "aUTHORIZATION", .value = "Bearer k" }};
    try testing.expectEqualStrings(
        "Host: h:1\nContent-Type: application/json\nAccept: text/event-stream\n" ++
            "aUTHORIZATION: Bearer k\nContent-Length: 7\n",
        try header_lines(a, try transport.wire_headers_of(a, decoded, &bearer, 7)),
    );
}

fn header_lines(arena: std.mem.Allocator, headers: []const adapter.Header) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    for (headers) |header| try out.writer.print("{s}: {s}\n", .{ header.name, header.value });
    return out.written();
}

test "providers http: a body over 1 MiB adds Expect: 100-continue after Content-Length" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const provider = [_]adapter.Header{.{ .name = "x-api-key", .value = "k" }};
    const front = "Host: h:1\nContent-Type: application/json\nAccept: text/event-stream\n" ++
        "x-api-key: k\n";
    // libcurl adds Expect only above 1048576 bytes: exactly 1 MiB goes without it.
    const uri = try std.Uri.parse("http://h:1/v1");
    const at_limit = try transport.wire_headers_of(a, uri, &provider, 1024 * 1024);
    try testing.expectEqualStrings(
        front ++ "Content-Length: 1048576\n",
        try header_lines(a, at_limit),
    );
    const over = try transport.wire_headers_of(a, uri, &provider, 1024 * 1024 + 1);
    try testing.expectEqualStrings(
        front ++ "Content-Length: 1048577\nExpect: 100-continue\n",
        try header_lines(a, over),
    );
}

const ServeFuture = std.Io.Future(@typeInfo(@TypeOf(fake.Server.serve)).@"fn".return_type.?);

fn call_fake(
    replies: []const fake.Reply,
    entry: *const Descriptor,
    collector: *Collector,
    options: transport.Options,
    frame_delay_ms: u32,
) !struct { outcome: transport.Outcome, bodies_equal: bool, requests: u32 } {
    const gpa = testing.allocator;
    const io = testing.io;
    var server = try fake.Server.init(io, 0, replies);
    defer server.deinit(io, gpa);
    server.frame_delay_ms = frame_delay_ms;
    var serving: ServeFuture = try io.concurrent(fake.Server.serve, .{ &server, io, gpa });
    errdefer serving.cancel(io) catch |err| std.debug.print("fake server: {t}\n", .{err});
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var detached: std.Io.Group = .init;
    defer detached.cancel(io);
    var lookups: transport.Lookups = .{};
    var url_buffer: [64]u8 = undefined;
    var call_options = options;
    call_options.base_url = server.url(&url_buffer);
    const request = request_of(entry, FIXTURES[1]);
    const outcome = try transport.call(
        &client,
        &detached,
        &lookups,
        gpa,
        &request,
        entry,
        .{ .secret = "test-key" },
        &collector.abort,
        collector.sink(),
        call_options,
    );
    // The client keeps the connection open: close it so the server's last read ends.
    try detached.await(io);
    try detached.await(io);
    client.deinit();
    client = .{ .allocator = gpa, .io = io };
    if (outcome.attempts >= replies.len) {
        try serving.await(io);
    } else {
        serving.cancel(io) catch |err| switch (err) {
            error.Canceled => {},
            else => |other| return other,
        };
    }
    var bodies_equal = true;
    for (server.bodies.items) |body| {
        if (!std.mem.eql(u8, body, server.bodies.items[0])) bodies_equal = false;
    }
    return .{ .outcome = outcome, .bodies_equal = bodies_equal, .requests = server.served };
}

test "providers fake: recorded streams over HTTP give the events of a direct replay" {
    const gpa = testing.allocator;
    for (STREAMS) |entry| {
        const target = switch (entry.wire) {
            .anthropic => descriptor.find("anthropic").?,
            .responses => &descriptor.test_chatgpt_direct,
            else => descriptor.find("openai").?,
        };
        var collector: Collector = .{ .out = .init(gpa) };
        defer collector.out.deinit();
        const replies = [_]fake.Reply{.{ .recorded = entry.bytes }};
        const result = try call_fake(&replies, target, &collector, .{}, 0);
        try testing.expectEqual(@as(u32, 1), result.outcome.attempts);
        try testing.expectEqualStrings(entry.events, collector.out.written());
    }
}

test "providers fake: a scripted answer has the events of a recorded stream of the same shape" {
    const gpa = testing.allocator;
    var collector: Collector = .{ .out = .init(gpa) };
    defer collector.out.deinit();
    const replies = [_]fake.Reply{.{ .script = .{ .text = "ok", .prompt_tokens = 100 } }};
    _ = try call_fake(&replies, descriptor.find("openai").?, &collector, .{}, 0);
    try testing.expectEqualStrings(STREAMS[3].events, collector.out.written());
}

/// The waits of a call on a fake clock: each wait moves the clock and is kept. The jitter is
/// the middle, so a backoff is its base: 2, 4, 8 and 16 s.
const Pace = struct {
    /// The wall clock 2 h 13 min before RESET_MS.
    clock: FakeClock = .{ .monotonic = 1, .wall = RESET_MS - 133 * 60_000 },
    waits: [8]u32 = @splat(0),
    count: u32 = 0,

    const RESET_MS: i64 = 1_800_000_000_000;

    fn options(pace: *Pace, base: transport.Options) transport.Options {
        var out = base;
        out.clock = pace.clock.clock();
        out.wait = .{ .context = pace, .wait_fn = wait };
        out.jitter = 0.5;
        return out;
    }

    fn wait(context: ?*anyopaque, ms: u32) void {
        const pace: *Pace = @ptrCast(@alignCast(context.?));
        pace.waits[pace.count] = ms;
        pace.count += 1;
        pace.clock.advance_ns(@as(u64, ms) * std.time.ns_per_ms);
    }

    fn waited(pace: *const Pace) []const u32 {
        return pace.waits[0..pace.count];
    }
};

const BUSY: fake.Reply = .{
    .status = .{ .code = 503, .body = "{\"error\":{\"message\":\"busy\"}}" },
};

test "providers transport: a usage limit with a reset sends one request and ends with its reset" {
    const gpa = testing.allocator;
    var collector: Collector = .{ .out = .init(gpa) };
    defer collector.out.deinit();
    var pace: Pace = .{};
    const replies = [_]fake.Reply{.{ .status = .{
        .code = 429,
        .body = "{\"error\":{\"type\":\"usage_limit_reached\"," ++
            "\"message\":\"The usage limit has been reached\",\"resets_at\":1800000000}}",
    } }};
    const target = descriptor.find("openai").?;
    const result = try call_fake(&replies, target, &collector, pace.options(.{}), 0);
    try testing.expectEqual(@as(u32, 1), result.requests);
    try testing.expectEqual(@as(u32, 1), result.outcome.attempts);
    try testing.expectEqual(@as(usize, 0), pace.waited().len);
    const end = result.outcome.end.?;
    try testing.expectEqual(types.FailClass.quota, end.class);
    // Not exhausted: the caller has no fallback for a usage limit.
    try testing.expect(!end.exhausted);
    try testing.expectEqual(@as(u32, 0), end.tried);
    try testing.expectEqual(Pace.RESET_MS, end.reset_ms);
    try testing.expectEqualStrings(
        "retry_end failed 0 quota reset=1800000000000 " ++
            "\"HTTP 429: The usage limit has been reached\"\n" ++
            "error quota \"HTTP 429: The usage limit has been reached " ++
            "[quota: usage limit reached, resets 2027-01-15 08:00 UTC (in 2 h 13 min)]\"\n",
        collector.out.written(),
    );
    try testing.expectEqual(@as(usize, 1), count_of(collector.out.written(), "error "));
}

test "providers transport: Anthropic's rejected unified window is a usage limit at its reset" {
    const gpa = testing.allocator;
    var collector: Collector = .{ .out = .init(gpa) };
    defer collector.out.deinit();
    var pace: Pace = .{};
    const replies = [_]fake.Reply{.{ .status = .{
        .code = 429,
        .body = "{\"type\":\"error\",\"error\":{\"type\":\"rate_limit_error\"," ++
            "\"message\":\"Rate limited\"}}",
        .headers = &.{
            .{ .name = "anthropic-ratelimit-unified-status", .value = "rejected" },
            .{ .name = "anthropic-ratelimit-unified-reset", .value = "1800000000" },
        },
    } }};
    const target = descriptor.find("anthropic").?;
    const result = try call_fake(&replies, target, &collector, pace.options(.{}), 0);
    try testing.expectEqual(@as(u32, 1), result.requests);
    try testing.expectEqual(types.FailClass.quota, result.outcome.end.?.class);
    try testing.expectEqual(Pace.RESET_MS, result.outcome.end.?.reset_ms);
    try testing.expectEqual(@as(usize, 0), pace.waited().len);
}

test "providers transport: a passing 503 is sent again after 2 s with the same body" {
    const gpa = testing.allocator;
    var collector: Collector = .{ .out = .init(gpa) };
    defer collector.out.deinit();
    var pace: Pace = .{};
    const replies = [_]fake.Reply{ BUSY, .{ .recorded = STREAMS[0].bytes } };
    const target = descriptor.find("anthropic").?;
    const result = try call_fake(&replies, target, &collector, pace.options(.{}), 0);
    try testing.expectEqual(@as(u32, 2), result.requests);
    try testing.expectEqual(@as(u32, 2), result.outcome.attempts);
    try testing.expect(result.bodies_equal);
    try testing.expectEqualSlices(u32, &.{2000}, pace.waited());
    try testing.expect(result.outcome.end == null);
    try testing.expect(!result.outcome.failed);
    try testing.expectEqualStrings(
        "retry_start 1/4 2000ms transient \"HTTP 503: busy\"\n" ++ STREAMS[0].events ++
            "retry_end ok 1 transient\n",
        collector.out.written(),
    );
}

test "providers transport: a cut after a text delta sends the same request again" {
    var collector: Collector = .{ .out = .init(testing.allocator) };
    defer collector.out.deinit();
    var pace: Pace = .{};
    const replies: []const fake.Reply = &.{
        .{ .disconnect = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"cut\"}}]}\n\n" },
        .{ .recorded = STREAMS[3].bytes },
    };
    const target = descriptor.find("openai").?;
    const result = try call_fake(replies, target, &collector, pace.options(.{}), 0);
    try testing.expectEqual(2, result.requests);
    try testing.expect(result.bodies_equal);
    try testing.expectEqualSlices(u32, &.{2000}, pace.waited());
    try testing.expect(!result.outcome.failed);
    try testing.expectEqualStrings(
        "text_delta \"cut\"\n" ++
            "retry_start 1/4 2000ms transient " ++
            "\"curl: (18) transfer closed with outstanding read data remaining\"\n" ++
            STREAMS[3].events ++ "retry_end ok 1 transient\n",
        collector.out.written(),
    );
}

test "providers transport: a provider that accepts and never answers ends at the first byte" {
    var collector: Collector = .{ .out = .init(testing.allocator) };
    defer collector.out.deinit();
    var pace: Pace = .{};
    const replies: []const fake.Reply = &.{ .hang, .{ .recorded = STREAMS[3].bytes } };
    const options = pace.options(.{ .timeouts = .{ .first_byte_ms = 200 } });
    const result = try call_fake(replies, descriptor.find("openai").?, &collector, options, 0);
    // The silent connection is closed; the retry sends the same request on a new one.
    try testing.expectEqual(2, result.requests);
    try testing.expect(result.bodies_equal);
    try testing.expectEqualSlices(u32, &.{2000}, pace.waited());
    try testing.expect(!result.outcome.failed);
    try testing.expectEqualStrings(
        "retry_start 1/4 2000ms transient \"curl: (28) no answer in 200 ms\"\n" ++
            STREAMS[3].events ++ "retry_end ok 1 transient\n",
        collector.out.written(),
    );
}

// reference: src/agent_core/recover_test.odin:442
test "providers transport: empty reply (curl 52) on a fresh connection retries and exhausts" {
    var collector: Collector = .{ .out = .init(testing.allocator) };
    defer collector.out.deinit();
    var pace: Pace = .{};
    const recovered: []const fake.Reply = &.{ .close, .{ .recorded = STREAMS[3].bytes } };
    const ok = try call_fake(
        recovered,
        descriptor.find("openai").?,
        &collector,
        pace.options(.{}),
        0,
    );
    try testing.expectEqual(2, ok.requests);
    try testing.expect(ok.bodies_equal);
    try testing.expectEqualSlices(u32, &.{2000}, pace.waited());
    try testing.expect(!ok.outcome.failed);
    try testing.expectEqualStrings(
        "retry_start 1/4 2000ms transient \"curl: (52) Empty reply from server\"\n" ++
            STREAMS[3].events ++ "retry_end ok 1 transient\n",
        collector.out.written(),
    );

    collector.out.clearRetainingCapacity();
    pace = .{};
    const exhausted: [recover.RETRY_MAX + 1]fake.Reply = @splat(.close);
    const failed = try call_fake(
        &exhausted,
        descriptor.find("openai").?,
        &collector,
        pace.options(.{}),
        0,
    );
    try testing.expectEqual(recover.RETRY_MAX + 1, failed.requests);
    try testing.expectEqualSlices(u32, &.{ 2000, 4000, 8000, 16_000 }, pace.waited());
    try testing.expect(failed.outcome.failed);
    const end = failed.outcome.end orelse return error.TestUnexpectedResult;
    try testing.expectEqual(types.FailClass.transient, end.class);
    try testing.expectEqual(recover.RETRY_MAX, end.tried);
    try testing.expect(end.exhausted);
    try testing.expectEqualStrings(
        "retry_start 1/4 2000ms transient \"curl: (52) Empty reply from server\"\n" ++
            "retry_start 2/4 4000ms transient \"curl: (52) Empty reply from server\"\n" ++
            "retry_start 3/4 8000ms transient \"curl: (52) Empty reply from server\"\n" ++
            "retry_start 4/4 16000ms transient \"curl: (52) Empty reply from server\"\n" ++
            "retry_end failed 4 transient \"curl: (52) Empty reply from server\"\n" ++
            "error transient \"curl: (52) Empty reply from server " ++
            "[transient: gave up after 4 retries]\"\n",
        collector.out.written(),
    );
}

test "providers transport: an attempt past the total time ends as libcurl's timeout" {
    var collector: Collector = .{ .out = .init(testing.allocator) };
    defer collector.out.deinit();
    var pace: Pace = .{};
    const replies: []const fake.Reply = &.{ .hang, .{ .recorded = STREAMS[3].bytes } };
    // The total passes first: the first-byte limit is longer.
    const timeouts: transport.Timeouts = .{ .first_byte_ms = 60_000, .total_ms = 300 };
    const options = pace.options(.{ .timeouts = timeouts });
    const result = try call_fake(replies, descriptor.find("openai").?, &collector, options, 0);
    try testing.expectEqual(2, result.requests);
    try testing.expect(!result.outcome.failed);
    const written = collector.out.written();
    const head = "retry_start 1/4 2000ms transient \"curl: (28) Operation timed out after ";
    try testing.expect(std.mem.startsWith(u8, written, head));
    const rest = written[head.len..];
    const words = " milliseconds with 0 bytes received\"\n";
    const digits = std.mem.find(u8, rest, words) orelse return error.TestUnexpectedResult;
    const ms = try std.fmt.parseInt(u32, rest[0..digits], 10);
    try testing.expect(ms >= 300);
    try testing.expectEqualStrings(
        STREAMS[3].events ++ "retry_end ok 1 transient\n",
        rest[digits + words.len ..],
    );
}

// no reference test: git grep -ni 'low_speed\|idle.timeout' a0301b53d -- src/llm
test "providers transport: idle timeout cuts a stalled stream and retries" {
    const io = testing.io;
    const idle_ms = 1000;
    const margin_ms = 600;
    var collector: Collector = .{ .out = .init(testing.allocator) };
    defer collector.out.deinit();
    var pace: Pace = .{};
    const replies: []const fake.Reply = &.{
        .{ .stall = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"stalled\"}}]}\n\n" },
        .{ .recorded = STREAMS[3].bytes },
    };
    const options = pace.options(.{ .timeouts = .{ .idle_ms = idle_ms, .total_ms = 2500 } });
    const start: std.Io.Timestamp = .now(io, .awake);
    const result = try call_fake(replies, descriptor.find("openai").?, &collector, options, 0);
    const took_ms = start.untilNow(io, .awake).toMilliseconds();
    try testing.expectEqual(2, result.requests);
    try testing.expect(result.bodies_equal);
    try testing.expectEqualSlices(u32, &.{2000}, pace.waited());
    try testing.expect(!result.outcome.failed);
    try testing.expectEqualStrings(
        "text_delta \"stalled\"\n" ++
            "retry_start 1/4 2000ms transient \"curl: (28) Operation too slow. " ++
            "Less than 1 bytes/sec transferred the last 1 seconds\"\n" ++
            STREAMS[3].events ++ "retry_end ok 1 transient\n",
        collector.out.written(),
    );
    try testing.expect(took_ms >= idle_ms);
    try testing.expect(took_ms <= idle_ms + margin_ms);
}

// no reference test: git grep -ni 'low_speed\|idle.timeout' a0301b53d -- src/llm
test "providers transport: idle timeout resets with each chunk" {
    const idle_ms = 240;
    var collector: Collector = .{ .out = .init(testing.allocator) };
    defer collector.out.deinit();
    const replies: []const fake.Reply = &.{.{ .recorded = STREAMS[3].bytes }};
    const options: transport.Options = .{ .timeouts = .{ .idle_ms = idle_ms } };
    const result = try call_fake(
        replies,
        descriptor.find("openai").?,
        &collector,
        options,
        idle_ms / 2,
    );
    try testing.expectEqual(1, result.requests);
    try testing.expectEqual(1, result.outcome.attempts);
    try testing.expect(!result.outcome.failed);
    try testing.expectEqualStrings(STREAMS[3].events, collector.out.written());
}

test "providers transport: a short 429 waits its retry-after; retry-after-ms wins" {
    const gpa = testing.allocator;
    const slow = "{\"error\":{\"message\":\"slow down\"}}";
    const Case = struct { headers: []const std.http.Header, wait_ms: u32 };
    const cases = [_]Case{
        .{ .headers = &.{.{ .name = "retry-after", .value = "3" }}, .wait_ms = 3000 },
        .{ .headers = &.{
            .{ .name = "retry-after", .value = "9" },
            .{ .name = "retry-after-ms", .value = "1500" },
        }, .wait_ms = 1500 },
    };
    for (cases) |case| {
        var collector: Collector = .{ .out = .init(gpa) };
        defer collector.out.deinit();
        var pace: Pace = .{};
        const replies = [_]fake.Reply{
            .{ .status = .{ .code = 429, .body = slow, .headers = case.headers } },
            .{ .recorded = STREAMS[3].bytes },
        };
        const target = descriptor.find("openai").?;
        const result = try call_fake(&replies, target, &collector, pace.options(.{}), 0);
        try testing.expectEqual(@as(u32, 2), result.requests);
        try testing.expectEqualSlices(u32, &.{case.wait_ms}, pace.waited());
        try testing.expect(result.outcome.end == null);
        const written = collector.out.written();
        try testing.expect(std.mem.endsWith(u8, written, "retry_end ok 1 transient\n"));
    }
}

test "providers transport: retries wait 2, 4, 8 and 16 s, then end with the last error" {
    const gpa = testing.allocator;
    var collector: Collector = .{ .out = .init(gpa) };
    defer collector.out.deinit();
    var pace: Pace = .{};
    const replies = [_]fake.Reply{ BUSY, BUSY, BUSY, BUSY, BUSY };
    const target = descriptor.find("openai").?;
    const result = try call_fake(&replies, target, &collector, pace.options(.{}), 0);
    try testing.expectEqual(@as(u32, 5), result.requests);
    try testing.expectEqualSlices(u32, &.{ 2000, 4000, 8000, 16_000 }, pace.waited());
    try testing.expect(result.outcome.failed);
    const end = result.outcome.end.?;
    try testing.expectEqual(types.FailClass.transient, end.class);
    try testing.expect(end.exhausted);
    try testing.expectEqual(@as(u32, 4), end.tried);
    try testing.expectEqualStrings(
        "retry_start 1/4 2000ms transient \"HTTP 503: busy\"\n" ++
            "retry_start 2/4 4000ms transient \"HTTP 503: busy\"\n" ++
            "retry_start 3/4 8000ms transient \"HTTP 503: busy\"\n" ++
            "retry_start 4/4 16000ms transient \"HTTP 503: busy\"\n" ++
            "retry_end failed 4 transient \"HTTP 503: busy\"\n" ++
            "error transient \"HTTP 503: busy [transient: gave up after 4 retries]\"\n",
        collector.out.written(),
    );
}

test "providers transport: a retry-after over the cap ends the series at once" {
    const gpa = testing.allocator;
    var collector: Collector = .{ .out = .init(gpa) };
    defer collector.out.deinit();
    var pace: Pace = .{};
    const replies = [_]fake.Reply{.{ .status = .{
        .code = 503,
        .body = "{\"error\":{\"message\":\"busy\"}}",
        .headers = &.{.{ .name = "retry-after", .value = "61" }},
    } }};
    const target = descriptor.find("openai").?;
    const result = try call_fake(&replies, target, &collector, pace.options(.{}), 0);
    try testing.expectEqual(@as(u32, 1), result.requests);
    try testing.expectEqual(@as(usize, 0), pace.waited().len);
    const end = result.outcome.end.?;
    try testing.expectEqual(types.FailClass.transient, end.class);
    // The caller may go on with its fallback model.
    try testing.expect(end.exhausted);
    try testing.expectEqual(@as(u32, 61_000), end.wait_ms);
    try testing.expectEqualStrings("error transient \"HTTP 503: busy\"\n", collector.out.written());
}

test "providers transport: an invalid request sends one request and keeps the provider's text" {
    const gpa = testing.allocator;
    var collector: Collector = .{ .out = .init(gpa) };
    defer collector.out.deinit();
    var pace: Pace = .{};
    const replies = [_]fake.Reply{.{ .status = .{
        .code = 400,
        .body = "{\"error\":{\"type\":\"invalid_request_error\",\"message\":\"bad field\"}}",
    } }};
    const target = descriptor.find("anthropic").?;
    const result = try call_fake(&replies, target, &collector, pace.options(.{}), 0);
    try testing.expectEqual(@as(u32, 1), result.requests);
    try testing.expectEqual(@as(usize, 0), pace.waited().len);
    const end = result.outcome.end.?;
    try testing.expectEqual(types.FailClass.permanent, end.class);
    try testing.expect(!end.exhausted);
    const written = collector.out.written();
    try testing.expectEqualStrings("error permanent \"HTTP 400: bad field\"\n", written);
}

test "providers transport: a refused user key sends one request and asks for no login" {
    const gpa = testing.allocator;
    var collector: Collector = .{ .out = .init(gpa) };
    defer collector.out.deinit();
    var pace: Pace = .{};
    const replies = [_]fake.Reply{
        .{ .status = .{ .code = 401, .body = "{\"error\":{\"message\":\"invalid x-api-key\"}}" } },
    };
    const target = descriptor.find("anthropic").?;
    const result = try call_fake(&replies, target, &collector, pace.options(.{}), 0);
    try testing.expectEqual(@as(u32, 1), result.requests);
    const end = result.outcome.end.?;
    try testing.expectEqual(types.FailClass.auth, end.class);
    try testing.expect(!end.exhausted);
    try testing.expectEqualStrings(
        "error auth \"HTTP 401: invalid x-api-key [auth: the login or key was refused; " ++
            "sign in again or check the key]\"\n",
        collector.out.written(),
    );
}

test "providers transport: a login provider with no credential strategy is not sent again" {
    const gpa = testing.allocator;
    const refused: fake.Reply = .{
        .status = .{ .code = 401, .body = "{\"error\":{\"message\":\"token expired\"}}" },
    };
    const Case = struct { reply: fake.Reply, class: types.FailClass };
    for ([_]Case{
        .{ .reply = BUSY, .class = .transient },
        .{ .reply = refused, .class = .auth },
    }) |case| {
        var collector: Collector = .{ .out = .init(gpa) };
        defer collector.out.deinit();
        var pace: Pace = .{};
        const replies = [_]fake.Reply{case.reply};
        const target = &descriptor.test_claude_subscription;
        const result = try call_fake(&replies, target, &collector, pace.options(.{}), 0);
        try testing.expectEqual(@as(u32, 1), result.requests);
        try testing.expectEqual(@as(usize, 0), pace.waited().len);
        try testing.expectEqual(case.class, result.outcome.end.?.class);
        try testing.expect(!result.outcome.end.?.exhausted);
        try testing.expectEqual(@as(usize, 0), count_of(collector.out.written(), "retry_"));
    }
}

test "providers transport: a refused login ends at once so its caller renews it" {
    const gpa = testing.allocator;
    var collector: Collector = .{ .out = .init(gpa) };
    defer collector.out.deinit();
    var pace: Pace = .{};
    const replies = [_]fake.Reply{ REFUSED, .{ .recorded = STREAMS[7].bytes } };
    const result = try call_fake(
        replies[0..1],
        &descriptor.test_chatgpt_direct,
        &collector,
        pace.options(.{ .renewal = .ready }),
        0,
    );
    try testing.expectEqual(@as(u32, 1), result.requests);
    try testing.expectEqual(@as(usize, 0), pace.waited().len);
    const end = result.outcome.end.?;
    try testing.expectEqual(types.FailClass.auth, end.class);
    try testing.expect(!end.exhausted);
    try testing.expectEqual(@as(usize, 0), count_of(collector.out.written(), "retry_"));
}

/// Several calls on one fake provider, one client and one `Lookups`, as one agent's requests:
/// a refusal that a call remembers reaches the calls after it.
const OneHost = struct {
    server: fake.Server,
    serving: ServeFuture,
    client: std.http.Client,
    detached: std.Io.Group = .init,
    lookups: transport.Lookups = .{},
    url_buffer: [64]u8 = undefined,
    finished: bool = false,

    fn start(host: *OneHost, replies: []const fake.Reply) !void {
        const io = testing.io;
        const gpa = testing.allocator;
        host.* = .{
            .server = try fake.Server.init(io, 0, replies),
            .serving = undefined,
            .client = .{ .allocator = gpa, .io = io },
        };
        errdefer host.server.deinit(io, gpa);
        host.serving = try io.concurrent(fake.Server.serve, .{ &host.server, io, gpa });
    }

    /// One call of `model` with the tool loop fixture; its events are dropped.
    fn call(host: *OneHost, entry: *const Descriptor, model: []const u8) !transport.Outcome {
        var collector: Collector = .{ .out = .init(testing.allocator) };
        defer collector.out.deinit();
        var request = request_of(entry, FIXTURES[1]);
        request.model = model;
        return transport.call(
            &host.client,
            &host.detached,
            &host.lookups,
            testing.allocator,
            &request,
            entry,
            .{ .secret = "test-key" },
            &collector.abort,
            collector.sink(),
            .{ .base_url = host.server.url(&host.url_buffer) },
        );
    }

    /// Closes the client so the server's last read ends, then waits for the server.
    fn finish(host: *OneHost) !void {
        const io = testing.io;
        host.finished = true;
        try host.detached.await(io);
        host.client.deinit();
        try host.serving.await(io);
    }

    fn close(host: *OneHost) void {
        const io = testing.io;
        if (!host.finished) {
            host.finished = true;
            host.detached.cancel(io);
            host.client.deinit();
            host.serving.cancel(io) catch |err| std.debug.print("fake server: {t}\n", .{err});
        }
        host.server.deinit(io, testing.allocator);
    }
};

/// Anthropic's 400 for strict tools whose schemas the grammar does not take.
const STRICT_REFUSED: fake.Reply = .{ .status = .{
    .code = 400,
    .body = "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":" ++
        "\"Schemas contains too many parameters with union types (22 parameters with type " ++
        "arrays or anyOf).\"}}",
} };

test "providers transport: a strict tools refusal goes again without them; the model keeps it" {
    const answer: fake.Reply = .{ .recorded = STREAMS[2].bytes };
    const replies = [_]fake.Reply{ STRICT_REFUSED, answer, answer, answer };
    var host: OneHost = undefined;
    try host.start(&replies);
    defer host.close();
    const entry = descriptor.find("anthropic").?;
    const first = try host.call(entry, "claude-opus-4-7");
    try testing.expectEqual(@as(u32, 2), first.attempts);
    try testing.expect(!first.failed);
    // The next request of the model goes without strict tools at once: one request.
    const next = try host.call(entry, "claude-opus-4-7");
    try testing.expectEqual(@as(u32, 1), next.attempts);
    try testing.expect(!next.failed);
    // Another model still gets them.
    const other = try host.call(entry, "claude-sonnet-4-6");
    try testing.expectEqual(@as(u32, 1), other.attempts);
    try host.finish();
    const bodies = host.server.bodies.items;
    try testing.expectEqual(@as(usize, 4), bodies.len);
    try testing.expectEqual(@as(usize, 2), count_of(bodies[0], "\"strict\":true"));
    var request = request_of(entry, FIXTURES[1]);
    request.model = "claude-opus-4-7";
    const without = try adapter.body_alloc_refused(
        testing.allocator,
        &request,
        entry,
        .initOne(.strict_tools),
    );
    defer testing.allocator.free(without);
    try testing.expect(!contains(without, "\"strict\""));
    try testing.expectEqualStrings(without, bodies[1]);
    try testing.expectEqualStrings(without, bodies[2]);
    try testing.expectEqual(@as(usize, 2), count_of(bodies[3], "\"strict\":true"));
}

test "providers transport: another 400 is no refusal; a model's second refusal stands" {
    const other: fake.Reply = .{
        .status = .{ .code = 400, .body = "{\"error\":{\"message\":\"prompt is too long\"}}" },
    };
    const replies = [_]fake.Reply{ other, STRICT_REFUSED, STRICT_REFUSED };
    var host: OneHost = undefined;
    try host.start(&replies);
    defer host.close();
    const entry = descriptor.find("anthropic").?;
    const first = try host.call(entry, "claude-opus-4-7");
    try testing.expectEqual(@as(u32, 1), first.attempts);
    try testing.expect(first.failed);
    try testing.expectEqual(types.FailClass.permanent, first.end.?.class);
    // The refusal goes again once without strict tools; the same refusal then stands.
    const second = try host.call(entry, "claude-opus-4-7");
    try testing.expectEqual(@as(u32, 2), second.attempts);
    try testing.expect(second.failed);
    try host.finish();
    const bodies = host.server.bodies.items;
    try testing.expectEqual(@as(usize, 3), bodies.len);
    try testing.expectEqual(@as(usize, 2), count_of(bodies[0], "\"strict\":true"));
    try testing.expectEqual(@as(usize, 2), count_of(bodies[1], "\"strict\":true"));
    try testing.expect(!contains(bodies[2], "\"strict\""));
}

/// OpenAI's 400 for a model that does not take `prompt_cache_key`.
const CACHE_KEY_REFUSED: fake.Reply = .{ .status = .{
    .code = 400,
    .body = "{\"error\":{\"message\":\"Unknown parameter: 'prompt_cache_key'.\"," ++
        "\"type\":\"invalid_request_error\",\"param\":\"prompt_cache_key\"," ++
        "\"code\":\"unknown_parameter\"}}",
} };

test "providers transport: a cache key refusal goes again without it; the session header stays" {
    const answer: fake.Reply = .{ .recorded = STREAMS[7].bytes };
    const replies = [_]fake.Reply{ CACHE_KEY_REFUSED, answer, answer, answer };
    var host: OneHost = undefined;
    try host.start(&replies);
    defer host.close();
    const entry = &descriptor.test_chatgpt_direct;
    const first = try host.call(entry, "gpt-5.1-codex");
    try testing.expectEqual(@as(u32, 2), first.attempts);
    try testing.expect(!first.failed);
    // The next request of the model goes without the key at once: one request.
    const next = try host.call(entry, "gpt-5.1-codex");
    try testing.expectEqual(@as(u32, 1), next.attempts);
    try testing.expect(!next.failed);
    // Another model still sends it.
    const other = try host.call(entry, "gpt-5.5");
    try testing.expectEqual(@as(u32, 1), other.attempts);
    try host.finish();
    const bodies = host.server.bodies.items;
    try testing.expectEqual(@as(usize, 4), bodies.len);
    try testing.expect(contains(bodies[0], "\"prompt_cache_key\":\"session-1\""));
    var request = request_of(entry, FIXTURES[1]);
    request.model = "gpt-5.1-codex";
    const without = try adapter.body_alloc_refused(
        testing.allocator,
        &request,
        entry,
        .initOne(.prompt_cache_key),
    );
    defer testing.allocator.free(without);
    try testing.expect(!contains(without, "prompt_cache_key"));
    try testing.expectEqualStrings(without, bodies[1]);
    try testing.expectEqualStrings(without, bodies[2]);
    try testing.expect(contains(bodies[3], "\"prompt_cache_key\":\"session-1\""));
    // The session routing stays on every request.
    try testing.expectEqual(@as(usize, 4), host.server.routes.items.len);
    for (host.server.routes.items) |route| {
        try testing.expectEqualStrings("session-1", route.session);
    }
}

/// A 400 whose message does not name the refused feature; its `param` does.
fn param_refused(comptime param: []const u8) fake.Reply {
    return .{ .status = .{
        .code = 400,
        .body = "{\"error\":{\"message\":\"Unsupported parameter.\"," ++
            "\"type\":\"invalid_request_error\",\"param\":\"" ++ param ++ "\",\"code\":null}}",
    } };
}

/// Two calls of `model` after `refusal`: the first goes again once without `feature`, the
/// second goes without it in one request; both answer. Checks the 3 bodies the server got.
fn expect_refused_once(
    entry: *const Descriptor,
    model: []const u8,
    refusal: fake.Reply,
    answer: fake.Reply,
    feature: recover.Feature,
) !void {
    const replies = [_]fake.Reply{ refusal, answer, answer };
    var host: OneHost = undefined;
    try host.start(&replies);
    defer host.close();
    const first = try host.call(entry, model);
    try testing.expectEqual(@as(u32, 2), first.attempts);
    try testing.expect(!first.failed);
    const next = try host.call(entry, model);
    try testing.expectEqual(@as(u32, 1), next.attempts);
    try testing.expect(!next.failed);
    try host.finish();
    const bodies = host.server.bodies.items;
    try testing.expectEqual(@as(usize, 3), bodies.len);
    var request = request_of(entry, FIXTURES[1]);
    request.model = model;
    const with = try adapter.body_alloc(testing.allocator, &request, entry);
    defer testing.allocator.free(with);
    const without =
        try adapter.body_alloc_refused(testing.allocator, &request, entry, .initOne(feature));
    defer testing.allocator.free(without);
    try testing.expect(!std.mem.eql(u8, with, without));
    try testing.expectEqualStrings(with, bodies[0]);
    try testing.expectEqualStrings(without, bodies[1]);
    try testing.expectEqualStrings(without, bodies[2]);
}

test "providers transport: a 400 whose param names prompt_cache_key goes again without it" {
    try expect_refused_once(
        &descriptor.test_chatgpt_direct,
        "gpt-5.1-codex",
        param_refused("prompt_cache_key"),
        .{ .recorded = STREAMS[7].bytes },
        .prompt_cache_key,
    );
}

test "providers transport: a 400 whose param names tools[0].strict goes again without them" {
    try expect_refused_once(
        descriptor.find("anthropic").?,
        "claude-opus-4-7",
        param_refused("tools[0].strict"),
        .{ .recorded = STREAMS[2].bytes },
        .strict_tools,
    );
}

test "providers transport: a refusal after the error text limit still goes again without it" {
    const head = "{\"error\":{\"message\":\"Unsupported parameter.\",\"padding\":\"";
    const end = "\",\"param\":\"prompt_cache_key\",\"code\":null}}";
    const body = try testing.allocator.alloc(u8, head.len + 2 * adapter.ERROR_BODY_BYTES_MAX);
    defer testing.allocator.free(body);
    @memcpy(body[0..head.len], head);
    @memset(body[head.len .. body.len - end.len], 'x');
    @memcpy(body[body.len - end.len ..], end);
    try expect_refused_once(
        &descriptor.test_chatgpt_direct,
        "gpt-5.1-codex",
        .{ .status = .{ .code = 400, .body = body } },
        .{ .recorded = STREAMS[7].bytes },
        .prompt_cache_key,
    );
}

const REFUSED: fake.Reply = .{
    .status = .{ .code = 401, .body = "{\"error\":{\"message\":\"token expired\"}}" },
};

test "providers transport: refusals after the renewal end at AUTH_RETRIES" {
    const gpa = testing.allocator;
    var collector: Collector = .{ .out = .init(gpa) };
    defer collector.out.deinit();
    var pace: Pace = .{};
    const replies = [_]fake.Reply{ REFUSED, REFUSED, REFUSED };
    const result = try call_fake(
        &replies,
        &descriptor.test_chatgpt_direct,
        &collector,
        pace.options(.{ .renewal = .spent }),
        0,
    );
    try testing.expectEqual(@as(u32, 3), result.requests);
    try testing.expect(result.bodies_equal);
    try testing.expectEqualSlices(u32, &.{ 2000, 4000 }, pace.waited());
    const end = result.outcome.end.?;
    try testing.expectEqual(types.FailClass.auth, end.class);
    try testing.expect(end.exhausted);
    try testing.expectEqual(@as(u32, 2), end.tried);
    try testing.expect(std.mem.endsWith(u8, collector.out.written(), "retry_end failed 2 auth " ++
        "\"HTTP 401: token expired\"\nerror auth \"HTTP 401: token expired " ++
        "[auth: refused after a login refresh and 2 retries]\"\n"));
}

test "providers transport: the abort flag stops the stream with one stop and no event after it" {
    const gpa = testing.allocator;
    var collector: Collector = .{ .out = .init(gpa), .abort_after = 2 };
    defer collector.out.deinit();
    const replies = [_]fake.Reply{.{ .recorded = STREAMS[1].bytes }};
    const result = try call_fake(&replies, descriptor.find("anthropic").?, &collector, .{}, 5);
    try testing.expect(result.outcome.cancelled);
    const written = collector.out.written();
    try testing.expect(std.mem.endsWith(u8, written, "stop cancelled\n"));
    try testing.expectEqual(@as(usize, 1), count_of(written, "stop "));
}

/// The most time from a cancel on another thread to the end of the call.
const CANCEL_NS_MAX: u64 = 100 * std.time.ns_per_ms;
/// The longest wait for the fake server or the stream to be ready, so a failing test ends.
const READY_MS_MAX: u32 = 5_000;

const CallFuture = std.Io.Future(transport.Error!transport.Outcome);

/// One call of FIXTURES[1], as a request task runs it.
fn call_task(
    client: *std.http.Client,
    detached: *std.Io.Group,
    entry: *const Descriptor,
    collector: *Collector,
    options: transport.Options,
) transport.Error!transport.Outcome {
    const request = request_of(entry, FIXTURES[1]);
    // The fake server's URL is an IP address: no lookup task starts, so the table may end here.
    var lookups: transport.Lookups = .{};
    return transport.call(
        client,
        detached,
        &lookups,
        testing.allocator,
        &request,
        entry,
        .{ .secret = "test-key" },
        &collector.abort,
        collector.sink(),
        options,
    );
}

/// Cancels a call from this thread when `ready` is set and checks that the call ends within
/// CANCEL_NS_MAX with one `stop cancelled` and no event after it.
fn expect_cancel(
    io: std.Io,
    calling: *CallFuture,
    collector: *Collector,
    ready: *std.Io.Event,
) !void {
    try ready.waitTimeout(
        io,
        .{ .duration = .{ .raw = .fromMilliseconds(READY_MS_MAX), .clock = .awake } },
    );
    const start = std.Io.Timestamp.now(io, .awake);
    collector.abort.set(io);
    const outcome = try calling.await(io);
    const took: u64 = @intCast(@max(0, start.untilNow(io, .awake).toNanoseconds()));
    try testing.expect(outcome.cancelled);
    try testing.expect(took <= CANCEL_NS_MAX);
    const written = collector.out.written();
    try testing.expect(std.mem.endsWith(u8, written, "stop cancelled\n"));
    try testing.expectEqual(@as(usize, 1), count_of(written, "stop "));
}

test "providers transport: a cancel during a blocked read stops the call within 100 ms" {
    const gpa = testing.allocator;
    const io = testing.io;
    const replies = [_]fake.Reply{.hang};
    var server = try fake.Server.init(io, 0, &replies);
    defer server.deinit(io, gpa);
    var serving: ServeFuture = try io.concurrent(fake.Server.serve, .{ &server, io, gpa });
    defer serving.cancel(io) catch |err| std.debug.print("fake server: {t}\n", .{err});
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var detached: std.Io.Group = .init;
    defer detached.cancel(io);
    var collector: Collector = .{ .out = .init(gpa) };
    defer collector.out.deinit();
    var url_buffer: [64]u8 = undefined;
    var calling: CallFuture = try io.concurrent(call_task, .{ &client, &detached, descriptor.find(
        "openai",
    ).?, &collector, transport.Options{ .base_url = server.url(&url_buffer) } });
    defer if (calling.cancel(io)) |_| {} else |err| std.log.debug("call: {t}", .{err});
    try expect_cancel(io, &calling, &collector, &server.hanging);
    try testing.expectEqualStrings("stop cancelled\n", collector.out.written());
    try serving.await(io);
}

test "providers transport: a cancel mid-stream stops the call within 100 ms" {
    const gpa = testing.allocator;
    const io = testing.io;
    const replies = [_]fake.Reply{.{ .recorded = STREAMS[1].bytes }};
    var server = try fake.Server.init(io, 0, &replies);
    defer server.deinit(io, gpa);
    // The client waits in a read between frames when the cancel comes.
    server.frame_delay_ms = 200;
    var serving: ServeFuture = try io.concurrent(fake.Server.serve, .{ &server, io, gpa });
    defer serving.cancel(io) catch |err| std.debug.print("fake server: {t}\n", .{err});
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var detached: std.Io.Group = .init;
    defer detached.cancel(io);
    var collector: Collector = .{ .out = .init(gpa), .signal_after = 1 };
    defer collector.out.deinit();
    var url_buffer: [64]u8 = undefined;
    var calling: CallFuture = try io.concurrent(call_task, .{ &client, &detached, descriptor.find(
        "anthropic",
    ).?, &collector, transport.Options{ .base_url = server.url(&url_buffer) } });
    defer if (calling.cancel(io)) |_| {} else |err| std.log.debug("call: {t}", .{err});
    try expect_cancel(io, &calling, &collector, &collector.signal);
    try testing.expectEqual(@as(u32, 1), collector.content);
    try serving.await(io);
}

test "providers transport: 40 sequential calls on one client open one connection" {
    const gpa = testing.allocator;
    const io = testing.io;
    const CALLS = 40;
    const replies: [CALLS]fake.Reply = @splat(.{ .script = .{ .text = "ok" } });
    var server = try fake.Server.init(io, 0, &replies);
    defer server.deinit(io, gpa);
    var serving: ServeFuture = try io.concurrent(fake.Server.serve, .{ &server, io, gpa });
    defer serving.cancel(io) catch |err| std.debug.print("fake server: {t}\n", .{err});
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var detached: std.Io.Group = .init;
    defer detached.cancel(io);
    var url_buffer: [64]u8 = undefined;
    const options: transport.Options = .{ .base_url = server.url(&url_buffer) };
    for (0..CALLS) |_| {
        var collector: Collector = .{ .out = .init(gpa) };
        defer collector.out.deinit();
        const outcome = try call_task(
            &client,
            &detached,
            descriptor.find("openai").?,
            &collector,
            options,
        );
        try testing.expect(!outcome.failed);
        try testing.expectEqualStrings(STREAMS[3].events, collector.out.written());
    }
    // The client keeps the connection open: close it so the server's last read ends.
    try detached.await(io);
    client.deinit();
    client = .{ .allocator = gpa, .io = io };
    try serving.await(io);
    try testing.expectEqual(@as(u32, CALLS), server.served);
    try testing.expectEqual(@as(u32, 1), server.accepted);
}

// no reference test: git grep -niE 'backlog|cancel.*connect' a0301b53d -- 'src/llm/*_test.odin'
test "providers transport: a cancelled connection is not reused" {
    const gpa = testing.allocator;
    const io = testing.io;
    const replies = [_]fake.Reply{ .hang, .{ .script = .{ .text = "ok" } } };
    var server = try fake.Server.init(io, 0, &replies);
    defer server.deinit(io, gpa);
    var serving: ServeFuture = try io.concurrent(fake.Server.serve, .{ &server, io, gpa });
    defer serving.cancel(io) catch |err| std.debug.print("fake server: {t}\n", .{err});
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var detached: std.Io.Group = .init;
    defer detached.cancel(io);
    var url_buffer: [64]u8 = undefined;
    const options: transport.Options = .{ .base_url = server.url(&url_buffer) };
    const entry = descriptor.find("openai").?;
    var first: Collector = .{ .out = .init(gpa) };
    defer first.out.deinit();
    var calling: CallFuture = try io.concurrent(
        call_task,
        .{ &client, &detached, entry, &first, options },
    );
    defer if (calling.cancel(io)) |_| {} else |err| std.log.debug("call: {t}", .{err});
    try expect_cancel(io, &calling, &first, &server.hanging);
    try testing.expectEqual(@as(usize, 0), client.connection_pool.free_len);
    var second: Collector = .{ .out = .init(gpa) };
    defer second.out.deinit();
    const outcome = try call_task(&client, &detached, entry, &second, options);
    try testing.expectEqual(@as(u32, 1), outcome.attempts);
    try testing.expectEqualStrings(STREAMS[3].events, second.out.written());
    try detached.await(io);
    client.deinit();
    client = .{ .allocator = gpa, .io = io };
    try serving.await(io);
    try testing.expectEqual(@as(u32, 2), server.accepted);
}

/// The most waits of 2 ms for the fake server to close its idle connections.
const CLOSE_WAITS_MAX: u32 = 2_500;

/// Two sequential calls on one client. Without `keep_alive` the server closes the first
/// connection before the second call. The second call must succeed in one attempt with no
/// retry event, on a second connection.
fn expect_fresh_connect(
    replies: []const fake.Reply,
    keep_alive: bool,
) !void {
    const gpa = testing.allocator;
    const io = testing.io;
    var server = try fake.Server.init(io, 0, replies);
    defer server.deinit(io, gpa);
    server.keep_alive = keep_alive;
    var serving: ServeFuture = try io.concurrent(fake.Server.serve, .{ &server, io, gpa });
    defer serving.cancel(io) catch |err| std.debug.print("fake server: {t}\n", .{err});
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var detached: std.Io.Group = .init;
    defer detached.cancel(io);
    var url_buffer: [64]u8 = undefined;
    const options: transport.Options = .{ .base_url = server.url(&url_buffer) };
    const entry = descriptor.find("openai").?;
    var first: Collector = .{ .out = .init(gpa) };
    defer first.out.deinit();
    const first_outcome = try call_task(&client, &detached, entry, &first, options);
    try testing.expect(!first_outcome.failed);
    try testing.expectEqual(@as(usize, 1), client.connection_pool.free_len);
    if (!keep_alive) {
        // The server closed the connection that the client keeps idle in its pool.
        var waits: u32 = 0;
        while (waits < CLOSE_WAITS_MAX) : (waits += 1) {
            server.mutex.lockUncancelable(io);
            const open = server.open;
            server.mutex.unlock(io);
            if (open == 0) break;
            try io.sleep(.fromMilliseconds(2), .awake);
        }
        try testing.expect(waits < CLOSE_WAITS_MAX);
    }
    var second: Collector = .{ .out = .init(gpa) };
    defer second.out.deinit();
    const outcome = try call_task(&client, &detached, entry, &second, options);
    try testing.expect(!outcome.failed);
    try testing.expectEqual(@as(u32, 1), outcome.attempts);
    try testing.expectEqualStrings(STREAMS[3].events, second.out.written());
    try detached.await(io);
    client.deinit();
    client = .{ .allocator = gpa, .io = io };
    try serving.await(io);
    try testing.expectEqual(@as(u32, 2), server.accepted);
}

// no reference test: git grep -n "MAXAGE_CONN\|Empty reply" a0301b53d -- src (libcurl's own
// reuse check, src/llm/http_lib.odin:81-110, has no test in the reference)
test "providers transport: a pooled connection that the server closed gets a fresh connect" {
    const replies = [_]fake.Reply{
        .{ .script = .{ .text = "ok" } },
        .{ .script = .{ .text = "ok" } },
    };
    try expect_fresh_connect(&replies, false);
}

// no reference test: see the test above.
test "providers transport: a reused connection closed before the answer sends again at once" {
    const replies = [_]fake.Reply{
        .{ .script = .{ .text = "ok" } },
        .close,
        .{ .script = .{ .text = "ok" } },
    };
    try expect_fresh_connect(&replies, true);
}

// no reference test: see the tests above (CURLOPT_MAXAGE_CONN, src/llm/http_lib.odin:308).
test "providers transport: an agent idle past IDLE_MS_MAX connects anew" {
    const gpa = testing.allocator;
    const io = testing.io;
    const replies = [_]fake.Reply{
        .{ .script = .{ .text = "ok" } },
        .{ .script = .{ .text = "ok" } },
    };
    var server = try fake.Server.init(io, 0, &replies);
    defer server.deinit(io, gpa);
    var serving: ServeFuture = try io.concurrent(fake.Server.serve, .{ &server, io, gpa });
    defer serving.cancel(io) catch |err| std.debug.print("fake server: {t}\n", .{err});
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var detached: std.Io.Group = .init;
    defer detached.cancel(io);
    var url_buffer: [64]u8 = undefined;
    const options: transport.Options = .{ .base_url = server.url(&url_buffer) };
    const entry = descriptor.find("openai").?;
    const request = request_of(entry, FIXTURES[1]);
    // One agent: both calls share its lookups.
    var lookups: transport.Lookups = .{};
    for (0..2) |index| {
        if (index == 1) {
            const idle_ns = @as(i96, transport.IDLE_MS_MAX + 1_000) * std.time.ns_per_ms;
            lookups.last_used.?.nanoseconds -= idle_ns;
        }
        var collector: Collector = .{ .out = .init(gpa) };
        defer collector.out.deinit();
        const outcome = try transport.call(
            &client,
            &detached,
            &lookups,
            gpa,
            &request,
            entry,
            .{ .secret = "test-key" },
            &collector.abort,
            collector.sink(),
            options,
        );
        try testing.expect(!outcome.failed);
        try testing.expectEqual(@as(u32, 1), outcome.attempts);
    }
    try detached.await(io);
    client.deinit();
    client = .{ .allocator = gpa, .io = io };
    try serving.await(io);
    try testing.expectEqual(@as(u32, 2), server.accepted);
}

/// The most filler connects that fill the kernel's accept queue of a listener with a backlog of 1.
const FILLERS_MAX: u32 = 16;
/// A filler connect that takes longer than this waits in a full queue.
const FILL_WAIT_MS: u32 = 200;
/// The cancel comes this long after the call started; the call must return before CALL_NS_MAX.
const CANCEL_AT_MS: u32 = 50;
const CALL_NS_MAX: u64 = 150 * std.time.ns_per_ms;
/// The test's connect timeout: short, so that the detached task ends soon.
const CONNECT_TIMEOUT_MS_TEST: u32 = 1_000;

fn filler_connect(
    io: std.Io,
    address: *const std.Io.net.IpAddress,
    started: *std.Io.Event,
    done: *std.Io.Event,
) !std.Io.net.Stream {
    defer done.set(io);
    started.set(io);
    return address.connect(io, .{ .mode = .stream });
}

/// How a filler's wait ended.
const FillerWait = enum { done, stalled, canceled, not_started };

/// The wait of one filler. The FILL_WAIT_MS window starts when its task runs, so a late start
/// on a busy system is no stall.
fn filler_wait(io: std.Io, started: *std.Io.Event, done: *std.Io.Event) FillerWait {
    started.waitTimeout(
        io,
        .{ .duration = .{ .raw = .fromMilliseconds(READY_MS_MAX), .clock = .awake } },
    ) catch |err| switch (err) {
        error.Timeout => return .not_started,
        error.Canceled => return .canceled,
    };
    done.waitTimeout(
        io,
        .{ .duration = .{ .raw = .fromMilliseconds(FILL_WAIT_MS), .clock = .awake } },
    ) catch |err| switch (err) {
        error.Timeout => return .stalled,
        error.Canceled => return .canceled,
    };
    return .done;
}

// no reference test: git grep -niE 'backlog|cancel.*connect' a0301b53d -- 'src/llm/*_test.odin'
test "providers transport: a cancel during the connect returns at once and the detached task ends" {
    const gpa = testing.allocator;
    const io = testing.io;
    // A listener that accepts nothing: the fillers fill its queue, so the call's connect waits.
    // A backlog of 1, because macOS reads 0 as its default of 128.
    var address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try address.listen(io, .{ .kernel_backlog = 1 });
    defer listener.deinit(io);
    const bound = listener.socket.address;
    var fillers: [FILLERS_MAX]std.Io.net.Stream = undefined;
    var filled: u32 = 0;
    defer for (fillers[0..filled]) |stream| stream.close(io);
    var full = false;
    var refused = false;
    while (!full and !refused and filled < FILLERS_MAX) {
        var started: std.Io.Event = .unset;
        var done: std.Io.Event = .unset;
        var connecting = try io.concurrent(filler_connect, .{ io, &bound, &started, &done });
        const wait = filler_wait(io, &started, &done);
        // A connect that ends with a stream (also a late one) took a place: the queue is not
        // full yet. Only a connect that still waits at the cancel shows a full queue.
        if (connecting.cancel(io)) |stream| {
            fillers[filled] = stream;
            filled += 1;
        } else |err| switch (err) {
            error.Canceled => switch (wait) {
                .stalled => full = true,
                .done, .canceled, .not_started => {},
            },
            else => refused = true,
        }
        switch (wait) {
            .canceled => return error.Canceled,
            .not_started => return error.FillerNotStarted,
            .done, .stalled => {},
        }
    }
    // A system that refuses instead of a silent drop cannot hold a connect open.
    if (!full) return error.SkipZigTest;

    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var detached: std.Io.Group = .init;
    defer detached.cancel(io);
    var collector: Collector = .{ .out = .init(gpa) };
    defer collector.out.deinit();
    var url_buffer: [64]u8 = undefined;
    const options: transport.Options = .{
        .base_url = try std.mem.print(&url_buffer, "http://127.0.0.1:{d}", .{bound.getPort()}),
        .connect_timeout_ms = CONNECT_TIMEOUT_MS_TEST,
    };
    const start = std.Io.Timestamp.now(io, .awake);
    var calling: CallFuture = try io.concurrent(
        call_task,
        .{ &client, &detached, descriptor.find("openai").?, &collector, options },
    );
    defer if (calling.cancel(io)) |_| {} else |err| std.log.debug("call: {t}", .{err});
    try io.sleep(.fromMilliseconds(CANCEL_AT_MS), .awake);
    const cancelled_at = std.Io.Timestamp.now(io, .awake);
    collector.abort.set(io);
    const outcome = try calling.await(io);
    const call_ns: u64 = @intCast(@max(0, start.untilNow(io, .awake).toNanoseconds()));
    const cancel_ns: u64 = @intCast(@max(0, cancelled_at.untilNow(io, .awake).toNanoseconds()));
    try testing.expect(outcome.cancelled);
    try testing.expectEqual(@as(u32, 1), outcome.attempts);
    try testing.expect(cancel_ns <= CANCEL_NS_MAX);
    try testing.expect(call_ns <= CALL_NS_MAX);
    try testing.expectEqualStrings("stop cancelled\n", collector.out.written());

    // The detached task still waits in the connect; it ends at its timeout.
    const wait_start = std.Io.Timestamp.now(io, .awake);
    try detached.await(io);
    const wait_ns: u64 = @intCast(@max(0, wait_start.untilNow(io, .awake).toNanoseconds()));
    try metric.line("connect cancel: call {d} ms, cancel {d} ms, detached task {d} ms\n", .{
        call_ns / std.time.ns_per_ms, cancel_ns / std.time.ns_per_ms, wait_ns / std.time.ns_per_ms,
    });
    try testing.expect(wait_ns >= (CONNECT_TIMEOUT_MS_TEST / 2) * std.time.ns_per_ms);
    try testing.expect(wait_ns <= @as(u64, transport.CONNECT_TIMEOUT_MS) * std.time.ns_per_ms);
    // No event after the stop, and nothing went back to the pool.
    try testing.expectEqualStrings("stop cancelled\n", collector.out.written());
    try testing.expectEqual(@as(usize, 0), client.connection_pool.free_len);
    try testing.expect(client.connection_pool.used.first == null);
}

test "providers golden: fast mode emits speed or service_tier, beta header, and respects refusal" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const anth = descriptor.find("anthropic").?.*;
    const cc = descriptor.test_claude_subscription;
    const chatgpt = descriptor.test_chatgpt_direct;

    // Standard mode emits neither speed nor fast-mode beta header.
    const std_req: Request = .{ .model = "claude-opus-5-5" };
    const std_body = try adapter.body_alloc(gpa, &std_req, &anth);
    defer gpa.free(std_body);
    try testing.expect(std.mem.find(u8, std_body, "\"speed\"") == null);

    // Opus 5.5 fast mode is GA: emits speed:"fast" with no beta header.
    const opus55_fast: Request = .{ .model = "claude-opus-5-5", .speed = .fast };
    const opus55_body = try adapter.body_alloc(gpa, &opus55_fast, &anth);
    defer gpa.free(opus55_body);
    try testing.expect(std.mem.find(u8, opus55_body, "\"speed\":\"fast\"") != null);
    var hdr_buf: [adapter.HEADERS_MAX]adapter.Header = undefined;
    const opus55_hdrs = try adapter.headers(
        arena,
        &hdr_buf,
        &opus55_fast,
        &anth,
        .{ .secret = "k" },
    );
    for (opus55_hdrs) |h| {
        try testing.expect(!std.ascii.eqlIgnoreCase(h.name, "anthropic-beta"));
    }
    // Opus 5.6 has no fast mode on the Claude API: no speed field and no fast-mode beta header.
    const opus56_fast: Request = .{ .model = "claude-opus-5-6", .speed = .fast };
    for ([_]*const descriptor.Descriptor{ &anth, &cc }) |target| {
        const body = try adapter.body_alloc(gpa, &opus56_fast, target);
        defer gpa.free(body);
        try testing.expect(std.mem.find(u8, body, "\"speed\"") == null);
        const hdrs = try adapter.headers(
            arena,
            &hdr_buf,
            &opus56_fast,
            target,
            .{ .secret = "k" },
        );
        for (hdrs) |h| {
            try testing.expect(std.mem.find(u8, h.value, anthropic.FAST_MODE_BETA) == null);
        }
    }

    // Opus 5 fast mode needs fast-mode-2026-02-01 beta header on both API and subscription.
    const opus5_fast: Request = .{ .model = "claude-opus-5", .speed = .fast };
    const opus5_body = try adapter.body_alloc(gpa, &opus5_fast, &anth);
    defer gpa.free(opus5_body);
    try testing.expect(std.mem.find(u8, opus5_body, "\"speed\":\"fast\"") != null);
    const opus5_hdrs = try adapter.headers(arena, &hdr_buf, &opus5_fast, &anth, .{ .secret = "k" });
    var saw_beta = false;
    for (opus5_hdrs) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "anthropic-beta")) {
            try testing.expectEqualStrings(anthropic.FAST_MODE_BETA, h.value);
            saw_beta = true;
        }
    }
    try testing.expect(saw_beta);

    const cc_hdrs = try adapter.headers(arena, &hdr_buf, &opus5_fast, &cc, .{ .secret = "tok" });
    var saw_cc_beta = false;
    for (cc_hdrs) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "anthropic-beta")) {
            try testing.expect(std.mem.find(u8, h.value, anthropic.FAST_MODE_BETA) != null);
            try testing.expect(std.mem.find(u8, h.value, adapter.CLAUDE_CODE_BETA) != null);
            saw_cc_beta = true;
        }
    }
    try testing.expect(saw_cc_beta);

    // Refused fast_mode drops both body field and beta header.
    const refused_fast: recover.Features = .initOne(.fast_mode);
    const opus5_refused_body = try adapter.body_alloc_refused(
        gpa,
        &opus5_fast,
        &anth,
        refused_fast,
    );
    defer gpa.free(opus5_refused_body);
    try testing.expect(std.mem.find(u8, opus5_refused_body, "\"speed\"") == null);
    const opus5_refused_hdrs = try adapter.headers_refused(
        arena,
        &hdr_buf,
        &opus5_fast,
        &anth,
        .{ .secret = "k" },
        refused_fast,
    );
    for (opus5_refused_hdrs) |h| {
        try testing.expect(!std.ascii.eqlIgnoreCase(h.name, "anthropic-beta"));
    }

    // Unsupported Claude model omits speed:"fast".
    const haiku_fast: Request = .{ .model = "claude-haiku-5-5", .speed = .fast };
    const haiku_body = try adapter.body_alloc(gpa, &haiku_fast, &anth);
    defer gpa.free(haiku_body);
    try testing.expect(std.mem.find(u8, haiku_body, "\"speed\"") == null);

    // Responses wire emits service_tier:"priority" when fast, omits when refused or standard.
    const resp_fast: Request = .{ .model = "gpt-6.3-astra", .speed = .fast };
    const resp_body = try adapter.body_alloc(gpa, &resp_fast, &chatgpt);
    defer gpa.free(resp_body);
    try testing.expect(std.mem.find(u8, resp_body, "\"service_tier\":\"priority\"") != null);
    const resp_refused = try adapter.body_alloc_refused(gpa, &resp_fast, &chatgpt, refused_fast);
    defer gpa.free(resp_refused);
    try testing.expect(std.mem.find(u8, resp_refused, "\"service_tier\"") == null);
}

test "providers golden: thinking_display defaults to omitted and toggles modes with beta" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const anth = descriptor.find("anthropic").?.*;

    // Default is omitted without extra beta headers.
    const def_req: Request = .{ .model = "claude-opus-5-5" };
    const def_body = try adapter.body_alloc(gpa, &def_req, &anth);
    defer gpa.free(def_body);
    try testing.expect(std.mem.find(u8, def_body, "\"display\":\"omitted\"") != null);
    var hdr_buf: [adapter.HEADERS_MAX]adapter.Header = undefined;
    const def_hdrs = try adapter.headers(arena, &hdr_buf, &def_req, &anth, .{ .secret = "k" });
    for (def_hdrs) |h| try testing.expect(!std.ascii.eqlIgnoreCase(h.name, "anthropic-beta"));

    // Summarized emits display:"summarized" without beta header.
    const sum_req: Request = .{ .model = "claude-opus-5-5", .thinking_display = .summarized };
    const sum_body = try adapter.body_alloc(gpa, &sum_req, &anth);
    defer gpa.free(sum_body);
    try testing.expect(std.mem.find(u8, sum_body, "\"display\":\"summarized\"") != null);

    // Updates emits display:"updates" and sends thinking-display-updates-2026-08-18 beta header.
    const upd_req: Request = .{ .model = "claude-opus-5-5", .thinking_display = .updates };
    const upd_body = try adapter.body_alloc(gpa, &upd_req, &anth);
    defer gpa.free(upd_body);
    try testing.expect(std.mem.find(u8, upd_body, "\"display\":\"updates\"") != null);
    const upd_hdrs = try adapter.headers(arena, &hdr_buf, &upd_req, &anth, .{ .secret = "k" });
    var saw_beta = false;
    for (upd_hdrs) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "anthropic-beta")) {
            try testing.expectEqualStrings(anthropic.THINKING_UPDATES_BETA, h.value);
            saw_beta = true;
        }
    }
    try testing.expect(saw_beta);

    // Refused thinking_display omits both display field and updates beta header.
    const refused: recover.Features = .initOne(.thinking_display);
    const ref_body = try adapter.body_alloc_refused(gpa, &upd_req, &anth, refused);
    defer gpa.free(ref_body);
    try testing.expect(std.mem.find(u8, ref_body, "\"display\"") == null);
    const ref_hdrs = try adapter.headers_refused(
        arena,
        &hdr_buf,
        &upd_req,
        &anth,
        .{ .secret = "k" },
        refused,
    );
    for (ref_hdrs) |h| try testing.expect(!std.ascii.eqlIgnoreCase(h.name, "anthropic-beta"));
}

test "providers golden: mid_system and inline tools serialize additions/removals and recover" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const anth = descriptor.find("anthropic").?.*;
    const chatgpt = descriptor.test_chatgpt_direct;

    const base_tools = [_]types.ToolSchema{.{
        .name = "read",
        .description = "Read file",
        .schema = "{\"type\":\"object\",\"properties\":" ++
            "{\"path\":{\"type\":\"string\"}},\"required\":[\"path\"]}",
    }};
    const extra_tool: types.ToolSchema = .{
        .name = "db_query",
        .description = "Query DB",
        .schema = "{\"type\":\"object\",\"properties\":" ++
            "{\"sql\":{\"type\":\"string\"}},\"required\":[\"sql\"]}",
    };
    const msgs = [_]types.Message{
        .{ .role = .user, .blocks = &.{.{ .text = "start" }} },
        .{ .role = .assistant, .blocks = &.{.{ .text = "ok" }} },
        .{
            .role = .user,
            .mid_system = true,
            .blocks = &.{
                .{ .tool_addition = extra_tool },
                .{ .tool_removal = "read" },
            },
        },
        .{ .role = .user, .blocks = &.{.{ .text = "run db_query" }} },
    };
    const req: Request = .{
        .model = "claude-opus-5-5",
        .tools = &base_tools,
        .messages = &msgs,
    };

    const body = try adapter.body_alloc(gpa, &req, &anth);
    defer gpa.free(body);
    try testing.expect(std.mem.find(
        u8,
        body,
        "\"role\":\"system\",\"content\":[{\"type\":\"tool_addition\"," ++
            "\"tool\":{\"type\":\"tool_definition\",\"definition\":{\"name\":\"db_query\"",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        body,
        "{\"type\":\"tool_removal\",\"tool\":{\"type\":\"tool_reference\",\"name\":\"read\"}}",
    ) != null);

    var hdr_buf: [adapter.HEADERS_MAX]adapter.Header = undefined;
    const hdrs = try adapter.headers(arena, &hdr_buf, &req, &anth, .{ .secret = "k" });
    var saw_inline_beta = false;
    for (hdrs) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "anthropic-beta") and
            std.mem.find(u8, h.value, anthropic.INLINE_TOOLS_BETA) != null)
        {
            saw_inline_beta = true;
        }
    }
    try testing.expect(saw_inline_beta);

    // Refused inline_tools drops tool_addition/tool_removal and beta header cleanly.
    const refused: recover.Features = .initOne(.inline_tools);
    const ref_body = try adapter.body_alloc_refused(gpa, &req, &anth, refused);
    defer gpa.free(ref_body);
    try testing.expect(std.mem.find(u8, ref_body, "tool_addition") == null);
    try testing.expect(std.mem.find(u8, ref_body, "tool_removal") == null);
    const ref_hdrs = try adapter.headers_refused(
        arena,
        &hdr_buf,
        &req,
        &anth,
        .{ .secret = "k" },
        refused,
    );
    for (ref_hdrs) |h| try testing.expect(!std.ascii.eqlIgnoreCase(h.name, "anthropic-beta"));

    // Claude Sonnet 5 does not support mid-conversation system/inline tools.
    var s5_req = req;
    s5_req.model = "claude-sonnet-5";
    const s5_body = try adapter.body_alloc(gpa, &s5_req, &anth);
    defer gpa.free(s5_body);
    try testing.expect(std.mem.find(u8, s5_body, "\"role\":\"system\"") == null);
    try testing.expect(std.mem.find(u8, s5_body, "tool_addition") == null);

    // Responses wire maps mid_system tool_addition to developer additional_tools.
    var resp_req = req;
    resp_req.model = "gpt-6.3-astra";
    const resp_body = try adapter.body_alloc(gpa, &resp_req, &chatgpt);
    defer gpa.free(resp_body);
    try testing.expect(
        std.mem.find(u8, resp_body, "\"type\":\"additional_tools\",\"role\":\"developer\"") != null,
    );
}

test "providers golden: Anthropic context_management and compaction serialize, parse, isolate" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const anth = descriptor.find("anthropic").?.*;

    // 1. context_management edits emit clear_thinking_20251015 before
    // clear_tool_uses_20250919 + beta.
    const cm_req: Request = .{
        .model = "claude-opus-5-5",
        .context_management = .{
            .clear_tool_uses_trigger = 80_000,
            .clear_tool_uses_keep = 4,
            .clear_tool_uses_at_least = 5_000,
            .clear_thinking_keep_turns = 2,
        },
    };
    const cm_body = try adapter.body_alloc(gpa, &cm_req, &anth);
    defer gpa.free(cm_body);
    try testing.expect(std.mem.find(
        u8,
        cm_body,
        "\"context_management\":{\"edits\":[" ++
            "{\"type\":\"clear_thinking_20251015\"," ++
            "\"keep\":{\"type\":\"thinking_turns\",\"value\":2}}," ++
            "{\"type\":\"clear_tool_uses_20250919\"," ++
            "\"trigger\":{\"type\":\"input_tokens\",\"value\":80000}," ++
            "\"keep\":{\"type\":\"tool_uses\",\"value\":4}," ++
            "\"clear_at_least\":{\"type\":\"input_tokens\",\"value\":5000}}]}",
    ) != null);
    var hdr_buf: [adapter.HEADERS_MAX]adapter.Header = undefined;
    const cm_hdrs = try adapter.headers(arena, &hdr_buf, &cm_req, &anth, .{ .secret = "k" });
    var saw_cm_beta = false;
    for (cm_hdrs) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "anthropic-beta") and
            std.mem.find(u8, h.value, anthropic.CONTEXT_MANAGEMENT_BETA) != null)
            saw_cm_beta = true;
    }
    try testing.expect(saw_cm_beta);

    // 2. On-demand compaction emits compaction object + compact-2026-09-04 beta
    // and omits context_management.
    var comp_req = cm_req;
    comp_req.compaction = .{ .instructions = "Keep decisions." };
    const comp_body = try adapter.body_alloc(gpa, &comp_req, &anth);
    defer gpa.free(comp_body);
    try testing.expect(std.mem.find(
        u8,
        comp_body,
        "\"compaction\":{\"type\":\"summarize\",\"instructions\":\"Keep decisions.\"}",
    ) != null);
    try testing.expect(std.mem.find(u8, comp_body, "context_management") == null);
    const comp_hdrs = try adapter.headers(arena, &hdr_buf, &comp_req, &anth, .{ .secret = "k" });
    var saw_comp_beta = false;
    for (comp_hdrs) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "anthropic-beta")) {
            try testing.expect(std.mem.find(u8, h.value, anthropic.COMPACT_BETA) != null);
            try testing.expect(
                std.mem.find(u8, h.value, anthropic.CONTEXT_MANAGEMENT_BETA) == null,
            );
            saw_comp_beta = true;
        }
    }
    try testing.expect(saw_comp_beta);

    // 3. Round-tripping a signed compaction block re-emits type:"compaction" +
    // compact-2026-09-04 beta.
    const producer = types.Producer.from_parts("anthropic", "claude-opus-5-5");
    const rt_msgs = [_]types.Message{
        .{
            .role = .assistant,
            .producer = producer,
            .blocks = &.{.{ .compaction = .{ .content = "Summary.", .signature = "EuYBCkQY" } }},
        },
        .{ .role = .user, .blocks = &.{.{ .text = "Next step." }} },
    };
    const rt_req: Request = .{ .model = "claude-opus-5-5", .messages = &rt_msgs };
    const rt_body = try adapter.body_alloc(gpa, &rt_req, &anth);
    defer gpa.free(rt_body);
    try testing.expect(std.mem.find(
        u8,
        rt_body,
        "{\"type\":\"compaction\",\"content\":\"Summary.\",\"signature\":\"EuYBCkQY\"}",
    ) != null);
    try testing.expect(anthropic.needs_compaction_beta(&rt_req, .empty));

    // 4. SSE parser handles compaction block start/delta/signature and stop_reason:"compaction".
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var state: stream_mod.State = .init(gpa);
    defer state.deinit();
    const frames = [_][]const u8{
        "{\"type\":\"content_block_start\",\"index\":0," ++
            "\"content_block\":{\"type\":\"compaction\"}}",
        "{\"type\":\"content_block_delta\",\"index\":0," ++
            "\"delta\":{\"type\":\"compaction_delta\",\"content\":\"Summary.\"}}",
        "{\"type\":\"content_block_delta\",\"index\":0," ++
            "\"delta\":{\"type\":\"signature_delta\",\"signature\":\"Sig123\"}}",
        "{\"type\":\"message_delta\"," ++
            "\"delta\":{\"stop_reason\":\"compaction\"},\"usage\":{\"output_tokens\":10}}",
    };
    for (frames) |frame| {
        try state.begin();
        try anthropic.parse(&state, frame);
        for (state.events.items) |ev| try out.writer.print("{f}\n", .{ev});
    }
    try testing.expect(std.mem.find(u8, out.written(), "stop end_turn") != null);
}

test "providers golden: Responses context_management, compaction SSE, and compact round-trip" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const chatgpt = descriptor.test_chatgpt_direct;

    // 1. context_management compact_threshold serialized and dropped on refusal.
    const cm_req: Request = .{
        .model = "gpt-6.3-astra",
        .context_management = .{ .responses_compact_threshold = 120_000 },
    };
    const cm_body = try adapter.body_alloc(gpa, &cm_req, &chatgpt);
    defer gpa.free(cm_body);
    try testing.expect(std.mem.find(
        u8,
        cm_body,
        "\"context_management\":[{\"type\":\"compaction\",\"compact_threshold\":120000}]",
    ) != null);
    const ref_body = try adapter.body_alloc_refused(
        gpa,
        &cm_req,
        &chatgpt,
        .initOne(.context_management),
    );
    defer gpa.free(ref_body);
    try testing.expect(std.mem.find(u8, ref_body, "context_management") == null);

    // 2. Standalone /responses/compact request body & response parsing + replay.
    var url_buf: [adapter.URL_BYTES_MAX]u8 = undefined;
    const ep = try adapter.compact_url(&url_buf, &chatgpt);
    try testing.expect(std.mem.endsWith(u8, ep, "/responses/compact"));

    const msgs = [_]types.Message{.{ .role = .user, .blocks = &.{.{ .text = "Build it." }} }};
    const req: Request = .{
        .model = "gpt-6.3-astra",
        .system = .{ .head = "Be brief." },
        .messages = &msgs,
    };
    var body_out: std.Io.Writer.Allocating = .init(gpa);
    defer body_out.deinit();
    try responses.build_compact_body(&body_out.writer, arena, &req, &chatgpt);
    try testing.expect(
        std.mem.find(u8, body_out.written(), "\"instructions\":\"Be brief.\"") != null,
    );
    try testing.expect(std.mem.find(u8, body_out.written(), "\"stream\"") == null);

    const parsed = try responses.parse_compact_response(
        arena,
        "{\"id\":\"cmp_1\",\"output\":[" ++
            "{\"type\":\"compaction\",\"id\":\"c_1\",\"encrypted_content\":\"ENC_BLOB\"}]}",
    );
    try testing.expectEqualStrings("cmp_1", parsed.id);
    try testing.expectEqual(@as(usize, 1), parsed.blocks.len);
    try testing.expect(parsed.blocks[0] == .compaction);

    // Replaying the compaction block writes the opaque compaction item verbatim into input.
    const producer = types.Producer.from_parts(chatgpt.id, "gpt-6.3-astra");
    const replay_msgs = [_]types.Message{
        .{ .role = .assistant, .producer = producer, .blocks = parsed.blocks },
        .{ .role = .user, .blocks = &.{.{ .text = "Continue." }} },
    };
    const replay_req: Request = .{ .model = "gpt-6.3-astra", .messages = &replay_msgs };
    const replay_body = try adapter.body_alloc(gpa, &replay_req, &chatgpt);
    defer gpa.free(replay_body);
    try testing.expect(std.mem.find(
        u8,
        replay_body,
        "{\"type\":\"compaction\",\"id\":\"c_1\",\"encrypted_content\":\"ENC_BLOB\"}",
    ) != null);
}

test "providers multi-image tool_result: chat, anthropic (api + subscription), and responses emit positional labels" {
    const gpa = testing.allocator;
    const parts = [_]types.ResultPart{
        .{ .text = "Attached images (in order): [1] REF · [2] ACTUAL" },
        .{ .image = .{ .media_type = "image/png", .data = "AAAA", .label = "REF" } },
        .{ .image = .{ .media_type = "image/webp", .data = "BBBB", .label = "ACTUAL" } },
    };
    const msgs = [_]types.Message{
        .{ .role = .user, .blocks = &.{.{ .text = "compare" }} },
        .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{
            .id = "call_img_1",
            .name = "codemode",
            .args_json = "{\"code\":\"return img{}\"}",
        } }} },
        .{ .role = .user, .blocks = &.{.{ .tool_result = .{
            .call_id = "call_img_1",
            .parts = &parts,
        } }} },
    };
    const req: Request = .{ .model = "claude-sonnet-4-6", .messages = &msgs };

    // 1. Chat Completions (`flush_images`): synthetic user message carries [1] REF and [2] ACTUAL before each image_url.
    var chat_desc: Descriptor = .{ .id = "openai", .wire = .chat, .auth = .bearer, .base_url = "http://localhost" };
    chat_desc.quirks.images = .all;
    const chat_body = try adapter.body_alloc(gpa, &req, &chat_desc);
    defer gpa.free(chat_body);
    try testing.expect(contains(chat_body, "{\"type\":\"text\",\"text\":\"[1] REF\"},{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/png;base64,AAAA\"}}"));
    try testing.expect(contains(chat_body, "{\"type\":\"text\",\"text\":\"[2] ACTUAL\"},{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/webp;base64,BBBB\"}}"));

    // 2. Anthropic API & claude-subscription (`claude_code`): emits [1] REF + image, [2] ACTUAL + image.
    const anth_desc: Descriptor = .{ .id = "anthropic", .wire = .anthropic, .auth = .api_key_header, .base_url = "http://localhost" };
    const anth_body = try adapter.body_alloc(gpa, &req, &anth_desc);
    defer gpa.free(anth_body);
    try testing.expect(contains(anth_body, "{\"type\":\"text\",\"text\":\"[1] REF\"},{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/png\",\"data\":\"AAAA\"}}"));
    try testing.expect(contains(anth_body, "{\"type\":\"text\",\"text\":\"[2] ACTUAL\"},{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/webp\",\"data\":\"BBBB\"}}"));

    const sub_desc: Descriptor = .{
        .id = "claude-subscription",
        .wire = .anthropic,
        .auth = .subscription,
        .base_url = "http://localhost",
    };
    const sub_body = try adapter.body_alloc(gpa, &req, &sub_desc);
    defer gpa.free(sub_body);
    try testing.expect(contains(sub_body, "{\"type\":\"text\",\"text\":\"[1] REF\"},{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/png\",\"data\":\"AAAA\"}}"));
    try testing.expect(contains(sub_body, "{\"type\":\"text\",\"text\":\"[2] ACTUAL\"},{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/webp\",\"data\":\"BBBB\"}}"));

    // 3. Responses API: emits input_text [i] <label> before each input_image.
    const resp_desc: Descriptor = .{ .id = "openai", .wire = .responses, .auth = .bearer, .base_url = "http://localhost" };
    const resp_body = try adapter.body_alloc(gpa, &req, &resp_desc);
    defer gpa.free(resp_body);
    try testing.expect(contains(resp_body, "{\"type\":\"input_text\",\"text\":\"[1] REF\"},{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64,AAAA\"}"));
    try testing.expect(contains(resp_body, "{\"type\":\"input_text\",\"text\":\"[2] ACTUAL\"},{\"type\":\"input_image\",\"image_url\":\"data:image/webp;base64,BBBB\"}"));
}
