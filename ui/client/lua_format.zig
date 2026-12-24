//! The layout of a codemode script for a reader: one statement on each line and two spaces for
//! each level, with the colors of its tokens and the place of its statements. A table that fits in
//! `LINE_COLUMNS_MAX` stays on its line; a longer one has one field on each line.
//! Both clients draw it. Only white space changes: each token (a comment also) keeps its bytes
//! and its place in the order. A source that does not parse has no layout, and the client then
//! shows it as executed.
//!
//! The dialect is that of the server's Lua (`server/src/lua/lexer.zig`): Lua 5.4, the tagged
//! long bracket `[=x[ ... ]=x]`, the compound assignments, and `!`, `!=`, `&&` and `||`.
//! A source that grows at its end changes the last line of its layout only: an open table is on
//! one line until a token shows that it does not fit.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const CodeSpan = @import("timeline.zig").CodeSpan;
const Role = @import("wire.zig").HighlightRole;

/// The bytes of a source at most; a longer one shows as executed.
pub const SOURCE_BYTES_MAX: u32 = 1 << 20;
/// The bytes of a layout at most: deep levels add white space.
pub const TEXT_BYTES_MAX: u32 = 4 << 20;
/// The open blocks, tables and brackets at one place at most.
pub const DEPTH_MAX: u32 = 200;
pub const INDENT_SPACES: u32 = 2;
/// The columns of a line that ends with a table on that line, at most.
pub const LINE_COLUMNS_MAX: u32 = 72;
/// The letters of a long bracket's tag at most (`LONG_TAG_LEN_MAX` of the server's lexer).
const TAG_BYTES_MAX: u32 = 32;

/// Which text of a script a client shows.
pub const Form = enum { formatted, executed };

/// Bytes `start` to `end` of one form of a script.
pub const Range = struct {
    start: u32,
    end: u32,

    /// Whether the line of bytes `start` to `end` is one of the range's lines.
    pub fn has_line(range: Range, start: usize, end: usize) bool {
        assert(start <= end);
        if (start >= range.end) return false;
        return end > range.start or start >= range.start;
    }
};

const Statement = struct {
    source: Range,
    text: Range,
    /// The blocks around the statement.
    depth: u32,
};

/// How far the source parses.
const Parsed = enum {
    /// It has a syntax error, or it is over a limit.
    no,
    /// It ends before its last statement does: a script that still streams.
    start,
    whole,
};

/// One script as the clients draw it, made once for each source.
pub const Script = struct {
    /// `key_of` the source and its spans.
    key: u64,
    parsed: Parsed,
    /// The layout; empty when the source does not parse.
    text: []const u8 = "",
    text_spans: []const CodeSpan = &.{},
    source_spans: []const CodeSpan = &.{},
    statements: []const Statement = &.{},

    pub fn key_of(source: []const u8, spans: []const CodeSpan) u64 {
        var hasher: std.hash.Wyhash = .init(source.len);
        hasher.update(source);
        for (spans) |span| {
            const words = [3]u32{ span.start, span.len, @backingInt(span.role) };
            hasher.update(std.mem.asBytes(&words));
        }
        return hasher.final();
    }

    /// `spans` are the server's colors of `source`. One can cover several tokens or a part of
    /// one. The tokens after the last span (all of them when there is none) get a color from
    /// their kind.
    pub fn init(
        gpa: Allocator,
        source: []const u8,
        spans: []const CodeSpan,
    ) Allocator.Error!Script {
        const key = key_of(source, spans);
        // With no layout the source keeps the server's colors.
        if (source.len > SOURCE_BYTES_MAX) return .{
            .key = key,
            .parsed = .no,
            .source_spans = try gpa.dupe(CodeSpan, spans),
        };
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var colored: u32 = 0;
        for (spans) |span| colored = @max(colored, span.start +| span.len);
        var layout: Layout = .{ .arena = arena, .source = source, .colored = colored };
        const parsed = layout.run() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Syntax => return .{
                .key = key,
                .parsed = .no,
                .source_spans = try gpa.dupe(CodeSpan, spans),
            },
        };
        var moved: std.ArrayList(CodeSpan) = .empty;
        for (spans) |span| try layout.move_span(&moved, span);
        const text = try gpa.dupe(u8, layout.text.items);
        errdefer gpa.free(text);
        const text_spans = try std.mem.concat(
            gpa,
            CodeSpan,
            &.{ moved.items, layout.text_spans.items },
        );
        errdefer gpa.free(text_spans);
        const source_spans = try std.mem.concat(
            gpa,
            CodeSpan,
            &.{ spans, layout.source_spans.items },
        );
        errdefer gpa.free(source_spans);
        return .{
            .key = key,
            .parsed = parsed,
            .text = text,
            .text_spans = text_spans,
            .source_spans = source_spans,
            .statements = try gpa.dupe(Statement, layout.statements.items),
        };
    }

    pub fn deinit(script: *Script, gpa: Allocator) void {
        gpa.free(script.text);
        gpa.free(script.text_spans);
        gpa.free(script.source_spans);
        gpa.free(script.statements);
        script.* = undefined;
    }

    /// Whether the layout can show. The start of a script has one only while the script can
    /// still grow (`live`): a finished source with no end has a syntax error.
    pub fn has_layout(script: *const Script, live: bool) bool {
        return switch (script.parsed) {
            .no => false,
            .start => live,
            .whole => true,
        };
    }

    /// The lines of the statement at `line` (from 1) of `source`, in one form; null when the
    /// line has no statement. Statements that start on the same line are marked together: the
    /// line does not tell which of them it means. With no layout the line itself is marked.
    pub fn statement_at(
        script: *const Script,
        source: []const u8,
        line: u32,
        form: Form,
    ) ?Range {
        const at = line_range(source, line) orelse return null;
        if (script.parsed == .no) return switch (form) {
            .formatted => null,
            .executed => if (at.start < at.end) at else null,
        };
        var found: ?Range = null;
        var depth: u32 = std.math.maxInt(u32);
        for (script.statements) |statement| {
            const start = statement.source.start;
            if (start < at.start or start >= at.end or statement.depth > depth) continue;
            const range = if (form == .formatted) statement.text else statement.source;
            if (statement.depth < depth) found = null;
            depth = statement.depth;
            // Read before the write: `found` is the place of the result.
            const first = if (found) |before| before.start else range.start;
            found = .{ .start = first, .end = range.end };
        }
        if (found != null) return found;
        // No statement starts there: the innermost one around the line. The statements are in
        // the order of their starts, so the last one that fits is the innermost.
        for (script.statements) |statement| {
            if (statement.source.start >= at.start or statement.source.end <= at.start) continue;
            found = if (form == .formatted) statement.text else statement.source;
        }
        return found;
    }
};

/// The bytes of line `line` (from 1) without its end; null when the source has no such line.
fn line_range(source: []const u8, line: u32) ?Range {
    if (line == 0 or source.len > SOURCE_BYTES_MAX) return null;
    var start: usize = 0;
    for (1..line) |_| {
        start = 1 + (std.mem.findScalarPos(u8, source, start, '\n') orelse return null);
    }
    const end = std.mem.findScalarPos(u8, source, start, '\n') orelse source.len;
    return .{ .start = @intCast(start), .end = @intCast(end) };
}

const Kind = enum(u8) {
    name,
    number,
    string,
    /// A string or a long comment that the source ends in.
    open,
    line_comment,
    long_comment,
    kw_and,
    kw_break,
    kw_do,
    kw_else,
    kw_elseif,
    kw_end,
    kw_false,
    kw_for,
    kw_function,
    kw_goto,
    kw_if,
    kw_in,
    kw_local,
    kw_nil,
    kw_not,
    kw_or,
    kw_repeat,
    kw_return,
    kw_then,
    kw_true,
    kw_until,
    kw_while,
    assign,
    compound,
    /// An operator between two operands only.
    binary,
    minus,
    tilde,
    hash,
    bang,
    less,
    greater,
    paren_open,
    paren_close,
    bracket_open,
    bracket_close,
    brace_open,
    brace_close,
    dot,
    dots,
    colon,
    label,
    comma,
    semicolon,
};

const KEYWORDS: std.StaticStringMap(Kind) = .initComptime(.{
    .{ "and", .kw_and },     .{ "break", .kw_break },   .{ "do", .kw_do },
    .{ "else", .kw_else },   .{ "elseif", .kw_elseif }, .{ "end", .kw_end },
    .{ "false", .kw_false }, .{ "for", .kw_for },       .{ "function", .kw_function },
    .{ "goto", .kw_goto },   .{ "if", .kw_if },         .{ "in", .kw_in },
    .{ "local", .kw_local }, .{ "nil", .kw_nil },       .{ "not", .kw_not },
    .{ "or", .kw_or },       .{ "repeat", .kw_repeat }, .{ "return", .kw_return },
    .{ "then", .kw_then },   .{ "true", .kw_true },     .{ "until", .kw_until },
    .{ "while", .kw_while },
});

const Token = struct {
    start: u32,
    end: u32,
    kind: Kind,
    /// White space comes before the token, and whether it holds a line end.
    before: enum(u8) { nothing, blank, line },
};

/// The tokens of a source, for the layout and its test.
pub const Lexer = struct {
    source: []const u8,
    at: u32 = 0,

    pub fn next(lexer: *Lexer) error{Syntax}!?Token {
        const source = lexer.source;
        var token: Token = .{ .start = 0, .end = 0, .kind = .name, .before = .nothing };
        while (lexer.at < source.len) : (lexer.at += 1) {
            switch (source[lexer.at]) {
                '\n', '\r' => token.before = .line,
                ' ', '\t', 0x0b, 0x0c => if (token.before == .nothing) {
                    token.before = .blank;
                },
                else => break,
            }
        }
        if (lexer.at >= source.len) return null;
        token.start = lexer.at;
        token.kind = try lexer.scan();
        token.end = lexer.at;
        assert(token.end > token.start);
        return token;
    }

    fn peek(lexer: *const Lexer, ahead: u32) u8 {
        const at = lexer.at + ahead;
        return if (at < lexer.source.len) lexer.source[at] else 0;
    }

    fn take(lexer: *Lexer, bytes: u32, kind: Kind) Kind {
        lexer.at += bytes;
        return kind;
    }

    fn scan(lexer: *Lexer) error{Syntax}!Kind {
        const source = lexer.source;
        const second = lexer.peek(1);
        switch (source[lexer.at]) {
            'a'...'z', 'A'...'Z', '_' => {
                const start = lexer.at;
                while (is_word(lexer.peek(0))) lexer.at += 1;
                return KEYWORDS.get(source[start..lexer.at]) orelse .name;
            },
            '0'...'9' => return lexer.number(),
            '"', '\'' => return lexer.quoted(),
            '-' => {
                if (second == '=') return lexer.take(2, .compound);
                if (second != '-') return lexer.take(1, .minus);
                lexer.at += 2;
                if (lexer.peek(0) == '[') if (lexer.long_open()) |tag| {
                    return if (lexer.long_close(tag)) .long_comment else .open;
                };
                while (lexer.at < source.len and source[lexer.at] != '\n' and
                    source[lexer.at] != '\r') lexer.at += 1;
                return .line_comment;
            },
            '[' => {
                if (lexer.long_open()) |tag| return if (lexer.long_close(tag)) .string else .open;
                if (second != '=') return lexer.take(1, .bracket_open);
                // The source can still end inside the bracket's tag.
                var end = lexer.at + 1;
                while (end < source.len and (is_word(source[end]) or source[end] == '=')) end += 1;
                if (end < source.len) return error.Syntax;
                lexer.at = end;
                return .open;
            },
            '.' => {
                if (second == '.') {
                    if (lexer.peek(2) == '.') return lexer.take(3, .dots);
                    if (lexer.peek(2) == '=') return lexer.take(3, .compound);
                    return lexer.take(2, .binary);
                }
                if (std.ascii.isDigit(second)) return lexer.number();
                return lexer.take(1, .dot);
            },
            '=' => return if (second == '=') lexer.take(2, .binary) else lexer.take(1, .assign),
            '+', '*', '%' => {
                if (second == '=') return lexer.take(2, .compound);
                return lexer.take(1, .binary);
            },
            '/' => {
                if (second == '=') return lexer.take(2, .compound);
                return lexer.take(if (second == '/') 2 else 1, .binary);
            },
            '^' => return lexer.take(1, .binary),
            '&' => return lexer.take(if (second == '&') 2 else 1, .binary),
            '|' => return lexer.take(if (second == '|') 2 else 1, .binary),
            '~' => return if (second == '=') lexer.take(2, .binary) else lexer.take(1, .tilde),
            '!' => return if (second == '=') lexer.take(2, .binary) else lexer.take(1, .bang),
            '<' => {
                if (second == '=' or second == '<') return lexer.take(2, .binary);
                return lexer.take(1, .less);
            },
            '>' => {
                if (second == '=' or second == '>') return lexer.take(2, .binary);
                return lexer.take(1, .greater);
            },
            ':' => return if (second == ':') lexer.take(2, .label) else lexer.take(1, .colon),
            '#' => return lexer.take(1, .hash),
            '(' => return lexer.take(1, .paren_open),
            ')' => return lexer.take(1, .paren_close),
            ']' => return lexer.take(1, .bracket_close),
            '{' => return lexer.take(1, .brace_open),
            '}' => return lexer.take(1, .brace_close),
            ',' => return lexer.take(1, .comma),
            ';' => return lexer.take(1, .semicolon),
            else => return error.Syntax,
        }
    }

    /// The bytes that Lua's lexer reads as one numeral, right or not.
    fn number(lexer: *Lexer) Kind {
        const hex = lexer.peek(0) == '0' and (lexer.peek(1) | 0x20) == 'x';
        while (lexer.at < lexer.source.len) {
            const byte = lexer.peek(0);
            const exponent = (byte | 0x20) == @as(u8, if (hex) 'p' else 'e');
            if (exponent and (lexer.peek(1) == '+' or lexer.peek(1) == '-')) {
                lexer.at += 2;
            } else if (is_word(byte) or byte == '.') {
                lexer.at += 1;
            } else break;
        }
        return .number;
    }

    fn quoted(lexer: *Lexer) error{Syntax}!Kind {
        const source = lexer.source;
        const quote = source[lexer.at];
        lexer.at += 1;
        while (lexer.at < source.len) {
            const byte = source[lexer.at];
            lexer.at += 1;
            if (byte == quote) return .string;
            if (byte == '\n' or byte == '\r') return error.Syntax;
            if (byte != '\\' or lexer.at >= source.len) continue;
            const escaped = source[lexer.at];
            lexer.at += 1;
            if (escaped == 'z') {
                while (std.ascii.isWhitespace(lexer.peek(0))) lexer.at += 1;
            } else if (escaped == '\r' and lexer.peek(0) == '\n') {
                lexer.at += 1;
            }
        }
        return .open;
    }

    /// Steps over the opening long bracket at `[` and returns the bytes between its brackets
    /// (`=`, `==` or `=x`); null, with no step, when none starts there.
    fn long_open(lexer: *Lexer) ?[]const u8 {
        const source = lexer.source;
        assert(source[lexer.at] == '[');
        const start = lexer.at + 1;
        var end = start;
        while (end < source.len and source[end] == '=') end += 1;
        if (end == start + 1 and end < source.len and !std.ascii.isDigit(source[end])) {
            const tag_end = @min(source.len, end + TAG_BYTES_MAX);
            while (end < tag_end and is_word(source[end])) end += 1;
        }
        if (end >= source.len or source[end] != '[') return null;
        lexer.at = end + 1;
        return source[start..end];
    }

    /// Steps over the text to the end of the closing bracket; false: the source ends before it.
    fn long_close(lexer: *Lexer, tag: []const u8) bool {
        const source = lexer.source;
        while (std.mem.findScalarPos(u8, source, lexer.at, ']')) |at| {
            lexer.at = @intCast(at + 1);
            const rest = source[lexer.at..];
            if (rest.len <= tag.len or rest[tag.len] != ']') continue;
            if (!std.mem.startsWith(u8, rest, tag)) continue;
            lexer.at += @intCast(tag.len + 1);
            return true;
        }
        lexer.at = @intCast(source.len);
        return false;
    }
};

fn is_word(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

/// What the parser waits for.
const State = enum {
    statement,
    /// After `return`: values, or the end of the block.
    results,
    /// After the last statement of a block.
    block_end,
    operand,
    operator,
    argument,
    field,
    field_assign,
    member,
    method,
    method_arguments,
    local_name,
    local_more,
    attribute,
    attribute_end,
    function_name,
    function_more,
    function_part,
    parameters,
    parameter,
    parameter_more,
    for_name,
    for_more,
    goto_name,
    label_name,
    label_end,
};

const FrameKind = enum {
    chunk,
    loop,
    branch,
    otherwise,
    repeat,
    function,
    group,
    arguments,
    index,
    key,
    table,
};

const Frame = struct {
    kind: FrameKind,
    /// What the open statement of a block reads.
    head: enum { none, targets, values, results, branch, loop, loop_values, until } = .none,
    /// The last statement of a block, and whether it can still take tokens.
    statement: u32 = 0,
    open: bool = false,
    /// The level of the statements or fields in the frame.
    level: u32,
    /// Nothing is in the frame yet: its end stays on the line.
    empty: bool = true,
    /// A table that is the argument of a call.
    call: bool = false,
    /// A table with all its fields on one line.
    is_inline: bool = false,
    /// A function that is a value, not a statement.
    value: bool = false,

    fn is_block(frame: *const Frame) bool {
        return switch (frame.kind) {
            .chunk, .loop, .branch, .otherwise, .repeat, .function => true,
            .group, .arguments, .index, .key, .table => false,
        };
    }
};

/// The white space before a token, and the level of the token when a line starts there.
const Place = struct {
    gap: enum { none, space, line },
    level: u32,
};

const Layout = struct {
    arena: Allocator,
    source: []const u8,
    /// The server's spans color the source to here.
    colored: u32,
    tokens: std.MultiArrayList(Token) = .empty,
    /// The offset of each token in the text.
    places: std.ArrayList(u32) = .empty,
    text: std.ArrayList(u8) = .empty,
    text_spans: std.ArrayList(CodeSpan) = .empty,
    source_spans: std.ArrayList(CodeSpan) = .empty,
    statements: std.ArrayList(Statement) = .empty,
    frames: [DEPTH_MAX]Frame = undefined,
    depth: u32 = 0,
    state: State = .statement,
    /// The level of the line that the text ends with.
    line_level: u32 = 0,
    /// The next token has no space before it: the last one was an open bracket or a sign.
    tight: bool = true,
    /// The last operand can take arguments, an index or a member.
    callable: bool = false,
    /// The last operand is a call: a statement can end with it.
    called: bool = false,
    /// The function whose head is open is a value.
    function_value: bool = false,
    /// The token that closes the outermost table on one line; the tables before it are in it.
    inline_end: u32 = 0,
    /// The token of this step is the last one of its statement.
    closing: bool = false,

    const Error = Allocator.Error || error{Syntax};

    fn run(layout: *Layout) Error!Parsed {
        var lexer: Lexer = .{ .source = layout.source };
        // Each turn takes at least one byte: SOURCE_BYTES_MAX bounds the loop.
        while (try lexer.next()) |token| try layout.tokens.append(layout.arena, token);
        layout.frames[0] = .{ .kind = .chunk, .level = 0 };
        layout.depth = 1;
        var comment_open = false;
        const tokens = layout.tokens.slice();
        for (tokens.items(.kind), 0..) |kind, index| {
            const at: u32 = @intCast(index);
            const token = tokens.get(at);
            const comment = kind == .line_comment or kind == .long_comment;
            const was = layout.state;
            const count = layout.statements.items.len;
            var place = if (comment) layout.place_comment(token) else try layout.step(at, kind);
            if (index == 0) place = .{ .gap = .none, .level = 0 };
            if (comment_open) place.gap = .line;
            comment_open = kind == .line_comment;
            const start = try layout.put(place, layout.source[token.start..token.end]);
            if (kind == .brace_open) {
                if (at >= layout.inline_end) layout.inline_end = layout.inline_close(at) orelse 0;
                layout.top().is_inline = at < layout.inline_end;
            }
            try layout.places.append(layout.arena, start);
            if (!comment) {
                if (layout.statements.items.len > count) {
                    const statement = &layout.statements.items[count];
                    statement.source.start = token.start;
                    statement.text.start = start;
                }
                layout.extend_open(token.end);
            }
            if (token.start < layout.colored) continue;
            const role = layout.role_of(at, kind, was);
            if (role == .plain) continue;
            const len = token.end - token.start;
            try layout.text_spans.append(
                layout.arena,
                .{ .start = start, .len = len, .role = role },
            );
            try layout.source_spans.append(
                layout.arena,
                .{ .start = token.start, .len = len, .role = role },
            );
        }
        const kinds = tokens.items(.kind);
        const cut = kinds.len > 0 and kinds[kinds.len - 1] == .open;
        return if (!cut and layout.at_end()) .whole else .start;
    }

    /// Whether the source can end here.
    fn at_end(layout: *const Layout) bool {
        if (layout.depth != 1) return false;
        return switch (layout.state) {
            .statement, .results, .block_end, .local_more => true,
            .operator => switch (layout.frames[0].head) {
                .targets => layout.called,
                .values, .results, .until => true,
                .none, .branch, .loop, .loop_values => false,
            },
            else => false,
        };
    }

    /// The token that closes the table of brace `at`, the last token in the text, when the table
    /// fits on the line; the end of the tokens for a table that is open and fits so far.
    fn inline_close(layout: *const Layout, at: u32) ?u32 {
        const tokens = layout.tokens.slice();
        const kinds = tokens.items(.kind);
        assert(kinds[at] == .brace_open);
        const text = layout.text.items;
        const line = if (std.mem.findScalarLast(u8, text, '\n')) |newline| newline + 1 else 0;
        var columns = text.len - line;
        var open: u32 = 1;
        // Each token has a byte or more: LINE_COLUMNS_MAX bounds the loop.
        for (at + 1..kinds.len) |index| {
            const kind = kinds[index];
            const token = tokens.get(index);
            const bytes = layout.source[token.start..token.end];
            switch (kind) {
                .line_comment, .long_comment => return null,
                .string, .open => if (std.mem.findScalar(u8, bytes, '\n') != null) return null,
                .brace_close => {},
                // The last token can still grow into another one.
                else => if (index + 1 == kinds.len) break,
            }
            columns += bytes.len + @as(u32, switch (kind) {
                .kw_function => return null,
                .dot, .colon => if (token.before == .line) return null else 0,
                .comma, .semicolon, .kw_not => 1,
                .assign, .compound, .binary, .minus, .tilde, .less, .greater => 2,
                .kw_and, .kw_or => 2,
                .string, .open, .brace_open => switch (kinds[index - 1]) {
                    .name, .string, .paren_close, .bracket_close, .brace_close => //
                    @intFromBool(token.before != .nothing),
                    else => 0,
                },
                else => 0,
            });
            if (columns > LINE_COLUMNS_MAX) return null;
            switch (kind) {
                .brace_open => open += 1,
                .brace_close => open -= 1,
                else => {},
            }
            if (open == 0) return @intCast(index);
        }
        return @intCast(kinds.len);
    }
    /// Writes the white space of `place` and `bytes`; returns the offset of `bytes`.
    fn put(layout: *Layout, place: Place, bytes: []const u8) Error!u32 {
        const written = layout.text.items;
        const blank: usize = switch (place.gap) {
            // `[[` and `--` would read as another token.
            .none => @intFromBool(written.len > 0 and written[written.len - 1] == bytes[0] and
                (bytes[0] == '[' or bytes[0] == '-')),
            .space => 1,
            .line => 1 + place.level * INDENT_SPACES,
        };
        if (layout.text.items.len + blank + bytes.len > TEXT_BYTES_MAX) return error.Syntax;
        try layout.text.ensureUnusedCapacity(layout.arena, blank + bytes.len);
        if (blank > 0) {
            const white = layout.text.addManyAsSliceAssumeCapacity(blank);
            @memset(white, ' ');
            if (place.gap == .line) {
                white[0] = '\n';
                layout.line_level = place.level;
            }
        }
        const start: u32 = @intCast(layout.text.items.len);
        layout.text.appendSliceAssumeCapacity(bytes);
        return start;
    }

    /// The last token is a part of each open statement.
    fn extend_open(layout: *Layout, source_end: u32) void {
        for (layout.frames[0..layout.depth]) |*frame| {
            if (!frame.open) continue;
            const statement = &layout.statements.items[frame.statement];
            statement.source.end = source_end;
            statement.text.end = @intCast(layout.text.items.len);
        }
        if (layout.closing) layout.top().open = false;
        layout.closing = false;
    }

    /// Adds the parts of `span` (bytes of the source) at the places of their tokens.
    fn move_span(
        layout: *const Layout,
        moved: *std.ArrayList(CodeSpan),
        span: CodeSpan,
    ) Allocator.Error!void {
        const starts = layout.tokens.items(.start);
        const ends = layout.tokens.items(.end);
        const span_end = span.start +| span.len;
        var at = std.sort.upperBound(u32, ends, span.start, order_offsets);
        while (at < starts.len and starts[at] < span_end) : (at += 1) {
            const start = @max(span.start, starts[at]);
            const end = @min(span_end, ends[at]);
            if (end <= start) continue;
            try moved.append(layout.arena, .{
                .start = layout.places.items[at] + (start - starts[at]),
                .len = end - start,
                .role = span.role,
            });
        }
    }

    fn top(layout: *Layout) *Frame {
        assert(layout.depth > 0);
        return &layout.frames[layout.depth - 1];
    }

    fn push(layout: *Layout, frame: Frame) Error!void {
        if (layout.depth >= DEPTH_MAX) return error.Syntax;
        layout.frames[layout.depth] = frame;
        layout.depth += 1;
    }

    fn pop(layout: *Layout) Frame {
        assert(layout.depth > 1);
        layout.depth -= 1;
        return layout.frames[layout.depth];
    }

    /// A comment stays on the line of the token before it, or starts a line of its own.
    fn place_comment(layout: *Layout, token: Token) Place {
        const frame = layout.top();
        const between = switch (layout.state) {
            .statement, .block_end, .field => true,
            .operator => frame.is_block() or frame.kind == .table,
            else => false,
        };
        if (between) frame.empty = false;
        return .{
            .gap = if (token.before == .line) .line else .space,
            .level = if (between) frame.level else frame.level + 1,
        };
    }

    /// Takes one token that is not a comment.
    fn step(layout: *Layout, at: u32, kind: Kind) Error!Place {
        const tight = layout.tight;
        layout.tight = false;
        const frame = layout.top();
        // Inside a statement: the level is for a line that a comment or a chain starts.
        const next: Place = .{ .gap = if (tight) .none else .space, .level = frame.level + 1 };
        const joined: Place = .{ .gap = .none, .level = frame.level + 1 };
        switch (layout.state) {
            .statement => return layout.start_statement(kind),
            .results => switch (kind) {
                .semicolon, .kw_end, .kw_else, .kw_elseif, .kw_until => {
                    try layout.end_statement();
                    return layout.start_statement(kind);
                },
                else => return layout.operand(kind, next),
            },
            .block_end => switch (kind) {
                .semicolon => return joined,
                .kw_end, .kw_else, .kw_elseif, .kw_until => return layout.start_statement(kind),
                else => return error.Syntax,
            },
            .argument => {
                if (kind == .paren_close) return layout.close_paren();
                return layout.operand(kind, next);
            },
            .operand => return layout.operand(kind, next),
            .operator => return layout.after_operand(at, kind),
            .field => return layout.start_field(at, kind),
            .field_assign => {
                try expect(kind == .assign);
                layout.state = .operand;
                return next;
            },
            .member, .method => {
                try expect(kind == .name);
                layout.called = false;
                layout.callable = true;
                layout.state = if (layout.state == .method) .method_arguments else .operator;
                return joined;
            },
            .method_arguments => switch (kind) {
                .paren_open, .brace_open, .string, .open => return layout.after_operand(at, kind),
                else => return error.Syntax,
            },
            .local_name => {
                if (kind == .kw_function) {
                    layout.state = .function_name;
                    return next;
                }
                try expect(kind == .name);
                layout.state = .local_more;
                return next;
            },
            .local_more => switch (kind) {
                .comma => {
                    layout.state = .local_name;
                    return joined;
                },
                .less => {
                    layout.state = .attribute;
                    return next;
                },
                .assign => {
                    frame.head = .values;
                    layout.state = .operand;
                    return next;
                },
                else => {
                    try layout.end_statement();
                    return layout.start_statement(kind);
                },
            },
            .attribute => {
                try expect(kind == .name);
                layout.state = .attribute_end;
                return joined;
            },
            .attribute_end => {
                try expect(kind == .greater);
                layout.state = .local_more;
                return joined;
            },
            .function_name => {
                try expect(kind == .name);
                layout.function_value = false;
                layout.state = .function_more;
                return next;
            },
            .function_more => {
                if (kind == .paren_open) return layout.open_parameters();
                try expect(kind == .dot or kind == .colon);
                layout.state = .function_part;
                return joined;
            },
            .function_part => {
                try expect(kind == .name);
                layout.state = .function_more;
                return joined;
            },
            .parameters => {
                try expect(kind == .paren_open);
                return layout.open_parameters();
            },
            .parameter, .parameter_more => return layout.parameter(kind, tight),
            .for_name => {
                try expect(kind == .name);
                layout.state = .for_more;
                return next;
            },
            .for_more => {
                if (kind == .comma) {
                    layout.state = .for_name;
                    return joined;
                }
                try expect(kind == .assign or kind == .kw_in);
                frame.head = .loop_values;
                layout.state = .operand;
                return next;
            },
            .goto_name => {
                try expect(kind == .name);
                layout.close_statement();
                return next;
            },
            .label_name => {
                try expect(kind == .name);
                layout.state = .label_end;
                return joined;
            },
            .label_end => {
                try expect(kind == .label);
                layout.close_statement();
                return joined;
            },
        }
    }

    fn open_parameters(layout: *Layout) Place {
        layout.state = .parameter;
        layout.tight = true;
        return .{ .gap = .none, .level = layout.top().level + 1 };
    }

    fn parameter(layout: *Layout, kind: Kind, tight: bool) Error!Place {
        const joined: Place = .{ .gap = .none, .level = layout.top().level + 1 };
        const first = layout.state == .parameter;
        switch (kind) {
            .name, .dots => {
                try expect(first);
                layout.state = .parameter_more;
                return .{ .gap = if (tight) .none else .space, .level = joined.level };
            },
            .comma => {
                try expect(!first);
                layout.state = .parameter;
                return joined;
            },
            .paren_close => {
                // `(a, )` has no name after its comma: only `()` closes at the first name.
                try expect(!first or tight);
                try layout.push(.{
                    .kind = .function,
                    .level = layout.line_level + 1,
                    .value = layout.function_value,
                });
                layout.state = .statement;
                return joined;
            },
            else => return error.Syntax,
        }
    }

    /// The first token of a statement, or the word that ends the block.
    fn start_statement(layout: *Layout, kind: Kind) Error!Place {
        const frame = layout.top();
        assert(frame.is_block());
        switch (kind) {
            .semicolon => return .{ .gap = .none, .level = frame.level },
            .kw_end, .kw_else, .kw_elseif, .kw_until => return layout.end_block(kind),
            else => {},
        }
        frame.head = .none;
        layout.callable = false;
        layout.called = false;
        const place: Place = .{ .gap = .line, .level = frame.level };
        switch (kind) {
            .kw_local => layout.state = .local_name,
            .kw_function => layout.state = .function_name,
            .kw_for => layout.state = .for_name,
            .kw_goto => layout.state = .goto_name,
            .kw_return => {
                frame.head = .results;
                layout.state = .results;
            },
            .kw_if => {
                frame.head = .branch;
                layout.state = .operand;
            },
            .kw_while => {
                frame.head = .loop;
                layout.state = .operand;
            },
            .label => {
                layout.state = .label_name;
                layout.tight = true;
            },
            .name => {
                frame.head = .targets;
                layout.callable = true;
                layout.state = .operator;
            },
            .kw_break, .kw_do, .kw_repeat, .paren_open => {},
            else => return error.Syntax,
        }
        // The caller gives the statement its place after the token has one.
        const blank: Range = .{ .start = 0, .end = 0 };
        const index: u32 = @intCast(layout.statements.items.len);
        try layout.statements.append(
            layout.arena,
            .{ .source = blank, .text = blank, .depth = layout.depth },
        );
        frame.empty = false;
        frame.open = true;
        frame.statement = index;
        const level = frame.level + 1;
        switch (kind) {
            .kw_break => layout.close_statement(),
            .kw_do => try layout.open_block(.loop, level),
            .kw_repeat => try layout.open_block(.repeat, level),
            .paren_open => {
                frame.head = .targets;
                try layout.open_group(.group);
                layout.state = .operand;
            },
            else => {},
        }
        return place;
    }

    fn open_block(layout: *Layout, kind: FrameKind, level: u32) Error!void {
        try layout.push(.{ .kind = kind, .level = level });
        layout.state = .statement;
    }

    /// Opens a bracket of an expression: what it holds stays on the line.
    fn open_group(layout: *Layout, kind: FrameKind) Error!void {
        try layout.push(.{ .kind = kind, .level = layout.top().level });
        layout.tight = true;
    }

    /// The token of this step ends the open statement and is a part of it.
    fn close_statement(layout: *Layout) void {
        layout.top().head = .none;
        layout.state = .statement;
        layout.closing = true;
    }

    /// The token before this one was the last one of the open statement.
    fn end_statement(layout: *Layout) Error!void {
        const frame = layout.top();
        switch (frame.head) {
            .targets => try expect(layout.called),
            .branch, .loop, .loop_values => return error.Syntax,
            .none, .values, .results, .until => {},
        }
        layout.state = if (frame.head == .results) .block_end else .statement;
        frame.head = .none;
        frame.open = false;
    }

    /// `end`, `else`, `elseif` or `until`.
    fn end_block(layout: *Layout, kind: Kind) Error!Place {
        if (layout.depth < 2) return error.Syntax;
        const block = layout.pop();
        const outer = layout.top();
        assert(block.level > 0);
        const place: Place = .{
            .gap = if (block.empty and kind == .kw_end) .space else .line,
            .level = block.level - 1,
        };
        switch (kind) {
            .kw_end => switch (block.kind) {
                .function => if (block.value) {
                    layout.callable = false;
                    layout.called = false;
                    layout.state = .operator;
                } else layout.close_statement(),
                .loop, .branch, .otherwise => layout.close_statement(),
                else => return error.Syntax,
            },
            .kw_else => {
                try expect(block.kind == .branch);
                try layout.open_block(.otherwise, block.level);
            },
            .kw_elseif => {
                try expect(block.kind == .branch);
                outer.head = .branch;
                layout.state = .operand;
            },
            .kw_until => {
                try expect(block.kind == .repeat);
                outer.head = .until;
                layout.state = .operand;
            },
            else => unreachable,
        }
        return place;
    }

    fn operand(layout: *Layout, kind: Kind, place: Place) Error!Place {
        layout.called = false;
        layout.callable = kind == .name;
        switch (kind) {
            .name, .number, .string, .open, .dots, .kw_nil, .kw_true, .kw_false => {
                layout.state = .operator;
            },
            .paren_open => {
                try layout.open_group(.group);
                layout.state = .operand;
            },
            .brace_open => try layout.open_table(false),
            .kw_function => {
                layout.function_value = true;
                layout.state = .parameters;
            },
            .minus, .tilde, .hash, .bang => {
                layout.tight = true;
                layout.state = .operand;
            },
            .kw_not => layout.state = .operand,
            else => return error.Syntax,
        }
        return place;
    }

    fn open_table(layout: *Layout, call: bool) Error!void {
        try layout.push(.{ .kind = .table, .level = layout.line_level + 1, .call = call });
        layout.state = .field;
    }

    /// The first token of a table field, or the end of the table.
    fn start_field(layout: *Layout, at: u32, kind: Kind) Error!Place {
        const frame = layout.top();
        assert(frame.kind == .table);
        if (kind == .brace_close) return layout.close_table();
        const place: Place = if (frame.is_inline)
            .{ .gap = if (frame.empty) .none else .space, .level = frame.level }
        else
            .{ .gap = .line, .level = frame.level };
        frame.empty = false;
        // The operand opens its own brackets from the line that it starts.
        if (!frame.is_inline) layout.line_level = frame.level;
        const kinds = layout.tokens.items(.kind);
        if (kind == .bracket_open) {
            try layout.open_group(.key);
            layout.state = .operand;
            return place;
        }
        if (kind == .name and at + 1 < kinds.len and kinds[at + 1] == .assign) {
            layout.state = .field_assign;
            return place;
        }
        return layout.operand(kind, place);
    }

    fn close_table(layout: *Layout) Place {
        const table = layout.pop();
        assert(table.kind == .table and table.level > 0);
        layout.callable = table.call;
        layout.called = table.call;
        layout.state = .operator;
        const on_line = table.empty or table.is_inline;
        return .{ .gap = if (on_line) .none else .line, .level = table.level - 1 };
    }

    fn close_paren(layout: *Layout) Error!Place {
        const frame = layout.top();
        try expect(frame.kind == .group or frame.kind == .arguments);
        layout.called = frame.kind == .arguments;
        layout.callable = true;
        layout.state = .operator;
        const level = frame.level + 1;
        _ = layout.pop();
        return .{ .gap = .none, .level = level };
    }

    /// The token after a whole operand: it goes on with the expression, or it ends it.
    fn after_operand(layout: *Layout, at: u32, kind: Kind) Error!Place {
        const frame = layout.top();
        const before = layout.tokens.items(.before)[at];
        const space: Place = .{ .gap = .space, .level = frame.level + 1 };
        const joined: Place = .{ .gap = .none, .level = frame.level + 1 };
        const as_written: Place = .{
            .gap = if (before == .nothing) .none else .space,
            .level = frame.level + 1,
        };
        switch (kind) {
            .binary, .minus, .tilde, .less, .greater, .kw_and, .kw_or => {
                if (frame.head == .targets) return error.Syntax;
                layout.state = .operand;
                return space;
            },
            .dot, .colon => {
                try expect(layout.callable);
                layout.state = if (kind == .dot) .member else .method;
                // A chain that the author broke into lines stays in lines.
                return if (before == .line) .{ .gap = .line, .level = joined.level } else joined;
            },
            .paren_open => if (layout.callable) {
                try layout.open_group(.arguments);
                layout.state = .argument;
                return joined;
            },
            .bracket_open => if (layout.callable) {
                try layout.open_group(.index);
                layout.state = .operand;
                return joined;
            },
            .brace_open => if (layout.callable) {
                try layout.open_table(true);
                return as_written;
            },
            .string, .open => if (layout.callable) {
                layout.called = true;
                layout.state = .operator;
                return as_written;
            },
            .comma => {
                switch (frame.kind) {
                    .arguments => layout.state = .operand,
                    .table => layout.state = .field,
                    .group, .index, .key => return error.Syntax,
                    else => {
                        switch (frame.head) {
                            .targets => try expect(!layout.called and layout.callable),
                            .values, .results, .loop_values => {},
                            .none, .branch, .loop, .until => return error.Syntax,
                        }
                        layout.state = .operand;
                    },
                }
                return joined;
            },
            .semicolon => if (frame.kind == .table) {
                layout.state = .field;
                return joined;
            },
            .assign, .compound => {
                try expect(frame.head == .targets and layout.callable and !layout.called);
                frame.head = .values;
                layout.state = .operand;
                return space;
            },
            .paren_close => return layout.close_paren(),
            .bracket_close => {
                try expect(frame.kind == .index or frame.kind == .key);
                const key = layout.pop().kind == .key;
                layout.called = false;
                layout.callable = true;
                layout.state = if (key) .field_assign else .operator;
                return joined;
            },
            .brace_close => {
                try expect(frame.kind == .table);
                return layout.close_table();
            },
            .kw_then, .kw_do => {
                const branch = kind == .kw_then;
                try expect(switch (frame.head) {
                    .branch => branch,
                    .loop, .loop_values => !branch,
                    else => false,
                });
                frame.head = .none;
                try layout.open_block(if (branch) .branch else .loop, frame.level + 1);
                return space;
            },
            else => {},
        }
        // The token does not go on with the expression: it starts a statement.
        try expect(frame.is_block());
        try layout.end_statement();
        if (layout.state == .block_end) {
            if (kind == .semicolon) return joined;
            try expect(switch (kind) {
                .kw_end, .kw_else, .kw_elseif, .kw_until => true,
                else => false,
            });
        }
        return layout.start_statement(kind);
    }

    /// The color of a token from its kind; `was` is what the parser waited for before it.
    fn role_of(layout: *const Layout, at: u32, kind: Kind, was: State) Role {
        return switch (kind) {
            .name => {
                const kinds = layout.tokens.items(.kind);
                const called = at + 1 < kinds.len and switch (kinds[at + 1]) {
                    .paren_open, .brace_open, .string => true,
                    else => false,
                };
                return switch (was) {
                    .function_name, .function_part => .function,
                    .parameter => .parameter,
                    .local_name, .for_name, .attribute, .goto_name, .label_name => .plain,
                    .member, .method => if (called) .function else .property,
                    .field => if (layout.state == .field_assign)
                        .property
                    else if (called) .function else .plain,
                    else => if (called) .function else .plain,
                };
            },
            .number => .number,
            .string, .open => .string,
            .line_comment, .long_comment => .comment,
            .kw_true, .kw_false => .boolean,
            .kw_nil => .constant_builtin,
            .kw_and, .kw_or, .kw_not => .keyword_operator,
            .kw_function, .kw_local, .kw_in => .keyword,
            .kw_break, .kw_do, .kw_else, .kw_elseif, .kw_end, .kw_for, .kw_goto => .keyword_control,
            .kw_if, .kw_repeat, .kw_return, .kw_then, .kw_until, .kw_while => .keyword_control,
            .assign, .compound, .binary, .minus, .tilde, .hash, .bang, .less => .operator,
            .greater, .dots => .operator,
            .paren_open, .paren_close, .bracket_open, .bracket_close => .punct_bracket,
            .brace_open, .brace_close => .punct_bracket,
            .dot, .colon, .label, .comma, .semicolon => .punct_delimiter,
        };
    }
};

fn expect(right: bool) error{Syntax}!void {
    if (!right) return error.Syntax;
}
fn order_offsets(left: u32, right: u32) std.math.Order {
    return std.math.order(left, right);
}
