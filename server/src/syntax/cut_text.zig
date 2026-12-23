//! Code that is cut out of a file, such as one side of a hunk: it can end before its closing
//! brackets, and it can start inside a body. The parser then makes an error node, and the
//! highlight query misses the names in it. `complete` parses the code again with the missing
//! brackets around it, and keeps the tree with the least error text. The brackets come from the
//! tokens of the tree, thus a bracket in a string or a comment does not count.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ts = @import("ts.zig");

/// The bytes that all the parses of one item can read, after the first parse of each code.
/// Code after them keeps the best tree so far.
pub const PARSE_BYTES_MAX: u32 = 256 << 10;
/// The brackets with no pair at one end; code with more keeps its first tree.
pub const DEPTH_MAX: u32 = 32;

/// One part of the code around a cut: `open` ends with a bracket, and `close` starts with its
/// pair. Without brackets, the cut starts in an expression that its own text ends.
pub const Frame = struct {
    open: []const u8,
    close: []const u8,
    /// It holds declarations, thus no code that starts with the `value_start` of its rule.
    declares: bool = false,
};

/// How a language opens the places that a cut can start in.
pub const Rule = struct {
    /// Each place as its frames, the outer one first; the more frequent places come first.
    places: []const []const Frame = &.{},
    /// The start of a block that an `else` can follow.
    block: []const u8 = "{",
    /// The start of a value with braces, where a block cannot be.
    value: []const u8 = "{",
    /// The start of the cases of a value, for the same place; "": the language has none.
    cases: []const u8 = "",
    /// The first token of a code that is always in a value or in cases, also when the parser
    /// finds no error; "": the language has none.
    value_start: []const u8 = "",
    /// A value for an expression that the cut ends, and the end of its statement.
    operand: []const u8 = "_",
    statement_end: []const u8 = ";",
    /// The rest of a function after its parameters.
    parameters_end: []const u8 = " {}",
};

const BLOCK_END = "}";
const PARAMETERS_END = ") {}";

pub const ZIG: Rule = blk: {
    const body: Frame = .{ .open = "fn _() void {", .close = BLOCK_END };
    const container: Frame = .{ .open = "const _ = struct {", .close = "};", .declares = true };
    const prongs: Frame = .{ .open = "switch (_) {", .close = BLOCK_END };
    const value: Frame = .{ .open = "_ = .{", .close = "};" };
    const arguments: Frame = .{ .open = "_(", .close = ");" };
    const parameters: Frame = .{ .open = "fn _(", .close = ") void {}" };
    const constant: Frame = .{ .open = "const _ =", .close = "" };
    const constants: Frame = .{ .open = "const _ = .{", .close = "};" };
    const branch: Frame = .{ .open = "if (_) _", .close = "" };
    break :blk .{
        .places = &.{
            &.{ container, body },
            &.{body},
            &.{container},
            &.{constant},
            &.{constants},
            &.{ body, prongs },
            &.{ body, value },
            &.{ body, arguments },
            &.{parameters},
            &.{ container, parameters },
            &.{ container, body, prongs },
            &.{ body, branch },
        },
        .value = ".{",
        .block = "if (_) {",
        .cases = "switch (_) {",
        .value_start = ".",
        .parameters_end = " void {}",
    };
};

pub const ODIN: Rule = blk: {
    const body: Frame = .{ .open = "_ :: proc() {", .close = BLOCK_END };
    const cases: Frame = .{ .open = "switch _ {", .close = BLOCK_END };
    const container: Frame = .{ .open = "_ :: struct {", .close = BLOCK_END };
    const parameters: Frame = .{ .open = "_ :: proc(", .close = PARAMETERS_END };
    break :blk .{
        .places = &.{ &.{body}, &.{container}, &.{ body, cases }, &.{parameters} },
        .value = "_{",
        .block = "if _ {",
    };
};

pub const GO: Rule = blk: {
    const body: Frame = .{ .open = "func _() {", .close = BLOCK_END };
    const cases: Frame = .{ .open = "switch _ {", .close = BLOCK_END };
    const container: Frame = .{ .open = "type _ struct {", .close = BLOCK_END };
    const parameters: Frame = .{ .open = "func _(", .close = PARAMETERS_END };
    break :blk .{
        .places = &.{ &.{body}, &.{container}, &.{ body, cases }, &.{parameters} },
        .value = "_{",
        .block = "if _ {",
    };
};

pub const RUST: Rule = blk: {
    const body: Frame = .{ .open = "fn _f() {", .close = BLOCK_END };
    const methods: Frame = .{ .open = "impl T {", .close = BLOCK_END };
    const arms: Frame = .{ .open = "match x {", .close = BLOCK_END };
    const fields: Frame = .{ .open = "struct T {", .close = BLOCK_END };
    const variants: Frame = .{ .open = "enum T {", .close = BLOCK_END };
    const parameters: Frame = .{ .open = "fn _f(", .close = PARAMETERS_END };
    break :blk .{
        .places = &.{
            &.{body},
            &.{ methods, body },
            &.{methods},
            &.{ body, arms },
            &.{fields},
            &.{variants},
            &.{parameters},
            &.{ methods, parameters },
        },
        .value = "T {",
        .cases = "match x {",
        .block = "if x {",
    };
};

pub const C: Rule = blk: {
    const body: Frame = .{ .open = "void _() {", .close = BLOCK_END };
    const cases: Frame = .{ .open = "switch (_) {", .close = BLOCK_END };
    const fields: Frame = .{ .open = "struct _ {", .close = "};" };
    const values: Frame = .{ .open = "enum _ {", .close = "};" };
    const parameters: Frame = .{ .open = "void _(", .close = PARAMETERS_END };
    break :blk .{
        .places = &.{ &.{body}, &.{fields}, &.{ body, cases }, &.{values}, &.{parameters} },
        .value = "(_){",
        .block = "if (_) {",
    };
};

pub const CPP: Rule = blk: {
    const body: Frame = .{ .open = "void _() {", .close = BLOCK_END };
    const cases: Frame = .{ .open = "switch (_) {", .close = BLOCK_END };
    const members: Frame = .{ .open = "class _ {", .close = "};" };
    const values: Frame = .{ .open = "enum _ {", .close = "};" };
    const parameters: Frame = .{ .open = "void _(", .close = PARAMETERS_END };
    break :blk .{
        .places = &.{
            &.{body},
            &.{ members, body },
            &.{members},
            &.{ body, cases },
            &.{values},
            &.{parameters},
        },
        .value = "_{",
        .block = "if (_) {",
    };
};

/// Java and C#.
pub const CLASSES: Rule = blk: {
    const members: Frame = .{ .open = "class _c {", .close = BLOCK_END };
    const body: Frame = .{ .open = "void _m() {", .close = BLOCK_END };
    const cases: Frame = .{ .open = "switch (_x) {", .close = BLOCK_END };
    const values: Frame = .{ .open = "enum _e {", .close = BLOCK_END };
    const parameters: Frame = .{ .open = "void _m(", .close = PARAMETERS_END };
    break :blk .{
        .places = &.{
            &.{ members, body },
            &.{members},
            &.{ members, body, cases },
            &.{values},
            &.{ members, parameters },
        },
        .value = "new _c[] {",
        .block = "if (_x) {",
    };
};

/// JavaScript, TypeScript and TSX.
pub const SCRIPT: Rule = blk: {
    const body: Frame = .{ .open = "function _() {", .close = BLOCK_END };
    const members: Frame = .{ .open = "class _ {", .close = BLOCK_END };
    const method: Frame = .{ .open = "_() {", .close = BLOCK_END };
    const cases: Frame = .{ .open = "switch (_) {", .close = BLOCK_END };
    const value: Frame = .{ .open = "_ = {", .close = "};" };
    const parameters: Frame = .{ .open = "function _(", .close = PARAMETERS_END };
    break :blk .{ .block = "if (_) {", .places = &.{
        &.{body},
        &.{ members, method },
        &.{members},
        &.{value},
        &.{cases},
        &.{parameters},
    } };
};

pub const CSS: Rule = blk: {
    const rule: Frame = .{ .open = "a {", .close = BLOCK_END };
    const media: Frame = .{ .open = "@media print {", .close = BLOCK_END };
    break :blk .{ .places = &.{ &.{rule}, &.{ media, rule }, &.{media} } };
};

pub const JSON: Rule = blk: {
    const object: Frame = .{ .open = "{", .close = BLOCK_END };
    const array: Frame = .{ .open = "[", .close = "]" };
    break :blk .{
        .places = &.{ &.{object}, &.{array}, &.{ array, object } },
        .operand = "0",
        .statement_end = "",
    };
};

/// The code with the text around it that gives the best tree. The caller deletes the tree.
pub const Completed = struct {
    source: []const u8,
    /// The bytes before the code in `source`.
    before: u32,
    tree: *ts.Tree,
};

/// The text to put around a code.
const Shape = struct {
    place: []const Frame = &.{},
    /// The inner frames of `place` that the code itself closes.
    closed: u32 = 0,
    start: Start = .block,
    end: End = .brackets,

    /// What the first closing brace of the code ends: a block or a value, or the cases of one.
    const Start = enum { block, cases };
    /// What follows the code: the rest of a function that is cut in its parameters, only the
    /// closing brackets, or a value that the cut left out and the closing brackets. A function
    /// without its rest can have no error but also no name, thus it comes first.
    const End = enum { parameters, brackets, operand };
};

/// A better tree of `code` than `tree`, its first one; null: `tree` is correct, or no text
/// around the code gives less error text. Takes the bytes of its parses from `bytes_left`.
pub fn complete(
    arena: Allocator,
    parser: *ts.Parser,
    rule: Rule,
    code: []const u8,
    tree: *const ts.Tree,
    bytes_left: *u32,
) Allocator.Error!?Completed {
    const root = ts.ts_tree_root_node(tree);
    const has_error = ts.ts_node_has_error(root);
    if (!has_error and rule.value_start.len == 0) return null;
    const unpaired = Unpaired.of(root) orelse return null;
    const in_value = rule.value_start.len > 0 and
        std.mem.startsWith(u8, code[unpaired.first..], rule.value_start);
    if (!has_error and !in_value) return null;
    var search: Search = .{
        .arena = arena,
        .parser = parser,
        .rule = rule,
        .code = code,
        .unpaired = &unpaired,
        .cost = error_cost(root, 0, @intCast(code.len)) + @as(u32, @intFromBool(in_value)),
        .bytes_left = bytes_left,
    };
    errdefer if (search.best) |best| ts.ts_tree_delete(best.tree);
    for (std.enums.values(Shape.Start)) |start| {
        if (start == .cases and (rule.cases.len == 0 or !unpaired.closes_brace())) continue;
        for (std.enums.values(Shape.End)) |end| {
            if (end == .parameters and !unpaired.opens_parameters()) continue;
            if (!in_value) try search.try_shape(.{ .start = start, .end = end });
            for (rule.places) |place| for (0..place.len + 1) |open| {
                // A brace that can end a function ends it: a declaration can follow.
                const closed = place.len - open;
                if (!unpaired.closes_frames(place, closed)) continue;
                // The first closing brace must not end a frame when it has its own start.
                if (start == .cases and closed == unpaired.closing_len) continue;
                if (in_value and place[place.len - 1].declares) continue;
                try search.try_shape(.{
                    .place = place,
                    .closed = @intCast(closed),
                    .start = start,
                    .end = end,
                });
            };
        }
    }
    return search.best;
}

const Search = struct {
    arena: Allocator,
    parser: *ts.Parser,
    rule: Rule,
    code: []const u8,
    unpaired: *const Unpaired,
    bytes_left: *u32,
    /// The cost of the best tree so far; `best` is null for the first tree.
    cost: u64,
    best: ?Completed = null,

    /// Parses the code in `shape`, and keeps the tree when it is the best one.
    fn try_shape(search: *Search, shape: Shape) Allocator.Error!void {
        if (search.cost == 0 or search.bytes_left.* == 0) return;
        var source: std.ArrayList(u8) = .empty;
        try search.unpaired.write_before(search.arena, &source, search.rule, shape);
        const before: u32 = @intCast(source.items.len);
        try source.appendSlice(search.arena, search.code);
        const after: u32 = @intCast(source.items.len);
        try search.unpaired.write_after(search.arena, &source, search.rule, shape);
        const length: u32 = @intCast(source.items.len);
        search.bytes_left.* -|= length;
        const tree = ts.ts_parser_parse_string(search.parser, null, source.items.ptr, length) orelse
            return;
        const cost = error_cost(ts.ts_tree_root_node(tree), before, after);
        if (cost >= search.cost) return ts.ts_tree_delete(tree);
        if (search.best) |worse| ts.ts_tree_delete(worse.tree);
        search.best = .{ .source = source.items, .before = before, .tree = tree };
        search.cost = cost;
    }
};

const Bracket = enum(u8) {
    brace = '{',
    parenthesis = '(',
    square = '[',

    fn opened_by(token: []const u8) ?Bracket {
        // A token can have a mark before its bracket: `${`.
        return if (token.len == 0) null else std.enums.fromInt(Bracket, token[token.len - 1]);
    }

    fn closed_by(token: []const u8) ?Bracket {
        if (token.len == 0) return null;
        return switch (token[0]) {
            '}' => .brace,
            ')' => .parenthesis,
            ']' => .square,
            else => null,
        };
    }

    fn close(bracket: Bracket) u8 {
        return switch (bracket) {
            .brace => '}',
            .parenthesis => ')',
            .square => ']',
        };
    }
};

/// The brackets of a cut code that have no pair in it.
const Unpaired = struct {
    /// The closing ones, in the order of the text: the inner one first.
    closing_buffer: [DEPTH_MAX]Bracket = undefined,
    closing_len: u32 = 0,
    /// The opening ones, in the order of the text: the outer one first.
    opening_buffer: [DEPTH_MAX]Bracket = undefined,
    opening_len: u32 = 0,
    /// The start of the first token that is not a comment.
    first: u32 = 0,

    /// Null: a pair does not match, or there are more than DEPTH_MAX.
    fn of(root: ts.Node) ?Unpaired {
        var unpaired: Unpaired = .{};
        var in_code = false;
        var cursor = ts.ts_tree_cursor_new(root);
        defer ts.ts_tree_cursor_delete(&cursor);
        while (true) {
            const node = ts.ts_tree_cursor_current_node(&cursor);
            if (!in_code and ts.ts_node_child_count(node) == 0) {
                in_code = !std.mem.eql(u8, ts.kind(node), "comment");
                unpaired.first = ts.ts_node_start_byte(node);
            }
            if (ts.ts_node_child_count(node) == 0 and !ts.ts_node_is_named(node) and
                !ts.ts_node_is_missing(node))
            {
                const token = ts.kind(node);
                if (Bracket.opened_by(token)) |bracket| {
                    if (unpaired.opening_len == DEPTH_MAX) return null;
                    unpaired.opening_buffer[unpaired.opening_len] = bracket;
                    unpaired.opening_len += 1;
                } else if (Bracket.closed_by(token)) |bracket| {
                    if (unpaired.opening_len > 0) {
                        unpaired.opening_len -= 1;
                        if (unpaired.opening_buffer[unpaired.opening_len] != bracket) return null;
                    } else {
                        if (unpaired.closing_len == DEPTH_MAX) return null;
                        unpaired.closing_buffer[unpaired.closing_len] = bracket;
                        unpaired.closing_len += 1;
                    }
                }
            }
            if (!advance(&cursor, true)) return unpaired;
        }
    }

    /// Whether the first closing bracket is a brace.
    fn closes_brace(unpaired: *const Unpaired) bool {
        return unpaired.closing_len > 0 and unpaired.closing_buffer[0] == .brace;
    }

    /// Whether the code can end in the parameters of a function: a parenthesis is open in a
    /// block, or in no bracket.
    fn opens_parameters(unpaired: *const Unpaired) bool {
        const opening = unpaired.opening_buffer[0..unpaired.opening_len];
        for (opening, 0..) |bracket, index| {
            if (bracket != .parenthesis) continue;
            if (index == 0 or opening[index - 1] == .brace) return true;
        }
        return false;
    }

    /// Whether the last `count` closing brackets close the `count` inner frames of `place`.
    fn closes_frames(unpaired: *const Unpaired, place: []const Frame, count: usize) bool {
        assert(count <= place.len);
        if (count > unpaired.closing_len) return false;
        const start = unpaired.closing_len - count;
        const closing = unpaired.closing_buffer[start..unpaired.closing_len];
        for (closing, 0..) |bracket, index| {
            const close = place[place.len - 1 - index].close;
            if (close.len == 0 or close[0] != bracket.close()) return false;
        }
        return true;
    }

    /// Writes the frames of the place, and an opener for each closing bracket that does not
    /// close one of them.
    fn write_before(
        unpaired: *const Unpaired,
        arena: Allocator,
        source: *std.ArrayList(u8),
        rule: Rule,
        shape: Shape,
    ) Allocator.Error!void {
        for (shape.place) |frame| try source.appendSlice(arena, frame.open);
        // Null: in a value.
        var outer: ?Bracket = if (shape.place.len == 0)
            .brace
        else
            Bracket.opened_by(shape.place[shape.place.len - 1].open);
        var index = unpaired.closing_len - shape.closed;
        while (index > 0) {
            index -= 1;
            const bracket = unpaired.closing_buffer[index];
            const start: Shape.Start = if (index == 0) shape.start else .block;
            try source.appendSlice(arena, switch (bracket) {
                .brace => switch (start) {
                    .block => if (outer == .brace) rule.block else rule.value,
                    .cases => rule.cases,
                },
                .parenthesis => "_(",
                .square => "_[",
            });
            outer = bracket;
        }
        if (source.items.len > 0) try source.append(arena, '\n');
    }

    /// Writes the pair of each open bracket, and the end of the frames that are still open.
    fn write_after(
        unpaired: *const Unpaired,
        arena: Allocator,
        source: *std.ArrayList(u8),
        rule: Rule,
        shape: Shape,
    ) Allocator.Error!void {
        // The last line of the code can be a comment.
        try source.append(arena, '\n');
        const opening = unpaired.opening_buffer[0..unpaired.opening_len];
        if (shape.end == .operand) {
            try source.appendSlice(arena, rule.operand);
            if (opening.len == 0 or opening[opening.len - 1] == .brace) {
                try source.appendSlice(arena, rule.statement_end);
            }
        }
        var index = opening.len;
        while (index > 0) {
            index -= 1;
            try source.append(arena, opening[index].close());
            if (opening[index] == .brace) continue;
            if (index > 0 and opening[index - 1] != .brace) continue;
            try source.appendSlice(arena, switch (shape.end) {
                .brackets => "",
                .operand => rule.statement_end,
                .parameters => rule.parameters_end,
            });
        }
        var frame = shape.place.len - shape.closed;
        while (frame > 0) {
            frame -= 1;
            try source.appendSlice(arena, shape.place[frame].close);
        }
    }
};

/// The bytes of `[start, end)` in error nodes, and one for each error or missing node.
fn error_cost(root: ts.Node, start: u32, end: u32) u64 {
    var cost: u64 = 0;
    var cursor = ts.ts_tree_cursor_new(root);
    defer ts.ts_tree_cursor_delete(&cursor);
    while (true) {
        const node = ts.ts_tree_cursor_current_node(&cursor);
        const is_error = ts.ts_node_is_error(node);
        if (is_error) {
            const from = @max(start, ts.ts_node_start_byte(node));
            cost += 1 + (@min(end, ts.ts_node_end_byte(node)) -| from);
        } else if (ts.ts_node_is_missing(node) and ts.ts_node_start_byte(node) < end) {
            // Past the code, only its statement has no end: no color changes.
            cost += 1;
        }
        if (!advance(&cursor, !is_error and ts.ts_node_has_error(node))) return cost;
    }
}

/// Moves to the next node of the tree, in the order of the text; false: there is none.
fn advance(cursor: *ts.TreeCursor, into_children: bool) bool {
    if (into_children and ts.ts_tree_cursor_goto_first_child(cursor)) return true;
    while (!ts.ts_tree_cursor_goto_next_sibling(cursor)) {
        if (!ts.ts_tree_cursor_goto_parent(cursor)) return false;
    }
    return true;
}
