//! Multi-chip `/workflow:<name>` parser and model directive builder.
//!
//! Users can place one or more `/workflow:<name>` chips anywhere in a prompt (outside code
//! fences and inline backticks). The server keeps the user's visible message clean and prepends
//! a concise `<workflow_directive>` block to `model_prefix` so the model immediately knows
//! which workflow(s) to launch and how to compose multiple workflows.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const contract = @import("contract.zig");
const file_query = @import("../scout/file_query.zig");
const project_workflows = @import("project_workflows.zig");

pub const WORKFLOW_CHIP_PREFIX = "/workflow:";
pub const CHIPS_MAX: usize = 8;
/// Names that the directive gives for a chip with an unknown name.
const NEAREST_MAX: usize = 3;

/// Extracts unique workflow names referenced by `/workflow:<name>` tokens in `text`, preserving
/// first-seen order and skipping fenced code blocks and inline backtick spans.
pub fn parse_names(arena: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    var in_fence = false;
    var fence_char: u8 = 0;
    var fence_width: usize = 0;
    var inline_ticks: usize = 0;

    while (i < text.len) {
        const at_line_start = i == 0 or text[i - 1] == '\n';
        if (inline_ticks == 0 and at_line_start) {
            var j = i;
            while (j < text.len and (text[j] == ' ' or text[j] == '\t')) j += 1;
            if (j < text.len and (text[j] == '`' or text[j] == '~')) {
                const ch = text[j];
                var k = j;
                while (k < text.len and text[k] == ch) k += 1;
                const width = k - j;
                if (width >= 3) {
                    if (!in_fence) {
                        in_fence = true;
                        fence_char = ch;
                        fence_width = width;
                    } else if (ch == fence_char and width >= fence_width) {
                        in_fence = false;
                        fence_char = 0;
                        fence_width = 0;
                    }
                    // Skip rest of fence line.
                    while (k < text.len and text[k] != '\n') k += 1;
                    i = if (k < text.len) k + 1 else k;
                    continue;
                }
            }
        }
        if (in_fence) {
            i += 1;
            continue;
        }
        if (text[i] == '`') {
            var k = i;
            while (k < text.len and text[k] == '`') k += 1;
            const width = k - i;
            if (inline_ticks == 0) {
                inline_ticks = width;
            } else if (width == inline_ticks) {
                inline_ticks = 0;
            }
            i = k;
            continue;
        }
        if (inline_ticks > 0) {
            i += 1;
            continue;
        }

        const boundary = i == 0 or
            std.ascii.isWhitespace(text[i - 1]) or
            text[i - 1] == '(' or
            text[i - 1] == '[';
        if (boundary and std.mem.startsWith(u8, text[i..], WORKFLOW_CHIP_PREFIX)) {
            const name_start = i + WORKFLOW_CHIP_PREFIX.len;
            var name_end = name_start;
            while (name_end < text.len and is_name_byte(text[name_end])) name_end += 1;
            const trailing_ok = name_end == text.len or
                std.ascii.isWhitespace(text[name_end]) or
                is_trailing_punct(text[name_end]);
            const raw_name = text[name_start..name_end];
            if (trailing_ok and raw_name.len > 0 and raw_name.len <= project_workflows.NAME_MAX) {
                if (!contains_name(names.items, raw_name) and names.items.len < CHIPS_MAX) {
                    try names.append(arena, raw_name);
                }
                i = name_end;
                continue;
            }
        }
        i += 1;
    }
    return names.items;
}

fn is_name_byte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

fn is_trailing_punct(c: u8) bool {
    return c == ',' or c == '.' or c == ';' or c == ':' or
        c == '!' or c == '?' or c == ')' or c == ']';
}

fn contains_name(items: []const []const u8, needle: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

/// Resolves any `/workflow:<name>` chips in `text` and formats a concise `<workflow_directive>`
/// prefix for `model_prefix`. Returns `""` when no workflow chips are present.
pub fn build_directive(
    arena: Allocator,
    io: Io,
    workspace: []const u8,
    home: []const u8,
    text: []const u8,
) Allocator.Error![]const u8 {
    const names = try parse_names(arena, text);
    if (names.len == 0) return "";

    const catalog = try project_workflows.list_catalog(arena, io, workspace, home);
    defer {
        for (catalog) |*entry| entry.deinit(arena);
        arena.free(catalog);
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    write_directive(arena, &out.writer, catalog, names) catch return error.OutOfMemory;
    return out.written();
}

fn write_directive(
    arena: Allocator,
    w: *std.Io.Writer,
    catalog: []const project_workflows.CatalogEntry,
    names: []const []const u8,
) !void {
    try w.writeAll("<workflow_directive>\n");
    var known: std.ArrayList([]const u8) = .empty;
    for (names) |name| {
        if (find_in_catalog(catalog, name) != null) try known.append(arena, name);
    }
    if (known.items.len > 0) try w.writeAll(
        "The user selected this with a chip. Write the task and make the call, not the work " ++
            "itself. This text is complete: do not search files, read the workflow source or " ++
            "call workflow.catalog first.\n",
    );
    for (names) |name| {
        if (find_in_catalog(catalog, name)) |entry| {
            try w.writeAll(try contract.of_entry(arena, entry.*));
            try w.writeByte('\n');
            continue;
        }
        try w.print("/workflow:{s} does not exist; nearest names: ", .{name});
        for (try nearest_names(arena, catalog, name), 0..) |near, i| {
            if (i > 0) try w.writeAll(", ");
            try w.writeAll(near);
        }
        try w.writeAll(". Ask the user which one; do not start another workflow.\n");
    }
    if (known.items.len > 1) {
        try w.writeAll("In sequence: workflow.start{name=\"pipeline\", args={task=\"...\", " ++
            "workflows={");
        for (known.items, 0..) |name, i| {
            if (i > 0) try w.writeAll(", ");
            try w.print("\"{s}\"", .{name});
        }
        try w.writeAll("}}}. Independent: one call each, then workflow.wait{ids={...}}.\n");
    }
    try w.writeAll("</workflow_directive>");
}

/// The names of `catalog` with the least edit distance to `name`; a name that contains it, or
/// that it contains, is nearer than any other.
fn nearest_names(
    arena: Allocator,
    catalog: []const project_workflows.CatalogEntry,
    name: []const u8,
) Allocator.Error![]const []const u8 {
    const Near = struct {
        name: []const u8,
        distance: usize,

        fn less(_: void, a: @This(), b: @This()) bool {
            return a.distance < b.distance;
        }
    };
    var all: std.ArrayList(Near) = .empty;
    for (catalog) |entry| {
        const inside = std.ascii.findIgnoreCase(entry.name, name) != null or
            std.ascii.findIgnoreCase(name, entry.name) != null;
        try all.append(arena, .{
            .name = entry.name,
            .distance = if (inside) 0 else file_query.edit_distance_ci(name, entry.name),
        });
    }
    std.mem.sort(Near, all.items, {}, Near.less);
    var names: std.ArrayList([]const u8) = .empty;
    for (all.items[0..@min(all.items.len, NEAREST_MAX)]) |near| try names.append(arena, near.name);
    return names.items;
}

fn find_in_catalog(
    catalog: []const project_workflows.CatalogEntry,
    name: []const u8,
) ?*const project_workflows.CatalogEntry {
    for (catalog) |*entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry;
    }
    return null;
}

const testing = std.testing;

test "prompt_chips: parses single, multiple, deduplicated, and skips code spans/fences" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text =
        \\Run /workflow:adversarial then /workflow:review_panel and /workflow:adversarial again.
        \\Ignore `/workflow:ignored_inline` and:
        \\```
        \\/workflow:ignored_fence
        \\```
        \\Also include /workflow:judge, please!
    ;
    const names = try parse_names(arena, text);
    try testing.expectEqual(@as(usize, 3), names.len);
    try testing.expectEqualStrings("adversarial", names[0]);
    try testing.expectEqualStrings("review_panel", names[1]);
    try testing.expectEqualStrings("judge", names[2]);
}

test "prompt_chips: builds directive for single, multi-workflow composition, and unknown chip" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    const empty = try build_directive(arena, io, "", "", "plain prompt without chips");
    try testing.expectEqualStrings("", empty);

    const single = try build_directive(arena, io, "", "", "/workflow:judge verify auth");
    try testing.expect(std.mem.find(u8, single, "<workflow_directive>") != null);
    try testing.expect(std.mem.find(u8, single, "workflow.start{name=\"judge\"") != null);

    const multi = try build_directive(
        arena,
        io,
        "",
        "",
        "/workflow:adversarial /workflow:review_panel harden parser",
    );
    try testing.expect(std.mem.find(
        u8,
        multi,
        "call: workflow.start{name=\"adversarial\"",
    ) != null);
    try testing.expect(std.mem.find(u8, multi, "name=\"pipeline\"") != null);
    try testing.expect(std.mem.find(u8, multi, "\"adversarial\", \"review_panel\"") != null);

    const unknown = try build_directive(arena, io, "", "", "/workflow:adversaril fix");
    try testing.expect(std.mem.find(
        u8,
        unknown,
        "/workflow:adversaril does not exist; nearest names: adversarial, ",
    ) != null);
    try testing.expect(std.mem.find(u8, unknown, "workflow.start{") == null);
}
