//! The repairs of a script's source before its parse. Nothing runs before the parse ends, so a
//! repair never replays an effect.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const Parser = @import("../lua/parser.zig");
const hint = @import("hint.zig");

/// The escapes of a Lua short string after a backslash; `x` needs two hex digits and `u` a `{`.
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
                if (long_level(code, i + 2)) |level| end = long_end(code, i + 2, level);
            }
            i = end;
        } else if (c == '[' and long_level(code, i) != null) {
            i = long_end(code, i, long_level(code, i).?);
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
        const slip = hint.long_slip(s, open.body, open.level) orelse continue;
        const eq = try hint.equals(scratch, open.level);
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

/// The level of the long bracket `[=*[` at `i`, or null.
fn long_level(s: []const u8, i: usize) ?usize {
    assert(s[i] == '[');
    var j = i + 1;
    while (j < s.len and s[j] == '=') j += 1;
    if (j < s.len and s[j] == '[') return j - i - 1;
    return null;
}

/// The index after the `]=*]` of `level` from `from`, or the end of `s`.
fn long_end(s: []const u8, from: usize, level: usize) usize {
    var i = from;
    while (i < s.len) : (i += 1) {
        if (s[i] != ']') continue;
        var j = i + 1;
        while (j < s.len and s[j] == '=') j += 1;
        if (j - i - 1 == level and j < s.len and s[j] == ']') return j + 1;
    }
    return s.len;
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
