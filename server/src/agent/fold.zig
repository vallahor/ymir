//! Folds: when the context grows past the trigger, the older messages become one summary note.
//! The summary request sees the folded span as text, each tool result cut to its head and tail.
//! The fold id names the span: FNV-1a 64 of its rendered text, so the same span gives the
//! same id in every run.

const std = @import("std");
const assert = std.debug.assert;
const types = @import("../providers/types.zig");
const files = @import("../harness/files.zig");
const AgentTool = @import("../codemode/agent_tool.zig");
const Allocator = std.mem.Allocator;

const Message = types.Message;
const Writer = std.Io.Writer;

/// The fold trigger in tokens when the model's window would allow more. A 1M window's bare
/// trigger (850K) would make every later call read too much.
pub const AT_DEFAULT_MAX: u64 = 180_000;
/// The share of the window where the fold triggers when the window is smaller.
pub const TRIGGER_PERCENT: u64 = 85;
/// The chars of a tool result's head and of its tail in the summary input.
pub const RESULT_CUT_CHARS: usize = 2_000;
/// The most bytes of the rendered span sent to the summary call.
pub const RENDER_BYTES_MAX: usize = 4 * 1024 * 1024;

pub const NOTE_PREFIX =
    "[ymir summary] The conversation before this point was compacted; this is its summary. " ++
    "Finished work and checks that passed stand: do not redo or rerun them unless you edit a " ++
    "file they cover. " ++
    "Continue the current task.\n\n";

pub const SUMMARY_PROMPT =
    \\Write a handoff note for the agent that continues this work once the conversation above leaves its context.
    \\That agent sees only this note and the newest messages, and it has the same tools. State the task in the
    \\user's words, what is done, the checks that passed, the files changed, what is in progress and the next
    \\steps. Keep exact names, paths, commands and numbers. Write no greeting.
;

/// The context size in tokens where the next request folds first. `at` (the `context`
/// setting's `at`; 0: not set) replaces the default; it stays at most the window's share.
pub fn trigger(window: u64, at: u64) u64 {
    const share = window * TRIGGER_PERCENT / 100;
    if (at > 0) return if (window == 0) at else @min(at, share);
    if (window == 0) return AT_DEFAULT_MAX;
    return @min(share, AT_DEFAULT_MAX);
}

pub fn due(context_tokens: u64, window: u64, at: u64) bool {
    return context_tokens > trigger(window, at);
}

/// Where the kept messages start: the newest step (the last assistant message and the results
/// after it) stays. 0: nothing to fold.
pub fn keep_from(messages: []const Message) usize {
    var index = messages.len;
    while (index > 0) {
        index -= 1;
        if (messages[index].role == .assistant) return index;
    }
    return 0;
}

/// FNV-1a 64 of the rendered span.
pub fn fold_id(rendered: []const u8) u64 {
    return std.hash.Fnv1a_64.hash(rendered);
}

/// The fold id as text: "v" and the low 48 bits in 12 hex digits.
pub fn id_text(buffer: *[13]u8, id: u64) []const u8 {
    return std.mem.print(buffer, "v{x:0>12}", .{id & 0xffff_ffff_ffff}) catch unreachable;
}

/// Writes `text`, or its first and last RESULT_CUT_CHARS chars with a cut line between them.
/// The cut never splits a UTF-8 sequence.
pub fn write_cut(w: *Writer, text: []const u8) Writer.Error!void {
    if (text.len <= 2 * RESULT_CUT_CHARS) return w.writeAll(text);
    var head = RESULT_CUT_CHARS;
    // A continuation byte is 10xxxxxx: step back to the start of its sequence (at most 3).
    var step: u8 = 0;
    while (step < 3 and head > 0 and text[head] & 0xC0 == 0x80) : (step += 1) head -= 1;
    var tail = text.len - RESULT_CUT_CHARS;
    step = 0;
    while (step < 3 and tail < text.len and text[tail] & 0xC0 == 0x80) : (step += 1) tail += 1;
    assert(head < tail);
    assert(tail <= text.len);
    try w.writeAll(text[0..head]);
    try w.print("\n[... {d} bytes cut ...]\n", .{tail - head});
    try w.writeAll(text[tail..]);
}

/// The span as plain text, one block per paragraph. `cut`: tool results are cut.
pub fn render(w: *Writer, messages: []const Message, cut: bool) Writer.Error!void {
    for (messages) |message| {
        for (message.blocks) |block| {
            switch (block) {
                .text => |text| try w.print("{t}: {s}\n\n", .{ message.role, text }),
                .thinking, .redacted_thinking, .image => {},
                .tool_call => |call| try w.print(
                    "tool call {s} {s}: {s}\n\n",
                    .{ call.id, call.name, call.args_json },
                ),
                .tool_result => |result| {
                    try w.print("tool result {s}{s}:\n", .{ result.call_id, if (result.is_error)
                        " (error)"
                    else
                        "" });
                    for (result.parts) |part| switch (part) {
                        .text => |text| if (cut) try write_cut(w, text) else try w.writeAll(text),
                        .image => try w.writeAll("[image]"),
                    };
                    try w.writeAll("\n\n");
                },
            }
        }
    }
}

// The codemode digest. A fold note ends with the codemode work of the folded span: the scripts
// with the most nested calls and the harness errors that a later script fixed, so the agent after
// the fold reuses what worked and does not repeat a slip. Code builds it from the messages, not
// the summary call. The next fold cuts the block from the previous note (codemode_cut); its items
// fill only the slots that the new span leaves free.

pub const CODEMODE_HEAD = "[codemode] your scripts before this fold:";
/// The most bytes of the block.
pub const CODEMODE_MAX: usize = 1024;
/// The scripts kept.
pub const CODEMODE_SCRIPTS: usize = 3;
/// The most bytes of a script, cut on whole lines.
pub const CODEMODE_SCRIPT_MAX: usize = 300;
/// A script with fewer nested calls is not kept.
pub const CODEMODE_MIN_CALLS: u32 = 3;
/// The errors kept.
pub const CODEMODE_ERRORS: usize = 3;
/// The most bytes of an error line.
pub const CODEMODE_ERROR_MAX: usize = 200;

/// A script's line; its code follows, each line indented by SCRIPT_INDENT.
const SCRIPT_ITEM = "- {d} calls:";
const SCRIPT_INDENT = "  ";
const ERROR_ITEM = "- fixed: ";
const CUT_MARK = "…";

/// The errors of the harness itself (a script's slip), not the project's build or test failures.
const HARNESS_ERRORS = [_][]const u8{
    "unknown field",
    "missing required field",
    "; fields: ",
    "attempt to call a nil value",
    "bad regex",
    "no such column",
};

/// The nested calls of a codemode result, by call id.
pub const Calls = std.StringHashMapUnmanaged(u32);
/// The most codemode results whose counts wait for a fold.
pub const CALLS_KEPT_MAX: u32 = 4096;

pub const Script = struct {
    calls: u32,
    /// Cut to CODEMODE_SCRIPT_MAX.
    code: []const u8,
};

pub const Digest = struct {
    scripts: []const Script = &.{},
    errors: []const []const u8 = &.{},
};

/// The digest block of `span`, with the items of `prev` in the slots that the span leaves free.
/// "" when there is none.
pub fn codemode_digest(
    arena: Allocator,
    span: []const Message,
    calls: *const Calls,
    prev: Digest,
) Allocator.Error![]const u8 {
    var scripts: std.ArrayList(Script) = .empty;
    var errors: std.ArrayList([]const u8) = .empty;
    // The errors that no working script followed yet.
    var pending: std.ArrayList([]const u8) = .empty;
    for (span, 0..) |message, index| {
        if (message.role != .assistant) continue;
        for (message.blocks) |block| {
            if (block != .tool_call or !std.mem.eql(u8, block.tool_call.name, AgentTool.NAME))
                continue;
            const result = result_of(span[index + 1 ..], block.tool_call.id) orelse continue;
            if (result.is_error) {
                const failure = try harness_error(arena, result);
                if (failure.len > 0 and !has(pending.items, failure) and
                    !has(errors.items, failure))
                    try pending.append(arena, failure);
                continue;
            }
            for (pending.items) |failure|
                if (!has(errors.items, failure)) try errors.append(arena, failure);
            pending.clearRetainingCapacity();
            const count = calls.get(block.tool_call.id) orelse 0;
            if (count >= CODEMODE_MIN_CALLS) try scripts.append(
                arena,
                .{ .calls = count, .code = try script_cut(
                    arena,
                    code_of(arena, block.tool_call.args_json),
                ) },
            );
        }
    }
    // The most calls first; equal ones in span order (insertion sort is stable).
    std.sort.insertion(Script, scripts.items, {}, more_calls);
    scripts.shrinkRetainingCapacity(@min(scripts.items.len, CODEMODE_SCRIPTS));
    errors.shrinkRetainingCapacity(@min(errors.items.len, CODEMODE_ERRORS));
    for (prev.scripts) |script| {
        if (scripts.items.len >= CODEMODE_SCRIPTS or script.code.len == 0) continue;
        const dup = for (scripts.items) |kept| {
            if (std.mem.eql(u8, kept.code, script.code)) break true;
        } else false;
        if (!dup) try scripts.append(arena, script);
    }
    for (prev.errors) |failure| {
        if (errors.items.len < CODEMODE_ERRORS and !has(errors.items, failure))
            try errors.append(arena, failure);
    }
    // Under the cap: the errors (short) first, then the scripts in order of calls.
    var left = CODEMODE_MAX - CODEMODE_HEAD.len;
    var error_lines: std.ArrayList([]const u8) = .empty;
    for (errors.items) |failure| {
        const line = try std.mem.concat(arena, u8, &.{ "\n", ERROR_ITEM, failure });
        if (line.len > left) continue;
        left -= line.len;
        try error_lines.append(arena, line);
    }
    var script_items: std.ArrayList([]const u8) = .empty;
    for (scripts.items) |script| {
        var item: std.ArrayList(u8) = .empty;
        try item.print(arena, "\n" ++ SCRIPT_ITEM, .{script.calls});
        var lines = std.mem.splitScalar(u8, script.code, '\n');
        while (lines.next()) |line| try item.print(arena, "\n" ++ SCRIPT_INDENT ++ "{s}", .{line});
        if (item.items.len > left) continue;
        left -= item.items.len;
        try script_items.append(arena, item.items);
    }
    if (error_lines.items.len == 0 and script_items.items.len == 0) return "";
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, CODEMODE_HEAD);
    for (script_items.items) |item| try out.appendSlice(arena, item);
    for (error_lines.items) |line| try out.appendSlice(arena, line);
    return out.items;
}

pub const Cut = struct {
    rest: []const u8,
    prev: Digest,
};

/// The head of the backlog block: a fold note ends with the project's approved items and open
/// questions when it has any (workers/backlog.zig), before the codemode digest.
pub const BACKLOG_HEAD = "[ymir backlog] The project's backlog: an answer here is the user's " ++
    "and stands; do not ask it again.";

/// The lines of the backlog block now; "" when the project has none. The text lives in `arena`.
pub const BlockSource = struct {
    context: *anyopaque,
    block: *const fn (context: *anyopaque, arena: Allocator) Allocator.Error![]const u8,
};

/// `text` without the backlog block (from its head to the first empty line or the end), trimmed:
/// each fold writes the block again from the rows, never from a summary.
pub fn backlog_cut(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const at = std.mem.find(u8, text, BACKLOG_HEAD) orelse return text;
    const after = text[at..];
    const tail = if (std.mem.find(u8, after, "\n\n")) |end| after[end..] else "";
    return std.mem.trim(u8, try std.mem.concat(arena, u8, &.{ text[0..at], tail }), " \t\r\n");
}

/// `text` without the digest block (from its head to the first empty line or the end), trimmed,
/// and the block's items.
pub fn codemode_cut(arena: Allocator, text: []const u8) Allocator.Error!Cut {
    const at = std.mem.find(u8, text, CODEMODE_HEAD) orelse return .{ .rest = text, .prev = .{} };
    var block = text[at + CODEMODE_HEAD.len ..];
    const end = std.mem.find(u8, block, "\n\n");
    const tail = if (end) |e| block[e..] else "";
    if (end) |e| block = block[0..e];
    var scripts: std.ArrayList(Script) = .empty;
    var errors: std.ArrayList([]const u8) = .empty;
    var code: std.ArrayList(u8) = .empty;
    var current: ?usize = null;
    var lines = std.mem.splitScalar(u8, block, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, SCRIPT_INDENT) and current != null) {
            if (code.items.len > 0) try code.append(arena, '\n');
            try code.appendSlice(arena, line[SCRIPT_INDENT.len..]);
        } else if (std.mem.startsWith(u8, line, ERROR_ITEM)) {
            try flush_code(arena, scripts.items, current, &code);
            current = null;
            try errors.append(arena, line[ERROR_ITEM.len..]);
        } else if (std.mem.startsWith(u8, line, "- ")) {
            try flush_code(arena, scripts.items, current, &code);
            var fields = std.mem.tokenizeAny(u8, line, " \t");
            _ = fields.next();
            const count = std.fmt.parseInt(u32, fields.next() orelse "", 10) catch 0;
            try scripts.append(arena, .{ .calls = count, .code = "" });
            current = scripts.items.len - 1;
        }
    }
    if (current) |index| assert(index < scripts.items.len);
    try flush_code(arena, scripts.items, current, &code);
    const head = std.mem.trimEnd(u8, text[0..at], " \t\r\n");
    const rest = std.mem.trim(u8, try std.mem.concat(arena, u8, &.{ head, tail }), " \t\r\n");
    return .{ .rest = rest, .prev = .{ .scripts = scripts.items, .errors = errors.items } };
}

fn flush_code(
    arena: Allocator,
    scripts: []Script,
    current: ?usize,
    code: *std.ArrayList(u8),
) Allocator.Error!void {
    if (current) |index| scripts[index].code = try arena.dupe(u8, code.items);
    code.clearRetainingCapacity();
}

fn more_calls(_: void, a: Script, b: Script) bool {
    return a.calls > b.calls;
}

fn has(items: []const []const u8, text: []const u8) bool {
    for (items) |item| if (std.mem.eql(u8, item, text)) return true;
    return false;
}

/// The result of call `id` in the messages after its call, up to the next prompt.
fn result_of(after: []const Message, id: []const u8) ?types.ToolResult {
    for (after) |message| {
        var results = false;
        for (message.blocks) |block| {
            if (block != .tool_result) continue;
            results = true;
            if (std.mem.eql(u8, block.tool_result.call_id, id)) return block.tool_result;
        }
        if (message.role == .user and !results) return null;
    }
    return null;
}

/// The script's code: the `code` argument, "" when the arguments do not parse.
fn code_of(arena: Allocator, args_json: []const u8) []const u8 {
    const Args = struct { code: []const u8 = "" };
    const args = std.json.parseFromSliceLeaky(
        Args,
        arena,
        args_json,
        .{ .ignore_unknown_fields = true },
    ) catch return "";
    return args.code;
}

/// The first line of a codemode error when the harness raised it (HARNESS_ERRORS), without its
/// location; else "".
fn harness_error(arena: Allocator, result: types.ToolResult) Allocator.Error![]const u8 {
    var joined: std.ArrayList(u8) = .empty;
    for (result.parts) |part| if (part == .text) try joined.appendSlice(arena, part.text);
    const text = joined.items;
    var body: []const u8 = "";
    for ([_][]const u8{ "[script error]\n", "[tool error: " }) |head| {
        const at = std.mem.find(u8, text, head) orelse continue;
        body = text[at + head.len ..];
        // A command's own failure.
        if (std.mem.startsWith(u8, body, "bash]")) return "";
        if (head[1] == 't') {
            const newline = std.mem.findScalar(u8, body, '\n');
            body = if (newline) |n| body[n + 1 ..] else "";
        }
        break;
    }
    if (std.mem.findScalar(u8, body, '\n')) |n| body = body[0..n];
    // [string "codemode"]:12: msg
    if (std.mem.startsWith(u8, body, "[string \"")) {
        if (std.mem.find(u8, body, "\"]:")) |q| {
            const after = body[q + 3 ..];
            var digits: usize = 0;
            while (digits < after.len and std.ascii.isDigit(after[digits])) digits += 1;
            if (std.mem.startsWith(u8, after[digits..], ": ")) body = after[digits + 2 ..];
        }
    }
    body = std.mem.trim(u8, body, " \t\r\n");
    for (HARNESS_ERRORS) |key| {
        if (std.mem.find(u8, body, key) != null) return files.utf8_prefix(body, CODEMODE_ERROR_MAX);
    }
    return "";
}

/// `code` without empty lines, cut to CODEMODE_SCRIPT_MAX bytes on whole lines, with a CUT_MARK
/// line when cut. A first line over the cap is cut itself.
fn script_cut(arena: Allocator, code: []const u8) Allocator.Error![]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var iterator = std.mem.splitScalar(u8, std.mem.trim(u8, code, " \t\r\n"), '\n');
    while (iterator.next()) |line| {
        if (std.mem.trim(u8, line, " \t\r").len == 0) continue;
        try lines.append(arena, std.mem.trimEnd(u8, line, " \t\r"));
    }
    const whole = try std.mem.join(arena, "\n", lines.items);
    if (whole.len <= CODEMODE_SCRIPT_MAX) return whole;
    const room = CODEMODE_SCRIPT_MAX - CUT_MARK.len - 1;
    var out: std.ArrayList(u8) = .empty;
    for (lines.items) |line| {
        if (out.items.len + line.len + 1 > room) {
            if (out.items.len == 0)
                try out.print(arena, "{s}\n", .{files.utf8_prefix(line, room - 1)});
            break;
        }
        try out.print(arena, "{s}\n", .{line});
    }
    assert(out.items.len <= room);
    try out.appendSlice(arena, CUT_MARK);
    assert(out.items.len <= CODEMODE_SCRIPT_MAX);
    return out.items;
}

const testing = std.testing;

test "agent fold: trigger, kept step, id and the head and tail cut" {
    try testing.expectEqual(AT_DEFAULT_MAX, trigger(1_000_000, 0));
    try testing.expectEqual(@as(u64, 170_000), trigger(200_000, 0));
    try testing.expect(due(180_001, 0, 0));
    try testing.expect(!due(180_000, 0, 0));
    // A set `at` replaces the default, also past AT_DEFAULT_MAX, and stays under the share.
    try testing.expectEqual(@as(u64, 24_000), trigger(200_000, 24_000));
    try testing.expectEqual(@as(u64, 500_000), trigger(1_000_000, 500_000));
    try testing.expectEqual(@as(u64, 170_000), trigger(200_000, 900_000));
    try testing.expectEqual(@as(u64, 24_000), trigger(0, 24_000));
    try testing.expect(due(24_001, 200_000, 24_000));
    try testing.expect(!due(24_000, 200_000, 24_000));

    const call = [_]types.Block{
        .{ .tool_call = .{ .id = "c1", .name = "bash", .args_json = "{}" } },
    };
    const messages = [_]Message{
        .{ .role = .user, .blocks = &.{.{ .text = "go" }} },
        .{ .role = .assistant, .blocks = &.{.{ .text = "a" }} },
        .{ .role = .assistant, .blocks = &call },
        .{ .role = .user, .blocks = &.{.{ .text = "r" }} },
    };
    try testing.expectEqual(@as(usize, 2), keep_from(&messages));
    try testing.expectEqual(@as(usize, 0), keep_from(messages[0..1]));

    // FNV-1a 64 of "a" is af63dc4c8601ec8c.
    try testing.expectEqual(@as(u64, 0xaf63dc4c8601ec8c), fold_id("a"));
    var id_buffer: [13]u8 = undefined;
    try testing.expectEqualStrings("vdc4c8601ec8c", id_text(&id_buffer, fold_id("a")));

    var big: [5_000]u8 = undefined;
    @memset(&big, 'x');
    big[0] = 'H';
    big[big.len - 1] = 'T';
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try write_cut(&out.writer, &big);
    const cut = out.written();
    try testing.expect(cut[0] == 'H' and cut[cut.len - 1] == 'T');
    try testing.expect(std.mem.find(u8, cut, "[... 1000 bytes cut ...]") != null);
    try testing.expectEqual(@as(usize, 4_000 + "\n[... 1000 bytes cut ...]\n".len), cut.len);
}

const UNKNOWN = "[script error]\n[string \"codemode\"]:1: tests: unknown field verbose; fields: " ++
    "packages, names, seconds\nhint: x";

/// A span of codemode calls and their results.
const Span = struct {
    arena: Allocator,
    messages: std.ArrayList(Message) = .empty,
    calls: Calls = .empty,

    fn add(
        span: *Span,
        id: []const u8,
        code: []const u8,
        count: u32,
        failed: bool,
        out: []const u8,
    ) !void {
        const call = try span.arena.alloc(types.Block, 1);
        call[0] = .{ .tool_call = .{
            .id = id,
            .name = AgentTool.NAME,
            .args_json = try std.json.Stringify.valueAlloc(span.arena, .{ .code = code }, .{}),
        } };
        const parts = try span.arena.alloc(types.ResultPart, 1);
        parts[0] = .{ .text = out };
        const result = try span.arena.alloc(types.Block, 1);
        result[0] = .{ .tool_result = .{ .call_id = id, .parts = parts, .is_error = failed } };
        try span.messages.append(span.arena, .{ .role = .assistant, .blocks = call });
        try span.messages.append(span.arena, .{ .role = .user, .blocks = result });
        try span.calls.put(span.arena, id, count);
    }
};

test "agent fold: the codemode digest keeps the scripts with the most calls and the harness errors a script fixed" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var span: Span = .{ .arena = arena };
    var long: std.ArrayList(u8) = .empty;
    for (0..40) |index| try long.print(arena, "text(tools.read{{path=\"f{d}\"}})\n", .{index});
    try span.add("c1", "a()\nb()", 5, false, "ok");
    try span.add("c2", "one()", 1, false, "ok");
    try span.add("c3", "tests{packages={'p'}, verbose=true}", 0, true, UNKNOWN);
    try span.add("c4", "tests{packages={'p'}, verbose=1}", 0, true, UNKNOWN);
    try span.add(
        "c5",
        "tools.bash{command='make'}",
        1,
        true,
        "[tool error: bash]\nFAIL: no such column; fields: x\n[exit 1 · 3 ms]",
    );
    try span.add("c6", "x()\n\n\ny()", 8, false, "ok");
    try span.add("c7", long.items, 4, false, "ok");
    try span.add("c8", "c()", 3, false, "ok");
    try span.add(
        "c9",
        "grep{x=1}",
        0,
        true,
        "[script error]\n[string \"codemode\"]:1: attempt to call a nil value (global 'grep')",
    );
    const got = try codemode_digest(arena, span.messages.items, &span.calls, .{});
    try testing.expect(got.len <= CODEMODE_MAX);
    // The most calls first; empty lines go.
    try testing.expect(std.mem.startsWith(u8, got, CODEMODE_HEAD ++ "\n- 8 calls:\n  x()\n  " ++
        "y()\n- 5 calls:\n  a()\n  b()\n- 4 calls:\n  text(tools.read{path=\"f0\"})\n"));
    // A slip fixed by a later script, once.
    try testing.expect(std.mem.endsWith(
        u8,
        got,
        "\n  …\n- fixed: tests: unknown field verbose; fields: packages, names, seconds",
    ));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, got, "- fixed: "));
    // The 4th script, a script under 3 calls, a slip not fixed and a command's failure stay out.
    for ([_][]const u8{ "c()", "one()", "grep", "no such column" }) |gone|
        try testing.expect(std.mem.find(u8, got, gone) == null);
    // The long script: whole lines, under its cap.
    const start = std.mem.find(u8, got, "- 4 calls:\n").? + "- 4 calls:\n".len;
    const long_item = got[start..std.mem.find(u8, got, "- fixed").?];
    try testing.expect(long_item.len <= CODEMODE_SCRIPT_MAX + 40);
    try testing.expectEqual(
        std.mem.count(u8, long_item, "\n") - 1,
        std.mem.count(u8, long_item, "})\n"),
    );

    // Nothing to keep: no block, no head.
    try testing.expectEqualStrings("", try codemode_digest(arena, &.{}, &span.calls, .{}));
    try testing.expectEqualStrings(
        "",
        try codemode_digest(arena, span.messages.items[2..10], &span.calls, .{}),
    );

    // The cut: the text around it and the items back; a block from them alone is the same.
    const cut = try codemode_cut(
        arena,
        try std.mem.concat(arena, u8, &.{ "before\n\n", got, "\n\nafter" }),
    );
    try testing.expectEqualStrings("before\n\nafter", cut.rest);
    try testing.expectEqual(@as(usize, 3), cut.prev.scripts.len);
    try testing.expectEqual(@as(usize, 1), cut.prev.errors.len);
    try testing.expectEqualStrings(got, try codemode_digest(arena, &.{}, &span.calls, cut.prev));
    try testing.expectEqualStrings(
        "no block here",
        (try codemode_cut(arena, "no block here")).rest,
    );

    // A new span's items come first; the previous ones fill the free slots.
    var newer: Span = .{ .arena = arena };
    try newer.add("n1", "fresh()", 20, false, "ok");
    const mixed = try codemode_digest(arena, newer.messages.items, &newer.calls, cut.prev);
    try testing.expect(std.mem.startsWith(u8, mixed, CODEMODE_HEAD ++
        "\n- 20 calls:\n  fresh()\n- 8 calls:\n  x()\n  y()\n- 5 calls:"));
    try testing.expect(std.mem.find(u8, mixed, "- 4 calls") == null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, mixed, "- fixed: "));
}
