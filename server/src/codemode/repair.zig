//! The repairs of a script's source before its parse. Nothing runs before the parse ends, so a
//! repair never replays an effect.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const Lexer = @import("../lua/lexer.zig");
const Parser = @import("../lua/parser.zig");
const hint = @import("hint.zig");
const VALID_ESCAPES = "abfnrtvz\\\"'\n\r0123456789";

/// `code` with its short strings repaired; `code` itself when nothing changes. A backslash
/// before a character that is no Lua escape becomes `\\`, so a regex such as
/// `'fn poll|emit\('` keeps the backslash it holds. A raw line break inside a quoted string
/// that a later quote closes (a JavaScript habit) gets a backslash before it: Lua reads `\`
/// and a line break as a line break, and the script keeps its line numbers. Long strings and
/// comments stay as they are.
pub fn escapes(arena: Allocator, code: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    // The bytes of `code` before `copied` are in `out`.
    var copied: usize = 0;
    var i: usize = 0;
    while (i < code.len) {
        const c = code[i];
        if (c == '-' and i + 1 < code.len and code[i + 1] == '-') {
            var end = std.mem.findScalarPos(u8, code, i, '\n') orelse code.len;
            if (i + 2 < code.len and code[i + 2] == '[') {
                if (Lexer.scan_long_open(code, i + 2)) |open| {
                    end = Lexer.skip_long_close(code, open) orelse code.len;
                }
            }
            i = end;
        } else if (c == '[' and Lexer.scan_long_open(code, i) != null) {
            const open = Lexer.scan_long_open(code, i).?;
            i = Lexer.skip_long_close(code, open) orelse code.len;
        } else if (c == '\'' or c == '"') {
            i = try short_string(arena, code, i, &out, &copied);
        } else {
            i += 1;
        }
    }
    // Each repair puts a backslash into `out`.
    if (out.items.len == 0) return code;
    try out.appendSlice(arena, code[copied..]);
    assert(out.items.len > code.len);
    return out.items;
}

/// A source whose long string closers were repaired, and the note that names each repair.
pub const Repaired = struct { source: []const u8, note: []const u8 };

/// The most closers one source gets repaired.
pub const LONG_REPAIRS_MAX: u32 = 16;
/// The most parses one repair tries.
const LONG_PARSES_MAX: u32 = 64;

const Attempt = struct { source: []const u8, note: []const u8, depth: u32 };
const Parse = enum { ok, unfinished_long, other };

/// `code`, which ends inside a long string, with each slipped closer of an unfinished long
/// string written at its opener's level, or null. A closer slips in three ways, at the first
/// closer-like token after the opener: `]==]` for a `[=[` string (another level), `=]` or `==]`
/// without the first `]`, and `]==` without the last `]` before `}`, `)` or `,`. A repair
/// counts only when the whole source then parses, and in one way only: `]==}` may mean `]==]}`
/// or `]==]`, so both are tried, and a source that parses both ways is not repaired.
pub fn long_closers(gpa: Allocator, arena: Allocator, code: []const u8) Allocator.Error!?Repaired {
    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    // Depth first, the first way of a closer first. A step pushes at most two attempts one level
    // deeper, so at most one waits per level.
    var stack: [LONG_REPAIRS_MAX + 2]Attempt = undefined;
    stack[0] = .{ .source = code, .note = "", .depth = 0 };
    var top: usize = 1;
    var found: ?Attempt = null;
    var parses: u32 = 0;
    while (top > 0) {
        top -= 1;
        const at = stack[top];
        if (parses == LONG_PARSES_MAX) return null;
        parses += 1;
        switch (try parse_of(gpa, at.source)) {
            .ok => {
                // A second way: the meant closer is not known.
                if (found != null) return null;
                found = at;
                continue;
            },
            .other => continue,
            .unfinished_long => {},
        }
        if (at.depth >= LONG_REPAIRS_MAX) continue;
        const s = at.source;
        const open = try hint.long_unfinished(scratch, s) orelse continue;
        if (open.comment) continue;
        const level = switch (open.delim) {
            .level => |n| n,
            .tag => continue,
        };
        const slip = hint.long_slip(s, open.body, level) orelse continue;
        const eq = try hint.equals(scratch, level);
        const closer = try scratch.print("]{s}]", .{eq});
        var ends: [2]usize = .{ slip.end, 0 };
        var count: usize = 1;
        // ]==} or ]==): the last ] left out, or typed as } or ).
        if (s[slip.end - 1] != ']' and slip.end < s.len and
            (s[slip.end] == '}' or s[slip.end] == ')'))
        {
            ends[1] = slip.end + 1;
            count = 2;
        }
        // The last pushed is tried first.
        var k = count;
        while (k > 0) {
            k -= 1;
            const end = ends[k];
            const step = try scratch.print(
                "line {d}: {s} read as {s}, the end of the [{s}[ string of line {d}",
                .{
                    hint.line_at(s, slip.start),
                    s[slip.start..end],
                    closer,
                    eq,
                    hint.line_at(s, open.open),
                },
            );
            const note = if (at.note.len == 0) step else try std.mem.concat(
                scratch,
                u8,
                &.{ at.note, "; ", step },
            );
            assert(top < stack.len);
            stack[top] = .{
                .source = try std.mem.concat(scratch, u8, &.{ s[0..slip.start], closer, s[end..] }),
                .note = note,
                .depth = at.depth + 1,
            };
            top += 1;
        }
    }
    const fix = found orelse return null;
    // The source parsed as it came.
    if (fix.depth == 0) return null;
    return .{ .source = try arena.dupe(u8, fix.source), .note = try arena.dupe(u8, fix.note) };
}

fn parse_of(gpa: Allocator, source: []const u8) Allocator.Error!Parse {
    var parser: Parser = undefined;
    parser.init(gpa);
    defer parser.deinit();
    if (try parser.parse(source, .{})) return .ok;
    if (std.mem.find(
        u8,
        parser.err().message,
        "unfinished long string",
    ) != null) return .unfinished_long;
    return .other;
}

/// Maximum candidate closers tested per early-closed long string.
const EARLY_CLOSERS_MAX: u32 = 16;

const EarlyParse = union(enum) {
    ok,
    unfinished_long,
    syntax: Lexer.Token,
    other,
};

fn early_parse_of(gpa: Allocator, source: []const u8) Allocator.Error!EarlyParse {
    var parser: Parser = undefined;
    parser.init(gpa);
    defer parser.deinit();
    if (try parser.parse(source, .{})) return .ok;
    const failure = parser.err();
    if (failure.kind != .syntax) return .other;
    if (std.mem.find(u8, failure.message, "unfinished long string") != null) {
        return .unfinished_long;
    }
    const at = parser.error_token() orelse return .other;
    if (at.end > source.len) return .other;
    return .{ .syntax = at };
}

fn closer_of_bracket(kind: Lexer.Tk) Lexer.Tk {
    if (kind == Lexer.ch('{')) return Lexer.ch('}');
    if (kind == Lexer.ch('(')) return Lexer.ch(')');
    return Lexer.ch(']');
}

/// Scans tokens before `at_start` and returns the last long string of level >= 1 (`[=[`, `[==[`,
/// ...), or a level-0 long string (`[[...]]`) followed immediately by `]` (`[[...]]]`), or null.
fn last_long_string_before(
    gpa: Allocator,
    scratch: Allocator,
    src: []const u8,
    at_start: usize,
) Allocator.Error!?Lexer.Token {
    var parser: Parser = undefined;
    parser.init(gpa);
    defer parser.deinit();
    try parser.lex_only(src);
    var open: std.ArrayList(Lexer.Tk) = .empty;
    var nested_long: ?Lexer.Token = null;
    var last_long: ?Lexer.Token = null;
    while (true) {
        const t = parser.lx.scan() catch |e| switch (e) {
            error.ParseFailed => break,
            error.OutOfMemory => return error.OutOfMemory,
        };
        if (t.kind == .eos or t.start >= at_start) break;
        if (t.kind == Lexer.ch('{') or t.kind == Lexer.ch('(') or t.kind == Lexer.ch('[')) {
            try open.append(scratch, t.kind);
        } else if (t.kind == Lexer.ch('}') or t.kind == Lexer.ch(')') or t.kind == Lexer.ch(']')) {
            if (open.items.len == 0 or
                closer_of_bracket(open.items[open.items.len - 1]) != t.kind)
            {
                if (nested_long != null or last_long != null) break;
                return null;
            }
            _ = open.pop();
        } else if (t.kind == .string and t.start + 3 < src.len and src[t.start] == '[' and
            (src[t.start + 1] == '=' or
                (src[t.start + 1] == '[' and t.end < src.len and src[t.end] == ']')))
        {
            if (long_level(src, t.start)) |lvl| {
                if (nested_long == null and lvl > 0) {
                    const dlen = lvl + 2;
                    if (t.end >= t.start + 2 * dlen and t.end <= src.len) {
                        const op = src[t.start .. t.start + dlen];
                        const body = src[t.start + dlen .. t.end - dlen];
                        if (std.mem.find(u8, body, op) != null) nested_long = t;
                    }
                }
                last_long = t;
            }
        }
    }
    return nested_long orelse last_long;
}

/// Returns the `=` signs of the lowest long string level >= `min` whose closer does not occur in
/// `body`.
fn safe_long_eq(arena: Allocator, body: []const u8, min: usize) Allocator.Error![]const u8 {
    var level = min;
    while (level + 2 <= body.len) : (level += 1) {
        const closer = try arena.alloc(u8, level + 2);
        @memset(closer, '=');
        closer[0] = ']';
        closer[closer.len - 1] = ']';
        if (std.mem.find(u8, body, closer) == null) break;
    }
    return hint.equals(arena, level);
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

/// Repairs early-closed long strings (`[=[ ... ]=] ... ]=]`, `[==[ ... ]==] ... ]==]`) whose own
/// text contains their closer, plus level-0 strings whose body ends in `]` (`[[...]]]`), upgrading
/// the outer delimiters to the next safe level iff a unique closer makes the whole source parse.
/// Other level-0 (`[[...]]`) cases stay in `slip.zig` hints because `]]` collides with brackets.
pub fn long_early_close(
    gpa: Allocator,
    arena: Allocator,
    code: []const u8,
) Allocator.Error!?Repaired {
    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    const EarlyAttempt = struct {
        source: []const u8,
        note: []const u8,
        depth: u32,
        min_err_start: usize,
    };

    var stack: std.ArrayList(EarlyAttempt) = .empty;
    try stack.append(scratch, .{ .source = code, .note = "", .depth = 0, .min_err_start = 0 });
    var found: ?EarlyAttempt = null;
    var parses: u32 = 0;

    while (stack.items.len > 0) {
        const at = stack.pop().?;
        if (parses == LONG_PARSES_MAX) return null;
        parses += 1;
        const err_start: usize = switch (try early_parse_of(gpa, at.source)) {
            .ok => {
                if (found != null) return null;
                found = at;
                continue;
            },
            .other => continue,
            .syntax => |tok| tok.start,
            .unfinished_long => blk: {
                const open = try hint.long_unfinished(scratch, at.source) orelse continue;
                if (open.comment) continue;
                break :blk open.open;
            },
        };
        if (at.depth >= LONG_REPAIRS_MAX) continue;
        if (at.depth > 0 and err_start < at.min_err_start) continue;

        const s = at.source;
        const l = try last_long_string_before(gpa, scratch, s, err_start) orelse continue;
        const level = long_level(s, l.start) orelse continue;
        const delim_len = level + 2;
        if (l.end < l.start + 2 * delim_len or l.end > s.len) continue;
        const level0_adjacent = level == 0 and l.end < s.len and s[l.end] == ']';
        if (level == 0 and !level0_adjacent) continue;

        const opener = s[l.start .. l.start + delim_len];
        const close = s[l.end - delim_len .. l.end];
        const l_body = s[l.start + delim_len .. l.end - delim_len];
        const nested_openers = if (level > 0) count_non_overlapping(l_body, opener) else 0;
        const has_nested = nested_openers > 0;
        var open_count: usize = nested_openers;

        var from: usize = if (level0_adjacent) l.end - 1 else l.end;
        const scan_end: usize = if (level0_adjacent) blk: {
            var run_end = l.end;
            while (run_end < s.len and s[run_end] == ']') run_end += 1;
            break :blk run_end;
        } else s.len;
        var tried: u32 = 0;
        while (from < scan_end and tried < EARLY_CLOSERS_MAX) {
            const next_close_rel = std.mem.find(u8, s[from..scan_end], close) orelse break;
            const next_open_rel = std.mem.find(u8, s[from..scan_end], opener);
            if (next_open_rel != null and next_open_rel.? < next_close_rel) {
                if (!has_nested) break;
                open_count += 1;
                from += next_open_rel.? + opener.len;
                continue;
            }
            const pos = from + next_close_rel;
            const end = pos + close.len;
            from = if (level0_adjacent) pos + 1 else end;

            if (has_nested and open_count > 1) {
                open_count -= 1;
                continue;
            }
            if (has_nested and open_count == 1) {
                open_count = 0;
            }
            tried += 1;
            if (err_start > pos and !(level0_adjacent and err_start <= end)) continue;
            const body = s[l.start + delim_len .. pos];
            const up = try safe_long_eq(scratch, body, level + 1);
            const upgraded = try scratch.print("[{s}[{s}]{s}]", .{ up, body, up });
            const repaired = try std.mem.concat(
                scratch,
                u8,
                &.{ s[0..l.start], upgraded, s[end..] },
            );
            const step = try scratch.print(
                "line {d}: {s}...{s} upgraded to [{s}[...]{s}] (closed early at line {d})",
                .{
                    hint.line_at(s, l.start),
                    opener,
                    close,
                    up,
                    up,
                    hint.line_at(s, l.end - delim_len),
                },
            );
            const note = if (at.note.len == 0) step else try std.mem.concat(
                scratch,
                u8,
                &.{ at.note, "; ", step },
            );
            try stack.append(scratch, .{
                .source = repaired,
                .note = note,
                .depth = at.depth + 1,
                .min_err_start = l.start + upgraded.len,
            });
        }
    }

    const fix = found orelse return null;
    if (fix.depth == 0) return null;
    return .{
        .source = try arena.dupe(u8, fix.source),
        .note = try arena.dupe(u8, fix.note),
    };
}

pub const LongFixed = struct { fixed: Repaired, label: []const u8 };

/// Repairs broken long strings: tries `long_closers` first on unfinished long strings, then falls
/// back to `long_early_close` for early-closed delimiters.
pub fn long_strings(
    gpa: Allocator,
    arena: Allocator,
    source: []const u8,
    message: []const u8,
) Allocator.Error!?LongFixed {
    if (std.mem.find(u8, message, "unfinished long string") != null) {
        if (try long_closers(gpa, arena, source)) |fixed| {
            return .{ .fixed = fixed, .label = "long string closers" };
        }
        if (try long_early_close(gpa, arena, source)) |fixed| {
            return .{ .fixed = fixed, .label = "long string delimiters" };
        }
        return null;
    }
    if (try long_early_close(gpa, arena, source)) |fixed| {
        return .{ .fixed = fixed, .label = "long string delimiters" };
    }
    return null;
}

/// The level of the long bracket `[=*[` at `i`, or null.
fn long_level(s: []const u8, i: usize) ?usize {
    assert(s[i] == '[');
    var j = i + 1;
    while (j < s.len and s[j] == '=') j += 1;
    if (j < s.len and s[j] == '[') return j - i - 1;
    return null;
}

/// Repairs the short string that opens at `start` and gives the index after it.
fn short_string(
    arena: Allocator,
    code: []const u8,
    start: usize,
    out: *std.ArrayList(u8),
    copied: *usize,
) Allocator.Error!usize {
    const quote = code[start];
    assert(quote == '\'' or quote == '"');
    var i = start + 1;
    while (i < code.len and code[i] != quote) {
        const c = code[i];
        if (c == '\n' or c == '\r') {
            // No later quote: the string is really unfinished, and Lua's error stays.
            if (std.mem.findScalarPos(u8, code, i, quote) == null) break;
            try insert_backslash(arena, code, i, out, copied);
            // \r\n and \n\r are one line break.
            const pair =
                i + 1 < code.len and (code[i + 1] == '\n' or code[i + 1] == '\r') and
                code[i + 1] != c;
            i += if (pair) 2 else 1;
            continue;
        }
        if (c != '\\' or i + 1 >= code.len) {
            i += 1;
            continue;
        }
        const e = code[i + 1];
        const hex = e == 'x' and i + 3 < code.len and std.ascii.isHex(
            code[i + 2],
        ) and std.ascii.isHex(code[i + 3]);
        const unicode = e == 'u' and i + 2 < code.len and code[i + 2] == '{';
        const valid = std.mem.findScalar(u8, VALID_ESCAPES, e) != null or hex or unicode;
        if (!valid) try insert_backslash(arena, code, i, out, copied);
        i += 2;
    }
    // The closing quote.
    if (i < code.len) i += 1;
    return i;
}

fn insert_backslash(
    arena: Allocator,
    code: []const u8,
    at: usize,
    out: *std.ArrayList(u8),
    copied: *usize,
) Allocator.Error!void {
    assert(at >= copied.*);
    try out.appendSlice(arena, code[copied.*..at]);
    try out.append(arena, '\\');
    copied.* = at;
}

test "codemode repair: the three closer slips of a long string are written at its level" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Another level.
    const level = (try long_closers(testing.allocator, arena, "local s=[=[x]==]\nreturn s")).?;
    try testing.expectEqualStrings("local s=[=[x]=]\nreturn s", level.source);
    try testing.expectEqualStrings(
        "line 1: ]==] read as ]=], the end of the [=[ string of line 1",
        level.note,
    );
    // The first ] left out.
    const first = (try long_closers(
        testing.allocator,
        arena,
        "local s=[=[#!/bin/sh\nexit \"$fail\"=]\nreturn s",
    )).?;
    try testing.expectEqualStrings(
        "line 2: =] read as ]=], the end of the [=[ string of line 1",
        first.note,
    );
    // The last ] left out before }: the } is the closer's, as only that way parses.
    const last = (try long_closers(
        testing.allocator,
        arena,
        "local t={s=[==[a.md]==},n=1}\nreturn t.s",
    )).?;
    try testing.expectEqualStrings("local t={s=[==[a.md]==],n=1}\nreturn t.s", last.source);
    try testing.expectEqualStrings(
        "line 1: ]==} read as ]==], the end of the [==[ string of line 1",
        last.note,
    );
    // Each string of the source, in turn.
    const two = (try long_closers(
        testing.allocator,
        arena,
        "local a=[===[x]=]\nlocal b=[===[y]=]\nreturn a..b",
    )).?;
    try testing.expectEqualStrings(
        "line 1: ]=] read as ]===], the end of the [===[ string of line 1; line 2: ]=] read as " ++
            "]===], the end of the [===[ string of line 2",
        two.note,
    );
}

test "codemode repair: no closer repair when it is unsure or the source still fails" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The text opens another long string: that closer may be its own.
    try testing.expect(
        try long_closers(testing.allocator, arena, "local s=[=[a [==[b]==] c\nreturn s") == null,
    );
    // The code ends inside the string with no closer-like token.
    try testing.expect(
        try long_closers(testing.allocator, arena, "local s=[=[never closed\nreturn s") == null,
    );
    // The repaired source does not parse.
    try testing.expect(
        try long_closers(testing.allocator, arena, "local s=[=[x=]\nreturn s(") == null,
    );
    // A source that parses needs no repair.
    try testing.expect(try long_closers(testing.allocator, arena, "local s=[=[x]=]") == null);
}

test "codemode repair: at most LONG_REPAIRS_MAX closers are repaired" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var code: std.ArrayList(u8) = .empty;
    for (0..LONG_REPAIRS_MAX) |_| try code.appendSlice(arena, "local _=[=[x]==]\n");
    try testing.expect(try long_closers(testing.allocator, arena, code.items) != null);
    try code.appendSlice(arena, "local _=[=[x]==]\n");
    try testing.expect(try long_closers(testing.allocator, arena, code.items) == null);
}

test "codemode repair: a backslash before no Lua escape is doubled" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings(
        "text(\"close\\\\(&.*db\")",
        try escapes(arena, "text(\"close\\(&.*db\")"),
    );
    try testing.expectEqualStrings(
        "local p='é\\\\q雪';text(p)",
        try escapes(arena, "local p='é\\q雪';text(p)"),
    );
}

test "codemode repair: a raw line break in a closed quoted string gets a backslash" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings(
        "local p=\"first\\\n雪\";text(p)",
        try escapes(arena, "local p=\"first\n雪\";text(p)"),
    );
    try testing.expectEqualStrings(
        "local p=\"a\\\r\nb\"",
        try escapes(arena, "local p=\"a\r\nb\""),
    );
    try testing.expectEqualStrings(
        "local p=\"\\\\q\";local s=\"a\\\nb\";text(p,s)",
        try escapes(arena, "local p=\"\\q\";local s=\"a\nb\";text(p,s)"),
    );
}

test "codemode repair: valid escapes, long strings, comments and an unfinished string stay" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const kept = [_][]const u8{
        "local p=[=[\\q]=];-- \"\\q\"\ntext(p)",
        "text(\"\\\\\\n\\t\\x41\\u{41}\\z\")",
        "--[[ \"\\q\" ]] local x = 1",
        "local p=\"a\nb",
    };
    for (kept) |code| {
        const repaired = try escapes(arena, code);
        try testing.expectEqual(code.ptr, repaired.ptr);
    }
}

test "codemode repair: early-closed long strings upgrade cleanly when unambiguous" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Nested [=[...]=] inside [=[...]=] upgrades to [==[...]==].
    const nested1 = (try long_early_close(
        testing.allocator,
        arena,
        "local s = [=[ outer [=[ inner ]=] tail ]=]\nreturn s",
    )).?;
    try testing.expectEqualStrings(
        "local s = [==[ outer [=[ inner ]=] tail ]==]\nreturn s",
        nested1.source,
    );
    try testing.expect(std.mem.find(u8, nested1.note, "[==[...]==]") != null);

    // 2. Nested [==[...]==] inside [==[...]==] upgrades to [===[...]===].
    const nested2 = (try long_early_close(
        testing.allocator,
        arena,
        "local s = [==[ outer [==[ inner ]==] tail ]==]\nreturn s",
    )).?;
    try testing.expectEqualStrings(
        "local s = [===[ outer [==[ inner ]==] tail ]===]\nreturn s",
        nested2.source,
    );
    try testing.expect(std.mem.find(u8, nested2.note, "[===[...]===]") != null);

    // 3. Multiple nested [=[...]=] blocks inside one outer [=[...]=].
    const multi_nested = (try long_early_close(
        testing.allocator,
        arena,
        "local s = [=[ a [=[ b ]=] c [=[ d ]=] e ]=]\nreturn s",
    )).?;
    try testing.expectEqualStrings(
        "local s = [==[ a [=[ b ]=] c [=[ d ]=] e ]==]\nreturn s",
        multi_nested.source,
    );

    // 4. Bare ]=] inside [=[...]=] (no inner opener) upgrades to [==[...]==].
    const bare = (try long_early_close(
        testing.allocator,
        arena,
        "local s = [=[ text with ]=] inside ]=]\nreturn s",
    )).?;
    try testing.expectEqualStrings(
        "local s = [==[ text with ]=] inside ]==]\nreturn s",
        bare.source,
    );

    // 5. Outer [=[ holding both ]=] and ]==] skips to [===[...]===].
    const skip_lvl = (try long_early_close(
        testing.allocator,
        arena,
        "edit{replace=[=[ text ]=] with [==[ inner ]==] end ]=]}",
    )).?;
    try testing.expectEqualStrings(
        "edit{replace=[===[ text ]=] with [==[ inner ]==] end ]===]}",
        skip_lvl.source,
    );
    const skip_nested = (try long_early_close(
        testing.allocator,
        arena,
        "local s = [=[ [=[ a ]=] and [==[ b ]==] end ]=]\nreturn s",
    )).?;
    try testing.expectEqualStrings(
        "local s = [===[ [=[ a ]=] and [==[ b ]==] end ]===]\nreturn s",
        skip_nested.source,
    );
}

test "codemode repair: early-closed long string refuses when ambiguous, separate, or invalid" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // 1. Ambiguous: two different closers both make the whole source parse cleanly.
    const ambig = "local s = [=[ a ]=] + ]=]\nlocal x = 1 -- ]=]\n";
    try testing.expect(try long_early_close(testing.allocator, arena, ambig) == null);
    // 2. Separate statements: must NOT swallow the next statement's [=[...]=].
    const separate = "local a = [=[ foo ]=] bad_tok\nlocal b = [=[ bar ]=]\n";
    try testing.expect(try long_early_close(testing.allocator, arena, separate) == null);

    // 3. Still fails to parse after upgrading (unrelated syntax error).
    const broken = "local s = [=[ a ]=] b ]=]\nreturn s(\n";
    try testing.expect(try long_early_close(testing.allocator, arena, broken) == null);

    // 4. Already valid source returns null.
    try testing.expect(
        try long_early_close(testing.allocator, arena, "local s = [=[ ok ]=]") == null,
    );
    // 5. Level 0 ([[...]]) stays unhandled by repair (left to slip.zig hint).
    try testing.expect(
        try long_early_close(testing.allocator, arena, "text(run({command=[[cd\n]]'path]]}))") ==
            null,
    );
}

test "codemode repair: level-0 trailing-bracket [[...]]] auto-repairs cleanly" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Real regression: regex ending in character class `]` wrapped in `[[...]]` -> `]]]`.
    const src =
        "return re.find_all(r.text, [[\\b(vim\\.[a-zA-Z0-9_.]+)\\s*[\\(\\{\"']]]):map(f)";
    const fixed = (try long_early_close(testing.allocator, arena, src)).?;
    try testing.expectEqualStrings(
        "return re.find_all(r.text, [=[\\b(vim\\.[a-zA-Z0-9_.]+)\\s*[\\(\\{\"']]=]):map(f)",
        fixed.source,
    );

    // Double trailing bracket `[[a[b]]]]` -> `[=[a[b]]]=]`.
    const dbl = "local s = [[a[b]]]]\nreturn s";
    const fixed_dbl = (try long_early_close(testing.allocator, arena, dbl)).?;
    try testing.expectEqualStrings("local s = [=[a[b]]]=]\nreturn s", fixed_dbl.source);
    // Valid Lua indexing with a long string (`t[ [[foo]] ]`) parses cleanly and is untouched.
    try testing.expect(
        try long_early_close(testing.allocator, arena, "return t[ [[foo]] ]") == null,
    );
}
test "codemode repair: long_strings repairs leaked unbalanced closer and unfinished opener" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // (a) Early-closed [=[...]=] in edit{} with leaked unbalanced } before syntax error.
    const leaked_brace =
        "edit{path=\"a.zig\", lines={1,5}, replace=[=[\n" ++
        "const a = [=[ x ]=];\n" ++
        "}\n" ++
        "};\n" ++
        "const b = 1;\n" ++
        "]=]}";
    const fixed_brace = (try long_strings(
        testing.allocator,
        arena,
        leaked_brace,
        "syntax error near '}'",
    )).?;
    try testing.expectEqualStrings("long string delimiters", fixed_brace.label);
    try testing.expectEqualStrings(
        "edit{path=\"a.zig\", lines={1,5}, replace=[==[\n" ++
            "const a = [=[ x ]=];\n" ++
            "}\n" ++
            "};\n" ++
            "const b = 1;\n" ++
            "]==]}",
        fixed_brace.fixed.source,
    );

    // (b) Early-closed [=[...]=] whose leaked payload exposes an unclosed long opener
    // (producing "unfinished long string" where long_closers cannot disambiguate).
    const leaked_open =
        "local s = [=[\n" ++
        "local a = [=[ ok ]=]\n" ++
        "local b = [==[ inner [=[ x ]=]\n" ++
        "]=]\n" ++
        "return s";
    const fixed_open = (try long_strings(
        testing.allocator,
        arena,
        leaked_open,
        "[string \"codemode\"]:3: unfinished long string (starting at line 3) near <eof>",
    )).?;
    try testing.expectEqualStrings("long string delimiters", fixed_open.label);
    try testing.expectEqualStrings(
        "local s = [==[\n" ++
            "local a = [=[ ok ]=]\n" ++
            "local b = [==[ inner [=[ x ]=]\n" ++
            "]==]\n" ++
            "return s",
        fixed_open.fixed.source,
    );

    // (c) Ambiguous case stays null through long_strings.
    const ambig = "local s = [=[ a ]=] + ]=]\nlocal x = 1 -- ]=]\n";
    try testing.expect(
        try long_strings(testing.allocator, arena, ambig, "syntax error near ']'") == null,
    );
}

test "repair escapes: leaves tagged raw strings and comments untouched" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const tagged =
        "local s = [=wf[\n" ++
        "local a = \"line1\n" ++
        "line2\"\n" ++
        "local re = '\\d+\\s+'\n" ++
        "]=wf]\n" ++
        "--[=note[\n" ++
        "\"unterminated\n" ++
        "quote\"\n" ++
        "]=note]\n" ++
        "return s";
    const out = try escapes(arena, tagged);
    try testing.expectEqualStrings(tagged, out);
}
