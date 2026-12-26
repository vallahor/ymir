//! The history's rows in session.db `agent_message` (`n`, `at`, `data`, `ctx_window`). Each
//! row's `data` is one message in pi's message JSON, the shape that the app and the transcript
//! readers read: `{"role":"user"|"assistant"|"toolResult","content":[...],...,"timestamp":T,
//! "ymirNotice":B}`.
//!
//! A user message of the history holds the results of the calls and the texts after them; pi
//! keeps each result as a `toolResult` message of its own. So a user message becomes one row per
//! result and one `user` row per run of texts and images, and a text added later to the last
//! user message is one more row. The load joins them again: rows in the user role (`user` and
//! `toolResult`) after one another are one history message, unless a row has
//! `"ymirApart":true` (a new user message right after a user message). `"ymirUserItem"` names the
//! session and the user item of an input: `runner/queue.zig` reads it, the history does not.
//!
//! A fold writes one row: the summary note with `"ymirFoldKeep":N`, the first row of the kept
//! messages. The history after the fold is the note, then the rows from N on that are not fold
//! notes. So the load reads from the newest row back to the kept rows of the last fold only:
//! the rows that a fold took out are never read again.

const std = @import("std");
const assert = std.debug.assert;
const types = @import("../providers/types.zig");
const block_json = @import("../providers/block_json.zig");
const codec = @import("../wire/codec.zig");
const scan = @import("../wire/scan.zig");
const telemetry = @import("../telemetry.zig");
const prompt = @import("prompt.zig");
const cache_watch = @import("cache_watch.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Message = types.Message;
const Block = types.Block;

/// The most rows that one load reads.
pub const ROWS_MAX: u32 = 1_000_000;
/// The most row bytes that one load reads.
pub const LOAD_BYTES_MAX: u64 = 512 << 20;
/// The kept part of a fold whose kept messages have no stored row: the load stops at the note.
pub const KEEP_NONE: i64 = std.math.maxInt(i64);

/// Takes the rows of one load, the newest first. False: no more rows are needed.
pub const Visit = struct {
    context: *anyopaque,
    row_fn: *const fn (context: *anyopaque, n: i64, data: []const u8) bool,

    pub fn row(visit: Visit, n: i64, data: []const u8) bool {
        return visit.row_fn(visit.context, n, data);
    }
};

/// Where the history's rows live between processes. `none`: in memory only.
pub const Log = struct {
    context: ?*anyopaque = null,
    /// Stores one row; returns its `n`, or null when the row was not stored. `ctx_window`: the
    /// model's context window for an answer, 0 for the other rows.
    append_fn: ?*const fn (
        context: ?*anyopaque,
        at_ms: i64,
        data: []const u8,
        ctx_window: u64,
    ) ?i64 = null,
    /// Only the session store has a provider request journal. It owns `context`.
    request_sink: enum { none, session } = .none,
    /// Gives the rows to `visit` from the newest back until it returns false. A missing table
    /// has no rows.
    newest_fn: ?*const fn (context: ?*anyopaque, visit: Visit) error{LogFailed}!void = null,
    /// Gives the skill marks only, oldest first, including those before the last fold.
    skills_fn: ?*const fn (context: ?*anyopaque, visit: Visit) error{LogFailed}!void = null,

    pub const none: Log = .{};

    pub fn record_request(log: Log, kind: types.RequestKind, time: types.RequestTime) void {
        switch (log.request_sink) {
            .none => {},
            .session => {
                const store: *@import("../runner/message_log.zig") =
                    @ptrCast(@alignCast(log.context.?));
                store.record_request(kind, time);
            },
        }
    }
};

/// What a row records beyond the message.
pub const Mark = struct {
    /// A new user message right after a user message.
    apart: bool = false,
    /// A text of ymir (the policy notice), not of the user.
    notice: bool = false,
    /// A fold's note: the first row of the kept messages.
    fold_keep: ?i64 = null,
    fold_bare: u32 = 0,
    fold_cache_row: ?i64 = null,
    context_ratio: ?f64 = null,
    fold_skills: []const types.FoldSkill = &.{},
    answer: ?AnswerUsage = null,
    at_ms: ?i64 = null,
    /// The user item of this input, for a runner that died before it published the item.
    user_item: ?UserItem = null,

    /// A fork copies the rows and keeps their ids: the session tells whose item it is.
    pub const UserItem = struct { session: []const u8, id: []const u8 };
};

/// Usage and identity of one provider answer, not the totals of the turn.
pub const AnswerUsage = struct {
    model: []const u8,
    usage: types.Usage,
    cost: telemetry.Cost,
    stop: ?types.StopReason,
    request_time: ?types.RequestTime = null,
    /// Why the request's cached prefix changed.
    cache_why: cache_watch.Why = .{},
    /// Thinking/reasoning tokens when reported by the backend.
    thinking: ?u64 = null,
    /// When true, usage fields not reported by the backend are written as JSON `null` instead
    /// of `0`. Native runs keep `false` so existing native rows stay byte-identical.
    null_unreported: bool = false,
};

/// The rows of `message`, in `arena`. `calls`: the assistant message before it, whose calls
/// name the results.
pub fn rows_of(
    arena: Allocator,
    message: Message,
    calls: ?Message,
    mark: Mark,
    at_ms: i64,
) error{OutOfMemory}![]const []const u8 {
    var rows: std.ArrayList([]const u8) = .empty;
    if (message.role == .assistant) {
        var out: Writer.Allocating = .init(arena);
        write_assistant(&out.writer, message.blocks, mark, at_ms) catch return error.OutOfMemory;
        try rows.append(arena, out.written());
        return rows.items;
    }
    const blocks = message.blocks;
    var index: usize = 0;
    while (index < blocks.len) {
        // Only the first row starts the message or holds the fold's mark.
        var row_mark = mark;
        if (index > 0) {
            row_mark.apart = false;
            row_mark.fold_keep = null;
            row_mark.user_item = null;
        }
        var out: Writer.Allocating = .init(arena);
        if (blocks[index] == .tool_result) {
            const result = blocks[index].tool_result;
            row_mark.notice = false;
            write_result(
                &out.writer,
                result,
                name_of(calls, result.call_id),
                row_mark,
                at_ms,
            ) catch return error.OutOfMemory;
            index += 1;
        } else {
            var end = index;
            while (end < blocks.len and blocks[end] != .tool_result) end += 1;
            write_user(
                &out.writer,
                blocks[index..end],
                row_mark,
                at_ms,
            ) catch return error.OutOfMemory;
            index = end;
        }
        try rows.append(arena, out.written());
    }
    if (blocks.len == 0) {
        // A user message with no block keeps its place.
        var out: Writer.Allocating = .init(arena);
        write_user(&out.writer, &.{}, mark, at_ms) catch return error.OutOfMemory;
        try rows.append(arena, out.written());
    }
    return rows.items;
}

fn name_of(calls: ?Message, id: []const u8) []const u8 {
    const message = calls orelse return "";
    for (message.blocks) |block| {
        if (block == .tool_call and std.mem.eql(u8, block.tool_call.id, id))
            return block.tool_call.name;
    }
    return "";
}

fn write_assistant(w: *Writer, blocks: []const Block, mark: Mark, at_ms: i64) Writer.Error!void {
    try w.writeAll("{\"role\":\"assistant\",\"content\":[");
    var first = true;
    for (blocks) |block| {
        // An answer holds no result; the results go in the user role.
        if (block == .tool_result) continue;
        if (!first) try w.writeByte(',');
        first = false;
        try write_block(w, block);
    }
    try w.writeByte(']');
    if (mark.answer) |*answer| try write_answer_usage(w, answer);
    try write_tail(w, mark, at_ms);
}

fn write_answer_usage(w: *Writer, answer: *const AnswerUsage) Writer.Error!void {
    if (answer.stop) |stop| {
        const reason = switch (stop) {
            .end_turn => "stop",
            .tool_use => "toolUse",
            .length => "length",
            .cancelled => "aborted",
        };
        try w.writeAll(",\"stopReason\":");
        try codec.write_string(w, reason);
    }
    try w.writeAll(",\"model\":");
    try codec.write_string(w, answer.model);
    const usage = answer.usage;
    const null_missing = answer.null_unreported;
    try w.writeAll(",\"usage\":{\"input\":");
    try write_usage_count(w, usage.input, usage.reported.input, null_missing);
    try w.writeAll(",\"output\":");
    try write_usage_count(w, usage.output, usage.reported.output, null_missing);
    try w.writeAll(",\"cacheRead\":");
    try write_usage_count(w, usage.cache_read, usage.reported.cache_read, null_missing);
    try w.writeAll(",\"cacheWrite\":");
    try write_usage_count(w, usage.cache_write, usage.reported.cache_write, null_missing);
    if (usage.cache_write_1h > 0) try w.print(",\"cacheWrite1h\":{d}", .{usage.cache_write_1h});
    if (answer.thinking) |thought| {
        try w.print(",\"thinking\":{d}", .{thought});
    } else if (null_missing) {
        try w.writeAll(",\"thinking\":null");
    }
    // `cost.total` holds the reported amount. An estimate is separate from that amount.
    const reported = if (answer.cost == .reported) answer.cost.reported else 0;
    const estimated = if (answer.cost == .estimated) answer.cost.estimated else 0;
    try w.print(
        ",\"costAccounting\":{{\"reported\":{d:.9},\"estimated\":{d:.9},\"known\":{d}," ++
            "\"estimates\":{d},\"unknown\":{d}}},\"cost\":{{\"total\":{d:.9}}}}}",
        .{
            reported,
            estimated,
            @intFromBool(answer.cost == .reported),
            @intFromBool(answer.cost == .estimated),
            @intFromBool(answer.cost == .unknown),
            reported,
        },
    );
    if (answer.request_time) |time| {
        try w.print(",\"request_start_ms\":{d},\"request_end_ms\":{d}", .{
            time.request_start_ms, time.request_end_ms,
        });
        if (time.first_token_ms) |ms| {
            try w.print(",\"first_token_ms\":{d}", .{ms});
        } else if (null_missing) {
            try w.writeAll(",\"first_token_ms\":null");
        }
    }
    const why = answer.cache_why;
    if (why.cause != .none) {
        try w.print(",\"cacheWhy\":\"{s}\"", .{why.cause.name()});
        if (why.bytes > 0) try w.print(",\"cacheWhyBytes\":{d}", .{why.bytes});
    }
}

fn write_usage_count(
    w: *Writer,
    value: u64,
    was_reported: bool,
    null_missing: bool,
) Writer.Error!void {
    if (was_reported or !null_missing) {
        try w.print("{d}", .{value});
    } else {
        try w.writeAll("null");
    }
}

fn write_user(w: *Writer, blocks: []const Block, mark: Mark, at_ms: i64) Writer.Error!void {
    try w.writeAll("{\"role\":\"user\",\"content\":[");
    for (blocks, 0..) |block, index| {
        assert(block != .tool_result);
        if (index > 0) try w.writeByte(',');
        try write_block(w, block);
    }
    try w.writeByte(']');
    try write_tail(w, mark, at_ms);
}

fn write_result(
    w: *Writer,
    result: types.ToolResult,
    name: []const u8,
    mark: Mark,
    at_ms: i64,
) Writer.Error!void {
    try w.writeAll("{\"role\":\"toolResult\",\"content\":[");
    for (result.parts, 0..) |part, index| {
        if (index > 0) try w.writeByte(',');
        switch (part) {
            .text => |text| try write_text(w, text),
            .image => |image| try write_image(w, image),
        }
    }
    try w.writeAll("],\"toolCallId\":");
    try codec.write_string(w, result.call_id);
    try w.writeAll(",\"toolName\":");
    try codec.write_string(w, name);
    try w.writeAll(if (result.is_error) ",\"isError\":true" else ",\"isError\":false");
    if (result.details.len > 0) {
        try w.writeAll(",\"details\":");
        try w.writeAll(result.details);
    }
    if (result.ops.len > 0 or result.ops_dropped > 0) {
        assert(result.ops.len <= types.NestedOp.COUNT_MAX);
        try w.writeAll(",\"ops\":[");
        for (result.ops, 0..) |op, i| {
            if (i > 0) try w.writeByte(',');
            try w.print("{{\"tool\":\"{s}\",\"outcome\":\"{t}\",\"duration_ms\":{d}," ++
                "\"bytes_in\":{d},\"bytes_out\":{d}}}", .{
                op.tool.name(), op.outcome, op.duration_ms, op.bytes_in, op.bytes_out,
            });
        }
        try w.print("],\"ops_dropped\":{d}", .{result.ops_dropped});
    }
    if (result.script_calls > 0) try w.print(",\"ymirScriptCalls\":{d}", .{result.script_calls});
    if (result.refused) try w.writeAll(",\"ymirRefused\":true");
    if (result.file_calls.len > 0) {
        try w.writeAll(",\"ymirFileCalls\":[");
        for (result.file_calls, 0..) |block, index| {
            if (index > 0) try w.writeByte(',');
            assert(block == .tool_call);
            try write_block(w, block);
        }
        try w.writeByte(']');
    }
    try write_tail(w, mark, result.completed_ms orelse at_ms);
}

fn write_tail(w: *Writer, mark: Mark, at_ms: i64) Writer.Error!void {
    if (mark.apart) try w.writeAll(",\"ymirApart\":true");
    if (mark.fold_keep) |keep| try w.print(",\"ymirFoldKeep\":{d}", .{keep});
    if (mark.fold_bare > 0) try w.print(",\"ymirFoldBare\":{d}", .{mark.fold_bare});
    if (mark.fold_cache_row) |row| try w.print(",\"ymirFoldCacheRow\":{d}", .{row});
    if (mark.context_ratio) |ratio| try w.print(",\"ymirContextRatio\":{d}", .{ratio});
    if (mark.fold_skills.len > 0) {
        try w.writeAll(",\"ymirFoldSkills\":[");
        for (mark.fold_skills, 0..) |skill, index| {
            if (index > 0) try w.writeByte(',');
            try w.print("[{d},", .{skill.row});
            try write_block(w, skill.block);
            try w.writeByte(']');
        }
        try w.writeByte(']');
    }
    if (mark.user_item) |item| {
        try w.writeAll(",\"ymirUserItem\":{\"session\":");
        try codec.write_string(w, item.session);
        try w.writeAll(",\"id\":");
        try codec.write_string(w, item.id);
        try w.writeByte('}');
    }
    try w.print(",\"timestamp\":{d},\"ymirNotice\":{s}}}", .{ at_ms, if (mark.notice)
        "true"
    else
        "false" });
}

pub const write_block = block_json.write_block;
const write_text = block_json.write_text;
const write_image = block_json.write_image;

// Reading rows

pub const Kind = enum { user, tool_result, assistant };

/// One row read back. Its texts point into the row's data or into the arena.
pub const Row = struct {
    kind: Kind,
    /// A `tool_result` row holds one `tool_result` block.
    blocks: []const Block,
    producer: types.Producer = .unrecorded,
    apart: bool = false,
    fold_keep: ?i64 = null,
    fold_bare: u32 = 0,
    fold_cache_row: ?i64 = null,
    context_ratio: ?f64 = null,
    fold_skills: []const types.FoldSkill = &.{},
};

pub const RowError = error{ OutOfMemory, BadRow };

/// Why a row is not valid.
pub const RowProblem = enum {
    not_json,
    role_unknown,
    role_missing,
    text_after,
    not_string,
    not_flag,
    not_integer,
    skill_action_unknown,
    skill_name_missing,

    pub fn describe(problem: RowProblem) []const u8 {
        return switch (problem) {
            .not_json => "not JSON",
            .role_unknown => "the role is not user, assistant or toolResult",
            .role_missing => "the role is missing",
            .text_after => "text after the message",
            .not_string => "a text is not a string",
            .not_flag => "a flag is not true or false",
            .not_integer => "a row number is not an integer",
            .skill_action_unknown => "the skill action is not load or again",
            .skill_name_missing => "the skill name is missing",
        };
    }
};

/// The detail of `error.BadRow`.
pub const RowDiagnostics = struct {
    problem: RowProblem = .not_json,
};

/// Reads one row's data. A refusal leaves the reason in `diagnostics`.
pub fn parse_row(arena: Allocator, text: []const u8, diagnostics: ?*RowDiagnostics) RowError!Row {
    var reader: Reader = .{ .text = text, .arena = arena, .diagnostics = diagnostics };
    try reader.take('{');
    var kind: ?Kind = null;
    var blocks: []const Block = &.{};
    var producer: types.Producer = .unrecorded;
    var call_id: []const u8 = "";
    var is_error = false;
    var details: []const u8 = "";
    var script_calls: u32 = 0;
    var file_calls: []const Block = &.{};
    var refused = false;
    var apart = false;
    var fold_keep: ?i64 = null;
    var fold_bare: u32 = 0;
    var fold_cache_row: ?i64 = null;
    var context_ratio: ?f64 = null;
    var fold_skills: []const types.FoldSkill = &.{};
    var first = true;
    var pass: usize = 0;
    while (pass <= text.len) : (pass += 1) {
        const name = try reader.member(&first) orelse break;
        const key = ROW_KEYS.get(name) orelse {
            _ = try reader.value();
            continue;
        };
        switch (key) {
            .role => {
                const role = try reader.string();
                kind = ROLES.get(role) orelse return reader.fail(.role_unknown);
            },
            .content => blocks = try reader.content(),
            .model => producer = types.Producer.from_model(try reader.string()),
            .tool_call_id => call_id = try reader.string(),
            .is_error => is_error = try reader.boolean(),
            .details => details = try arena.dupe(u8, try reader.value()),
            .script_calls => script_calls = std.math.cast(u32, try reader.integer()) orelse
                return reader.fail(.not_integer),
            .file_calls => {
                file_calls = try reader.content();
                for (file_calls) |block| if (block != .tool_call) return reader.fail(.not_json);
            },
            .refused => refused = try reader.boolean(),
            .apart => apart = try reader.boolean(),
            .fold_keep => fold_keep = try reader.integer(),
            .fold_bare => fold_bare = std.math.cast(u32, try reader.integer()) orelse
                return reader.fail(.not_integer),
            .fold_cache_row => fold_cache_row = try reader.integer(),
            .context_ratio => {
                const raw = try reader.value();
                const ratio = std.fmt.parseFloat(f64, raw) catch 0;
                if (std.math.isFinite(ratio) and ratio >= 1) context_ratio = @min(ratio, 3);
            },
            .fold_skills => fold_skills = try reader.fold_skills(),
        }
    } else return reader.fail(.not_json);
    if (reader.peek() != null) return reader.fail(.text_after);
    const row_kind = kind orelse return reader.fail(.role_missing);
    if (row_kind != .tool_result) return .{
        .kind = row_kind,
        .blocks = blocks,
        .producer = if (row_kind == .assistant) producer else .unrecorded,
        .apart = apart,
        .fold_keep = fold_keep,
        .fold_bare = fold_bare,
        .fold_cache_row = fold_cache_row,
        .context_ratio = context_ratio,
        .fold_skills = fold_skills,
    };
    var parts: std.ArrayList(types.ResultPart) = .empty;
    for (blocks) |block| switch (block) {
        .text => |part| try parts.append(arena, .{ .text = part }),
        .image => |image| try parts.append(arena, .{ .image = image }),
        else => {},
    };
    const result = try arena.alloc(Block, 1);
    result[0] = .{
        .tool_result = .{
            .call_id = call_id,
            .parts = parts.items,
            .is_error = is_error,
            .details = details,
            .script_calls = script_calls,
            .file_calls = file_calls,
            .refused = refused,
        },
    };
    return .{ .kind = .tool_result, .blocks = result, .apart = apart };
}

/// The members of a row that the reader keeps; it skips the others.
const RowKey = enum {
    role,
    content,
    model,
    tool_call_id,
    is_error,
    details,
    apart,
    fold_keep,
    fold_bare,
    fold_cache_row,
    context_ratio,
    fold_skills,
    script_calls,
    file_calls,
    refused,
};

const ROW_KEYS = std.StaticStringMap(RowKey).initComptime(.{
    .{ "role", .role },
    .{ "content", .content },
    .{ "model", .model },
    .{ "toolCallId", .tool_call_id },
    .{ "isError", .is_error },
    .{ "details", .details },
    .{ "ymirApart", .apart },
    .{ "ymirFoldKeep", .fold_keep },
    .{ "ymirFoldBare", .fold_bare },
    .{ "ymirFoldCacheRow", .fold_cache_row },
    .{ "ymirContextRatio", .context_ratio },
    .{ "ymirFoldSkills", .fold_skills },
    .{ "ymirScriptCalls", .script_calls },
    .{ "ymirFileCalls", .file_calls },
    .{ "ymirRefused", .refused },
});

const ROLES = std.StaticStringMap(Kind).initComptime(.{
    .{ "user", .user },
    // ymir's hidden user messages (an injected skill) are in the context as the user's.
    .{ "custom", .user },
    .{ "assistant", .assistant },
    .{ "toolResult", .tool_result },
});

/// The members of a content block that the reader keeps; it skips the others.
const BlockKey = enum {
    kind,
    text,
    skill_action,
    skill_name,
    thinking,
    signature,
    thinking_signature,
    redacted,
    id,
    name,
    arguments,
    data,
    mime_type,
    label,
    content,
};

const BLOCK_KEYS = std.StaticStringMap(BlockKey).initComptime(.{
    .{ "type", .kind },
    .{ "text", .text },
    .{ "ymirSkillAction", .skill_action },
    .{ "ymirSkillName", .skill_name },
    .{ "thinking", .thinking },
    .{ "signature", .signature },
    .{ "thinkingSignature", .thinking_signature },
    .{ "redacted", .redacted },
    .{ "id", .id },
    .{ "name", .name },
    .{ "arguments", .arguments },
    .{ "data", .data },
    .{ "mimeType", .mime_type },
    .{ "label", .label },
    .{ "content", .content },
});

/// The block types the reader keeps; blocks of another type are left out.
const BlockType = enum { text, image, tool_call, thinking, compaction };

const BLOCK_TYPES = std.StaticStringMap(BlockType).initComptime(.{
    .{ "text", .text },
    .{ "image", .image },
    .{ "toolCall", .tool_call },
    .{ "thinking", .thinking },
    .{ "compaction", .compaction },
});

/// A cursor over one row's JSON text. Strings without escapes point into the text.
const Reader = struct {
    text: []const u8,
    index: usize = 0,
    arena: Allocator,
    diagnostics: ?*RowDiagnostics,

    fn fail(reader: *Reader, problem: RowProblem) error{BadRow} {
        if (reader.diagnostics) |diagnostics| diagnostics.problem = problem;
        return error.BadRow;
    }

    /// The next byte after whitespace; null at the end.
    fn peek(reader: *Reader) ?u8 {
        reader.index = scan.skip_whitespace(reader.text, reader.index);
        return if (reader.index < reader.text.len) reader.text[reader.index] else null;
    }

    fn take(reader: *Reader, byte: u8) error{BadRow}!void {
        if (reader.peek() != byte) return reader.fail(.not_json);
        reader.index += 1;
    }

    fn string(reader: *Reader) RowError![]const u8 {
        if (reader.peek() != '"') return reader.fail(.not_string);
        const start = reader.index;
        const end = scan.string_end(reader.text, start) catch return reader.fail(.not_json);
        reader.index = end.end;
        const inner = reader.text[start + 1 .. end.end - 1];
        if (!end.escaped) return inner;
        const out = try reader.arena.alloc(u8, inner.len);
        return out[0..scan.unescape(inner, out)];
    }

    /// The bytes of the next value.
    fn value(reader: *Reader) error{BadRow}![]const u8 {
        _ = reader.peek();
        const start = reader.index;
        const end = scan.value_end(reader.text, start) catch return reader.fail(.not_json);
        reader.index = end;
        return reader.text[start..end];
    }

    fn boolean(reader: *Reader) error{BadRow}!bool {
        const flags = std.StaticStringMap(bool).initComptime(.{
            .{ "true", true },
            .{ "false", false },
        });
        return flags.get(try reader.value()) orelse reader.fail(.not_flag);
    }

    fn integer(reader: *Reader) error{BadRow}!i64 {
        const text = try reader.value();
        return std.fmt.parseInt(i64, text, 10) catch reader.fail(.not_integer);
    }

    /// The name of the next member of an object whose `{` was taken; null after its `}`.
    fn member(reader: *Reader, first: *bool) RowError!?[]const u8 {
        if (reader.peek() == '}') {
            reader.index += 1;
            return null;
        }
        if (!first.*) try reader.take(',');
        first.* = false;
        const name = try reader.string();
        try reader.take(':');
        return name;
    }

    /// True when the array whose `[` was taken has one more element.
    fn element(reader: *Reader, first: *bool) error{BadRow}!bool {
        if (reader.peek() == ']') {
            reader.index += 1;
            return false;
        }
        if (!first.*) try reader.take(',');
        first.* = false;
        return true;
    }

    /// A message's content: one string, or an array of blocks. Blocks of an unknown type are
    /// left out.
    fn content(reader: *Reader) RowError![]const Block {
        if (reader.peek() == '"') {
            const blocks = try reader.arena.alloc(Block, 1);
            blocks[0] = .{ .text = try reader.string() };
            return blocks;
        }
        try reader.take('[');
        var blocks: std.ArrayList(Block) = .empty;
        var first = true;
        var pass: usize = 0;
        while (pass <= reader.text.len) : (pass += 1) {
            if (!try reader.element(&first)) return blocks.items;
            if (try reader.block()) |one| try blocks.append(reader.arena, one);
        }
        return reader.fail(.not_json);
    }

    fn fold_skills(reader: *Reader) RowError![]const types.FoldSkill {
        try reader.take('[');
        var skills: std.ArrayList(types.FoldSkill) = .empty;
        var first = true;
        for (0..ROWS_MAX) |_| {
            if (!try reader.element(&first)) return skills.items;
            try reader.take('[');
            const row = try reader.integer();
            try reader.take(',');
            const item = try reader.block() orelse return reader.fail(.not_json);
            switch (item) {
                .text, .skill_text => {},
                .image,
                .thinking,
                .redacted_thinking,
                .tool_call,
                .tool_result,
                .tool_addition,
                .tool_removal,
                .compaction,
                => {
                    return reader.fail(.not_json);
                },
            }
            try reader.take(']');
            try skills.append(reader.arena, .{ .row = row, .block = item });
        }
        return reader.fail(.not_json);
    }

    fn block(reader: *Reader) RowError!?Block {
        try reader.take('{');
        var kind: ?BlockType = null;
        var text: []const u8 = "";
        var skill_action: ?types.SkillProvenance.Action = null;
        var skill_name: []const u8 = "";
        var thinking: []const u8 = "";
        var signature: []const u8 = "";
        var thinking_signature: []const u8 = "";
        var redacted: []const u8 = "";
        var id: []const u8 = "";
        var name: []const u8 = "";
        var arguments: []const u8 = "";
        var data: []const u8 = "";
        var mime: []const u8 = "";
        var label: []const u8 = "";
        var content_text: []const u8 = "";
        var first = true;
        var pass: usize = 0;
        while (pass <= reader.text.len) : (pass += 1) {
            const member_name = try reader.member(&first) orelse break;
            const key = BLOCK_KEYS.get(member_name) orelse {
                _ = try reader.value();
                continue;
            };
            switch (key) {
                // An unknown type leaves the block out.
                .kind => kind = BLOCK_TYPES.get(try reader.string()),
                .text => text = try reader.string(),
                .skill_action => skill_action = std.meta.stringToEnum(
                    types.SkillProvenance.Action,
                    try reader.string(),
                ) orelse return reader.fail(.skill_action_unknown),
                .skill_name => skill_name = try reader.string(),
                .thinking => thinking = try reader.string(),
                .signature => signature = try reader.string(),
                .thinking_signature => thinking_signature = try reader.string(),
                .redacted => redacted = try reader.string(),
                .id => id = try reader.string(),
                .name => name = try reader.string(),
                // A string holds arguments that were not a JSON object; an object is kept as
                // its bytes.
                .arguments => arguments = if (reader.peek() == '"')
                    try reader.string()
                else
                    try reader.value(),
                .data => data = try reader.string(),
                .mime_type => mime = try reader.string(),
                .label => label = try reader.string(),
                .content => content_text = try reader.string(),
            }
        } else return reader.fail(.not_json);
        return switch (kind orelse return null) {
            .text => if (skill_action) |action| tagged: {
                if (skill_name.len == 0) return reader.fail(.skill_name_missing);
                break :tagged .{ .skill_text = .{
                    .text = text,
                    .provenance = .{ .action = action, .name = skill_name },
                } };
            } else .{ .text = text },
            .image => .{ .image = .{ .media_type = mime, .data = data, .label = label } },
            .tool_call => .{ .tool_call = .{ .id = id, .name = name, .args_json = arguments } },
            .thinking => if (redacted.len > 0)
                .{ .redacted_thinking = redacted }
            else
                .{ .thinking = .{ .text = thinking, .signature = if (signature.len > 0)
                    signature
                else
                    thinking_signature } },
            .compaction => .{ .compaction = .{
                .content = content_text,
                .signature = signature,
            } },
        };
    }
};

/// One row of a load with its number.
pub const Stored = struct {
    n: i64,
    row: Row,
};

/// The history messages and the first row of each.
pub const Assembled = struct {
    messages: []const Message,
    firsts: []const i64,
};

/// The messages of `rows` (oldest first), after the fold's `note` when there is one.
pub fn assemble(
    arena: Allocator,
    note: ?Stored,
    rows: []const Stored,
) error{OutOfMemory}!Assembled {
    var messages: std.ArrayList(Message) = .empty;
    var firsts: std.ArrayList(i64) = .empty;
    const count = rows.len + 1;
    try messages.ensureTotalCapacity(arena, count);
    try firsts.ensureTotalCapacity(arena, count);
    if (note) |stored| {
        messages.appendAssumeCapacity(.{ .role = .user, .blocks = stored.row.blocks });
        firsts.appendAssumeCapacity(stored.n);
    }
    // The note is a message of its own: the first row after it starts a new one.
    var open_user = false;
    for (rows) |stored| {
        const row = stored.row;
        if (open_user and !row.apart and row.kind != .assistant) {
            const last = &messages.items[messages.items.len - 1];
            last.blocks = try std.mem.concat(arena, Block, &.{ last.blocks, row.blocks });
            continue;
        }
        messages.appendAssumeCapacity(.{
            .role = if (row.kind == .assistant) .assistant else .user,
            .blocks = row.blocks,
            .producer = if (row.kind == .assistant) row.producer else .unrecorded,
        });
        firsts.appendAssumeCapacity(stored.n);
        open_user = row.kind != .assistant;
    }
    return .{ .messages = messages.items, .firsts = firsts.items };
}

pub const LoadError = error{ OutOfMemory, TooLarge, BadRow };

/// The row `n` that is not valid, and why.
pub const BadRow = struct {
    n: i64,
    problem: RowProblem,
};

/// Why a load stopped.
pub const LoadFailure = union(enum) {
    out_of_memory,
    /// Over `ROWS_MAX` rows or `LOAD_BYTES_MAX` bytes.
    too_large,
    bad_row: BadRow,

    pub fn err(failure: LoadFailure) LoadError {
        return switch (failure) {
            .out_of_memory => error.OutOfMemory,
            .too_large => error.TooLarge,
            .bad_row => error.BadRow,
        };
    }
};

/// Takes the rows of a load, the newest first, up to the last fold's kept rows.
pub const Loader = struct {
    arena: Allocator,
    /// The rows that make the history, the newest first.
    rows: std.ArrayList(Stored) = .empty,
    /// The last fold's note.
    note: ?Stored = null,
    context_ratio: ?f64 = null,
    count: u32 = 0,
    bytes: u64 = 0,
    failure: ?LoadFailure = null,

    pub fn visit(loader: *Loader) Visit {
        return .{ .context = loader, .row_fn = take };
    }

    fn take(context: *anyopaque, n: i64, data: []const u8) bool {
        const loader: *Loader = @ptrCast(@alignCast(context));
        if (loader.note) |note| {
            if (n < note.row.fold_keep.?) return false;
        }
        if (loader.count >= ROWS_MAX or loader.bytes + data.len > LOAD_BYTES_MAX) {
            loader.failure = .too_large;
            return false;
        }
        loader.count += 1;
        loader.bytes += data.len;
        const copy = loader.arena.dupe(u8, data) catch |err| switch (err) {
            error.OutOfMemory => {
                loader.failure = .out_of_memory;
                return false;
            },
        };
        var diagnostics: RowDiagnostics = .{};
        const row = parse_row(loader.arena, copy, &diagnostics) catch |err| {
            loader.failure = switch (err) {
                error.OutOfMemory => .out_of_memory,
                error.BadRow => .{ .bad_row = .{ .n = n, .problem = diagnostics.problem } },
            };
            return false;
        };
        if (loader.context_ratio == null) loader.context_ratio = row.context_ratio;
        if (row.fold_keep != null) {
            // The newest note starts the history; an older note was folded into it.
            if (loader.note == null) loader.note = .{ .n = n, .row = row };
            return true;
        }
        loader.rows.append(loader.arena, .{ .n = n, .row = row }) catch |err| switch (err) {
            error.OutOfMemory => {
                loader.failure = .out_of_memory;
                return false;
            },
        };
        return true;
    }

    /// The history of the rows taken. The load must have no failure.
    pub fn finish(loader: *Loader) error{OutOfMemory}!Assembled {
        assert(loader.failure == null);
        std.mem.reverse(Stored, loader.rows.items);
        return assemble(loader.arena, loader.note, loader.rows.items);
    }
};

const testing = std.testing;

/// The rows of `messages` as one store writes them, numbered from 1.
fn store_rows(
    arena: Allocator,
    messages: []const Message,
    marks: []const Mark,
) ![]const []const u8 {
    var rows: std.ArrayList([]const u8) = .empty;
    for (messages, marks, 0..) |message, mark, index| {
        const calls: ?Message = if (index > 0) messages[index - 1] else null;
        try rows.appendSlice(arena, try rows_of(arena, message, calls, mark, 7));
    }
    return rows.items;
}

fn load_rows(loader: *Loader, rows: []const []const u8) void {
    var index = rows.len;
    while (index > 0) {
        index -= 1;
        if (!loader.visit().row(@intCast(index + 1), rows[index])) return;
    }
}

test "agent transcript: skill provenance survives reload and history clone" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const rows: []const []const u8 = &.{
        "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"Go.\"}]," ++
            "\"timestamp\":7,\"ymirNotice\":false}",
        "{\"role\":\"user\",\"content\":[" ++
            "{\"type\":\"text\",\"text\":\"secret\",\"ymirSkillAction\":\"load\"," ++
            "\"ymirSkillName\":\"demo\"},{\"type\":\"text\",\"text\":\"stop\"}," ++
            "{\"type\":\"text\",\"text\":\"reuse it\",\"ymirSkillAction\":\"again\"," ++
            "\"ymirSkillName\":\"demo\"}],\"timestamp\":7,\"ymirNotice\":false}",
    };
    var loader: Loader = .{ .arena = arena };
    load_rows(&loader, rows);
    try testing.expect(loader.failure == null);
    const loaded = try loader.finish();
    try testing.expectEqual(1, loaded.messages.len);

    const History = @import("history.zig");
    var history: History = .init(testing.allocator);
    defer history.deinit();
    try history.append(loaded.messages[0]);
    try history.fold("summary", 0, &.{});
    const kept = history.items()[1];
    try testing.expectEqual(.load, kept.blocks[1].skill_text.provenance.action);
    try testing.expectEqual(.text, std.meta.activeTag(kept.blocks[2]));
    try testing.expectEqual(.again, kept.blocks[3].skill_text.provenance.action);
    const saved = try rows_of(arena, .{ .role = .user, .blocks = kept.blocks[1..] }, null, .{}, 7);
    try testing.expectEqual(1, saved.len);
    try testing.expectEqualStrings(rows[1], saved[0]);
}

test "agent transcript: each block kind and the results come back as they were stored" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const image: types.Image = .{ .media_type = "image/png", .data = "iVBO" };
    const answer = [_]Block{
        .{ .text = "a \"quoted\"\nline" },
        .{ .thinking = .{ .text = "think", .signature = "sig" } },
        .{ .thinking = .{ .text = "plain" } },
        .{ .redacted_thinking = "secret" },
        .{ .tool_call = .{ .id = "c1", .name = "bash", .args_json = "{ \"command\": \"ls\" }" } },
        .{ .tool_call = .{ .id = "c2", .name = "read", .args_json = "{\"path\":" } },
        .{ .tool_call = .{ .id = "c3", .name = "read", .args_json = "" } },
    };
    const parts = [_]types.ResultPart{ .{ .text = "out" }, .{ .image = image } };
    const results = [_]Block{
        .{ .tool_result = .{ .call_id = "c1", .parts = parts[0..1] } },
        .{ .tool_result = .{ .call_id = "c2", .parts = &parts, .is_error = true } },
        .{ .text = "a steer" },
    };
    const messages = [_]Message{
        .{ .role = .user, .blocks = &.{.{ .text = "one" }} },
        .{ .role = .assistant, .blocks = &answer },
        .{ .role = .user, .blocks = &results },
        .{ .role = .user, .blocks = &.{.{ .text = "apart" }} },
    };
    const marks = [_]Mark{ .{}, .{}, .{}, .{ .apart = true } };
    const rows = try store_rows(arena, &messages, &marks);
    // A result is a row of its own; the steer after the results is one more row.
    try testing.expectEqual(@as(usize, 6), rows.len);
    try testing.expect(std.mem.find(u8, rows[2], "\"role\":\"toolResult\"") != null);
    try testing.expect(std.mem.find(u8, rows[2], "\"toolName\":\"bash\"") != null);
    // Object arguments go as they are; other arguments go as a string.
    try testing.expect(std.mem.find(u8, rows[1], "\"arguments\":{ \"command\": \"ls\" }") != null);
    try testing.expect(std.mem.find(u8, rows[1], "\"arguments\":\"{\\\"path\\\":\"") != null);
    var loader: Loader = .{ .arena = arena };
    load_rows(&loader, rows);
    try testing.expect(loader.failure == null);
    const loaded = try loader.finish();
    try testing.expectEqual(@as(usize, 4), loaded.messages.len);
    try testing.expectEqualSlices(i64, &.{ 1, 2, 3, 6 }, loaded.firsts);
    // The same rows again: every block and text came back byte for byte.
    const again = try store_rows(arena, loaded.messages, &marks);
    try testing.expectEqual(rows.len, again.len);
    for (rows, again) |row, other| try testing.expectEqualStrings(row, other);
}

test "agent transcript: the user item of an input is in its first row only, not in the history" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const message: Message = .{ .role = .user, .blocks = &.{
        .{ .text = "a steer" },
        .{ .tool_result = .{ .call_id = "c1", .parts = &.{.{ .text = "out" }} } },
    } };
    const marked = try rows_of(arena, message, null, .{
        .user_item = .{ .session = "s_1", .id = "u1.2" },
    }, 7);
    const plain = try rows_of(arena, message, null, .{}, 7);
    try testing.expectEqualStrings(
        "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"a steer\"}]," ++
            "\"ymirUserItem\":{\"session\":\"s_1\",\"id\":\"u1.2\"}," ++
            "\"timestamp\":7,\"ymirNotice\":false}",
        marked[0],
    );
    try testing.expectEqualStrings(plain[1], marked[1]);
    try testing.expectEqualDeep(
        try parse_row(arena, plain[0], null),
        try parse_row(arena, marked[0], null),
    );
}

test "agent transcript: a call's argument error and note are live only, never stored" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const answer = [_]Block{.{ .tool_call = .{
        .id = "c1",
        .name = "read",
        .args_json = "{\"raw_arguments\":\"{\"}",
        .args_error = "the arguments are not valid JSON",
        .args_note = "a key twice",
    } }};
    const messages = [_]Message{
        .{ .role = .user, .blocks = &.{.{ .text = "one" }} },
        .{ .role = .assistant, .blocks = &answer },
    };
    const marks = [_]Mark{ .{}, .{} };
    const rows = try store_rows(arena, &messages, &marks);
    try testing.expectEqual(@as(usize, 2), rows.len);
    try testing.expect(std.mem.find(u8, rows[1], "not valid JSON") == null);
    try testing.expect(std.mem.find(u8, rows[1], "a key twice") == null);
    var loader: Loader = .{ .arena = arena };
    load_rows(&loader, rows);
    try testing.expect(loader.failure == null);
    const loaded = try loader.finish();
    const call = loaded.messages[1].blocks[0].tool_call;
    try testing.expectEqualStrings("{\"raw_arguments\":\"{\"}", call.args_json);
    try testing.expectEqualStrings("", call.args_error);
    try testing.expectEqualStrings("", call.args_note);
}

test "agent transcript: a fold row keeps its kept rows; an older note goes; a bad row is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Rows 1-4: two turns; row 5: a fold that keeps from row 4; rows 6-7: a turn; row 8: a
    // fold that keeps from row 4 again (the older note at row 5 is folded away).
    const texts = [_]struct { role: types.Role, text: []const u8, mark: Mark }{
        .{ .role = .user, .text = "u1", .mark = .{} },
        .{ .role = .assistant, .text = "a1", .mark = .{} },
        .{ .role = .user, .text = "u2", .mark = .{} },
        .{ .role = .assistant, .text = "a2", .mark = .{} },
        .{ .role = .user, .text = "note 1", .mark = .{ .fold_keep = 4 } },
        .{ .role = .user, .text = "u3", .mark = .{} },
        .{ .role = .assistant, .text = "a3", .mark = .{} },
        .{ .role = .user, .text = "note 2", .mark = .{ .fold_keep = 4 } },
        .{ .role = .user, .text = "u4", .mark = .{} },
    };
    var rows: std.ArrayList([]const u8) = .empty;
    for (texts) |entry| {
        const blocks = try arena.alloc(Block, 1);
        blocks[0] = .{ .text = entry.text };
        try rows.appendSlice(
            arena,
            try rows_of(arena, .{ .role = entry.role, .blocks = blocks }, null, entry.mark, 1),
        );
    }
    var loader: Loader = .{ .arena = arena };
    load_rows(&loader, rows.items);
    try testing.expect(loader.failure == null);
    // The rows before the kept ones are never read.
    try testing.expectEqual(@as(u32, 6), loader.count);
    const loaded = try loader.finish();
    const want = [_][]const u8{ "note 2", "a2", "u3", "a3", "u4" };
    try testing.expectEqual(want.len, loaded.messages.len);
    for (want, loaded.messages) |text, message|
        try testing.expectEqualStrings(text, message.blocks[0].text);
    // "u3" follows the kept answer, not the older note: it is a message of its own.
    try testing.expectEqual(types.Role.user, loaded.messages[2].role);

    var bad: Loader = .{ .arena = arena };
    const bad_rows = [_][]const u8{ rows.items[0], "{\"role\":\"user\",\"content\":[" };
    load_rows(&bad, &bad_rows);
    try testing.expectEqual(@as(i64, 2), bad.failure.?.bad_row.n);
    try testing.expectEqualStrings("not JSON", bad.failure.?.bad_row.problem.describe());
    var diagnostics: RowDiagnostics = .{};
    try testing.expectError(error.BadRow, parse_row(arena, "{\"role\":\"system\"}", &diagnostics));
    try testing.expectEqualStrings(
        "the role is not user, assistant or toolResult",
        diagnostics.problem.describe(),
    );
}

// no reference test: git grep "ymirRefused\|ymirFileCalls" a0301b53d -- src finds nothing.
test "agent transcript: a fold can recover codemode call counts and file calls" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const result: Message = .{ .role = .user, .blocks = &.{.{ .tool_result = .{
        .call_id = "script",
        .parts = &.{.{ .text = "ok" }},
        .details = "{\"ms\":42}",
        .script_calls = 3,
        .file_calls = &.{.{ .tool_call = .{
            .id = "",
            .name = "read",
            .args_json = "{\"path\":\"abc\"}",
        } }},
        .refused = true,
    } }} };
    const rows = try rows_of(arena, result, null, .{}, 0);
    const read = try parse_row(arena, rows[0], null);
    const loaded = read.blocks[0].tool_result;
    try testing.expectEqualStrings("{\"ms\":42}", loaded.details);
    try testing.expectEqual(@as(u32, 3), loaded.script_calls);
    try testing.expect(loaded.refused);
    try testing.expectEqual(1, loaded.file_calls.len);
    try testing.expectEqualStrings("read", loaded.file_calls[0].tool_call.name);
    try testing.expectEqualStrings("{\"path\":\"abc\"}", loaded.file_calls[0].tool_call.args_json);
}

test "agent transcript: cross-provider resume drops foreign signed thinking and keeps own" {
    const adapter = @import("../providers/adapter.zig");
    const descriptor = @import("../providers/descriptor.zig");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const anth_sig = "EqQBCkYIBxgCKkDsig";
    const redacted = "opaque-redacted-data";
    const reasoning =
        "{\"type\":\"reasoning\",\"id\":\"rs_1\"," ++
        "\"encrypted_content\":\"gAAAAB-x\",\"summary\":[]}";
    const gemini_sig = "CiQBCmVtaW5pVGhvdWdodFNpZw==";

    const anth_blocks = [_]Block{
        .{ .thinking = .{ .text = "Claude thought.", .signature = anth_sig } },
        .{ .redacted_thinking = redacted },
        .{ .text = "Claude reply." },
    };
    const anth_messages = [_]Message{
        .{ .role = .user, .blocks = &.{.{ .text = "Start." }} },
        .{ .role = .assistant, .blocks = &anth_blocks },
        .{ .role = .user, .blocks = &.{.{ .text = "Continue." }} },
    };
    const anth_marks = [_]Mark{
        .{},
        .{ .answer = .{
            .model = "anthropic/claude-opus-4-7",
            .usage = .{},
            .cost = .unknown,
            .stop = .end_turn,
        } },
        .{},
    };
    const anth_rows = try store_rows(arena, &anth_messages, &anth_marks);
    var anth_loader: Loader = .{ .arena = arena };
    load_rows(&anth_loader, anth_rows);
    try testing.expect(anth_loader.failure == null);
    const anth_loaded = try anth_loader.finish();

    const anthropic_api = descriptor.find("anthropic") orelse return error.MissingProvider;
    const openai_api = descriptor.find("openai") orelse return error.MissingProvider;
    const zai = descriptor.find("zai") orelse return error.MissingProvider;
    const chatgpt = &descriptor.test_chatgpt_direct;
    const claude_sub = &descriptor.test_claude_subscription;

    // Same provider + same model family keeps Anthropic thinking and redacted_thinking verbatim.
    const same_anth = try adapter.body_alloc(
        testing.allocator,
        &.{ .model = "claude-opus-4-7", .messages = anth_loaded.messages },
        anthropic_api,
    );
    defer testing.allocator.free(same_anth);
    try testing.expect(std.mem.find(
        u8,
        same_anth,
        "{\"type\":\"thinking\",\"thinking\":\"Claude thought.\",\"signature\":\"" ++
            anth_sig ++ "\"}",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        same_anth,
        "{\"type\":\"redacted_thinking\",\"data\":\"" ++ redacted ++ "\"}",
    ) != null);

    // Anthropic -> OpenAI Responses drops signature, thinking and redacted_thinking.
    const to_chatgpt = try adapter.body_alloc(
        testing.allocator,
        &.{ .model = "gpt-6.2-sol", .messages = anth_loaded.messages },
        chatgpt,
    );
    defer testing.allocator.free(to_chatgpt);
    try testing.expect(std.mem.find(u8, to_chatgpt, anth_sig) == null);
    try testing.expect(std.mem.find(u8, to_chatgpt, "Claude thought.") == null);
    try testing.expect(std.mem.find(u8, to_chatgpt, redacted) == null);
    try testing.expect(std.mem.find(u8, to_chatgpt, "Claude reply.") != null);

    // Anthropic -> OpenAI Chat and GLM drops thinking and reasoning_content.
    const to_openai_chat = try adapter.body_alloc(
        testing.allocator,
        &.{ .model = "gpt-4.1", .messages = anth_loaded.messages },
        openai_api,
    );
    defer testing.allocator.free(to_openai_chat);
    try testing.expect(std.mem.find(u8, to_openai_chat, anth_sig) == null);
    try testing.expect(std.mem.find(u8, to_openai_chat, "Claude thought.") == null);
    try testing.expect(std.mem.find(u8, to_openai_chat, "Claude reply.") != null);

    const to_glm = try adapter.body_alloc(
        testing.allocator,
        &.{ .model = "glm-5.3", .messages = anth_loaded.messages },
        zai,
    );
    defer testing.allocator.free(to_glm);
    try testing.expect(std.mem.find(u8, to_glm, "reasoning_content") == null);
    try testing.expect(std.mem.find(u8, to_glm, "Claude thought.") == null);
    try testing.expect(std.mem.find(u8, to_glm, "Claude reply.") != null);

    // Anthropic API -> Claude Subscription (different provider, same wire) drops signatures.
    const to_claude_sub = try adapter.body_alloc(
        testing.allocator,
        &.{ .model = "claude-opus-4-7", .messages = anth_loaded.messages },
        claude_sub,
    );
    defer testing.allocator.free(to_claude_sub);
    try testing.expect(std.mem.find(u8, to_claude_sub, anth_sig) == null);
    try testing.expect(std.mem.find(u8, to_claude_sub, redacted) == null);
    try testing.expect(std.mem.find(u8, to_claude_sub, "Claude reply.") != null);

    // Anthropic Opus 4.7 -> Anthropic Sonnet 4.6 (different model family) drops signatures.
    const to_sonnet = try adapter.body_alloc(
        testing.allocator,
        &.{ .model = "claude-sonnet-4-6", .messages = anth_loaded.messages },
        anthropic_api,
    );
    defer testing.allocator.free(to_sonnet);
    try testing.expect(std.mem.find(u8, to_sonnet, anth_sig) == null);
    try testing.expect(std.mem.find(u8, to_sonnet, redacted) == null);
    try testing.expect(std.mem.find(u8, to_sonnet, "Claude reply.") != null);

    // Reverse: Responses encrypted reasoning -> Anthropic, other provider, or other family.
    const resp_blocks = [_]Block{
        .{ .thinking = .{ .text = "OpenAI thought.", .signature = reasoning } },
        .{ .text = "OpenAI reply." },
    };
    const resp_messages = [_]Message{
        .{ .role = .user, .blocks = &.{.{ .text = "Start." }} },
        .{ .role = .assistant, .blocks = &resp_blocks },
        .{ .role = .user, .blocks = &.{.{ .text = "Continue." }} },
    };
    const resp_marks = [_]Mark{
        .{},
        .{ .answer = .{
            .model = "openai-chatgpt/gpt-6.2-sol",
            .usage = .{},
            .cost = .unknown,
            .stop = .end_turn,
        } },
        .{},
    };
    const resp_rows = try store_rows(arena, &resp_messages, &resp_marks);
    var resp_loader: Loader = .{ .arena = arena };
    load_rows(&resp_loader, resp_rows);
    try testing.expect(resp_loader.failure == null);
    const resp_loaded = try resp_loader.finish();

    // Same provider + same model family keeps encrypted reasoning byte for byte.
    const same_resp = try adapter.body_alloc(
        testing.allocator,
        &.{ .model = "gpt-6.2-sol", .messages = resp_loaded.messages },
        chatgpt,
    );
    defer testing.allocator.free(same_resp);
    try testing.expect(std.mem.find(u8, same_resp, reasoning) != null);

    // Reverse -> Anthropic drops encrypted reasoning.
    const resp_to_anth = try adapter.body_alloc(
        testing.allocator,
        &.{ .model = "claude-opus-4-7", .messages = resp_loaded.messages },
        anthropic_api,
    );
    defer testing.allocator.free(resp_to_anth);
    try testing.expect(std.mem.find(u8, resp_to_anth, "gAAAAB-x") == null);
    try testing.expect(std.mem.find(u8, resp_to_anth, "OpenAI thought.") == null);
    try testing.expect(std.mem.find(u8, resp_to_anth, "OpenAI reply.") != null);

    // ChatGPT Responses -> OpenAI API Responses (different provider, same wire) drops reasoning.
    var openai_responses = openai_api.*;
    openai_responses.wire = .responses;
    const resp_to_openai = try adapter.body_alloc(
        testing.allocator,
        &.{ .model = "gpt-6.2-sol", .messages = resp_loaded.messages },
        &openai_responses,
    );
    defer testing.allocator.free(resp_to_openai);
    try testing.expect(std.mem.find(u8, resp_to_openai, "gAAAAB-x") == null);
    try testing.expect(std.mem.find(u8, resp_to_openai, "OpenAI reply.") != null);

    // ChatGPT gpt-6.2-sol -> ChatGPT gpt-6.2-astra (different model family) drops reasoning.
    const resp_to_astra = try adapter.body_alloc(
        testing.allocator,
        &.{ .model = "gpt-6.2-astra", .messages = resp_loaded.messages },
        chatgpt,
    );
    defer testing.allocator.free(resp_to_astra);
    try testing.expect(std.mem.find(u8, resp_to_astra, "gAAAAB-x") == null);
    try testing.expect(std.mem.find(u8, resp_to_astra, "OpenAI reply.") != null);

    // Foreign non-JSON signature (Google Gemini) -> Anthropic drops signature and thinking.
    const gem_blocks = [_]Block{
        .{ .thinking = .{ .text = "Gemini thought.", .signature = gemini_sig } },
        .{ .text = "Gemini reply." },
    };
    const gem_messages = [_]Message{
        .{ .role = .user, .blocks = &.{.{ .text = "Start." }} },
        .{ .role = .assistant, .blocks = &gem_blocks },
        .{ .role = .user, .blocks = &.{.{ .text = "Continue." }} },
    };
    const gem_marks = [_]Mark{
        .{},
        .{ .answer = .{
            .model = "google/gemini-3-pro",
            .usage = .{},
            .cost = .unknown,
            .stop = .end_turn,
        } },
        .{},
    };
    const gem_rows = try store_rows(arena, &gem_messages, &gem_marks);
    var gem_loader: Loader = .{ .arena = arena };
    load_rows(&gem_loader, gem_rows);
    try testing.expect(gem_loader.failure == null);
    const gem_loaded = try gem_loader.finish();

    const gem_to_anth = try adapter.body_alloc(
        testing.allocator,
        &.{ .model = "claude-opus-4-7", .messages = gem_loaded.messages },
        anthropic_api,
    );
    defer testing.allocator.free(gem_to_anth);
    try testing.expect(std.mem.find(u8, gem_to_anth, gemini_sig) == null);
    try testing.expect(std.mem.find(u8, gem_to_anth, "Gemini thought.") == null);
    try testing.expect(std.mem.find(u8, gem_to_anth, "Gemini reply.") != null);
}

test "agent transcript: null_unreported writes null for missing fields without altering native" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const msg: types.Message = .{ .role = .assistant, .blocks = &.{.{ .text = "hi" }} };

    const req_time: types.RequestTime = .{
        .request_start_ms = 100,
        .request_end_ms = 200,
        .first_token_ms = null,
    };

    // Native default keeps 0s and omits thinking / null first_token_ms.
    const native_rows = try rows_of(arena, msg, null, .{
        .answer = .{
            .model = "openai-chatgpt/gpt-6.2-sol",
            .usage = .{ .input = 10, .output = 4, .reported = .{ .input = true, .output = true } },
            .cost = .{ .reported = 0 },
            .stop = .end_turn,
            .request_time = req_time,
        },
    }, 200);
    const zero_cache = "\"cacheRead\":0,\"cacheWrite\":0";
    try testing.expect(std.mem.find(u8, native_rows[0], zero_cache) != null);
    try testing.expect(std.mem.find(u8, native_rows[0], "\"thinking\"") == null);
    try testing.expect(std.mem.find(u8, native_rows[0], "\"first_token_ms\"") == null);

    // Proxied mode writes null for unreported fields and preserves explicit reported 0.
    const proxied_rows = try rows_of(arena, msg, null, .{
        .answer = .{
            .model = "antigravity/gemini-4-neon",
            .usage = .{
                .input = 10,
                .output = 4,
                .cache_read = 0,
                .reported = .{ .input = true, .output = true, .cache_read = true },
            },
            .cost = .{ .reported = 0 },
            .stop = .end_turn,
            .request_time = req_time,
            .thinking = null,
            .null_unreported = true,
        },
    }, 200);
    try testing.expect(std.mem.find(
        u8,
        proxied_rows[0],
        "\"input\":10,\"output\":4,\"cacheRead\":0,\"cacheWrite\":null,\"thinking\":null",
    ) != null);
    try testing.expect(std.mem.find(u8, proxied_rows[0], "\"first_token_ms\":null") != null);
}

test "transcript: round-trips image labels and keeps unlabeled images byte-identical" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();

    const parts = [_]types.ResultPart{
        .{ .text = "Attached images" },
        .{ .image = .{ .media_type = "image/png", .data = "AAAA", .label = "REF" } },
        .{ .image = .{ .media_type = "image/jpeg", .data = "BBBB" } },
    };
    const msg: types.Message = .{
        .role = .user,
        .blocks = &.{.{ .tool_result = .{ .call_id = "c_img", .parts = &parts } }},
    };
    const rows = try rows_of(arena, msg, null, .{}, 100);
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expect(std.mem.find(u8, rows[0], "\"label\":\"REF\"") != null);
    try testing.expect(std.mem.find(u8, rows[0], "\"data\":\"BBBB\",\"mimeType\":\"image/jpeg\"}") != null);

    var loader: Loader = .{ .arena = arena };
    load_rows(&loader, rows);
    try testing.expect(loader.failure == null);
    const loaded = try loader.finish();
    try testing.expectEqual(@as(usize, 1), loaded.messages.len);
    const out_parts = loaded.messages[0].blocks[0].tool_result.parts;
    try testing.expectEqual(@as(usize, 3), out_parts.len);
    try testing.expectEqualStrings("REF", out_parts[1].image.label);
    try testing.expectEqualStrings("", out_parts[2].image.label);
}
