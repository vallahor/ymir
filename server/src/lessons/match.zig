//! Error matching: a failure's text against each lesson's signature, the specific words of its
//! symptom (the text a model saw). A word that many lessons hold, a short word, a number or a
//! common word of error output is no signature word. A lesson matches when the error lines
//! hold at least ERROR_HITS of its signature words and ERROR_FRAC of them. At 3 hits and 0.5 a
//! sample of tool results gave only false matches; at 5 and 0.5 the one true match stayed.

const std = @import("std");
const Allocator = std.mem.Allocator;
const lesson = @import("lesson.zig");
const search = @import("../search/search.zig");

pub const ERROR_HITS = 5;
pub const ERROR_FRAC = 0.5;
/// Lessons surfaced for a single failure at most.
pub const TOP_N: u32 = 2;
/// Ranked candidates kept for dedupe, seen and staleness filtering.
pub const CANDIDATES_MAX: u32 = 16;
/// Bytes of error lines looked at.
pub const ERROR_TEXT = 4096;
/// A text without error lines: its last bytes.
const TAIL_BYTES = 1024;
pub const SIG_MAX = 16;
/// A signature word's bytes at least.
const WORD_MIN = 3;

const COMMON = [_][]const u8{
    "error",
    "errors",
    "fail",
    "fails",
    "failed",
    "failure",
    "failures",
    "test",
    "tests",
    "the",
    "and",
    "for",
    "not",
    "was",
    "with",
    "this",
    "that",
    "from",
    "file",
    "files",
    "line",
    "lines",
    "expected",
    "got",
    "src",
    "zig",
    "exit",
    "code",
    "true",
    "false",
    "nil",
    "null",
    "none",
    "value",
    "found",
    "cannot",
    "into",
    "has",
    "are",
    "but",
    "you",
    "can",
    "use",
    "out",
    "all",
    "one",
    "two",
    "its",
    "may",
    "run",
    "see",
    "new",
    "set",
    "get",
    "when",
    "then",
    "after",
    "before",
    "only",
    "each",
    "every",
    "still",
    "never",
    "same",
    "other",
    "what",
    "which",
    "while",
    "there",
    "their",
    "they",
    "them",
    "does",
    "did",
    "had",
    "have",
    "without",
    "where",
    "over",
    "under",
    "more",
    "less",
    "than",
    "some",
    "any",
};

/// The words that mark an error line, lowercase.
const ERROR_MARKS = [_][]const u8{
    "error",
    "fail",
    "panic",
    "assert",
    "expected",
    "leak",
    "bad free",
    "not found",
    "undefined",
    "cannot",
    "no such",
    "timed out",
    "refused",
    "denied",
};

fn common(word: []const u8) bool {
    for (COMMON) |c| {
        if (std.mem.eql(u8, word, c)) return true;
    }
    return false;
}

/// A word worth matching: three bytes or more, mostly letters, not common.
fn specific(word: []const u8) bool {
    if (word.len < WORD_MIN or common(word)) return false;
    var digits: usize = 0;
    for (word) |c| {
        if (std.ascii.isDigit(c)) digits += 1;
    }
    return digits * 2 < word.len;
}

/// Each lesson's signature words: its symptom's specific words that at most an eighth of the
/// lessons hold (the title's when it has no symptom). In the arena.
pub fn signatures(
    arena: Allocator,
    rows: []const lesson.Lesson,
) Allocator.Error![]const []const []const u8 {
    var frequency: std.StringHashMapUnmanaged(u32) = .empty;
    for (rows) |l| {
        const text = try std.mem.join(
            arena,
            "\n",
            &.{ l.title, l.symptom, l.cause, l.fix, l.body },
        );
        for (try search.query_words(arena, text)) |word| {
            const slot = try frequency.getOrPut(arena, word);
            if (!slot.found_existing) slot.value_ptr.* = 0;
            slot.value_ptr.* += 1;
        }
    }
    const most = @max(2, rows.len / 8);
    const out = try arena.alloc([]const []const u8, rows.len);
    for (rows, out) |l, *signature| {
        const source = if (l.symptom.len > 0) l.symptom else l.title;
        var words: std.ArrayList([]const u8) = .empty;
        for (try search.query_words(arena, source)) |word| {
            if (words.items.len >= SIG_MAX) break;
            if (!specific(word) or (frequency.get(word) orelse 0) > most) continue;
            try words.append(arena, word);
        }
        signature.* = words.items;
    }
    return out;
}

/// The error lines of a failure text (lines that say error, fail, panic, ...; else its last
/// KiB), cut at ERROR_TEXT. In the arena.
pub fn error_text(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (out.items.len >= ERROR_TEXT) break;
        for (ERROR_MARKS) |mark| {
            if (std.ascii.findIgnoreCase(line, mark) == null) continue;
            try out.appendSlice(arena, line);
            try out.append(arena, '\n');
            break;
        }
    }
    const found: []const u8 = if (out.items.len > 0) out.items else text[text.len -| TAIL_BYTES..];
    return found[0..@min(found.len, ERROR_TEXT)];
}

pub const Match = struct {
    /// The index of the best lesson; null: no signature word is in the text.
    best: ?u32,
    /// The signature words the text holds.
    hits: u32,
    /// Their share of the signature.
    frac: f64,
    /// The match passes ERROR_HITS and ERROR_FRAC.
    ok: bool,
};

/// Ranked passing matches ordered best-first, bounded by `CANDIDATES_MAX`.
pub const TopMatches = struct {
    items: [CANDIDATES_MAX]Match = undefined,
    len: u32 = 0,

    pub fn slice(matches: *const TopMatches) []const Match {
        return matches.items[0..matches.len];
    }
};

pub const MatchOptions = struct {
    /// Maximum ranked matches to keep (capped at `CANDIDATES_MAX`).
    limit: u32 = TOP_N,
};

fn error_words(
    arena: Allocator,
    text: []const u8,
) Allocator.Error!std.StringHashMapUnmanaged(void) {
    var have: std.StringHashMapUnmanaged(void) = .empty;
    for (try search.query_words(arena, try error_text(arena, text))) |word|
        try have.put(arena, word, {});
    return have;
}

fn score_signature(
    have: *const std.StringHashMapUnmanaged(void),
    signature: []const []const u8,
    index: usize,
) Match {
    var n: u32 = 0;
    for (signature) |word| {
        if (have.contains(word)) n += 1;
    }
    const frac = @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(signature.len));
    return .{
        .best = @intCast(index),
        .hits = n,
        .frac = frac,
        .ok = n >= ERROR_HITS and frac >= ERROR_FRAC,
    };
}

fn match_better(candidate: Match, current: Match) bool {
    return candidate.frac > current.frac or
        (candidate.frac == current.frac and candidate.hits > current.hits);
}

fn insert_ranked(out: *TopMatches, limit: u32, candidate: Match) void {
    if (limit == 0) return;
    var pos: u32 = out.len;
    while (pos > 0 and match_better(candidate, out.items[pos - 1])) : (pos -= 1) {}
    if (pos >= limit) return;
    const new_len = @min(out.len + 1, limit);
    var shift = new_len - 1;
    while (shift > pos) : (shift -= 1) {
        out.items[shift] = out.items[shift - 1];
    }
    out.items[pos] = candidate;
    out.len = new_len;
}

/// The best up to `options.limit` (default `TOP_N`, capped at `CANDIDATES_MAX`) matching lessons
/// above `ERROR_HITS` and `ERROR_FRAC`, ordered best-first.
pub fn error_matches(
    arena: Allocator,
    signatures_of: []const []const []const u8,
    text: []const u8,
    options: MatchOptions,
) Allocator.Error!TopMatches {
    const limit = @min(options.limit, CANDIDATES_MAX);
    var out: TopMatches = .{};
    if (limit == 0 or signatures_of.len == 0) return out;
    const have = try error_words(arena, text);
    for (signatures_of, 0..) |signature, i| {
        if (signature.len == 0) continue;
        const scored = score_signature(&have, signature, i);
        if (!scored.ok) continue;
        insert_ranked(&out, limit, scored);
    }
    return out;
}

/// The lesson whose signature a failure text matches best.
pub fn error_match(
    arena: Allocator,
    signatures_of: []const []const []const u8,
    text: []const u8,
) Allocator.Error!Match {
    const have = try error_words(arena, text);
    var found: Match = .{ .best = null, .hits = 0, .frac = 0, .ok = false };
    for (signatures_of, 0..) |signature, i| {
        if (signature.len == 0) continue;
        const scored = score_signature(&have, signature, i);
        if (scored.hits == 0) continue;
        if (found.best == null or match_better(scored, found)) found = scored;
    }
    return found;
}

const testing = std.testing;

const SAMPLE = [_]lesson.Lesson{
    .{
        .title = "Credentials",
        .symptom = "credential validation failed for provider anthropic " ++
            "token expired refresh rejected",
    },
    .{ .title = "Painter leak", .symptom = "painter glyph cache leaks after resize" },
};

test "lesson match: common words, short words and numbers make no signature" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const rows = [_]lesson.Lesson{
        .{ .title = "t", .symptom = "the test failed at 12345 in quokka" },
    };
    const sigs = try signatures(arena_state.allocator(), &rows);
    try testing.expectEqual(1, sigs[0].len);
    try testing.expectEqualStrings("quokka", sigs[0][0]);
}

test "lesson match: a failure that holds enough signature words matches its lesson" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sigs = try signatures(arena, &SAMPLE);
    const found = try error_match(
        arena,
        sigs,
        "ok line\nerror: credential validation failed: provider anthropic token expired\n",
    );
    try testing.expectEqual(0, found.best.?);
    try testing.expect(found.ok);
}

test "lesson match: a failure with few signature words does not pass" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sigs = try signatures(arena, &SAMPLE);
    const found = try error_match(arena, sigs, "error: painter leaks\n");
    try testing.expectEqual(1, found.best.?);
    try testing.expect(!found.ok);
}

test "lesson match: the error lines are the lines that say error; else the text's tail" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("Error: boom\n", try error_text(arena, "a\nError: boom\nb"));
    try testing.expectEqualStrings("all fine", try error_text(arena, "all fine"));
}

test "lesson match: error_matches ranks passing lessons best-first up to TOP_N and limit" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const rows = [_]lesson.Lesson{
        .{
            .title = "Partial",
            .symptom = "alpha bravo charlie delta echo foxtrot golf hotel",
        },
        .{
            .title = "Strong",
            .symptom = "quokka wombat numbat platypus echidna",
        },
        .{
            .title = "Weak",
            .symptom = "zephyr nimbus cirrus stratus cumulus",
        },
        .{
            .title = "Medium",
            .symptom = "cobalt nickel copper silver bronze platinum",
        },
    };
    const sigs = try signatures(arena, &rows);
    const text =
        "error: alpha bravo charlie delta echo\n" ++
        "error: quokka wombat numbat platypus echidna\n" ++
        "error: cobalt nickel copper silver bronze\n" ++
        "error: zephyr nimbus\n";
    // Strong: 5/5 = 1.0, Medium: 5/6 = 0.833, Partial: 5/8 = 0.625, Weak: 2/5 (fails threshold).
    const top2 = try error_matches(arena, sigs, text, .{});
    try testing.expectEqual(TOP_N, top2.len);
    try testing.expectEqual(1, top2.slice()[0].best.?);
    try testing.expectEqual(3, top2.slice()[1].best.?);
    try testing.expect(top2.slice()[0].ok and top2.slice()[1].ok);

    const all = try error_matches(arena, sigs, text, .{ .limit = CANDIDATES_MAX });
    try testing.expectEqual(3, all.len);
    try testing.expectEqual(1, all.slice()[0].best.?);
    try testing.expectEqual(3, all.slice()[1].best.?);
    try testing.expectEqual(0, all.slice()[2].best.?);
}
