//! Non-recursive, allocation-free wildcard and path glob matchers.
//! `*` matches any text inside one segment (or string for `star_match`), `**` spans path
//! segments, and `|` separates alternatives. `/` and `\` are equivalent path separators.

const std = @import("std");
const assert = std.debug.assert;

/// How a matcher compares ASCII letters.
pub const Case = enum { exact, any };

pub fn same_byte(comptime case: Case, a: u8, b: u8) bool {
    return switch (case) {
        .exact => a == b,
        .any => std.ascii.toLower(a) == std.ascii.toLower(b),
    };
}

pub fn is_separator(byte: u8) bool {
    return byte == '/' or byte == '\\';
}

/// The end of the segment that starts at `start`: the next separator, or the text's end.
fn segment_end(text: []const u8, start: usize) usize {
    assert(start <= text.len);
    var end = start;
    while (end < text.len and !is_separator(text[end])) end += 1;
    assert(end <= text.len);
    return end;
}

/// The extension of the file name of `path`, without the dot; "" for no extension and for a
/// name that only starts or ends with a dot.
pub fn extension_of(path: []const u8) []const u8 {
    const base = if (std.mem.findScalarLast(u8, path, '/')) |idx| path[idx + 1 ..] else path;
    const dot = std.mem.findScalarLast(u8, base, '.') orelse return "";
    if (dot == 0 or dot + 1 >= base.len) return "";
    return base[dot + 1 ..];
}

/// `path` has one of the extensions of `list`: names split by commas, each with or without
/// its dot, in any letter case.
pub fn extension_matches(path: []const u8, list: []const u8) bool {
    const file_ext = extension_of(path);
    if (file_ext.len == 0) return false;
    var parts = std.mem.splitScalar(u8, list, ',');
    while (parts.next()) |raw_part| {
        var part = std.mem.trim(u8, raw_part, " \t");
        if (part.len > 0 and part[0] == '.') part = part[1..];
        if (part.len == 0) continue;
        if (std.ascii.eqlIgnoreCase(file_ext, part)) return true;
    }
    return false;
}

/// `*` is any text (also none); every other byte is itself. The classic one-backtrack loop:
/// a later star replaces an earlier one, so the work is at most `pattern.len * text.len`.
pub fn star_match(pattern: []const u8, text: []const u8) bool {
    return star_match_case(.exact, pattern, text);
}

pub fn star_match_case(comptime case: Case, pattern: []const u8, text: []const u8) bool {
    var p: usize = 0;
    var t: usize = 0;
    var star: ?usize = null;
    var mark: usize = 0;
    const steps_max = (pattern.len + 1) * (text.len + 1) + 1;
    var steps: usize = 0;
    while (t < text.len) : (steps += 1) {
        assert(p <= pattern.len);
        if (steps > steps_max) return false;
        if (p < pattern.len and pattern[p] == '*') {
            star = p;
            p += 1;
            mark = t;
        } else if (p < pattern.len and same_byte(case, pattern[p], text[t])) {
            p += 1;
            t += 1;
        } else if (star) |at| {
            assert(at < pattern.len);
            assert(mark <= t);
            p = at + 1;
            mark += 1;
            t = mark;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

/// `a|b*|c` against one word.
pub fn alternatives_match(pattern: []const u8, text: []const u8) bool {
    return alternatives_match_case(.exact, pattern, text);
}

pub fn alternatives_match_case(comptime case: Case, pattern: []const u8, text: []const u8) bool {
    var start: usize = 0;
    var at: usize = 0;
    while (at <= pattern.len) : (at += 1) {
        if (at < pattern.len and pattern[at] != '|') continue;
        assert(start <= at);
        if (star_match_case(case, pattern[start..at], text)) return true;
        start = at + 1;
    }
    return false;
}

/// A path glob against a path, segment by segment: `**` is any count of segments (also
/// none), `*` any text inside one segment, `a|b` alternatives inside one segment. `/` and `\`
/// both separate, so one pattern serves Windows paths. One backtrack point, as in
/// `star_match`, at segment level.
pub fn glob_match(pattern: []const u8, path: []const u8) bool {
    return glob_match_case(.exact, pattern, path);
}

pub fn glob_match_case(comptime case: Case, pattern: []const u8, path: []const u8) bool {
    var p: usize = 0;
    var s: usize = 0;
    var star_p: ?usize = null;
    var star_s: usize = 0;
    const steps_max = (pattern.len + 2) * (path.len + 2);
    var steps: usize = 0;
    while (s <= path.len) : (steps += 1) {
        if (steps > steps_max) return false;
        if (p <= pattern.len) {
            const p_end = segment_end(pattern, p);
            const segment = pattern[p..p_end];
            if (std.mem.eql(u8, segment, "**")) {
                // A final `**` takes every remaining segment.
                if (p_end == pattern.len) return true;
                p = p_end + 1;
                star_p = p;
                star_s = s;
                continue;
            }
            const s_end = segment_end(path, s);
            if (alternatives_match_case(case, segment, path[s..s_end])) {
                p = p_end + 1;
                s = s_end + 1;
                continue;
            }
        }
        if (star_p) |at| {
            assert(at <= pattern.len);
            assert(star_s <= s);
            star_s = segment_end(path, star_s) + 1;
            s = star_s;
            p = at;
            continue;
        }
        return false;
    }
    // The path is used up: the rest of the pattern may only be `**` segments.
    while (p <= pattern.len) : (steps += 1) {
        if (steps > steps_max) return false;
        const p_end = segment_end(pattern, p);
        if (!std.mem.eql(u8, pattern[p..p_end], "**")) return false;
        p = p_end + 1;
    }
    return true;
}

const testing = std.testing;

test "platform glob: star_match and glob_match cover segments, stars, and alternatives" {
    try testing.expect(star_match("*.zig", "main.zig"));
    try testing.expect(!star_match("*.zig", "main.c"));
    try testing.expect(star_match("a*b*c", "axxxbyyyc"));
    try testing.expect(glob_match("/p/**", "/p/a/b/c.txt"));
    try testing.expect(glob_match("/p/**", "/p"));
    try testing.expect(glob_match("/p/*.zig", "/p/a.zig"));
    try testing.expect(!glob_match("/p/*.zig", "/p/a/b.zig"));
    try testing.expect(glob_match("/p/**/*.db*", "/p/x/y/project.db-wal"));
    try testing.expect(glob_match("/p/**/settings.json", "/p/settings.json"));
    try testing.expect(glob_match("/p/src|docs/**", "/p/docs/a.md"));
    try testing.expect(!glob_match("/p/src/**", "/q/src/a"));
    try testing.expect(glob_match("C:/p/**", "C:\\p\\a"));
    try testing.expect(!glob_match("/p/a", "/p/a/b"));
}
