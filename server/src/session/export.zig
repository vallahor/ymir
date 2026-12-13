//! A session's conversation as Markdown: the user's and the assistant's texts, each tool call
//! folded into a `<details>` block with its result, and the session's subagents. It reads the
//! `agent_message` rows of a session.db (a session's or a subagent run's) and the `run` rows of
//! each project.db it gets. Thinking and ymir's hidden messages (an injected skill) are left out.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const store = @import("../store/store.zig");
const sqlite = @import("../store/sqlite.zig");

/// The bytes of a tool result kept in the export.
pub const RESULT_BYTES_MAX: u32 = 4000;
/// The codepoints of a call's arguments in its summary line.
pub const ARGS_SHOWN: u32 = 80;
/// The most rows one export reads.
pub const MESSAGES_MAX: u32 = 1_000_000;
/// The most subagents one export lists.
pub const SUBAGENTS_MAX: u32 = 10_000;
/// The deepest subagent of a subagent that an export lists.
pub const SUBAGENT_DEPTH_MAX: u32 = 64;

pub const Subagent = struct {
    id: []const u8,
    name: []const u8,
    agent: []const u8,
    state: []const u8,
    /// 0: a subagent of the session; 1: a subagent of that subagent, and so on.
    depth: u32,
};

/// Aggregated session token and USD cost totals matching live runner/footer accounting.
pub const Totals = struct {
    input: i64 = 0,
    output: i64 = 0,
    cache_read: i64 = 0,
    cache_write: i64 = 0,
    reported_usd: f64 = 0,
    estimated_usd: f64 = 0,
    cost_usd: f64 = 0,
    has_usage: bool = false,
};

pub const Export = struct {
    id: []const u8,
    title: []const u8,
    /// The `agent_message` rows: one message in pi's message JSON each.
    messages: []const []const u8,
    subagents: []const Subagent,
    totals: Totals = .{},
};
pub const ReadError = error{NoSession} || sqlite.Error || Allocator.Error;

/// The session whose conversation is the session.db at `db_path`, with its subagents from the
/// project.db of each folder of `subagents_dirs`, in `arena`. `error.NoSession`: the file does
/// not open or has no `agent_message` table.
pub fn read(
    arena: Allocator,
    db_path: []const u8,
    subagents_dirs: []const []const u8,
) ReadError!Export {
    var db = (try open_read_only(arena, .session, db_path)) orelse return error.NoSession;
    defer db.close();
    if (!try has_table(db, "agent_message")) return error.NoSession;
    // sessions/<id>/session.db or runs/<id>/session.db
    const id = std.fs.path.basename(std.fs.path.dirname(db_path) orelse "");
    var title: []const u8 = "";
    if (try has_table(db, "meta")) {
        var meta = try db.prepare("SELECT title FROM meta WHERE k = 0");
        defer meta.finalize();
        if (try meta.step()) title = try arena.dupe(u8, meta.column_text(0));
    }
    var rows = try db.prepare("SELECT data FROM agent_message ORDER BY n LIMIT " ++
        std.fmt.comptimePrint("{d}", .{MESSAGES_MAX}));
    defer rows.finalize();
    var messages: std.ArrayList([]const u8) = .empty;
    while (try rows.step()) try messages.append(arena, try arena.dupe(u8, rows.column_text(0)));
    assert(messages.items.len <= MESSAGES_MAX);
    return .{
        .id = id,
        .title = title,
        .messages = messages.items,
        .subagents = try subagents_of(arena, id, db_path, subagents_dirs),
        .totals = try totals_of(arena, messages.items),
    };
}

const SavedCost = struct {
    reported: f64 = 0,
    estimated: f64 = 0,
    known: i64 = 0,
    estimates: i64 = 0,
    unknown: i64 = 0,

    fn valid(cost: SavedCost) bool {
        return std.math.isFinite(cost.reported) and cost.reported >= 0 and
            std.math.isFinite(cost.estimated) and cost.estimated >= 0 and
            cost.known >= 0 and cost.estimates >= 0 and cost.unknown >= 0 and
            (cost.known > 0 or cost.estimates > 0 or cost.unknown > 0);
    }
};

const UsageRow = struct {
    role: []const u8 = "",
    usage: ?struct {
        input: ?i64 = null,
        output: ?i64 = null,
        cacheRead: ?i64 = null,
        cacheWrite: ?i64 = null,
        cache_read: ?i64 = null,
        cache_write: ?i64 = null,
        costAccounting: ?SavedCost = null,
        cost: ?struct { total: f64 = 0 } = null,
    } = null,
};

fn finite_non_negative(value: f64) f64 {
    return if (std.math.isFinite(value) and value > 0) value else 0;
}

/// Sums assistant usage rows using the exact same rules as `MessageLog.restore_usage` and
/// `runner.stats()` / `tree_cost()` so exported totals match footer totals.
pub fn totals_of(arena: Allocator, messages: []const []const u8) Allocator.Error!Totals {
    var out: Totals = .{};
    var row_arena: std.heap.ArenaAllocator = .init(arena);
    defer row_arena.deinit();
    for (messages) |raw| {
        defer _ = row_arena.reset(.retain_capacity);
        const parsed = std.json.parseFromSliceLeaky(
            UsageRow,
            row_arena.allocator(),
            raw,
            .{ .ignore_unknown_fields = true },
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (ROLES.get(parsed.role) != .assistant) continue;
        const usage = parsed.usage orelse continue;
        out.input +|= @max(0, usage.input orelse 0);
        out.output +|= @max(0, usage.output orelse 0);
        out.cache_read +|= @max(0, usage.cacheRead orelse usage.cache_read orelse 0);
        out.cache_write +|= @max(0, usage.cacheWrite orelse usage.cache_write orelse 0);
        out.has_usage = true;
        if (usage.costAccounting) |cost| {
            if (cost.valid()) {
                out.reported_usd += cost.reported;
                out.estimated_usd += cost.estimated;
            }
        } else if (usage.cost) |cost| {
            if (std.math.isFinite(cost.total) and cost.total > 0) {
                out.reported_usd += cost.total;
            }
        }
    }
    out.cost_usd = finite_non_negative(out.reported_usd + out.estimated_usd);
    return out;
}

/// Null: the file does not open.
fn open_read_only(arena: Allocator, kind: store.Kind, path: []const u8) Allocator.Error!?sqlite.Db {
    const path_z = try arena.dupeSentinel(u8, path, 0);
    var refusal: store.Refusal = .{};
    return store.open(kind, path_z, .read_only, &refusal) catch null;
}

fn has_table(db: sqlite.Db, name: []const u8) sqlite.Error!bool {
    var statement = try db.prepare("SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = ?");
    defer statement.finalize();
    try statement.bind_text(1, name);
    return statement.step();
}

/// The runs started by the session (its id or its session.db path), each followed by its own
/// runs, depth first.
fn subagents_of(
    arena: Allocator,
    id: []const u8,
    db_path: []const u8,
    dirs: []const []const u8,
) ReadError![]const Subagent {
    var out: std.ArrayList(Subagent) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    try seen.put(arena, id, {});
    for (dirs) |dir| {
        const path = try std.fs.path.join(arena, &.{ dir, "project.db" });
        var db = (try open_read_only(arena, .project, path)) orelse continue;
        defer db.close();
        if (!try has_table(db, "run")) continue;
        var children = try db.prepare("SELECT id, name, " ++
            "coalesce(json_extract(data, '$.agent'), ''), state FROM run " ++
            "WHERE parent IN (?, ?) ORDER BY created, id");
        defer children.finalize();
        // Depth first without recursion: the subagents still to list, the next one on top.
        var stack: std.ArrayList(Subagent) = .empty;
        try push_children(arena, children, id, db_path, 0, &seen, &stack);
        while (stack.pop()) |subagent| {
            assert(subagent.depth < SUBAGENT_DEPTH_MAX);
            if (out.items.len >= SUBAGENTS_MAX) break;
            try out.append(arena, subagent);
            if (subagent.depth + 1 < SUBAGENT_DEPTH_MAX) {
                try push_children(
                    arena,
                    children,
                    subagent.id,
                    subagent.id,
                    subagent.depth + 1,
                    &seen,
                    &stack,
                );
            }
        }
    }
    assert(out.items.len <= SUBAGENTS_MAX);
    return out.items;
}

/// Pushes the runs of `parent` (or of `parent_path`) not seen yet, the first one on top.
fn push_children(
    arena: Allocator,
    children: sqlite.Statement,
    parent: []const u8,
    parent_path: []const u8,
    depth: u32,
    seen: *std.StringHashMapUnmanaged(void),
    stack: *std.ArrayList(Subagent),
) ReadError!void {
    assert(depth < SUBAGENT_DEPTH_MAX);
    children.reset();
    try children.bind_text(1, parent);
    try children.bind_text(2, parent_path);
    const start = stack.items.len;
    var count: u32 = 0;
    while (count < SUBAGENTS_MAX and try children.step()) : (count += 1) {
        if (seen.contains(children.column_text(0))) continue;
        const subagent: Subagent = .{
            .id = try arena.dupe(u8, children.column_text(0)),
            .name = try arena.dupe(u8, children.column_text(1)),
            .agent = try arena.dupe(u8, children.column_text(2)),
            .state = try arena.dupe(u8, children.column_text(3)),
            .depth = depth,
        };
        try seen.put(arena, subagent.id, {});
        try stack.append(arena, subagent);
    }
    assert(stack.items.len - start <= count);
    std.mem.reverse(Subagent, stack.items[start..]);
}

// Reading the message JSON

/// `custom`: ymir's hidden user messages (an injected skill).
const Role = enum { user, custom, assistant, tool_result };

const ROLES = std.StaticStringMap(Role).initComptime(.{
    .{ "user", .user },
    .{ "custom", .custom },
    .{ "assistant", .assistant },
    .{ "toolResult", .tool_result },
});

/// The block types an export shows; thinking and unknown types are left out.
const BlockType = enum { text, image, tool_call };

const BLOCK_TYPES = std.StaticStringMap(BlockType).initComptime(.{
    .{ "text", .text },
    .{ "image", .image },
    .{ "toolCall", .tool_call },
});

const ToolCall = struct {
    id: []const u8,
    name: []const u8,
    /// The arguments as JSON text.
    args: []const u8,
};

const Block = union(BlockType) {
    text: []const u8,
    image,
    tool_call: ToolCall,
};

const Message = struct {
    role: Role,
    blocks: []const Block,
    model: []const u8,
    error_text: []const u8,
    call_id: []const u8,
    tool_name: []const u8,
    is_error: bool,
    notice: bool,
};

/// The message of one row; null: the row is not a message.
fn decode(arena: Allocator, text: []const u8) Allocator.Error!?Message {
    const value = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        text,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (value != .object) return null;
    const object = value.object;
    const role = ROLES.get(string_of(object.get("role"))) orelse return null;
    var blocks: std.ArrayList(Block) = .empty;
    if (object.get("content")) |content| switch (content) {
        .string => |only| try blocks.append(arena, .{ .text = only }),
        .array => |items| for (items.items) |item| {
            if (item != .object) continue;
            const block = item.object;
            const kind = BLOCK_TYPES.get(string_of(block.get("type"))) orelse continue;
            try blocks.append(arena, switch (kind) {
                .text => .{ .text = string_of(block.get("text")) },
                .image => .image,
                .tool_call => .{ .tool_call = .{
                    .id = string_of(block.get("id")),
                    .name = string_of(block.get("name")),
                    .args = try args_of(arena, block.get("arguments")),
                } },
            });
        },
        else => {},
    };
    assert(blocks.items.len <= blocks.capacity);
    return .{
        .role = role,
        .blocks = blocks.items,
        .model = string_of(object.get("model")),
        .error_text = string_of(object.get("errorMessage")),
        .call_id = string_of(object.get("toolCallId")),
        .tool_name = string_of(object.get("toolName")),
        .is_error = flag_of(object.get("isError")),
        .notice = flag_of(object.get("ymirNotice")),
    };
}

fn string_of(value: ?std.json.Value) []const u8 {
    const present = value orelse return "";
    return switch (present) {
        .string => |text| text,
        else => "",
    };
}

fn flag_of(value: ?std.json.Value) bool {
    const present = value orelse return false;
    return switch (present) {
        .bool => |flag| flag,
        else => false,
    };
}

/// A string holds arguments that were no JSON object; other values go as JSON text.
fn args_of(arena: Allocator, value: ?std.json.Value) Allocator.Error![]const u8 {
    const present = value orelse return "";
    return switch (present) {
        .string => |text| text,
        else => std.json.Stringify.valueAlloc(arena, present, .{}),
    };
}

// Writing Markdown

/// `e` as Markdown, in `arena`.
pub fn markdown(arena: Allocator, e: Export) Allocator.Error![]const u8 {
    var out: Writer.Allocating = .init(arena);
    write_markdown(&out.writer, arena, e) catch |err| switch (err) {
        error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
    };
    return out.written();
}

fn write_markdown(w: *Writer, arena: Allocator, e: Export) (Writer.Error || Allocator.Error)!void {
    if (e.title.len > 0) {
        try w.print("# {s}\n\n", .{e.title});
    } else {
        try w.print("# Session {s}\n\n", .{e.id});
    }
    try w.print(
        "Session `{s}` · {d} messages · exported from ymir\n\n",
        .{ e.id, e.messages.len },
    );
    if (e.totals.has_usage) {
        try w.print(
            "Tokens: {d} in · {d} out · {d} cache read · {d} cache write · cost ${d:.4}\n\n",
            .{
                e.totals.input,
                e.totals.output,
                e.totals.cache_read,
                e.totals.cache_write,
                e.totals.cost_usd,
            },
        );
    }
    var messages: std.ArrayList(Message) = try .initCapacity(arena, e.messages.len);
    // A call's id: the index of its result in `messages`.
    var results: std.StringHashMapUnmanaged(u32) = .empty;
    for (e.messages) |text| {
        const message = (try decode(arena, text)) orelse continue;
        if (message.role == .tool_result and message.call_id.len > 0) {
            try results.put(arena, message.call_id, @intCast(messages.items.len));
        }
        messages.appendAssumeCapacity(message);
    }
    const used = try arena.alloc(bool, messages.items.len);
    @memset(used, false);
    for (messages.items) |message| switch (message.role) {
        .custom, .tool_result => {},
        .user => {
            try w.print("## {s}\n\n", .{if (message.notice) "ymir" else "User"});
            try write_blocks(w, message.blocks);
        },
        .assistant => {
            if (message.model.len > 0) {
                try w.print("## Assistant · {s}\n\n", .{message.model});
            } else {
                try w.writeAll("## Assistant\n\n");
            }
            try write_blocks(w, message.blocks);
            for (message.blocks) |block| switch (block) {
                .tool_call => |call| {
                    const index = results.get(call.id);
                    if (index) |i| {
                        assert(i < messages.items.len);
                        assert(messages.items[i].role == .tool_result);
                        used[i] = true;
                    }
                    const result: ?Message = if (index) |i| messages.items[i] else null;
                    try write_tool_call(w, arena, call.name, call.args, result);
                },
                .text, .image => {},
            };
            if (message.error_text.len > 0) try w.print("_Error: {s}_\n\n", .{message.error_text});
        },
    };
    // A result without its call.
    for (messages.items, used) |message, was_used| {
        if (message.role == .tool_result and !was_used) {
            try write_tool_call(w, arena, message.tool_name, "", message);
        }
    }
    if (e.subagents.len > 0) {
        try w.writeAll("## Subagents\n\n");
        for (e.subagents) |subagent| {
            try w.splatByteAll(' ', 2 * @as(usize, subagent.depth));
            try w.print("- `{s}`", .{subagent.id});
            for ([_][]const u8{ subagent.name, subagent.agent, subagent.state }) |part| {
                if (part.len > 0) try w.print(" · {s}", .{part});
            }
            try w.writeByte('\n');
        }
        try w.writeByte('\n');
    }
}

/// The texts and images of a message.
fn write_blocks(w: *Writer, blocks: []const Block) Writer.Error!void {
    for (blocks) |block| switch (block) {
        .text => |text| {
            const trimmed = std.mem.trim(u8, text, " \t\r\n");
            if (trimmed.len > 0) try w.print("{s}\n\n", .{trimmed});
        },
        .image => try w.writeAll("_[image]_\n\n"),
        .tool_call => {},
    };
}

/// One tool call folded: a summary line with the name and the start of the arguments, then the
/// arguments and the result.
fn write_tool_call(
    w: *Writer,
    arena: Allocator,
    name: []const u8,
    args_raw: []const u8,
    result: ?Message,
) (Writer.Error || Allocator.Error)!void {
    const args = std.mem.trim(u8, args_raw, " \t\r\n");
    var line = try std.mem.replaceOwned(u8, arena, args, "\n", " ");
    if (std.mem.eql(u8, line, "{}")) line = "";
    const shown = codepoint_offset(line, ARGS_SHOWN);
    assert(shown <= line.len);
    if (result) |message| assert(message.role == .tool_result);
    try w.writeAll("<details><summary>Tool: ");
    try write_html(w, name);
    if (line.len > 0) {
        try w.writeByte(' ');
        try write_html(w, line[0..shown]);
        if (shown < line.len) try w.writeAll("…");
    }
    const status = if (result) |r| (if (r.is_error) " · error" else "") else " · no result";
    try w.print("{s}</summary>\n\n", .{status});
    if (args.len > 0 and !std.mem.eql(u8, args, "{}")) try write_fenced(w, args, "json");
    if (result) |r| {
        var out = try result_text(arena, r);
        if (out.len > RESULT_BYTES_MAX) {
            var cut: usize = RESULT_BYTES_MAX;
            while (cut > 0 and out[cut] & 0xc0 == 0x80) cut -= 1;
            out = try arena.print(
                "{s}\n… ({d} bytes more)",
                .{ out[0..cut], out.len - cut },
            );
        }
        if (std.mem.trim(u8, out, " \t\r\n").len > 0) try write_fenced(w, out, "");
    }
    try w.writeAll("</details>\n\n");
}

/// The texts of a result, one per line.
fn result_text(arena: Allocator, message: Message) Allocator.Error![]const u8 {
    var texts: std.ArrayList([]const u8) = .empty;
    for (message.blocks) |block| switch (block) {
        .text => |text| try texts.append(arena, text),
        .image, .tool_call => {},
    };
    assert(texts.items.len <= message.blocks.len);
    return std.mem.join(arena, "\n", texts.items);
}

/// The byte offset of codepoint `n` of `text`, or its length.
fn codepoint_offset(text: []const u8, n: u32) usize {
    var count: u32 = 0;
    for (text, 0..) |byte, index| {
        if (byte & 0xc0 == 0x80) continue;
        if (count == n) return index;
        count += 1;
    }
    assert(count <= n);
    return text.len;
}

/// `text` in a code fence longer than any run of backticks in it.
fn write_fenced(w: *Writer, text: []const u8, language: []const u8) Writer.Error!void {
    var longest: usize = 0;
    var run: usize = 0;
    for (text) |byte| {
        run = if (byte == '`') run + 1 else 0;
        longest = @max(longest, run);
    }
    const fence = @max(3, longest + 1);
    assert(fence >= 3);
    assert(fence > longest);
    try w.splatByteAll('`', fence);
    try w.print("{s}\n{s}\n", .{ language, std.mem.trimEnd(u8, text, "\n") });
    try w.splatByteAll('`', fence);
    try w.writeAll("\n\n");
}

fn write_html(w: *Writer, text: []const u8) Writer.Error!void {
    for (text) |byte| switch (byte) {
        '&' => try w.writeAll("&amp;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        else => try w.writeByte(byte),
    };
}

const testing = std.testing;
const schema = @import("../store/schema.zig");
const paths = @import("../platform/paths.zig");

/// A session.db with a meta row and `agent_message` rows (pi's message JSON), and a project.db
/// with subagents of the session, of a subagent and of another session.
fn write_fixture(arena: Allocator, db_path: []const u8, subagents_dir: []const u8) !void {
    var refusal: store.Refusal = .{};
    var db = try store.open(
        .session,
        try arena.dupeSentinel(u8, db_path, 0),
        .read_write,
        &refusal,
    );
    defer db.close();
    try store.ensure(db, schema.in_place.agent_message, &refusal);
    try db.exec(
        "INSERT INTO meta (k, id, created, title) VALUES (0, 's_one', 1, 'Fix the <parser>')",
    );
    const rows = [_][]const u8{
        \\{"role":"user","content":[{"type":"text","text":"Please fix the parser."}],"timestamp":1}
        ,
        \\{"role":"custom","customType":"ymir-skill","content":"HIDDEN SKILL TEXT","timestamp":2}
        ,
        \\{"role":"assistant","content":[{"type":"thinking","thinking":"SECRET THOUGHT"},{"type":"text","text":"Reading it."},{"type":"toolCall","id":"c1","name":"read","arguments":{"path":"src/a.odin"}},{"type":"toolCall","id":"c2","name":"bash","arguments":{"command":"echo ```"}}],"model":"anthropic/claude","stopReason":"toolUse","timestamp":3}
        ,
        \\{"role":"toolResult","toolCallId":"c1","toolName":"read","content":[{"type":"text","text":"package a"}],"isError":false,"timestamp":4}
        ,
        \\{"role":"toolResult","toolCallId":"c2","toolName":"bash","content":[{"type":"text","text":"exit 1"}],"isError":true,"timestamp":5}
        ,
        \\{"role":"assistant","content":[{"type":"text","text":"Fixed."}],"model":"anthropic/claude","stopReason":"stop","timestamp":6}
        ,
    };
    var insert = try db.prepare("INSERT INTO agent_message (at, data) VALUES (1, ?)");
    defer insert.finalize();
    for (rows) |row| {
        insert.reset();
        try insert.bind_text(1, row);
        _ = try insert.step();
    }
    const project_path = try std.fs.path.join(arena, &.{ subagents_dir, "project.db" });
    var project = try store.open(
        .project,
        try arena.dupeSentinel(u8, project_path, 0),
        .read_write,
        &refusal,
    );
    defer project.close();
    try project.exec("INSERT INTO run (id, parent, name, state, created, data) VALUES " ++
        "('yw_a', 's_one', 'builder', 'done', 1, '{\"agent\":\"subagent\"}'), " ++
        "('yw_b', 'yw_a', 'reviewer', 'failed', 2, '{}'), " ++
        "('yw_x', 's_other', 'other', 'done', 3, '{}')");
}

/// The real path of a test's private folder, in `arena`.
fn tmp_root(arena: Allocator, tmp: *const testing.TmpDir) ![]const u8 {
    const relative = try arena.print(".zig-cache/tmp/{s}", .{&tmp.sub_path});
    return paths.real_path(arena, testing.io, relative);
}

fn expect_has(md: []const u8, part: []const u8) !void {
    if (std.mem.find(u8, md, part) != null) return;
    std.debug.print("missing \"{s}\" in:\n{s}\n", .{ part, md });
    return error.TestExpectedContains;
}

fn expect_not(md: []const u8, part: []const u8) !void {
    if (std.mem.find(u8, md, part) == null) return;
    std.debug.print("unexpected \"{s}\" in:\n{s}\n", .{ part, md });
    return error.TestUnexpectedContains;
}

test "session export: fixture session becomes Markdown with texts, folded calls, subagents" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp_root(arena, &tmp);
    try tmp.dir.createDirPath(testing.io, ".ymir/local/sessions/s_one");
    const db_path = try std.fs.path.join(arena, &.{
        root,
        ".ymir/local/sessions/s_one/session.db",
    });
    const subagents = try std.fs.path.join(arena, &.{ root, ".ymir/local" });
    try write_fixture(arena, db_path, subagents);
    const e = try read(arena, db_path, &.{subagents});
    try testing.expectEqualStrings("s_one", e.id);
    try testing.expectEqual(@as(usize, 6), e.messages.len);
    const md = try markdown(arena, e);
    // reference: src/session_export/session_export_test.odin:35 (a0301b53d).
    // Full bytes from the reference renderer's layout for this fixture.
    const expected = "# Fix the <parser>\n\n" ++
        "Session `s_one` · 6 messages · exported from ymir\n\n" ++
        "## User\n\nPlease fix the parser.\n\n" ++
        "## Assistant · anthropic/claude\n\nReading it.\n\n" ++
        "<details><summary>Tool: read {\"path\":\"src/a.odin\"}</summary>\n\n" ++
        "```json\n{\"path\":\"src/a.odin\"}\n```\n\n```\npackage a\n```\n\n</details>\n\n" ++
        "<details><summary>Tool: bash {\"command\":\"echo ```\"} · error</summary>\n\n" ++
        "````json\n{\"command\":\"echo ```\"}\n````\n\n```\nexit 1\n```\n\n</details>\n\n" ++
        "## Assistant · anthropic/claude\n\nFixed.\n\n" ++
        "## Subagents\n\n- `yw_a` · builder · subagent · done\n" ++
        "  - `yw_b` · reviewer · failed\n\n";
    try testing.expectEqualStrings(expected, md);
    try expect_has(md, "# Fix the <parser>\n");
    // The user's and the assistant's texts.
    try expect_has(md, "## User\n\nPlease fix the parser.\n");
    try expect_has(md, "## Assistant · anthropic/claude\n\nReading it.\n");
    try expect_has(md, "Fixed.\n");
    // Each tool call folded with its result; an error marked; a fence longer than the
    // backticks inside.
    try expect_has(md, "<details><summary>Tool: read {\"path\":\"src/a.odin\"}</summary>");
    try expect_has(md, "package a");
    try expect_has(md, "<details><summary>Tool: bash");
    try expect_has(md, " · error</summary>");
    try expect_has(md, "````json\n");
    // Thinking and ymir's hidden messages are left out.
    try expect_not(md, "SECRET THOUGHT");
    try expect_not(md, "HIDDEN SKILL TEXT");
    // The session's subagents, then theirs; another session's are not.
    try expect_has(
        md,
        "## Subagents\n\n- `yw_a` · builder · subagent · done\n" ++
            "  - `yw_b` · reviewer · failed\n",
    );
    try expect_not(md, "yw_x");
    const please = std.mem.find(u8, md, "Please fix").?;
    const reading = std.mem.find(u8, md, "Reading it.").?;
    const fixed = std.mem.find(u8, md, "Fixed.").?;
    try testing.expect(please < reading and reading < fixed);
}

test "session export: a missing session.db is no session" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp_root(arena, &tmp);
    const db_path = try std.fs.path.join(arena, &.{ root, "nope/session.db" });
    try testing.expectError(error.NoSession, read(arena, db_path, &.{}));
}

test "session export: totals match MessageLog.restore_usage and footer cost accounting" {
    const MessageLog = @import("../runner/message_log.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp_root(arena, &tmp);
    try tmp.dir.createDirPath(testing.io, ".ymir/local/sessions/s_totals");
    const db_path = try std.fs.path.join(arena, &.{
        root,
        ".ymir/local/sessions/s_totals/session.db",
    });

    var refusal: store.Refusal = .{};
    var db = try store.open(
        .session,
        try arena.dupeSentinel(u8, db_path, 0),
        .read_write,
        &refusal,
    );
    defer db.close();
    try store.ensure(db, schema.in_place.agent_message, &refusal);

    const rows = [_][]const u8{
        // Reported cost + cache read/write.
        "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"one\"}]," ++
            "\"usage\":{\"input\":1200,\"output\":300,\"cacheRead\":4000,\"cacheWrite\":500," ++
            "\"costAccounting\":{\"reported\":0.0125,\"estimated\":0,\"known\":1," ++
            "\"estimates\":0,\"unknown\":0},\"cost\":{\"total\":0.0125}}}",
        // Estimated cost only (cost.total is 0, costAccounting.estimated carries footer cost).
        "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"two\"}]," ++
            "\"usage\":{\"input\":800,\"output\":250,\"cacheRead\":null,\"cacheWrite\":100," ++
            "\"costAccounting\":{\"reported\":0,\"estimated\":0.0075,\"known\":0," ++
            "\"estimates\":1,\"unknown\":0},\"cost\":{\"total\":0}}}",
        // Legacy row with cost.total only (no costAccounting).
        "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"three\"}]," ++
            "\"usage\":{\"input\":500,\"output\":150,\"cacheRead\":200,\"cacheWrite\":0," ++
            "\"cost\":{\"total\":0.005}}}",
        // Non-assistant row ignored.
        "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"hi\"}]," ++
            "\"usage\":{\"input\":99999,\"output\":99999}}",
    };
    var insert = try db.prepare("INSERT INTO agent_message (at, data) VALUES (1, ?)");
    defer insert.finalize();
    for (rows) |row| {
        insert.reset();
        try insert.bind_text(1, row);
        _ = try insert.step();
    }

    const saved = try MessageLog.restore_usage(testing.allocator, db);
    const footer_cost_usd = finite_non_negative(saved.cost.reported + saved.cost.estimated);

    const exported = try read(arena, db_path, &.{});
    try testing.expect(exported.totals.has_usage);
    try testing.expectEqual(saved.input, exported.totals.input);
    try testing.expectEqual(saved.output, exported.totals.output);
    try testing.expectEqual(saved.cache_read, exported.totals.cache_read);
    try testing.expectEqual(saved.cache_write, exported.totals.cache_write);
    try testing.expectApproxEqAbs(footer_cost_usd, exported.totals.cost_usd, 1e-9);
    try testing.expectEqual(@as(i64, 2500), exported.totals.input);
    try testing.expectEqual(@as(i64, 700), exported.totals.output);
    try testing.expectEqual(@as(i64, 4200), exported.totals.cache_read);
    try testing.expectEqual(@as(i64, 600), exported.totals.cache_write);
    try testing.expectApproxEqAbs(@as(f64, 0.025), exported.totals.cost_usd, 1e-9);
    const md = try markdown(arena, exported);
    try expect_has(
        md,
        "Tokens: 2500 in · 700 out · 4200 cache read · 600 cache write · cost $0.0250",
    );
}
