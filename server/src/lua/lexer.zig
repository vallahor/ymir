//! The Lua 5.4 lexer (manual section 3.1), on the design of llex.c:
//! tokens are offsets into the source, nothing is copied unless a string needs its escapes
//! decoded. Errors carry llex.c's messages. Lexing is on demand, as llex.c, so the first error
//! (lexical or syntactic) is the one the VM reports.

const Lexer = @This();

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ast_mod = @import("ast.zig");
const Ast = ast_mod.Ast;
const ErrorKind = ast_mod.ErrorKind;

src: []const u8,
pos: u32,
line: i32,
ast: *Ast,
arena: Allocator,
buf: std.ArrayList(u8), // llex.c's buffer: decoded strings and error texts
chunk_id: []const u8,
err: ast_mod.Error,
/// The rest of a growing source; null: `src` is all of it.
source: ?Source,
/// The token a syntax error names: the parser's current token, or a short string that a
/// line break ended. Null when the error names none. Codemode's slip hints read it.
err_at: ?Token,

/// A parse stops at its first error; `Lexer.err` holds the message.
pub const Fail = error{ParseFailed} || Allocator.Error;

/// The text of a source that grows while it is parsed (engine.zig, `run_streamed`). `more`
/// waits until the text is longer than `known` bytes or ends, then gives all of it. Each text
/// it gives starts at the same address and keeps the bytes given before. Until the last one,
/// a text ends just after a '\n': a token that is not a long string, a long comment or a short
/// string with a line break inside it ends inside the text, so only `cur` asks for more. When
/// the run must stop, `more` gives the text it has at once and the source ends.
pub const Source = struct {
    context: *anyopaque,
    more: *const fn (context: *anyopaque, known: usize) []const u8,
    /// True when the `len` bytes `more` gave are the whole source. Null: only a `more` that
    /// gives no new byte ends the source.
    ended: ?*const fn (context: *anyopaque, len: usize) bool = null,
};

/// A token: a single byte (its value, below 256) or a reserved word or symbol (from 257, in
/// llex.c's order).
pub const Tk = enum(u16) {
    kw_and = 257,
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
    idiv,
    concat,
    dots,
    eq,
    ge,
    le,
    ne,
    shl,
    shr,
    dbcolon,
    add_assign,
    sub_assign,
    mul_assign,
    div_assign,
    mod_assign,
    concat_assign,
    eos,
    float,
    int,
    name,
    string,
    _,
};

pub const FIRST_RESERVED: u16 = 257;

/// The token of a single byte.
pub inline fn ch(c: u8) Tk {
    return @fromBackingInt(@intCast(c));
}

/// llex.c luaX_tokens, ORDER RESERVED.
const TOKEN_TEXT = [_][]const u8{
    "and",      "break",    "do",     "else",   "elseif",   "end",       "false",
    "for",      "function", "goto",   "if",     "in",       "local",     "nil",
    "not",      "or",       "repeat", "return", "then",     "true",      "until",
    "while",    "//",       "..",     "...",    "==",       ">=",        "<=",
    "~=",       "<<",       ">>",     "::",     "+=",       "-=",        "*=",
    "/=",       "%=",       "..=",    "<eof>",  "<number>", "<integer>", "<name>",
    "<string>",
};

comptime {
    assert(TOKEN_TEXT.len == @backingInt(Tk.string) - FIRST_RESERVED + 1);
}

pub const Token = struct {
    kind: Tk,
    start: u32, // source bytes
    end: u32,
    line: i32, // the line of the first byte
    /// name: NameId; string: StrId; int: i64 bits; float: f64 bits.
    value: u64 = 0,
};

comptime {
    assert(@sizeOf(Token) == 24);
}

const CC_ALPHA: u8 = 1; // letter or '_' (lislalpha)
const CC_DIGIT: u8 = 2;
const CC_XDIGIT: u8 = 4;
const CC_SPACE: u8 = 8;
const CC_PRINT: u8 = 16;
pub const CC_ALNUM: u8 = CC_ALPHA | CC_DIGIT;

/// lctype.c without LUA_UCID: bytes over 127 are neither letters nor printable.
pub const CHAR_CLASS: [256]u8 = blk: {
    var t: [256]u8 = @splat(0);
    for ([_]u8{ '\t', '\n', 0x0b, 0x0c, '\r' }) |c| t[c] = CC_SPACE;
    t[' '] = CC_SPACE | CC_PRINT;
    for ('!'..'/' + 1) |c| t[c] = CC_PRINT;
    for ('0'..'9' + 1) |c| t[c] = CC_DIGIT | CC_XDIGIT | CC_PRINT;
    for (':'..'@' + 1) |c| t[c] = CC_PRINT;
    for ('A'..'F' + 1) |c| t[c] = CC_ALPHA | CC_XDIGIT | CC_PRINT;
    for ('G'..'Z' + 1) |c| t[c] = CC_ALPHA | CC_PRINT;
    for ('['..'^' + 1) |c| t[c] = CC_PRINT;
    t['_'] = CC_ALPHA | CC_PRINT;
    t['`'] = CC_PRINT;
    for ('a'..'f' + 1) |c| t[c] = CC_ALPHA | CC_XDIGIT | CC_PRINT;
    for ('g'..'z' + 1) |c| t[c] = CC_ALPHA | CC_PRINT;
    for ('{'..'~' + 1) |c| t[c] = CC_PRINT;
    break :blk t;
};

inline fn is_class(c: i32, class: u8) bool {
    if (c < 0) return false;
    return CHAR_CLASS[@intCast(c)] & class != 0;
}

const EOZ: i32 = -1;

pub const LONG_TAG_LEN_MAX: usize = 32;

pub const LongTag = struct {
    buf: [LONG_TAG_LEN_MAX]u8 = undefined,
    len: u8 = 0,

    pub fn slice(self: *const LongTag) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const LongDelim = union(enum) {
    level: u32,
    tag: LongTag,
};

pub const LongOpen = struct {
    delim: LongDelim,
    body: usize,
};

/// Scans a Lua long bracket opener (`[=*[` or tagged `[=<ident>[`) at `i`; null if none opens.
pub fn scan_long_open(s: []const u8, i: usize) ?LongOpen {
    if (i >= s.len or s[i] != '[') return null;
    var j = i + 1;
    while (j < s.len and s[j] == '=') j += 1;
    if (j < s.len and s[j] == '[') {
        return .{ .delim = .{ .level = @intCast(j - i - 1) }, .body = j + 1 };
    }
    if (j == i + 2 and j < s.len and (CHAR_CLASS[s[j]] & CC_ALPHA) != 0) {
        var tag: LongTag = .{};
        while (j < s.len and (CHAR_CLASS[s[j]] & CC_ALNUM) != 0 and tag.len < LONG_TAG_LEN_MAX) {
            tag.buf[tag.len] = s[j];
            tag.len += 1;
            j += 1;
        }
        if (j < s.len and s[j] == '[') {
            return .{ .delim = .{ .tag = tag }, .body = j + 1 };
        }
    }
    return null;
}

/// Index right after the matching closer (`]=*]` or `]=<tag>]`) for `open`, or null if unclosed.
pub fn skip_long_close(s: []const u8, open: LongOpen) ?usize {
    assert(open.body <= s.len);
    var at = open.body;
    switch (open.delim) {
        .level => |level| {
            while (std.mem.findScalarPos(u8, s, at, ']')) |close| {
                var k = close + 1;
                while (k < s.len and s[k] == '=') k += 1;
                if (k - close - 1 == level and k < s.len and s[k] == ']') return k + 1;
                at = close + 1;
            }
            return null;
        },
        .tag => |tag| {
            const t = tag.slice();
            while (std.mem.findScalarPos(u8, s, at, ']')) |close| {
                const end = close + 2 + t.len;
                if (end < s.len and s[close + 1] == '=' and
                    std.mem.eql(u8, s[close + 2 .. end], t) and s[end] == ']')
                {
                    return end + 1;
                }
                at = close + 1;
            }
            return null;
        },
    }
}

/// Reserved words by length, then by text.
pub fn keyword(s: []const u8) Tk {
    const eql = std.mem.eql;
    switch (s.len) {
        2 => {
            if (eql(u8, s, "do")) return .kw_do;
            if (eql(u8, s, "if")) return .kw_if;
            if (eql(u8, s, "in")) return .kw_in;
            if (eql(u8, s, "or")) return .kw_or;
        },
        3 => {
            if (eql(u8, s, "and")) return .kw_and;
            if (eql(u8, s, "end")) return .kw_end;
            if (eql(u8, s, "for")) return .kw_for;
            if (eql(u8, s, "nil")) return .kw_nil;
            if (eql(u8, s, "not")) return .kw_not;
        },
        4 => {
            if (eql(u8, s, "else")) return .kw_else;
            if (eql(u8, s, "goto")) return .kw_goto;
            if (eql(u8, s, "then")) return .kw_then;
            if (eql(u8, s, "true")) return .kw_true;
        },
        5 => {
            if (eql(u8, s, "break")) return .kw_break;
            if (eql(u8, s, "false")) return .kw_false;
            if (eql(u8, s, "local")) return .kw_local;
            if (eql(u8, s, "until")) return .kw_until;
            if (eql(u8, s, "while")) return .kw_while;
        },
        6 => {
            if (eql(u8, s, "elseif")) return .kw_elseif;
            if (eql(u8, s, "repeat")) return .kw_repeat;
            if (eql(u8, s, "return")) return .kw_return;
        },
        8 => {
            if (eql(u8, s, "function")) return .kw_function;
        },
        else => {},
    }
    return .name;
}

pub fn init(lx: *Lexer, src: []const u8, ast: *Ast, arena: Allocator, chunk_id: []const u8) void {
    assert(src.len < std.math.maxInt(u32));
    lx.* = .{
        .src = src,
        .pos = 0,
        .line = 1,
        .ast = ast,
        .arena = arena,
        .buf = .empty,
        .chunk_id = chunk_id,
        .err = .{},
        .source = null,
        .err_at = null,
    };
}

const ParenEnd = enum { suffix, plain, cut };

/// Whether the `)` that closes the `(` at `open` takes `.`, `:` or `(`. It reads ahead of the
/// token position: a growing source gives its next bytes first.
pub fn paren_takes_suffix(lx: *Lexer, open: u32) bool {
    assert(lx.src[open] == '(');
    // Each turn grows the source: bounded by its length.
    while (true) {
        switch (paren_end(lx.src, open)) {
            .suffix => return true,
            .plain => return false,
            .cut => {},
        }
        const source = lx.source orelse return false;
        const src = source.more(source.context, lx.src.len);
        if (src.len <= lx.src.len) return false;
        lx.src = src;
        lx.ast.source = src;
    }
}

fn paren_end(s: []const u8, open: usize) ParenEnd {
    var depth: u32 = 0;
    var at = open;
    while (at < s.len) {
        const c = s[at];
        if (is_class(c, CC_SPACE)) {
            at += 1;
            continue;
        }
        if (c == '-' and at + 1 < s.len and s[at + 1] == '-') {
            at = if (scan_long_open(s, at + 2)) |long|
                skip_long_close(s, long) orelse return .cut
            else
                std.mem.findScalarPos(u8, s, at, '\n') orelse return .cut;
            continue;
        }
        if (depth == 0 and at > open) {
            if (c == '(') return .suffix;
            if (c != '.' and c != ':') return .plain;
            if (at + 1 >= s.len) return .cut;
            return if (s[at + 1] == c) .plain else .suffix;
        }
        switch (c) {
            '(' => depth += 1,
            ')' => depth -= 1,
            '\'', '"' => {
                at += 1;
                while (at < s.len and s[at] != c) at += if (s[at] == '\\') 2 else 1;
            },
            '[' => if (scan_long_open(s, at)) |long| {
                at = skip_long_close(s, long) orelse return .cut;
                continue;
            },
            else => {},
        }
        at += 1;
    }
    return .cut;
}

/// The first error ends the parse: records the VM's message and returns ParseFailed.
pub fn fail(lx: *Lexer, kind: ErrorKind, msg: []const u8, near: []const u8) Fail {
    assert(kind != .none);
    assert(lx.err.kind == .none);
    const text = if (kind == .runtime)
        msg
    else if (near.len == 0)
        try lx.arena.print("{s}:{d}: {s}", .{ lx.chunk_id, lx.line, msg })
    else
        try lx.arena.print(
            "{s}:{d}: {s} near {s}",
            .{ lx.chunk_id, lx.line, msg, near },
        );
    lx.err = .{ .kind = kind, .message = text, .line = lx.line };
    return error.ParseFailed;
}

inline fn cur(lx: *Lexer) i32 {
    if (lx.pos < lx.src.len) return lx.src[lx.pos];
    return lx.refill();
}

/// At the end of `src`: the next byte of a growing source, else EOZ.
fn refill(lx: *Lexer) i32 {
    @branchHint(.cold);
    const source = lx.source orelse return EOZ;
    const src = source.more(source.context, lx.src.len);
    if (src.len <= lx.pos) {
        lx.source = null;
        return EOZ;
    }
    assert(lx.src.len == 0 or src.ptr == lx.src.ptr);
    lx.src = src;
    lx.ast.source = src;
    if (source.ended) |ended| {
        if (ended(source.context, src.len)) lx.source = null;
    }
    return src[lx.pos];
}

inline fn is_newline(c: i32) bool {
    return c == '\n' or c == '\r';
}

/// llex.c inclinenumber: '\n', '\r', "\n\r" and "\r\n" are one line break.
fn inc_line(lx: *Lexer) void {
    const old = lx.cur();
    assert(is_newline(old));
    lx.pos += 1;
    const c = lx.cur();
    if (is_newline(c) and c != old) lx.pos += 1;
    lx.line += 1;
}

const OpenBracket = union(enum) {
    delim: LongDelim,
    lone,
    invalid,
};

/// Scans `[=*[` or tagged `[=<ident>[` at '['. Restores `pos` after '=' when a tag lacks '['
/// so invalid delimiter diagnostics keep the exact `[=` span.
fn skip_long_open(lx: *Lexer) OpenBracket {
    assert(lx.cur() == '[');
    lx.pos += 1;
    var count: u32 = 0;
    while (lx.cur() == '=') {
        lx.pos += 1;
        count += 1;
    }
    if (lx.cur() == '[') return .{ .delim = .{ .level = count } };
    if (count == 0) return .lone;
    if (count == 1 and is_class(lx.cur(), CC_ALPHA)) {
        const saved = lx.pos;
        var tag: LongTag = .{};
        while (is_class(lx.cur(), CC_ALNUM) and tag.len < LONG_TAG_LEN_MAX) {
            tag.buf[tag.len] = @intCast(lx.cur());
            tag.len += 1;
            lx.pos += 1;
        }
        if (lx.cur() == '[') return .{ .delim = .{ .tag = tag } };
        lx.pos = saved;
    }
    return .invalid;
}

/// llex.c skip_sep at ']': 2 + the level for a full closer, 1 for a lone ']', 0 for ']='.
fn skip_close_sep(lx: *Lexer) u32 {
    assert(lx.cur() == ']');
    lx.pos += 1;
    var count: u32 = 0;
    while (lx.cur() == '=') {
        lx.pos += 1;
        count += 1;
    }
    if (lx.cur() == ']') return count + 2;
    return if (count == 0) 1 else 0;
}

/// Matches the closing delimiter at ']'. Always advances `pos` by at least 1 and never consumes
/// a mismatched ']', newline, or EOZ so the caller still sees them on the next iteration.
fn match_long_close(lx: *Lexer, delim: LongDelim) bool {
    assert(lx.cur() == ']');
    switch (delim) {
        .level => |level| return lx.skip_close_sep() == level + 2,
        .tag => |tag| {
            lx.pos += 1;
            if (lx.cur() != '=') return false;
            lx.pos += 1;
            for (tag.slice()) |b| {
                if (lx.cur() != b) return false;
                lx.pos += 1;
            }
            return lx.cur() == ']';
        },
    }
}

/// The next token (llex.c llex).
pub fn scan(lx: *Lexer) Fail!Token {
    var t: Token = .{ .kind = .eos, .start = lx.pos, .end = lx.pos, .line = lx.line };
    // Each turn consumes at least one byte: bounded by the source length.
    while (true) {
        t.start = lx.pos;
        t.line = lx.line;
        const c = lx.cur();
        // After `cur`: a growing source may have more text now.
        const src = lx.src;
        switch (c) {
            '\n', '\r' => {
                lx.inc_line();
                continue;
            },
            ' ', 0x0c, '\t', 0x0b => {
                lx.pos += 1;
                continue;
            },
            '-' => {
                lx.pos += 1;
                if (lx.cur() == '=') {
                    lx.pos += 1;
                    t.kind = .sub_assign;
                } else if (lx.cur() != '-') {
                    t.kind = ch('-');
                } else {
                    lx.pos += 1;
                    if (lx.cur() == '[') {
                        switch (lx.skip_long_open()) {
                            .delim => |delim| {
                                try lx.read_long_string(&t, delim, false);
                                continue;
                            },
                            .lone, .invalid => {},
                        }
                    }
                    while (lx.pos < src.len and src[lx.pos] != '\n' and src[lx.pos] != '\r') {
                        lx.pos += 1;
                    }
                    continue;
                }
            },
            '[' => {
                switch (lx.skip_long_open()) {
                    .delim => |delim| {
                        try lx.read_long_string(&t, delim, true);
                        t.kind = .string;
                    },
                    .invalid => {
                        return lx.fail(
                            .syntax,
                            "invalid long string delimiter",
                            try lx.quote(lx.src[t.start..lx.pos]),
                        );
                    },
                    .lone => t.kind = ch('['),
                }
            },
            '=' => t.kind = lx.two(ch('='), '=', .eq),
            '<' => {
                lx.pos += 1;
                t.kind = ch('<');
                const c2 = lx.cur();
                if (c2 == '=') {
                    lx.pos += 1;
                    t.kind = .le;
                } else if (c2 == '<') {
                    lx.pos += 1;
                    t.kind = .shl;
                }
            },
            '>' => {
                lx.pos += 1;
                t.kind = ch('>');
                const c2 = lx.cur();
                if (c2 == '=') {
                    lx.pos += 1;
                    t.kind = .ge;
                } else if (c2 == '>') {
                    lx.pos += 1;
                    t.kind = .shr;
                }
            },
            '+' => t.kind = lx.two(ch('+'), '=', .add_assign),
            '*' => t.kind = lx.two(ch('*'), '=', .mul_assign),
            '%' => t.kind = lx.two(ch('%'), '=', .mod_assign),
            '/' => {
                lx.pos += 1;
                t.kind = ch('/');
                const c2 = lx.cur();
                if (c2 == '/') {
                    lx.pos += 1;
                    t.kind = .idiv;
                } else if (c2 == '=') {
                    lx.pos += 1;
                    t.kind = .div_assign;
                }
            },
            '~' => t.kind = lx.two(ch('~'), '=', .ne),
            '!' => t.kind = lx.two(.kw_not, '=', .ne),
            '&' => t.kind = lx.two(ch('&'), '&', .kw_and),
            '|' => t.kind = lx.two(ch('|'), '|', .kw_or),
            ':' => t.kind = lx.two(ch(':'), ':', .dbcolon),
            '"', '\'' => {
                try lx.read_string(&t, @intCast(c));
                t.kind = .string;
            },
            '.' => {
                lx.pos += 1;
                if (lx.cur() == '.') {
                    lx.pos += 1;
                    t.kind = .concat;
                    const c2 = lx.cur();
                    if (c2 == '.') {
                        lx.pos += 1;
                        t.kind = .dots;
                    } else if (c2 == '=') {
                        lx.pos += 1;
                        t.kind = .concat_assign;
                    }
                } else if (!is_class(lx.cur(), CC_DIGIT)) {
                    t.kind = ch('.');
                } else {
                    try lx.read_numeral(&t);
                }
            },
            '0'...'9' => try lx.read_numeral(&t),
            EOZ => t.kind = .eos,
            else => {
                assert(c >= 0);
                if (is_class(c, CC_ALPHA)) {
                    var i = lx.pos + 1;
                    while (i < src.len and CHAR_CLASS[src[i]] & CC_ALNUM != 0) i += 1;
                    lx.pos = i;
                    const s = src[t.start..i];
                    t.kind = keyword(s);
                    if (t.kind == .name) t.value = try lx.ast.intern(lx.arena, s);
                } else {
                    lx.pos += 1;
                    t.kind = ch(@intCast(c));
                }
            },
        }
        t.end = lx.pos;
        assert(t.end >= t.start);
        return t;
    }
}

/// A one- or two-byte symbol: `one`, or `both` when the next byte is `second`.
inline fn two(lx: *Lexer, one: Tk, second: u8, both: Tk) Tk {
    lx.pos += 1;
    if (lx.cur() == second) {
        lx.pos += 1;
        return both;
    }
    return one;
}

/// llex.c read_numeral and lobject.c luaO_str2num.
fn read_numeral(lx: *Lexer, t: *Token) Fail!void {
    const src = lx.src;
    const first = src[lx.pos];
    lx.pos += 1;
    var e1: i32 = 'e';
    var e2: i32 = 'E';
    if (first == '0') {
        const c = lx.cur();
        if (c == 'x' or c == 'X') {
            lx.pos += 1;
            e1 = 'p';
            e2 = 'P';
        }
    }
    // Each turn consumes a byte: bounded by the source length.
    while (true) {
        const c = lx.cur();
        if (c == e1 or c == e2) {
            lx.pos += 1;
            const s = lx.cur();
            if (s == '-' or s == '+') lx.pos += 1;
        } else if (is_class(c, CC_XDIGIT) or c == '.') {
            lx.pos += 1;
        } else {
            break;
        }
    }
    if (is_class(lx.cur(), CC_ALPHA)) lx.pos += 1;
    const text = lx.src[t.start..lx.pos];
    if (str2int(text)) |i| {
        t.kind = .int;
        t.value = @bitCast(i);
        return;
    }
    if (str2d(text)) |f| {
        t.kind = .float;
        t.value = @bitCast(f);
        return;
    }
    return lx.fail(.syntax, "malformed number", try lx.quote(text));
}

/// llex.c read_long_string after skip_long_open stopped at the second '['.
fn read_long_string(lx: *Lexer, t: *Token, delim: LongDelim, is_string: bool) Fail!void {
    assert(lx.cur() == '[');
    const line = lx.line;
    lx.pos += 1;
    if (is_newline(lx.cur())) lx.inc_line();
    const first = lx.pos;
    var has_cr = false;
    // Each turn consumes at least one byte or fails at EOZ: bounded by the source length.
    while (true) {
        const c = lx.cur();
        switch (c) {
            EOZ => {
                const what = if (is_string) "string" else "comment";
                const msg = try lx.arena.print(
                    "unfinished long {s} (starting at line {d})",
                    .{ what, line },
                );
                return lx.fail(.syntax, msg, "<eof>");
            },
            ']' => {
                const last = lx.pos;
                if (lx.match_long_close(delim)) {
                    lx.pos += 1;
                    if (is_string) {
                        if (has_cr) {
                            lx.buf.clearRetainingCapacity();
                            try lx.long_decode(lx.src[first..last]);
                            t.value = try lx.ast.add_bytes(lx.arena, lx.buf.items);
                        } else {
                            t.value = try lx.ast.add_str(lx.arena, first, last);
                        }
                    }
                    return;
                }
            },
            '\n', '\r' => {
                if (c == '\r') has_cr = true;
                lx.inc_line();
            },
            else => lx.pos += 1,
        }
    }
}

/// A long string's text with every line break saved as '\n' (read_long_string's
/// save(ls, '\n')).
fn long_decode(lx: *Lexer, s: []const u8) Allocator.Error!void {
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '\n' or c == '\r') {
            try lx.buf.append(lx.arena, '\n');
            if (i + 1 < s.len and (s[i + 1] == '\n' or s[i + 1] == '\r') and s[i + 1] != c) {
                i += 1;
            }
        } else {
            try lx.buf.append(lx.arena, c);
        }
    }
}

/// A short string: the fast path slices a string without escapes; else read_string_saving
/// decodes as llex.c does.
fn read_string(lx: *Lexer, t: *Token, del: u8) Fail!void {
    const src = lx.src;
    var i = lx.pos + 1;
    while (i < src.len) : (i += 1) {
        const c = src[i];
        if (c == del) {
            t.value = try lx.ast.add_str(lx.arena, lx.pos + 1, i);
            lx.pos = i + 1;
            return;
        }
        if (c == '\\' or c == '\n' or c == '\r') break;
    }
    return lx.read_string_saving(t, del);
}

inline fn save_next(lx: *Lexer) Allocator.Error!void {
    try lx.buf.append(lx.arena, lx.src[lx.pos]);
    lx.pos += 1;
}

/// llex.c read_string with its buffer: the buffer keeps the delimiter and the decoded text,
/// as error messages show.
fn read_string_saving(lx: *Lexer, t: *Token, del: u8) Fail!void {
    lx.buf.clearRetainingCapacity();
    try lx.save_next();
    while (lx.cur() != del) {
        const c = lx.cur();
        switch (c) {
            EOZ => {
                lx.err_at = .{ .kind = .string, .start = t.start, .end = lx.pos, .line = t.line };
                return lx.fail(.syntax, "unfinished string", "<eof>");
            },
            '\n', '\r' => {
                const near = try lx.quote(lx.buf.items);
                lx.err_at = .{ .kind = .string, .start = t.start, .end = lx.pos, .line = t.line };
                return lx.fail(.syntax, "unfinished string", near);
            },
            '\\' => {
                try lx.save_next();
                const e = lx.cur();
                var v: u8 = 0;
                switch (e) {
                    'a' => v = 0x07,
                    'b' => v = 0x08,
                    'f' => v = 0x0c,
                    'n' => v = '\n',
                    'r' => v = '\r',
                    't' => v = '\t',
                    'v' => v = 0x0b,
                    '\\', '"', '\'' => v = @intCast(e),
                    'x' => v = try lx.read_hex_esc(),
                    'u' => {
                        try lx.utf8_esc();
                        continue;
                    },
                    '\n', '\r' => {
                        lx.inc_line();
                        _ = lx.buf.pop();
                        try lx.buf.append(lx.arena, '\n');
                        continue;
                    },
                    EOZ => continue,
                    'z' => {
                        _ = lx.buf.pop();
                        lx.pos += 1;
                        while (is_class(lx.cur(), CC_SPACE)) {
                            if (is_newline(lx.cur())) lx.inc_line() else lx.pos += 1;
                        }
                        continue;
                    },
                    else => {
                        try lx.esc_check(is_class(e, CC_DIGIT), "invalid escape sequence");
                        var r: u32 = 0;
                        var i: u32 = 0;
                        // llex.c readdecesc: up to 3 digits.
                        while (i < 3) : (i += 1) {
                            const d = lx.cur();
                            if (!is_class(d, CC_DIGIT)) break;
                            r = r * 10 + @as(u32, @intCast(d - '0'));
                            try lx.save_next();
                        }
                        // llex.c readdecesc: UCHAR_MAX.
                        try lx.esc_check(r <= 255, "decimal escape too large");
                        lx.buf.shrinkRetainingCapacity(lx.buf.items.len - i);
                        _ = lx.buf.pop();
                        try lx.buf.append(lx.arena, @intCast(r));
                        continue;
                    },
                }
                lx.pos += 1;
                _ = lx.buf.pop();
                try lx.buf.append(lx.arena, v);
            },
            else => try lx.save_next(),
        }
    }
    try lx.save_next();
    const items = lx.buf.items;
    t.value = try lx.ast.add_bytes(lx.arena, items[1 .. items.len - 1]);
}

/// llex.c esccheck: on failure the current byte joins the buffer for the message.
fn esc_check(lx: *Lexer, ok: bool, msg: []const u8) Fail!void {
    if (ok) return;
    if (lx.cur() != EOZ) try lx.save_next();
    return lx.fail(.syntax, msg, try lx.quote(lx.buf.items));
}

fn get_hexa(lx: *Lexer) Fail!u8 {
    try lx.save_next();
    const c = lx.cur();
    try lx.esc_check(is_class(c, CC_XDIGIT), "hexadecimal digit expected");
    return hex_value(@intCast(c));
}

fn read_hex_esc(lx: *Lexer) Fail!u8 {
    const r = try lx.get_hexa();
    const r2 = try lx.get_hexa();
    lx.buf.shrinkRetainingCapacity(lx.buf.items.len - 2);
    return (r << 4) + r2;
}

/// The continuation bytes of a UTF-8 value up to 2^31 - 1 (31 bits): at most 5.
const UTF8_CONTINUATION_BYTES_MAX = 5;

/// llex.c readutf8esc and lobject.c luaO_utf8esc (values up to 2^31, up to 6 bytes).
fn utf8_esc(lx: *Lexer) Fail!void {
    var i: usize = 4;
    try lx.save_next(); // 'u'
    try lx.esc_check(lx.cur() == '{', "missing '{'");
    var r: u32 = try lx.get_hexa();
    // At most 8 more digits pass the size check: bounded by the source anyway.
    while (true) {
        try lx.save_next();
        const c = lx.cur();
        if (!is_class(c, CC_XDIGIT)) break;
        i += 1;
        try lx.esc_check(r <= (0x7FFFFFFF >> 4), "UTF-8 value too large");
        r = (r << 4) + hex_value(@intCast(c));
    }
    try lx.esc_check(lx.cur() == '}', "missing '}'");
    lx.pos += 1;
    lx.buf.shrinkRetainingCapacity(lx.buf.items.len - i);
    var tmp: [8]u8 = undefined;
    var n: usize = 1;
    if (r < 0x80) {
        tmp[7] = @intCast(r);
    } else {
        var mfb: u32 = 0x3f;
        for (0..UTF8_CONTINUATION_BYTES_MAX) |_| {
            tmp[8 - n] = @intCast(0x80 | (r & 0x3f));
            n += 1;
            r >>= 6;
            mfb >>= 1;
            if (r <= mfb) break;
        } else unreachable;
        tmp[8 - n] = @truncate((~mfb << 1) | r);
    }
    try lx.buf.appendSlice(lx.arena, tmp[8 - n ..]);
}

/// The text llex.c's txtToken shows for a token ('%s' stops at a zero byte).
pub fn token_near(lx: *Lexer, t: Token) Allocator.Error![]const u8 {
    switch (t.kind) {
        .name, .int, .float => return lx.quote(lx.src[t.start..t.end]),
        .string => {
            const s = lx.src[t.start..t.end];
            lx.buf.clearRetainingCapacity();
            if (s[0] == '[') {
                var sep: usize = 1;
                while (s[sep] == '=') sep += 1;
                var body = s[sep + 1 .. s.len - sep - 1];
                if (body.len > 0 and body[0] == '\r') {
                    body = body[1..];
                    if (body.len > 0 and body[0] == '\n') body = body[1..];
                } else if (body.len > 0 and body[0] == '\n') {
                    body = body[1..];
                    if (body.len > 0 and body[0] == '\r') body = body[1..];
                }
                try lx.buf.appendSlice(lx.arena, s[0 .. sep + 1]);
                try lx.long_decode(body);
                try lx.buf.appendSlice(lx.arena, s[s.len - sep - 1 ..]);
            } else {
                try lx.buf.append(lx.arena, s[0]);
                try lx.buf.appendSlice(lx.arena, lx.ast.str_text(@intCast(t.value)));
                try lx.buf.append(lx.arena, s[0]);
            }
            return lx.quote(lx.buf.items);
        },
        else => return lx.token_str(t.kind),
    }
}

/// llex.c luaX_token2str.
pub fn token_str(lx: *Lexer, k: Tk) Allocator.Error![]const u8 {
    const code = @backingInt(k);
    if (code < FIRST_RESERVED) {
        const c: u8 = @intCast(code);
        if (CHAR_CLASS[c] & CC_PRINT != 0) {
            return lx.arena.print("'{c}'", .{c});
        }
        return lx.arena.print("'<\\{d}>'", .{c});
    }
    const s = TOKEN_TEXT[code - FIRST_RESERVED];
    if (@backingInt(k) < @backingInt(Tk.eos)) {
        return lx.arena.print("'{s}'", .{s});
    }
    return s;
}

fn quote(lx: *Lexer, s: []const u8) Allocator.Error![]const u8 {
    const end = std.mem.findScalar(u8, s, 0) orelse s.len;
    return lx.arena.print("'{s}'", .{s[0..end]});
}

pub fn hex_value(c: u8) u8 {
    assert(CHAR_CLASS[c] & CC_XDIGIT != 0);
    if (c <= '9') return c - '0';
    return (c | 0x20) - 'a' + 10;
}

/// lobject.c l_str2int: a decimal that overflows is a float; a hexadecimal wraps around.
pub fn str2int(s: []const u8) ?i64 {
    var a: u64 = 0;
    var empty = true;
    var i: usize = 0;
    if (s.len >= 2 and s[0] == '0' and (s[1] == 'x' or s[1] == 'X')) {
        i = 2;
        while (i < s.len and CHAR_CLASS[s[i]] & CC_XDIGIT != 0) : (i += 1) {
            a = a *% 16 +% hex_value(s[i]);
            empty = false;
        }
    } else {
        const maxby10: u64 = std.math.maxInt(i64) / 10;
        const maxlastd: u64 = std.math.maxInt(i64) % 10;
        while (i < s.len and CHAR_CLASS[s[i]] & CC_DIGIT != 0) : (i += 1) {
            const d: u64 = s[i] - '0';
            if (a >= maxby10 and (a > maxby10 or d > maxlastd)) return null;
            a = a * 10 + d;
            empty = false;
        }
    }
    if (empty or i != s.len) return null;
    return @bitCast(a);
}

/// lobject.c l_str2d with C99 strtod: the whole text must be one decimal or hexadecimal float.
pub fn str2d(s: []const u8) ?f64 {
    if (std.mem.findAny(u8, s, "nN") != null) return null;
    if (s.len >= 2 and s[0] == '0' and (s[1] == 'x' or s[1] == 'X')) return hex_float(s);
    var i: usize = 0;
    var digits: usize = 0;
    while (i < s.len and CHAR_CLASS[s[i]] & CC_DIGIT != 0) : (i += 1) digits += 1;
    if (i < s.len and s[i] == '.') {
        i += 1;
        while (i < s.len and CHAR_CLASS[s[i]] & CC_DIGIT != 0) : (i += 1) digits += 1;
    }
    if (digits == 0) return null;
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        var j = i + 1;
        if (j < s.len and (s[j] == '+' or s[j] == '-')) j += 1;
        var nd: usize = 0;
        while (j < s.len and CHAR_CLASS[s[j]] & CC_DIGIT != 0) : (j += 1) nd += 1;
        if (nd > 0) i = j;
    }
    if (i != s.len) return null;
    // Overflow gives an infinity, as strtod.
    return std.fmt.parseFloat(f64, s) catch unreachable;
}

fn hex_float(s: []const u8) ?f64 {
    var i: usize = 2;
    var m: u64 = 0;
    var exp: i32 = 0;
    var digits: usize = 0;
    var sticky = false;
    while (i < s.len and CHAR_CLASS[s[i]] & CC_XDIGIT != 0) : (i += 1) {
        if (m < 1 << 59) {
            m = m * 16 + hex_value(s[i]);
        } else {
            exp += 4;
            if (s[i] != '0') sticky = true;
        }
        digits += 1;
    }
    if (i < s.len and s[i] == '.') {
        i += 1;
        while (i < s.len and CHAR_CLASS[s[i]] & CC_XDIGIT != 0) : (i += 1) {
            if (m < 1 << 59) {
                m = m * 16 + hex_value(s[i]);
                exp -= 4;
            } else if (s[i] != '0') {
                sticky = true;
            }
            digits += 1;
        }
    }
    if (digits == 0) return null;
    if (i < s.len and (s[i] == 'p' or s[i] == 'P')) {
        var j = i + 1;
        var neg = false;
        if (j < s.len and (s[j] == '+' or s[j] == '-')) {
            neg = s[j] == '-';
            j += 1;
        }
        var e: i32 = 0;
        var nd: usize = 0;
        while (j < s.len and CHAR_CLASS[s[j]] & CC_DIGIT != 0) : (j += 1) {
            // Exponent saturation, past any double.
            if (e < 100000) e = e * 10 + (s[j] - '0');
            nd += 1;
        }
        if (nd > 0) {
            exp += if (neg) -e else e;
            i = j;
        }
    }
    if (i != s.len) return null;
    if (sticky) m |= 1;
    return std.math.ldexp(@as(f64, @floatFromInt(m)), exp);
}

test "str2d accepts the forms strtod accepts" {
    try std.testing.expectEqual(@as(?f64, 0.5), str2d(".5"));
    try std.testing.expectEqual(@as(?f64, 1.0), str2d("1."));
    try std.testing.expectEqual(@as(?f64, 100.0), str2d("1.e2"));
    try std.testing.expectEqual(@as(?f64, 1.5), str2d("0x1.8"));
    try std.testing.expectEqual(@as(?f64, 4.0), str2d("0x1p2"));
    try std.testing.expectEqual(@as(?f64, null), str2d("1e"));
    try std.testing.expectEqual(@as(?f64, null), str2d("0x"));
    try std.testing.expect(std.math.isInf(str2d("1e400").?));
    try std.testing.expectEqual(@as(?i64, std.math.minInt(i64)), str2int("0x8000000000000000"));
    try std.testing.expectEqual(@as(?i64, null), str2int("9223372036854775808"));
}
