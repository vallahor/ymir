//! The repairs of a script's source before its parse. Nothing runs before the parse ends, so a
//! repair never replays an effect.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const testing = std.testing;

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
fn short_string(arena: Allocator, code: []const u8, start: usize, out: *std.ArrayList(u8), copied: *usize) Allocator.Error!usize {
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
            const pair = i + 1 < code.len and (code[i + 1] == '\n' or code[i + 1] == '\r') and code[i + 1] != c;
            i += if (pair) 2 else 1;
            continue;
        }
        if (c != '\\' or i + 1 >= code.len) {
            i += 1;
            continue;
        }
        const e = code[i + 1];
        const hex = e == 'x' and i + 3 < code.len and std.ascii.isHex(code[i + 2]) and std.ascii.isHex(code[i + 3]);
        const unicode = e == 'u' and i + 2 < code.len and code[i + 2] == '{';
        const valid = std.mem.findScalar(u8, VALID_ESCAPES, e) != null or hex or unicode;
        if (!valid) try insert_backslash(arena, code, i, out, copied);
        i += 2;
    }
    // The closing quote.
    if (i < code.len) i += 1;
    return i;
}

fn insert_backslash(arena: Allocator, code: []const u8, at: usize, out: *std.ArrayList(u8), copied: *usize) Allocator.Error!void {
    assert(at >= copied.*);
    try out.appendSlice(arena, code[copied.*..at]);
    try out.append(arena, '\\');
    copied.* = at;
}

test "codemode repair: a backslash before no Lua escape is doubled" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("text(\"close\\\\(&.*db\")", try escapes(arena, "text(\"close\\(&.*db\")"));
    try testing.expectEqualStrings("local p='é\\\\q雪';text(p)", try escapes(arena, "local p='é\\q雪';text(p)"));
}

test "codemode repair: a raw line break in a closed quoted string gets a backslash" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("local p=\"first\\\n雪\";text(p)", try escapes(arena, "local p=\"first\n雪\";text(p)"));
    try testing.expectEqualStrings("local p=\"a\\\r\nb\"", try escapes(arena, "local p=\"a\r\nb\""));
    try testing.expectEqualStrings("local p=\"\\\\q\";local s=\"a\\\nb\";text(p,s)", try escapes(arena, "local p=\"\\q\";local s=\"a\nb\";text(p,s)"));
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
