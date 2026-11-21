//! The script regex and pattern calls past the engines' thin wrappers.
//! Argument checks, init offsets, match limits, replacement strings
//! and the gsub result. regex.zig (re.*) and match.zig (string.*) run the matches.
//!
//! A request: op, lua (a Lua pattern, string.*; else regex, re.*), flags, and init, n and last
//! as the script's text of them ("" = absent). op and its result:
//! - f (find/match): groups and ints [a0, b0, a1, b1, ...] of the first match from init;
//! - g (gmatch), G (the matches of a gsub with a table or function): one batch of at most n
//!   (and matches_max) matches that fit ints_max; more is 1 when the batch is full;
//! - s (gsub with a replacement string): out, count and first: every match (at most n);
//! - l (literal replace): as s, with a literal pattern and a raw replacement.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const match = @import("match.zig");
const regex = @import("regex.zig");

pub const Request = struct {
    op: u8,
    lua: bool = false,
    flags: []const u8 = "",
    init: []const u8 = "",
    n: []const u8 = "",
    last: []const u8 = "",
    pattern: []const u8,
    repl: []const u8 = "",
    s: []const u8,
};

/// The result's ints and out are allocated with the caller's allocator.
pub const Result = struct {
    groups: usize = 0,
    ints: std.ArrayList(i64) = .empty,
    more: i8 = -1, // g, G: 1 when the batch is full, else 0; f: -1
    out: []u8 = &.{}, // s, l
    count: usize = 0,
    first: i64 = -1,

    pub fn deinit(res: *Result, gpa: Allocator) void {
        res.ints.deinit(gpa);
        gpa.free(res.out);
        res.* = .{};
    }
};

const MAX_INT = std.math.maxInt(isize);

/// The request's result in res, or an error text for the script.
pub fn run(gpa: Allocator, req: Request, res: *Result) Allocator.Error!?[]const u8 {
    const s = req.s;
    if (req.lua and req.flags.len > 0) return "invalid regex request";
    res.more = -1;
    switch (req.op) {
        'f' => {
            const ia = init_arg(req.init, s.len);
            if (ia.err) |e| return e;
            res.groups = 1;
            if (!ia.past) {
                const r = if (req.lua)
                    try match.text_match_scan(gpa, s, req.pattern, .find, ia.off, 1, false, &res.ints, -1)
                else
                    try regex.exec(gpa, s, req.pattern, req.flags, ia.off, 1, &res.ints, false, regex.INTS_MAX, -1);
                res.groups = r.groups;
                if (r.err) |e| return e;
            }
            return null;
        },
        'g', 'G' => {
            var want = count_arg(req.n) orelse return "n must be an integer";
            want = @min(want, regex.MATCHES_MAX);
            var from: isize = 0;
            var last: isize = -1;
            if (req.init.len > 0) {
                // string.gmatch(s, p, init) (Lua 5.4), or the next batch
                const ia = init_arg(req.init, s.len);
                if (ia.err) |e| return e;
                from = ia.off;
                if (ia.past) want = 0;
            }
            if (req.last.len > 0) {
                const v = int_arg(req.last) orelse return "invalid regex request";
                if (v < -1 or v > s.len) return "invalid regex request";
                last = v;
            }
            const r = try scan(gpa, s, req.pattern, req.flags, req.lua, false, if (req.op == 'g') .gmatch else .gsub, from, last, want, &res.ints);
            res.groups = r.groups;
            if (r.err) |e| return e;
            const per = 2 * res.groups;
            var more = want > 0 and res.ints.items.len / per == want;
            if (res.ints.items.len > regex.INTS_MAX) { // whole matches that fit, the rest in the next batch
                res.ints.shrinkRetainingCapacity(regex.INTS_MAX / per * per);
                more = true;
            }
            res.more = if (more) 1 else 0;
            return null;
        },
        's', 'l' => return replace(gpa, req, req.op == 'l', res),
        else => return "invalid regex request",
    }
}

/// One batch of matches: at most max_n from byte from (0-based), after a match of the same scan
/// that ended at last (-1: none). literal: pattern is plain text.
fn scan(gpa: Allocator, s: []const u8, pattern: []const u8, flags: []const u8, lua: bool, literal: bool, mode: match.Scan, from: isize, last: isize, max_n: usize, ints: *std.ArrayList(i64)) Allocator.Error!match.Scanned {
    if (literal) {
        if (pattern.len == 0) return .{ .groups = 1, .err = "the text to find is empty" };
        var pos: usize = @intCast(from);
        while (ints.items.len / 2 < max_n) {
            const i = std.mem.find(u8, s[pos..], pattern) orelse break;
            try ints.appendSlice(gpa, &.{ @intCast(pos + i), @intCast(pos + i + pattern.len) });
            pos += i + pattern.len;
        }
        return .{ .groups = 1 };
    }
    if (max_n == 0) return .{ .groups = 1 };
    if (lua) return match.text_match_scan(gpa, s, pattern, mode, from, max_n, false, ints, last);
    return regex.exec(gpa, s, pattern, flags, from, max_n, ints, false, std.math.maxInt(usize), last);
}

/// gsub with a replacement string, or a literal replace: every match up to n. Past one batch of
/// matches, two passes: the first sizes the result batch by batch, the second writes it.
fn replace(gpa: Allocator, req: Request, literal: bool, res: *Result) Allocator.Error!?[]const u8 {
    const s = req.s;
    const ints = &res.ints;
    var limit: usize = std.math.maxInt(usize);
    if (req.n.len > 0) {
        const v = int_arg(req.n) orelse return "n must be an integer";
        limit = @intCast(@max(v, 0));
    }
    const r = try scan(gpa, s, req.pattern, req.flags, req.lua, literal, .gsub, 0, -1, @min(limit, regex.MATCHES_MAX), ints);
    if (r.err) |e| return e;
    const groups = r.groups;
    const per = 2 * groups;
    var count = ints.items.len / per;
    const first: i64 = if (count > 0) ints.items[0] else -1;
    var out: []u8 = undefined;
    if (count < regex.MATCHES_MAX or count == limit) {
        const sub = try substitute(gpa, s, req.repl, ints.items, groups, literal, req.lua);
        if (sub.err) |e| return e;
        out = sub.out;
    } else {
        if (repl_check(req.repl, ints.items, groups, literal, req.lua)) |e| return e;
        var b: std.ArrayList(u8) = .empty;
        errdefer b.deinit(gpa);
        var size: usize = 0;
        for ([_]bool{ false, true }) |write| {
            if (write) {
                if (size > regex.RESULT_MAX) return "gsub result over 16 MiB";
                try b.ensureTotalCapacityPrecise(gpa, size);
            }
            var pos: usize = 0;
            var total: usize = 0;
            size = 0;
            // bounded: each batch takes matches_max matches of a finite subject
            while (true) {
                if (total > 0 or write) { // the first pass has its first batch already
                    ints.clearRetainingCapacity();
                    const ip: isize = @intCast(pos);
                    const x = try scan(gpa, s, req.pattern, req.flags, req.lua, literal, .gsub, ip, if (total > 0) ip else -1, @min(limit - total, regex.MATCHES_MAX), ints);
                    if (x.err) |e| return e;
                }
                const k = ints.items.len / per;
                const pass = repl_pass(if (write) &b else null, s, req.repl, ints.items, k, groups, literal, pos);
                size += pass.size;
                pos = pass.next;
                total += k;
                count = total;
                if (k < regex.MATCHES_MAX or total == limit) break;
            }
            size += s.len - pos;
            if (write) b.appendSliceAssumeCapacity(s[pos..]);
        }
        out = try b.toOwnedSlice(gpa);
    }
    res.groups = groups;
    res.out = out;
    res.count = count;
    res.first = first;
    return null;
}

/// A script number as text ("3", "-1", "2.0") to an integer.
fn int_arg(text: []const u8) ?isize {
    if (std.fmt.parseInt(isize, text, 10)) |i| return i else |_| {}
    const x = std.fmt.parseFloat(f64, text) catch return null;
    if (x != @floor(x)) return null;
    return @intFromFloat(std.math.clamp(x, -1e15, 1e15));
}

const InitArg = struct { off: isize = 0, past: bool = false, err: ?[]const u8 = null };

/// init (1-based, negative from the end, "" = 1) to a 0-based offset; past: beyond the end.
pub fn init_arg(text: []const u8, n: usize) InitArg {
    if (text.len == 0) return .{};
    var v = int_arg(text) orelse return .{ .err = "init must be an integer" };
    const len: isize = @intCast(n);
    if (v < 0) {
        v = @max(len + v + 1, 1);
    } else if (v == 0) v = 1;
    if (v > len + 1) return .{ .past = true };
    return .{ .off = v - 1 };
}

/// n ("" = no bound) to a count of matches; null: not an integer.
fn count_arg(text: []const u8) ?usize {
    if (text.len == 0) return std.math.maxInt(usize);
    const v = int_arg(text) orelse return null;
    return @intCast(@max(v, 0));
}

const CAPTURE_INDEX_TEXTS = [_][]const u8{
    "invalid capture index %0 in replacement string", "invalid capture index %1 in replacement string",
    "invalid capture index %2 in replacement string", "invalid capture index %3 in replacement string",
    "invalid capture index %4 in replacement string", "invalid capture index %5 in replacement string",
    "invalid capture index %6 in replacement string", "invalid capture index %7 in replacement string",
    "invalid capture index %8 in replacement string", "invalid capture index %9 in replacement string",
};

const BAD_PERCENT = "invalid use of '%' in replacement string (%% is a %)";

/// The replacement's check, once: %0-%9 (whole match, captures) and %%; ints: the first
/// batch's matches. lua: string.gsub (stock Lua checks the replacement only at a match).
fn repl_check(repl: []const u8, ints: []const i64, groups: usize, raw: bool, lua: bool) ?[]const u8 {
    if (groups < 1 or ints.len % (2 * groups) != 0) return "invalid regex result";
    const matches = ints.len / (2 * groups);
    if (raw or (lua and matches == 0)) return null;
    var i: usize = 0;
    while (i < repl.len) : (i += 1) {
        if (repl[i] != '%') continue;
        i += 1;
        if (i == repl.len) return BAD_PERCENT;
        const d = repl[i];
        if (d == '%') continue;
        if (d < '0' or d > '9') return BAD_PERCENT;
        const g: usize = d - '0';
        if (g >= groups and !(groups == 1 and g == 1)) return CAPTURE_INDEX_TEXTS[g];
        // the first match's spans; re.gsub checks the replacement with no match too
        if (g > 0 and groups > 1 and matches > 0 and ints[2 * g + 1] == -3) return "unfinished capture";
    }
    return null;
}

const Pass = struct { size: usize, next: usize };

/// The text from pos up to the end of the last of matches, each match replaced (a null b: only
/// sized; else b has the capacity). Returns its bytes and where the text after it starts.
fn repl_pass(b: ?*std.ArrayList(u8), s: []const u8, repl: []const u8, ints: []const i64, matches: usize, groups: usize, raw: bool, pos_in: usize) Pass {
    var pos = pos_in;
    var size: usize = 0;
    var num: [24]u8 = undefined;
    for (0..matches) |k| {
        const base = k * 2 * groups;
        const start: usize = @intCast(ints[base]);
        size += start - pos;
        if (b) |w| w.appendSliceAssumeCapacity(s[pos..start]);
        if (raw) {
            size += repl.len;
            if (b) |w| w.appendSliceAssumeCapacity(repl);
        } else {
            var i: usize = 0;
            while (i < repl.len) : (i += 1) {
                var t = repl[i .. i + 1];
                if (repl[i] == '%') {
                    i += 1;
                    if (repl[i] != '%') t = part(s, ints, base, repl[i] - '0', groups, &num);
                }
                size += t.len;
                if (b) |w| w.appendSliceAssumeCapacity(t);
            }
        }
        pos = @intCast(ints[base + 1]);
    }
    return .{ .size = size, .next = pos };
}

fn part(s: []const u8, ints: []const i64, base: usize, g: usize, groups: usize, num: *[24]u8) []const u8 {
    if (groups == 1 and g == 1) return s[@intCast(ints[base])..@intCast(ints[base + 1])];
    const a = ints[base + 2 * g];
    const b = ints[base + 2 * g + 1];
    if (b == -2) return std.fmt.bufPrint(num, "{d}", .{a + 1}) catch unreachable; // a position capture
    if (a < 0) return "";
    return s[@intCast(a)..@intCast(b)];
}

const Substituted = struct { out: []u8 = &.{}, err: ?[]const u8 = null };

/// s with each match (ints: groups pairs per match) replaced: raw, or with %0-%9 and %%.
fn substitute(gpa: Allocator, s: []const u8, repl: []const u8, ints: []const i64, groups: usize, raw: bool, lua: bool) Allocator.Error!Substituted {
    if (repl_check(repl, ints, groups, raw, lua)) |e| return .{ .err = e };
    const matches = ints.len / (2 * groups);
    const sized = repl_pass(null, s, repl, ints, matches, groups, raw, 0);
    const size = sized.size + s.len - sized.next;
    if (size > regex.RESULT_MAX) return .{ .err = "gsub result over 16 MiB" };
    var b: std.ArrayList(u8) = try .initCapacity(gpa, size);
    errdefer b.deinit(gpa);
    const pass = repl_pass(&b, s, repl, ints, matches, groups, raw, 0);
    b.appendSliceAssumeCapacity(s[pass.next..]);
    assert(b.items.len == size);
    return .{ .out = try b.toOwnedSlice(gpa) };
}

const testing = std.testing;

test "gsub requests replace with captures, counts and limits" {
    // Goal: the 's' results; method: run on small subjects, out and count compared.
    const cases = [_]struct { s: []const u8, p: []const u8, r: []const u8, n: []const u8 = "", out: []const u8, count: usize }{
        .{ .s = "hello world", .p = "o", .r = "0", .out = "hell0 w0rld", .count = 2 },
        .{ .s = "hello world", .p = "o", .r = "0", .n = "1", .out = "hell0 world", .count = 1 },
        .{ .s = "hello", .p = "()l", .r = "%1", .out = "he34o", .count = 2 },
        .{ .s = "abc", .p = "", .r = "-", .out = "-a-b-c-", .count = 4 },
        .{ .s = "abc", .p = ".", .r = "%0", .n = "-1", .out = "abc", .count = 0 },
    };
    for (cases) |c| {
        var res: Result = .{};
        defer res.deinit(testing.allocator);
        const e = try run(testing.allocator, .{ .op = 's', .lua = true, .pattern = c.p, .repl = c.r, .s = c.s, .n = c.n }, &res);
        try testing.expect(e == null);
        try testing.expectEqualStrings(c.out, res.out);
        try testing.expectEqual(c.count, res.count);
    }
    var res: Result = .{};
    defer res.deinit(testing.allocator);
    const e = try run(testing.allocator, .{ .op = 's', .lua = true, .pattern = "b", .repl = "%2", .s = "abc" }, &res);
    try testing.expectEqualStrings("invalid capture index %2 in replacement string", e.?);
}

test "a gsub past one batch runs in two passes" {
    // Goal: the two-pass path gives the same text; method: more than matches_max matches.
    const s = try testing.allocator.alloc(u8, regex.MATCHES_MAX + 5);
    defer testing.allocator.free(s);
    @memset(s, 'a');
    var res: Result = .{};
    defer res.deinit(testing.allocator);
    const e = try run(testing.allocator, .{ .op = 's', .lua = true, .pattern = "a", .repl = "bb", .s = s }, &res);
    try testing.expect(e == null);
    try testing.expectEqual(s.len, res.count);
    try testing.expectEqual(2 * s.len, res.out.len);
}
