//! Lua patterns for string.find, match, gmatch and gsub on the design of the Lua 5.4 lstrlib.c
//! matcher, with stock
//! semantics: bytes, C-locale ASCII classes, sets, %b, %f, back references, position captures.
//! Two bounds on the work: a step count capped at `STEPS_MAX` (Lua patterns backtrack) and the
//! recursion depth `CALLS_MAX`. No stop poll (deadline, cancel) runs inside a match. An error sets
//! `err`; every function then fails at once, so the match unwinds. regex/call.zig `describe` gives
//! the text of each error.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

pub const CAPTURES_MAX = 32;
/// The recursion bound of `match`.
pub const CALLS_MAX = 200;
pub const STEPS_MAX: u64 = 1 << 32;

const CAP_UNFINISHED: isize = -1;
const CAP_POSITION: isize = -2;
/// No match (C's NULL).
const NO: isize = -1;

/// A pattern that cannot be matched, or a limit of the match.
pub const PatternError = error{
    StepLimit,
    EndsWithPercent,
    MissingBracket,
    MissingBalanceArguments,
    TooManyCaptures,
    InvalidPatternCapture,
    InvalidCaptureIndex,
    TooComplex,
    MissingFrontierBracket,
    MatchLimit,
    UnfinishedCapture,
};

/// The detail of a failed call: the capture index of `InvalidCaptureIndex` (null: not 0-9).
pub const Diagnostics = struct { capture_index: ?u8 = null };

pub const MatchState = struct {
    /// The subject and the pattern: input slices that live for the call (skill rule 4).
    src: []const u8,
    pat: []const u8,
    /// At most CAPTURES_MAX (start_capture checks it).
    level: u32 = 0,
    depth: u32 = 0,
    capture: [CAPTURES_MAX]struct { init: isize, len: isize } = undefined,
    steps: u64 = 0,
    steps_limit: u64 = STEPS_MAX,
    /// The first failure: the recursive match returns `NO` up to the scan, which returns it.
    err: ?PatternError = null,
    capture_index: ?u8 = null,
};

fn fail(ms: *MatchState, err: PatternError) isize {
    @branchHint(.cold);
    if (ms.err == null) ms.err = err;
    return NO;
}

fn step(ms: *MatchState) bool {
    ms.steps += 1;
    if (ms.steps > ms.steps_limit) {
        @branchHint(.cold);
        _ = fail(ms, error.StepLimit);
        return false;
    }
    return ms.err == null;
}

/// The byte at i, or 0 past either end (C's terminator).
inline fn at(s: []const u8, i: isize) u8 {
    return if (i >= 0 and i < s.len) s[@intCast(i)] else 0;
}

inline fn len_of(s: []const u8) isize {
    return @intCast(s.len);
}

fn class_end(ms: *MatchState, p_in: isize) isize {
    var p = p_in;
    const c = ms.pat[@intCast(p)];
    p += 1;
    if (c == '%') {
        if (p >= len_of(ms.pat)) return fail(ms, error.EndsWithPercent);
        return p + 1;
    }
    if (c == '[') {
        if (at(ms.pat, p) == '^') p += 1;
        // look for a ']'; bounded by the pattern's length
        while (true) {
            if (p >= len_of(ms.pat)) return fail(ms, error.MissingBracket);
            const x = ms.pat[@intCast(p)];
            p += 1;
            if (x == '%' and p < len_of(ms.pat)) p += 1; // skip escapes (e.g. '%]')
            if (at(ms.pat, p) == ']') break;
        }
        return p + 1;
    }
    return p;
}

fn match_class(c: u8, cl: u8) bool {
    const lower = if (cl >= 'A' and cl <= 'Z') cl | 0x20 else cl;
    const alpha = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z');
    const digit = c >= '0' and c <= '9';
    const graph = c > ' ' and c < 0x7f;
    const res = switch (lower) {
        'a' => alpha,
        'c' => c < 0x20 or c == 0x7f,
        'd' => digit,
        'g' => graph,
        'l' => c >= 'a' and c <= 'z',
        'p' => graph and !alpha and !digit,
        's' => c == ' ' or (c >= 9 and c <= 13),
        'u' => c >= 'A' and c <= 'Z',
        'w' => alpha or digit,
        'x' => digit or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F'),
        'z' => c == 0, // deprecated in 5.4, still there
        else => return cl == c,
    };
    if (cl >= 'A' and cl <= 'Z') return !res;
    return res;
}

/// p is at '[', ec at its ']'.
fn match_bracket_class(ms: *const MatchState, c: u8, p_in: isize, ec: isize) bool {
    const pat = ms.pat;
    var p = p_in;
    var sig = true;
    if (at(pat, p + 1) == '^') {
        sig = false;
        p += 1;
    }
    p += 1;
    while (p < ec) : (p += 1) {
        if (pat[@intCast(p)] == '%') {
            p += 1;
            if (match_class(c, at(pat, p))) return sig;
        } else if (at(pat, p + 1) == '-' and p + 2 < ec) {
            p += 2;
            if (pat[@intCast(p - 2)] <= c and c <= pat[@intCast(p)]) return sig;
        } else if (pat[@intCast(p)] == c) return sig;
    }
    return !sig;
}

fn single_match(ms: *const MatchState, s: isize, p: isize, ep: isize) bool {
    if (s >= len_of(ms.src)) return false;
    const c = ms.src[@intCast(s)];
    return switch (ms.pat[@intCast(p)]) {
        '.' => true,
        '%' => match_class(c, at(ms.pat, p + 1)),
        '[' => match_bracket_class(ms, c, p, ep - 1),
        else => |x| x == c,
    };
}

fn match_balance(ms: *MatchState, s: isize, p: isize) isize {
    if (p >= len_of(ms.pat) - 1) return fail(ms, error.MissingBalanceArguments);
    if (s >= len_of(ms.src) or ms.src[@intCast(s)] != ms.pat[@intCast(p)]) return NO;
    const b = ms.pat[@intCast(p)];
    const e = ms.pat[@intCast(p + 1)];
    var cont: usize = 1;
    var i: usize = @intCast(s + 1);
    while (i < ms.src.len) : (i += 1) {
        if (!step(ms)) return NO;
        if (ms.src[i] == e) {
            cont -= 1;
            if (cont == 0) return @intCast(i + 1);
        } else if (ms.src[i] == b) cont += 1;
    }
    return NO;
}

fn max_expand(ms: *MatchState, s: isize, p: isize, ep: isize) isize {
    var i: isize = 0;
    while (single_match(ms, s + i, p, ep)) {
        if (!step(ms)) return NO;
        i += 1;
    }
    // try with the most repetitions, then fewer
    while (i >= 0) : (i -= 1) {
        const res = match(ms, s + i, ep + 1);
        if (res != NO) return res;
        if (ms.err != null) return NO;
    }
    return NO;
}

fn min_expand(ms: *MatchState, s_in: isize, p: isize, ep: isize) isize {
    var s = s_in;
    // bounded by the subject: s grows each round
    while (true) {
        const res = match(ms, s, ep + 1);
        if (res != NO) return res;
        if (ms.err != null or !step(ms)) return NO;
        if (!single_match(ms, s, p, ep)) return NO;
        s += 1;
    }
}

fn start_capture(ms: *MatchState, s: isize, p: isize, what: isize) isize {
    if (ms.level >= CAPTURES_MAX) return fail(ms, error.TooManyCaptures);
    ms.capture[ms.level] = .{ .init = s, .len = what };
    ms.level += 1;
    const res = match(ms, s, p);
    if (res == NO) ms.level -= 1; // undo the capture
    return res;
}

fn end_capture(ms: *MatchState, s: isize, p: isize) isize {
    var l: ?usize = null;
    var level = ms.level;
    while (level > 0) {
        level -= 1;
        if (ms.capture[level].len == CAP_UNFINISHED) {
            l = level;
            break;
        }
    }
    const k = l orelse return fail(ms, error.InvalidPatternCapture);
    ms.capture[k].len = s - ms.capture[k].init; // close it
    const res = match(ms, s, p);
    if (res == NO) ms.capture[k].len = CAP_UNFINISHED; // undo the close
    return res;
}

fn check_capture(ms: *MatchState, d: u8) isize {
    const l: isize = @as(isize, d) - '1';
    if (l < 0 or l >= ms.level or ms.capture[@intCast(l)].len == CAP_UNFINISHED) {
        if (ms.err == null) ms.capture_index =
            if (l + 1 >= 0 and l + 1 <= 9) @intCast(l + 1) else null;
        return fail(ms, error.InvalidCaptureIndex);
    }
    return l;
}

fn match_capture(ms: *MatchState, s: isize, d: u8) isize {
    const l = check_capture(ms, d);
    if (l == NO) return NO;
    const n = ms.capture[@intCast(l)].len;
    const init = ms.capture[@intCast(l)].init;
    if (n < 0) return NO; // a position capture never matches (stock: (size_t)CAP_POSITION is huge)
    if (len_of(ms.src) - s >= n and std.mem.eql(
        u8,
        ms.src[@intCast(init)..][0..@intCast(n)],
        ms.src[@intCast(s)..][0..@intCast(n)],
    )) return s + n;
    return NO;
}

/// The end of a match of the pattern from p at subject byte s, or `NO`. The recursion is
/// bounded by `CALLS_MAX`.
fn match(ms: *MatchState, s_in: isize, p_in: isize) isize {
    if (!step(ms)) return NO;
    if (ms.depth >= CALLS_MAX) return fail(ms, error.TooComplex);
    ms.depth += 1;
    defer ms.depth -= 1;
    var s = s_in;
    var p = p_in;
    const plen = len_of(ms.pat);
    while (p != plen) {
        assert(p < plen);
        switch (ms.pat[@intCast(p)]) {
            '(' => {
                if (at(ms.pat, p + 1) == ')') return start_capture(ms, s, p + 2, CAP_POSITION);
                return start_capture(ms, s, p + 1, CAP_UNFINISHED);
            },
            ')' => return end_capture(ms, s, p + 1),
            '$' => if (p + 1 == plen) return if (s == len_of(ms.src)) s else NO,
            '%' => switch (at(ms.pat, p + 1)) {
                'b' => {
                    s = match_balance(ms, s, p + 2);
                    if (s == NO) return NO;
                    p += 4;
                    continue;
                },
                'f' => {
                    p += 2;
                    if (at(ms.pat, p) != '[') return fail(ms, error.MissingFrontierBracket);
                    const ep = class_end(ms, p);
                    if (ep == NO) return NO;
                    const previous = if (s > 0) at(ms.src, s - 1) else 0;
                    if (!match_bracket_class(ms, previous, p, ep - 1) and match_bracket_class(
                        ms,
                        at(ms.src, s),
                        p,
                        ep - 1,
                    )) {
                        p = ep;
                        continue;
                    }
                    return NO;
                },
                '0'...'9' => {
                    s = match_capture(ms, s, ms.pat[@intCast(p + 1)]);
                    if (s == NO) return NO;
                    p += 2;
                    continue;
                },
                else => {},
            },
            else => {},
        }
        // default: a single item and its quantifier
        const ep = class_end(ms, p);
        if (ep == NO) return NO;
        const q = at(ms.pat, ep);
        if (!single_match(ms, s, p, ep)) {
            if (ep < plen and (q == '*' or q == '?' or q == '-')) { // accept empty
                p = ep + 1;
                continue;
            }
            return NO;
        }
        if (ep < plen) {
            switch (q) {
                '?' => {
                    const res = match(ms, s + 1, ep + 1);
                    if (res != NO) return res;
                    if (ms.err != null) return NO;
                    p = ep + 1;
                    continue;
                },
                '+' => return max_expand(ms, s + 1, p, ep),
                '*' => return max_expand(ms, s, p, ep),
                '-' => return min_expand(ms, s, p, ep),
                else => {},
            }
        }
        s += 1;
        p = ep;
    }
    return s;
}

pub const Scan = enum {
    find, // the first match from init (find and match)
    gmatch, // every match (gmatch: '^' is a plain byte)
    gsub, // the matches gsub replaces ('^' anchors)
};

fn push(
    gpa: Allocator,
    ms: *const MatchState,
    s: isize,
    e: isize,
    out: *std.ArrayList(i64),
) Allocator.Error!void {
    try out.ensureUnusedCapacity(gpa, 2 + 2 * ms.level);
    out.appendSliceAssumeCapacity(&.{ s, e });
    for (ms.capture[0..ms.level]) |c| {
        switch (c.len) {
            CAP_POSITION => out.appendSliceAssumeCapacity(&.{ c.init, -2 }),
            CAP_UNFINISHED => out.appendSliceAssumeCapacity(&.{ c.init, -3 }),
            else => out.appendSliceAssumeCapacity(&.{ c.init, c.init + c.len }),
        }
    }
}

/// Appends each match as `groups` pairs of ints, the match span, then
/// each capture span (0-based; a position capture is (init, -2); in gsub an unfinished one is
/// (init, -3), an error only where the replacement uses it, as stock). At most max_n matches;
/// strict: one more is an error. last: where the previous match of the same scan ended (-1:
/// none), so a scan that goes on from there refuses an empty match at it. Returns the groups
/// per match.
fn pattern_scan(
    gpa: Allocator,
    ms: *MatchState,
    mode: Scan,
    init: isize,
    max_n: usize,
    strict: bool,
    out: *std.ArrayList(i64),
    last_in: isize,
) (Allocator.Error || PatternError)!usize {
    const pat = ms.pat;
    var anchor = false;
    if (mode != .gmatch and pat.len > 0 and pat[0] == '^') {
        anchor = true;
        ms.pat = pat[1..];
    }
    defer ms.pat = pat;
    var groups: usize = 1;
    var count: usize = 0;
    var src = init;
    var last = last_in;
    // bounded: src grows each round without a match, and matches are capped at max_n
    while (count < max_n or strict) {
        ms.level = 0;
        ms.depth = 0;
        const e = match(ms, src, 0);
        if (ms.err) |err| return err;
        if (e != NO and (mode == .find or e != last)) {
            if (count == max_n) return error.MatchLimit;
            count += 1;
            groups = ms.level + 1;
            if (mode != .gsub) {
                for (ms.capture[0..ms.level]) |c| {
                    if (c.len == CAP_UNFINISHED) return error.UnfinishedCapture;
                }
            }
            try push(gpa, ms, src, e, out);
            if (mode == .find) break;
            src = e; // an empty match at e is refused next: the scan moves on one byte
            last = e;
        } else if (src < len_of(ms.src)) {
            src += 1;
        } else break;
        if (anchor) break;
    }
    return groups;
}

/// String.find/match/gmatch/gsub on s from byte init (0-based). Returns the groups per match
/// (the pairs per match in out).
pub fn text_match_scan(
    gpa: Allocator,
    s: []const u8,
    p: []const u8,
    mode: Scan,
    init: isize,
    max_n: usize,
    strict: bool,
    out: *std.ArrayList(i64),
    last: isize,
    diagnostics: ?*Diagnostics,
) (Allocator.Error || PatternError)!usize {
    assert(init >= 0 and init <= s.len);
    var ms: MatchState = .{ .src = s, .pat = p };
    return pattern_scan(gpa, &ms, mode, init, max_n, strict, out, last) catch |err| {
        if (diagnostics) |d| d.capture_index = ms.capture_index;
        return err;
    };
}

const testing = std.testing;

fn expect_find(s: []const u8, p: []const u8, want: []const i64) !void {
    var out: std.ArrayList(i64) = .empty;
    defer out.deinit(testing.allocator);
    _ = try text_match_scan(testing.allocator, s, p, .find, 0, 1, false, &out, -1, null);
    try testing.expectEqualSlices(i64, want, out.items);
}

test "the matcher finds spans and captures as lstrlib" {
    // Goal: the stock matcher's spans; method: find on small subjects, ints compared.
    try expect_find("hello", "l+", &.{ 2, 4 });
    try expect_find("hello", "()ll()", &.{ 2, 4, 2, -2, 4, -2 });
    try expect_find("x(a(b)c)y", "%b()", &.{ 1, 8 });
    try expect_find("THE (quick) fox", "%f[%a]%a+", &.{ 0, 3 });
    try expect_find("hello hello", "(h%a+) %1", &.{ 0, 11, 0, 5 });
    try expect_find("hello", "xyz", &.{});
}

test "the matcher reports pattern errors and limits" {
    // Goal: the errors; method: malformed patterns and a low step limit.
    var out: std.ArrayList(i64) = .empty;
    defer out.deinit(testing.allocator);
    const cases = [_]struct { p: []const u8, e: PatternError }{
        .{ .p = "[a", .e = error.MissingBracket },
        .{ .p = "%", .e = error.EndsWithPercent },
        .{ .p = "x)", .e = error.InvalidPatternCapture },
        .{ .p = "(x", .e = error.UnfinishedCapture },
        .{ .p = "%1", .e = error.InvalidCaptureIndex },
        .{ .p = "%f", .e = error.MissingFrontierBracket },
    };
    for (cases) |c| {
        var diagnostics: Diagnostics = .{};
        try testing.expectError(
            c.e,
            text_match_scan(
                testing.allocator,
                "x",
                c.p,
                .find,
                0,
                1,
                false,
                &out,
                -1,
                &diagnostics,
            ),
        );
        if (c.e == error.InvalidCaptureIndex) try testing.expectEqual(
            @as(?u8, 1),
            diagnostics.capture_index,
        );
    }
    var ms: MatchState = .{
        .src = "aaaaaaaaaaaaaaaaaaaa",
        .pat = "a-a-a-a-b",
        .steps_limit = 1000,
    };
    try testing.expectError(
        error.StepLimit,
        pattern_scan(testing.allocator, &ms, .find, 0, 1, false, &out, -1),
    );
}
