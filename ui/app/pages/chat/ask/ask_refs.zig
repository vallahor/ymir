//! Where an ask_user question comes from, found in the session's timeline: the row a quote of
//! an earlier message or tool output was copied from, and "Related", the rows that share the
//! most of the question's words. Matching is loose, as a model copies text: letters and digits
//! only, ASCII lower-cased, and any run of anything else is one space.
//! Reference: src/agent/ask.odin (ask_quote_find, ask_terms, ask_related) at a0301b53d.

const std = @import("std");
const ymir_client = @import("ymir_client");

const Allocator = std.mem.Allocator;
const Timeline = ymir_client.timeline.Timeline;
const RowView = ymir_client.timeline.RowView;
const assert = std.debug.assert;

/// The newest rows a quote or a related term is looked for in.
pub const QUOTE_ITEMS = 3000;
pub const RELATED_TERMS = 10;
pub const RELATED_MAX = 5;
/// Bytes of context before a related hit's term, and after it.
const SNIPPET_BEFORE = 40;
const SNIPPET_AFTER = 140;
/// The tool whose calls Related never lists: the questions themselves.
const ASK_TOOL = "ask_user";

const STOP_WORDS = std.StaticStringMap(void).initComptime(.{
    .{"about"},  .{"after"},  .{"also"},   .{"and"},     .{"been"},  .{"before"},
    .{"both"},   .{"could"},  .{"does"},   .{"each"},    .{"from"},  .{"have"},
    .{"here"},   .{"into"},   .{"just"},   .{"like"},    .{"more"},  .{"most"},
    .{"much"},   .{"only"},   .{"other"},  .{"should"},  .{"some"},  .{"than"},
    .{"that"},   .{"their"},  .{"them"},   .{"then"},    .{"there"}, .{"these"},
    .{"they"},   .{"this"},   .{"those"},  .{"want"},    .{"what"},  .{"when"},
    .{"where"},  .{"which"},  .{"while"},  .{"will"},    .{"with"},  .{"would"},
    .{"your"},   .{"said"},   .{"says"},   .{"keep"},    .{"make"},  .{"need"},
    .{"prefer"}, .{"choose"}, .{"option"}, .{"options"}, .{"use"},   .{"using"},
    .{"para"},   .{"como"},   .{"qual"},   .{"quais"},   .{"isso"},  .{"esse"},
    .{"essa"},   .{"este"},   .{"esta"},   .{"voce"},
    .{"você"},
    .{"mais"},   .{"pelo"},   .{"pela"},   .{"com"},     .{"sem"},   .{"onde"},
    .{"quando"}, .{"porque"}, .{"deve"},   .{"devo"},    .{"fazer"}, .{"usar"},
    .{"agora"},  .{"depois"}, .{"ainda"},
    .{"também"},
    .{"então"},
    .{"sobre"},  .{"cada"},
});

/// A place in the timeline: the row, and the bytes `lo..hi` of its text it covers.
pub const Hit = struct {
    row: u32,
    lo: u32,
    hi: u32,
    /// The bytes are in a tool's output, not in a message's text.
    in_output: bool,
    /// How many of the question's terms the row has (Related only).
    score: u32 = 0,
    /// One line around the first term (Related only).
    snippet: []const u8 = "",
};

/// The text a search reads in a row: a message's text or a tool's output; null: none.
const Source = struct { text: []const u8, output: bool };

fn source_of(view: RowView) ?Source {
    return switch (view.kind) {
        .user_message, .agent_message => .{ .text = view.body, .output = false },
        .tool_call => .{ .text = view.body, .output = true },
        else => null,
    };
}

/// A codepoint that counts as a letter or a digit. Past ASCII, the punctuation blocks (Latin-1
/// signs, General Punctuation with the typographic quotes, CJK punctuation) do not.
fn is_word(codepoint: u21) bool {
    if (codepoint < 0x80) return std.ascii.isAlphanumeric(@intCast(codepoint));
    if (codepoint >= 0xA0 and codepoint <= 0xBF) return false;
    if (codepoint == 0xD7 or codepoint == 0xF7) return false;
    if (codepoint >= 0x2000 and codepoint <= 0x206F) return false;
    if (codepoint >= 0x3000 and codepoint <= 0x303F) return false;
    return codepoint != 0xFFFD;
}

/// The length of the UTF-8 sequence at `text[at]`, and its codepoint (U+FFFD when invalid).
fn decode(text: []const u8, at: usize) struct { u21, usize } {
    const length = std.unicode.utf8ByteSequenceLength(text[at]) catch return .{ 0xFFFD, 1 };
    if (at + length > text.len) return .{ 0xFFFD, 1 };
    const codepoint = std.unicode.utf8Decode(text[at..][0..length]) catch return .{ 0xFFFD, 1 };
    return .{ codepoint, length };
}

/// `text` as the search compares it, into `out`; `offsets` (when given) gets, per byte of the
/// result, the byte in `text` of the codepoint it came from.
fn fold(
    gpa: Allocator,
    text: []const u8,
    out: *std.ArrayList(u8),
    offsets: ?*std.ArrayList(u32),
) Allocator.Error![]const u8 {
    out.clearRetainingCapacity();
    // A space follows a skipped codepoint, so the result is never longer than `text`.
    try out.ensureTotalCapacity(gpa, text.len);
    if (offsets) |list| {
        list.clearRetainingCapacity();
        try list.ensureTotalCapacity(gpa, text.len);
    }
    var gap = false;
    var at: usize = 0;
    while (at < text.len) {
        const codepoint, const length = decode(text, at);
        defer at += length;
        if (!is_word(codepoint)) {
            gap = out.items.len > 0;
            continue;
        }
        if (gap) {
            out.appendAssumeCapacity(' ');
            if (offsets) |list| list.appendAssumeCapacity(@intCast(at));
            gap = false;
        }
        if (codepoint < 0x80) {
            out.appendAssumeCapacity(std.ascii.toLower(text[at]));
        } else out.appendSliceAssumeCapacity(text[at..][0..length]);
        if (offsets) |list| {
            for (0..length) |_| list.appendAssumeCapacity(@intCast(at));
        }
    }
    assert(out.items.len <= text.len);
    return out.items;
}

/// Where `quote` is in the timeline, newest row first; null: not found.
pub fn quote_find(
    gpa: Allocator,
    timeline: *const Timeline,
    quote: []const u8,
) Allocator.Error!?Hit {
    var wanted: std.ArrayList(u8) = .empty;
    defer wanted.deinit(gpa);
    var folded: std.ArrayList(u8) = .empty;
    defer folded.deinit(gpa);
    var offsets: std.ArrayList(u32) = .empty;
    defer offsets.deinit(gpa);
    const q = try fold(gpa, quote, &wanted, null);
    if (q.len < 3) return null;
    const count = timeline.row_count();
    var row: u32 = count;
    while (row > count -| QUOTE_ITEMS) {
        row -= 1;
        const source = source_of(timeline.row(row)) orelse continue;
        if (source.text.len < q.len / 2) continue;
        const t = try fold(gpa, source.text, &folded, &offsets);
        const j = std.mem.find(u8, t, q) orelse continue;
        const end = offsets.items[j + q.len - 1];
        _, const length = decode(source.text, end);
        return .{
            .row = row,
            .lo = offsets.items[j],
            .hi = end + @as(u32, @intCast(length)),
            .in_output = source.output,
        };
    }
    return null;
}

/// The words of `text` a search looks for: 4 codepoints or more, not a stop word, each once,
/// at most `RELATED_TERMS`.
pub fn terms(arena: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var folded: std.ArrayList(u8) = .empty;
    const f = try fold(arena, text, &folded, null);
    var out: std.ArrayList([]const u8) = try .initCapacity(arena, RELATED_TERMS);
    var words = std.mem.splitScalar(u8, f, ' ');
    while (words.next()) |word| {
        const length = std.unicode.utf8CountCodepoints(word) catch word.len;
        if (length < 4 or STOP_WORDS.has(word)) continue;
        if (contains(out.items, word)) continue;
        out.appendAssumeCapacity(word);
        if (out.items.len == RELATED_TERMS) break;
    }
    return out.items;
}

fn contains(words: []const []const u8, word: []const u8) bool {
    for (words) |seen| if (std.mem.eql(u8, seen, word)) return true;
    return false;
}

/// The index of `word` in folded `t` as a whole word or the start of one ("cache" finds
/// "caches"); null: none.
fn word_at(t: []const u8, word: []const u8) ?usize {
    var at: usize = 0;
    while (at < t.len) {
        const j = std.mem.findPos(u8, t, at, word) orelse return null;
        if (j == 0 or t[j - 1] == ' ') return j;
        at = j + 1;
    }
    return null;
}

/// One line of `text` around byte `at`: whitespace runs are one space, "…" where it was cut.
fn snippet(arena: Allocator, text: []const u8, at: u32) Allocator.Error![]const u8 {
    var lo: usize = at -| SNIPPET_BEFORE;
    var hi: usize = @min(@as(usize, at) + SNIPPET_AFTER, text.len);
    while (lo > 0 and is_continuation(text[lo])) lo -= 1;
    while (hi < text.len and is_continuation(text[hi])) hi += 1;
    var out: std.ArrayList(u8) = try .initCapacity(arena, hi - lo + 2 * "…".len);
    if (lo > 0) out.appendSliceAssumeCapacity("…");
    var space = false;
    for (text[lo..hi]) |byte| {
        if (std.ascii.isWhitespace(byte)) {
            space = true;
            continue;
        }
        if (space and out.items.len > 0) out.appendAssumeCapacity(' ');
        space = false;
        out.appendAssumeCapacity(byte);
    }
    if (hi < text.len) out.appendSliceAssumeCapacity("…");
    return out.items;
}

fn is_continuation(byte: u8) bool {
    return byte & 0xC0 == 0x80;
}

/// The rows that share the most of `words`: best first, then newest; at most `max`. Messages
/// and tool output, never the ask_user calls. A row needs 2 terms (1 when only one is looked
/// for).
pub fn related(
    arena: Allocator,
    timeline: *const Timeline,
    words: []const []const u8,
    max: u32,
) Allocator.Error![]const Hit {
    if (words.len == 0) return &.{};
    const need: u32 = if (words.len == 1) 1 else 2;
    var out: std.ArrayList(Hit) = .empty;
    var folded: std.ArrayList(u8) = .empty;
    var offsets: std.ArrayList(u32) = .empty;
    const count = timeline.row_count();
    var row: u32 = count;
    while (row > count -| QUOTE_ITEMS) {
        row -= 1;
        const view = timeline.row(row);
        if (view.kind == .tool_call and std.mem.eql(u8, view.title, ASK_TOOL)) continue;
        const source = source_of(view) orelse continue;
        if (source.text.len == 0) continue;
        const t = try fold(arena, source.text, &folded, &offsets);
        var score: u32 = 0;
        var first: ?usize = null;
        var first_len: usize = 0;
        for (words) |word| {
            const j = word_at(t, word) orelse continue;
            score += 1;
            if (first == null or j < first.?) {
                first = j;
                first_len = word.len;
            }
        }
        if (score < need) continue;
        const lo = offsets.items[first.?];
        const end = offsets.items[first.? + first_len - 1];
        _, const length = decode(source.text, end);
        try out.append(arena, .{
            .row = row,
            .lo = lo,
            .hi = end + @as(u32, @intCast(length)),
            .in_output = source.output,
            .score = score,
            .snippet = try snippet(arena, source.text, lo),
        });
    }
    // Insertion sort is stable: newest first within a score.
    std.sort.insertion(Hit, out.items, {}, better);
    return out.items[0..@min(out.items.len, max)];
}

fn better(_: void, a: Hit, b: Hit) bool {
    return a.score > b.score;
}
