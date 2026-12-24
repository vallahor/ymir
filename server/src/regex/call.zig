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

/// The next step of a limit error, in the form that the codemode prompt asks for.
pub const PER_LINE = "s:split():flat_map(function(l) return l:re_find_all(p) end)";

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

/// A failed call; `describe` gives the script its text.
pub const Error = match.PatternError || regex.ExecError || error{
    BadRequest,
    CountNotInteger,
    InitNotInteger,
    EmptyLiteral,
    BadResult,
    BadPercent,
    InvalidReplacementIndex,
    ResultTooLarge,
};

/// The capture index of `InvalidCaptureIndex` and `InvalidReplacementIndex`.
pub const Diagnostics = match.Diagnostics;

const CAPTURE_INDEX_TEXTS = [_][]const u8{
    "invalid capture index %0", "invalid capture index %1", "invalid capture index %2",
    "invalid capture index %3", "invalid capture index %4", "invalid capture index %5",
    "invalid capture index %6", "invalid capture index %7", "invalid capture index %8",
    "invalid capture index %9",
};

const REPLACEMENT_INDEX_TEXTS = [_][]const u8{
    "invalid capture index %0 in replacement string",
    "invalid capture index %1 in replacement string",
    "invalid capture index %2 in replacement string",
    "invalid capture index %3 in replacement string",
    "invalid capture index %4 in replacement string",
    "invalid capture index %5 in replacement string",
    "invalid capture index %6 in replacement string",
    "invalid capture index %7 in replacement string",
    "invalid capture index %8 in replacement string",
    "invalid capture index %9 in replacement string",
};

const BAD_PERCENT = "invalid use of '%' in replacement string (%% is a %)";

const BAD_REGEX_TEXT = "bad regex: check ( ) [ ] { } and escapes; RE2-like syntax: \\d " ++
    "\\w \\s \\b \\A \\z \\xHH \\u{H+}, [[:alpha:]], (?:...), (?<name>...), (?i:...), " ++
    "(?=...) (?!...) (?<=...) (?<!...), (?i)(?m)(?s), *? +?; no backreferences; at most 32 groups";
/// The maximum raw bytes of a failing pattern included in a formatted error message.
pub const PATTERN_SNIPPET_MAX: usize = 80;

fn includes_pattern(err: Error) bool {
    return switch (err) {
        error.BadRegex,
        error.Backreference,
        error.TooManyGroups,
        error.NestTooDeep,
        error.ProgramTooBig,
        error.PatternTooLong,
        => true,
        else => false,
    };
}

fn bounded_pattern(pattern: []const u8) []const u8 {
    if (pattern.len <= PATTERN_SNIPPET_MAX) return pattern;
    var end: usize = PATTERN_SNIPPET_MAX;
    while (end > 0 and (pattern[end] & 0xC0) == 0x80) end -= 1;
    return pattern[0..end];
}

/// Whether `pattern` has `%` and the letter of a Lua class (`%w`, `%A`): a mistake or a right
/// literal, which only the absence of a match tells apart.
pub fn has_lua_class(pattern: []const u8) bool {
    var i: usize = 0;
    while (i + 1 < pattern.len) : (i += 1) {
        if (pattern[i] != '%') continue;
        switch (std.ascii.toLower(pattern[i + 1])) {
            'a', 'c', 'd', 'g', 'l', 'p', 's', 'u', 'w', 'x' => return true,
            '%' => i += 1,
            else => {},
        }
    }
    return false;
}

/// The note for a pattern with a Lua class that matched nothing.
pub fn lua_class_note(arena: Allocator, pattern: []const u8) Allocator.Error![]const u8 {
    assert(has_lua_class(pattern));
    const snippet = bounded_pattern(pattern);
    return arena.print(
        "note: \"{f}{s}\" matched nothing: % is a literal character in a regex; " ++
            "a class is \\w, \\d, \\s or [A-Za-z]",
        .{ std.zig.fmtString(snippet), if (snippet.len < pattern.len) "..." else "" },
    );
}

/// Formats `describe(err, diagnostics)` with a bounded quoted snippet of `pattern` for regex
/// compile/syntax failures so dynamic `re.*` callers see the offending pattern string.
pub fn describe_with_pattern(
    arena: Allocator,
    err: Error,
    diagnostics: Diagnostics,
    pattern: []const u8,
) Allocator.Error![]const u8 {
    const base = describe(err, diagnostics);
    if (!includes_pattern(err)) return base;
    const snippet = bounded_pattern(pattern);
    const ellipsis = if (snippet.len < pattern.len) "..." else "";
    return arena.print("\"{f}{s}\": {s}", .{
        std.zig.fmtString(snippet),
        ellipsis,
        base,
    });
}
/// The script's text of a failed call.
pub fn describe(err: Error, diagnostics: Diagnostics) []const u8 {
    return switch (err) {
        error.BadRequest => "invalid regex request",
        error.CountNotInteger => "n must be an integer",
        error.InitNotInteger => "init must be an integer",
        error.EmptyLiteral => "the text to find is empty",
        error.BadResult => "invalid regex result",
        error.BadPercent => BAD_PERCENT,
        error.InvalidReplacementIndex => REPLACEMENT_INDEX_TEXTS[
            diagnostics.capture_index orelse 0
        ],
        error.ResultTooLarge => "gsub result over 16 MiB",
        error.StepLimit => "pattern too complex (step limit): narrow the pattern or match per line",
        error.EndsWithPercent => "malformed pattern (ends with '%')",
        error.MissingBracket => "malformed pattern (missing ']')",
        error.MissingBalanceArguments => "malformed pattern (missing arguments to '%b')",
        error.TooManyCaptures => "too many captures",
        error.InvalidPatternCapture => "invalid pattern capture",
        error.InvalidCaptureIndex => if (diagnostics.capture_index) |index|
            CAPTURE_INDEX_TEXTS[index]
        else
            "invalid capture index",
        error.TooComplex => "pattern too complex",
        error.MissingFrontierBracket => "missing '[' after '%f' in pattern",
        error.MatchLimit => "match limit: over 10000 matches; match per line: " ++ PER_LINE ++
            ", or narrow the pattern",
        error.UnfinishedCapture => "unfinished capture",
        error.PatternTooLong => "pattern limit (4096 bytes)",
        error.InitPastEnd => "init is past the end of the string",
        error.UnknownFlag => "unknown flag: flags are i (ignore case), m (^ and $ at each " ++
            "line), s (dotall: . matches \\n), x (ignore spaces) and b (bytes)",
        error.Backreference => "backreferences (\\1..\\9) are not supported by the linear-time " ++
            "regex engine",
        error.TooManyGroups => "too many capture groups (max 32; named groups count): " ++
            "use (?:...) for non-capturing groups",
        error.NestTooDeep => "pattern nests groups too deep (64)",
        error.ProgramTooBig => "pattern too large once compiled (repeat counts multiply it)",
        error.BadRegex => BAD_REGEX_TEXT,
        error.SubjectTooLarge => "regex subject too large for this pattern: match per line: " ++
            PER_LINE ++ ", or simplify the pattern",
        error.MemoryLimit => "regex memory limit: match per line: " ++ PER_LINE ++
            ", or use fewer groups ((?:...) does not capture)",
        error.WorkLimit => "regex work limit for one call: match per line: " ++ PER_LINE ++
            ", or simplify the pattern",
        error.RegexMatchLimit => "regex match limit: over 10000 matches; match per line: " ++
            PER_LINE ++ ", or narrow the pattern",
        error.IntsLimit => "regex match limit (too many matches x groups in one call)",
    };
}

/// The request's result in res. A failure fills diagnostics for `describe`.
pub fn run(
    gpa: Allocator,
    req: Request,
    res: *Result,
    diagnostics: ?*Diagnostics,
) (Error || Allocator.Error)!void {
    // String replacement can scan several batches of the same pattern in one request.
    var cache: regex.Cache = .init(gpa);
    defer cache.deinit();
    return run_request(gpa, req, res, diagnostics, if (req.op == 's') &cache else null);
}

fn run_request(
    gpa: Allocator,
    req: Request,
    res: *Result,
    diagnostics: ?*Diagnostics,
    cache: ?*regex.Cache,
) (Error || Allocator.Error)!void {
    const s = req.s;
    if (req.lua and req.flags.len > 0) return error.BadRequest;
    res.more = -1;
    switch (req.op) {
        'f' => {
            const ia = try init_arg(req.init, s.len);
            res.groups = 1;
            if (!ia.past) {
                res.groups = if (req.lua)
                    try match.text_match_scan(
                        gpa,
                        s,
                        req.pattern,
                        .find,
                        ia.off,
                        1,
                        false,
                        &res.ints,
                        -1,
                        diagnostics,
                    )
                else
                    try regex.exec_cached(
                        gpa,
                        s,
                        req.pattern,
                        req.flags,
                        ia.off,
                        1,
                        &res.ints,
                        false,
                        regex.INTS_MAX,
                        -1,
                        cache,
                    );
            }
        },
        'g', 'G' => {
            var want = count_arg(req.n) orelse return error.CountNotInteger;
            want = @min(want, regex.MATCHES_MAX);
            var from: isize = 0;
            var last: isize = -1;
            if (req.init.len > 0) {
                // string.gmatch(s, p, init) (Lua 5.4), or the next batch
                const ia = try init_arg(req.init, s.len);
                from = ia.off;
                if (ia.past) want = 0;
            }
            if (req.last.len > 0) {
                const v = int_arg(req.last) orelse return error.BadRequest;
                if (v < -1 or v > s.len) return error.BadRequest;
                last = v;
            }
            res.groups = try scan(
                gpa,
                s,
                req.pattern,
                req.flags,
                req.lua,
                false,
                if (req.op == 'g') .gmatch else .gsub,
                from,
                last,
                want,
                &res.ints,
                diagnostics,
                cache,
            );
            const per = 2 * res.groups;
            var more = want > 0 and res.ints.items.len / per == want;
            // whole matches that fit, the rest in the next batch
            if (res.ints.items.len > regex.INTS_MAX) {
                res.ints.shrinkRetainingCapacity(regex.INTS_MAX / per * per);
                more = true;
            }
            res.more = if (more) 1 else 0;
        },
        's', 'l' => try replace(gpa, req, req.op == 'l', res, diagnostics, cache),
        else => return error.BadRequest,
    }
}

/// One batch of matches: at most max_n from byte from (0-based), after a match of the same scan
/// that ended at last (-1: none). literal: pattern is plain text. Returns the groups per match.
fn scan(
    gpa: Allocator,
    s: []const u8,
    pattern: []const u8,
    flags: []const u8,
    lua: bool,
    literal: bool,
    mode: match.Scan,
    from: isize,
    last: isize,
    max_n: usize,
    ints: *std.ArrayList(i64),
    diagnostics: ?*Diagnostics,
    cache: ?*regex.Cache,
) (Error || Allocator.Error)!usize {
    if (literal) {
        if (pattern.len == 0) return error.EmptyLiteral;
        var pos: usize = @intCast(from);
        while (ints.items.len / 2 < max_n) {
            const i = std.mem.find(u8, s[pos..], pattern) orelse break;
            try ints.appendSlice(gpa, &.{ @intCast(pos + i), @intCast(pos + i + pattern.len) });
            pos += i + pattern.len;
        }
        return 1;
    }
    if (max_n == 0) return 1;
    if (lua) return match.text_match_scan(
        gpa,
        s,
        pattern,
        mode,
        from,
        max_n,
        false,
        ints,
        last,
        diagnostics,
    );
    return regex.exec_cached(
        gpa,
        s,
        pattern,
        flags,
        from,
        max_n,
        ints,
        false,
        std.math.maxInt(usize),
        last,
        cache,
    );
}

/// gsub with a replacement string, or a literal replace: every match up to n. Past one batch of
/// matches, two passes: the first sizes the result batch by batch, the second writes it.
fn replace(
    gpa: Allocator,
    req: Request,
    literal: bool,
    res: *Result,
    diagnostics: ?*Diagnostics,
    cache: ?*regex.Cache,
) (Error || Allocator.Error)!void {
    const s = req.s;
    const ints = &res.ints;
    var limit: usize = std.math.maxInt(usize);
    if (req.n.len > 0) {
        const v = int_arg(req.n) orelse return error.CountNotInteger;
        limit = @intCast(@max(v, 0));
    }
    const groups = try scan(
        gpa,
        s,
        req.pattern,
        req.flags,
        req.lua,
        literal,
        .gsub,
        0,
        -1,
        @min(limit, regex.MATCHES_MAX),
        ints,
        diagnostics,
        cache,
    );
    const per = 2 * groups;
    var count = ints.items.len / per;
    const first: i64 = if (count > 0) ints.items[0] else -1;
    var out: []u8 = undefined;
    if (count < regex.MATCHES_MAX or count == limit) {
        out = try substitute(gpa, s, req.repl, ints.items, groups, literal, req.lua, diagnostics);
    } else {
        try repl_check(req.repl, ints.items, groups, literal, req.lua, diagnostics);
        var b: std.ArrayList(u8) = .empty;
        errdefer b.deinit(gpa);
        var size: usize = 0;
        for ([_]bool{ false, true }) |write| {
            if (write) {
                if (size > regex.RESULT_MAX) return error.ResultTooLarge;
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
                    _ = try scan(
                        gpa,
                        s,
                        req.pattern,
                        req.flags,
                        req.lua,
                        literal,
                        .gsub,
                        ip,
                        if (total > 0) ip else -1,
                        @min(limit - total, regex.MATCHES_MAX),
                        ints,
                        diagnostics,
                        cache,
                    );
                }
                const k = ints.items.len / per;
                const pass = repl_pass(
                    if (write) &b else null,
                    s,
                    req.repl,
                    ints.items,
                    k,
                    groups,
                    literal,
                    pos,
                );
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
}

/// A script number as text ("3", "-1", "2.0") to an integer.
fn int_arg(text: []const u8) ?isize {
    if (std.fmt.parseInt(isize, text, 10)) |i| return i else |_| {}
    const x = std.fmt.parseFloat(f64, text) catch return null;
    if (x != @floor(x)) return null;
    return @intFromFloat(std.math.clamp(x, -1e15, 1e15));
}

const InitArg = struct { off: isize = 0, past: bool = false };

/// init (1-based, negative from the end, "" = 1) to a 0-based offset; past: beyond the end.
pub fn init_arg(text: []const u8, n: usize) error{InitNotInteger}!InitArg {
    if (text.len == 0) return .{};
    var v = int_arg(text) orelse return error.InitNotInteger;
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

/// The replacement's check, once: %0-%9 (whole match, captures) and %%; ints: the first
/// batch's matches. lua: string.gsub (stock Lua checks the replacement only at a match).
fn repl_check(
    repl: []const u8,
    ints: []const i64,
    groups: usize,
    raw: bool,
    lua: bool,
    diagnostics: ?*Diagnostics,
) error{ BadResult, BadPercent, InvalidReplacementIndex, UnfinishedCapture }!void {
    if (groups < 1 or ints.len % (2 * groups) != 0) return error.BadResult;
    const matches = ints.len / (2 * groups);
    if (raw or (lua and matches == 0)) return;
    var i: usize = 0;
    while (i < repl.len) : (i += 1) {
        if (repl[i] != '%') continue;
        i += 1;
        if (i == repl.len) return error.BadPercent;
        const d = repl[i];
        if (d == '%') continue;
        if (d < '0' or d > '9') return error.BadPercent;
        const g: u8 = d - '0';
        if (g >= groups and !(groups == 1 and g == 1)) {
            if (diagnostics) |x| x.capture_index = g;
            return error.InvalidReplacementIndex;
        }
        // the first match's spans; re.gsub checks the replacement with no match too
        if (g > 0 and groups > 1 and matches > 0 and
            ints[2 * g + 1] == -3) return error.UnfinishedCapture;
    }
}

const Pass = struct { size: usize, next: usize };

/// The text from pos up to the end of the last of matches, each match replaced (a null b: only
/// sized; else b has the capacity). Returns its bytes and where the text after it starts.
fn repl_pass(
    b: ?*std.ArrayList(u8),
    s: []const u8,
    repl: []const u8,
    ints: []const i64,
    matches: usize,
    groups: usize,
    raw: bool,
    pos_in: usize,
) Pass {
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

fn part(
    s: []const u8,
    ints: []const i64,
    base: usize,
    g: usize,
    groups: usize,
    num: *[24]u8,
) []const u8 {
    if (groups == 1 and g == 1) return s[@intCast(ints[base])..@intCast(ints[base + 1])];
    const a = ints[base + 2 * g];
    const b = ints[base + 2 * g + 1];
    if (b == -2) return std.mem.print(num, "{d}", .{a + 1}) catch unreachable; // a position capture
    if (a < 0) return "";
    return s[@intCast(a)..@intCast(b)];
}

/// s with each match (ints: groups pairs per match) replaced: raw, or with %0-%9 and %%.
fn substitute(
    gpa: Allocator,
    s: []const u8,
    repl: []const u8,
    ints: []const i64,
    groups: usize,
    raw: bool,
    lua: bool,
    diagnostics: ?*Diagnostics,
) (Error || Allocator.Error)![]u8 {
    try repl_check(repl, ints, groups, raw, lua, diagnostics);
    const matches = ints.len / (2 * groups);
    const sized = repl_pass(null, s, repl, ints, matches, groups, raw, 0);
    const size = sized.size + s.len - sized.next;
    if (size > regex.RESULT_MAX) return error.ResultTooLarge;
    var b: std.ArrayList(u8) = try .initCapacity(gpa, size);
    errdefer b.deinit(gpa);
    const pass = repl_pass(&b, s, repl, ints, matches, groups, raw, 0);
    b.appendSliceAssumeCapacity(s[pass.next..]);
    assert(b.items.len == size);
    return b.toOwnedSlice(gpa);
}

const testing = std.testing;

// reference: src/codemode/lua_runtime_cache_test.odin:7
test "reference contract: regex request cache" {
    const gpa = testing.allocator;
    var cache: regex.Cache = .init(gpa);
    defer cache.deinit();
    const cases = [_]struct { subject: []const u8, pattern: []const u8, flags: []const u8 }{
        .{ .subject = "caf\xc3\xa9 old_name", .pattern = "old_\\w+", .flags = "" },
        .{ .subject = "\xff old_name", .pattern = "old_\\w+", .flags = "" },
        .{ .subject = "caf\xc3\xa9 old_name", .pattern = "old_\\w+", .flags = "" },
        .{ .subject = "OLD_NAME", .pattern = "old_\\w+", .flags = "i" },
        .{ .subject = "a\nb", .pattern = "(?m)^b", .flags = "" },
        .{ .subject = "\xe9", .pattern = "\xe9", .flags = "" },
        .{ .subject = "abc", .pattern = "(", .flags = "" },
        .{ .subject = "abc", .pattern = "a", .flags = "?" },
        .{ .subject = "abc", .pattern = "()", .flags = "" },
        .{ .subject = "abc", .pattern = "z", .flags = "" },
    };
    for (0..3) |_| {
        for (cases) |case| {
            const request: Request = .{
                .op = 'g',
                .n = "10",
                .s = case.subject,
                .pattern = case.pattern,
                .flags = case.flags,
            };
            var uncached: Result = .{};
            defer uncached.deinit(gpa);
            var cached: Result = .{};
            defer cached.deinit(gpa);
            const want = try request_error_text(run_request(gpa, request, &uncached, null, null));
            const got = try request_error_text(run_request(gpa, request, &cached, null, &cache));
            try testing.expectEqual(uncached.groups, cached.groups);
            try testing.expectEqualStrings(want, got);
            try testing.expectEqualSlices(i64, uncached.ints.items, cached.ints.items);
        }
    }
    // An early work-budget error must not poison the scratch allocator or next call.
    var result: Result = .{};
    defer result.deinit(gpa);
    const big = try gpa.alloc(u8, regex.RUN_CELLS / 2);
    defer gpa.free(big);
    @memset(big, 'a');
    var request: Request = .{ .op = 'g', .n = "1", .s = big, .pattern = "(a)" };
    const failed = try request_error_text(run_request(gpa, request, &result, null, &cache));
    try testing.expect(std.mem.find(u8, failed, "subject too large") != null);
    result.ints.clearRetainingCapacity();
    request.s = "a";
    try run_request(gpa, request, &result, null, &cache);
    try testing.expectEqual(4, result.ints.items.len);
    // These are distinct compile slots. Equivalence alone also passes if both arms bypass them.
    try testing.expect(cache.entries[0] != null);
    try testing.expect(cache.entries[1] != null);
}

fn request_error_text(result: (Error || Allocator.Error)!void) Allocator.Error![]const u8 {
    result catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |failure| return describe(failure, .{}),
    };
    return "";
}

test "gsub requests replace with captures, counts and limits" {
    // Goal: the 's' results; method: run on small subjects, out and count compared.
    const cases =
        [_]struct {
            s: []const u8,
            p: []const u8,
            r: []const u8,
            n: []const u8 = "",
            out: []const u8,
            count: usize,
        }{
            .{ .s = "hello world", .p = "o", .r = "0", .out = "hell0 w0rld", .count = 2 },
            .{ .s = "hello world", .p = "o", .r = "0", .n = "1", .out = "hell0 world", .count = 1 },
            .{ .s = "hello", .p = "()l", .r = "%1", .out = "he34o", .count = 2 },
            .{ .s = "abc", .p = "", .r = "-", .out = "-a-b-c-", .count = 4 },
            .{ .s = "abc", .p = ".", .r = "%0", .n = "-1", .out = "abc", .count = 0 },
        };
    for (cases) |c| {
        var res: Result = .{};
        defer res.deinit(testing.allocator);
        try run(
            testing.allocator,
            .{ .op = 's', .lua = true, .pattern = c.p, .repl = c.r, .s = c.s, .n = c.n },
            &res,
            null,
        );
        try testing.expectEqualStrings(c.out, res.out);
        try testing.expectEqual(c.count, res.count);
    }
    var res: Result = .{};
    defer res.deinit(testing.allocator);
    var diagnostics: Diagnostics = .{};
    const failed = run(
        testing.allocator,
        .{ .op = 's', .lua = true, .pattern = "b", .repl = "%2", .s = "abc" },
        &res,
        &diagnostics,
    );
    try testing.expectError(error.InvalidReplacementIndex, failed);
    try testing.expectEqualStrings(
        "invalid capture index %2 in replacement string",
        describe(error.InvalidReplacementIndex, diagnostics),
    );
}

test "lookaround patterns match and substitute; invalid syntax still gets syntax text" {
    // Goal: all four lookaround forms work in find and gsub; malformed syntax gets BAD_REGEX_TEXT.
    {
        var res: Result = .{};
        defer res.deinit(testing.allocator);
        var diagnostics: Diagnostics = .{};
        try run(
            testing.allocator,
            .{ .op = 's', .pattern = "(?<=_)rune\\b", .repl = "x", .s = "a_rune rune" },
            &res,
            &diagnostics,
        );
        try testing.expectEqualStrings("a_x rune", res.out);
    }
    {
        var res: Result = .{};
        defer res.deinit(testing.allocator);
        var diagnostics: Diagnostics = .{};
        try run(
            testing.allocator,
            .{ .op = 'f', .pattern = "rune(?=_)", .s = "rune rune_a" },
            &res,
            &diagnostics,
        );
        try testing.expectEqual(@as(usize, 2), res.ints.items.len);
        try testing.expectEqual(@as(i64, 5), res.ints.items[0]);
        try testing.expectEqual(@as(i64, 9), res.ints.items[1]);
    }
    {
        var res: Result = .{};
        defer res.deinit(testing.allocator);
        var diagnostics: Diagnostics = .{};
        try run(
            testing.allocator,
            .{ .op = 'f', .pattern = "(?<![A-Za-z])rune", .s = "arune _rune" },
            &res,
            &diagnostics,
        );
        try testing.expectEqual(@as(usize, 2), res.ints.items.len);
        try testing.expectEqual(@as(i64, 7), res.ints.items[0]);
        try testing.expectEqual(@as(i64, 11), res.ints.items[1]);
    }
    {
        var res: Result = .{};
        defer res.deinit(testing.allocator);
        var diagnostics: Diagnostics = .{};
        try run(
            testing.allocator,
            .{ .op = 'f', .pattern = "(?!x)a", .s = "xa ba" },
            &res,
            &diagnostics,
        );
        try testing.expectEqual(@as(usize, 2), res.ints.items.len);
        try testing.expectEqual(@as(i64, 1), res.ints.items[0]);
        try testing.expectEqual(@as(i64, 2), res.ints.items[1]);
    }
    {
        var res: Result = .{};
        defer res.deinit(testing.allocator);
        var diagnostics: Diagnostics = .{};
        const failed = run(
            testing.allocator,
            .{ .op = 'f', .pattern = "(a", .s = "a" },
            &res,
            &diagnostics,
        );
        if (failed) |_| return error.TestExpectedError else |err| {
            const text = describe(@errorCast(err), diagnostics);
            try testing.expect(std.mem.find(u8, text, "bad regex: check") != null);
        }
    }
}

test "a gsub past one batch runs in two passes" {
    // Goal: the two-pass path gives the same text; method: more than matches_max matches.
    const s = try testing.allocator.alloc(u8, regex.MATCHES_MAX + 5);
    defer testing.allocator.free(s);
    @memset(s, 'a');
    var res: Result = .{};
    defer res.deinit(testing.allocator);
    try run(
        testing.allocator,
        .{ .op = 's', .lua = true, .pattern = "a", .repl = "bb", .s = s },
        &res,
        null,
    );
    try testing.expectEqual(s.len, res.count);
    try testing.expectEqual(2 * s.len, res.out.len);
}

test "describe_with_pattern includes bounded pattern snippet on bad regex errors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Short dynamic bad regex prints the full quoted pattern before the syntax text.
    const short = try describe_with_pattern(
        arena,
        error.BadRegex,
        .{},
        "^\\s*foo(bar :: proc",
    );
    try testing.expect(std.mem.startsWith(u8, short, "\"^\\\\s*foo(bar :: proc\": bad regex: "));
    const too_many = try describe_with_pattern(
        arena,
        error.TooManyGroups,
        .{},
        "(a)(b)(c)",
    );
    try testing.expectEqualStrings(
        "\"(a)(b)(c)\": too many capture groups (max 32; named groups count): " ++
            "use (?:...) for non-capturing groups",
        too_many,
    );

    // Long pattern is bounded to PATTERN_SNIPPET_MAX bytes with trailing ellipsis.
    var long_pat: [101]u8 = undefined;
    long_pat[0] = '(';
    @memset(long_pat[1..], 'a');
    const long_msg = try describe_with_pattern(arena, error.BadRegex, .{}, &long_pat);
    const suffix = "...\": bad regex: ";
    var expected_prefix: [1 + PATTERN_SNIPPET_MAX + suffix.len]u8 = undefined;
    expected_prefix[0] = '"';
    expected_prefix[1] = '(';
    @memset(expected_prefix[2 .. 1 + PATTERN_SNIPPET_MAX], 'a');
    @memcpy(expected_prefix[1 + PATTERN_SNIPPET_MAX ..], suffix);
    try testing.expect(std.mem.startsWith(u8, long_msg, &expected_prefix));

    // UTF-8 multi-byte boundary does not split a codepoint at PATTERN_SNIPPET_MAX.
    var utf8_pat: [PATTERN_SNIPPET_MAX + 5]u8 = undefined;
    utf8_pat[0] = '(';
    @memset(utf8_pat[1 .. PATTERN_SNIPPET_MAX - 1], 'a');
    @memcpy(utf8_pat[PATTERN_SNIPPET_MAX - 1 .. PATTERN_SNIPPET_MAX + 1], "é");
    @memcpy(utf8_pat[PATTERN_SNIPPET_MAX + 1 ..], "tail");
    const utf8_msg = try describe_with_pattern(arena, error.BadRegex, .{}, &utf8_pat);
    var utf8_prefix: [PATTERN_SNIPPET_MAX + suffix.len]u8 = undefined;
    utf8_prefix[0] = '"';
    utf8_prefix[1] = '(';
    @memset(utf8_prefix[2..PATTERN_SNIPPET_MAX], 'a');
    @memcpy(utf8_prefix[PATTERN_SNIPPET_MAX..], suffix);
    try testing.expect(std.mem.startsWith(u8, utf8_msg, &utf8_prefix));
    try testing.expect(std.mem.startsWith(u8, utf8_msg, &utf8_prefix));
}

test "regex call: literal '#' matches by default and acts as a comment only with x flag" {
    // Literal '#' in re.find without x flag (including leading inline (?i)) must match, not fail.
    {
        var res: Result = .{};
        defer res.deinit(testing.allocator);
        try run(
            testing.allocator,
            .{
                .op = 'f',
                .pattern = "(?i)##\\s*(?:feedback|note)",
                .s = "## Feedback",
            },
            &res,
            null,
        );
        try testing.expectEqual(@as(usize, 2), res.ints.items.len);
        try testing.expectEqual(@as(i64, 0), res.ints.items[0]);
        try testing.expectEqual(@as(i64, 11), res.ints.items[1]);
    }
    {
        var res: Result = .{};
        defer res.deinit(testing.allocator);
        try run(
            testing.allocator,
            .{
                .op = 'g',
                .n = "10",
                .pattern = "## Feedback",
                .s = "intro\n## Feedback\n## Feedback\n",
            },
            &res,
            null,
        );
        try testing.expectEqual(@as(usize, 4), res.ints.items.len);
    }
    // With x flag (either in flags or inline (?x)), '#' starts a comment to end of line.
    {
        var res: Result = .{};
        defer res.deinit(testing.allocator);
        try run(
            testing.allocator,
            .{
                .op = 'f',
                .flags = "x",
                .pattern = "foo # match foo\nbar",
                .s = "foobar",
            },
            &res,
            null,
        );
        try testing.expectEqual(@as(usize, 2), res.ints.items.len);
        try testing.expectEqual(@as(i64, 0), res.ints.items[0]);
        try testing.expectEqual(@as(i64, 6), res.ints.items[1]);
    }
    {
        var res: Result = .{};
        defer res.deinit(testing.allocator);
        try run(
            testing.allocator,
            .{
                .op = 'f',
                .pattern = "(?ix)foo # inline verbose comment\nbar",
                .s = "FOOBAR",
            },
            &res,
            null,
        );
        try testing.expectEqual(@as(usize, 2), res.ints.items.len);
        try testing.expectEqual(@as(i64, 0), res.ints.items[0]);
        try testing.expectEqual(@as(i64, 6), res.ints.items[1]);
    }
}
