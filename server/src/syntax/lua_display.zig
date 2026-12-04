//! The display layout of a Lua script: one statement per line, two spaces of indent per
//! block, and each token's original bytes. It reads tree-sitter nodes only; it never loads or
//! runs Lua. A tree with an error, a construct with no layout rule, or input over a limit gives
//! no display: the caller shows the original source.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ts = @import("ts.zig");

/// The source bytes formatted at most.
pub const BYTES_MAX: u32 = 16 * 1024;
/// The nodes walked at most.
pub const NODES_MAX: u32 = 8192;
/// The node depth walked at most.
pub const DEPTH_MAX: u32 = 64;
/// The display bytes made at most.
pub const OUTPUT_MAX: u32 = 128 * 1024;
/// The progress checks one parse gets before it stops with no tree.
pub const PARSE_CHECKS_MAX: u32 = 256;

/// A formatted script. `positions` has `text.len + 1` items: display byte boundary i is
/// original source boundary `positions[i]`.
pub const Display = struct {
    text: []u8,
    positions: []u32,

    pub fn deinit(display: *Display, gpa: Allocator) void {
        gpa.free(display.text);
        gpa.free(display.positions);
        display.* = undefined;
    }
};

/// The node kinds the layout tells apart; every other kind is `other`.
const Kind = enum {
    chunk,
    block,
    string,
    comment,
    goto_statement,
    label_statement,
    attribute,
    hash_bang_line,
    table_constructor,
    field,
    return_statement,
    empty_statement,
    unary_expression,
    end,
    @"else",
    elseif,
    until,
    then,
    do,
    repeat,
    @"or",
    @"and",
    not,
    @";",
    @"{",
    @"}",
    @"(",
    @")",
    @"[",
    @"]",
    @".",
    @":",
    @",",
    @"#",
    @"-",
    @"~",
    other,
};

fn kind_of(node: ts.Node) Kind {
    return std.meta.stringToEnum(Kind, std.mem.span(ts.ts_node_type(node))) orelse .other;
}

fn space_only(bytes: []const u8) bool {
    for (bytes) |c| {
        if (c != ' ' and (c < '\t' or c > '\r')) return false;
    }
    return true;
}

pub const ParseInput = struct { src: []const u8, checks: u32 = 0 };

fn read_input(
    payload: ?*anyopaque,
    byte_index: u32,
    position: ts.Point,
    bytes_read: *u32,
) callconv(.c) [*]const u8 {
    _ = position;
    const input: *ParseInput = @ptrCast(@alignCast(payload.?));
    const at = @min(byte_index, input.src.len);
    bytes_read.* = @intCast(input.src.len - at);
    return input.src[at..].ptr;
}

/// Ends the parse after PARSE_CHECKS_MAX progress checks.
pub fn parse_progress(state: *ts.ParseState) callconv(.c) bool {
    const input: *ParseInput = @ptrCast(@alignCast(state.payload.?));
    input.checks += 1;
    return input.checks > PARSE_CHECKS_MAX;
}

/// The tree of `src` with a bounded parse; null: empty or oversize input, or the budget ran
/// out. The caller deletes the tree.
pub fn parse(parser: *ts.Parser, src: []const u8) ?*ts.Tree {
    if (src.len == 0 or src.len > BYTES_MAX) return null;
    // A parse that the budget stopped resumes its old document on the next call otherwise.
    ts.ts_parser_reset(parser);
    var input: ParseInput = .{ .src = src };
    return ts.ts_parser_parse_with_options(parser, null, .{
        .payload = &input,
        .read = read_input,
        .encoding = .utf8,
        .decode = null,
    }, .{ .payload = &input, .progress_callback = parse_progress });
}

/// The boundary map of `repaired`, which is `code` with backslashes put in
/// (`codemode/repair.zig` `escapes`): repaired boundary i is code boundary `positions[i]`. Null:
/// `repaired` is not `code` with bytes put in.
pub fn escape_positions(
    gpa: Allocator,
    code: []const u8,
    repaired: []const u8,
) Allocator.Error!?[]u32 {
    if (repaired.len < code.len or repaired.len >= std.math.maxInt(u32)) return null;
    const positions = try gpa.alloc(u32, repaired.len + 1);
    errdefer gpa.free(positions);
    positions[0] = 0;
    var at: u32 = 0;
    for (repaired, 1..) |c, i| {
        // A byte of `code` matched in order; any other byte was put in.
        if (at < code.len and code[at] == c) at += 1;
        positions[i] = at;
    }
    if (at != code.len) {
        gpa.free(positions);
        return null;
    }
    return positions;
}

const Printer = struct {
    gpa: Allocator,
    src: []const u8,
    out: std.ArrayList(u8) = .empty,
    positions: std.ArrayList(u32) = .empty,
    /// Parse boundary -> original source boundary; empty: the parse read `src` itself.
    input_positions: []const u32,
    nodes: u32 = 0,
    /// The source bytes before `last` are in the display or dropped.
    last: u32 = 0,
    /// The next token starts a line.
    line: bool = true,
    failed: bool = false,
    /// The token after a unary #, - or ~ takes no space (#rows, not # rows).
    glue: bool = false,
    previous: Kind = .other,

    fn source_of(p: *const Printer, at: u32) ?u32 {
        if (p.input_positions.len == 0) return at;
        if (at >= p.input_positions.len) return null;
        return p.input_positions[at];
    }

    fn emit(p: *Printer, start: u32, end: u32, indent: u32, kind: Kind) Allocator.Error!void {
        if (start < p.last or end > p.src.len or start >= end or
            !space_only(p.src[p.last..start]))
        {
            p.failed = true;
            return;
        }
        const s = p.src[start..end];
        const Separator = enum { none, space, newline };
        var separator: Separator = .space;
        if (p.line) {
            separator = if (p.out.items.len > 0) .newline else .none;
        } else if (p.out.items.len == 0 or opens(p.previous) or closes(kind)) {
            separator = .none;
        }
        if (!p.line and p.previous == .@"{" and kind == .@"}") separator = .none;
        // Word operators are not call targets.
        if (!p.line and kind == .@"(" and word_operator(p.previous)) separator = .space;
        // A unary operator holds its operand, except - before - (-- would open a comment).
        if (p.glue and !p.line and !(p.previous == .@"-" and s[0] == '-')) separator = .none;
        p.glue = false;
        // Never fuse an index opener with a long-string opener into a new token.
        if (!p.line and p.previous == .@"[" and s[0] == '[') separator = .space;
        const indent_bytes: usize = if (p.line) indent * 2 else 0;
        const added = @as(usize, @intFromBool(separator != .none)) + indent_bytes + s.len;
        try p.out.ensureUnusedCapacity(p.gpa, added);
        try p.positions.ensureUnusedCapacity(p.gpa, added);
        switch (separator) {
            .none => {},
            .space, .newline => {
                p.out.appendAssumeCapacity(if (separator == .space) ' ' else '\n');
                p.positions.appendAssumeCapacity(start);
            },
        }
        p.out.appendNTimesAssumeCapacity(' ', indent_bytes);
        p.positions.appendNTimesAssumeCapacity(start, indent_bytes);
        p.out.appendSliceAssumeCapacity(s);
        for (0..s.len) |i| p.positions.appendAssumeCapacity(start + @as(u32, @intCast(i)) + 1);
        p.line = kind == .comment;
        p.previous = kind;
        p.last = end;
        if (p.out.items.len > OUTPUT_MAX) p.failed = true;
    }

    fn walk(p: *Printer, node: ts.Node, depth: u32, indent: u32) Allocator.Error!void {
        p.nodes += 1;
        if (p.failed or depth > DEPTH_MAX or p.nodes > NODES_MAX) {
            p.failed = true;
            return;
        }
        const kind = kind_of(node);
        switch (kind) {
            // These constructs need their own layout rule.
            .goto_statement, .label_statement, .attribute, .hash_bang_line => {
                p.failed = true;
                return;
            },
            else => {},
        }
        const start = p.source_of(ts.ts_node_start_byte(node)) orelse return p.fail();
        const end = p.source_of(ts.ts_node_end_byte(node)) orelse return p.fail();
        const count = ts.ts_node_child_count(node);
        // Complete literals and comments are opaque: their inner nodes and line ends are not
        // layout.
        if (kind == .string or kind == .comment or count == 0) {
            switch (kind) {
                .end, .@"else", .elseif, .until => p.line = true,
                .@"}" => if (p.previous != .@"{") {
                    p.line = true;
                },
                else => {},
            }
            try p.emit(start, end, indent, kind);
            switch (kind) {
                .then, .do, .repeat, .@";" => p.line = true,
                else => {},
            }
            return;
        }
        const block = kind == .block;
        const table = kind == .table_constructor;
        const statements = block or kind == .chunk or kind == .return_statement;
        for (0..count) |i| {
            const child = ts.ts_node_child(node, @intCast(i));
            const child_kind = kind_of(child);
            const separator = child_kind == .@";" or child_kind == .empty_statement;
            // Only statement separators may go. Table field semicolons stay tokens.
            if (statements and separator) {
                if (!try p.drop_separator(node, @intCast(i), child)) continue;
                if (p.failed) return;
            }
            var child_indent = indent;
            if (block) child_indent += 1;
            if ((block or kind == .chunk) and !separator) p.line = true;
            if (table and child_kind != .@"{" and child_kind != .@"}") {
                child_indent += 1;
                if (child_kind == .field) p.line = true;
            }
            try p.walk(child, depth + 1, child_indent);
            if (kind == .unary_expression and i == 0) {
                p.glue = p.previous == .@"#" or p.previous == .@"-" or p.previous == .@"~";
            }
        }
        if (block) p.line = true;
    }

    /// Drops the statement separator `child` of `node`, unless the next statement opens with
    /// `(`: a line end cannot separate f(); (g)() or local x=f; (g)(). Returns whether the
    /// separator stays as a token.
    fn drop_separator(
        p: *Printer,
        node: ts.Node,
        index: u32,
        child: ts.Node,
    ) Allocator.Error!bool {
        const count = ts.ts_node_child_count(node);
        var keep = false;
        var next_index = index + 1;
        while (next_index < count) : (next_index += 1) {
            const next = ts.ts_node_child(node, next_index);
            if (kind_of(next) == .comment) continue;
            const at = p.source_of(ts.ts_node_start_byte(next)) orelse {
                p.failed = true;
                return true;
            };
            keep = at < p.src.len and p.src[at] == '(';
            break;
        }
        if (keep) return true;
        const a = p.source_of(ts.ts_node_start_byte(child)) orelse return p.fail_keep();
        const b = p.source_of(ts.ts_node_end_byte(child)) orelse return p.fail_keep();
        if (a < p.last or b > p.src.len or a > b or !std.mem.eql(u8, p.src[a..b], ";") or
            !space_only(p.src[p.last..a]))
        {
            return p.fail_keep();
        }
        p.last = b;
        p.line = true;
        return false;
    }

    fn fail(p: *Printer) void {
        p.failed = true;
    }

    fn fail_keep(p: *Printer) bool {
        p.failed = true;
        return true;
    }
};

fn opens(kind: Kind) bool {
    return switch (kind) {
        .@"(", .@"[", .@".", .@":" => true,
        else => false,
    };
}

fn closes(kind: Kind) bool {
    return switch (kind) {
        .@")", .@"]", .@",", .@";", .@".", .@":", .@"(", .@"[" => true,
        else => false,
    };
}

fn word_operator(kind: Kind) bool {
    return switch (kind) {
        .@"or", .@"and", .not => true,
        else => false,
    };
}

/// The display of the chunk `root` of `src`; null: no display (an error tree, a construct with
/// no layout rule, a gap that is not white space, or a limit). `input_positions` maps the
/// boundaries of the parsed text to those of `src` when the parse read a repaired source; empty:
/// the parse read `src`.
pub fn format(
    gpa: Allocator,
    root: ts.Node,
    src: []const u8,
    input_positions: []const u32,
) Allocator.Error!?Display {
    if (src.len == 0 or src.len > BYTES_MAX) return null;
    if (ts.ts_node_is_null(root) or ts.ts_node_has_error(root)) return null;
    if (kind_of(root) != .chunk) return null;
    if (input_positions.len > 0) {
        if (input_positions.len > BYTES_MAX + 1) return null;
        if (input_positions[0] != 0) return null;
        if (input_positions[input_positions.len - 1] != src.len) return null;
        var last: u32 = 0;
        for (input_positions) |at| {
            if (at < last or at > src.len) return null;
            last = at;
        }
    }
    var p: Printer = .{ .gpa = gpa, .src = src, .input_positions = input_positions };
    defer p.out.deinit(gpa);
    defer p.positions.deinit(gpa);
    try p.positions.append(gpa, 0);
    try p.walk(root, 0, 0);
    if (p.failed or !space_only(src[p.last..])) return null;
    if (p.out.items.len == 0) return null;
    assert(p.positions.items.len == p.out.items.len + 1);
    // The last boundary takes in the dropped trailing separators.
    p.positions.items[p.positions.items.len - 1] = p.last;
    const text = try p.out.toOwnedSlice(gpa);
    errdefer gpa.free(text);
    const positions = try p.positions.toOwnedSlice(gpa);
    return .{ .text = text, .positions = positions };
}
