//! The tests inside a source file: the line ranges of the nodes that the grammar's `Form` calls a
//! test. Only the syntax tree decides, never the path of the file.
const TestBlocks = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const ts = @import("ts.zig");
const grammars = @import("grammars.zig");
const import_config = @import("import_config.zig");

/// False: no tree gave the ranges, so `at` has no answer.
known: bool,
/// Sorted, and no two ranges share a line.
ranges: []const Range,

pub const Range = struct { first: u32, last: u32 };

/// The rows of a scan that has no syntax tree.
pub const unknown: TestBlocks = .{ .known = false, .ranges = &.{} };

const NODE_VISITS_MAX: u32 = 4_000_000;

/// How a language writes a test inside a source file, as node kinds of its grammar. The
/// `lower.tests` field of the language in `imports.zon` holds it.
pub const Form = struct {
    /// Each test holds this whole word: the walk opens no other node.
    word: []const u8,
    /// Nodes that are a test.
    blocks: []const []const u8 = &.{},
    /// Null: no attribute makes a test.
    attribute: ?Attribute = null,

    /// `[path]` or `[path(arguments)]`, a mark on an item.
    pub const Attribute = struct {
        /// The mark stands before its item.
        before: []const []const u8,
        /// The mark stands inside its item.
        inside: []const []const u8,
        /// Nodes that can stand between a mark and its item.
        between: []const []const u8,
        /// The path that marks a test, also as the last part of a longer path.
        name: []const u8,
        separator: []const u8,
        /// The path of a mark with a build condition, and the operator that needs each argument.
        /// The condition `name` alone, or as an argument of that operator, marks a test.
        condition: []const u8,
        condition_all: []const u8,
    };

    const Role = enum { block, mark_before, mark_inside, between, item };

    fn role_of(form: *const Form, kind: []const u8) Role {
        if (holds(form.blocks, kind)) return .block;
        const attribute = if (form.attribute) |*a| a else return .item;
        if (holds(attribute.before, kind)) return .mark_before;
        if (holds(attribute.inside, kind)) return .mark_inside;
        return if (holds(attribute.between, kind)) .between else .item;
    }

    fn holds(kinds: []const []const u8, kind: []const u8) bool {
        for (kinds) |known| if (std.mem.eql(u8, known, kind)) return true;
        return false;
    }
};

/// Null: the language has no test form inside a source file, a glob selects its tests.
pub fn form_of(builtin: grammars.Builtin) ?Form {
    return form_for(null, @tagName(builtin));
}

/// The test form of the language `lang_id` in `config` (null: the embedded `imports.zon`).
/// Any built-in or installed grammar takes its form from the config, so a runtime override
/// changes it with no rebuild.
pub fn form_for(config: ?*const import_config.ImportConfig, lang_id: []const u8) ?Form {
    const rule = if (config) |loaded|
        loaded.get(lang_id)
    else
        import_config.ImportConfig.default_rule(lang_id);
    return (rule orelse return null).lower.tests;
}

/// The tests of a file that no tree describes: none in a language with no test form or no grammar.
pub fn without_tree(builtin: ?grammars.Builtin) TestBlocks {
    const has_form = if (builtin) |language| form_of(language) != null else false;
    return if (has_form) .unknown else .{ .known = true, .ranges = &.{} };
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

/// The test ranges of one parsed file. The walk opens only nodes that hold the form's word.
pub fn find(
    arena: Allocator,
    builtin: grammars.Builtin,
    tree: *const ts.Tree,
    source: []const u8,
) Allocator.Error!TestBlocks {
    return find_form(arena, form_of(builtin), tree, source);
}

/// The test ranges of one parsed file with the test form of `lang_id` in `config` (null: the
/// embedded `imports.zon`).
pub fn find_with_config(
    arena: Allocator,
    config: ?*const import_config.ImportConfig,
    lang_id: []const u8,
    tree: *const ts.Tree,
    source: []const u8,
) Allocator.Error!TestBlocks {
    return find_form(arena, form_for(config, lang_id), tree, source);
}

/// The test ranges of one parsed file with `form` (null: the language has no test form).
pub fn find_form(
    arena: Allocator,
    form_or_null: ?Form,
    tree: *const ts.Tree,
    source: []const u8,
) Allocator.Error!TestBlocks {
    const form = form_or_null orelse return .{ .known = true, .ranges = &.{} };
    var word: usize = next_word(source, form.word, 0);
    if (word == source.len) return .{ .known = true, .ranges = &.{} };
    var ranges: std.ArrayList(Range) = .empty;
    var run: AttributeRun = .{};
    var cursor = ts.ts_tree_cursor_new(ts.ts_tree_root_node(tree));
    defer ts.ts_tree_cursor_delete(&cursor);
    var visits: u32 = 0;
    walk: while (visits < NODE_VISITS_MAX) : (visits += 1) {
        const node = ts.ts_tree_cursor_current_node(&cursor);
        const start = ts.ts_node_start_byte(node);
        if (word < start) word = next_word(source, form.word, start);
        var descend = word < ts.ts_node_end_byte(node);
        switch (form.role_of(ts.kind(node))) {
            .block => if (descend) {
                try add(arena, &ranges, lines_of(node));
                descend = false;
            },
            .mark_before => {
                run.add(node, descend and marks_test(&form.attribute.?, node, source));
                descend = false;
            },
            .mark_inside => {
                if (descend and marks_test(&form.attribute.?, node, source))
                    try add(arena, &ranges, lines_of(ts.ts_node_parent(node)));
                descend = false;
            },
            .between => descend = false,
            .item => {
                if (run.is_test) {
                    const last = lines_of(node).last;
                    try add(arena, &ranges, .{ .first = run.first, .last = last });
                    descend = false;
                }
                run = .{};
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

/// The marks directly before one item.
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

/// The start of the next whole `word` at or after `from`, or the end of the source.
fn next_word(source: []const u8, word: []const u8, from: usize) usize {
    var pos = from;
    while (std.mem.findPos(u8, source, pos, word)) |found| {
        const end = found + word.len;
        const starts = found == 0 or !is_word_byte(source[found - 1]);
        if (starts and (end == source.len or !is_word_byte(source[end]))) return found;
        pos = end;
    }
    return source.len;
}

fn is_word_byte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

/// In Rust: `#[test]`, `#[tokio::test(...)]`, `#[cfg(test)]` and `#[cfg(all(test, ...))]`.
/// `cfg(any(test, ...))` and `cfg(not(test))` also build outside a test.
fn marks_test(attribute: *const Form.Attribute, node: ts.Node, source: []const u8) bool {
    const text = ts.text(node, source);
    const open = std.mem.findScalar(u8, text, '[') orelse return false;
    const close = std.mem.findScalarLast(u8, text, ']') orelse return false;
    if (close <= open) return false;
    const body = trim(text[open + 1 .. close]);
    const path_end = std.mem.findAny(u8, body, "(=[{") orelse body.len;
    const path = trim(body[0..path_end]);
    if (std.mem.endsWith(u8, path, attribute.name)) {
        const before = path[0 .. path.len - attribute.name.len];
        if (before.len == 0 or std.mem.endsWith(u8, before, attribute.separator)) return true;
    }
    if (!std.mem.eql(u8, path, attribute.condition)) return false;
    const condition = trim(inside_parens(body[path_end..]) orelse return false);
    if (std.mem.eql(u8, condition, attribute.name)) return true;
    if (!std.mem.startsWith(u8, condition, attribute.condition_all)) return false;
    const rest = trim(condition[attribute.condition_all.len..]);
    const all = inside_parens(rest) orelse return false;
    var depth: u32 = 0;
    var start: usize = 0;
    for (all, 0..) |byte, i| switch (byte) {
        '(' => depth += 1,
        ')' => depth -|= 1,
        ',' => if (depth == 0) {
            if (std.mem.eql(u8, trim(all[start..i]), attribute.name)) return true;
            start = i + 1;
        },
        else => {},
    };
    return std.mem.eql(u8, trim(all[start..]), attribute.name);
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
    const parser = ts.ts_parser_new() orelse return error.NoParser;
    defer ts.ts_parser_delete(parser);
    const language = grammars.BUILTINS.getPtrConst(.rust).language();
    try std.testing.expect(ts.ts_parser_set_language(parser, language));
    const tree = ts.ts_parser_parse_string(parser, null, source, source.len) orelse
        return error.NoTree;
    defer ts.ts_tree_delete(tree);
    const blocks = try find(arena_state.allocator(), .rust, tree, source);
    try std.testing.expectEqualSlices(Range, &.{
        .{ .first = 6, .last = 10 },
        .{ .first = 12, .last = 15 },
    }, blocks.ranges);
    try std.testing.expectEqual(false, blocks.at(11));
    try std.testing.expectEqual(true, blocks.at(14));
    try std.testing.expectEqual(null, unknown.at(14));
    // A file that did not parse has an answer only where the language has no test form.
    try std.testing.expectEqual(null, without_tree(.rust).at(14));
    try std.testing.expectEqual(false, without_tree(.go).at(14));
    try std.testing.expectEqual(false, without_tree(null).at(14));
}
