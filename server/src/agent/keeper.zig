//! Keeper triage (W1): classifies untriaged `said` backlog rows into `request`, `constraint`,
//! or `ack` using a cheap side call, verifying in code that every classified span is a verbatim
//! substring of its source `said` row. Original `said` rows are never dropped, rejected, or
//! altered in text.

const std = @import("std");
const Allocator = std.mem.Allocator;
const backlog = @import("../subagent/backlog.zig");

/// Untriaged `said` row count that triggers keeper triage outside a fold.
pub const TRIAGE_THRESHOLD: u32 = 5;
/// Maximum untriaged `said` rows sent in one keeper side call.
pub const BATCH_MAX: u32 = backlog.BLOCK_ITEMS_MAX;
/// Maximum output tokens requested for a keeper side call.
pub const MAX_OUTPUT_TOKENS: u32 = 1024;
/// Maximum trimmed bytes of a `said` row eligible for whole-row `ack` triage.
pub const ACK_MAX_BYTES: usize = backlog.ACK_MAX_BYTES;

/// Closed set of keeper classifications.
pub const Class = backlog.TriageClass;
/// One validated classification entry.
pub const Classification = backlog.TriageEntry;

/// Closed set of keeper run outcomes.
pub const Outcome = enum {
    ok,
    nothing_to_do,
    provider_error,
    timeout,
    unparseable,
    invalid_span,
    store_error,
};

/// Why a keeper triage pass was triggered.
pub const Trigger = enum {
    before_fold,
    threshold,
};

pub const ParseResult = union(enum) {
    ok: []const Classification,
    failed: Outcome,
};

pub const SYSTEM_PROMPT =
    "Classify each user message into one or more entries with kind " ++
    "\"request\", \"constraint\", or \"ack\". " ++
    "Return ONLY a JSON array of objects: " ++
    "[{\"id\": <number>, \"kind\": \"request\"|\"constraint\"|\"ack\", " ++
    "\"span\": \"<verbatim substring>\"}]. " ++
    "Every span MUST be an exact verbatim substring copied from that message's text. " ++
    "Do not paraphrase, invent text, or add commentary.";

/// Formats untriaged `said` rows as a JSON array for the keeper prompt.
pub fn request_text(arena: Allocator, rows: []const backlog.Item) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    errdefer out.deinit();
    const w = &out.writer;
    w.writeAll("Classify these user messages:\n[") catch return error.OutOfMemory;
    for (rows, 0..) |row, i| {
        if (i > 0) w.writeAll(",") catch return error.OutOfMemory;
        w.print("{{\"id\":{d},\"text\":", .{row.id}) catch return error.OutOfMemory;
        std.json.Stringify.value(row.text, .{}, w) catch return error.OutOfMemory;
        w.writeAll("}") catch return error.OutOfMemory;
    }
    w.writeAll("]") catch return error.OutOfMemory;
    return out.written();
}

/// Parses the provider reply at the edge (string -> `Class` enum) and verifies in code that each
/// span is a non-empty verbatim substring of its source `said` row.
pub fn parse_and_validate(
    arena: Allocator,
    reply: []const u8,
    rows: []const backlog.Item,
) Allocator.Error!ParseResult {
    const trimmed = strip_fence(std.mem.trim(u8, reply, " \t\r\n"));
    if (trimmed.len == 0) return .{ .failed = .unparseable };

    const parsed = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        trimmed,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = .unparseable },
    };

    const array = switch (parsed) {
        .array => |arr| arr.items,
        .object => |obj| blk: {
            const items_val = obj.get("items") orelse return .{ .failed = .unparseable };
            if (items_val != .array) return .{ .failed = .unparseable };
            break :blk items_val.array.items;
        },
        else => return .{ .failed = .unparseable },
    };
    if (array.len == 0) return .{ .failed = .unparseable };

    var out: std.ArrayList(Classification) = .empty;
    for (array) |elem| {
        if (elem != .object) return .{ .failed = .unparseable };
        const id_val = elem.object.get("id") orelse return .{ .failed = .unparseable };
        const kind_val = elem.object.get("kind") orelse return .{ .failed = .unparseable };
        const span_val = elem.object.get("span") orelse return .{ .failed = .unparseable };
        if (id_val != .integer or kind_val != .string or span_val != .string) {
            return .{ .failed = .unparseable };
        }
        const class = std.meta.stringToEnum(Class, kind_val.string) orelse
            return .{ .failed = .unparseable };
        const row = find_row(rows, id_val.integer) orelse return .{ .failed = .unparseable };
        const span = span_val.string;
        if (std.mem.trim(u8, span, " \t\r\n").len == 0) return .{ .failed = .invalid_span };
        if (span.len > backlog.TEXT_BYTES_MAX) return .{ .failed = .invalid_span };
        if (std.mem.find(u8, row.text, span) == null) return .{ .failed = .invalid_span };
        try out.append(arena, .{
            .said_id = row.id,
            .class = class,
            .span = try arena.dupe(u8, span),
        });
    }
    return .{ .ok = out.items };
}

/// Whether `failure` text describes a transport timeout.
pub fn is_timeout_failure(failure: ?[]const u8) bool {
    const text = failure orelse return false;
    return std.ascii.findIgnoreCase(text, "timed out") != null or
        std.ascii.findIgnoreCase(text, "timeout") != null or
        std.mem.find(u8, text, "curl: (28)") != null;
}

fn find_row(rows: []const backlog.Item, id: i64) ?backlog.Item {
    for (rows) |row| {
        if (row.id == id) return row;
    }
    return null;
}

fn strip_fence(text: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, text, "```")) return text;
    const first_nl = std.mem.findScalar(u8, text, '\n') orelse return text;
    const after_head = text[first_nl + 1 ..];
    const end_fence = std.mem.lastIndexOf(u8, after_head, "```") orelse return text;
    return std.mem.trim(u8, after_head[0..end_fence], " \t\r\n");
}

const testing = std.testing;

test "keeper S9 A4/A5: parse_and_validate enforces enum kinds and verbatim spans" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const rows = [_]backlog.Item{
        .{
            .id = 10,
            .kind = .said,
            .text = "Please add CSV export. Never drop user rows.",
            .state = .open,
            .created = 1,
            .updated = 1,
        },
        .{
            .id = 11,
            .kind = .said,
            .text = "Sounds good, thanks!",
            .state = .open,
            .created = 2,
            .updated = 2,
        },
    };

    // Valid verbatim spans (including two spans from one said row).
    const ok_res = try parse_and_validate(
        arena,
        "[{\"id\":10,\"kind\":\"request\",\"span\":\"Please add CSV export.\"}," ++
            "{\"id\":10,\"kind\":\"constraint\",\"span\":\"Never drop user rows.\"}," ++
            "{\"id\":11,\"kind\":\"ack\",\"span\":\"Sounds good, thanks!\"}]",
        &rows,
    );
    switch (ok_res) {
        .ok => |items| {
            try testing.expectEqual(@as(usize, 3), items.len);
            try testing.expectEqual(Class.request, items[0].class);
            try testing.expectEqualStrings("Please add CSV export.", items[0].span);
            try testing.expectEqual(Class.constraint, items[1].class);
            try testing.expectEqualStrings("Never drop user rows.", items[1].span);
            try testing.expectEqual(Class.ack, items[2].class);
        },
        .failed => return error.TestUnexpectedResult,
    }

    // Altered / invented text (not a verbatim substring) -> invalid_span.
    const invented = try parse_and_validate(
        arena,
        "[{\"id\":10,\"kind\":\"request\",\"span\":\"Add JSON export.\"}]",
        &rows,
    );
    try testing.expectEqual(ParseResult{ .failed = .invalid_span }, invented);

    // Unknown kind string at the edge -> unparseable (closed enum set).
    const bad_kind = try parse_and_validate(
        arena,
        "[{\"id\":10,\"kind\":\"drop\",\"span\":\"Please add CSV export.\"}]",
        &rows,
    );
    try testing.expectEqual(ParseResult{ .failed = .unparseable }, bad_kind);

    // Unparseable JSON -> unparseable.
    const bad_json = try parse_and_validate(arena, "not json at all", &rows);
    try testing.expectEqual(ParseResult{ .failed = .unparseable }, bad_json);

    // Unknown row id -> unparseable.
    const bad_id = try parse_and_validate(
        arena,
        "[{\"id\":999,\"kind\":\"request\",\"span\":\"Please add CSV export.\"}]",
        &rows,
    );
    try testing.expectEqual(ParseResult{ .failed = .unparseable }, bad_id);
}
