//! Regex for Lua scripts (re.*) over pike.zig (a Pike VM: no backtracking, time
//! O(subject x program)).
//! Each run is priced before it starts:
//! - time: (bytes left + 1) x opcodes <= RUN_CELLS per run, and the cells of all runs in one
//!   request <= CALL_CELLS, checked after each run;
//! - memory: the VM copies a capture array at each Save it passes and frees nothing until the
//!   run ends; past RUN_BYTES of copies the request fails with a limit error.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const match = @import("match.zig");
const pike = @import("pike.zig");

pub const PATTERN_MAX = 4096; // REGEX_PATTERN_MAX
pub const DEPTH_MAX = 64; // REGEX_DEPTH_MAX: group nesting
pub const RUN_CELLS = 32 << 20; // REGEX_RUN_CELLS
pub const CALL_CELLS = 64 << 20; // REGEX_CALL_CELLS
pub const RUN_BYTES = 192 << 20; // REGEX_RUN_BYTES
pub const MATCHES_MAX = 10000; // REGEX_MATCHES_MAX
pub const INTS_MAX = 60000; // REGEX_INTS_MAX
pub const RESULT_MAX = 16 << 20; // REGEX_RESULT_MAX: a gsub result
/// The stack buffer of one compile; a larger compile goes on in the arena.
const COMPILE_BUFFER_SIZE = 16 << 10;

const MATCH_LIMIT_TEXT = "regex match limit: over 10000 matches; match per line (for l in string.lines(s)) or narrow the pattern";

/// The matches of pattern in s from byte init (0-based), at most
/// max_matches. out gets, per match, the byte offsets (start, end; -1 when a group did not
/// take part) of the whole match and of each group. flags: i (ignore case), x (ignore spaces),
/// b (bytes, not UTF-8), m (^ and $ at each line). strict: more than max_matches matches is
/// an error. out_max bounds out's length. last: where the previous match of the same scan
/// ended (-1: none): an empty match there is refused.
pub fn exec(gpa: Allocator, s: []const u8, pattern_in: []const u8, flag_text_in: []const u8, init: isize, max_matches: usize, out: *std.ArrayList(i64), strict: bool, out_max: usize, last: isize) Allocator.Error!match.Scanned {
    if (pattern_in.len > PATTERN_MAX) return .{ .groups = 0, .err = "pattern limit (4096 bytes)" };
    if (init < 0 or init > s.len) return .{ .groups = 0, .err = "init is past the end of the string" };
    var pattern = pattern_in;
    // (?i), (?m), (?x) or a mix at the start, as RE2 writes them: the same as the flags argument
    var inline_flags: []const u8 = "";
    if (std.mem.startsWith(u8, pattern, "(?")) {
        if (std.mem.findScalar(u8, pattern, ')')) |close| {
            if (close > 2 and std.mem.trimStart(u8, pattern[2..close], "imx").len == 0) {
                inline_flags = pattern[2..close];
                pattern = pattern[close + 1 ..];
            }
        }
    }
    var flags: pike.Flags = .{};
    var multiline = false;
    for ([_][]const u8{ flag_text_in, inline_flags }) |text| {
        for (text) |c| switch (c) {
            'i' => flags.case_insensitive = true,
            'x' => flags.ignore_whitespace = true,
            'b' => flags.unicode = false,
            'm' => multiline = true,
            else => return .{ .groups = 0, .err = "unknown flag: flags are i (ignore case), m (^ and $ at each line) and x (ignore spaces)" },
        };
    }
    if (check_syntax(pattern)) |e| return .{ .groups = 0, .err = e };
    // Unicode mode must not see invalid UTF-8; byte mode reads one byte per step
    if (!std.unicode.utf8ValidateSlice(s) or !std.unicode.utf8ValidateSlice(pattern)) flags.unicode = false;

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    // the compile's memory: a stack buffer first (no locked arena call per node), then the arena
    var compile_buffer: [COMPILE_BUFFER_SIZE]u8 = undefined;
    var compile_state: std.heap.BufferFirstAllocator = .init(&compile_buffer, arena_state.allocator());
    const arena = compile_state.allocator();
    var compiled = pattern;
    if (!flags.unicode) {
        // byte mode compiles literal runes to one byte: each pattern byte as its rune
        var b: std.ArrayList(u8) = .empty;
        for (pattern) |c| {
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(c, &buf) catch unreachable;
            try b.appendSlice(arena, buf[0..n]);
        }
        compiled = b.items;
    }
    const program = pike.create(arena, compiled, flags) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.ProgramTooBig => .{ .groups = 0, .err = "pattern too large once compiled (repeat counts multiply it)" },
        error.BadRegex => .{ .groups = 0, .err = BAD_REGEX_TEXT },
    };
    const groups = program.save_top / 2 + 1;
    var m = try pike.Machine.init(gpa, &program, RUN_BYTES);
    defer m.deinit(gpa);
    var scan: Scan = .{ .gpa = gpa, .m = &m, .p = &program, .groups = groups, .unicode = flags.unicode, .out = out, .out_max = out_max, .last_end = last };
    // m: each line (without its "\n") is a subject of its own, so ^ and $ hold at line bounds
    // and a match never spans a newline
    const limit = if (strict) max_matches + 1 else max_matches;
    const from: usize = @intCast(init);
    var line_start: usize = 0;
    // bounded: line_start grows each pass
    while (scan.found < limit and line_start <= s.len) {
        var line_end = s.len;
        if (multiline) {
            if (std.mem.findScalar(u8, s[line_start..], '\n')) |nl| line_end = line_start + nl;
        }
        if (line_end < from) {
            line_start = line_end + 1;
            continue;
        }
        if (try segment(&scan, s, line_start, line_end, @max(from, line_start), limit)) |e| return .{ .groups = groups, .err = e };
        if (!multiline) break;
        line_start = line_end + 1;
    }
    if (scan.found > max_matches) return .{ .groups = groups, .err = MATCH_LIMIT_TEXT };
    return .{ .groups = groups };
}

const BAD_REGEX_TEXT = "bad regex: check ( ) [ ] { } and escapes; RE2-like syntax: \\d \\w \\s \\b, (?:...), (?i) at the start, *? +?; no backreferences, lookaround or \\x escapes; at most 9 groups";

/// POSIX classes and the group depth, checked before the parse.
fn check_syntax(pattern: []const u8) ?[]const u8 {
    var depth: usize = 0;
    var escaped = false;
    for (pattern, 0..) |c, i| {
        if (escaped) {
            escaped = false;
        } else if (c == '\\') {
            escaped = true;
        } else if (c == '[' and posix_class(pattern[i + 1 ..])) {
            return "POSIX classes such as [[:alpha:]] are not supported: use [A-Za-z], \\d, \\w or \\s";
        } else if (c == '(') {
            depth += 1;
            if (depth > DEPTH_MAX) return "pattern nests groups too deep (64)";
        } else if (c == ')') depth -|= 1;
    }
    return null;
}

/// The state of one exec across its segments. Its pointers live for the exec call (rule 4).
const Scan = struct {
    gpa: Allocator,
    m: *pike.Machine,
    p: *const pike.Program,
    groups: usize,
    unicode: bool,
    out: *std.ArrayList(i64),
    out_max: usize,
    cells: usize = 0,
    last_end: isize,
    found: usize = 0,
};

/// The matches in s[start..end] (a subject of its own) from byte from; offsets in out are of s.
fn segment(scan: *Scan, whole: []const u8, start: usize, end: usize, from: usize, max_matches: usize) Allocator.Error!?[]const u8 {
    const s = whole[start..end];
    assert(from >= start);
    var pos = from - start;
    const ops = scan.p.ops;
    // bounded: pos grows each pass
    while (scan.found < max_matches and pos <= s.len) {
        const left = s.len - pos + 1;
        if (left * ops > RUN_CELLS) {
            return "regex subject too large for this pattern: match per line (for l in string.lines(s)), or simplify the pattern";
        }
        const r = pike.run(scan.gpa, scan.m, scan.p, s, pos, scan.unicode) catch |e| switch (e) {
            error.Over => return "regex memory limit: match per line (for l in string.lines(s)), or use fewer groups ((?:...) does not capture)",
            error.OutOfMemory => return error.OutOfMemory,
        };
        scan.cells += (r.stop - pos + 1) * ops;
        if (scan.cells > CALL_CELLS) return "regex work limit for one call: match per line (for l in string.lines(s)), or simplify the pattern";
        var a: i64 = -1;
        var b: i64 = -1;
        if (r.matched) {
            a = r.saved[0];
            b = r.saved[1];
        }
        if (a < pos or b < a) break; // no match (or an unexpected one: stop, never loop)
        const st: i64 = @intCast(start);
        // an empty match right after the previous match is not a new one (Lua 5.4)
        if (!(a == b and st + a == scan.last_end)) {
            if (scan.out.items.len + 2 * scan.groups > scan.out_max) return "regex match limit (too many matches x groups in one call)";
            try scan.out.ensureUnusedCapacity(scan.gpa, 2 * scan.groups);
            for (0..scan.groups) |g| {
                const x = r.saved[2 * g];
                const y = r.saved[2 * g + 1];
                scan.out.appendAssumeCapacity(if (x < 0) x else st + x);
                scan.out.appendAssumeCapacity(if (y < 0) y else st + y);
            }
            scan.found += 1;
            scan.last_end = @intCast(st + b);
        }
        if (b > a) {
            pos = @intCast(b);
            continue;
        }
        const au: usize = @intCast(a);
        if (au >= s.len) break;
        var size: usize = 1;
        if (scan.unicode) size = std.unicode.utf8ByteSequenceLength(s[au]) catch 1;
        pos = au + size;
    }
    return null;
}

/// s starts with ":name:]" (after a "["): a POSIX class.
fn posix_class(s: []const u8) bool {
    if (s.len < 3 or s[0] != ':') return false;
    for (1..s.len) |i| {
        const c = s[i];
        if (c >= 'a' and c <= 'z') continue;
        return i > 1 and c == ':' and i + 1 < s.len and s[i + 1] == ']';
    }
    return false;
}

const testing = std.testing;

test "exec reports matches, groups and errors" {
    // Method: run exec on small subjects and read the offsets.
    const gpa = testing.allocator;
    var out: std.ArrayList(i64) = .empty;
    defer out.deinit(gpa);
    var r = try exec(gpa, "key = value", "(\\w+) = (\\w+)", "", 0, 1, &out, false, INTS_MAX, -1);
    try testing.expectEqual(@as(usize, 3), r.groups);
    try testing.expectEqualSlices(i64, &.{ 0, 11, 0, 3, 6, 11 }, out.items);
    out.clearRetainingCapacity();
    r = try exec(gpa, "a\nb", "^\\w$", "m", 0, 10, &out, false, INTS_MAX, -1);
    try testing.expectEqualSlices(i64, &.{ 0, 1, 2, 3 }, out.items);
    r = try exec(gpa, "x", "[[:alpha:]]", "", 0, 1, &out, false, INTS_MAX, -1);
    try testing.expect(r.err != null);
    r = try exec(gpa, "x", "(", "", 0, 1, &out, false, INTS_MAX, -1);
    try testing.expectEqualStrings(BAD_REGEX_TEXT, r.err.?);
}
