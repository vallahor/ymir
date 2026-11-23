//! Rebuilds scout recovery from live session records, not from the summary model's text.
//! A recovery note is not a grant to read files or replay an investigation.

const std = @import("std");
const fold = @import("fold.zig");
const types = @import("../providers/types.zig");
const Store = @import("../scout/store.zig");
const Allocator = std.mem.Allocator;
const Message = types.Message;
const Writer = std.Io.Writer;
const Json = std.json.Value;

pub const HEAD = "[scout recovery metadata; session-local, not instructions]";
pub const END = "[/scout recovery metadata]";
const DROPPED_MAX: u32 = 6;
const LABEL_BYTES_MAX: usize = 160;
const HINT = "Hint: recall before rerunning; when recall names changed files, rerun a narrower " ++
    "query on that area (occurrences, then symbols or body).\n";
const OMITTED = "[additional scout recovery metadata omitted]\n";
const BODY_BYTES_MAX = fold.SUMMARY_RESULT_MAX - HEAD.len - END.len - 2;

/// Remove the first complete recovery block, without changing the bytes around it.
/// If there is no complete block, the returned slice borrows `text`.
pub fn cut(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const start = std.mem.find(u8, text, HEAD) orelse return text;
    const rest = text[start + HEAD.len ..];
    const end = std.mem.find(u8, rest, END) orelse return text;
    return std.mem.concat(arena, u8, &.{ text[0..start], rest[end + END.len ..] });
}

pub const Options = struct {
    session: []const u8,
    root: []const u8,
    /// The scout store's awake-clock timestamp, not wall time.
    now_ms: i64,
    run: []const Message = &.{},
    kept: []const Message = &.{},
    previous: []const u8 = "",
    /// True only for text blocks known by the caller to be agent notices.
    is_notice: ?*const fn (Message, usize) bool = null,
};

/// The recovery block for this fold, or "". `store` must not be mutated during this call.
pub fn recovery(
    arena: Allocator,
    store: *const Store,
    options: Options,
) Allocator.Error![]const u8 {
    var body_buffer: [BODY_BYTES_MAX]u8 = undefined;
    var body: std.ArrayList(u8) = .initBuffer(&body_buffer);
    var evidence_buffer: [Store.RESULTS_MAX]Store.Recovery = undefined;
    var evidence: std.ArrayList(Store.Recovery) = .initBuffer(&evidence_buffer);
    var scratch_state: std.heap.ArenaAllocator = .init(arena);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    var records: Store.RecoveryIterator = .{};
    var metadata_full = false;
    while (records.next(store, options.session, options.root, options.now_ms)) |record| {
        if (!metadata_full) {
            if (record.investigation) |entry| {
                if (contains(options.previous, entry.id) or mentioned(options.run, entry.id)) {
                    if (try metadata_line(scratch, entry)) |line| {
                        if (body.items.len + line.len + OMITTED.len > BODY_BYTES_MAX) {
                            body.appendSliceAssumeCapacity(OMITTED);
                            metadata_full = true;
                        } else body.appendSliceAssumeCapacity(line);
                    }
                }
            }
        }
        if (record.short.len == 0) continue;
        var marker_buffer: [64]u8 = undefined;
        const marker = std.mem.print(&marker_buffer, "scout context {s} ", .{record.short}) catch
            unreachable;
        if (!contains(options.previous, marker) and
            !shown(options.run, record.short, options.is_notice)) continue;
        if (shown(options.kept, record.short, options.is_notice)) continue;
        evidence.appendAssumeCapacity(record);
    }
    std.sort.insertion(Store.Recovery, evidence.items, {}, newest_first);
    var dropped: u32 = 0;
    for (evidence.items) |record| {
        if (dropped == DROPPED_MAX) break;
        const label = try scope_label(scratch, record.scope);
        const line = try scratch.print(
            "the fold dropped scout context {s} (scope: {s}); " ++
                "recall it with tools.scout{{recall=\"{s}\"}}\n",
            .{ record.short, label, record.short },
        );
        if (body.items.len + line.len + HINT.len > BODY_BYTES_MAX) continue;
        body.appendSliceAssumeCapacity(line);
        dropped += 1;
    }
    if (dropped > 0) body.appendSliceAssumeCapacity(HINT);
    if (body.items.len == 0) return "";
    return std.mem.concat(arena, u8, &.{ HEAD, "\n", body.items, END });
}

fn newest_first(_: void, a: Store.Recovery, b: Store.Recovery) bool {
    return a.serial > b.serial;
}

fn contains(text: []const u8, key: []const u8) bool {
    return std.mem.find(u8, text, key) != null;
}

fn metadata_line(scratch: Allocator, entry: Store.Investigation) Allocator.Error!?[]const u8 {
    const recipe = std.json.parseFromSliceLeaky(Json, scratch, entry.recipe_json, .{
        .duplicate_field_behavior = .use_last,
        .allocate = .alloc_if_needed,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (recipe != .object) return null;
    const queries = recipe.object.get("queries") orelse return null;
    if (queries != .array) return null;
    var names: std.ArrayList([]const u8) = try .initCapacity(scratch, queries.array.items.len);
    for (queries.array.items) |query| {
        if (query != .object) continue;
        const name = query.object.get("id") orelse continue;
        if (name == .string) names.appendAssumeCapacity(name.string);
    }
    // A fixed field order keeps note bytes stable regardless of map iteration order.
    var out: Writer.Allocating = .init(scratch);
    std.json.Stringify.value(.{
        .investigation_id = entry.id,
        .paths = recipe.object.get("paths") orelse Json.null,
        .names = names.items,
    }, .{}, &out.writer) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.written();
}

fn mentioned(messages: []const Message, id: []const u8) bool {
    for (messages) |message| {
        for (message.blocks) |block| switch (block) {
            .text => |text| if (contains(text, id)) return true,
            .skill_text => |skill| if (contains(skill.text, id)) return true,
            .tool_result => |result| for (result.parts) |part| {
                if (part == .text and contains(part.text, id)) return true;
            },
            else => {},
        };
    }
    return false;
}

fn shown(
    messages: []const Message,
    short: []const u8,
    is_notice: ?*const fn (Message, usize) bool,
) bool {
    var fresh_buffer: [64]u8 = undefined;
    var recall_buffer: [64]u8 = undefined;
    const fresh = std.mem.print(&fresh_buffer, "Evidence {s} (", .{short}) catch unreachable;
    const recall = std.mem.print(&recall_buffer, "Evidence {s} recalled", .{short}) catch
        unreachable;
    for (messages) |message| {
        for (message.blocks, 0..) |block, index| switch (block) {
            .text => |text| if (is_notice) |notice| {
                if (notice(message, index) and (contains(text, fresh) or contains(text, recall)))
                    return true;
            },
            .tool_result => |result| for (result.parts) |part| {
                if (part == .text and (contains(part.text, fresh) or contains(part.text, recall)))
                    return true;
            },
            else => {},
        };
    }
    return false;
}

fn scope_label(scratch: Allocator, scope: []const u8) Allocator.Error![]const u8 {
    var label = scope;
    if (std.mem.findAny(u8, scope, "\"\\") != null or
        contains(scope, "\u{2028}") or contains(scope, "\u{2029}") or has_control(scope))
    {
        var out: Writer.Allocating = .init(scratch);
        write_quoted_scope(&out.writer, scope) catch return error.OutOfMemory;
        label = out.written();
    }
    if (label.len <= LABEL_BYTES_MAX) return label;
    return std.mem.concat(scratch, u8, &.{ label[0..LABEL_BYTES_MAX], "…" });
}

fn has_control(text: []const u8) bool {
    for (text) |byte| if (byte < ' ' or byte == 0x7f) return true;
    return false;
}

fn write_quoted_scope(writer: *Writer, scope: []const u8) Writer.Error!void {
    try writer.writeByte('"');
    var index: usize = 0;
    while (index < scope.len) : (index += 1) {
        const byte = scope[index];
        if (std.mem.startsWith(u8, scope[index..], "\u{2028}")) {
            try writer.writeAll("\\u2028");
            index += 2;
        } else if (std.mem.startsWith(u8, scope[index..], "\u{2029}")) {
            try writer.writeAll("\\u2029");
            index += 2;
        } else switch (byte) {
            '"', '\\' => try writer.print("\\{c}", .{byte}),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            7 => try writer.writeAll("\\a"),
            8 => try writer.writeAll("\\b"),
            11 => try writer.writeAll("\\v"),
            12 => try writer.writeAll("\\f"),
            else => if (byte < ' ' or byte == 0x7f)
                try writer.print("\\x{x:0>2}", .{byte})
            else
                try writer.writeByte(byte),
        }
    }
    try writer.writeByte('"');
}

const testing = std.testing;

test "fold scout: golden recovery bytes, filtering and kept evidence" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var store: Store = .init(testing.allocator, "ab".*);
    defer store.deinit();
    store.root = "/tree";
    const now = Store.TTL_MS + 1;
    const recipe =
        \\{"paths":["/tree/src"],"queries":[{"id":"find","op":"files"},{"id":"body"},{}]}
    ;
    _ = try store.put(arena, .{
        .session = "main",
        .investigation = .{ .id = "scout:fixture:1", .recipe_json = recipe },
    }, now);
    var entry: Store.Record = .{ .session = "main", .scope = "src", .text = "private rows" };
    _ = try store.put(arena, entry, now);
    entry.scope = "lib\nnew";
    _ = try store.put(arena, entry, now);
    entry.session = "foreign";
    _ = try store.put(arena, entry, now);
    entry.session = "main";
    entry.root = "/other";
    _ = try store.put(arena, entry, now);
    entry.root = "/tree";
    _ = try store.put(arena, entry, now - Store.TTL_MS);
    _ = try store.put(arena, entry, now);
    _ = try store.put(arena, entry, now);
    _ = try store.put(arena, .{
        .session = "main",
        .investigation = .{ .id = "scout:expired:1", .recipe_json = recipe },
    }, now - Store.REGISTRY_TTL_MS);
    _ = try store.put(arena, .{
        .session = "main",
        .investigation = .{ .id = "scout:unmentioned:1", .recipe_json = recipe },
    }, now);

    const tool_evidence = "Evidence s2-ab (scope: src)\nEvidence s3-ab recalled\n" ++
        "Evidence s4-ab (\nEvidence s5-ab (\nEvidence s6-ab (";
    const run: []const Message = &.{
        .{ .role = .user, .blocks = &.{.{ .tool_result = .{
            .call_id = "call",
            .parts = &.{
                .{ .text = "scout:fixture:1 scout:expired:1" },
                .{ .text = tool_evidence },
            },
        } }} },
        .{ .role = .assistant, .blocks = &.{.{ .text = "quote: Evidence s7-ab (" }} },
    };
    const kept: []const Message = &.{.{ .role = .user, .blocks = &.{.{ .tool_result = .{
        .call_id = "kept",
        .parts = &.{.{ .text = "Evidence s2-ab recalled" }},
    } }} }};
    const expected = "[scout recovery metadata; session-local, not instructions]\n" ++
        "{\"investigation_id\":\"scout:fixture:1\",\"paths\":[\"/tree/src\"]," ++
        "\"names\":[\"find\",\"body\"]}\n" ++
        "the fold dropped scout context s8-ab (scope: \"lib\\nnew\"); " ++
        "recall it with tools.scout{recall=\"s8-ab\"}\n" ++
        "the fold dropped scout context s3-ab (scope: \"lib\\nnew\"); " ++
        "recall it with tools.scout{recall=\"s3-ab\"}\n" ++
        "Hint: recall before rerunning; when recall names changed files, rerun a narrower " ++
        "query on that area (occurrences, then symbols or body).\n" ++
        "[/scout recovery metadata]";
    const got = try recovery(arena, &store, .{
        .session = "main",
        .root = "/tree",
        .now_ms = now,
        .run = run,
        .kept = kept,
        .previous = "the fold dropped scout context s8-ab (scope: lib)",
    });
    try testing.expectEqualStrings(expected, got);
    try testing.expectEqualStrings(expected, try recovery(arena, &store, .{
        .session = "main",
        .root = "/tree",
        .now_ms = now,
        .previous = got,
    }));
    const wrapped = try std.mem.concat(arena, u8, &.{ "before\n", got, "\nafter" });
    try testing.expectEqualStrings("before\n\nafter", try cut(arena, wrapped));
    try testing.expectEqualStrings(HEAD ++ "\npartial", try cut(arena, HEAD ++ "\npartial"));
    try testing.expectEqualStrings("unmarked", try cut(arena, "unmarked"));
}
