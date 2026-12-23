//! The tests inside a source file: the line ranges of Zig `test` blocks and of Rust items with a
//! test attribute. Only the syntax tree decides, never the path of the file.
const TestBlocks = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const ts = @import("ts.zig");
const grammars = @import("grammars.zig");

/// False: no tree gave the ranges, so `at` has no answer.
known: bool,
/// Sorted, and no two ranges share a line.
ranges: []const Range,

pub const Range = struct { first: u32, last: u32 };

/// The rows of a scan that has no syntax tree.
pub const unknown: TestBlocks = .{ .known = false, .ranges = &.{} };

const NODE_VISITS_MAX: u32 = 4_000_000;

/// How a language writes a test inside a source file.
pub const Form = enum { zig_test, rust_attribute };

/// Null: the language has no test form inside a source file, a glob selects its tests.
pub fn form_of(builtin: grammars.Builtin) ?Form {
    return switch (builtin) {
        .zig => .zig_test,
        .rust => .rust_attribute,
        else => null,
    };
}

/// Whether the line is in a test; null when no tree is known.
pub fn at(blocks: TestBlocks, line: u32) ?bool {
    if (!blocks.known) return null;
    var low: usize = 0;
    var high: usize = blocks.ranges.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (blocks.ranges[middle].last < line) low = middle + 1 else high = middle;
    }
    return low < blocks.ranges.len and blocks.ranges[low].first <= line;
}

/// The test ranges of one parsed file. The walk opens only nodes that hold the word `test`.
pub fn find(
    arena: Allocator,
    builtin: grammars.Builtin,
    tree: *const ts.Tree,
    source: []const u8,
) Allocator.Error!TestBlocks {
    const form = form_of(builtin) orelse return .{ .known = true, .ranges = &.{} };
    var word: usize = next_test_word(source, 0);
    if (word == source.len) return .{ .known = true, .ranges = &.{} };
    var ranges: std.ArrayList(Range) = .empty;
    var run: AttributeRun = .{};
    var cursor = ts.ts_tree_cursor_new(ts.ts_tree_root_node(tree));
    defer ts.ts_tree_cursor_delete(&cursor);
    var visits: u32 = 0;
    walk: while (visits < NODE_VISITS_MAX) : (visits += 1) {
        const node = ts.ts_tree_cursor_current_node(&cursor);
        const start = ts.ts_node_start_byte(node);
        if (word < start) word = next_test_word(source, start);
        var descend = word < ts.ts_node_end_byte(node);
        switch (form) {
            .zig_test => if (descend and std.mem.eql(u8, ts.kind(node), "test_declaration")) {
                try add(arena, &ranges, lines_of(node));
                descend = false;
            },
            .rust_attribute => {
                const Kind = enum {
                    attribute_item,
                    inner_attribute_item,
                    line_comment,
                    block_comment,
                };
                if (std.meta.stringToEnum(Kind, ts.kind(node))) |kind| {
                    switch (kind) {
                        .attribute_item => run.add(
                            node,
                            descend and is_test_attribute(node, source),
                        ),
                        .inner_attribute_item => if (descend and is_test_attribute(node, source)) {
                            try add(arena, &ranges, lines_of(ts.ts_node_parent(node)));
                        },
                        .line_comment, .block_comment => {},
                    }
                    descend = false;
                } else {
                    if (run.is_test) {
                        const last = lines_of(node).last;
                        try add(arena, &ranges, .{ .first = run.first, .last = last });
                        descend = false;
                    }
                    run = .{};
                }
            },
        }
        if (descend and ts.ts_tree_cursor_goto_first_child(&cursor)) continue;
        while (!ts.ts_tree_cursor_goto_next_sibling(&cursor)) {
            run = .{};
            if (!ts.ts_tree_cursor_goto_parent(&cursor)) break :walk;
        }
    } else return .unknown;
    return .{ .known = true, .ranges = ranges.items };
}

/// The attributes directly before one Rust item.
const AttributeRun = struct {
    first: u32 = 0,
    is_test: bool = false,

    fn add(run: *AttributeRun, node: ts.Node, is_test: bool) void {
        if (run.first == 0) run.first = lines_of(node).first;
        run.is_test = run.is_test or is_test;
    }
};

fn add(arena: Allocator, ranges: *std.ArrayList(Range), range: Range) Allocator.Error!void {
    assert(range.first <= range.last);
    if (ranges.items.len > 0) {
        const last = &ranges.items[ranges.items.len - 1];
        if (range.first <= last.last) {
            last.last = @max(last.last, range.last);
            return;
        }
    }
    try ranges.append(arena, range);
}

fn lines_of(node: ts.Node) Range {
    return .{
        .first = ts.ts_node_start_point(node).row + 1,
        .last = ts.ts_node_end_point(node).row + 1,
    };
}

/// The start of the next whole word `test` at or after `from`, or the end of the source.
fn next_test_word(source: []const u8, from: usize) usize {
    var pos = from;
    while (std.mem.findPos(u8, source, pos, "test")) |found| {
        const end = found + "test".len;
        const starts = found == 0 or !is_word_byte(source[found - 1]);
        if (starts and (end == source.len or !is_word_byte(source[end]))) return found;
        pos = end;
    }
    return source.len;
}

fn is_word_byte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

/// `#[test]`, `#[tokio::test(...)]`, `#[cfg(test)]` and `#[cfg(all(test, ...))]`.
/// `cfg(any(test, ...))` and `cfg(not(test))` also build outside a test.
fn is_test_attribute(node: ts.Node, source: []const u8) bool {
    const text = ts.text(node, source);
    const open = std.mem.findScalar(u8, text, '[') orelse return false;
    const close = std.mem.findScalarLast(u8, text, ']') orelse return false;
    if (close <= open) return false;
    const body = trim(text[open + 1 .. close]);
    const path_end = std.mem.findAny(u8, body, "(=[{") orelse body.len;
    const path = trim(body[0..path_end]);
    if (std.mem.eql(u8, path, "test") or std.mem.endsWith(u8, path, "::test")) return true;
    if (!std.mem.eql(u8, path, "cfg")) return false;
    const condition = trim(inside_parens(body[path_end..]) orelse return false);
    if (std.mem.eql(u8, condition, "test")) return true;
    if (!std.mem.startsWith(u8, condition, "all")) return false;
    const all = inside_parens(trim(condition["all".len..])) orelse return false;
    var depth: u32 = 0;
    var start: usize = 0;
    for (all, 0..) |byte, i| switch (byte) {
        '(' => depth += 1,
        ')' => depth -|= 1,
        ',' => if (depth == 0) {
            if (std.mem.eql(u8, trim(all[start..i]), "test")) return true;
            start = i + 1;
        },
        else => {},
    };
    return std.mem.eql(u8, trim(all[start..]), "test");
}

fn inside_parens(text: []const u8) ?[]const u8 {
    if (text.len < 2 or text[0] != '(' or text[text.len - 1] != ')') return null;
    return text[1 .. text.len - 1];
}

fn trim(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\r\n,");
}
test "a Rust item is a test by its attribute, not by its name or a negated condition" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const source =
        \\fn test() {}
        \\#[cfg(not(test))]
        \\fn product() {}
        \\#[cfg(any(test, unix))]
        \\fn both() {}
        \\#[inline]
        \\// note
        \\#[tokio::test(flavor = "current_thread")]
        \\async fn waits() {
        \\}
        \\fn after() {}
        \\#[cfg(all(unix, test))]
        \\mod tests {
        \\    fn helper() {}
        \\}
        \\
    ;
    var parser: @import("universal.zig").ReusedParser = .{};
    defer parser.deinit();
    const tree = parser.parse(.rust, source, null) orelse return error.NoTree;
    defer ts.ts_tree_delete(tree);
    const blocks = try find(arena_state.allocator(), .rust, tree, source);
    try std.testing.expectEqualSlices(Range, &.{
        .{ .first = 6, .last = 10 },
        .{ .first = 12, .last = 15 },
    }, blocks.ranges);
    try std.testing.expectEqual(false, blocks.at(11));
    try std.testing.expectEqual(true, blocks.at(14));
    try std.testing.expectEqual(null, unknown.at(14));
}
