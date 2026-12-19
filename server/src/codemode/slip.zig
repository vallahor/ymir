//! Slip hints: after a syntax error, one line that names the fix of a common slip with the
//! corrected text. The slips: a quote inside a quoted string, a long string's closer inside its
//! text, a missing ',', a closer with no opener or a bracket left open, a quoted string that a
//! line break ends, and the operators != ! += and = of other languages. A hint is given only
//! when its fix is proven: the script with the fix parses whole, or fails only past the line
//! the fix ends on. When a closing delimiter does not match, name the opener without guessing
//! a fix.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Lexer = @import("../lua/lexer.zig");
const syntax_hint = @import("hint.zig");
const Parser = @import("../lua/parser.zig");
const Token = Lexer.Token;
const Tk = Lexer.Tk;
const ch = Lexer.ch;

/// The bytes of a text that a hint quotes; a longer text shows its ends.
pub const SHOW_MAX: usize = 48;
/// The bytes of the line before a fix that its view shows.
pub const VIEW_BEFORE: usize = 24;
/// The closers of a long string tried as the one its text meant.
pub const CLOSERS_MAX: u32 = 8;

/// The tokens before the error's token.
const Scan = struct {
    /// The token before the error's (kind 0: none).
    prev: Token = NONE,
    /// The last long string (kind 0: none).
    long: Token = NONE,
    /// The brackets still open.
    open: std.ArrayList(Token) = .empty,
    /// The opener of the last bracket closed (kind 0: none).
    closed: Token = NONE,
};

const NONE: Token = .{ .kind = ch(0), .start = 0, .end = 0, .line = 0 };

/// The work of one search: the arena of its texts and one parser for the scan and the fixes.
const Slip = struct {
    arena: Allocator,
    parser: *Parser,
    src: []const u8,
    at: Token,
    message: []const u8,
    scan: Scan = .{},
};

/// The slip hint of the syntax error of `src`, or "" when there is no error or no slip is
/// proven. The texts and the parses live in `arena`.
pub fn hint(arena: Allocator, src: []const u8) Allocator.Error![]const u8 {
    var parser: Parser = undefined;
    parser.init(arena);
    defer parser.deinit();
    if (try parser.parse(src, .{})) return "";
    const failure = parser.err();
    if (failure.kind != .syntax) return "";
    if (std.mem.find(u8, failure.message, "invalid escape sequence") != null) {
        const err_msg = try arena.dupe(u8, failure.message);
        if (try invalid_escape_slip(arena, &parser, src, err_msg)) |text| return text;
    }
    const at = parser.error_token() orelse {
        if (std.mem.find(u8, failure.message, ": unfinished long string") != null) {
            return syntax_hint.long_hint(arena, src);
        }
        return "";
    };
    if (at.end > src.len) return "";
    const message = try arena.dupe(u8, failure.message);
    const unfinished_quote = std.mem.find(u8, message, ": unfinished string") != null;
    var slip: Slip = .{
        .arena = arena,
        .parser = &parser,
        .src = src,
        .at = at,
        .message = message,
    };
    if (try scan_to(&slip)) {
        if (try long_slip(&slip)) |text| return text;
    } else if (!unfinished_quote) {
        return "";
    }
    if (unfinished_quote) {
        if (at.kind == .string and at.end < src.len and
            (src[at.end] == '\n' or src[at.end] == '\r'))
        {
            return arena.print(
                "line {d}: a quoted string ends at its line: text over several lines goes in a " ++
                    "long string, [=[ ... ]=] (or \\n for each line break)",
                .{at.line},
            );
        }
        return "";
    }
    if (try quote_slip(&slip)) |text| return text;
    if (try operator_slip(&slip)) |text| return text;
    if (try comma_slip(&slip)) |text| return text;
    if (try closer_slip(&slip)) |text| return text;
    return mismatched_closer(&slip);
}

/// Reads the tokens before the error's: the one before it, the last long string and the
/// brackets open there. False when a closer does not match its opener (the parse stopped
/// there).
fn scan_to(slip: *Slip) Allocator.Error!bool {
    const src = slip.src;
    try slip.parser.lex_only(src);
    // Each token takes at least one byte: bounded by the source.
    while (true) {
        const t = slip.parser.lx.scan() catch |e| switch (e) {
            error.ParseFailed => break,
            error.OutOfMemory => return error.OutOfMemory,
        };
        if (t.kind == .eos or t.start >= slip.at.start) break;
        if (t.kind == ch('{') or t.kind == ch('(') or t.kind == ch('[')) {
            try slip.scan.open.append(slip.arena, t);
        } else if (t.kind == ch('}') or t.kind == ch(')') or t.kind == ch(']')) {
            const open = slip.scan.open.items;
            if (open.len == 0 or closer_of(open[open.len - 1].kind) != t.kind) {
                if (slip.scan.long.kind != ch(0)) break;
                return false;
            }
            slip.scan.closed = slip.scan.open.pop().?;
        } else if (t.kind == .string and src[t.start] == '[') {
            slip.scan.long = t;
        }
        slip.scan.prev = t;
    }
    return true;
}

/// The fix `src[from..to]` -> `with` as a proven slip: the script with it parses whole, or
/// fails at a token past the line the fix ends on. Null when it is not proven.
fn fixed(
    slip: *Slip,
    from: usize,
    to: usize,
    with: []const u8,
    text: []const u8,
) Allocator.Error!?[]const u8 {
    const src = slip.src;
    const whole = try std.mem.concat(slip.arena, u8, &.{ src[0..from], with, src[to..] });
    if (try slip.parser.parse(whole, .{})) return text;
    const end = from + with.len;
    const eol = std.mem.findScalar(u8, whole[end..], '\n') orelse return null;
    const failure = slip.parser.err();
    if (failure.kind != .syntax) return null;
    // The lexer now records the opening quote for the hint, but EOF is not partial proof.
    if (std.mem.endsWith(u8, failure.message, ": unfinished string near <eof>")) return null;
    const e = slip.parser.error_token() orelse return null;
    if (e.start <= end + eol or e.start >= whole.len or e.kind == .eos) return null;
    return text;
}

fn count_non_overlapping(haystack: []const u8, needle: []const u8) usize {
    assert(needle.len > 0);
    var count: usize = 0;
    var i: usize = 0;
    while (std.mem.find(u8, haystack[i..], needle)) |at| {
        count += 1;
        i += at + needle.len;
    }
    return count;
}

/// A long string's text closed early: it holds the closer of its own delimiter, so the string
/// ended there.
fn long_slip(slip: *Slip) Allocator.Error!?[]const u8 {
    const src = slip.src;
    const l = slip.scan.long;
    if (l.kind != .string) return null;
    const open = Lexer.scan_long_open(src, l.start) orelse return null;
    const delim_len = open.body - l.start;
    if (l.end < l.start + 2 * delim_len or l.end > src.len) return null;
    const is_level0 = switch (open.delim) {
        .level => |lvl| lvl == 0,
        .tag => false,
    };
    const opener = src[l.start .. l.start + delim_len];
    const close = src[l.end - delim_len .. l.end];
    const l_body = src[l.start + delim_len .. l.end - delim_len];
    const nested_openers = if (!is_level0) count_non_overlapping(l_body, opener) else 0;
    const has_nested = nested_openers > 0;
    var open_count: usize = nested_openers;

    const level0_adjacent = is_level0 and l.end < src.len and src[l.end] == ']';
    var from: usize = if (level0_adjacent) l.end - 1 else l.end;
    var tried: u32 = 0;
    while (from < src.len and tried < CLOSERS_MAX) {
        const next_close_rel = std.mem.find(u8, src[from..], close) orelse return null;
        const next_open_rel = std.mem.find(u8, src[from..], opener);
        if (next_open_rel != null and next_open_rel.? < next_close_rel) {
            if (!has_nested) return null;
            open_count += 1;
            from += next_open_rel.? + opener.len;
            continue;
        }
        const pos = from + next_close_rel;
        const end = pos + close.len;
        from = if (level0_adjacent and pos < l.end) pos + 1 else end;

        if (has_nested and open_count > 1) {
            open_count -= 1;
            continue;
        }
        if (has_nested and open_count == 1) {
            open_count = 0;
        }
        tried += 1;
        // the error is past the text the string could mean
        if (slip.at.start > pos and !(level0_adjacent and slip.at.start <= end)) continue;
        // for [[...]], that closer belongs to index brackets
        const after = if (pos >= l.end) src[l.end..pos] else "";
        if (is_level0 and std.mem.countScalar(u8, after, '[') > std.mem.countScalar(
            u8,
            after,
            ']',
        )) return null;
        const body = src[l.start + delim_len .. pos];
        const tag = try safe_long_tag(slip.arena, body);
        const early = l.line + @as(
            i32,
            @intCast(std.mem.countScalar(u8, src[l.start..l.end], '\n')),
        );
        const text = try slip.arena.print(
            "line {d}: the {s} string of line {d} ends at the {s} on line {d}, which its own " ++
                "text holds: wrap it in a tagged raw string, [={s}[ ... ]={s}]",
            .{ slip.at.line, opener, l.line, close, early, tag, tag },
        );
        const with = try slip.arena.print("[={s}[{s}]={s}]", .{ tag, body, tag });
        if (try fixed(slip, l.start, end, with, text)) |proven| return proven;
    }
    return null;
}

/// A quoted string that its own quote ended early: a word follows its closing quote at once,
/// and the string as meant ends at a later quote of its line.
fn quote_slip(slip: *Slip) Allocator.Error!?[]const u8 {
    const src = slip.src;
    const at = slip.at;
    const pv = slip.scan.prev;
    if (pv.kind != .string or at.start != pv.end) return null;
    const q = src[pv.start];
    if (q != '"' and q != '\'') return null;
    // a word, or a byte Lua has no token for (` $ @ ? and UTF-8): not an operator or a separator
    const kind = @backingInt(at.kind);
    if (kind < Lexer.FIRST_RESERVED and
        std.mem.findScalar(u8, "+-*/%^#&~|<>=(){}[];:,.\"'", @intCast(kind)) != null) return null;
    if (at.kind == .eos or at.kind == .string) return null;
    if (kind >= @backingInt(Tk.idiv) and kind <= @backingInt(Tk.dbcolon)) return null;
    const other: u8 = if (q == '"') '\'' else '"';
    const eol = line_end(src, at.start);
    var i: usize = at.start;
    while (i < eol) : (i += 1) {
        if (src[i] != q or src[i - 1] == '\\') continue;
        const body = src[pv.start + 1 .. i];
        const escaped = std.mem.findScalar(u8, body, '\\') != null;
        // exact forms only: a long string keeps \ as it is, the other quote must not occur in
        // the text
        var forms: [2][]const u8 = undefined;
        var count: usize = 0;
        if (!escaped) {
            const eq = try long_eq(slip.arena, body, 1);
            forms[count] = try slip.arena.print("[{s}[{s}]{s}]", .{ eq, body, eq });
            count += 1;
        }
        if (std.mem.findScalar(u8, body, other) == null) {
            forms[count] = try slip.arena.print("{c}{s}{c}", .{ other, body, other });
            count += 1;
        }
        if (count == 0) {
            forms[count] = try slip.arena.print(
                "{c}{s}{c}",
                .{ q, try escape_quote(slip.arena, body, q), q },
            );
            count += 1;
        }
        var shown = try show(slip.arena, forms[0]);
        if (count > 1) shown = try slip.arena.print(
            "{s} or {s}",
            .{ shown, try show(slip.arena, forms[1]) },
        );
        // with escapes no long string is the exact text: name the form that needs none
        if (escaped) shown = try slip.arena.print(
            "{s}, or the text as meant, with no escapes, in a long string [=[ ... ]=]",
            .{shown},
        );
        const text = try slip.arena.print(
            "line {d}: the {c} before {s} ends the string {c}...{c} early: write {s}",
            .{ at.line, q, try token_show(slip.arena, src, at), q, q, shown },
        );
        if (try fixed(slip, pv.start, i + 1, forms[0], text)) |proven| return proven;
    }
    return null;
}

/// = in an if or while condition.
fn operator_slip(slip: *Slip) Allocator.Error!?[]const u8 {
    const src = slip.src;
    const at = slip.at;
    const arena = slip.arena;
    if (at.kind != ch('=')) return null;
    const condition = std.mem.find(u8, slip.message, "'then' expected") != null or std.mem.find(
        u8,
        slip.message,
        "'do' expected",
    ) != null;
    if (!condition) return null;
    const before = try token_show(arena, src, slip.scan.prev);
    return fixed(
        slip,
        at.start,
        at.end,
        "==",
        try arena.print(
            "line {d}: = assigns; a comparison takes ==: {s} == {s}",
            .{ at.line, before, try operand_after(arena, src, at.end) },
        ),
    );
}

/// Two fields or arguments with no ',' between them.
fn comma_slip(slip: *Slip) Allocator.Error!?[]const u8 {
    const src = slip.src;
    const at = slip.at;
    const arena = slip.arena;
    const open = slip.scan.open.items;
    if (open.len == 0) return null;
    const top = open[open.len - 1].kind;
    const table = top == ch('{') and std.mem.find(u8, slip.message, "'}' expected") != null;
    const call = top == ch('(') and std.mem.find(u8, slip.message, "')' expected") != null;
    if (!table and !call) return null;
    const pv = slip.scan.prev;
    const value_end = switch (pv.kind) {
        .name, .string, .int, .float, .kw_true, .kw_false, .kw_nil, .dots, .kw_end => true,
        else => pv.kind == ch('}') or pv.kind == ch(')') or pv.kind == ch(']'),
    };
    if (!value_end) return null;
    const value_start = switch (at.kind) {
        .name,
        .string,
        .int,
        .float,
        .kw_true,
        .kw_false,
        .kw_nil,
        .kw_function,
        .kw_not,
        .dots,
        => true,
        else => at.kind == ch('{') or at.kind == ch('#') or (at.kind == ch('[') and table),
    };
    if (!value_start) return null;
    var start: usize = pv.start;
    if ((pv.kind == ch('}') or pv.kind == ch(')')) and slip.scan.closed.kind != ch(0)) start =
        name_start(src, slip.scan.closed.start);
    // the field's name: name = value
    var i = start;
    while (i > 0 and (src[i - 1] == ' ' or src[i - 1] == '\t')) i -= 1;
    if (i > 1 and src[i - 1] == '=' and std.mem.findScalar(u8, "=~<>", src[i - 2]) == null) {
        i -= 1;
        while (i > 0 and (src[i - 1] == ' ' or src[i - 1] == '\t')) i -= 1;
        const n = name_start(src, i);
        if (n < i) start = n;
    }
    var left: []const u8 = src[start..pv.end];
    if (std.mem.findScalarLast(u8, left, '\n')) |nl| left = try arena.print(
        "…{s}",
        .{left[nl + 1 ..]},
    );
    if (left.len > SHOW_MAX) {
        var k = left.len - SHOW_MAX;
        while (k < left.len and !code_point_start(left[k])) k += 1;
        left = try arena.print("…{s}", .{left[k..]});
    }
    const right = if (at.kind == ch('{')) "{...}" else try show(
        arena,
        src[at.start..item_end(src, at.end)],
    );
    const text = try arena.print(
        "line {d}: a ',' is missing between the {s}: write {s}, {s}",
        .{ at.line, if (table) "fields" else "arguments", left, right },
    );
    return fixed(slip, pv.end, pv.end, ",", text);
}

/// A closer with no opener (the call before it already ended), or a bracket still open where
/// the error is.
fn closer_slip(slip: *Slip) Allocator.Error!?[]const u8 {
    const src = slip.src;
    const at = slip.at;
    const arena = slip.arena;
    const scan = &slip.scan;
    const is_closer = at.kind == ch(')') or at.kind == ch('}') or at.kind == ch(']');
    if (scan.open.items.len == 0) {
        if (!is_closer) return null;
        const c = byte_of(at.kind);
        const view = try fix_view(arena, src, at.start, "");
        if (scan.closed.kind == ch(0) or scan.prev.kind != closer_of(scan.closed.kind)) {
            return fixed(
                slip,
                at.start,
                at.end,
                "",
                try arena.print(
                    "line {d}: this {c} closes nothing: drop it, {s}",
                    .{ at.line, c, view },
                ),
            );
        }
        const call = src[name_start(src, scan.closed.start)..scan.closed.end];
        const end = byte_of(closer_of(scan.closed.kind));
        var wrap: []const u8 = "";
        if (c == ')' and call.len > 1 and !std.mem.eql(u8, call, "text(")) wrap = try arena.print(
            ", or wrap the call: text({s}...{c})",
            .{ call, end },
        );
        return fixed(
            slip,
            at.start,
            at.end,
            "",
            try arena.print(
                "line {d}: this {c} closes nothing: {s}...{c} (line {d}) already ended at its " ++
                    "{c}; drop the {c}, {s}{s}",
                .{ at.line, c, call, end, scan.closed.line, end, c, view, wrap },
            ),
        );
    }
    const top = scan.open.items[scan.open.items.len - 1];
    const want = closer_of(top.kind);
    if (at.kind == want) return null;
    // the bracket closes after the token before the error (before it when that is a separator)
    var pos: usize = scan.prev.end;
    var after: []const u8 = "after";
    if (scan.prev.kind == ch(',') or scan.prev.kind == ch(';')) {
        pos = scan.prev.start;
        after = "before";
    }
    const with = &[_]u8{byte_of(want)};
    var where: []const u8 = if (at.kind == .eos) "the end" else try arena.print(
        "this {s}",
        .{try token_show(arena, src, at)},
    );
    // .field or :method after a closer: show the name too
    if (at.kind == ch('.') or at.kind == ch(':')) {
        var e: usize = at.end;
        while (e < src.len and Lexer.CHAR_CLASS[src[e]] & Lexer.CC_ALNUM != 0) e += 1;
        where = try arena.print("this {s}", .{try show(arena, src[at.start..e])});
    }
    const text = try arena.print(
        "line {d}: the {c} that opens at line {d} ({s}) is still open at {s}: close it with {c} " ++
            "{s} {s}, {s}",
        .{
            at.line,
            byte_of(top.kind),
            top.line,
            src[name_start(src, top.start)..top.end],
            where,
            byte_of(want),
            after,
            try token_show(arena, src, scan.prev),
            try fix_view(arena, src, pos, with),
        },
    );
    return fixed(slip, pos, pos, with, text);
}

/// If no fix was proven, the token scan can still name a mismatched opener.
fn mismatched_closer(slip: *const Slip) Allocator.Error![]const u8 {
    const at = slip.at.kind;
    if (at != ch(')') and at != ch('}') and at != ch(']')) return "";
    const open = slip.scan.open.getLastOrNull() orelse return "";
    if (open.kind != ch('(') and open.kind != ch('{')) return "";
    if (closer_of(open.kind) == at) return "";
    if (std.mem.find(u8, slip.message, "(to close ") != null) return "";
    return slip.arena.print(
        "the '{c}' opened at line {d} is still open at '{c}' (expected '{c}')",
        .{ byte_of(open.kind), open.line, byte_of(at), byte_of(closer_of(open.kind)) },
    );
}

fn closer_of(kind: Tk) Tk {
    if (kind == ch('{')) return ch('}');
    if (kind == ch('(')) return ch(')');
    return ch(']');
}

/// The byte of a single-byte token.
fn byte_of(kind: Tk) u8 {
    const value = @backingInt(kind);
    assert(value < Lexer.FIRST_RESERVED);
    return @intCast(value);
}

fn code_point_start(byte: u8) bool {
    return byte & 0xC0 != 0x80;
}

/// A short distinct tag whose tagged closer `]=<tag>]` does not occur in `text`.
fn safe_long_tag(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const candidates = [_][]const u8{ "raw", "edit", "code", "text", "block", "str" };
    for (candidates) |tag| {
        const closer = try arena.print("]={s}]", .{tag});
        if (std.mem.find(u8, text, closer) == null) return tag;
    }
    var n: u32 = 1;
    while (n <= 1024) : (n += 1) {
        const tag = try arena.print("raw{d}", .{n});
        const closer = try arena.print("]={s}]", .{tag});
        if (std.mem.find(u8, text, closer) == null) return tag;
    }
    return "raw0";
}

/// The = signs of the lowest long string level from `min` whose closer `text` does not hold.
fn long_eq(arena: Allocator, text: []const u8, min: usize) Allocator.Error![]const u8 {
    var level = min;
    // A closer of `level` signs is `level` + 2 bytes of `text`: bounded by its length.
    while (level + 2 <= text.len) : (level += 1) {
        const closer = try arena.alloc(u8, level + 2);
        @memset(closer, '=');
        closer[0] = ']';
        closer[closer.len - 1] = ']';
        if (std.mem.find(u8, text, closer) == null) break;
    }
    const signs = try arena.alloc(u8, level);
    @memset(signs, '=');
    return signs;
}
/// `text` with each `q` that no \ escapes escaped.
fn escape_quote(arena: Allocator, text: []const u8, q: u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\' and i + 1 < text.len) {
            try out.append(arena, text[i]);
            i += 1;
        } else if (text[i] == q) {
            try out.append(arena, '\\');
        }
        try out.append(arena, text[i]);
    }
    return out.items;
}

/// The start of the dotted name (or method name) that ends at `end`.
fn name_start(src: []const u8, end: usize) usize {
    var i = end;
    while (i > 0 and (Lexer.CHAR_CLASS[src[i - 1]] & Lexer.CC_ALNUM != 0 or
        src[i - 1] == '.' or src[i - 1] == ':')) i -= 1;
    return i;
}

fn line_end(src: []const u8, from: usize) usize {
    const e = std.mem.findScalar(u8, src[from..], '\n') orelse return src.len;
    return from + e;
}

/// The end of the field or argument that starts before `from`: the next , ; } ) or line break.
fn item_end(src: []const u8, from: usize) usize {
    const e = std.mem.findAny(u8, src[from..], ",;})\n") orelse return src.len;
    return from + e;
}

/// The operand that follows `from` on its line, up to the next space, bracket or separator.
fn operand_after(arena: Allocator, src: []const u8, from: usize) Allocator.Error![]const u8 {
    var i = from;
    while (i < src.len and (src[i] == ' ' or src[i] == '\t')) i += 1;
    const e = std.mem.findAny(u8, src[i..], " \t\n,;)}") orelse return show(arena, src[i..]);
    return show(arena, src[i .. i + e]);
}

/// A token's text as a hint shows it: whole UTF-8 characters, its ends when long.
fn token_show(arena: Allocator, src: []const u8, t: Token) Allocator.Error![]const u8 {
    var end: usize = t.end;
    while (end < src.len and !code_point_start(src[end])) end += 1;
    return show(arena, src[t.start..end]);
}

/// The line around a fix as it reads with the fix: "write …x}}}" (the bytes before it on its
/// line, then the fix).
fn fix_view(
    arena: Allocator,
    src: []const u8,
    from: usize,
    with: []const u8,
) Allocator.Error![]const u8 {
    var start = from;
    while (start > 0 and from - start < VIEW_BEFORE and src[start - 1] != '\n') start -= 1;
    while (start < from and !code_point_start(src[start])) start += 1;
    const lead = if (start > 0 and src[start - 1] != '\n') "…" else "";
    return arena.print("write {s}{s}{s}", .{ lead, src[start..from], with });
}

/// Suggests long brackets `[=[...]=]` when a quoted string fails on an invalid backslash
/// escape such as `"\d+"` or `"C:\path"`.
fn invalid_escape_slip(
    arena: Allocator,
    parser: *Parser,
    src: []const u8,
    message: []const u8,
) Allocator.Error!?[]const u8 {
    const line_no = message_line(message);
    var line_start: usize = 0;
    var cur_line: u32 = 1;
    while (cur_line < line_no and line_start < src.len) {
        const nl = std.mem.findScalarPos(u8, src, line_start, '\n') orelse return null;
        line_start = nl + 1;
        cur_line += 1;
    }
    const eol = line_end(src, line_start);
    var pos: usize = line_start;
    while (pos < eol) : (pos += 1) {
        const q = src[pos];
        if (q != '"' and q != '\'') continue;
        var i: usize = pos + 1;
        var has_backslash = false;
        var escaped = false;
        var close: ?usize = null;
        while (i < eol) : (i += 1) {
            if (escaped) {
                escaped = false;
                continue;
            }
            if (src[i] == '\\') {
                has_backslash = true;
                escaped = true;
                continue;
            }
            if (src[i] == q) {
                close = i;
                break;
            }
        }
        const end_quote = close orelse return null;
        if (!has_backslash) {
            pos = end_quote;
            continue;
        }
        const body = src[pos + 1 .. end_quote];
        const eq = try long_eq(arena, body, 1);
        const replacement = try arena.print("[{s}[{s}]{s}]", .{ eq, body, eq });
        const whole = try std.mem.concat(
            arena,
            u8,
            &.{ src[0..pos], replacement, src[end_quote + 1 ..] },
        );
        const ok = try parser.parse(whole, .{});
        if (!ok) {
            const err_tok = parser.error_token() orelse {
                pos = end_quote;
                continue;
            };
            const end_after = pos + replacement.len;
            const line_after = std.mem.findScalar(u8, whole[end_after..], '\n') orelse {
                pos = end_quote;
                continue;
            };
            if (err_tok.start <= end_after + line_after or err_tok.kind == .eos) {
                pos = end_quote;
                continue;
            }
        }
        const text = try arena.print(
            "line {d}: invalid backslash escape in quoted string; use long brackets: {s}",
            .{ line_no, try show(arena, replacement) },
        );
        return text;
    }
    return null;
}

const RuntimeSlip = enum { len, null_kw, none_kw };

/// One-line runtime hint for common JS/Python/Go habits that parse as valid Lua (`len(x)`,
/// `null`, `None`). Returns "" when none applies.
pub fn runtime_hint(
    arena: Allocator,
    src: []const u8,
    message: []const u8,
) Allocator.Error![]const u8 {
    if (src.len == 0 or message.len == 0) return "";
    const kind: RuntimeSlip = if (std.mem.find(u8, message, "global 'len'") != null)
        .len
    else if (std.mem.find(u8, message, "global 'null'") != null)
        .null_kw
    else if (std.mem.find(u8, message, "global 'None'") != null)
        .none_kw
    else
        return "";

    const line_no = message_line(message);
    const line_text = source_line(src, line_no) orelse return "";
    const trimmed = std.mem.trim(u8, line_text, " \t\r");
    if (trimmed.len == 0) return "";

    switch (kind) {
        .len => {
            const fixed_line = try rewrite_len_call(arena, trimmed) orelse return "";
            return arena.print(
                "line {d}: Lua uses # for length, not len(): {s}",
                .{ line_no, try show(arena, fixed_line) },
            );
        },
        .null_kw, .none_kw => {
            const bad = if (kind == .null_kw) "null" else "None";
            const fixed_line = try replace_word(arena, trimmed, bad, "nil") orelse return "";
            return arena.print(
                "line {d}: {s} is nil in Lua: {s}",
                .{ line_no, bad, try show(arena, fixed_line) },
            );
        },
    }
}

fn message_line(message: []const u8) u32 {
    const marker = "]:";
    const at = std.mem.find(u8, message, marker) orelse return 1;
    const rest = message[at + marker.len ..];
    const end = std.mem.findScalar(u8, rest, ':') orelse return 1;
    return std.fmt.parseInt(u32, rest[0..end], 10) catch 1;
}

fn source_line(src: []const u8, want_line: u32) ?[]const u8 {
    if (want_line == 0) return null;
    var it = std.mem.splitScalar(u8, src, '\n');
    var n: u32 = 0;
    while (it.next()) |line| {
        n += 1;
        if (n == want_line) return line;
    }
    return null;
}

fn is_ident_byte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// Rewrites the first standalone `len(<arg>)` on `line` to `#<arg>`.
fn rewrite_len_call(arena: Allocator, line: []const u8) Allocator.Error!?[]const u8 {
    var pos: usize = 0;
    while (std.mem.findPos(u8, line, pos, "len(")) |at| : (pos = at + 4) {
        if (at > 0 and (is_ident_byte(line[at - 1]) or line[at - 1] == '.' or
            line[at - 1] == ':')) continue;
        var depth: u32 = 1;
        var i: usize = at + 4;
        while (i < line.len and depth > 0) : (i += 1) {
            if (line[i] == '(') {
                depth += 1;
            } else if (line[i] == ')') {
                depth -= 1;
            }
        }
        if (depth != 0) return null;
        const inner = std.mem.trim(u8, line[at + 4 .. i - 1], " \t");
        if (inner.len == 0) return null;
        const needs_parens = std.mem.findAny(u8, inner, " \t+-*/^") != null;
        if (needs_parens) {
            const out = try arena.print("{s}#({s}){s}", .{ line[0..at], inner, line[i..] });
            return out;
        }
        const out = try arena.print("{s}#{s}{s}", .{ line[0..at], inner, line[i..] });
        return out;
    }
    return null;
}

/// Replaces standalone identifier occurrences of `word` in `line` with `with`.
fn replace_word(
    arena: Allocator,
    line: []const u8,
    word: []const u8,
    with: []const u8,
) Allocator.Error!?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var pos: usize = 0;
    var changed = false;
    while (std.mem.findPos(u8, line, pos, word)) |at| {
        const left_ok = at == 0 or (!is_ident_byte(line[at - 1]) and line[at - 1] != '.');
        const end = at + word.len;
        const right_ok = end == line.len or !is_ident_byte(line[end]);
        if (left_ok and right_ok) {
            try out.appendSlice(arena, line[pos..at]);
            try out.appendSlice(arena, with);
            changed = true;
        } else {
            try out.appendSlice(arena, line[pos..end]);
        }
        pos = end;
    }
    if (!changed) return null;
    try out.appendSlice(arena, line[pos..]);
    return out.items;
}

/// `s`, or its ends around … when longer than SHOW_MAX bytes.
fn show(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (s.len <= SHOW_MAX) return s;
    var head: usize = SHOW_MAX * 2 / 3;
    while (head > 0 and !code_point_start(s[head])) head -= 1;
    var tail = s.len - (SHOW_MAX - head);
    while (tail < s.len and !code_point_start(s[tail])) tail += 1;
    return arena.print("{s}…{s}", .{ s[0..head], s[tail..] });
}

const testing = std.testing;

test "codemode slip: each slip gets its fix; an error the fix does not prove gets none" {
    const cases = [_][2][]const u8{
        // a quote inside a quoted string
        .{
            "text(read{path='it's'})",
            "line 1: the ' before s ends the string '...' early: write [=[it's]=] or \"it's\"",
        },
        .{
            "text(\"say \"hi\" now\")",
            "line 1: the \" before hi ends the string \"...\" early: write [=[say \"hi\" now]=] " ++
                "or 'say \"hi\" now'",
        },
        .{ "f{a=\"x \\\"y\\\" \"z\" w\", b=1}", "write 'x \\\"y\\\" \"z\" w'" },
        .{ "f{a=\"it's \\\"y\\\" \"z\" w\", b=1}", "write \"it's \\\"y\\\" \\\"z\\\" w\"" },
        // a long string's closer inside its text
        .{
            "edit{path=\"a\", old=[=[x = t[1]=] y]=], new=\"b\"}",
            "line 1: the [=[ string of line 1 ends at the ]=] on line 1, which its own text " ++
                "holds: wrap it in a tagged raw string, [=raw[ ... ]=raw]",
        },
        .{
            "x = [[a[b[1]]]]\nlocal y = 1",
            "wrap it in a tagged raw string, [=raw[ ... ]=raw]",
        },
        // a missing comma
        .{
            "text(read{path='a' limit=5})",
            "line 1: a ',' is missing between the fields: write path='a', limit=5",
        },
        .{ "f(a b)", "line 1: a ',' is missing between the arguments: write a, b" },
        .{
            "t = {\n  {a=1}\n  {b=2}\n}",
            "line 3: a ',' is missing between the fields: write {a=1}, {...}",
        },
        // a closer with no opener, a bracket left open
        .{
            "run{cmd=\"ls\"})",
            "line 1: this ) closes nothing: run{...} (line 1) already ended at its }; " ++
                "drop the ), write run{cmd=\"ls\"}, or wrap the call: " ++
                "text(run{...})",
        },
        .{
            "text(json.encode(load(\"g\")))}",
            "line 1: this } closes nothing: text(...) (line 1) already ended at its ); drop the " ++
                "}, write …(json.encode(load(\"g\")))",
        },
        .{ "text(read{path=\"a\", x=\"say \"hi:\" b\"})", "write [=[say \"hi:\" b]=]" },
        .{ "text(read{path='old':'x'})", "" },
        .{
            "text(grep{pattern=\"case \\\\\"get\\\\\"|x\", glob=\"*.odin\"})",
            "line 1: the \" before get ends the string \"...\" early: write 'case " ++
                "\\\\\"get\\\\\"|x', or the text as meant, with no escapes, in a long string " ++
                "[=[ ... ]=]",
        },
        .{
            "text(edit{path=\"a\", edits={{old=\"b\"}}.ok)",
            "line 1: the " ++
                "{ that opens at line 1 (edit{) is still open at this .ok: close it " ++
                "with } after }",
        },
        .{
            "edit{path=\"a\", old=\"b\"\nlocal x = 1",
            "line 2: the " ++
                "{ that opens at line 1 (edit{) is still open at this local: close it " ++
                "with } after \"b\", write edit{path=\"a\", old=\"b\"}",
        },
        .{
            "f(g(1)",
            "line 1: the ( that opens at line 1 (f() is still open at the end: close it with ) " ++
                "after ), write f(g(1))",
        },
        .{
            "text(\"a\"",
            "line 1: the ( that opens at line 1 (text() is still open at the end: close it with " ++
                ") after \"a\", write text(\"a\")",
        },
        // operators of other languages
        .{ "if a = 1 then end", "line 1: = assigns; a comparison takes ==: a == 1" },
        .{ "x = \"abc\ndef\"", "line 1: a quoted string ends at its line" },
        // no proven fix: no hint
        .{ "x = }", "" },
        .{ "x = = 1", "" },
        .{ "for i = 1 do end", "" },
        .{ "x = [[a]]\ny = 1 +\nz = t[a[1]]", "" },
        .{ "x = [=[a]=]\ny = 1 +\nz = [=[b]=]", "" },
        .{
            "local p = \"\\d+\"",
            "line 1: invalid backslash escape in quoted string; " ++
                "use long brackets: [=[\x5cd+]=]",
        },
        // no error: no hint
        .{ "text(\"a\" .. \"b\")", "" },
    };
    for (cases) |c| {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const got = try hint(arena_state.allocator(), c[0]);
        const ok = if (c[1].len == 0) got.len == 0 else std.mem.find(u8, got, c[1]) != null;
        if (!ok) std.debug.print("slip {s}:\n  want {s}\n  got  {s}\n", .{ c[0], c[1], got });
        try testing.expect(ok);
    }
}

test "codemode slip: runtime_hint rewrites len(x), null, and None on 1 line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const len_h = try runtime_hint(
        arena,
        "local t = {1, 2}\nlocal n = len(t)\n",
        "[string \"codemode\"]:2: attempt to call a nil value (global 'len')",
    );
    try testing.expectEqualStrings(
        "line 2: Lua uses # for length, not len(): local n = #t",
        len_h,
    );

    const null_h = try runtime_hint(
        arena,
        "if x == null then end",
        "[string \"codemode\"]:1: attempt to index a nil value (global 'null')",
    );
    try testing.expectEqualStrings(
        "line 1: null is nil in Lua: if x == nil then end",
        null_h,
    );

    const none_h = try runtime_hint(
        arena,
        "local y = None",
        "[string \"codemode\"]:1: attempt to index a nil value (global 'None')",
    );
    try testing.expectEqualStrings(
        "line 1: None is nil in Lua: local y = nil",
        none_h,
    );

    const unrelated = try runtime_hint(
        arena,
        "local y = foo()",
        "[string \"codemode\"]:1: attempt to call a nil value (global 'foo')",
    );
    try testing.expectEqualStrings("", unrelated);
}

test "codemode slip: long_slip handles leaked unbalanced closer and nested long strings" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // (a) Early-closed [=[...]=] with leaked unbalanced } before syntax error.
    const leaked_brace =
        "edit{path=\"a.zig\", lines={1,5}, replace=[=[\n" ++
        "const a = [=[ x ]=];\n" ++
        "}\n" ++
        "};\n" ++
        "const b = 1;\n" ++
        "]=]}";
    const h_brace = try hint(arena, leaked_brace);
    try testing.expectEqualStrings(
        "line 4: the [=[ string of line 1 ends at the ]=] on line 2, which its own text " ++
            "holds: wrap it in a tagged raw string, [=raw[ ... ]=raw]",
        h_brace,
    );

    // (b) Payload containing multiple nested [=[...]=] blocks yields the tagged raw string hint.
    const nested = "local s = [=[ a [=[ b ]=] c [=[ d ]=] e ]=]\nreturn s";
    const h_nested = try hint(arena, nested);
    try testing.expectEqualStrings(
        "line 1: the [=[ string of line 1 ends at the ]=] on line 1, which its own text " ++
            "holds: wrap it in a tagged raw string, [=raw[ ... ]=raw]",
        h_nested,
    );

    // (c) Early-closed tagged raw string names its full tag and suggests a distinct outer tag.
    const tagged = "edit{path=\"a\", replace=[=raw[x ]=raw] y]=raw]}";
    const h_tagged = try hint(arena, tagged);
    try testing.expectEqualStrings(
        "line 1: the [=raw[ string of line 1 ends at the ]=raw] on line 1, which its own text " ++
            "holds: wrap it in a tagged raw string, [=edit[ ... ]=edit]",
        h_tagged,
    );
}

test "codemode slip: long_slip detects trailing-bracket [[...]]]" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src = "return re.find_all(r.text, [[\\b(vim\\.[a-z]+)[\\(\\{]]]):map(f)";
    const h = try hint(arena, src);
    try testing.expect(std.mem.find(u8, h, "wrap it in a tagged raw string") != null);
}
