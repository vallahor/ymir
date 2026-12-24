//! The regex engine behind re.* (regex.zig): tokenizer, parser, optimizer, compiler,
//! prefilter (SIMD byte-set and multi-literal), OnePass/BitState fast engines, and Pike VM.
//! Syntax and core VM follow Odin's `core:text/regex` (zlib), extended with lookarounds,
//! named captures, inline/scoped flags, POSIX and Unicode `\p{}` classes, `multiline`,
//! and `no_capture`. The AST is struct-of-arrays with u32 indices; saves live in a flat pool.
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const case_tables = @import("case_tables.zig");
const unicode_tables = @import("unicode_tables.zig");
pub const prefilter = @import("prefilter.zig");
pub const bitstate = @import("bitstate.zig");
pub const onepass = @import("onepass.zig");
pub const CAPTURE_GROUPS_MAX = 33;
pub const PROGRAM_SIZE_MAX = std.math.maxInt(i16);
pub const CLASSES_MAX = std.math.maxInt(u8);
pub const LOOKAROUNDS_MAX = 64;
pub const LOOKAROUND_DEPTH_MAX = 8;
/// Default cell budget for lookaround sub-evaluations within one `run` call.
pub const LOOKAROUND_CELLS_MAX = 256 << 20;
/// The optimizer runs until a pass changes nothing; this bound only stops a pass loop that would
/// never end.
const OPTIMIZE_PASSES_MAX = 1 << 16;

const ENDIAN = builtin.cpu.arch.endian();
const CODE_POINT_ERROR: i32 = 0xFFFD;
const CODE_POINT_MAX: i32 = std.math.maxInt(i32);
const NONE: u32 = std.math.maxInt(u32);

pub const Flags = struct {
    case_insensitive: bool = false,
    ignore_whitespace: bool = false,
    /// Treat a hash outside parentheses as a comment. Grep uses literal hashes.
    hash_comments: bool = true,
    unicode: bool = true,
    /// When true (default), `.` matches every code point including `\n`; false makes `.` `[^\n]`.
    dotall: bool = true,
    /// When true, `^` and `$` match at line boundaries (`\n`); `\A`/`\z` always match text bounds.
    multiline: bool = false,
    /// When true, omit capture `save` opcodes and stop at the first match (`match_and_exit`).
    no_capture: bool = false,
};

pub const Error = error{ BadRegex, ProgramTooBig } || Allocator.Error;
const ParseError = error{ BadRegex, UnexpectedEof } || Allocator.Error;

/// Why a pattern does not compile: the parse rule it breaks, or a compile limit. The engine
/// gives no text; the caller words the reason.
pub const Reason = enum(u8) {
    /// A token is missing where the parser needs one (an unclosed group).
    expected_token,
    /// A count in {n}, {n,}, {,m} or {n,m} that is not a number, is 0, or has n > m.
    invalid_repetition,
    /// A token in a place no rule takes (a repetition with nothing before it).
    invalid_token,
    /// A NUL, a bad UTF-8 sequence or a BOM past the start.
    invalid_unicode,
    too_many_capture_groups,
    /// Backreference (\1..\9) is not supported by the linear-time Pike VM.
    backreference,
    /// The pattern ends inside a construct (an unclosed [ or {, or a trailing \).
    unexpected_eof,
    /// Optimize or compile: the program or its class table passes a limit.
    too_big,
};

/// The reason of a failed create, and the pattern byte where the parser stopped.
pub const Diagnostic = struct { reason: Reason = .invalid_token, at: u32 = 0 };

pub const Range = struct { lower: i32, upper: i32 };

// ---------------------------------------------------------------- code points and case

pub const Decoded = struct { r: i32, size: u32 };

/// Decodes one code point: (CODE_POINT_ERROR, 0) on empty input, (CODE_POINT_ERROR, 1) on a bad
/// sequence.
fn decode(s: []const u8) Decoded {
    if (s.len == 0) return .{ .r = CODE_POINT_ERROR, .size = 0 };
    if (s[0] < 0x80) return .{ .r = s[0], .size = 1 };
    const n = std.unicode.utf8ByteSequenceLength(s[0]) catch
        return .{ .r = CODE_POINT_ERROR, .size = 1 };
    if (n > s.len) return .{ .r = CODE_POINT_ERROR, .size = 1 };
    const c = std.unicode.utf8Decode(s[0..n]) catch return .{ .r = CODE_POINT_ERROR, .size = 1 };
    return .{ .r = @intCast(c), .size = n };
}

fn table_search(c: i32, table: []const i32, length: usize, stride: usize) ?usize {
    var n = length;
    var t: usize = 0;
    while (n > 1) {
        const m = n / 2;
        const p = t + m * stride;
        if (c >= table[p]) {
            t = p;
            n = n - m;
        } else n = m;
    }
    if (n != 0 and c >= table[t]) return t;
    return null;
}

fn case_map(c: i32, ranges: []const i32, singlets: []const i32) i32 {
    if (table_search(c, ranges, ranges.len / 3, 3)) |p| {
        if (ranges[p] <= c and c <= ranges[p + 1]) return c + ranges[p + 2];
    }
    if (table_search(c, singlets, singlets.len / 2, 2)) |p| {
        if (c == singlets[p]) return c + singlets[p + 1];
    }
    return c;
}

pub fn to_lower(c: i32) i32 {
    return case_map(c, &case_tables.TO_LOWER_RANGES, &case_tables.TO_LOWER_SINGLETS);
}

pub fn to_upper(c: i32) i32 {
    return case_map(c, &case_tables.TO_UPPER_RANGES, &case_tables.TO_UPPER_SINGLETS);
}
/// Unicode simple CaseFolding (C+S) multi-way orbits (3+ equivalent code points)
/// beyond simple 2-way `to_lower`/`to_upper` pairs.
const CASE_FOLD_ORBITS = [_][3]i32{
    .{ 'k', 'K', 0x212A }, // Kelvin sign
    .{ 's', 'S', 0x017F }, // Latin small letter long s
    .{ 0x00E5, 0x00C5, 0x212B }, // Angstrom sign
    .{ 0x01C4, 0x01C5, 0x01C6 }, // DZ / Dz / dz
    .{ 0x01C7, 0x01C8, 0x01C9 }, // LJ / Lj / lj
    .{ 0x01CA, 0x01CB, 0x01CC }, // NJ / Nj / nj
    .{ 0x01F1, 0x01F2, 0x01F3 }, // DZ / Dz / dz
    .{ 0x03B2, 0x0392, 0x03D0 }, // Greek beta
    .{ 0x03B5, 0x0395, 0x03F5 }, // Greek epsilon
    .{ 0x03B8, 0x0398, 0x03D1 }, // Greek theta
    .{ 0x03B9, 0x0399, 0x1FBE }, // Greek iota / prosgegrammeni
    .{ 0x03BA, 0x039A, 0x03F0 }, // Greek kappa
    .{ 0x03BC, 0x039C, 0x00B5 }, // Greek mu / micro sign
    .{ 0x03C0, 0x03A0, 0x03D6 }, // Greek pi
    .{ 0x03C1, 0x03A1, 0x03F1 }, // Greek rho
    .{ 0x03C3, 0x03A3, 0x03C2 }, // Greek sigma / final sigma
    .{ 0x03C6, 0x03A6, 0x03D5 }, // Greek phi
    .{ 0x03C9, 0x03A9, 0x2126 }, // Greek omega / Ohm sign
    .{ 0x1E60, 0x1E61, 0x1E9B }, // Latin S with dot above / long s with dot
};

fn case_fold_orbit(c: i32) ?[3]i32 {
    for (CASE_FOLD_ORBITS) |orbit| {
        if (c == orbit[0] or c == orbit[1] or c == orbit[2]) return orbit;
    }
    return null;
}

fn append_case_fold_equivalents(a: Allocator, out: *std.ArrayList(i32), r: i32) !void {
    if (case_fold_orbit(r)) |orbit| {
        for (orbit) |cp| {
            if (cp != r) try out.append(a, cp);
        }
        return;
    }
    const lower = to_lower(r);
    const upper = to_upper(r);
    if (lower != r) try out.append(a, lower);
    if (upper != r and upper != lower) try out.append(a, upper);
}

// ---------------------------------------------------------------- tokenizer

const TokenKind = enum(u8) {
    invalid,
    eof,
    code_point,
    code_point_escaped,
    wildcard,
    alternate,
    concatenate,
    repeat_zero,
    repeat_zero_lazy,
    repeat_one,
    repeat_one_lazy,
    repeat_n,
    optional,
    optional_lazy,
    code_point_class,
    open_paren,
    open_paren_non_capture,
    open_paren_named,
    open_paren_flags,
    open_paren_lookahead,
    open_paren_neg_lookahead,
    open_paren_lookbehind,
    open_paren_neg_lookbehind,
    close_paren,
    inline_flags,
    unterminated,
    anchor_start,
    anchor_end,
    anchor_line_start,
    anchor_line_end,
    repeat_n_lazy,
    word_boundary,
    non_word_boundary,
    backref,
    unicode_prop,
    unicode_prop_negated,
};

const Token = struct { kind: TokenKind, text: []const u8 = "", cp: i32 = 0, pos: usize = 0 };

const Tokenizer = struct {
    ignore_whitespace: bool,
    hash_comments: bool = true,
    /// The pattern: an input slice that lives for the compile (skill rule 4).
    src: []const u8,
    ch: i32 = -1,
    offset: usize = 0,
    read_offset: usize = 0,
    last_kind: TokenKind = .invalid,
    held: ?Token = null,
    /// The code point after a token is read when the next token starts: a bad code point there
    /// makes the next token invalid, not the one before it.
    advance_pending: bool = false,
    paren_depth: i32 = 0,
    comment_paren_base: i32 = 0,
};

/// A NUL, a bad UTF-8 sequence or a BOM past the start: the scan gives an invalid token.
const ScanError = error{BadCodePoint};

fn advance_code_point(t: *Tokenizer) ScanError!void {
    if (t.read_offset < t.src.len) {
        t.offset = t.read_offset;
        var r: i32 = t.src[t.read_offset];
        var w: u32 = 1;
        var bad = false;
        if (r == 0) {
            bad = true;
        } else if (r >= 0x80) {
            const d = decode(t.src[t.read_offset..]);
            r = d.r;
            w = d.size;
            if (r == CODE_POINT_ERROR and w == 1) {
                bad = true;
            } else if (r == 0xFEFF and t.offset > 0) bad = true;
        }
        t.read_offset += w;
        t.ch = r;
        if (bad) return error.BadCodePoint;
    } else {
        t.offset = t.src.len;
        t.ch = -1;
    }
}

fn peek_byte(t: *const Tokenizer, offset: usize) u8 {
    if (t.read_offset + offset < t.src.len) return t.src[t.read_offset + offset];
    return 0;
}

fn scan_class(t: *Tokenizer) ScanError!?[]const u8 {
    const start = t.read_offset;
    // bounded: each pass reads a code point or returns
    while (true) {
        try advance_code_point(t);
        if (t.ch == -1) return null;
        if (t.ch == '\\') {
            try advance_code_point(t);
            continue;
        }
        if (t.ch == '[' and peek_byte(t, 0) == ':') {
            // Skip POSIX class `[:name:]` so its inner `]` does not close the outer `[...]`.
            try advance_code_point(t);
            while (true) {
                try advance_code_point(t);
                if (t.ch == -1) return null;
                if (t.ch == ':' and peek_byte(t, 0) == ']') {
                    try advance_code_point(t);
                    break;
                }
                if (t.ch == ']') return t.src[start..t.offset];
            }
            continue;
        }
        if (t.ch == ']') {
            const is_leading = t.offset == start or
                (t.offset == start + 1 and t.src[start] == '^');
            if (!is_leading) return t.src[start..t.offset];
        }
    }
}

/// A bad code point returns its error; this loop stops on it.
fn scan_repeat(t: *Tokenizer) ScanError!?[]const u8 {
    const start = t.read_offset;
    // bounded: each pass reads a code point or returns
    while (true) {
        try advance_code_point(t);
        if (t.ch == -1) return null;
        if (t.ch == '}') return t.src[start..t.offset];
    }
}

fn scan_lazy(t: *Tokenizer) ScanError!bool {
    if (peek_byte(t, 0) == '?') {
        try advance_code_point(t);
        return true;
    }
    return false;
}

fn scan_comment(t: *Tokenizer) ScanError!void {
    // bounded: each pass reads a code point or returns
    while (true) {
        try advance_code_point(t); // a bad code point ends the reads
        switch (t.ch) {
            -1 => return,
            '\n' => {
                try advance_code_point(t);
                return;
            },
            '\r' => {
                try advance_code_point(t);
                if (t.ch == '\n') try advance_code_point(t);
                return;
            },
            else => {},
        }
    }
}

fn is_ident_start(c: u8) bool {
    return (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or c == '_';
}

fn is_ident_continue(c: u8) bool {
    return is_ident_start(c) or (c >= '0' and c <= '9');
}

fn parse_hex_escape_at(src: []const u8, start: usize, kind: u8) ?struct { cp: i32, next: usize } {
    assert(kind == 'x' or kind == 'u');
    if (start >= src.len) return null;
    var s = start;
    var end: usize = 0;
    var next: usize = 0;
    if (src[s] == '{') {
        s += 1;
        const close = std.mem.findScalarPos(u8, src, s, '}') orelse return null;
        if (close == s or close - s > 6) return null;
        end = close;
        next = close + 1;
    } else {
        const width: usize = if (kind == 'x') 2 else 4;
        if (s + width > src.len) return null;
        end = s + width;
        next = end;
    }
    var val: u32 = 0;
    for (src[s..end]) |ch| {
        const d = std.fmt.charToDigit(ch, 16) catch return null;
        val = val * 16 + d;
        if (val > 0x10FFFF) return null;
    }
    if (val >= 0xD800 and val <= 0xDFFF) return null;
    return .{ .cp = @intCast(val), .next = next };
}

fn scan_named_group(t: *Tokenizer, prefix_len: usize, lit: *[]const u8) ScanError!TokenKind {
    var k: usize = 0;
    while (k < prefix_len) : (k += 1) try advance_code_point(t);
    const name_start = t.read_offset;
    if (name_start >= t.src.len or !is_ident_start(t.src[name_start])) return .invalid;
    var end = name_start + 1;
    while (end < t.src.len and is_ident_continue(t.src[end])) end += 1;
    if (end >= t.src.len or t.src[end] != '>') return .invalid;
    lit.* = t.src[name_start..end];
    t.offset = end;
    t.read_offset = end + 1;
    t.ch = '>';
    return .open_paren_named;
}

fn scan_open_paren(t: *Tokenizer, lit: *[]const u8) ScanError!TokenKind {
    if (peek_byte(t, 0) != '?') return .open_paren;
    switch (peek_byte(t, 1)) {
        ':' => {
            try advance_code_point(t);
            try advance_code_point(t);
            return .open_paren_non_capture;
        },
        '=' => {
            try advance_code_point(t);
            try advance_code_point(t);
            return .open_paren_lookahead;
        },
        '!' => {
            try advance_code_point(t);
            try advance_code_point(t);
            return .open_paren_neg_lookahead;
        },
        '<' => switch (peek_byte(t, 2)) {
            '=' => {
                try advance_code_point(t);
                try advance_code_point(t);
                try advance_code_point(t);
                return .open_paren_lookbehind;
            },
            '!' => {
                try advance_code_point(t);
                try advance_code_point(t);
                try advance_code_point(t);
                return .open_paren_neg_lookbehind;
            },
            else => return scan_named_group(t, 2, lit),
        },
        'P' => if (peek_byte(t, 2) == '<') return scan_named_group(t, 3, lit) else return .open_paren,
        'i', 'm', 's', 'x', '-' => {
            // Inline flag modifier `(?i)` or scoped inline flag group `(?i:...)`.
            const flags_start = t.read_offset + 1;
            var p = flags_start;
            var saw_flag = false;
            var saw_dash = false;
            while (p < t.src.len) : (p += 1) {
                switch (t.src[p]) {
                    'i', 'm', 's', 'x' => saw_flag = true,
                    '-' => {
                        if (saw_dash) return .open_paren;
                        saw_dash = true;
                    },
                    ':', ')' => |delim| {
                        if (!saw_flag) return .open_paren;
                        lit.* = t.src[flags_start..p];
                        t.offset = p;
                        t.read_offset = p + 1;
                        t.ch = delim;
                        return if (delim == ':') .open_paren_flags else .inline_flags;
                    },
                    else => return .open_paren,
                }
            }
            return .open_paren;
        },
        else => return .open_paren,
    }
}

fn scan(t: *Tokenizer) Token {
    const token = scan_token(t) catch |err| switch (err) {
        error.BadCodePoint => Token{ .kind = .invalid, .pos = t.offset },
    };
    t.last_kind = token.kind;
    return token;
}

fn scan_token(t: *Tokenizer) ScanError!Token {
    if (t.advance_pending) {
        t.advance_pending = false;
        try advance_code_point(t);
    }
    var pos = t.offset;
    if (t.held) |h| {
        t.held = null;
        return h;
    }
    var kind: TokenKind = .invalid;
    var lit: []const u8 = "";
    var cp_val: i32 = 0;
    // bounded: each pass skips a space or a comment
    while (true) {
        switch (t.ch) {
            -1 => return .{ .kind = .eof, .pos = pos },
            '\\' => {
                try advance_code_point(t);
                if (t.ch == -1) return .{ .kind = .unterminated, .pos = pos };
                pos = t.offset;
                switch (t.ch) {
                    'A' => kind = .anchor_start,
                    'z', 'Z' => kind = .anchor_end,
                    'b' => kind = .word_boundary,
                    'B' => kind = .non_word_boundary,
                    'a' => {
                        kind = .code_point;
                        lit = "\x07";
                    },
                    'f' => {
                        kind = .code_point;
                        lit = "\x0c";
                    },
                    'n' => {
                        kind = .code_point;
                        lit = "\n";
                    },
                    'r' => {
                        kind = .code_point;
                        lit = "\r";
                    },
                    't' => {
                        kind = .code_point;
                        lit = "\t";
                    },
                    'v' => {
                        kind = .code_point;
                        lit = "\x0b";
                    },
                    'x', 'u' => {
                        const hex = parse_hex_escape_at(
                            t.src,
                            t.read_offset,
                            @intCast(t.ch),
                        ) orelse return .{ .kind = .invalid, .pos = pos };
                        kind = .code_point_escaped;
                        cp_val = hex.cp;
                        t.offset = hex.next - 1;
                        t.read_offset = hex.next;
                    },
                    '1'...'9' => kind = .backref,
                    'd' => {
                        kind = .code_point_class;
                        lit = "0-9";
                    },
                    's' => {
                        kind = .code_point_class;
                        lit = "\t\n\x0c\r ";
                    },
                    'w' => {
                        kind = .code_point_class;
                        lit = "0-9A-Z_a-z";
                    },
                    'D' => {
                        kind = .code_point_class;
                        lit = "^0-9";
                    },
                    'S' => {
                        kind = .code_point_class;
                        lit = "^\t\n\x0c\r ";
                    },
                    'W' => {
                        kind = .code_point_class;
                        lit = "^0-9A-Z_a-z";
                    },
                    'p', 'P' => {
                        const neg = t.ch == 'P';
                        if (t.read_offset < t.src.len and t.src[t.read_offset] == '{') {
                            if (std.mem.findScalarPos(u8, t.src, t.read_offset + 1, '}')) |close| {
                                if (close > t.read_offset + 1) {
                                    lit = t.src[t.read_offset + 1 .. close];
                                    t.offset = close;
                                    t.read_offset = close + 1;
                                    kind = if (neg) .unicode_prop_negated else .unicode_prop;
                                } else {
                                    kind = .invalid;
                                }
                            } else {
                                kind = .unterminated;
                            }
                        } else if (t.read_offset < t.src.len and std.ascii.isAlphabetic(t.src[t.read_offset])) {
                            lit = t.src[t.read_offset .. t.read_offset + 1];
                            t.offset = t.read_offset;
                            t.read_offset = t.offset + 1;
                            kind = if (neg) .unicode_prop_negated else .unicode_prop;
                        } else {
                            kind = .invalid;
                        }
                    },
                    else => {
                        kind = .code_point;
                        lit = t.src[t.offset..t.read_offset];
                    },
                }
            },
            '.' => kind = .wildcard,
            '|' => kind = .alternate,
            '*' => kind = if (try scan_lazy(t)) .repeat_zero_lazy else .repeat_zero,
            '+' => kind = if (try scan_lazy(t)) .repeat_one_lazy else .repeat_one,
            '?' => kind = if (try scan_lazy(t)) .optional_lazy else .optional,
            '[' => if (try scan_class(t)) |text| {
                kind = .code_point_class;
                lit = text;
            } else {
                kind = .unterminated;
            },
            '{' => if (try scan_repeat(t)) |text| {
                kind = if (try scan_lazy(t)) .repeat_n_lazy else .repeat_n;
                lit = text;
            } else {
                kind = .unterminated;
            },
            '(' => {
                kind = try scan_open_paren(t, &lit);
                if (kind == .invalid) return .{ .kind = .invalid, .pos = pos };
                if (kind != .inline_flags) t.paren_depth += 1;
            },
            ')' => {
                kind = .close_paren;
                t.paren_depth -= 1;
            },
            '^' => kind = .anchor_line_start,
            '$' => kind = .anchor_line_end,
            else => {
                if (t.ignore_whitespace) {
                    switch (t.ch) {
                        ' ', '\r', '\n', '\t', 0x0c => {
                            try advance_code_point(t);
                            continue;
                        },
                        else => {},
                    }
                }
                if (t.hash_comments and t.ch == '#' and t.paren_depth >= t.comment_paren_base) {
                    try scan_comment(t);
                    continue;
                }
                kind = .code_point;
                lit = t.src[t.offset..t.read_offset];
            },
        }
        break;
    }
    t.advance_pending = true;
    // where Concatenate tokens go
    switch (kind) {
        .unterminated,
        .close_paren,
        .alternate,
        .optional,
        .optional_lazy,
        .repeat_zero,
        .repeat_zero_lazy,
        .repeat_one,
        .repeat_one_lazy,
        .repeat_n,
        .repeat_n_lazy,
        => {},
        else => switch (t.last_kind) {
            .invalid,
            .open_paren,
            .open_paren_non_capture,
            .open_paren_named,
            .open_paren_flags,
            .inline_flags,
            .open_paren_lookahead,
            .open_paren_neg_lookahead,
            .open_paren_lookbehind,
            .open_paren_neg_lookbehind,
            .alternate,
            => {},
            else => {
                t.held = .{ .kind = kind, .text = lit, .cp = cp_val, .pos = pos };
                return .{ .kind = .concatenate, .pos = pos };
            },
        },
    }
    return .{ .kind = kind, .text = lit, .cp = cp_val, .pos = pos };
}

// ---------------------------------------------------------------- AST

const Tag = enum(u8) {
    code_point,
    class,
    wildcard,
    concat,
    alternation,
    repeat_zero,
    repeat_zero_lazy,
    repeat_one,
    repeat_one_lazy,
    repeat_n,
    optional,
    optional_lazy,
    group,
    anchor,
    word_boundary,
    match_all,
    lookaround,
};

pub const LookaroundKind = enum(u8) {
    pos_ahead,
    neg_ahead,
    pos_behind,
    neg_behind,
};
/// One AST node. code_point: a = the code point. class: flag = negating, (a, b) = code points
/// span, (c, d) = ranges span. concat: (a, b) = its nodes in extra. alternation: a, b = left,
/// right. repeats, optionals: a = inner. repeat_n: a = inner, lower, upper. group: a = inner, b =
/// capture id, flag = capture. anchor: flag = start. word_boundary: flag = non-word. NONE: a nil
/// node.
const Node = struct {
    tag: Tag,
    flag: bool = false,
    a: u32 = NONE,
    b: u32 = NONE,
    c: u32 = 0,
    d: u32 = 0,
    lower: i64 = 0,
    upper: i64 = 0,
    /// The last optimizer pass left this subtree unchanged; cleared when another node's rule
    /// edits it (class_store, concat_append, common_suffix, common_prefix).
    clean: bool = false,
};

/// The parse, optimize and compile state of one pattern: everything in one arena.
const Builder = struct {
    arena: Allocator,
    flags: Flags,
    nodes: std.MultiArrayList(Node) = .empty,
    extra: std.ArrayList(u32) = .empty,
    code_points: std.ArrayList(i32) = .empty,
    ranges: std.ArrayList(Range) = .empty,
    t: Tokenizer,
    cur: Token = .{ .kind = .invalid },
    groups: u32 = 0,
    group_names: [CAPTURE_GROUPS_MAX]?[]const u8 = @splat(null),
    /// The reason of the last parse error.
    diagnostic: Diagnostic = .{},
    /// The class being built or optimized (class_node, optimize_class, optimize_alternation).
    edit: ClassEdit = .{},
    /// compile: the class index of each class node (map_all_classes), the program's code
    /// (emit) and a repeat's inside while it is copied (emit_repeat).
    class_index: []u8 = &.{},
    code: Code = .empty,
    repeat_inside: Code = .empty,
    lookarounds: std.ArrayList(Lookaround) = .empty,
    lookaround_depth: u8 = 0,
    lookaround_max_depth: u8 = 0,
    lookaround_save_top: usize = 1,
};
fn add(b: *Builder, n: Node) Allocator.Error!u32 {
    const i: u32 = @intCast(b.nodes.len);
    try b.nodes.append(b.arena, n);
    return i;
}

fn tag_of(b: *const Builder, n: u32) ?Tag {
    if (n == NONE) return null;
    return b.nodes.items(.tag)[n];
}

fn list(b: *const Builder, n: u32) []u32 {
    const s = b.nodes.slice();
    return b.extra.items[s.items(.a)[n]..][0..s.items(.b)[n]];
}

fn new_concat(b: *Builder, items: []const u32) Allocator.Error!u32 {
    const start: u32 = @intCast(b.extra.items.len);
    try b.extra.appendSlice(b.arena, items);
    return add(b, .{ .tag = .concat, .a = start, .b = @intCast(items.len) });
}

/// Appends to a concat's list, moving the list to the end of extra first when it is not there.
fn concat_append(b: *Builder, n: u32, item: u32) Allocator.Error!void {
    const s = b.nodes.slice();
    const start = s.items(.a)[n];
    const len = s.items(.b)[n];
    if (start + len != b.extra.items.len) {
        const at: u32 = @intCast(b.extra.items.len);
        try b.extra.ensureUnusedCapacity(b.arena, len + 1);
        b.extra.appendSliceAssumeCapacity(b.extra.items[start..][0..len]);
        s.items(.a)[n] = at;
    }
    try b.extra.append(b.arena, item);
    s.items(.b)[n] = len + 1;
    s.items(.clean)[n] = false;
}

/// A class's code points and ranges as lists to edit (copies).
const ClassEdit = struct {
    code_points: std.ArrayList(i32) = .empty,
    ranges: std.ArrayList(Range) = .empty,

    fn clear(e: *ClassEdit) void {
        e.code_points.clearRetainingCapacity();
        e.ranges.clearRetainingCapacity();
    }
};

/// Copies class n into b.edit.
fn class_load(b: *Builder, n: u32) Allocator.Error!void {
    const x = b.nodes.get(n);
    assert(x.tag == .class);
    b.edit.clear();
    try b.edit.code_points.appendSlice(b.arena, b.code_points.items[x.a..][0..x.b]);
    try b.edit.ranges.appendSlice(b.arena, b.ranges.items[x.c..][0..x.d]);
}

/// Sets class n to e: in its own spans when e fits there (a class's spans are its own), else
/// at the end of code points and ranges.
fn class_store(b: *Builder, n: u32, e: *const ClassEdit) Allocator.Error!void {
    const s = b.nodes.slice();
    if (e.code_points.items.len <= s.items(.b)[n]) {
        @memcpy(
            b.code_points.items[s.items(.a)[n]..][0..e.code_points.items.len],
            e.code_points.items,
        );
    } else {
        s.items(.a)[n] = @intCast(b.code_points.items.len);
        try b.code_points.appendSlice(b.arena, e.code_points.items);
    }
    s.items(.b)[n] = @intCast(e.code_points.items.len);
    if (e.ranges.items.len <= s.items(.d)[n]) {
        @memcpy(b.ranges.items[s.items(.c)[n]..][0..e.ranges.items.len], e.ranges.items);
    } else {
        s.items(.c)[n] = @intCast(b.ranges.items.len);
        try b.ranges.appendSlice(b.arena, e.ranges.items);
    }
    s.items(.d)[n] = @intCast(e.ranges.items.len);
    s.items(.clean)[n] = false;
}

/// A new class node of b.edit.
fn new_class(b: *Builder, negating: bool) Allocator.Error!u32 {
    const n = try add(b, .{ .tag = .class, .flag = negating, .a = 0, .b = 0 });
    try class_store(b, n, &b.edit);
    return n;
}

// ---------------------------------------------------------------- parser

fn binding_power(kind: TokenKind) u8 {
    return switch (kind) {
        .alternate => 1,
        .concatenate => 2,
        .repeat_zero, .repeat_one, .repeat_zero_lazy, .repeat_one_lazy, .repeat_n, .repeat_n_lazy => 3,
        .optional, .optional_lazy => 4,
        .open_paren,
        .open_paren_non_capture,
        .open_paren_named,
        .open_paren_flags,
        .open_paren_lookahead,
        .open_paren_neg_lookahead,
        .open_paren_lookbehind,
        .open_paren_neg_lookbehind,
        => 9,
        else => 0,
    };
}

/// Records why the parse stops at byte at of the pattern; returns the error to raise.
fn refuse(b: *Builder, reason: Reason, at: usize) error{ BadRegex, UnexpectedEof } {
    b.diagnostic = .{ .reason = reason, .at = @intCast(@min(at, std.math.maxInt(u32))) };
    return if (reason == .unexpected_eof) error.UnexpectedEof else error.BadRegex;
}

fn advance(b: *Builder) ParseError!void {
    b.cur = scan(&b.t);
    if (b.cur.kind == .invalid) return refuse(b, .invalid_unicode, b.cur.pos);
}

fn expect(b: *Builder, kind: TokenKind) ParseError!void {
    if (b.cur.kind != kind) return refuse(b, .expected_token, b.t.offset);
    try advance(b);
}

/// The right side of an alternation: Unexpected_EOF there is an empty side.
fn alternate_side(b: *Builder) ParseError!u32 {
    if (b.cur.kind == .eof or b.cur.kind == .close_paren) return NONE;
    return parse_expression(b, binding_power(.alternate));
}

fn append_posix_positive(e: *ClassEdit, a: Allocator, kind: PosixKind) Allocator.Error!void {
    switch (kind) {
        .digit => try e.ranges.append(a, .{ .lower = '0', .upper = '9' }),
        .lower => try e.ranges.append(a, .{ .lower = 'a', .upper = 'z' }),
        .upper => try e.ranges.append(a, .{ .lower = 'A', .upper = 'Z' }),
        .alpha => try e.ranges.appendSlice(
            a,
            &.{ .{ .lower = 'A', .upper = 'Z' }, .{ .lower = 'a', .upper = 'z' } },
        ),
        .alnum => try e.ranges.appendSlice(a, &.{
            .{ .lower = '0', .upper = '9' },
            .{ .lower = 'A', .upper = 'Z' },
            .{ .lower = 'a', .upper = 'z' },
        }),
        .xdigit => try e.ranges.appendSlice(a, &.{
            .{ .lower = '0', .upper = '9' },
            .{ .lower = 'A', .upper = 'F' },
            .{ .lower = 'a', .upper = 'f' },
        }),
        .word => {
            try e.ranges.appendSlice(a, &.{
                .{ .lower = '0', .upper = '9' },
                .{ .lower = 'A', .upper = 'Z' },
                .{ .lower = 'a', .upper = 'z' },
            });
            try e.code_points.append(a, '_');
        },
        .space => try e.code_points.appendSlice(a, &.{ '\t', '\n', 0x0b, 0x0c, '\r', ' ' }),
        .blank => try e.code_points.appendSlice(a, &.{ '\t', ' ' }),
        .ascii => try e.ranges.append(a, .{ .lower = 0, .upper = 0x7f }),
        .cntrl => {
            try e.ranges.append(a, .{ .lower = 0, .upper = 0x1f });
            try e.code_points.append(a, 0x7f);
        },
        .graph => try e.ranges.append(a, .{ .lower = 0x21, .upper = 0x7e }),
        .print => try e.ranges.append(a, .{ .lower = 0x20, .upper = 0x7e }),
        .punct => try e.ranges.appendSlice(a, &.{
            .{ .lower = '!', .upper = '/' },
            .{ .lower = ':', .upper = '@' },
            .{ .lower = '[', .upper = '`' },
            .{ .lower = '{', .upper = '~' },
        }),
    }
}

const PosixKind = enum {
    alnum,
    alpha,
    ascii,
    blank,
    cntrl,
    digit,
    graph,
    lower,
    print,
    punct,
    space,
    upper,
    word,
    xdigit,
};

fn append_posix_class(e: *ClassEdit, a: Allocator, name: []const u8) Allocator.Error!bool {
    const negated = name.len > 0 and name[0] == '^';
    const base_name = if (negated) name[1..] else name;
    const kind = std.meta.stringToEnum(PosixKind, base_name) orelse return false;
    if (!negated) {
        try append_posix_positive(e, a, kind);
        return true;
    }
    var tmp: ClassEdit = .{};
    try append_posix_positive(&tmp, a, kind);
    for (tmp.code_points.items) |cp| {
        try tmp.ranges.append(a, .{ .lower = cp, .upper = cp });
    }
    sort_ranges(tmp.ranges.items);
    var cur: i32 = 0;
    for (tmp.ranges.items) |r| {
        if (r.lower > cur) {
            try e.ranges.append(a, .{ .lower = cur, .upper = r.lower - 1 });
        }
        if (r.upper >= cur) cur = r.upper + 1;
    }
    if (cur <= CODE_POINT_MAX) {
        try e.ranges.append(a, .{ .lower = cur, .upper = CODE_POINT_MAX });
    }
    return true;
}

fn read_class_atom(text: []const u8, i: *usize) error{BadEscape}!?i32 {
    if (i.* >= text.len) return null;
    const d = decode(text[i.*..]);
    assert(d.size > 0);
    i.* += d.size;
    if (d.r != '\\') return d.r;
    const next = decode(text[i.*..]);
    assert(next.size > 0);
    i.* += next.size;
    return switch (next.r) {
        'a' => 0x07,
        'f' => 0x0c,
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        'v' => 0x0b,
        'd', 'D', 's', 'S', 'w', 'W', 'p', 'P' => error.BadEscape,
        'x', 'u' => blk: {
            const hex = parse_hex_escape_at(text, i.*, @intCast(next.r)) orelse
                return error.BadEscape;
            i.* = hex.next;
            break :blk hex.cp;
        },
        else => next.r,
    };
}

fn class_node(b: *Builder, text: []const u8) ParseError!u32 {
    const e = &b.edit;
    e.clear();
    var negating = false;
    var can_start_range = false;
    const a = b.arena;
    var i: usize = 0;
    while (i < text.len) {
        const d = decode(text[i..]);
        assert(d.size > 0);
        if (i == 0 and d.r == '^') {
            negating = true;
            i += d.size;
            continue;
        }
        if (d.r == '[' and i + 2 < text.len and text[i + 1] == ':') {
            if (std.mem.find(u8, text[i + 2 ..], ":]")) |rel| {
                const name = text[i + 2 .. i + 2 + rel];
                if (!try append_posix_class(e, a, name)) {
                    return refuse(b, .invalid_token, i);
                }
                i += 2 + rel + 2;
                can_start_range = false;
                continue;
            }
        }
        i += d.size;
        if (d.r == '\\') {
            const next = decode(text[i..]);
            assert(next.size > 0); // the tokenizer passes whole escapes
            i += next.size;
            switch (next.r) {
                'a' => {
                    try e.code_points.append(a, 0x07);
                    can_start_range = true;
                },
                'f' => {
                    try e.code_points.append(a, 0x0c);
                    can_start_range = true;
                },
                'n' => {
                    try e.code_points.append(a, '\n');
                    can_start_range = true;
                },
                'r' => {
                    try e.code_points.append(a, '\r');
                    can_start_range = true;
                },
                't' => {
                    try e.code_points.append(a, '\t');
                    can_start_range = true;
                },
                'v' => {
                    try e.code_points.append(a, 0x0b);
                    can_start_range = true;
                },
                'x', 'u' => {
                    const hex = parse_hex_escape_at(text, i, @intCast(next.r)) orelse
                        return refuse(b, .invalid_token, i);
                    i = hex.next;
                    try e.code_points.append(a, hex.cp);
                    can_start_range = true;
                },
                'd' => {
                    try e.ranges.append(a, .{ .lower = '0', .upper = '9' });
                    can_start_range = false;
                },
                's' => {
                    try e.code_points.appendSlice(a, &.{ '\t', '\n', 0x0c, '\r', ' ' });
                    can_start_range = false;
                },
                'w' => {
                    try e.ranges.appendSlice(
                        a,
                        &.{ .{ .lower = '0', .upper = '9' }, .{ .lower = 'A', .upper = 'Z' } },
                    );
                    try e.code_points.append(a, '_');
                    try e.ranges.append(a, .{ .lower = 'a', .upper = 'z' });
                    can_start_range = false;
                },
                'D' => {
                    try e.ranges.appendSlice(
                        a,
                        &.{
                            .{ .lower = 0, .upper = '0' - 1 },
                            .{ .lower = '9' + 1, .upper = CODE_POINT_MAX },
                        },
                    );
                    can_start_range = false;
                },
                'S' => {
                    try e.ranges.append(a, .{ .lower = 0, .upper = '\t' - 1 });
                    try e.code_points.append(a, 0x0b);
                    try e.ranges.appendSlice(
                        a,
                        &.{
                            .{ .lower = '\r' + 1, .upper = ' ' - 1 },
                            .{ .lower = ' ' + 1, .upper = CODE_POINT_MAX },
                        },
                    );
                    can_start_range = false;
                },
                'W' => {
                    try e.ranges.appendSlice(a, &.{
                        .{ .lower = 0, .upper = '0' - 1 },
                        .{ .lower = '9' + 1, .upper = 'A' - 1 },
                        .{ .lower = 'Z' + 1, .upper = '_' - 1 },
                        .{ .lower = '_' + 1, .upper = 'a' - 1 },
                        .{ .lower = 'z' + 1, .upper = CODE_POINT_MAX },
                    });
                    can_start_range = false;
                },
                'p', 'P' => {
                    const neg = next.r == 'P';
                    const name = parse_unicode_prop_in_class(text, &i) orelse
                        return refuse(b, .invalid_token, i);
                    const tbl = unicode_tables.lookup(name) orelse
                        return refuse(b, .invalid_token, i);
                    try append_unicode_prop_ranges(e, a, tbl, neg);
                    can_start_range = false;
                },
                else => {
                    try e.code_points.append(a, next.r);
                    can_start_range = true;
                },
            }
            continue;
        }
        if (d.r == '-' and can_start_range and i < text.len) {
            if (text[i] == '[' and i + 2 < text.len and text[i + 1] == ':' and
                std.mem.find(u8, text[i + 2 ..], ":]") != null)
            {
                return refuse(b, .invalid_token, i);
            }
            const upper = read_class_atom(text, &i) catch return refuse(b, .invalid_token, i);
            if (upper) |hi| {
                const last = e.code_points.pop().?;
                if (last > hi) return refuse(b, .invalid_token, i);
                try e.ranges.append(a, .{ .lower = last, .upper = hi });
                can_start_range = false;
                continue;
            }
        }
        try e.code_points.append(a, d.r);
        can_start_range = true;
    }
    if (b.flags.case_insensitive) {
        try apply_class_case_folding(b);
    }
    return new_class(b, negating);
}

fn parse_unicode_prop_in_class(text: []const u8, i: *usize) ?[]const u8 {
    if (i.* >= text.len) return null;
    if (text[i.*] == '{') {
        const close = std.mem.findScalarPos(u8, text, i.* + 1, '}') orelse return null;
        if (close <= i.* + 1) return null;
        const name = text[i.* + 1 .. close];
        i.* = close + 1;
        return name;
    }
    if (std.ascii.isAlphabetic(text[i.*])) {
        const name = text[i.* .. i.* + 1];
        i.* += 1;
        return name;
    }
    return null;
}

fn append_unicode_prop_ranges(
    e: *ClassEdit,
    a: Allocator,
    tbl: []const unicode_tables.Range,
    negated: bool,
) Allocator.Error!void {
    if (!negated) {
        for (tbl) |r| {
            try e.ranges.append(a, .{ .lower = r.lower, .upper = r.upper });
        }
        return;
    }
    var cur: i32 = 0;
    for (tbl) |r| {
        if (r.lower > cur) {
            try e.ranges.append(a, .{ .lower = cur, .upper = r.lower - 1 });
        }
        if (r.upper >= cur) cur = r.upper + 1;
    }
    if (cur <= CODE_POINT_MAX) {
        try e.ranges.append(a, .{ .lower = cur, .upper = CODE_POINT_MAX });
    }
}

fn unicode_prop_node(b: *Builder, name: []const u8, negated: bool, pos: usize) ParseError!u32 {
    const tbl = unicode_tables.lookup(name) orelse return refuse(b, .invalid_token, pos);
    const e = &b.edit;
    e.clear();
    try append_unicode_prop_ranges(e, b.arena, tbl, false);
    if (b.flags.case_insensitive) {
        try apply_class_case_folding(b);
    }
    return new_class(b, negated);
}

fn apply_class_case_folding(b: *Builder) Allocator.Error!void {
    const e = &b.edit;
    const a = b.arena;
    const code_point_count = e.code_points.items.len;
    for (0..code_point_count) |k| {
        const r = e.code_points.items[k];
        try append_case_fold_equivalents(a, &e.code_points, r);
    }
    const nranges = e.ranges.items.len;
    for (0..nranges) |k| {
        const range = e.ranges.items[k];
        const upper_lo = @max(range.lower, 'A');
        const upper_hi = @min(range.upper, 'Z');
        if (upper_lo <= upper_hi) {
            try e.ranges.append(a, .{
                .lower = upper_lo + ('a' - 'A'),
                .upper = upper_hi + ('a' - 'A'),
            });
        }
        const lower_lo = @max(range.lower, 'a');
        const lower_hi = @min(range.upper, 'z');
        if (lower_lo <= lower_hi) {
            try e.ranges.append(a, .{
                .lower = lower_lo - ('a' - 'A'),
                .upper = lower_hi - ('a' - 'A'),
            });
        }
        if (range.upper > 0x7f) {
            // Exact table-intersection case folding for non-ASCII ranges: avoids bridging
            // uncased gaps, handles uncased endpoints, and avoids inverted folded bounds.
            const range_tables = [_][]const i32{
                &case_tables.TO_LOWER_RANGES,
                &case_tables.TO_UPPER_RANGES,
            };
            for (range_tables) |tbl| {
                const count = tbl.len / 3;
                var lo_i: usize = 0;
                var hi_i: usize = count;
                while (lo_i < hi_i) {
                    const mid = lo_i + (hi_i - lo_i) / 2;
                    if (tbl[mid * 3 + 1] < range.lower) lo_i = mid + 1 else hi_i = mid;
                }
                var k_i = lo_i;
                while (k_i < count) : (k_i += 1) {
                    const idx = k_i * 3;
                    if (tbl[idx] > range.upper) break;
                    const lo = @max(range.lower, tbl[idx]);
                    const hi = @min(range.upper, tbl[idx + 1]);
                    if (lo <= hi) {
                        const delta = tbl[idx + 2];
                        try e.ranges.append(a, .{ .lower = lo + delta, .upper = hi + delta });
                    }
                }
            }
            const singlet_tables = [_][]const i32{
                &case_tables.TO_LOWER_SINGLETS,
                &case_tables.TO_UPPER_SINGLETS,
            };
            for (singlet_tables) |tbl| {
                const count = tbl.len / 2;
                var lo_i: usize = 0;
                var hi_i: usize = count;
                while (lo_i < hi_i) {
                    const mid = lo_i + (hi_i - lo_i) / 2;
                    if (tbl[mid * 2] < range.lower) lo_i = mid + 1 else hi_i = mid;
                }
                var k_i = lo_i;
                while (k_i < count) : (k_i += 1) {
                    const idx = k_i * 2;
                    const cp = tbl[idx];
                    if (cp > range.upper) break;
                    try e.code_points.append(a, cp + tbl[idx + 1]);
                }
            }
        }
        if (b.flags.unicode) {
            for (CASE_FOLD_ORBITS) |orbit| {
                const hit = (orbit[0] >= range.lower and orbit[0] <= range.upper) or
                    (orbit[1] >= range.lower and orbit[1] <= range.upper) or
                    (orbit[2] >= range.lower and orbit[2] <= range.upper);
                if (hit) try e.code_points.appendSlice(a, &orbit);
            }
        }
    }
}

fn null_denotation(b: *Builder, token: Token) ParseError!u32 {
    switch (token.kind) {
        .code_point, .code_point_escaped => {
            const r = if (token.kind == .code_point_escaped) token.cp else decode(token.text).r;
            if (token.kind == .code_point) assert(r != 0);
            if (b.flags.case_insensitive) {
                if (case_fold_orbit(r)) |orbit| {
                    b.edit.clear();
                    try b.edit.code_points.appendSlice(b.arena, &orbit);
                    return new_class(b, false);
                }
                const lower = to_lower(r);
                const upper = to_upper(r);
                if (lower != upper) {
                    b.edit.clear();
                    try b.edit.code_points.appendSlice(b.arena, &.{ lower, upper });
                    return new_class(b, false);
                }
            }
            return add(b, .{ .tag = .code_point, .a = @bitCast(r) });
        },
        .code_point_class => {
            if (token.text.len == 0) return NONE;
            return class_node(b, token.text);
        },
        .unicode_prop, .unicode_prop_negated => return unicode_prop_node(
            b,
            token.text,
            token.kind == .unicode_prop_negated,
            token.pos,
        ),
        .wildcard => {
            if (!b.flags.dotall) {
                b.edit.clear();
                try b.edit.code_points.append(b.arena, '\n');
                return new_class(b, true);
            }
            return add(b, .{ .tag = .wildcard });
        },
        .open_paren, .open_paren_named => {
            // the group number first: groups count from the outside in
            b.groups += 1;
            if (b.groups == CAPTURE_GROUPS_MAX) {
                return refuse(b, .too_many_capture_groups, token.pos);
            }
            const id = b.groups;
            if (token.kind == .open_paren_named) {
                for (1..id) |prev| {
                    if (b.group_names[prev]) |existing| {
                        if (std.mem.eql(u8, existing, token.text)) {
                            return refuse(b, .invalid_token, token.pos);
                        }
                    }
                }
                b.group_names[id] = token.text;
            }
            const prev_flags = b.flags;
            const prev_iw = b.t.ignore_whitespace;
            const prev_hc = b.t.hash_comments;
            const prev_cpb = b.t.comment_paren_base;
            const inner = try parse_expression(b, 0);
            b.flags = prev_flags;
            b.t.ignore_whitespace = prev_iw;
            b.t.hash_comments = prev_hc;
            b.t.comment_paren_base = prev_cpb;
            try expect(b, .close_paren);
            return add(b, .{ .tag = .group, .a = inner, .b = id, .flag = true });
        },
        .open_paren_non_capture => {
            const prev_flags = b.flags;
            const prev_iw = b.t.ignore_whitespace;
            const prev_hc = b.t.hash_comments;
            const prev_cpb = b.t.comment_paren_base;
            const inner = try parse_expression(b, 0);
            b.flags = prev_flags;
            b.t.ignore_whitespace = prev_iw;
            b.t.hash_comments = prev_hc;
            b.t.comment_paren_base = prev_cpb;
            try expect(b, .close_paren);
            return add(b, .{ .tag = .group, .a = inner, .b = 0 });
        },
        .open_paren_flags, .inline_flags => unreachable,
        .backref => return refuse(b, .backreference, token.pos),
        .open_paren_lookahead,
        .open_paren_neg_lookahead,
        .open_paren_lookbehind,
        .open_paren_neg_lookbehind,
        => {
            const kind: LookaroundKind = switch (token.kind) {
                .open_paren_lookahead => .pos_ahead,
                .open_paren_neg_lookahead => .neg_ahead,
                .open_paren_lookbehind => .pos_behind,
                .open_paren_neg_lookbehind => .neg_behind,
                else => unreachable,
            };
            const prev_flags = b.flags;
            const prev_iw = b.t.ignore_whitespace;
            const prev_hc = b.t.hash_comments;
            const prev_cpb = b.t.comment_paren_base;
            const inner = if (b.cur.kind == .close_paren) NONE else try parse_expression(b, 0);
            b.flags = prev_flags;
            b.t.ignore_whitespace = prev_iw;
            b.t.hash_comments = prev_hc;
            b.t.comment_paren_base = prev_cpb;
            try expect(b, .close_paren);
            return add(b, .{ .tag = .lookaround, .a = inner, .b = @backingInt(kind) });
        },
        .close_paren => {
            if (b.t.paren_depth < 0) return refuse(b, .invalid_token, token.pos);
            return add(b, .{ .tag = .code_point, .a = ')' });
        },
        .anchor_start => return add(b, .{ .tag = .anchor, .flag = true, .b = 0 }),
        .anchor_end => return add(b, .{ .tag = .anchor, .flag = false, .b = 0 }),
        .anchor_line_start => return add(b, .{
            .tag = .anchor,
            .flag = true,
            .b = if (b.flags.multiline) 1 else 0,
        }),
        .anchor_line_end => return add(b, .{
            .tag = .anchor,
            .flag = false,
            .b = if (b.flags.multiline) 1 else 0,
        }),
        .word_boundary => return add(b, .{ .tag = .word_boundary }),
        .non_word_boundary => return add(b, .{ .tag = .word_boundary, .flag = true }),
        .alternate => {
            // `|a`: an empty left side
            const right = try alternate_side(b);
            return add(b, .{ .tag = .alternation, .a = NONE, .b = right });
        },
        .eof, .unterminated => return refuse(b, .unexpected_eof, token.pos),
        else => return refuse(b, .invalid_token, token.pos),
    }
}

/// strconv.parse_u64_of_base (base 10): an optional '+', digits and '_' separators; the value
/// saturates at the u64 limit, here clamped to i64.
fn parse_count(text: []const u8) ?i64 {
    var s = text;
    if (s.len == 0) return null;
    if (s.len > 1 and s[0] == '+') s = s[1..];
    var value: u64 = 0;
    var digits: usize = 0;
    for (s) |c| {
        if (c == '_') continue;
        if (c < '0' or c > '9') return null;
        value = std.math.mul(u64, value, 10) catch return null;
        value = std.math.add(u64, value, c - '0') catch return null;
        digits += 1;
    }
    if (digits == 0) return null;
    return @intCast(@min(value, std.math.maxInt(i64)));
}

const Bounds = struct { lower: i64, upper: i64 };

/// The bounds of a repetition's text (between { and }); -1: no bound. Null: an invalid count.
fn repeat_bounds(text: []const u8) ?Bounds {
    const comma = std.mem.findScalar(u8, text, ',') orelse { // {N}
        const exact = parse_count(text) orelse return null;
        if (exact == 0) return null;
        return .{ .lower = exact, .upper = exact };
    };
    if (comma == 0) { // {,M}
        const upper = parse_count(text[1..]) orelse return null;
        if (upper == 0) return null;
        return .{ .lower = -1, .upper = upper };
    }
    const lower = parse_count(text[0..comma]) orelse return null;
    if (comma == text.len - 1) return .{ .lower = lower, .upper = -1 }; // {N,}
    // {N,M}
    const upper = parse_count(text[comma + 1 ..]) orelse return null;
    if (lower > upper) return null;
    if (upper == 0) return null;
    return .{ .lower = lower, .upper = upper };
}

fn repeat_n(b: *Builder, token: Token, left: u32) ParseError!u32 {
    const bounds = repeat_bounds(token.text) orelse
        return refuse(b, .invalid_repetition, token.pos);
    return add(
        b,
        .{
            .tag = .repeat_n,
            .a = left,
            .flag = (token.kind == .repeat_n_lazy),
            .lower = bounds.lower,
            .upper = bounds.upper,
        },
    );
}

fn left_denotation(b: *Builder, token: Token, left: u32) ParseError!u32 {
    const tag: Tag = switch (token.kind) {
        .alternate => {
            // `(a|)`: parse_expression would fail
            if (b.cur.kind == .close_paren) return add(
                b,
                .{ .tag = .alternation, .a = left, .b = NONE },
            );
            const right = try alternate_side(b);
            return add(b, .{ .tag = .alternation, .a = left, .b = right });
        },
        .concatenate => {
            const right = try parse_expression(b, binding_power(.concatenate));
            if (tag_of(b, left) == .concat) {
                try concat_append(b, left, right);
                return left;
            }
            return new_concat(b, &.{ left, right });
        },
        .repeat_n, .repeat_n_lazy => return repeat_n(b, token, left),
        .repeat_zero => .repeat_zero,
        .repeat_zero_lazy => .repeat_zero_lazy,
        .repeat_one => .repeat_one,
        .repeat_one_lazy => .repeat_one_lazy,
        .optional => .optional,
        .optional_lazy => .optional_lazy,
        .eof, .unterminated => return refuse(b, .unexpected_eof, token.pos),
        else => return refuse(b, .invalid_token, token.pos),
    };
    return add(b, .{ .tag = tag, .a = left });
}

/// Recursion: bounded by the pattern length (each level takes at least one token).
fn apply_inline_flag_slice(b: *Builder, text: []const u8) void {
    var neg = false;
    for (text) |c| switch (c) {
        '-' => neg = true,
        'i' => b.flags.case_insensitive = !neg,
        's' => b.flags.dotall = !neg,
        'm' => b.flags.multiline = !neg,
        'x' => {
            b.flags.ignore_whitespace = !neg;
            b.flags.hash_comments = !neg;
            if (!neg) b.t.comment_paren_base = b.t.paren_depth;
        },
        else => unreachable,
    };
    b.t.ignore_whitespace = b.flags.ignore_whitespace;
    b.t.hash_comments = b.flags.hash_comments;
}

/// Recursion: bounded by the pattern length (each level takes at least one token).
fn parse_scoped_flags(b: *Builder, token: Token) ParseError!u32 {
    const prev_flags = b.flags;
    const prev_iw = b.t.ignore_whitespace;
    const prev_hc = b.t.hash_comments;
    const prev_cpb = b.t.comment_paren_base;
    apply_inline_flag_slice(b, token.text);
    try advance(b);
    const inner = try parse_expression(b, 0);
    b.flags = prev_flags;
    b.t.ignore_whitespace = prev_iw;
    b.t.hash_comments = prev_hc;
    b.t.comment_paren_base = prev_cpb;
    try expect(b, .close_paren);
    return add(b, .{ .tag = .group, .a = inner, .b = 0 });
}

fn parse_expression(b: *Builder, rbp: u8) ParseError!u32 {
    var saw_inline_flags = false;
    while (b.cur.kind == .inline_flags) {
        saw_inline_flags = true;
        apply_inline_flag_slice(b, b.cur.text);
        try advance(b);
    }
    var token = b.cur;
    var left: u32 = if (saw_inline_flags and
        (token.kind == .eof or token.kind == .close_paren or token.kind == .alternate))
        NONE
    else if (token.kind == .open_paren_flags)
        try parse_scoped_flags(b, token)
    else blk: {
        try advance(b);
        break :blk try null_denotation(b, token);
    };
    token = b.cur;
    // bounded: each pass takes a token
    while (rbp < binding_power(token.kind)) {
        try advance(b);
        left = try left_denotation(b, token, left);
        token = b.cur;
    }
    return left;
}

fn parse(b: *Builder, str: []const u8) ParseError!u32 {
    if (str.len == 0) return add(b, .{ .tag = .group });
    // about a node per pattern byte: no growth of the node arrays on the way
    try b.nodes.ensureTotalCapacity(b.arena, str.len + 8);
    b.t = .{
        .ignore_whitespace = b.flags.ignore_whitespace,
        .hash_comments = b.flags.hash_comments,
        .src = str,
        .advance_pending = true,
    };
    b.cur = scan(&b.t);
    if (b.cur.kind == .invalid) return refuse(b, .invalid_unicode, b.cur.pos);
    const node = try parse_expression(b, 0);
    if (b.cur.kind != .eof) {
        return refuse(
            b,
            if (b.cur.kind == .unterminated) .unexpected_eof else .invalid_token,
            b.cur.pos,
        );
    }
    return node;
}

// ---------------------------------------------------------------- optimizer

const Opt = struct { node: u32, changes: u32 };

fn optimize_class(b: *Builder, tree: u32) Allocator.Error!Opt {
    try class_load(b, tree);
    const e = &b.edit;
    const a = b.arena;
    const negating = b.nodes.items(.flag)[tree];
    var changes: u32 = 0;
    // Class Simplification: [aab] => [ab]
    sort_code_points(e.code_points.items);
    var unique: usize = 0;
    for (e.code_points.items, 0..) |r, k| {
        if (k > 0 and r == e.code_points.items[unique - 1]) continue;
        e.code_points.items[unique] = r;
        unique += 1;
    }
    if (unique != e.code_points.items.len) {
        e.code_points.items.len = unique;
        changes += 1;
    }
    // Class Reduction: [a] => a
    if (!negating and e.code_points.items.len == 1 and e.ranges.items.len == 0) {
        return .{
            .node = try add(b, .{ .tag = .code_point, .a = @bitCast(e.code_points.items[0]) }),
            .changes = changes + 1,
        };
    }
    // Range Construction: [abc] => [a-c]. The code points left are moved down in one pass (the list
    // keeps its order).
    if (e.code_points.items.len > 1) {
        const code_points = e.code_points.items;
        var nr: Range = .{ .lower = code_points[0], .upper = code_points[0] };
        var kept: usize = 1;
        for (code_points[1..]) |r| {
            if (nr.lower == -1) {
                nr = .{ .lower = r, .upper = r };
                code_points[kept] = r;
                kept += 1;
            } else if (r == nr.lower - 1) {
                nr.lower -= 1;
                changes += 1;
            } else if (r == nr.upper + 1) {
                nr.upper += 1;
                changes += 1;
            } else if (nr.lower != nr.upper) {
                try e.ranges.append(a, nr);
                nr = .{ .lower = -1, .upper = -1 };
                changes += 1;
                code_points[kept] = r;
                kept += 1;
            } else {
                code_points[kept] = r;
                kept += 1;
            }
        }
        e.code_points.items.len = kept;
        if (nr.lower != nr.upper) {
            try e.ranges.append(a, nr);
            changes += 1;
        }
    }
    // Code Point Merging into Range: [aa-c] => [a-c]; one pass, each code point a range holds
    // counts once
    var kept: usize = 0;
    for (e.code_points.items) |r| {
        const inside = for (e.ranges.items) |range| {
            if (range.lower <= r and r <= range.upper) break true;
        } else false;
        if (inside) {
            changes += 1;
        } else {
            e.code_points.items[kept] = r;
            kept += 1;
        }
    }
    e.code_points.items.len = kept;
    // Range Merging: [a-cc-e] => [a-e]; each range merges into the last one kept, or is kept
    sort_ranges(e.ranges.items);
    if (e.ranges.items.len > 1) {
        const ranges = e.ranges.items;
        var last: usize = 0;
        for (ranges[1..]) |right| {
            const left = &ranges[last];
            if (left.upper == right.lower or left.upper == right.lower - 1 or
                (left.lower <= right.lower and right.lower <= left.upper))
            {
                left.upper = @max(left.upper, right.upper);
                changes += 1;
            } else {
                last += 1;
                ranges[last] = right;
            }
        }
        e.ranges.items.len = last + 1;
    }
    // NOP: [] => nil
    if (e.ranges.items.len + e.code_points.items.len == 0) return .{ .node = NONE, .changes = 1 };
    sort_code_points(e.code_points.items);
    sort_ranges(e.ranges.items);
    try class_store(b, tree, e);
    return .{ .node = tree, .changes = changes };
}

/// Stable sorts (as std.mem.sort): insertion for the short lists classes have.
fn sort_code_points(code_points: []i32) void {
    if (code_points.len <= SORT_INSERTION_MAX) {
        std.sort.insertion(i32, code_points, {}, std.sort.asc(i32));
    } else std.mem.sort(i32, code_points, {}, std.sort.asc(i32));
}

fn sort_ranges(ranges: []Range) void {
    if (ranges.len <= SORT_INSERTION_MAX) {
        std.sort.insertion(Range, ranges, {}, range_less);
    } else std.mem.sort(Range, ranges, {}, range_less);
}

const SORT_INSERTION_MAX = 32;

fn range_less(_: void, x: Range, y: Range) bool {
    return x.lower < y.lower;
}

fn optimize_concat(b: *Builder, tree: u32) Allocator.Error!Opt {
    var changes: u32 = 0;
    // Consume All to Anchored End: `.*$` => <special opcode>, `.+$` => `.` <special opcode>
    var nodes = list(b, tree);
    if (nodes.len >= 2) {
        const i = nodes.len - 2;
        const tags = b.nodes.items(.tag);
        const as = b.nodes.items(.a);
        const flags = b.nodes.items(.flag);
        const sub = nodes[i];
        const next = nodes[i + 1];
        if (tag_of(b, sub) == .repeat_zero and tag_of(b, as[sub]) == .wildcard and
            tag_of(b, next) == .anchor and !flags[next] and b.nodes.items(.b)[next] == 0)
        {
            _ = tags;
            const m = try add(b, .{ .tag = .match_all });
            nodes = list(b, tree);
            nodes[i] = m;
            b.nodes.items(.b)[tree] -= 1; // remove i + 1, the last
            return .{ .node = tree, .changes = 1 }; // the break leaves the switch
        }
        if (tag_of(b, sub) == .repeat_one and tag_of(b, as[sub]) == .wildcard and
            tag_of(b, next) == .anchor and !flags[next] and b.nodes.items(.b)[next] == 0)
        {
            const wildcard = as[sub];
            const m = try add(b, .{ .tag = .match_all });
            nodes = list(b, tree);
            nodes[i] = wildcard;
            nodes[i + 1] = m;
            return .{ .node = tree, .changes = 1 };
        }
    }
    var i: usize = 0;
    while (i < list(b, tree).len) {
        const o = try optimize_subtree(b, list(b, tree)[i]);
        changes += o.changes;
        if (o.node == NONE) {
            const l = list(b, tree);
            @memmove(l[i .. l.len - 1], l[i + 1 ..]);
            b.nodes.items(.b)[tree] -= 1;
            changes += 1;
        } else {
            list(b, tree)[i] = o.node;
            i += 1;
        }
    }
    const l = list(b, tree);
    if (l.len == 1) return .{ .node = l[0], .changes = changes + 1 };
    if (l.len == 0) return .{ .node = NONE, .changes = changes + 1 };
    return .{ .node = tree, .changes = changes };
}

fn optimize_alternation(b: *Builder, tree: u32) Allocator.Error!Opt {
    const lo = try optimize_subtree(b, b.nodes.items(.a)[tree]);
    const ro = try optimize_subtree(b, b.nodes.items(.b)[tree]);
    b.nodes.items(.a)[tree] = lo.node;
    b.nodes.items(.b)[tree] = ro.node;
    const changes = lo.changes + ro.changes;
    const left = lo.node;
    const right = ro.node;
    // `a|` => `a?`
    if (left != NONE and right == NONE) return .{
        .node = try add(b, .{ .tag = .optional, .a = left }),
        .changes = 1,
    };
    // `|a` => `a??`
    if (right != NONE and left == NONE) return .{
        .node = try add(b, .{ .tag = .optional_lazy, .a = right }),
        .changes = 1,
    };
    // `|` => nil
    if (left == NONE and right == NONE) return .{ .node = NONE, .changes = 1 };
    const lt = tag_of(b, left).?;
    const rt = tag_of(b, right).?;
    const as = b.nodes.items(.a);
    if (lt == .code_point and rt == .code_point) {
        // `a|a` => `a`
        if (as[left] == as[right]) return .{ .node = left, .changes = 1 };
        // `a|b` => `[ab]`
        b.edit.clear();
        try b.edit.code_points.appendSlice(b.arena, &.{ @bitCast(as[left]), @bitCast(as[right]) });
        return .{ .node = try new_class(b, false), .changes = 1 };
    }
    // Class Union: `[a0]|[b1]` => `[a0b1]`
    if (lt == .class and rt == .class and !b.nodes.items(.flag)[left] and !b.nodes.items(.flag)[right]) {
        try class_load(b, left);
        const r = b.nodes.get(right);
        try b.edit.code_points.appendSlice(b.arena, b.code_points.items[r.a..][0..r.b]);
        try b.edit.ranges.appendSlice(b.arena, b.ranges.items[r.c..][0..r.d]);
        try class_store(b, left, &b.edit);
        return .{ .node = left, .changes = 1 };
    }
    // `[a-b]|c` => `[a-bc]`
    if (lt == .class and !b.nodes.items(.flag)[left] and rt == .code_point) {
        try class_load(b, left);
        try b.edit.code_points.append(b.arena, @bitCast(as[right]));
        try class_store(b, left, &b.edit);
        return .{ .node = left, .changes = 1 };
    }
    // `a|[b-c]` => `[b-ca]`
    if (lt == .code_point and rt == .class and !b.nodes.items(.flag)[right]) {
        try class_load(b, right);
        try b.edit.code_points.append(b.arena, @bitCast(as[left]));
        try class_store(b, right, &b.edit);
        return .{ .node = right, .changes = 1 };
    }
    // Wildcard Reduction: `a|.`, `.|a`, `[ab]|.`, `.|[ab]` => `.`
    if ((lt == .code_point or lt == .class) and rt == .wildcard) {
        return .{ .node = right, .changes = 1 };
    }
    if (lt == .wildcard and (rt == .code_point or rt == .class)) {
        return .{ .node = left, .changes = 1 };
    }
    if (lt == .concat and rt == .concat) {
        if (try common_suffix(b, tree, left, right)) |n| return .{ .node = n, .changes = 1 };
        if (try common_prefix(b, tree, left, right)) |n| return .{ .node = n, .changes = 1 };
    }
    return .{ .node = tree, .changes = changes };
}

fn same_code_point(b: *const Builder, x: u32, y: u32) bool {
    if (tag_of(b, x) != .code_point or tag_of(b, y) != .code_point) return false;
    const as = b.nodes.items(.a);
    return as[x] == as[y];
}

/// `blueberry|strawberry` => `(?:blue|straw)berry`
fn common_suffix(b: *Builder, alt: u32, left: u32, right: u32) Allocator.Error!?u32 {
    const ll = list(b, left);
    const rl = list(b, right);
    const least = @min(ll.len, rl.len);
    var same: usize = 0;
    for (1..least + 1) |i| {
        // one of the nodes is not a code point, or no more similarities: stop
        if (tag_of(b, ll[ll.len - i]) != .code_point) break;
        if (tag_of(b, rl[rl.len - i]) != .code_point) break;
        if (!same_code_point(b, ll[ll.len - i], rl[rl.len - i])) break;
        same += 1;
    }
    if (same == 0) return null;
    const group = try add(b, .{ .tag = .group, .a = alt, .b = 0 });
    const cat = try new_concat(b, &.{group});
    const suffix = try b.arena.dupe(u32, list(b, left)[ll.len - same ..]);
    for (suffix) |n| try concat_append(b, cat, n);
    const s = b.nodes.slice();
    s.items(.b)[left] -= @intCast(same);
    s.items(.b)[right] -= @intCast(same);
    s.items(.clean)[left] = false;
    s.items(.clean)[right] = false;
    return cat;
}

/// `abi|abe` => `ab(?:i|e)`
fn common_prefix(b: *Builder, alt: u32, left: u32, right: u32) Allocator.Error!?u32 {
    const ll = list(b, left);
    const rl = list(b, right);
    const least = @min(ll.len, rl.len);
    var same: usize = 0;
    for (0..least) |i| {
        if (tag_of(b, ll[i]) != .code_point or tag_of(b, rl[i]) != .code_point) break;
        if (!same_code_point(b, ll[i], rl[i])) break;
        same = i + 1;
    }
    if (same == 0) return null;
    const prefix = try b.arena.dupe(u32, ll[0..same]);
    const cat = try new_concat(b, prefix);
    const s = b.nodes.slice();
    s.items(.a)[left] += @intCast(same);
    s.items(.b)[left] -= @intCast(same);
    s.items(.a)[right] += @intCast(same);
    s.items(.b)[right] -= @intCast(same);
    s.items(.clean)[left] = false;
    s.items(.clean)[right] = false;
    const group = try add(b, .{ .tag = .group, .a = alt, .b = 0 });
    try concat_append(b, cat, group);
    return cat;
}

/// Recursion: bounded by the AST depth, at most the pattern length.
fn optimize_subtree(b: *Builder, tree: u32) Allocator.Error!Opt {
    if (tree == NONE) return .{ .node = NONE, .changes = 0 };
    // A rule reads only its own subtree, and a subtree that reports no change is left as it
    // was (a class only sorted, which a pass keeps): the next pass would report no change
    // again, so it is skipped until a rule edits it.
    if (b.nodes.items(.clean)[tree]) return .{ .node = tree, .changes = 0 };
    const o = try optimize_node(b, tree);
    if (o.changes == 0) {
        assert(o.node == tree);
        b.nodes.items(.clean)[tree] = true;
    }
    return o;
}

fn optimize_node(b: *Builder, tree: u32) Allocator.Error!Opt {
    switch (b.nodes.items(.tag)[tree]) {
        .code_point, .wildcard, .anchor, .word_boundary, .match_all => return .{
            .node = tree,
            .changes = 0,
        },
        .concat => return optimize_concat(b, tree),
        .repeat_zero,
        .repeat_zero_lazy,
        .repeat_one,
        .repeat_one_lazy,
        .repeat_n,
        .optional,
        .optional_lazy,
        => {
            const o = try optimize_subtree(b, b.nodes.items(.a)[tree]);
            b.nodes.items(.a)[tree] = o.node;
            if (o.node == NONE) return .{ .node = NONE, .changes = o.changes + 1 };
            return .{ .node = tree, .changes = o.changes };
        },
        .group => {
            const o = try optimize_subtree(b, b.nodes.items(.a)[tree]);
            b.nodes.items(.a)[tree] = o.node;
            if (o.node == NONE and !b.nodes.items(.flag)[tree]) return .{ .node = NONE, .changes = o.changes + 1 };
            if (!b.nodes.items(.flag)[tree]) return .{ .node = o.node, .changes = o.changes + 1 };
            return .{ .node = tree, .changes = o.changes };
        },
        .lookaround => {
            const o = try optimize_subtree(b, b.nodes.items(.a)[tree]);
            b.nodes.items(.a)[tree] = o.node;
            return .{ .node = tree, .changes = o.changes };
        },
        .class => return optimize_class(b, tree),
        .alternation => return optimize_alternation(b, tree),
    }
}

fn optimize(b: *Builder, tree: u32) Error!u32 {
    var result = tree;
    for (0..OPTIMIZE_PASSES_MAX) |_| {
        const o = try optimize_subtree(b, result);
        result = o.node;
        if (o.changes == 0) return result;
    }
    return error.BadRegex;
}

// ---------------------------------------------------------------- compiler and program

pub const Opcode = enum(u8) {
    match,
    byte,
    code_point,
    code_point_class,
    code_point_class_negated,
    wildcard,
    jump,
    split,
    save,
    assert_start,
    assert_end,
    assert_word_boundary,
    assert_non_word_boundary,
    wait_for_byte,
    wait_for_code_point,
    wait_for_code_point_class,
    wait_for_code_point_class_negated,
    match_all_and_escape,
    assert_lookaround,
    assert_begin_line,
    assert_end_line,
    match_and_exit,
};

/// An opcode's size with its operands.
fn op_size(op: Opcode) usize {
    return switch (op) {
        .match,
        .match_and_exit,
        .wildcard,
        .assert_start,
        .assert_end,
        .assert_begin_line,
        .assert_end_line,
        .assert_word_boundary,
        .assert_non_word_boundary,
        .match_all_and_escape,
        => 1,
        .byte,
        .code_point_class,
        .code_point_class_negated,
        .save,
        .wait_for_byte,
        .wait_for_code_point_class,
        .wait_for_code_point_class_negated,
        .assert_lookaround,
        => 2,
        .jump => 3,
        .code_point, .wait_for_code_point, .split => 5,
    };
}

const SPLIT_SIZE = 5;
const JUMP_SIZE = 3;

pub const ClassSpan =
    struct { code_points_start: u32, code_points_len: u32, ranges_start: u32, ranges_len: u32 };

/// One compiled zero-width lookaround assertion owned by `Program`.
pub const Lookaround = struct {
    kind: LookaroundKind,
    code: []const u8,
    ops: usize,
    has_captures: bool = false,
};
/// A compiled pattern. Its slices are of the arena given to compile.
pub const Program = struct {
    code: []const u8,
    class_code_points: []const i32,
    class_ranges: []const Range,
    classes: []const ClassSpan,
    /// The opcode count.
    ops: usize,
    /// The highest Save operand (at least 1).
    save_top: usize,
    /// Compiled lookaround sub-programs; empty when the pattern has no lookaround.
    lookarounds: []const Lookaround = &.{},
    lookaround_max_depth: u8 = 0,
    lookaround_max_code: usize = 0,
    lookaround_max_ops: usize = 0,
    /// Optional names for capture groups 1..CAPTURE_GROUPS_MAX-1 (`(?<name>...)` / `(?P<name>...)`).
    group_names: [CAPTURE_GROUPS_MAX]?[]const u8 = @splat(null),
    has_named_groups: bool = false,
    /// True when compiled with `Flags.no_capture` (no `save` opcodes; terminates with `match_and_exit`).
    no_capture: bool = false,
    /// What run may skip, decided once from the code (facts_of).
    facts: Facts = .{},
    /// True when class range slices are strictly sorted (enables O(log R) binary search).
    ranges_sorted: bool = false,
    /// Optional deterministic OnePass table for unambiguous anchored patterns (`^...`).
    one_pass: ?onepass.OnePass = null,
};
/// Facts of a compiled program for the fast paths of run. Both are exact: they only leave out
/// work that cannot change the run's result or its stop.
pub const Facts = struct {
    /// The mode the program was compiled for (the literal's encoding depends on it).
    unicode: bool = true,
    /// A pure literal program (wait, Save 0, Byte or code_point opcodes, Save 1, Match): its text
    /// as the subject holds it (UTF-8 in unicode mode); empty: not one.
    literal: []const u8 = "",
    /// The text of the Byte or code_point opcodes right after Save 0, when it has two bytes or more
    /// and its first code point is the one the opening wait opcode waits for: every match starts
    /// with it. Empty: NONE.
    prefix: []const u8 = "",
    /// A program that opens with a wait opcode: the first bytes of the positions whose code point
    /// can pass the wait (a superset).
    skip: Skip = .{},
    /// A top-level alternation whose branches all start with a fixed non-empty literal:
    /// SIMD multi-literal prefilter used when the program opens with `.*?`.
    multi: prefilter.MultiLiteral = .{},
};

pub const Skip = prefilter.ByteSet;
fn class_exact(b: *const Builder, span: ClassSpan, n: u32) bool {
    const x = b.nodes.get(n);
    if (span.code_points_len != x.b or span.ranges_len != x.d) return false;
    if (!std.mem.eql(
        i32,
        b.code_points.items[span.code_points_start..][0..span.code_points_len],
        b.code_points.items[x.a..][0..x.b],
    )) return false;
    for (
        b.ranges.items[span.ranges_start..][0..span.ranges_len],
        b.ranges.items[x.c..][0..x.d],
    ) |p, q| {
        if (p.lower != q.lower or p.upper != q.upper) return false;
    }
    return true;
}

/// The deepest tree that map_all_classes and emit follow. Far above the trees of the patterns
/// that compile today: a tree level takes about one pattern token, and the parse recursion
/// goes as deep before these walks run.
const TREE_DEPTH_MAX = 1 << 16;

fn map_all_classes(
    b: *Builder,
    tree: u32,
    out: *std.ArrayList(ClassSpan),
    depth: u32,
) Error!void {
    if (tree == NONE) return;
    if (depth > TREE_DEPTH_MAX) return error.ProgramTooBig;
    const x = b.nodes.get(tree);
    switch (x.tag) {
        .code_point, .wildcard, .anchor, .word_boundary, .match_all => {},
        .concat => for (list(b, tree)) |n| try map_all_classes(b, n, out, depth + 1),
        .repeat_zero,
        .repeat_zero_lazy,
        .repeat_one,
        .repeat_one_lazy,
        .repeat_n,
        .optional,
        .optional_lazy,
        .group,
        .lookaround,
        => try map_all_classes(b, x.a, out, depth + 1),
        .alternation => {
            try map_all_classes(b, x.a, out, depth + 1);
            try map_all_classes(b, x.b, out, depth + 1);
        },
        .class => {
            // spans differ pairwise, so the first exact span is the only one
            for (out.items, 0..) |span, i| {
                if (class_exact(b, span, tree)) {
                    b.class_index[tree] = @truncate(i);
                    return;
                }
            }
            b.class_index[tree] = @truncate(out.items.len);
            try out.append(
                b.arena,
                .{
                    .code_points_start = x.a,
                    .code_points_len = x.b,
                    .ranges_start = x.c,
                    .ranges_len = x.d,
                },
            );
        },
    }
}

const Code = std.ArrayList(u8);

fn put_i16(code: *Code, gpa: Allocator, v: i64) Allocator.Error!void {
    var buf: [2]u8 = undefined;
    std.mem.writeInt(i16, &buf, @truncate(v), ENDIAN);
    try code.appendSlice(gpa, &buf);
}

fn split_bytes(x: i64, y: i64) [SPLIT_SIZE]u8 {
    var buf: [SPLIT_SIZE]u8 = undefined;
    buf[0] = @backingInt(Opcode.split);
    std.mem.writeInt(i16, buf[1..3], @truncate(x), ENDIAN);
    std.mem.writeInt(i16, buf[3..5], @truncate(y), ENDIAN);
    return buf;
}

fn too_big(code: *const Code) Error!void {
    if (code.items.len >= PROGRAM_SIZE_MAX) return error.ProgramTooBig;
}

/// Appends node's code to b.code, the one buffer of the whole program. Recursion: bounded by
/// the AST depth. A subtree that takes the program to the size limit fails at once (the same
/// error as a build of the whole subtree).
fn emit(b: *Builder, node: u32, depth: u32) Error!void {
    return emit_mode(b, node, depth, false, !b.flags.no_capture, true);
}

fn emit_mode(
    b: *Builder,
    node: u32,
    depth: u32,
    reverse: bool,
    emit_saves: bool,
    at_tail: bool,
) Error!void {
    if (node == NONE) return;
    if (depth > TREE_DEPTH_MAX) return error.ProgramTooBig;
    const a = b.arena;
    const code = &b.code;
    const x = b.nodes.get(node);
    switch (x.tag) {
        .code_point => {
            const r: i32 = @bitCast(x.a);
            if (r >= 0 and r < 0xFF) {
                try code.appendSlice(
                    a,
                    &.{ @backingInt(Opcode.byte), @truncate(@as(u32, @bitCast(r))) },
                );
            } else {
                var buf: [5]u8 = undefined;
                buf[0] = @backingInt(Opcode.code_point);
                std.mem.writeInt(i32, buf[1..5], r, ENDIAN);
                try code.appendSlice(a, &buf);
            }
        },
        .class => {
            const op = if (x.flag) Opcode.code_point_class_negated else Opcode.code_point_class;
            try code.appendSlice(a, &.{ @backingInt(op), b.class_index[node] });
        },
        .wildcard => try code.append(a, @backingInt(Opcode.wildcard)),
        .anchor => {
            const op: Opcode = if (x.b != 0)
                (if (x.flag) .assert_begin_line else .assert_end_line)
            else
                (if (x.flag) .assert_start else .assert_end);
            try code.append(a, @backingInt(op));
        },
        .word_boundary => try code.append(
            a,
            @backingInt(
                if (x.flag) Opcode.assert_non_word_boundary else Opcode.assert_word_boundary,
            ),
        ),
        .group => {
            if (x.flag and emit_saves) {
                const open_slot: u8 = @truncate(if (reverse) 2 * x.b + 1 else 2 * x.b);
                try code.appendSlice(a, &.{ @backingInt(Opcode.save), open_slot });
            }
            try emit_mode(b, x.a, depth + 1, reverse, emit_saves, at_tail);
            if (x.flag and emit_saves) {
                const close_slot: u8 = @truncate(if (reverse) 2 * x.b else 2 * x.b + 1);
                try code.appendSlice(a, &.{ @backingInt(Opcode.save), close_slot });
            }
        },
        .alternation => {
            const at = code.items.len;
            try code.appendNTimes(a, 0, SPLIT_SIZE);
            try emit_mode(b, x.a, depth + 1, reverse, emit_saves, at_tail);
            const left_len: i64 = @intCast(code.items.len - at - SPLIT_SIZE);
            code.items[at..][0..SPLIT_SIZE].* = split_bytes(
                SPLIT_SIZE,
                SPLIT_SIZE + left_len + JUMP_SIZE,
            );
            try code.appendSlice(a, &.{ @backingInt(Opcode.jump), 0, 0 });
            const right_at = code.items.len;
            try emit_mode(b, x.b, depth + 1, reverse, emit_saves, at_tail);
            const right_len: i64 = @intCast(code.items.len - right_at);
            std.mem.writeInt(
                i16,
                code.items[right_at - 2 ..][0..2],
                @truncate(right_len + JUMP_SIZE),
                ENDIAN,
            );
        },
        .concat => {
            const items = list(b, node);
            if (!reverse) {
                for (items, 0..) |n, idx| {
                    try emit_mode(b, n, depth + 1, false, emit_saves, at_tail and idx + 1 == items.len);
                    try too_big(code);
                }
            } else {
                var i = items.len;
                while (i > 0) {
                    i -= 1;
                    try emit_mode(b, items[i], depth + 1, true, emit_saves, false);
                    try too_big(code);
                }
            }
        },
        .repeat_zero, .repeat_zero_lazy => {
            const at = code.items.len;
            try code.appendNTimes(a, 0, SPLIT_SIZE);
            try emit_mode(b, x.a, depth + 1, reverse, emit_saves, false);
            const len: i64 = @intCast(code.items.len - at - SPLIT_SIZE);
            code.items[at..][0..SPLIT_SIZE].* = if (x.tag == .repeat_zero)
                split_bytes(SPLIT_SIZE, SPLIT_SIZE + len + JUMP_SIZE)
            else
                split_bytes(SPLIT_SIZE + len + JUMP_SIZE, SPLIT_SIZE);
            try code.append(a, @backingInt(Opcode.jump));
            try put_i16(code, a, -len - SPLIT_SIZE);
        },
        .repeat_one, .repeat_one_lazy => {
            const at = code.items.len;
            try emit_mode(b, x.a, depth + 1, reverse, emit_saves, false);
            const len: i64 = @intCast(code.items.len - at);
            const split = if (x.tag == .repeat_one) split_bytes(-len, SPLIT_SIZE) else split_bytes(
                SPLIT_SIZE,
                -len,
            );
            try code.appendSlice(a, &split);
        },
        .repeat_n => try emit_repeat(b, x, depth + 1, reverse, emit_saves),
        .optional, .optional_lazy => {
            const at = code.items.len;
            try code.appendNTimes(a, 0, SPLIT_SIZE);
            try emit_mode(b, x.a, depth + 1, reverse, emit_saves, at_tail);
            const len: i64 = @intCast(code.items.len - at - SPLIT_SIZE);
            code.items[at..][0..SPLIT_SIZE].* = if (x.tag == .optional) split_bytes(
                SPLIT_SIZE,
                SPLIT_SIZE + len,
            ) else split_bytes(SPLIT_SIZE + len, SPLIT_SIZE);
        },
        .match_all => {
            if (at_tail and b.lookaround_depth == 0 and !reverse) {
                try code.append(a, @backingInt(Opcode.match_all_and_escape));
            } else {
                // `.*$` expanded explicitly inside lookarounds (reversed: `$` then `.*`).
                if (reverse) try code.append(a, @backingInt(Opcode.assert_end));
                var pack: [SPLIT_SIZE + 1 + JUMP_SIZE]u8 = undefined;
                pack[0..SPLIT_SIZE].* = split_bytes(SPLIT_SIZE, SPLIT_SIZE + 1 + JUMP_SIZE);
                pack[SPLIT_SIZE] = @backingInt(Opcode.wildcard);
                pack[SPLIT_SIZE + 1] = @backingInt(Opcode.jump);
                std.mem.writeInt(i16, pack[SPLIT_SIZE + 2 ..][0..2], -1 - SPLIT_SIZE, ENDIAN);
                try code.appendSlice(a, &pack);
                if (!reverse) try code.append(a, @backingInt(Opcode.assert_end));
            }
        },
        .lookaround => try emit_lookaround(b, x, depth + 1, emit_saves),
    }
    try too_big(code);
}

fn emit_lookaround(
    b: *Builder,
    x: Node,
    depth: u32,
    parent_emit_saves: bool,
) Error!void {
    if (b.lookarounds.items.len >= LOOKAROUNDS_MAX) return error.ProgramTooBig;
    if (b.lookaround_depth >= LOOKAROUND_DEPTH_MAX) return error.ProgramTooBig;
    const kind: LookaroundKind = @fromBackingInt(@as(u8, @truncate(x.b)));
    const la_reverse = (kind == .pos_behind or kind == .neg_behind);
    const la_saves = parent_emit_saves and (kind == .pos_ahead or kind == .pos_behind);
    const saved_code = b.code;
    b.code = .empty;
    b.lookaround_depth += 1;
    b.lookaround_max_depth = @max(b.lookaround_max_depth, b.lookaround_depth);
    var sub_code: Code = undefined;
    {
        defer {
            b.lookaround_depth -= 1;
            b.code = saved_code;
        }
        try emit_mode(b, x.a, depth, la_reverse, la_saves, false);
        try b.code.append(b.arena, @backingInt(Opcode.match));
        if (b.code.items.len >= PROGRAM_SIZE_MAX) return error.ProgramTooBig;
        try extend_jumps(b.code.items);
        sub_code = b.code;
    }
    var pc: usize = 0;
    var ops: usize = 0;
    var has_captures = false;
    while (pc < sub_code.items.len) {
        const op: Opcode = @fromBackingInt(sub_code.items[pc]);
        switch (op) {
            .jump => absolute(sub_code.items, pc + 1, pc),
            .split => {
                absolute(sub_code.items, pc + 1, pc);
                absolute(sub_code.items, pc + 3, pc);
            },
            .save => {
                has_captures = true;
                b.lookaround_save_top = @max(b.lookaround_save_top, sub_code.items[pc + 1]);
            },
            .assert_lookaround => {
                if (b.lookarounds.items[sub_code.items[pc + 1]].has_captures) has_captures = true;
            },
            else => {},
        }
        ops += 1;
        pc += op_size(op);
    }
    const la_index: u8 = @intCast(b.lookarounds.items.len);
    try b.lookarounds.append(b.arena, .{
        .kind = kind,
        .code = sub_code.items,
        .ops = ops,
        .has_captures = has_captures,
    });
    try b.code.appendSlice(b.arena, &.{ @backingInt(Opcode.assert_lookaround), la_index });
}

/// The inside is emitted once, moved to a local slice and
/// copied back the times the counts ask; each loop stops at the size limit (an empty inside
/// adds nothing, so the loop stops).
fn emit_repeat(
    b: *Builder,
    x: Node,
    depth: u32,
    reverse: bool,
    emit_saves: bool,
) Error!void {
    const a = b.arena;
    const code = &b.code;
    const start = code.items.len;
    try emit_mode(b, x.a, depth, reverse, emit_saves, false);
    const inside = try a.dupe(u8, code.items[start..]);
    code.items.len = start;
    const len: i64 = @intCast(inside.len);
    const lower = x.lower;
    const upper = x.upper;
    const lazy = x.flag;
    const opt_split = if (lazy)
        split_bytes(SPLIT_SIZE + len, SPLIT_SIZE)
    else
        split_bytes(SPLIT_SIZE, SPLIT_SIZE + len);
    if (lower == upper) { // e{N} => e^N
        try repeat_append(code, a, inside, &.{}, lower);
    } else if (lower == -1 and upper > 0) { // e{,M} => e?^M
        try repeat_append(code, a, inside, &opt_split, upper);
    } else if (lower >= 0 and upper == -1) { // e{N,} => e^N e* (or e*? when lazy)
        try repeat_append(code, a, inside, &.{}, lower);
        const star_split = if (lazy)
            split_bytes(SPLIT_SIZE + len + JUMP_SIZE, SPLIT_SIZE)
        else
            split_bytes(SPLIT_SIZE, SPLIT_SIZE + len + JUMP_SIZE);
        try code.appendSlice(a, &star_split);
        try code.appendSlice(a, inside);
        try code.append(a, @backingInt(Opcode.jump));
        try put_i16(code, a, -len - SPLIT_SIZE);
    } else { // e{N,M} => e^N e?^(M-N) (greedy by default; lazy when `?` follows)
        assert(lower >= 0 and upper > 0);
        try repeat_append(code, a, inside, &.{}, lower);
        try repeat_append(
            code,
            a,
            inside,
            &opt_split,
            upper - lower,
        );
    }
}

fn repeat_append(
    code: *Code,
    a: Allocator,
    inside: []const u8,
    head: []const u8,
    count: i64,
) Error!void {
    if (inside.len + head.len == 0) return;
    var i: i64 = 0;
    while (i < count) : (i += 1) {
        try code.appendSlice(a, head);
        try code.appendSlice(a, inside);
        try too_big(code);
    }
}

fn read_i16(code: []const u8, at: usize) i16 {
    return std.mem.readInt(i16, code[at..][0..2], ENDIAN);
}

/// compile: the program of a tree, its class data copied into arena.
fn compile(b: *Builder, tree: u32) Error!Program {
    const a = b.arena;
    var code: Code = .empty;
    var classes: std.ArrayList(ClassSpan) = .empty;
    if (tree == NONE) {
        if (b.flags.no_capture) {
            try code.append(a, @backingInt(Opcode.match_and_exit));
        } else {
            try code.appendSlice(
                a,
                &.{
                    @backingInt(Opcode.save),
                    0,
                    @backingInt(Opcode.save),
                    1,
                    @backingInt(Opcode.match),
                },
            );
        }
    } else {
        b.class_index = try a.alloc(u8, b.nodes.len);
        try map_all_classes(b, tree, &classes, 0);
        if (classes.items.len >= CLASSES_MAX) return error.BadRegex;
        try emit(b, tree, 0);
        code = b.code;
        try compile_opening(a, &code, b.flags.no_capture);
    }
    if (code.items.len >= PROGRAM_SIZE_MAX) return error.ProgramTooBig;
    try extend_jumps(code.items);
    // relative jumps to absolute ones (the VM depends on this)
    var pc: usize = 0;
    var ops: usize = 0;
    var save_top: usize = 1;
    while (pc < code.items.len) {
        const op: Opcode = @fromBackingInt(code.items[pc]);
        switch (op) {
            .jump => absolute(code.items, pc + 1, pc),
            .split => {
                absolute(code.items, pc + 1, pc);
                absolute(code.items, pc + 3, pc);
            },
            .save => save_top = @max(save_top, code.items[pc + 1]),
            else => {},
        }
        ops += 1;
        pc += op_size(op);
    }
    var code_points: std.ArrayList(i32) = .empty;
    var ranges: std.ArrayList(Range) = .empty;
    const spans = try a.alloc(ClassSpan, classes.items.len);
    for (classes.items, spans) |c, *s| {
        s.* = .{
            .code_points_start = @intCast(code_points.items.len),
            .code_points_len = c.code_points_len,
            .ranges_start = @intCast(ranges.items.len),
            .ranges_len = c.ranges_len,
        };
        try code_points.appendSlice(
            a,
            b.code_points.items[c.code_points_start..][0..c.code_points_len],
        );
        try ranges.appendSlice(a, b.ranges.items[c.ranges_start..][0..c.ranges_len]);
    }
    var lookaround_max_code: usize = 0;
    var lookaround_max_ops: usize = 0;
    for (b.lookarounds.items) |la| {
        lookaround_max_code = @max(lookaround_max_code, la.code.len);
        lookaround_max_ops = @max(lookaround_max_ops, la.ops);
    }
    save_top = @max(save_top, b.lookaround_save_top);
    var has_named = false;
    for (b.group_names) |nm| {
        if (nm != null) {
            has_named = true;
            break;
        }
    }
    var program: Program = .{
        .code = code.items,
        .class_code_points = code_points.items,
        .class_ranges = ranges.items,
        .classes = spans,
        .ops = ops,
        .save_top = save_top,
        .lookarounds = b.lookarounds.items,
        .lookaround_max_depth = b.lookaround_max_depth,
        .lookaround_max_code = lookaround_max_code,
        .lookaround_max_ops = lookaround_max_ops,
        .group_names = b.group_names,
        .has_named_groups = has_named,
        .no_capture = b.flags.no_capture,
    };
    program.facts = try facts_of(a, &program, b.flags.unicode);
    if (!program.facts.skip.on and tree != NONE) {
        program.facts.multi = try multi_literal_of(a, b, tree, &program, b.flags.unicode);
    }
    program.one_pass = try onepass.compile(a, &program);
    return program;
}

/// Extracts a literal prefix of `node` (at least 1 byte) when every match of `node` must begin
/// with those exact bytes in `unicode` mode. Returns `""` if not a fixed literal prefix.
fn branch_literal_prefix(
    arena: Allocator,
    b: *const Builder,
    node_in: u32,
    unicode: bool,
    depth: u32,
) Allocator.Error![]const u8 {
    if (node_in == NONE or depth > 16) return "";
    const x = b.nodes.get(node_in);
    switch (x.tag) {
        .group => return branch_literal_prefix(arena, b, x.a, unicode, depth + 1),
        .code_point => {
            var buf: std.ArrayList(u8) = .empty;
            if (!append_literal_cp(arena, &buf, @bitCast(x.a), unicode)) return "";
            return buf.items;
        },
        .concat => {
            const items = list(b, node_in);
            if (items.len == 0) return "";
            var buf: std.ArrayList(u8) = .empty;
            for (items) |child| {
                const ct = tag_of(b, child) orelse break;
                if (ct == .code_point) {
                    const r: i32 = @bitCast(b.nodes.items(.a)[child]);
                    if (!append_literal_cp(arena, &buf, r, unicode)) break;
                    if (buf.items.len >= 32) break;
                } else if (buf.items.len == 0 and
                    (ct == .word_boundary or ct == .anchor or ct == .lookaround))
                {
                    // Leading zero-width assertions consume 0 bytes before the literal prefix.
                    continue;
                } else {
                    if (buf.items.len == 0) {
                        return branch_literal_prefix(arena, b, child, unicode, depth + 1);
                    }
                    break;
                }
            }
            return buf.items;
        },
        else => return "",
    }
}

fn append_literal_cp(arena: Allocator, buf: *std.ArrayList(u8), r: i32, unicode: bool) bool {
    if (unicode) {
        if (r == CODE_POINT_ERROR or r < 0) return false;
        var enc: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(@intCast(r), &enc) catch return false;
        buf.appendSlice(arena, enc[0..n]) catch return false;
        return true;
    }
    if (r <= 0 or r > 0xFF) return false;
    buf.append(arena, @intCast(r)) catch return false;
    return true;
}

fn collect_alt_prefixes(
    arena: Allocator,
    b: *const Builder,
    root: u32,
    unicode: bool,
    out: *std.ArrayList([]const u8),
) Allocator.Error!bool {
    if (root == NONE) return false;
    var stack: std.ArrayList(u32) = .empty;
    try stack.append(arena, root);
    var steps: usize = 0;
    // bounded: at most 4 * BIG_LITERALS_MAX AST nodes popped from the explicit stack
    while (stack.items.len > 0) {
        if (steps >= prefilter.BIG_LITERALS_MAX * 4) return false;
        steps += 1;
        const node = stack.pop().?;
        if (node == NONE) return false;
        const x = b.nodes.get(node);
        switch (x.tag) {
            .group => try stack.append(arena, x.a),
            .concat => {
                // Unwrap leading zero-width assertions (e.g. `\b(a|b)\b`, `(?<!fn )\b(a|b)\s*\(`)
                // so the match still begins at the first byte of the alternation branch.
                const items = list(b, node);
                var first_consuming: u32 = NONE;
                for (items) |child| {
                    const ct = tag_of(b, child) orelse break;
                    if (ct == .word_boundary or ct == .anchor or ct == .lookaround) continue;
                    first_consuming = child;
                    break;
                }
                if (first_consuming == NONE) return false;
                const ft = tag_of(b, first_consuming) orelse return false;
                if (ft == .alternation or ft == .group) {
                    try stack.append(arena, first_consuming);
                } else {
                    if (out.items.len >= prefilter.BIG_LITERALS_MAX) return false;
                    const lit = try branch_literal_prefix(arena, b, first_consuming, unicode, 0);
                    if (lit.len == 0) return false;
                    try out.append(arena, lit);
                }
            },
            .alternation => {
                try stack.append(arena, x.b);
                try stack.append(arena, x.a);
            },
            else => {
                if (out.items.len >= prefilter.BIG_LITERALS_MAX) return false;
                const lit = try branch_literal_prefix(arena, b, node, unicode, 0);
                if (lit.len == 0) return false;
                try out.append(arena, lit);
            },
        }
    }
    return out.items.len >= 2;
}

fn multi_literal_of(
    arena: Allocator,
    b: *const Builder,
    tree: u32,
    p: *const Program,
    unicode: bool,
) Allocator.Error!prefilter.MultiLiteral {
    // Only applies when compile_opening emitted the `.*?` prefix:
    // pc 0: split (body, 5), pc 5: wildcard, pc 6: jump 0.
    if (p.code.len < 9) return .{};
    if (p.code[0] != @backingInt(Opcode.split) or
        p.code[5] != @backingInt(Opcode.wildcard) or
        p.code[6] != @backingInt(Opcode.jump)) return .{};
    if (std.mem.readInt(u16, p.code[3..5], ENDIAN) != 5) return .{};
    if (p.facts.prefix.len > 0) return .{};
    var lits: std.ArrayList([]const u8) = .empty;
    if (!try collect_alt_prefixes(arena, b, tree, unicode, &lits)) return .{};
    if (lits.items.len < 2) return .{};
    return prefilter.MultiLiteral.init_alloc(arena, lits.items, false);
}

/// The literal and skip facts of a compiled program (Facts).
fn facts_of(arena: Allocator, p: *const Program, unicode: bool) Allocator.Error!Facts {
    var facts: Facts = .{ .unicode = unicode };
    const code = p.code;
    const op0: Opcode = @fromBackingInt(code[0]);
    switch (op0) {
        .wait_for_byte,
        .wait_for_code_point,
        .wait_for_code_point_class,
        .wait_for_code_point_class_negated,
        => {},
        else => return facts,
    }
    facts.skip = skip_of(p, op0, unicode);
    var pc = op_size(op0);
    if (!p.no_capture) {
        if (code[pc] != @backingInt(Opcode.save) or code[pc + 1] != 0) return facts;
        pc += 2;
    }
    const lit_start_pc = pc;
    var text: std.ArrayList(u8) = .empty;
    // bounded: pc grows each pass
    while (pc < code.len) {
        const op: Opcode = @fromBackingInt(code[pc]);
        const r: i32 = switch (op) {
            .byte => code[pc + 1],
            .code_point => std.mem.readInt(i32, code[pc + 1 ..][0..4], ENDIAN),
            else => break,
        };
        // the code point the run reads at the subject's end (byte mode 0, unicode
        // CODE_POINT_ERROR) and inside a broken code point (CODE_POINT_ERROR) would match
        // there: no fast path
        if (unicode) {
            if (r == CODE_POINT_ERROR or r < 0) return facts;
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(@intCast(r), &buf) catch return facts;
            try text.appendSlice(arena, buf[0..n]);
        } else {
            if (r <= 0 or r > 0xFF) return facts;
            try text.append(arena, @intCast(r));
        }
        pc += op_size(op);
    }
    if (text.items.len >= 2 and
        wait_code_point(code, op0) == first_code_point(code, lit_start_pc))
    {
        facts.prefix = text.items;
    }
    if (text.items.len == 0) return facts;
    if (p.no_capture) {
        if (pc + 1 != code.len or code[pc] != @backingInt(Opcode.match_and_exit)) return facts;
    } else {
        if (pc + 3 != code.len) return facts;
        if (code[pc] != @backingInt(Opcode.save) or code[pc + 1] != 1 or code[pc + 2] != @backingInt(
            Opcode.match,
        )) return facts;
    }
    facts.literal = text.items;
    return facts;
}

/// The code point of an opening wait_for_byte or wait_for_code_point; null for the class waits.
fn wait_code_point(code: []const u8, op0: Opcode) ?i32 {
    return switch (op0) {
        .wait_for_byte => code[1],
        .wait_for_code_point => std.mem.readInt(i32, code[1..5], ENDIAN),
        else => null,
    };
}

/// The code point of the Byte or code_point opcode at pc.
fn first_code_point(code: []const u8, pc: usize) i32 {
    const op: Opcode = @fromBackingInt(code[pc]);
    return switch (op) {
        .byte => code[pc + 1],
        .code_point => std.mem.readInt(i32, code[pc + 1 ..][0..4], ENDIAN),
        else => unreachable,
    };
}

/// The first bytes that can start a position whose code point passes the opening wait op0. In
/// unicode mode a non-ASCII code point counts by every lead byte; continuation bytes are left out
/// (the skip lands only on code point starts).
fn skip_of(p: *const Program, op0: Opcode, unicode: bool) Skip {
    const code = p.code;
    var set: std.bit_set.Static(256) = .empty;
    switch (op0) {
        .wait_for_byte => {
            const b = code[1];
            if (!unicode or b < 0x80) set.set(b) else set.set(0xC0 | (b >> 6));
        },
        .wait_for_code_point => {
            const r = std.mem.readInt(i32, code[1..5], ENDIAN);
            if (r < 0) return .{};
            if (!unicode) {
                if (r <= 0xFF) set.set(@intCast(r));
            } else {
                if (r == CODE_POINT_ERROR) {
                    set.setRangeValue(.{ .start = 0x80, .end = 0x100 }, true);
                } else {
                    var buf: [4]u8 = undefined;
                    _ = std.unicode.utf8Encode(@intCast(r), &buf) catch return .{};
                    set.set(buf[0]);
                }
            }
        },
        .wait_for_code_point_class, .wait_for_code_point_class_negated => {
            const negated = op0 == .wait_for_code_point_class_negated;
            const index = code[1];
            const top: usize = if (unicode) 0x80 else 0x100;
            for (0..top) |x| {
                if (class_has(p, index, @intCast(x)) != negated) set.set(x);
            }
            if (unicode) {
                if (class_has(p, index, CODE_POINT_ERROR) != negated) {
                    set.setRangeValue(.{ .start = 0x80, .end = 0x100 }, true);
                } else if (negated or class_has_non_ascii(p, index)) {
                    set.setRangeValue(.{ .start = 0xC0, .end = 0x100 }, true);
                }
            }
        },
        else => unreachable,
    }
    return prefilter.ByteSet.init(set, prefilter.SKIP_BYTES_MAX);
}

fn class_has_non_ascii(p: *const Program, index: u8) bool {
    const span = p.classes[index];
    for (p.class_code_points[span.code_points_start..][0..span.code_points_len]) |r| {
        if (r >= 0x80) return true;
    }
    for (p.class_ranges[span.ranges_start..][0..span.ranges_len]) |range| {
        if (range.upper >= 0x80) return true;
    }
    return false;
}

fn absolute(code: []u8, at: usize, pc: usize) void {
    const v = std.mem.readInt(u16, code[at..][0..2], ENDIAN);
    std.mem.writeInt(u16, code[at..][0..2], v +% @as(u16, @truncate(pc)), ENDIAN);
}

/// A predictable opening takes a Wait opcode; else the program starts with `.*?`. Then the
/// whole match's Save 0 and Save 1 and Match.
fn compile_opening(a: Allocator, code: *Code, no_capture: bool) Allocator.Error!void {
    var pc_open: usize = 0;
    var prefix = true;
    var pc: usize = 0;
    seek: while (pc < code.items.len) {
        const op: Opcode = @fromBackingInt(code.items[pc]);
        switch (op) {
            .byte, .code_point_class, .code_point_class_negated => {
                const wait: Opcode = switch (op) {
                    .byte => .wait_for_byte,
                    .code_point_class => .wait_for_code_point_class,
                    else => .wait_for_code_point_class_negated,
                };
                try code.insertSlice(a, 0, &.{ @backingInt(wait), code.items[pc + 1] });
                pc_open += 2;
                prefix = false;
                break :seek;
            },
            .code_point => {
                var buf: [5]u8 = undefined;
                buf[0] = @backingInt(Opcode.wait_for_code_point);
                @memcpy(buf[1..5], code.items[pc + 1 .. pc + 5]);
                try code.insertSlice(a, 0, &buf);
                pc_open += 5;
                prefix = false;
                break :seek;
            },
            .save => pc += op_size(op),
            .assert_start => {
                prefix = false;
                break :seek;
            },
            else => break :seek,
        }
    }
    if (prefix) {
        // `.*?`
        var pack: [SPLIT_SIZE + 1 + JUMP_SIZE]u8 = undefined;
        pack[0..SPLIT_SIZE].* = split_bytes(SPLIT_SIZE + 1 + JUMP_SIZE, SPLIT_SIZE);
        pack[SPLIT_SIZE] = @backingInt(Opcode.wildcard);
        pack[SPLIT_SIZE + 1] = @backingInt(Opcode.jump);
        std.mem.writeInt(i16, pack[SPLIT_SIZE + 2 ..][0..2], -1 - SPLIT_SIZE, ENDIAN);
        try code.insertSlice(a, pc_open, &pack);
        pc_open += pack.len;
    }
    if (no_capture) {
        try code.append(a, @backingInt(Opcode.match_and_exit));
    } else {
        try code.insertSlice(a, pc_open, &.{ @backingInt(Opcode.save), 0 });
        try code.appendSlice(a, &.{ @backingInt(Opcode.save), 1, @backingInt(Opcode.match) });
    }
}

/// Jump Extension: a jump to a jump goes to its target. Bounded: passes repeat until
/// none changes anything; a jump cycle fails.
fn extend_jumps(code: []u8) Error!void {
    for (0..PROGRAM_SIZE_MAX) |_| {
        var again = false;
        var pc: usize = 0;
        while (pc < code.len) {
            const op: Opcode = @fromBackingInt(code[pc]);
            switch (op) {
                .jump => again = extend_at(code, pc, pc + 1) or again,
                .split => {
                    again = extend_at(code, pc, pc + 1) or again;
                    again = extend_at(code, pc, pc + 3) or again;
                },
                else => {},
            }
            pc += op_size(op);
        }
        if (!again) return;
    }
    return error.BadRegex;
}

fn extend_at(code: []u8, pc: usize, at: usize) bool {
    const rel = read_i16(code, at);
    const target: usize = @intCast(@as(i64, @intCast(pc)) + rel);
    if (code[target] != @backingInt(Opcode.jump)) return false;
    const next = read_i16(code, target + 1);
    std.mem.writeInt(i16, code[at..][0..2], rel +% next, ENDIAN);
    return true;
}

/// regex.create: parse, optimize and compile pattern into arena.
/// Like `create`, without running the AST optimizer (for differential testing/fuzzing).
pub fn create_unoptimized(arena: Allocator, pattern: []const u8, flags: Flags) Error!Program {
    var b: Builder = .{
        .arena = arena,
        .flags = flags,
        .t = .{ .ignore_whitespace = flags.ignore_whitespace, .src = "" },
    };
    const ast = parse(&b, pattern) catch |e| return switch (e) {
        error.UnexpectedEof => error.BadRegex,
        error.BadRegex => error.BadRegex,
        error.OutOfMemory => error.OutOfMemory,
    };
    return compile(&b, ast);
}

pub fn create(arena: Allocator, pattern: []const u8, flags: Flags) Error!Program {
    var diagnostic: Diagnostic = .{};
    return create_diagnosed(arena, pattern, flags, &diagnostic);
}

/// The syntax tree of a pattern before the optimizer, for an analysis of its literals.
pub const Tree = struct {
    builder: Builder,
    root: u32,

    /// What a node means for the text that it matches. `letter`: an ASCII letter in both cases;
    /// `wide` when it also matches its non-ASCII fold (LONG S, KELVIN SIGN). `repeated`: at
    /// least one time. `other`: no statement.
    pub const View = union(enum) {
        empty,
        byte: u8,
        letter: struct { lower: u8, wide: bool },
        inner: u32,
        repeated: u32,
        concat: []const u32,
        alternation: [2]u32,
        other,
    };

    /// Null when the pattern does not parse.
    pub fn init(arena: Allocator, pattern: []const u8, flags: Flags) Allocator.Error!?Tree {
        var b: Builder = .{
            .arena = arena,
            .flags = flags,
            .t = .{ .ignore_whitespace = flags.ignore_whitespace, .src = "" },
        };
        const root = parse(&b, pattern) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnexpectedEof, error.BadRegex => return null,
        };
        return .{ .builder = b, .root = root };
    }

    pub fn view(tree: *const Tree, node: u32) View {
        if (node == NONE) return .empty;
        const b = &tree.builder;
        const x = b.nodes.get(node);
        return switch (x.tag) {
            .code_point => switch (@as(i32, @bitCast(x.a))) {
                0...0x7F => |r| .{ .byte = @intCast(r) },
                else => .other,
            },
            .class => class_view(b, x),
            .concat => .{ .concat = list(b, node) },
            .alternation => .{ .alternation = .{ x.a, x.b } },
            .repeat_one, .repeat_one_lazy => .{ .repeated = x.a },
            .repeat_n => if (x.lower >= 1) .{ .repeated = x.a } else .other,
            .group => .{ .inner = x.a },
            .anchor, .word_boundary, .lookaround => .empty,
            .wildcard,
            .match_all,
            .repeat_zero,
            .repeat_zero_lazy,
            .optional,
            .optional_lazy,
            => .other,
        };
    }

    fn class_view(b: *const Builder, x: Node) View {
        if (x.flag or x.d != 0) return .other;
        var lower: ?u8 = null;
        var wide = false;
        for (b.code_points.items[x.a..][0..x.b]) |r| {
            const letter: u8 = switch (r) {
                'a'...'z', 'A'...'Z' => std.ascii.toLower(@intCast(r)),
                0x017F => 's',
                0x212A => 'k',
                else => return .other,
            };
            if (r > 0x7F) wide = true;
            if (lower != null and lower.? != letter) return .other;
            lower = letter;
        }
        return .{ .letter = .{ .lower = lower orelse return .other, .wide = wide } };
    }
};

/// create; on error.BadRegex or error.ProgramTooBig, diagnostic holds the reason.
pub fn create_diagnosed(
    arena: Allocator,
    pattern: []const u8,
    flags: Flags,
    diagnostic: *Diagnostic,
) Error!Program {
    var b: Builder = .{
        .arena = arena,
        .flags = flags,
        .t = .{ .ignore_whitespace = flags.ignore_whitespace, .src = "" },
    };
    const ast = parse(&b, pattern) catch |e| {
        diagnostic.* = b.diagnostic;
        return switch (e) {
            error.UnexpectedEof => error.BadRegex,
            error.BadRegex => error.BadRegex,
            error.OutOfMemory => error.OutOfMemory,
        };
    };
    // Past the parse, every failure is a limit of the optimizer or the compiler.
    diagnostic.* = .{ .reason = .too_big };
    const tree = try optimize(&b, ast);
    var prog = try compile(&b, tree);
    prog.ranges_sorted = true;
    return prog;
}

// ---------------------------------------------------------------- virtual machine

pub const Saved = [2 * CAPTURE_GROUPS_MAX]i64;

const Thread = struct { pc: u32, saved: u32 };

/// Reusable VM buffers for one lookaround nesting level.
fn next_gen(busy_gen: []u32, gen: *u32) void {
    gen.* +%= 1;
    if (gen.* == 0) {
        @memset(busy_gen, 0);
        gen.* = 1;
    }
}

const SubMachine = struct {
    busy_gen: []u32,
    gen: u32 = 0,
    threads: []Thread,
    next_threads: []Thread,
    top: usize = 0,
    saves: std.ArrayList(Saved) = .empty,
    stack: std.ArrayList(Thread) = .empty,

    fn init(gpa: Allocator, max_code: usize, max_ops: usize) Allocator.Error!SubMachine {
        const busy_gen = try gpa.alloc(u32, @max(1, max_code));
        errdefer gpa.free(busy_gen);
        @memset(busy_gen, 0);
        const threads = try gpa.alloc(Thread, max_ops + 1);
        errdefer gpa.free(threads);
        const next_threads = try gpa.alloc(Thread, max_ops + 1);
        errdefer gpa.free(next_threads);
        var sub: SubMachine = .{
            .busy_gen = busy_gen,
            .threads = threads,
            .next_threads = next_threads,
        };
        try sub.stack.ensureTotalCapacity(gpa, max_ops + 1);
        return sub;
    }

    fn deinit(sub: *SubMachine, gpa: Allocator) void {
        gpa.free(sub.busy_gen);
        gpa.free(sub.threads);
        gpa.free(sub.next_threads);
        sub.saves.deinit(gpa);
        sub.stack.deinit(gpa);
        sub.* = undefined;
    }
};

/// The VM's buffers, reused across runs of one program. Threads refer to capture arrays by
/// index in saves.
pub const Machine = struct {
    busy_gen: []u32,
    gen: u32 = 0,
    threads: []Thread,
    next_threads: []Thread,
    top: usize = 0,
    saves: std.ArrayList(Saved) = .empty,
    stack: std.ArrayList(Thread) = .empty,
    /// Reusable BitState bounded-backtracker scratch buffers (lazily allocated on first use).
    bt_scratch: bitstate.Scratch = .{},
    /// Preallocated sub-machines, one per lookaround nesting depth (empty when no lookaround).
    sub_machines: []SubMachine = &.{},
    lookaround_cells: usize = 0,
    /// Maximum cells lookaround sub-evaluations may spend in one run.
    lookaround_cell_budget: usize = LOOKAROUND_CELLS_MAX,
    /// The live capture copies when saves was full: reclaim_saves moves them here and swaps.
    saves_live: std.ArrayList(Saved) = .empty,
    /// The capture copies one run may hold at a time.
    save_budget: usize,
    over: bool = false,
    /// The run's subject and position state.
    string_pointer: usize = 0,
    current_code_point: i32 = 0,
    current_code_point_size: u32 = 0,
    next_code_point: i32 = 0,
    next_code_point_size: u32 = 0,

    /// create: buffers for program p; bytes_max bounds the run's memory.
    pub fn init(gpa: Allocator, p: *const Program, bytes_max: usize) Allocator.Error!Machine {
        const words = (p.code.len + 63) / 64;
        const busy_gen = try gpa.alloc(u32, @max(1, p.code.len));
        errdefer gpa.free(busy_gen);
        @memset(busy_gen, 0);
        // max(1, ops - 1) slots are enough; one more slot keeps the bound check plain
        const threads = try gpa.alloc(Thread, p.ops + 1);
        errdefer gpa.free(threads);
        const next_threads = try gpa.alloc(Thread, p.ops + 1);
        errdefer gpa.free(next_threads);
        var sub_machines: []SubMachine = &.{};
        if (p.lookaround_max_depth > 0) {
            sub_machines = try gpa.alloc(SubMachine, p.lookaround_max_depth);
            var inited: usize = 0;
            errdefer {
                for (sub_machines[0..inited]) |*sm| sm.deinit(gpa);
                gpa.free(sub_machines);
            }
            for (sub_machines) |*sm| {
                sm.* = try SubMachine.init(gpa, p.lookaround_max_code, p.lookaround_max_ops);
                inited += 1;
            }
        }
        errdefer {
            for (sub_machines) |*sm| sm.deinit(gpa);
            if (sub_machines.len > 0) gpa.free(sub_machines);
        }
        var m: Machine = .{
            .busy_gen = busy_gen,
            .threads = threads,
            .next_threads = next_threads,
            .sub_machines = sub_machines,
            .save_budget = 0,
        };
        try m.stack.ensureTotalCapacity(gpa, p.ops + 1);
        const fixed = words * 8 + 2 * @max(1, p.ops -| 1) * 16;
        m.save_budget = (bytes_max -| fixed) / @sizeOf(Saved);
        return m;
    }

    pub fn deinit(m: *Machine, gpa: Allocator) void {
        gpa.free(m.busy_gen);
        gpa.free(m.threads);
        gpa.free(m.next_threads);
        for (m.sub_machines) |*sm| sm.deinit(gpa);
        if (m.sub_machines.len > 0) gpa.free(m.sub_machines);
        m.saves.deinit(gpa);
        m.saves_live.deinit(gpa);
        m.stack.deinit(gpa);
        m.bt_scratch.deinit(gpa);
        m.* = undefined;
    }
};

pub const RunResult = struct {
    matched: bool = false,
    saved: Saved = @splat(-1),
    /// The string pointer where the run stopped.
    stop: usize,
    /// Extra cells consumed by lookaround sub-evaluations during the run.
    extra_cells: usize = 0,
};
pub fn is_word_class(r: i32) bool {
    return switch (r) {
        '0'...'9', 'A'...'Z', '_', 'a'...'z' => true,
        else => false,
    };
}

fn class_has(p: *const Program, index: u8, r: i32) bool {
    const span = p.classes[index];
    for (p.class_code_points[span.code_points_start..][0..span.code_points_len]) |x| {
        if (r == x) return true;
    }
    const ranges = p.class_ranges[span.ranges_start..][0..span.ranges_len];
    if (p.ranges_sorted and ranges.len > 8) {
        var lo: usize = 0;
        var hi: usize = ranges.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const range = ranges[mid];
            if (r < range.lower) {
                hi = mid;
            } else if (r > range.upper) {
                lo = mid + 1;
            } else {
                return true;
            }
        }
        return false;
    }
    for (ranges) |range| {
        if (range.lower <= r and r <= range.upper) return true;
    }
    return false;
}

fn push_next(m: *Machine, pc: usize, saved: u32) void {
    assert(m.top < m.next_threads.len);
    m.next_threads[m.top] = .{ .pc = @intCast(pc), .saved = saved };
    m.top += 1;
}

fn new_save(gpa: Allocator, m: *Machine, from: u32) error{ OutOfMemory, Over }!u32 {
    if (m.saves.items.len >= m.save_budget) {
        m.over = true;
        return error.Over;
    }
    const copy = m.saves.items[from];
    try m.saves.append(gpa, copy);
    return @intCast(m.saves.items.len - 1);
}

/// The most capture copies one frame can hold: one for each live thread and one for each opcode
/// the frame passes. A budget under this bound fails the run before it starts, so the fast paths
/// and the plain VM stop at the same limit.
fn frame_saves_max(p: *const Program) usize {
    return 2 * p.ops + 2;
}

/// The capture copies a run collects before reclaim_saves drops the dead ones.
const SAVES_RECLAIM_MIN = 1024;

/// Keeps only the capture copies of the live threads when the next frame could pass the bound:
/// the memory of a run follows the program, not the length of the subject.
fn reclaim_saves(gpa: Allocator, m: *Machine, p: *const Program) Allocator.Error!void {
    const frame_max = frame_saves_max(p);
    assert(m.save_budget >= frame_max);
    const bound = @min(m.save_budget, @max(SAVES_RECLAIM_MIN, 2 * frame_max));
    if (m.saves.items.len + p.ops < bound) return;
    m.saves_live.clearRetainingCapacity();
    try m.saves_live.ensureTotalCapacity(gpa, m.top);
    for (m.threads[0..m.top]) |*t| {
        const kept: u32 = @intCast(m.saves_live.items.len);
        m.saves_live.appendAssumeCapacity(m.saves.items[t.saved]);
        t.saved = kept;
    }
    std.mem.swap(std.ArrayList(Saved), &m.saves, &m.saves_live);
}

/// Decodes the code point immediately preceding byte offset `sp` (`sp > 0`).
fn decode_prev(memory: []const u8, sp: usize, unicode: bool) Decoded {
    assert(sp > 0 and sp <= memory.len);
    if (!unicode) return .{ .r = memory[sp - 1], .size = 1 };
    var start = sp - 1;
    var stepped: usize = 0;
    while (start > 0 and stepped < 3 and (memory[start] & 0xC0) == 0x80) {
        start -= 1;
        stepped += 1;
    }
    const d = decode(memory[start..sp]);
    const span: u32 = @intCast(sp - start);
    if (d.size == span) return d;
    return .{ .r = CODE_POINT_ERROR, .size = 1 };
}

const LookaroundResult = struct {
    matched: bool = false,
    saved: Saved = @splat(-1),
};

fn sub_push_next(sub: *SubMachine, pc: usize, saved: u32) void {
    assert(sub.top < sub.next_threads.len);
    sub.next_threads[sub.top] = .{ .pc = @intCast(pc), .saved = saved };
    sub.top += 1;
}

fn sub_new_save(
    gpa: Allocator,
    m: *Machine,
    sub: *SubMachine,
    from: u32,
) error{ OutOfMemory, Over }!u32 {
    if (sub.saves.items.len >= m.save_budget) {
        m.over = true;
        return error.Over;
    }
    const copy = sub.saves.items[from];
    try sub.saves.append(gpa, copy);
    return @intCast(sub.saves.items.len - 1);
}

fn sub_add_thread(
    gpa: Allocator,
    m: *Machine,
    p: *const Program,
    la: Lookaround,
    sub: *SubMachine,
    memory: []const u8,
    sp: usize,
    left_cp: i32,
    right_cp: i32,
    unicode: bool,
    depth: u8,
    saved_in: u32,
    pc_in: usize,
) error{ OutOfMemory, Over }!void {
    const code = la.code;
    const base = sub.stack.items.len;
    assert(sub.stack.items.len < sub.stack.capacity);
    sub.stack.appendAssumeCapacity(.{ .pc = @intCast(pc_in), .saved = saved_in });
    while (sub.stack.items.len > base) {
        const top = sub.stack.pop().?;
        var pc: usize = top.pc;
        var saved = top.saved;
        resolve: while (true) {
            if (sub.busy_gen[pc] == sub.gen) break :resolve;
            sub.busy_gen[pc] = sub.gen;
            const op: Opcode = @fromBackingInt(code[pc]);
            switch (op) {
                .jump => {
                    pc = std.mem.readInt(u16, code[pc + 1 ..][0..2], ENDIAN);
                    continue :resolve;
                },
                .split => {
                    const x = std.mem.readInt(u16, code[pc + 1 ..][0..2], ENDIAN);
                    const y = std.mem.readInt(u16, code[pc + 3 ..][0..2], ENDIAN);
                    assert(sub.stack.items.len < sub.stack.capacity);
                    sub.stack.appendAssumeCapacity(.{ .pc = y, .saved = saved });
                    pc = x;
                    continue :resolve;
                },
                .save => {
                    saved = try sub_new_save(gpa, m, sub, saved);
                    sub.saves.items[saved][code[pc + 1]] = @intCast(sp);
                    pc += 2;
                    continue :resolve;
                },
                .assert_start => if (sp == 0) {
                    pc += 1;
                    continue :resolve;
                },
                .assert_end => if (sp == memory.len) {
                    pc += 1;
                    continue :resolve;
                },
                .assert_begin_line => if (sp == 0 or memory[sp - 1] == '\n') {
                    pc += 1;
                    continue :resolve;
                },
                .assert_end_line => if (sp == memory.len or memory[sp] == '\n') {
                    pc += 1;
                    continue :resolve;
                },
                .assert_word_boundary, .assert_non_word_boundary => {
                    const left = sp > 0 and is_word_class(left_cp);
                    const right = sp < memory.len and is_word_class(right_cp);
                    if ((left != right) == (op == .assert_word_boundary)) {
                        pc += 1;
                        continue :resolve;
                    }
                },
                .assert_lookaround => {
                    const nested_idx = code[pc + 1];
                    const nested = p.lookarounds[nested_idx];
                    const res = try eval_lookaround(
                        gpa,
                        m,
                        p,
                        memory,
                        sp,
                        unicode,
                        nested_idx,
                        depth + 1,
                    );
                    const want = (nested.kind == .pos_ahead or nested.kind == .pos_behind);
                    if (res.matched == want) {
                        if (want) {
                            var has_cap = false;
                            for (2..p.save_top + 1) |k| {
                                if (res.saved[k] >= 0) {
                                    has_cap = true;
                                    break;
                                }
                            }
                            if (has_cap) {
                                saved = try sub_new_save(gpa, m, sub, saved);
                                for (2..p.save_top + 1) |k| {
                                    if (res.saved[k] >= 0) sub.saves.items[saved][k] = res.saved[k];
                                }
                            }
                        }
                        pc += 2;
                        continue :resolve;
                    }
                },
                else => sub_push_next(sub, pc, saved),
            }
            break :resolve;
        }
    }
}

fn eval_lookaround(
    gpa: Allocator,
    m: *Machine,
    p: *const Program,
    memory: []const u8,
    sp: usize,
    unicode: bool,
    la_index: u8,
    depth: u8,
) error{ OutOfMemory, Over }!LookaroundResult {
    assert(depth < m.sub_machines.len);
    assert(sp <= memory.len);
    const la = p.lookarounds[la_index];
    const sub = &m.sub_machines[depth];
    const code = la.code;
    const backward = (la.kind == .pos_behind or la.kind == .neg_behind);
    sub.saves.clearRetainingCapacity();
    sub.stack.clearRetainingCapacity();
    sub.top = 0;
    next_gen(sub.busy_gen, &sub.gen);
    try sub.saves.append(gpa, @splat(-1));
    const init_left = if (sp > 0) decode_prev(memory, sp, unicode).r else 0;
    const init_right = if (sp < memory.len) decode_at(memory, sp, unicode).r else 0;
    try sub_add_thread(
        gpa,
        m,
        p,
        la,
        sub,
        memory,
        sp,
        init_left,
        init_right,
        unicode,
        depth,
        0,
        0,
    );
    std.mem.swap([]Thread, &sub.threads, &sub.next_threads);
    var res: LookaroundResult = .{};
    var cur_sp = sp;
    // bounded: cur_sp moves monotonically toward memory.len (ahead) or 0 (behind)
    while (sub.top > 0) {
        m.lookaround_cells += la.ops;
        if (m.lookaround_cells > m.lookaround_cell_budget) {
            m.over = true;
            return error.Over;
        }
        next_gen(sub.busy_gen, &sub.gen);
        const count = sub.top;
        sub.top = 0;
        if (!backward) {
            const at_end = (cur_sp >= memory.len);
            const cur = if (!at_end) decode_at(memory, cur_sp, unicode) else Decoded{
                .r = 0,
                .size = 0,
            };
            const next_sp = cur_sp + cur.size;
            const next_right = if (!at_end and next_sp < memory.len)
                decode_at(memory, next_sp, unicode).r
            else
                0;
            for (sub.threads[0..count]) |t| {
                const pc: usize = t.pc;
                const op: Opcode = @fromBackingInt(code[pc]);
                if (op == .match) {
                    res = .{ .matched = true, .saved = sub.saves.items[t.saved] };
                    if (!la.has_captures) return res;
                    break;
                }
                if (at_end) continue;
                const matched_cp = switch (op) {
                    .byte => cur.r == code[pc + 1],
                    .code_point => cur.r == std.mem.readInt(i32, code[pc + 1 ..][0..4], ENDIAN),
                    .code_point_class => class_has(p, code[pc + 1], cur.r),
                    .code_point_class_negated => !class_has(p, code[pc + 1], cur.r),
                    .wildcard => true,
                    else => unreachable,
                };
                if (matched_cp) {
                    try sub_add_thread(
                        gpa,
                        m,
                        p,
                        la,
                        sub,
                        memory,
                        next_sp,
                        cur.r,
                        next_right,
                        unicode,
                        depth,
                        t.saved,
                        pc + op_size(op),
                    );
                }
            }
            std.mem.swap([]Thread, &sub.threads, &sub.next_threads);
            if (at_end) break;
            assert(cur.size > 0);
            cur_sp = next_sp;
        } else {
            const at_start = (cur_sp == 0);
            const prev = if (!at_start) decode_prev(memory, cur_sp, unicode) else Decoded{
                .r = 0,
                .size = 0,
            };
            const next_sp = cur_sp - prev.size;
            const next_left = if (!at_start and next_sp > 0)
                decode_prev(memory, next_sp, unicode).r
            else
                0;
            for (sub.threads[0..count]) |t| {
                const pc: usize = t.pc;
                const op: Opcode = @fromBackingInt(code[pc]);
                if (op == .match) {
                    res = .{ .matched = true, .saved = sub.saves.items[t.saved] };
                    if (!la.has_captures) return res;
                    break;
                }
                if (at_start) continue;
                const matched_cp = switch (op) {
                    .byte => prev.r == code[pc + 1],
                    .code_point => prev.r == std.mem.readInt(i32, code[pc + 1 ..][0..4], ENDIAN),
                    .code_point_class => class_has(p, code[pc + 1], prev.r),
                    .code_point_class_negated => !class_has(p, code[pc + 1], prev.r),
                    .wildcard => true,
                    else => unreachable,
                };
                if (matched_cp) {
                    try sub_add_thread(
                        gpa,
                        m,
                        p,
                        la,
                        sub,
                        memory,
                        next_sp,
                        next_left,
                        prev.r,
                        unicode,
                        depth,
                        t.saved,
                        pc + op_size(op),
                    );
                }
            }
            std.mem.swap([]Thread, &sub.threads, &sub.next_threads);
            if (at_start) break;
            assert(prev.size > 0);
            cur_sp = next_sp;
        }
    }
    return res;
}

/// add_thread: follows jumps, splits, saves and assertions from pc; the threads that wait on
/// a code point go to next_threads. The first branch of a split goes first (an explicit
/// stack, no recursion).
fn add_thread(
    gpa: Allocator,
    m: *Machine,
    p: *const Program,
    memory: []const u8,
    unicode: bool,
    saved_in: u32,
    pc_in: usize,
) error{ OutOfMemory, Over }!void {
    const code = p.code;
    const len = memory.len;
    const base = m.stack.items.len;
    m.stack.appendAssumeCapacity(.{ .pc = @intCast(pc_in), .saved = saved_in });
    // bounded: each pc is taken once per step (the busy map)
    while (m.stack.items.len > base) {
        const top = m.stack.pop().?;
        var pc: usize = top.pc;
        var saved = top.saved;
        // bounded: each pass marks a new pc in the busy map or ends
        resolve: while (true) {
            if (m.busy_gen[pc] == m.gen) break :resolve;
            m.busy_gen[pc] = m.gen;
            const sp = m.string_pointer + m.current_code_point_size;
            const op: Opcode = @fromBackingInt(code[pc]);
            switch (op) {
                .jump => {
                    pc = std.mem.readInt(u16, code[pc + 1 ..][0..2], ENDIAN);
                    continue :resolve;
                },
                .split => {
                    const x = std.mem.readInt(u16, code[pc + 1 ..][0..2], ENDIAN);
                    const y = std.mem.readInt(u16, code[pc + 3 ..][0..2], ENDIAN);
                    assert(m.stack.items.len < m.stack.capacity);
                    m.stack.appendAssumeCapacity(.{ .pc = y, .saved = saved });
                    pc = x;
                    continue :resolve;
                },
                .save => {
                    saved = try new_save(gpa, m, saved);
                    m.saves.items[saved][code[pc + 1]] = @intCast(sp);
                    pc += 2;
                    continue :resolve;
                },
                .assert_start => if (sp == 0) {
                    pc += 1;
                    continue :resolve;
                },
                .assert_end => if (sp == len) {
                    pc += 1;
                    continue :resolve;
                },
                .assert_begin_line => if (sp == 0 or memory[sp - 1] == '\n') {
                    pc += 1;
                    continue :resolve;
                },
                .assert_end_line => if (sp == len or memory[sp] == '\n') {
                    pc += 1;
                    continue :resolve;
                },
                .assert_word_boundary, .assert_non_word_boundary => {
                    const left = sp > 0 and is_word_class(m.current_code_point);
                    const right = sp < len and is_word_class(m.next_code_point);
                    if ((left != right) == (op == .assert_word_boundary)) {
                        pc += 1;
                        continue :resolve;
                    }
                },
                .assert_lookaround => {
                    const la_idx = code[pc + 1];
                    const la = p.lookarounds[la_idx];
                    const res = try eval_lookaround(gpa, m, p, memory, sp, unicode, la_idx, 0);
                    const want = (la.kind == .pos_ahead or la.kind == .pos_behind);
                    if (res.matched == want) {
                        if (want) {
                            var has_cap = false;
                            for (2..p.save_top + 1) |k| {
                                if (res.saved[k] >= 0) {
                                    has_cap = true;
                                    break;
                                }
                            }
                            if (has_cap) {
                                saved = try new_save(gpa, m, saved);
                                for (2..p.save_top + 1) |k| {
                                    if (res.saved[k] >= 0) m.saves.items[saved][k] = res.saved[k];
                                }
                            }
                        }
                        pc += 2;
                        continue :resolve;
                    }
                },
                .wait_for_byte,
                .wait_for_code_point,
                .wait_for_code_point_class,
                .wait_for_code_point_class_negated,
                => {
                    if (sp < len and wait_passes(p, op, pc, m.next_code_point)) {
                        assert(m.stack.items.len < m.stack.capacity);
                        // add_thread runs before the wait thread is queued
                        try add_thread_nested(gpa, m, p, memory, unicode, saved, pc + op_size(op));
                    }
                    push_next(m, pc, saved);
                },
                else => push_next(m, pc, saved),
            }
            break :resolve;
        }
    }
}

/// A nested add_thread (from a wait opcode): the same walk on the shared stack.
fn add_thread_nested(
    gpa: Allocator,
    m: *Machine,
    p: *const Program,
    memory: []const u8,
    unicode: bool,
    saved: u32,
    pc: usize,
) error{ OutOfMemory, Over }!void {
    return add_thread(gpa, m, p, memory, unicode, saved, pc);
}

fn wait_passes(p: *const Program, op: Opcode, pc: usize, r: i32) bool {
    const code = p.code;
    return switch (op) {
        .wait_for_byte => r == code[pc + 1],
        .wait_for_code_point => r == std.mem.readInt(i32, code[pc + 1 ..][0..4], ENDIAN),
        .wait_for_code_point_class => class_has(p, code[pc + 1], r),
        .wait_for_code_point_class_negated => !class_has(p, code[pc + 1], r),
        else => unreachable,
    };
}

fn decode_at(memory: []const u8, at: usize, unicode: bool) Decoded {
    if (unicode) return decode(memory[@min(at, memory.len)..]);
    if (at < memory.len) return .{ .r = memory[at], .size = 1 };
    return .{ .r = 0, .size = 0 };
}
/// run: the leftmost-first match from pos in memory; the run stops at the first frame with
/// no thread or at the end. error.Over: past the memory budget.
/// A pure literal program takes a substring search; the others run the Pike VM, which skips
/// the frames where only the opening wait thread lives and cannot start a match.
/// Plain Pike VM without literal/prefix/skip fast paths (differential oracle).
pub fn run_plain(
    gpa: Allocator,
    m: *Machine,
    p: *const Program,
    memory: []const u8,
    pos: usize,
    unicode: bool,
) error{ OutOfMemory, Over }!RunResult {
    assert(p.facts.unicode == unicode);
    return run_pike(gpa, m, p, memory, pos, unicode, false);
}

pub fn run(
    gpa: Allocator,
    m: *Machine,
    p: *const Program,
    memory: []const u8,
    pos: usize,
    unicode: bool,
) error{ OutOfMemory, Over }!RunResult {
    assert(p.facts.unicode == unicode);
    try check_budget(m, p);
    if (p.facts.literal.len > 0) return run_literal(p, memory, pos);
    if (pos == 0) {
        if (p.one_pass) |*op| {
            if (onepass.run(op, p.no_capture, memory)) |r| return r;
        }
    }
    if (bitstate.eligible(p, memory.len, pos)) {
        if (try bitstate.run(gpa, &m.bt_scratch, p, memory, pos, unicode)) |r| return r;
    }
    return run_pike(gpa, m, p, memory, pos, unicode, true);
}

fn check_budget(m: *Machine, p: *const Program) error{Over}!void {
    m.over = m.save_budget < frame_saves_max(p);
    if (m.over) return error.Over;
}

/// Exported helpers for `bitstate.zig` and `onepass.zig`.
pub fn op_size_of(op: Opcode) usize {
    return op_size(op);
}
pub fn class_has_cp(p: *const Program, index: u8, r: i32) bool {
    return class_has(p, index, r);
}
pub fn wait_passes_cp(p: *const Program, op: Opcode, pc: usize, r: i32) bool {
    return wait_passes(p, op, pc, r);
}
pub fn decode_at_cp(memory: []const u8, at: usize, unicode: bool) Decoded {
    return decode_at(memory, at, unicode);
}
pub fn decode_prev_cp(memory: []const u8, at: usize, unicode: bool) i32 {
    return decode_prev(memory, at, unicode).r;
}
pub fn escape_at(p: *const Program, pc_in: usize, saved_in: Saved, len: usize) ?Saved {
    return escape(p, pc_in, saved_in, len);
}
/// The Pike VM. skip: move past the frames where only the opening wait thread lives and the
/// next code point cannot pass it (false: every frame, the reference of the tests).
fn run_pike(
    gpa: Allocator,
    m: *Machine,
    p: *const Program,
    memory: []const u8,
    pos: usize,
    unicode: bool,
    comptime skip: bool,
) error{ OutOfMemory, Over }!RunResult {
    assert(pos <= memory.len);
    var result: RunResult = .{ .stop = pos };
    m.saves.clearRetainingCapacity();
    m.stack.clearRetainingCapacity();
    m.lookaround_cells = 0;
    try check_budget(m, p);
    m.top = 0;
    m.string_pointer = pos;
    m.current_code_point = if (pos == 0) 0 else decode_prev(memory, pos, unicode).r;
    m.current_code_point_size = 0;
    m.next_code_point = 0;
    m.next_code_point_size = 0;
    if (unicode) {
        const d = decode(memory[pos..]);
        m.next_code_point = d.r;
        m.next_code_point_size = d.size;
    } else if (pos < memory.len) {
        m.next_code_point = memory[pos];
        m.next_code_point_size = 1;
    }
    next_gen(m.busy_gen, &m.gen);
    try m.saves.append(gpa, @splat(-1));
    try add_thread(gpa, m, p, memory, unicode, 0, 0);
    std.mem.swap([]Thread, &m.threads, &m.next_threads);
    const code = p.code;
    // bounded: one frame per code point of the subject
    while (true) {
        if (skip and p.facts.skip.on and m.top == 1 and m.threads[0].pc == 0) {
            skip_quiet_frames(m, p, memory, unicode);
        } else if (skip and p.facts.multi.enabled and m.top == 1 and m.threads[0].pc == 5) {
            skip_quiet_frames_multi(m, p, memory, unicode);
        }
        try reclaim_saves(gpa, m, p);
        next_gen(m.busy_gen, &m.gen);
        assert(m.string_pointer <= memory.len);
        const current = m.next_code_point;
        m.current_code_point = current;
        m.current_code_point_size = m.next_code_point_size;
        const next = if (unicode)
            decode(memory[@min(m.string_pointer + m.current_code_point_size, memory.len)..])
        else
            decode_at(memory, m.string_pointer + 1, false);
        m.next_code_point = next.r;
        m.next_code_point_size = next.size;
        const count = m.top;
        m.top = 0;
        threads: for (m.threads[0..count]) |t| {
            const pc: usize = t.pc;
            const op: Opcode = @fromBackingInt(code[pc]);
            switch (op) {
                .match => {
                    result.matched = true;
                    result.saved = m.saves.items[t.saved];
                    break :threads;
                },
                .match_and_exit => {
                    result.matched = true;
                    result.stop = m.string_pointer;
                    result.extra_cells = m.lookaround_cells;
                    return result;
                },
                .byte => if (m.string_pointer < memory.len and current == code[pc + 1]) try add_thread(
                    gpa,
                    m,
                    p,
                    memory,
                    unicode,
                    t.saved,
                    pc + 2,
                ),
                .code_point => if (m.string_pointer < memory.len and current == std.mem.readInt(
                    i32,
                    code[pc + 1 ..][0..4],
                    ENDIAN,
                )) try add_thread(gpa, m, p, memory, unicode, t.saved, pc + 5),
                .code_point_class => if (m.string_pointer < memory.len and class_has(
                    p,
                    code[pc + 1],
                    current,
                )) try add_thread(
                    gpa,
                    m,
                    p,
                    memory,
                    unicode,
                    t.saved,
                    pc + 2,
                ),
                .code_point_class_negated => if (m.string_pointer < memory.len and !class_has(
                    p,
                    code[pc + 1],
                    current,
                )) try add_thread(gpa, m, p, memory, unicode, t.saved, pc + 2),
                .wildcard => if (m.string_pointer < memory.len) try add_thread(
                    gpa,
                    m,
                    p,
                    memory,
                    unicode,
                    t.saved,
                    pc + 1,
                ),
                .wait_for_byte,
                .wait_for_code_point,
                .wait_for_code_point_class,
                .wait_for_code_point_class_negated,
                => {
                    const next_sp = m.string_pointer + m.current_code_point_size;
                    if (next_sp < memory.len and wait_passes(p, op, pc, m.next_code_point)) try add_thread(
                        gpa,
                        m,
                        p,
                        memory,
                        unicode,
                        t.saved,
                        pc + op_size(op),
                    );
                    if (m.busy_gen[pc] != m.gen) {
                        m.busy_gen[pc] = m.gen;
                        push_next(m, pc, t.saved);
                    }
                },
                .match_all_and_escape => {
                    if (m.top == 0) {
                        if (escape(p, pc + 1, m.saves.items[t.saved], memory.len)) |saved| {
                            result.matched = true;
                            result.saved = saved;
                            result.stop = m.string_pointer;
                            result.extra_cells = m.lookaround_cells;
                            return result;
                        }
                    } else if (m.string_pointer == memory.len) {
                        if (escape(p, pc + 1, m.saves.items[t.saved], memory.len)) |saved| {
                            result.matched = true;
                            result.saved = saved;
                            break :threads;
                        }
                    } else {
                        if (m.busy_gen[pc] != m.gen) {
                            m.busy_gen[pc] = m.gen;
                            push_next(m, pc, t.saved);
                        }
                    }
                },
                else => unreachable, // add_thread never queues these
            }
        }
        std.mem.swap([]Thread, &m.threads, &m.next_threads);
        if (m.string_pointer == memory.len or m.top == 0) break;
        m.string_pointer += m.current_code_point_size;
    }
    result.stop = m.string_pointer;
    result.extra_cells = m.lookaround_cells;
    return result;
}

/// Only the opening wait thread lives, at the frame on string_pointer (its next code point already
/// read). A frame whose next code point cannot pass the wait only re-queues the wait, so the run
/// moves to the frame before the next position whose first byte is in the skip set (or before
/// the end). In unicode mode the frame must be on a code point start: then every later frame is.
/// With a prefix the run moves to the next position that starts with it.
fn skip_quiet_frames(
    m: *Machine,
    p: *const Program,
    memory: []const u8,
    unicode: bool,
) void {
    const at = m.string_pointer;
    if (at + 1 >= memory.len) return;
    if (unicode and is_continuation(memory[at])) return;
    const q = if (p.facts.prefix.len > 0) skip_to_prefix(p, memory, at + 1) else skip_find(
        &p.facts.skip,
        memory,
        at + 1,
    ) orelse memory.len;
    assert(q > at);
    var r = q - 1;
    if (unicode) {
        // bounded: memory[at] is a code point start and r >= at
        while (is_continuation(memory[r])) r -= 1;
        var d = decode_at(memory, r, true);
        while (r + d.size < q) {
            r += d.size;
            d = decode_at(memory, r, true);
        }
        if (r <= at or r + d.size != q) return;
        m.string_pointer = r;
        m.next_code_point = d.r;
        m.next_code_point_size = d.size;
        return;
    }
    if (r <= at) return;
    const d = decode_at(memory, r, false);
    assert(r + d.size == q);
    m.string_pointer = r;
    m.next_code_point = d.r;
    m.next_code_point_size = d.size;
}

/// Only the opening `.*?` wildcard thread (pc 5) lives; move to the frame before the next
/// position where any branch literal of `p.facts.multi` can start.
fn skip_quiet_frames_multi(
    m: *Machine,
    p: *const Program,
    memory: []const u8,
    unicode: bool,
) void {
    const at = m.string_pointer;
    if (at + 1 >= memory.len) return;
    if (unicode and is_continuation(memory[at])) return;
    const q = p.facts.multi.find(memory, at + 1) orelse memory.len;
    assert(q > at);
    var r = q - 1;
    if (unicode) {
        while (is_continuation(memory[r])) r -= 1;
        var d = decode_at(memory, r, true);
        while (r + d.size < q) {
            r += d.size;
            d = decode_at(memory, r, true);
        }
        if (r <= at or r + d.size != q) return;
        m.string_pointer = r;
        m.next_code_point = d.r;
        m.next_code_point_size = d.size;
        return;
    }
    if (r <= at) return;
    const d = decode_at(memory, r, false);
    assert(r + d.size == q);
    m.string_pointer = r;
    m.next_code_point = d.r;
    m.next_code_point_size = d.size;
}
/// The first position >= from that starts with the prefix (memory.len: none).
fn skip_to_prefix(p: *const Program, memory: []const u8, from: usize) usize {
    const prefix = p.facts.prefix;
    var i = from;
    // bounded: i grows each pass
    while (skip_find(&p.facts.skip, memory, i)) |s| {
        if (std.mem.startsWith(u8, memory[s..], prefix)) return s;
        i = s + 1;
    }
    return memory.len;
}

fn is_continuation(c: u8) bool {
    return c & 0xC0 == 0x80;
}

const VECTOR_LANES = std.simd.suggestVectorLength(u8) orelse 0;
/// The vector scans read a lane mask with bit k for byte k: little-ENDIAN targets only.
const USE_VECTORS = VECTOR_LANES >= 8 and ENDIAN == .little;
const Lanes = @Vector(@max(VECTOR_LANES, 1), u8);
const LaneMask = @Int(.unsigned, @max(VECTOR_LANES, 1));

/// The first index >= from of a byte in the skip set.
fn skip_find(skip: *const Skip, hay: []const u8, from: usize) ?usize {
    return skip.find(hay, from);
}

/// The first index >= from of needle in hay: a vector test of its first and last byte, then a
/// compare of the bytes between.
fn find_literal(hay: []const u8, from: usize, needle: []const u8) ?usize {
    assert(needle.len > 0);
    if (hay.len < needle.len or from > hay.len - needle.len) return null;
    if (needle.len == 1) return std.mem.findScalarPos(u8, hay, from, needle[0]);
    const last = needle.len - 1;
    var i = from;
    if (USE_VECTORS) {
        const first: Lanes = @splat(needle[0]);
        const tail: Lanes = @splat(needle[last]);
        // bounded: i grows by a vector each pass
        while (i + last + VECTOR_LANES <= hay.len) : (i += VECTOR_LANES) {
            const a: Lanes = hay[i..][0..VECTOR_LANES].*;
            const b: Lanes = hay[i + last ..][0..VECTOR_LANES].*;
            var mask = @as(LaneMask, @bitCast(a == first)) & @as(LaneMask, @bitCast(b == tail));
            // bounded: one bit cleared each pass
            while (mask != 0) : (mask &= mask - 1) {
                const at = i + @ctz(mask);
                if (std.mem.eql(u8, hay[at + 1 .. at + last], needle[1..last])) return at;
            }
        }
    }
    while (i + needle.len <= hay.len) : (i += 1) {
        if (hay[i] == needle[0] and std.mem.eql(
            u8,
            hay[i + 1 .. i + needle.len],
            needle[1..],
        )) return i;
    }
    return null;
}

/// A pure literal program without the VM. In the VM's run the match is the first thread of its
/// frame, so the run stops at the match end; with no match the wait thread lives to the end.
fn run_literal(p: *const Program, memory: []const u8, pos: usize) RunResult {
    assert(pos <= memory.len);
    const literal = p.facts.literal;
    var result: RunResult = .{ .stop = memory.len };
    if (find_literal(memory, pos, literal)) |a| {
        result.matched = true;
        if (!p.no_capture) {
            result.saved[0] = @intCast(a);
            result.saved[1] = @intCast(a + literal.len);
        }
        result.stop = a + literal.len;
    }
    return result;
}

/// Match_All_And_Escape: walks to the end of the program, each Save on the way at the end of
/// the subject; null when another opcode is on the way (`a(.*$)b`: no match).
fn escape(p: *const Program, pc_in: usize, saved_in: Saved, len: usize) ?Saved {
    var saved = saved_in;
    var pc = pc_in;
    const code = p.code;
    // bounded: jumps only go forward from here, to the end of the program
    for (0..code.len + 1) |_| {
        const op: Opcode = @fromBackingInt(code[pc]);
        switch (op) {
            .match, .match_and_exit => return saved,
            .jump => pc = std.mem.readInt(u16, code[pc + 1 ..][0..2], ENDIAN),
            .save => {
                saved[code[pc + 1]] = @intCast(len);
                pc += 2;
            },
            .match_all_and_escape => pc += 1,
            else => return null,
        }
    }
    return null;
}

const testing = std.testing;

fn find(pattern: []const u8, s: []const u8) !?[2]i64 {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const p = try create(arena.allocator(), pattern, .{});
    var m = try Machine.init(testing.allocator, &p, 1 << 20);
    defer m.deinit(testing.allocator);
    const r = try run(testing.allocator, &m, &p, s, 0, true);
    if (!r.matched) return null;
    return .{ r.saved[0], r.saved[1] };
}

test "the Pike VM finds leftmost-first matches" {
    // Method: compile small patterns and compare the whole-match spans.
    try testing.expectEqual(@as(?[2]i64, .{ 4, 8 }), try find("w+o?r", "the wwor"));
    try testing.expectEqual(@as(?[2]i64, .{ 0, 3 }), try find("a.c", "abcabc"));
    try testing.expectEqual(@as(?[2]i64, .{ 2, 5 }), try find("\\d+", "ab123c"));
    try testing.expectEqual(@as(?[2]i64, .{ 0, 1 }), try find("a*?b|a", "a"));
    try testing.expectEqual(@as(?[2]i64, .{ 3, 6 }), try find("x.*$", "abcxyz"));
    try testing.expectEqual(@as(?[2]i64, null), try find("^b", "ab"));
    try testing.expectEqual(@as(?[2]i64, .{ 0, 0 }), try find("", "ab"));
}

test "bad patterns fail to compile with the reason and the byte where the parse stops" {
    // Method: each pattern breaks one parser rule.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const Case = struct { pattern: []const u8, reason: Reason, at: u32 };
    for ([_]Case{
        .{ .pattern = "(a", .reason = .expected_token, .at = 2 },
        .{ .pattern = "()", .reason = .expected_token, .at = 2 },
        .{ .pattern = "a{0}", .reason = .invalid_repetition, .at = 1 },
        .{ .pattern = "a{2,1}", .reason = .invalid_repetition, .at = 1 },
        .{ .pattern = "a{x}", .reason = .invalid_repetition, .at = 1 },
        .{ .pattern = "[a", .reason = .unexpected_eof, .at = 0 },
        .{ .pattern = "a(", .reason = .unexpected_eof, .at = 2 },
        .{ .pattern = "*a", .reason = .invalid_token, .at = 0 },
        .{ .pattern = "a\xff", .reason = .invalid_unicode, .at = 1 },
        .{
            .pattern = "(a)(a)(a)(a)(a)(a)(a)(a)(a)(a)(a)" ++
                "(a)(a)(a)(a)(a)(a)(a)(a)(a)(a)(a)" ++
                "(a)(a)(a)(a)(a)(a)(a)(a)(a)(a)(a)",
            .reason = .too_many_capture_groups,
            .at = 3 * 32,
        },
    }) |case| {
        var diagnostic: Diagnostic = .{};
        try testing.expectError(
            error.BadRegex,
            create_diagnosed(arena.allocator(), case.pattern, .{}, &diagnostic),
        );
        try testing.expectEqual(case.reason, diagnostic.reason);
        try testing.expectEqual(case.at, diagnostic.at);
    }
    var diagnostic: Diagnostic = .{};
    try testing.expectError(
        error.ProgramTooBig,
        create_diagnosed(arena.allocator(), "a{40000}", .{}, &diagnostic),
    );
    try testing.expectEqual(Reason.too_big, diagnostic.reason);
}

/// A builder with one wildcard node, for the depth limit tests.
fn test_builder(arena: Allocator) Allocator.Error!struct { Builder, u32 } {
    var b: Builder = .{
        .arena = arena,
        .flags = .{},
        .t = .{ .ignore_whitespace = false, .src = "" },
    };
    const node = try add(&b, .{ .tag = .wildcard });
    return .{ b, node };
}

test "the class map stops at the tree depth limit" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var b, const node = try test_builder(arena.allocator());
    b.class_index = try arena.allocator().alloc(u8, b.nodes.len);
    var classes: std.ArrayList(ClassSpan) = .empty;
    try map_all_classes(&b, node, &classes, TREE_DEPTH_MAX);
    const deeper = map_all_classes(&b, node, &classes, TREE_DEPTH_MAX + 1);
    try testing.expectError(error.ProgramTooBig, deeper);
}

test "emit stops at the tree depth limit" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var b, const node = try test_builder(arena.allocator());
    try emit(&b, node, TREE_DEPTH_MAX);
    try testing.expectError(error.ProgramTooBig, emit(&b, node, TREE_DEPTH_MAX + 1));
}

/// regex.zig's compile: byte mode compiles each pattern byte as its code point.
fn create_as_exec(arena: Allocator, pattern: []const u8, flags: Flags) Error!Program {
    if (flags.unicode) return create(arena, pattern, flags);
    var b: std.ArrayList(u8) = .empty;
    for (pattern) |c| {
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(c, &buf) catch unreachable;
        try b.appendSlice(arena, buf[0..n]);
    }
    return create(arena, b.items, flags);
}

const GEN_CHARS = [_][]const u8{ "a", "b", "c", "A", "1", "_", " ", "é", "€" };
const GEN_CLASSES = [_][]const u8{
    "[ab]", "[^a ]", "[a-c1]",
    "[é€]",
    "[^é]",
    "\\d",  "\\w",   "\\s",
    "\\W",  "\\D",   ".",
};
const GEN_QUANTIFIERS = [_][]const u8{
    "*",
    "+",
    "?",
    "*?",
    "+?",
    "??",
    "{1,2}",
    "{2}",
    "{0,1}",
    "{1,}",
};
const GEN_SUBJECT_PIECES = [_][]const u8{
    "a",  "b",   "c",  "A", " ", "1", "_", "\n",
    "é",
    "€",
    "ab", "abc", "ba",
};
const GEN_BYTE_PIECES = [_][]const u8{ "\x00", "\xff", "\x80", "\xc3" };

fn pick(rng: std.Random, choices: []const []const u8) []const u8 {
    return choices[rng.uintLessThan(usize, choices.len)];
}

/// A random pattern of the supported syntax. Recursion: bounded by depth (at most 3).
fn gen_regex(
    rng: std.Random,
    gpa: Allocator,
    out: *std.ArrayList(u8),
    groups: *u32,
    depth: u32,
) Allocator.Error!void {
    const items = rng.intRangeAtMost(u32, 1, 4);
    for (0..items) |_| {
        switch (rng.uintLessThan(u32, 20)) {
            0...8 => try out.appendSlice(gpa, pick(rng, &GEN_CHARS)),
            9...12 => try out.appendSlice(gpa, pick(rng, &GEN_CLASSES)),
            13 => try out.append(gpa, '^'),
            14 => try out.append(gpa, '$'),
            15 => try out.appendSlice(gpa, "\\b"),
            16 => try out.appendSlice(gpa, "\\B"),
            else => if (depth < 3 and groups.* < 4) {
                const capture = rng.boolean();
                if (capture) groups.* += 1;
                try out.appendSlice(gpa, if (capture) "(" else "(?:");
                try gen_regex(rng, gpa, out, groups, depth + 1);
                try out.append(gpa, ')');
            } else try out.appendSlice(gpa, pick(rng, &GEN_CHARS)),
        }
        if (rng.uintLessThan(u32, 3) == 0) try out.appendSlice(gpa, pick(rng, &GEN_QUANTIFIERS));
    }
    if (depth < 3 and rng.uintLessThan(u32, 6) == 0) {
        try out.append(gpa, '|');
        try gen_regex(rng, gpa, out, groups, depth + 1);
    }
}

fn gen_pattern(rng: std.Random, gpa: Allocator, out: *std.ArrayList(u8)) Allocator.Error!void {
    out.clearRetainingCapacity();
    var groups: u32 = 0;
    const shape = rng.uintLessThan(u32, 4);
    if (shape <= 1) { // a literal, or a literal prefix
        for (0..rng.intRangeAtMost(u32, 1, 6)) |_| try out.appendSlice(gpa, pick(rng, &GEN_CHARS));
    }
    if (shape >= 1) try gen_regex(rng, gpa, out, &groups, 0);
}

fn gen_subject(
    rng: std.Random,
    gpa: Allocator,
    out: *std.ArrayList(u8),
    unicode: bool,
) Allocator.Error!void {
    out.clearRetainingCapacity();
    const pieces = if (rng.uintLessThan(u32, 5) == 0) rng.uintLessThan(
        u32,
        120,
    ) else rng.uintLessThan(u32, 24);
    for (0..pieces) |_| {
        if (!unicode and rng.uintLessThan(u32, 8) == 0) {
            try out.appendSlice(gpa, pick(rng, &GEN_BYTE_PIECES));
        } else try out.appendSlice(gpa, pick(rng, &GEN_SUBJECT_PIECES));
    }
}

/// run (with its fast paths) against the plain Pike VM: the same error, match, captures and
/// stop.
fn expect_same_run(m: *Machine, p: *const Program, s: []const u8, pos: usize, unicode: bool) !void {
    const gpa = testing.allocator;
    const want = run_pike(gpa, m, p, s, pos, unicode, false);
    const pike_skip = run_pike(gpa, m, p, s, pos, unicode, true);
    const got = run(gpa, m, p, s, pos, unicode);
    if (want) |w| {
        const ps = try pike_skip;
        try testing.expectEqual(w.matched, ps.matched);
        try testing.expectEqualSlices(i64, &w.saved, &ps.saved);
        try testing.expectEqual(w.stop, ps.stop);

        const g = try got;
        try testing.expectEqual(w.matched, g.matched);
        try testing.expectEqualSlices(i64, &w.saved, &g.saved);
        try testing.expect(g.stop >= pos and g.stop <= s.len);
    } else |e| {
        try testing.expectError(e, pike_skip);
        try testing.expectError(e, got);
    }
}

test "run's fast paths give the plain Pike VM's results" {
    // Goal: the literal search and the skip of quiet frames change no result, stop or memory
    // limit. Method: seeded random patterns (literals, literal prefixes, classes, groups,
    // repeats, anchors, alternation) and subjects (lengths across the vector width, UTF-8 and
    // raw bytes) in every mode, at every start position, some with a small capture budget.
    const gpa = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0x5eed_2026);
    const rng = prng.random();
    var pattern: std.ArrayList(u8) = .empty;
    defer pattern.deinit(gpa);
    var subject: std.ArrayList(u8) = .empty;
    defer subject.deinit(gpa);
    var literals: usize = 0;
    var skips: usize = 0;
    var prefixes: usize = 0;
    for (0..1500) |_| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        try gen_pattern(rng, gpa, &pattern);
        const flags: Flags = .{
            .case_insensitive = rng.uintLessThan(u32, 4) == 0,
            .ignore_whitespace = rng.uintLessThan(u32, 8) == 0,
            .unicode = rng.uintLessThan(u32, 3) != 0,
        };
        const p = create_as_exec(arena.allocator(), pattern.items, flags) catch |e| switch (e) {
            error.OutOfMemory => return e,
            error.BadRegex, error.ProgramTooBig => continue,
        };
        if (p.facts.literal.len > 0) literals += 1;
        if (p.facts.skip.on) skips += 1;
        if (p.facts.prefix.len > 0 and p.facts.literal.len == 0) prefixes += 1;
        const bytes_max: usize = if (rng.uintLessThan(u32, 4) == 0) rng.uintLessThan(
            usize,
            4000,
        ) else 1 << 20;
        var m = try Machine.init(gpa, &p, bytes_max);
        defer m.deinit(gpa);
        for (0..3) |_| {
            try gen_subject(rng, gpa, &subject, flags.unicode);
            const s = subject.items;
            errdefer std.debug.print(
                "pattern \"{s}\" flags {any} subject \"{s}\"\n",
                .{ pattern.items, flags, s },
            );
            if (s.len <= 48) {
                for (0..s.len + 1) |pos| try expect_same_run(&m, &p, s, pos, flags.unicode);
            } else {
                try expect_same_run(&m, &p, s, 0, flags.unicode);
                try expect_same_run(&m, &p, s, s.len, flags.unicode);
                for (0..12) |_| try expect_same_run(
                    &m,
                    &p,
                    s,
                    rng.uintAtMost(usize, s.len),
                    flags.unicode,
                );
            }
        }
    }
    try testing.expect(literals > 100);
    try testing.expect(skips > 300);
    try testing.expect(prefixes > 50);
}

const GOLDEN_ATOMS = [_][]const u8{
    "a",   "b",   "c",   "A",   "1",   "_", " ",
    "é",
    "€",
    "\\n", "\\t", "\\.", "\\(", ")",   ".", "^",
    "$",   "\\b", "\\B", "#",   "\\q",
};
const GOLDEN_CLASSES = [_][]const u8{
    "[ab]",         "[ba]",     "[aab]",       "[abc]", "[a-c]", "[a-cc-e]", "[a-ca]", "[^a ]",
    "[a-c1]",
    "[é€]",
    "[^é]",
    "[a-zA-Z0-9_]", "[\\d\\s]", "[\\w-]",      "[a-]",  "[]",    "[^]",      "[\\]x]",
    "[é-ü]",
    "[zyx]",        "[ac-eb]",  "[a-ce-gc-f]", "\\d",   "\\w",   "\\s",      "\\W",    "\\D",
    "\\S",          "[",
};
const GOLDEN_QUANTIFIERS = [_][]const u8{
    "*",
    "+",
    "?",
    "*?",
    "+?",
    "??",
    "{1,2}",
    "{2}",
    "{0,1}",
    "{1,}",
    "{,3}",
    "{2,5}",
    "{0,}",
    "{3}",
    "{0}",
    "{2,1}",
    "{x}",
    "{1_0}",
    "{900}",
    "{40,}",
    "{",
};
const GOLDEN_WORDS = [_][]const u8{ "a", "b", "ab", "abc", "ba", "é", "[ab]" };

/// A random pattern for the compiler's golden test: every node kind, optimizer rule and
/// limit, valid or not. Recursion: bounded by depth (at most 3).
fn golden_regex(
    rng: std.Random,
    gpa: Allocator,
    out: *std.ArrayList(u8),
    depth: u32,
) Allocator.Error!void {
    const items = rng.intRangeAtMost(u32, 1, 5);
    for (0..items) |_| {
        switch (rng.uintLessThan(u32, 16)) {
            0...7 => try out.appendSlice(gpa, pick(rng, &GOLDEN_ATOMS)),
            8...11 => try out.appendSlice(gpa, pick(rng, &GOLDEN_CLASSES)),
            12 => try out.appendSlice(gpa, if (rng.boolean()) ".*$" else ".+$"),
            else => if (depth < 3) {
                try out.appendSlice(gpa, if (rng.boolean()) "(" else "(?:");
                try golden_regex(rng, gpa, out, depth + 1);
                try out.append(gpa, ')');
            } else try out.appendSlice(gpa, pick(rng, &GOLDEN_ATOMS)),
        }
        if (rng.uintLessThan(u32, 3) == 0) try out.appendSlice(gpa, pick(rng, &GOLDEN_QUANTIFIERS));
    }
    if (depth < 3 and rng.uintLessThan(u32, 4) == 0) {
        try out.append(gpa, '|');
        if (rng.uintLessThan(u32, 5) != 0) try golden_regex(rng, gpa, out, depth + 1);
    }
}

fn golden_pattern(rng: std.Random, gpa: Allocator, out: *std.ArrayList(u8)) Allocator.Error!void {
    out.clearRetainingCapacity();
    if (rng.uintLessThan(u32, 4) == 0) { // a shared prefix or suffix across an alternation
        const word = pick(rng, &GOLDEN_WORDS);
        const suffix = rng.boolean();
        for (0..rng.intRangeAtMost(u32, 2, 3)) |k| {
            if (k > 0) try out.append(gpa, '|');
            if (!suffix) try out.appendSlice(gpa, word);
            try out.appendSlice(gpa, pick(rng, &GOLDEN_WORDS));
            if (suffix) try out.appendSlice(gpa, word);
        }
        return;
    }
    try golden_regex(rng, gpa, out, 0);
}

/// A digest of a compile's whole result: the error, or the code, the class data, the counts
/// and the facts.
fn program_digest(result: Error!Program) u64 {
    const first_len = struct {
        /// The bytes of the text's first code point; 0 for an empty text.
        fn of(text: []const u8, unicode: bool) u8 {
            if (text.len == 0) return 0;
            return if (unicode) std.unicode.utf8ByteSequenceLength(text[0]) catch 0 else 1;
        }
    }.of;
    var h: std.hash.Wyhash = .init(0);
    const p = result catch |e| {
        h.update(@errorName(e));
        return h.final();
    };
    h.update(p.code);
    h.update(std.mem.sliceAsBytes(p.class_code_points));
    h.update(std.mem.sliceAsBytes(p.class_ranges));
    h.update(std.mem.sliceAsBytes(p.classes));
    h.update(std.mem.asBytes(&p.ops));
    h.update(std.mem.asBytes(&p.save_top));
    const f = p.facts;
    h.update(f.literal);
    h.update(f.prefix);
    h.update(
        &.{
            @intFromBool(f.unicode),
            first_len(f.literal, f.unicode),
            first_len(f.prefix, f.unicode),
            @intFromBool(f.skip.on),
            f.skip.ranges,
        },
    );
    h.update(std.mem.asBytes(&f.skip.set.masks));
    h.update(&f.skip.ranges_lo);
    h.update(&f.skip.ranges_width);
    return h.final();
}

/// One digest per pattern of "the compiler gives the programs of the reference compiler",
/// updated for hardened parser validation, tail-safe match_all, and full (?i) folding.
const COMPILE_GOLDEN = @embedFile("compile_golden.txt");
const GOLDEN_PATTERNS = 3000;

test "the compiler gives the programs of the reference compiler" {
    // Goal: the compile speed work changes no compiled program: the same opcodes and class
    // data (so the same run prices) and the same errors and limits. Method: seeded random
    // patterns in every mode, each program's digest against the reference compiler's.
    const gpa = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0xc0de_2026);
    const rng = prng.random();
    var pattern: std.ArrayList(u8) = .empty;
    defer pattern.deinit(gpa);
    var lines = std.mem.tokenizeScalar(u8, COMPILE_GOLDEN, '\n');
    var errors: usize = 0;
    for (0..GOLDEN_PATTERNS) |_| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        try golden_pattern(rng, gpa, &pattern);
        const flags: Flags = .{
            .case_insensitive = rng.uintLessThan(u32, 3) == 0,
            .ignore_whitespace = rng.uintLessThan(u32, 6) == 0,
            .unicode = rng.uintLessThan(u32, 3) != 0,
        };
        const result = create_as_exec(arena.allocator(), pattern.items, flags);
        if (result) |_| {} else |e| switch (e) {
            error.OutOfMemory => return e,
            error.BadRegex, error.ProgramTooBig => errors += 1,
        }
        const digest = program_digest(result);
        const want = try std.fmt.parseInt(
            u64,
            lines.next() orelse return error.TestUnexpectedResult,
            16,
        );
        errdefer std.debug.print("pattern \"{s}\" flags {any}\n", .{ pattern.items, flags });
        try testing.expectEqual(want, digest);
    }
    try testing.expect(errors > 100);
    try testing.expect(errors < GOLDEN_PATTERNS);
}

test "the literal search and the skip scan find every position" {
    // Goal: the vector scans miss no match at a block edge or in the tail. Method: one needle
    // or set byte at every position of subjects of every length up to four vectors.
    var hay: [4 * 64 + 8]u8 = undefined;
    var skip_set: std.bit_set.Static(256) = .empty;
    skip_set.set('x');
    skip_set.setRangeValue(.{ .start = '0', .end = '9' + 1 }, true);
    const skip = Skip.init(skip_set, prefilter.SKIP_BYTES_MAX);
    for (0..hay.len) |len| {
        for (0..len) |at| {
            @memset(hay[0..len], 'a');
            hay[at] = '5';
            try testing.expectEqual(@as(?usize, at), skip_find(&skip, hay[0..len], 0));
            try testing.expectEqual(@as(?usize, null), skip_find(&skip, hay[0..len], at + 1));
            if (at + 3 <= len) {
                @memcpy(hay[at..][0..3], "xyz");
                if (at >= 2) @memcpy(hay[at - 2 ..][0..2], "xy");
                try testing.expectEqual(@as(?usize, at), find_literal(hay[0..len], 0, "xyz"));
                try testing.expectEqual(
                    @as(?usize, null),
                    find_literal(hay[0..len], at + 1, "xyz"),
                );
            }
        }
    }
}

fn run_lookaround_once(gpa: Allocator, pattern: []const u8, subject: []const u8) !RunResult {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const prog = try create(arena.allocator(), pattern, .{});
    var m = try Machine.init(gpa, &prog, 1 << 20);
    defer m.deinit(gpa);
    const fast = try run(gpa, &m, &prog, subject, 0, true);
    const plain = try run_pike(gpa, &m, &prog, subject, 0, true, false);
    try testing.expectEqual(plain.matched, fast.matched);
    if (plain.matched) {
        try testing.expectEqual(plain.saved[0], fast.saved[0]);
        try testing.expectEqual(plain.saved[1], fast.saved[1]);
    }
    return fast;
}

test "lookaround supports ahead/behind, variable behind, utf8, captures, and nesting" {
    const Case = struct {
        pattern: []const u8,
        subject: []const u8,
        matched: bool,
        start: i64 = -1,
        end: i64 = -1,
        g1_start: i64 = -1,
        g1_end: i64 = -1,
    };
    const cases = [_]Case{
        .{
            .pattern = "foo(?=bar)",
            .subject = "foobaz foobar",
            .matched = true,
            .start = 7,
            .end = 10,
        },
        .{
            .pattern = "foo(?!bar)",
            .subject = "foobar foobaz",
            .matched = true,
            .start = 7,
            .end = 10,
        },
        .{
            .pattern = "(?<=foo)bar",
            .subject = "bazbar foobar",
            .matched = true,
            .start = 10,
            .end = 13,
        },
        .{
            .pattern = "(?<!foo)bar",
            .subject = "foobar bazbar",
            .matched = true,
            .start = 10,
            .end = 13,
        },
        // Variable-length lookbehind and lookahead with quantifiers + alternation.
        .{
            .pattern = "(?<=foo\\s+)bar",
            .subject = "foobar foo   bar",
            .matched = true,
            .start = 13,
            .end = 16,
        },
        .{
            .pattern = "(?<!(?:local|var)\\s+)vim\\.\\w+",
            .subject = "local vim.a; vim.b()",
            .matched = true,
            .start = 13,
            .end = 18,
        },
        // Empty lookarounds.
        .{ .pattern = "a(?=)", .subject = "a", .matched = true, .start = 0, .end = 1 },
        .{ .pattern = "a(?!)", .subject = "a", .matched = false },
        .{ .pattern = "(?<=)a", .subject = "a", .matched = true, .start = 0, .end = 1 },
        .{ .pattern = "(?<!)a", .subject = "a", .matched = false },
        // Anchors and word boundaries inside lookarounds.
        .{ .pattern = "(?<=^foo )bar", .subject = "x foo bar", .matched = false },
        .{
            .pattern = "(?<=^foo )bar",
            .subject = "foo bar",
            .matched = true,
            .start = 4,
            .end = 7,
        },
        .{ .pattern = "bar(?=$)", .subject = "bar baz", .matched = false },
        .{ .pattern = "bar(?=$)", .subject = "baz bar", .matched = true, .start = 4, .end = 7 },
        .{
            .pattern = "foo(?=\\b_?)",
            .subject = "foobar foo!",
            .matched = true,
            .start = 7,
            .end = 10,
        },
        .{
            .pattern = "(?<=\\bfoo )bar",
            .subject = "xfoo bar foo bar",
            .matched = true,
            .start = 13,
            .end = 16,
        },
        // Lookbehind after literal prefix (exercises wait_for + skip_quiet_frames).
        .{ .pattern = "a(?<=ba)", .subject = "xa ba", .matched = true, .start = 4, .end = 5 },
        // Nested lookarounds (ahead inside ahead, behind inside behind, mixed).
        .{ .pattern = "(?=a(?=c))a", .subject = "ab", .matched = false },
        .{ .pattern = "(?=a(?=b))a", .subject = "ab", .matched = true, .start = 0, .end = 1 },
        .{ .pattern = "a(?=b(?=c))", .subject = "ab abc", .matched = true, .start = 3, .end = 4 },
        .{
            .pattern = "(?<=foo\\s+(?!bar))\\w+",
            .subject = "foo bar foo baz",
            .matched = true,
            .start = 12,
            .end = 15,
        },
        // Multi-byte UTF-8 lookahead and lookbehind.
        .{
            .pattern = "(?<=café )\\w+",
            .subject = "cafe one café two",
            .matched = true,
            .start = 15,
            .end = 18,
        },
        .{
            .pattern = "\\w+(?= €)",
            .subject = "usd 10 eur €",
            .matched = true,
            .start = 7,
            .end = 10,
        },
        // Captures inside positive lookahead and positive lookbehind.
        .{
            .pattern = "(?=(\\w\\w))",
            .subject = "abc",
            .matched = true,
            .start = 0,
            .end = 0,
            .g1_start = 0,
            .g1_end = 2,
        },
        .{
            .pattern = "(?<=(\\w+):)\\d+",
            .subject = "id:42",
            .matched = true,
            .start = 3,
            .end = 5,
            .g1_start = 0,
            .g1_end = 2,
        },
        // End-anchored lookbehind with `.*$` (tests `.match_all` expansion inside lookaround).
        .{ .pattern = "a(?=.*$)", .subject = "xa", .matched = true, .start = 1, .end = 2 },
    };
    for (cases) |c| {
        const res = try run_lookaround_once(testing.allocator, c.pattern, c.subject);
        try testing.expectEqual(c.matched, res.matched);
        if (c.matched) {
            try testing.expectEqual(c.start, res.saved[0]);
            try testing.expectEqual(c.end, res.saved[1]);
            if (c.g1_start >= 0) {
                try testing.expectEqual(c.g1_start, res.saved[2]);
                try testing.expectEqual(c.g1_end, res.saved[3]);
            }
        }
    }
    // Depth limit enforced at compile time.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(
        error.ProgramTooBig,
        create(arena.allocator(), "(?=(?=(?=(?=(?=(?=(?=(?=(?=a)))))))))", .{}),
    );
    // Cell budget enforced at runtime.
    const prog = try create(arena.allocator(), "(?=.*z)a", .{});
    var m = try Machine.init(testing.allocator, &prog, 1 << 20);
    defer m.deinit(testing.allocator);
    m.lookaround_cell_budget = 5;
    try testing.expectError(error.Over, run(testing.allocator, &m, &prog, "aaaaaaaaaa", 0, true));
    // Allocation failure safety: no leaks on any OOM during init/run.
    try testing.checkAllAllocationFailures(
        testing.allocator,
        struct {
            fn call(gpa: Allocator) !void {
                _ = try run_lookaround_once(
                    gpa,
                    "(?<=foo\\s+(?!bar))\\w+(?=\\s*[({\"'])",
                    "foo baz()",
                );
            }
        }.call,
        .{},
    );
}

test "regex conformance: greedy/lazy bounded repeats, negated class union, leading ], native multiline" {
    const Case = struct {
        pattern: []const u8,
        subject: []const u8,
        flags: Flags = .{},
        matched: bool,
        start: i32 = 0,
        end: i32 = 0,
    };
    const cases = [_]Case{
        // Greedy vs lazy bounded repeats {n,m}, {n,}, {,m}.
        .{ .pattern = "a{2,4}", .subject = "aaaa", .matched = true, .start = 0, .end = 4 },
        .{ .pattern = "a{2,4}?", .subject = "aaaa", .matched = true, .start = 0, .end = 2 },
        .{ .pattern = "a{0,3}", .subject = "aaaaa", .matched = true, .start = 0, .end = 3 },
        .{ .pattern = "a{0,3}?", .subject = "aaaaa", .matched = true, .start = 0, .end = 0 },
        .{ .pattern = "a{2,}", .subject = "aaaaa", .matched = true, .start = 0, .end = 5 },
        .{ .pattern = "a{2,}?", .subject = "aaaaa", .matched = true, .start = 0, .end = 2 },
        .{ .pattern = "a{,3}", .subject = "aaaaa", .matched = true, .start = 0, .end = 3 },
        .{ .pattern = "a{,3}?", .subject = "aaaaa", .matched = true, .start = 0, .end = 0 },
        .{ .pattern = "(?:ab){2,3}", .subject = "abababab", .matched = true, .start = 0, .end = 6 },
        .{ .pattern = "(?:ab){2,3}?", .subject = "abababab", .matched = true, .start = 0, .end = 4 },
        // Negated class alternation must never corrupt into negated union.
        .{ .pattern = "a|[^b]", .subject = "a", .matched = true, .start = 0, .end = 1 },
        .{ .pattern = "[^a]|b", .subject = "b", .matched = true, .start = 0, .end = 1 },
        .{ .pattern = "[^b]|[a]", .subject = "a", .matched = true, .start = 0, .end = 1 },
        .{ .pattern = "[^a]|[^b]", .subject = "a", .matched = true, .start = 0, .end = 1 },
        .{ .pattern = "[^a]|[^b]", .subject = "b", .matched = true, .start = 0, .end = 1 },
        // Leading `]` in character class is literal.
        .{ .pattern = "[]a]", .subject = "]", .matched = true, .start = 0, .end = 1 },
        .{ .pattern = "[]a]", .subject = "a", .matched = true, .start = 0, .end = 1 },
        .{ .pattern = "[^]a]", .subject = "]", .matched = false },
        .{ .pattern = "[^]a]", .subject = "z", .matched = true, .start = 0, .end = 1 },
        // Native multiline `^`/`$` across `\n` while `\A`/`\z` remain text-anchored.
        .{
            .pattern = "^foo\\nbar$",
            .subject = "x\nfoo\nbar\ny",
            .flags = .{ .multiline = true },
            .matched = true,
            .start = 2,
            .end = 9,
        },
        .{
            .pattern = "^fn a.*?^\\}",
            .subject = "head\nfn a() {\n  x\n}\ntail",
            .flags = .{ .multiline = true, .dotall = true },
            .matched = true,
            .start = 5,
            .end = 19,
        },
        .{
            .pattern = "\\Afoo",
            .subject = "x\nfoo",
            .flags = .{ .multiline = true },
            .matched = false,
        },
        .{
            .pattern = "bar\\z",
            .subject = "bar\ny",
            .flags = .{ .multiline = true },
            .matched = false,
        },
        // Scoped inline `(?m:...)` flag group.
        .{
            .pattern = "(?m:^foo$)",
            .subject = "x\nfoo\ny",
            .matched = true,
            .start = 2,
            .end = 5,
        },
        // Lookaround with multiline line anchors.
        .{
            .pattern = "(?<=^)foo",
            .subject = "a\nfoo",
            .flags = .{ .multiline = true },
            .matched = true,
            .start = 2,
            .end = 5,
        },
        .{
            .pattern = "foo(?=$)",
            .subject = "foo\nb",
            .flags = .{ .multiline = true },
            .matched = true,
            .start = 0,
            .end = 3,
        },
    };
    for (cases) |c| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const prog = try create(arena.allocator(), c.pattern, c.flags);
        var m = try Machine.init(testing.allocator, &prog, 1 << 20);
        defer m.deinit(testing.allocator);
        const r = try run(testing.allocator, &m, &prog, c.subject, 0, c.flags.unicode);
        try testing.expectEqual(c.matched, r.matched);
        if (c.matched) {
            try testing.expectEqual(c.start, r.saved[0]);
            try testing.expectEqual(c.end, r.saved[1]);
        }
    }
}

test "regex conformance: scoped x flags, class ranges, ci ranges, and negated POSIX classes" {
    const Case = struct {
        pattern: []const u8,
        subject: []const u8,
        flags: Flags = .{},
        matched: bool = true,
        start: i64 = 0,
        end: i64 = 0,
    };
    const cases = [_]Case{
        // Scoped (?x:...) and (?-x:...) handle leading/trailing spaces and # comments.
        .{ .pattern = "(?x: a b )", .subject = "ab", .start = 0, .end = 2 },
        .{ .pattern = "a(?-x: )b", .subject = "a b", .flags = .{ .ignore_whitespace = true }, .start = 0, .end = 3 },
        .{ .pattern = "(?x:a # comment\nb)", .subject = "ab", .flags = .{ .hash_comments = false }, .start = 0, .end = 2 },
        .{ .pattern = "(?x:a # comment\nb)c", .subject = "abc", .flags = .{ .hash_comments = false }, .start = 0, .end = 3 },
        .{ .pattern = "(?m:^bar$)", .subject = "foo\nbar\nbaz", .start = 4, .end = 7 },
        .{ .pattern = "(?-m:^bar$)", .subject = "foo\nbar\nbaz", .flags = .{ .multiline = true }, .matched = false },
        .{ .pattern = "(?-s:a.b)", .subject = "a\nb", .flags = .{ .dotall = true }, .matched = false },
        .{ .pattern = "(?s:a.b)", .subject = "a\nb", .flags = .{ .dotall = false }, .start = 0, .end = 3 },
        // Hyphen after a completed range or shorthand must be literal, never borrowing an earlier atom.
        .{ .pattern = "[0a-z-9]", .subject = "5", .matched = false },
        .{ .pattern = "[0a-z-9]", .subject = "-", .start = 0, .end = 1 },
        .{ .pattern = "[0a-z-9]", .subject = "9", .start = 0, .end = 1 },
        .{ .pattern = "[a\\d-z]", .subject = "b", .matched = false },
        .{ .pattern = "[a\\d-z]", .subject = "-", .start = 0, .end = 1 },
        .{ .pattern = "[a\\d-z]", .subject = "z", .start = 0, .end = 1 },
        // Case-insensitive mixed ranges preserve punctuation and fold embedded ASCII letters.
        .{ .pattern = "[A-z]", .subject = "_", .flags = .{ .case_insensitive = true }, .start = 0, .end = 1 },
        .{ .pattern = "[0-Z]", .subject = "a", .flags = .{ .case_insensitive = true }, .start = 0, .end = 1 },
        .{ .pattern = "[0-Z]", .subject = "z", .flags = .{ .case_insensitive = true }, .start = 0, .end = 1 },
        .{ .pattern = "[_-z]", .subject = "A", .flags = .{ .case_insensitive = true }, .start = 0, .end = 1 },
        .{ .pattern = "[_-z]", .subject = "Z", .flags = .{ .case_insensitive = true }, .start = 0, .end = 1 },
        // Negated POSIX classes [[:^...:]].
        .{ .pattern = "[[:^alpha:]]+", .subject = "ab12_cd", .start = 2, .end = 5 },
        .{ .pattern = "[[:^digit:]]+", .subject = "123abc456", .start = 3, .end = 6 },
        .{ .pattern = "[[:^space:]]+", .subject = " \tfoo bar", .start = 2, .end = 5 },
        .{ .pattern = "[[:^xdigit:]]", .subject = "09afAFg", .start = 6, .end = 7 },
        .{ .pattern = "[^[:^alpha:]]+", .subject = "123AbC456", .start = 3, .end = 6 },
        // UTF-8 Latin-1 and multibyte case-folding & anchors.
        .{ .pattern = "café", .subject = "olá café!", .start = 5, .end = 10 },
        .{ .pattern = "café", .subject = "CAFÉ", .flags = .{ .case_insensitive = true }, .start = 0, .end = 5 },
        .{ .pattern = "\\Afoo", .subject = "x\nfoo", .flags = .{ .multiline = true }, .matched = false },
        .{ .pattern = "bar\\z", .subject = "bar\nx", .flags = .{ .multiline = true }, .matched = false },
    };
    for (cases) |c| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const prog = try create(arena.allocator(), c.pattern, c.flags);
        var m = try Machine.init(testing.allocator, &prog, 1 << 20);
        defer m.deinit(testing.allocator);
        const r = try run(testing.allocator, &m, &prog, c.subject, 0, c.flags.unicode);
        try testing.expectEqual(c.matched, r.matched);
        if (c.matched) {
            try testing.expectEqual(c.start, r.saved[0]);
            try testing.expectEqual(c.end, r.saved[1]);
        }
    }
    // Inverted class ranges fail compilation cleanly.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.BadRegex, create(arena.allocator(), "[z-a]", .{}));
    try testing.expectError(error.BadRegex, create(arena.allocator(), "[9-0]", .{}));
    try testing.expectError(error.BadRegex, create(arena.allocator(), "[[:^bogus:]]", .{}));
}

test "pike: word boundaries at pos > 0 and full Unicode simple case-fold orbits" {
    const gpa = testing.allocator;
    // 1. \b and \B at pos > 0 must inspect the preceding code point.
    {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const prog_b = try create(arena.allocator(), "\\bbar", .{});
        var m = try Machine.init(gpa, &prog_b, 1 << 20);
        defer m.deinit(gpa);
        const r_mid = try run(gpa, &m, &prog_b, "foobar", 3, true);
        try testing.expect(!r_mid.matched);
        const r_ok = try run(gpa, &m, &prog_b, "foo bar", 4, true);
        try testing.expect(r_ok.matched);
        try testing.expectEqual(@as(i64, 4), r_ok.saved[0]);
        try testing.expectEqual(@as(i64, 7), r_ok.saved[1]);

        const prog_nb = try create(arena.allocator(), "\\Bbar", .{});
        var m2 = try Machine.init(gpa, &prog_nb, 1 << 20);
        defer m2.deinit(gpa);
        const r_nb = try run(gpa, &m2, &prog_nb, "foobar", 3, true);
        try testing.expect(r_nb.matched);
        try testing.expectEqual(@as(i64, 3), r_nb.saved[0]);
        try testing.expectEqual(@as(i64, 6), r_nb.saved[1]);
    }
    // 2. Full Unicode simple case-fold orbits under (?i).
    const orbit_cases = [_]struct { pat: []const u8, subj: []const u8 }{
        .{ .pat = "k", .subj = "\u{212A}" },
        .{ .pat = "\u{212A}", .subj = "k" },
        .{ .pat = "s", .subj = "\u{017F}" },
        .{ .pat = "\u{03C3}", .subj = "\u{03C2}" },
        .{ .pat = "\u{03C2}", .subj = "\u{03A3}" },
        .{ .pat = "\u{01C6}", .subj = "\u{01C5}" },
        .{ .pat = "\u{01C4}", .subj = "\u{01C5}" },
    };
    for (orbit_cases) |c| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const prog = try create(arena.allocator(), c.pat, .{ .case_insensitive = true });
        var m = try Machine.init(gpa, &prog, 1 << 20);
        defer m.deinit(gpa);
        const r = try run(gpa, &m, &prog, c.subj, 0, true);
        try testing.expect(r.matched);
        try testing.expectEqual(@as(i64, 0), r.saved[0]);
        try testing.expectEqual(@as(i64, @intCast(c.subj.len)), r.saved[1]);
    }
}

test "pike: (?x) comments inside groups/lookarounds and exact (?i) non-ASCII ranges" {
    const gpa = testing.allocator;
    const cases = [_]struct {
        pat: []const u8,
        subj: []const u8,
        flags: Flags = .{},
        matched: bool = true,
        start: i64 = 0,
        end: i64 = 0,
    }{
        .{ .pat = "(foo # comment\n)", .subj = "foo", .flags = .{ .ignore_whitespace = true, .hash_comments = true }, .start = 0, .end = 3 },
        .{ .pat = "(?<=foo # comment\n)bar", .subj = "foobar", .flags = .{ .ignore_whitespace = true, .hash_comments = true }, .start = 3, .end = 6 },
        .{ .pat = "[À-ÿ]", .subj = "\u{0100}", .flags = .{ .case_insensitive = true }, .matched = false },
        .{ .pat = "[\u{00D7}-é]", .subj = "É", .flags = .{ .case_insensitive = true }, .start = 0, .end = 2 },
        .{ .pat = "[ÿ-Ā]", .subj = "Ÿ", .flags = .{ .case_insensitive = true }, .start = 0, .end = 2 },
    };
    for (cases) |c| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const prog = try create(arena.allocator(), c.pat, c.flags);
        var m = try Machine.init(gpa, &prog, 1 << 20);
        defer m.deinit(gpa);
        const r = try run(gpa, &m, &prog, c.subj, 0, true);
        try testing.expectEqual(c.matched, r.matched);
        if (c.matched) {
            try testing.expectEqual(c.start, r.saved[0]);
            try testing.expectEqual(c.end, r.saved[1]);
        }
    }
}
test "pike: hardened match_all, malformed tail rejection, class ranges, inline flags, byte mode, and invalid UTF-8 skip" {
    const gpa = testing.allocator;

    // 1. match_all_and_escape preserves leftmost-first alternation priority and non-tail repeats/suffixes.
    const match_all_cases = [_]struct {
        pat: []const u8,
        subj: []const u8,
        matched: bool = true,
        s0: i64 = 0,
        e0: i64 = 0,
        s1: i64 = -1,
        e1: i64 = -1,
        s2: i64 = -1,
        e2: i64 = -1,
    }{
        .{ .pat = "ab|a.*$", .subj = "abc", .s0 = 0, .e0 = 2 },
        .{ .pat = "ab|a.*$", .subj = "axc", .s0 = 0, .e0 = 3 },
        .{ .pat = "a(b)|(a.*$)", .subj = "ab", .s0 = 0, .e0 = 2, .s1 = 1, .e1 = 2 },
        .{ .pat = "(a.*$)+", .subj = "abc", .s0 = 0, .e0 = 3, .s1 = 0, .e1 = 3 },
        .{ .pat = "(a.*$)b?", .subj = "abc", .s0 = 0, .e0 = 3, .s1 = 0, .e1 = 3 },
        .{ .pat = "(a.*$)\\b", .subj = "abc", .s0 = 0, .e0 = 3, .s1 = 0, .e1 = 3 },
        .{ .pat = "(a.*$)(?<=c)", .subj = "abc", .s0 = 0, .e0 = 3, .s1 = 0, .e1 = 3 },
        .{ .pat = "a(|)(b)", .subj = "ab", .s0 = 0, .e0 = 2, .s1 = 1, .e1 = 1, .s2 = 1, .e2 = 2 },
        .{ .pat = "(?i)foo(?-i)bar", .subj = "FOObar", .s0 = 0, .e0 = 6 },
        .{ .pat = "(?i)foo(?-i)bar", .subj = "FOOBAR", .matched = false },
        .{ .pat = "((?i)foo)bar", .subj = "FOObar", .s0 = 0, .e0 = 6, .s1 = 0, .e1 = 3 },
        .{ .pat = "((?i)foo)bar", .subj = "FOOBAR", .matched = false },
        .{ .pat = "a|(?i)b", .subj = "B", .s0 = 0, .e0 = 1 },
        .{ .pat = "(?i)[a-z]", .subj = "\u{212A}", .s0 = 0, .e0 = 3 },
        .{ .pat = "(?i)[a-z]", .subj = "\u{017F}", .s0 = 0, .e0 = 2 },
    };
    for (match_all_cases) |c| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const prog = try create(arena.allocator(), c.pat, .{});
        const raw = try create_unoptimized(arena.allocator(), c.pat, .{});
        var m = try Machine.init(gpa, &prog, 1 << 20);
        defer m.deinit(gpa);
        var m_raw = try Machine.init(gpa, &raw, 1 << 20);
        defer m_raw.deinit(gpa);
        const r = try run(gpa, &m, &prog, c.subj, 0, true);
        const r_raw = try run_plain(gpa, &m_raw, &raw, c.subj, 0, true);
        try testing.expectEqual(c.matched, r.matched);
        try testing.expectEqual(c.matched, r_raw.matched);
        if (c.matched) {
            try testing.expectEqual(c.s0, r.saved[0]);
            try testing.expectEqual(c.e0, r.saved[1]);
            try testing.expectEqual(c.s1, r.saved[2]);
            try testing.expectEqual(c.e1, r.saved[3]);
            try testing.expectEqual(c.s2, r.saved[4]);
            try testing.expectEqual(c.e2, r.saved[5]);
            try testing.expectEqualSlices(i64, &r_raw.saved, &r.saved);
        }
    }

    // 2. Malformed trailing constructs and invalid class ranges must fail instead of silently truncating.
    const bad_patterns = [_][]const u8{
        "foo)bar",
        ")",
        "(a))",
        "foo[bar",
        "foo{1,2",
        "foo\\",
        "a|(",
        "a|[b",
        "a|\\",
        "[a-\\d]",
        "[a-\\w]",
        "[a-\\s]",
        "[A-\\D]",
        "[0-[:digit:]]",
        "(?i)+",
    };
    for (bad_patterns) |pat| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        try testing.expectError(error.BadRegex, create(arena.allocator(), pat, .{}));
    }

    // 3. Invalid UTF-8 continuation/truncated bytes in unicode skip_quiet_frames must not panic.
    {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const prog = try create(arena.allocator(), "b", .{});
        var m = try Machine.init(gpa, &prog, 1 << 20);
        defer m.deinit(gpa);
        var mp = try Machine.init(gpa, &prog, 1 << 20);
        defer mp.deinit(gpa);
        for ([_][]const u8{ "aa\x80b", "a\xC3\x80\x80b", "a\xE2\x82b", "a\xE2\x82" }) |subj| {
            const rf = try run(gpa, &m, &prog, subj, 0, true);
            const rp = try run_plain(gpa, &mp, &prog, subj, 0, true);
            try testing.expectEqual(rp.matched, rf.matched);
            if (rp.matched) try testing.expectEqualSlices(i64, &rp.saved, &rf.saved);
        }
    }

    // 4. Byte mode: >0xFF escapes must not truncate, 0xFF must not be skipped, pos==len must not OOB.
    {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const p_hi = try create(arena.allocator(), "\\u{0161}", .{ .unicode = false });
        var m_hi = try Machine.init(gpa, &p_hi, 1 << 20);
        defer m_hi.deinit(gpa);
        try testing.expect(!(try run(gpa, &m_hi, &p_hi, "a", 0, false)).matched);

        const p_ff = try create(arena.allocator(), "\\xff", .{ .unicode = false });
        var m_ff = try Machine.init(gpa, &p_ff, 1 << 20);
        defer m_ff.deinit(gpa);
        const r_ff = try run(gpa, &m_ff, &p_ff, "a\xff", 0, false);
        try testing.expect(r_ff.matched);
        try testing.expectEqual(@as(i64, 1), r_ff.saved[0]);
        try testing.expectEqual(@as(i64, 2), r_ff.saved[1]);

        const p_end = try create(arena.allocator(), "(?s).(?<=a)", .{ .unicode = false });
        var m_end = try Machine.init(gpa, &p_end, 1 << 20);
        defer m_end.deinit(gpa);
        try testing.expect(!(try run(gpa, &m_end, &p_end, "a", 1, false)).matched);
    }
}

test "pike: optimizer and fast paths match plain unoptimized VM on random patterns" {
    const gpa = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0x5eed_cafe);
    const rng = prng.random();
    var pattern: std.ArrayList(u8) = .empty;
    defer pattern.deinit(gpa);
    var subject: std.ArrayList(u8) = .empty;
    defer subject.deinit(gpa);
    for (0..300) |_| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        try golden_pattern(rng, gpa, &pattern);
        const flags: Flags = .{
            .case_insensitive = rng.boolean(),
            .ignore_whitespace = rng.uintLessThan(u32, 4) == 0,
            .unicode = rng.boolean(),
            .dotall = rng.boolean(),
            .multiline = rng.boolean(),
        };
        try gen_subject(rng, gpa, &subject, flags.unicode);
        const opt = create(arena.allocator(), pattern.items, flags) catch continue;
        const raw = create_unoptimized(arena.allocator(), pattern.items, flags) catch continue;
        var m_fast = try Machine.init(gpa, &opt, 64 * 1024);
        defer m_fast.deinit(gpa);
        var m_plain = try Machine.init(gpa, &opt, 64 * 1024);
        defer m_plain.deinit(gpa);
        var m_raw = try Machine.init(gpa, &raw, 64 * 1024);
        defer m_raw.deinit(gpa);
        const rf = run(gpa, &m_fast, &opt, subject.items, 0, flags.unicode) catch continue;
        const rp = run_plain(gpa, &m_plain, &opt, subject.items, 0, flags.unicode) catch continue;
        const rr = run_plain(gpa, &m_raw, &raw, subject.items, 0, flags.unicode) catch continue;
        try testing.expectEqual(rp.matched, rf.matched);
        try testing.expectEqual(rr.matched, rf.matched);
        if (rf.matched) {
            try testing.expectEqualSlices(i64, &rp.saved, &rf.saved);
            try testing.expectEqualSlices(i64, &rr.saved, &rf.saved);
        }
    }
}

test {
    _ = prefilter;
}

test "pike: no_capture, OnePass, BitState, MultiLiteral prefilter, and Unicode \\p{}/\\P{} conformance" {
    const gpa = testing.allocator;

    // 1. OnePass anchored patterns must compile to one_pass and match run_plain identically
    //    (including captures, non-matches, and non-ASCII fallback).
    {
        const cases = [_]struct { pat: []const u8, subj: []const u8, expect_onepass: bool }{
            .{ .pat = "^\\d{4}-\\d{2}-\\d{2}$", .subj = "2026-12-20", .expect_onepass = true },
            .{ .pat = "^\\d{4}-\\d{2}-\\d{2}$", .subj = "2026-12-2x", .expect_onepass = true },
            .{ .pat = "^([a-z]+)://([^/]+)(/.*)?$", .subj = "https://example.com/a/b", .expect_onepass = true },
            .{ .pat = "^([a-z]+)://([^/]+)(/.*)?$", .subj = "http://localhost", .expect_onepass = true },
            .{ .pat = "^[a-zA-Z_][a-zA-Z0-9_]*$", .subj = "hello_world_42", .expect_onepass = true },
            .{ .pat = "^(a)*$", .subj = "aaa", .expect_onepass = true },
            .{ .pat = "^([a-z]*)([0-9]*)$", .subj = "abc", .expect_onepass = true },
            .{ .pat = "^([a-z]+)$", .subj = "abc\xc3\xa9", .expect_onepass = true }, // non-ASCII fallback
            .{ .pat = "^(a|ab)c$", .subj = "abc", .expect_onepass = false }, // ambiguous: rejected
        };
        for (cases) |tc| {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const p = try create(arena.allocator(), tc.pat, .{});
            try testing.expectEqual(tc.expect_onepass, p.one_pass != null);
            var m = try Machine.init(gpa, &p, 1 << 20);
            defer m.deinit(gpa);
            const r_fast = try run(gpa, &m, &p, tc.subj, 0, true);
            const r_plain = try run_plain(gpa, &m, &p, tc.subj, 0, true);
            try testing.expectEqual(r_plain.matched, r_fast.matched);
            try testing.expectEqualSlices(i64, &r_plain.saved, &r_fast.saved);
        }
    }

    // 2. BitState direct oracle vs run_plain across word-boundary, RE2/Go edge cases, and backtracking traps.
    {
        const cases = [_]struct { pat: []const u8, subj: []const u8 }{
            .{ .pat = "\\b[a-z0-9']+\\b", .subj = "can, can't, 'can't'" },
            .{ .pat = "\\B'", .subj = "'" },
            .{ .pat = "(a|ab)(c|bc)", .subj = "abc" },
            .{ .pat = "(a+)+b", .subj = "aaaaaaaaaaaaaaaaaaaa" },
            .{ .pat = "a*(b)?b", .subj = "aab" },
            .{ .pat = "(?:a?)?", .subj = "" },
            .{ .pat = "ab|a.*$", .subj = "abc" },
            .{ .pat = "(foo|bar|baz)\\d+", .subj = "xxxx bar99 yyyy" },
        };
        for (cases) |tc| {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const p = try create(arena.allocator(), tc.pat, .{});
            var m = try Machine.init(gpa, &p, 1 << 20);
            defer m.deinit(gpa);
            var scratch: bitstate.Scratch = .{};
            defer scratch.deinit(gpa);
            try testing.expect(bitstate.eligible(&p, tc.subj.len, 0));
            const r_bt = (try bitstate.run(gpa, &scratch, &p, tc.subj, 0, true)).?;
            const r_plain = try run_plain(gpa, &m, &p, tc.subj, 0, true);
            try testing.expectEqual(r_plain.matched, r_bt.matched);
            try testing.expectEqualSlices(i64, &r_plain.saved, &r_bt.saved);
        }
    }

    // 3. no_capture + match_and_exit parity with capturing program.
    {
        const pats = [_][]const u8{ "", "needle", "(foo|bar)\\d+", "(?<=a)b", "a.*$", "^[a-z]+$" };
        const subjs = [_][]const u8{ "", "needle", "zzz bar42", "ab", "a123", "hello", "123" };
        for (pats) |pat| {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const p_cap = try create(arena.allocator(), pat, .{});
            const p_nc = try create(arena.allocator(), pat, .{ .no_capture = true });
            var m_cap = try Machine.init(gpa, &p_cap, 1 << 20);
            defer m_cap.deinit(gpa);
            var m_nc = try Machine.init(gpa, &p_nc, 1 << 20);
            defer m_nc.deinit(gpa);
            for (subjs) |s| {
                const rc = try run_plain(gpa, &m_cap, &p_cap, s, 0, true);
                const rnc = try run(gpa, &m_nc, &p_nc, s, 0, true);
                const rnc_plain = try run_plain(gpa, &m_nc, &p_nc, s, 0, true);
                try testing.expectEqual(rc.matched, rnc.matched);
                try testing.expectEqual(rc.matched, rnc_plain.matched);
            }
        }
    }

    // 4. MultiLiteral prefilter activation in pike.zig on top-level alternations.
    {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const p = try create(arena.allocator(), "alpha\\d+|beta\\d+|gamma\\d+", .{});
        try testing.expect(p.facts.multi.enabled);
        var m = try Machine.init(gpa, &p, 1 << 20);
        defer m.deinit(gpa);
        const long_subj = ".................................................. gamma77 trailing";
        const r_fast = try run(gpa, &m, &p, long_subj, 0, true);
        const r_plain = try run_plain(gpa, &m, &p, long_subj, 0, true);
        try testing.expect(r_fast.matched);
        try testing.expectEqualSlices(i64, &r_plain.saved, &r_fast.saved);
    }

    // 5. Unicode \p{...} / \P{...} / \pL / \PL outside and inside [...], with (?i) and errors.
    {
        const u_cases = [_]struct { pat: []const u8, subj: []const u8, want: ?[]const u8, ci: bool = false }{
            .{ .pat = "\\p{L}+", .subj = "123 café_456", .want = "café" },
            .{ .pat = "\\pL+", .subj = "99 Δέλτα!", .want = "Δέλτα" },
            .{ .pat = "\\p{Lu}+", .subj = "abc ABC def", .want = "ABC" },
            .{ .pat = "\\p{Lu}+", .subj = "abc def", .want = "abc", .ci = true },
            .{ .pat = "\\p{Nd}+", .subj = "id=4209!", .want = "4209" },
            .{ .pat = "\\P{ASCII}+", .subj = "hi 世界!", .want = "世界" },
            .{ .pat = "\\p{Greek}+", .subj = "abc αβγ 123", .want = "αβγ" },
            .{ .pat = "\\p{Script=Cyrillic}+", .subj = "hi Привет!", .want = "Привет" },
            .{ .pat = "\\p{Han}+", .subj = "a 漢字 b", .want = "漢字" },
            .{ .pat = "\\p{Hiragana}+", .subj = "x かな y", .want = "かな" },
            .{ .pat = "\\p{White_Space}+", .subj = "a\u{00A0}b", .want = "\u{00A0}" },
            .{ .pat = "[\\p{L}\\p{N}_]+", .subj = "---ação_99---", .want = "ação_99" },
            .{ .pat = "[\\P{Nd}]+", .subj = "123abc456", .want = "abc" },
            .{ .pat = "\\PL+", .subj = "abc123def", .want = "123" },
        };
        for (u_cases) |tc| {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const p = try create(arena.allocator(), tc.pat, .{ .case_insensitive = tc.ci });
            var m = try Machine.init(gpa, &p, 1 << 20);
            defer m.deinit(gpa);
            const r_fast = try run(gpa, &m, &p, tc.subj, 0, true);
            const r_plain = try run_plain(gpa, &m, &p, tc.subj, 0, true);
            try testing.expectEqual(r_plain.matched, r_fast.matched);
            try testing.expectEqualSlices(i64, &r_plain.saved, &r_fast.saved);
            if (tc.want) |w| {
                try testing.expect(r_fast.matched);
                try testing.expectEqualStrings(
                    w,
                    tc.subj[@intCast(r_fast.saved[0])..@intCast(r_fast.saved[1])],
                );
            } else {
                try testing.expect(!r_fast.matched);
            }
        }

        // Invalid \p / \P syntax must return error.BadRegex.
        const bad_props = [_][]const u8{ "\\p{NotAProp}", "\\p{}", "\\p{L", "\\p1", "[a-\\p{L}]", "[\\p{Bogus}]" };
        for (bad_props) |bp| {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            try testing.expectError(error.BadRegex, create(arena.allocator(), bp, .{}));
        }
    }
    // Regression: match_all_and_escape re-queued alongside competing threads must deduplicate via busy_gen.
    {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const p_mae = try create(arena.allocator(), "a+z|.*$", .{});
        var m_mae = try Machine.init(gpa, &p_mae, 1 << 20);
        defer m_mae.deinit(gpa);
        const r_fast = try run(gpa, &m_mae, &p_mae, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", 0, true);
        const r_plain = try run_plain(gpa, &m_mae, &p_mae, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", 0, true);
        try testing.expect(r_fast.matched);
        try testing.expectEqualSlices(i64, &r_plain.saved, &r_fast.saved);
    }
}
test "pike: MultiLiteral activates on 50-branch wrapped word-boundary and lookbehind alternations" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var body: std.ArrayList(u8) = .empty;
    for (0..50) |i| {
        if (i > 0) try body.append(arena, '|');
        const ch: u8 = 'a' + @as(u8, @intCast(i % 26));
        try body.print(arena, "{c}_probe_fn_{d:0>2}", .{ ch, i });
    }
    const pat_wb = try std.fmt.allocPrint(arena, "\\b({s})\\b", .{body.items});
    const pat_lb = try std.fmt.allocPrint(arena, "(?<!fn )\\b(?<nm>{s})\\s*\\(", .{body.items});

    for ([_][]const u8{ pat_wb, pat_lb }) |pat| {
        const p = try create(arena, pat, .{});
        try testing.expect(p.facts.multi.enabled);
        try testing.expectEqual(@as(usize, 1), p.facts.multi.big.len);
        var m = try Machine.init(gpa, &p, 1 << 20);
        defer m.deinit(gpa);
        const subjects = [_][]const u8{
            "fn x_probe_fn_49(x: u32) void {}",
            "const y = x_probe_fn_49(42);",
            "unrelated_prefix_x_probe_fn_49_suffix(1)",
            "no match at all in this long filler line 0123456789",
        };
        for (subjects) |s| {
            const r_fast = try run(gpa, &m, &p, s, 0, true);
            const r_plain = try run_plain(gpa, &m, &p, s, 0, true);
            try testing.expectEqual(r_plain.matched, r_fast.matched);
            if (r_plain.matched) try testing.expectEqualSlices(i64, &r_plain.saved, &r_fast.saved);
        }
    }
}
