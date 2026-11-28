//! What the last request sent, by segment: the app's Payload list (`x-ymir/payload`).
//!
//! The breakdown is made from the request that went out: the tool schemas and the system text
//! are the pinned ones. Sizes are estimated tokens (bytes / 4). The provider's usage of the last
//! request that reported any sits beside the estimate.

const std = @import("std");
const types = @import("../providers/types.zig");
const fold = @import("fold.zig");
const codec = @import("../wire/codec.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// The segment kinds, in the wire's tokens.
pub const Kind = enum { tool, base, workdir, instructions, skill, conversation, tool_result };

const Group = enum { tools, system, messages };

fn group_of(kind: Kind) Group {
    return switch (kind) {
        .tool => .tools,
        .base, .workdir, .instructions => .system,
        .skill, .conversation, .tool_result => .messages,
    };
}

pub const Segment = struct {
    kind: Kind,
    /// The tool, or the instruction file's path; empty for the others.
    name: []const u8 = "",
    tokens: i64,
    /// The text changes between requests (the conversation).
    dynamic: bool = false,
};

/// The breakdown of the last request. `segments` and `why` belong to the owner.
pub const Last = struct {
    known: bool = false,
    /// `keep` when the pin was sent as it was; else why a fresh prefix went out.
    why: []const u8 = "cold",
    pinned: bool = false,
    ratio: f64 = 1,
    estimate: i64 = 0,
    usage: ?types.Usage = null,
    segments: []const Segment = &.{},
};

/// The answer when no request went out yet.
pub const NONE: Last = .{};

/// The open tag of an instruction file in the system tail (prompt.write_tail).
const INSTRUCTIONS_OPEN = "\n<project_instructions path=\"";
const INSTRUCTIONS_CLOSE = "\n</project_instructions>\n";

/// The segments of `request` in `arena`: groups in request order (tools, system, messages),
/// each sorted by size, then by name.
pub fn segments(
    arena: Allocator,
    request: *const types.Request,
    ratio: f64,
) error{OutOfMemory}![]Segment {
    var list: std.ArrayList(Segment) = .empty;
    for (request.tools) |tool| try add(
        arena,
        &list,
        .tool,
        tool.name,
        bytes_to_tokens(tool.name.len + tool.description.len + tool.schema.len),
        false,
    );
    try system_segments(arena, &list, request.system);
    for (request.messages) |*message| {
        if (message.blocks.len == 1 and message.blocks[0] == .skill_text) {
            const skill = message.blocks[0].skill_text;
            const name = if (skill.provenance.name.len > 0) skill.provenance.name else "?";
            const label = try arena.print("skill: {s}", .{name});
            try add(arena, &list, .skill, label, fold.tokens(message[0..1]), true);
            continue;
        }
        const kind: Kind = for (message.blocks) |block| {
            if (block == .tool_result) break .tool_result;
        } else .conversation;
        try add(arena, &list, kind, "", fold.tokens(message[0..1]), true);
    }
    for (list.items) |*segment| segment.tokens = fold.scale_tokens(segment.tokens, ratio);
    std.mem.sort(Segment, list.items, {}, before);
    return list.items;
}

/// The system text cut at its fixed parts: the head (base), the working folder and date line,
/// one segment per instruction file. Text after them (the policy and tooling blocks) is base.
fn system_segments(
    arena: Allocator,
    list: *std.ArrayList(Segment),
    system: types.System,
) error{OutOfMemory}!void {
    var base = system.head.len;
    var rest = system.tail;
    if (std.mem.find(u8, rest, "\nDate: ")) |date| {
        const end = if (std.mem.findScalarPos(u8, rest, date + 1, '\n')) |line_end|
            line_end + 1
        else
            rest.len;
        try add(arena, list, .workdir, "", bytes_to_tokens(end), false);
        rest = rest[end..];
    }
    while (std.mem.find(u8, rest, INSTRUCTIONS_OPEN)) |open| {
        base += open;
        const block = rest[open..];
        const close = std.mem.find(
            u8,
            block,
            INSTRUCTIONS_CLOSE,
        ) orelse block.len - INSTRUCTIONS_CLOSE.len;
        const length = @min(close + INSTRUCTIONS_CLOSE.len, block.len);
        const path_start = INSTRUCTIONS_OPEN.len;
        const path_end = std.mem.findScalarPos(u8, block, path_start, '"') orelse path_start;
        try add(
            arena,
            list,
            .instructions,
            block[path_start..path_end],
            bytes_to_tokens(length),
            false,
        );
        rest = block[length..];
    }
    base += rest.len;
    try add(arena, list, .base, "", bytes_to_tokens(base), false);
}

fn bytes_to_tokens(bytes: usize) i64 {
    return @intCast(bytes / 4);
}

/// Adds tokens to the row of `kind` and `name`, or a new row. A tool always has its row.
fn add(
    arena: Allocator,
    list: *std.ArrayList(Segment),
    kind: Kind,
    name: []const u8,
    tokens: i64,
    dynamic: bool,
) error{OutOfMemory}!void {
    if (tokens == 0 and kind != .tool) return;
    for (list.items) |*segment| {
        if (segment.kind == kind and std.mem.eql(u8, segment.name, name)) {
            segment.tokens += tokens;
            return;
        }
    }
    try list.append(arena, .{ .kind = kind, .name = name, .tokens = tokens, .dynamic = dynamic });
}

fn before(_: void, a: Segment, b: Segment) bool {
    const group_a = @backingInt(group_of(a.kind));
    const group_b = @backingInt(group_of(b.kind));
    if (group_a != group_b) return group_a < group_b;
    if (a.tokens != b.tokens) return a.tokens > b.tokens;
    return std.mem.lessThan(u8, a.name, b.name);
}

/// The sum of the segments' tokens.
pub fn estimate(list: []const Segment) i64 {
    var total: i64 = 0;
    for (list) |segment| total += segment.tokens;
    return total;
}

const Usage = struct {
    known: bool,
    input: u64 = 0,
    output: u64 = 0,
    cacheRead: u64 = 0,
    cacheWrite: u64 = 0,
};

const Row = struct {
    kind: Kind,
    name: []const u8,
    tokens: i64,
    dynamic: bool,
    pending: bool = false,
};

/// Writes `last` as the `x-ymir/payload` value.
pub fn write(w: *Writer, last: Last) codec.EncodeError!void {
    const usage: Usage = if (last.usage) |got| .{
        .known = true,
        .input = got.input,
        .output = got.output,
        .cacheRead = got.cache_read,
        .cacheWrite = got.cache_write,
    } else .{ .known = false };
    try w.print("{{\"known\":{},\"why\":", .{last.known});
    try codec.encode(w, last.why);
    try w.print(
        ",\"pinned\":{},\"ratio\":{d},\"estimate\":{d},\"usage\":",
        .{ last.pinned, last.ratio, last.estimate },
    );
    try codec.encode(w, usage);
    try w.writeAll(",\"segments\":[");
    for (last.segments, 0..) |segment, index| {
        if (index > 0) try w.writeByte(',');
        try codec.encode(w, Row{
            .kind = segment.kind,
            .name = segment.name,
            .tokens = segment.tokens,
            .dynamic = segment.dynamic,
        });
    }
    try w.writeAll("]}");
}

test "agent payload: the request's segments by group and size; instructions by path" {
    // reference: src/agent_core/payload_test.odin:62 (segment sums and group/size order).
    // reference: src/agent_core/payload.odin:149 (one row per instruction path).
    // The exact fixture and counts are Zig-specific.
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tools = [_]types.ToolSchema{
        .{ .name = "read", .description = "Read a file.", .schema = "{}" },
        .{
            .name = "bash",
            .description = "Run a shell command, with a long description.",
            .schema = "{\"type\":\"object\"}",
        },
    };
    const call = [_]types.Block{
        .{ .tool_call = .{ .id = "c1", .name = "bash", .args_json = "{\"command\":\"ls\"}" } },
    };
    const parts = [_]types.ResultPart{.{ .text = "a.txt b.txt c.txt d.txt e.txt f.txt" }};
    const result = [_]types.Block{.{ .tool_result = .{ .call_id = "c1", .parts = &parts } }};
    const prompt_blocks = [_]types.Block{.{ .text = "list the files, please" }};
    const messages = [_]types.Message{
        .{ .role = .user, .blocks = &prompt_blocks },
        .{ .role = .assistant, .blocks = &call },
        .{ .role = .user, .blocks = &result },
    };
    const request: types.Request = .{
        .model = "m",
        .system = .{
            .head = "You are ymir, a coding agent.\n",
            .tail = "Working directory: /p\nDate: 2026-11-21\n" ++
                "\n<project_instructions path=\"/p/AGENTS.md\">\nrule one\n</project_instruction" ++
                "s>\n" ++
                "\n<project_instructions path=\"/h/AGENTS.md\">\na much longer rule text " ++
                "here\n</project_instructions>\n" ++
                "<policy>deny rm</policy>\n",
        },
        .messages = &messages,
        .tools = &tools,
    };
    const list = try segments(arena, &request, 1);
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    for (list) |segment| try out.writer.print(
        "{t} {s} {d}{s}\n",
        .{ segment.kind, segment.name, segment.tokens, if (segment.dynamic) " dynamic" else "" },
    );
    try std.testing.expectEqualStrings(
        "tool bash 16\n" ++
            "tool read 4\n" ++
            "instructions /h/AGENTS.md 24\n" ++
            "instructions /p/AGENTS.md 19\n" ++
            "base  13\n" ++
            "workdir  9\n" ++
            "conversation  23 dynamic\n" ++
            "tool_result  12 dynamic\n",
        out.written(),
    );
    try std.testing.expectEqual(@as(i64, 120), estimate(list));
}

test "agent payload: the value names the usage and each segment; none before a request" {
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try write(&out.writer, NONE);
    try std.testing.expectEqualStrings("{\"known\":false,\"why\":\"cold\",\"pinned\":false," ++
        "\"ratio\":1,\"estimate\":0,\"usage\":{\"known\":false,\"input\":0,\"output\":0," ++
        "\"cacheRead\":0,\"cacheWrite\":0},\"segments\":[]}", out.written());
    out.clearRetainingCapacity();
    const rows = [_]Segment{.{ .kind = .tool, .name = "bash", .tokens = 3 }};
    try write(&out.writer, .{
        .known = true,
        .why = "keep",
        .pinned = true,
        .estimate = 3,
        .usage = .{ .input = 10, .output = 2 },
        .segments = &rows,
    });
    try std.testing.expectEqualStrings("{\"known\":true,\"why\":\"keep\",\"pinned\":true," ++
        "\"ratio\":1,\"estimate\":3,\"usage\":{\"known\":true,\"input\":10,\"output\":2," ++
        "\"cacheRead\":0,\"cacheWrite\":0},\"segments\":[{\"kind\":\"tool\",\"name\":\"bash\"," ++
        "\"tokens\":3,\"dynamic\":false,\"pending\":false}]}", out.written());
}
