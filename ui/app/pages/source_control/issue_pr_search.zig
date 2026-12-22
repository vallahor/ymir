//! Typed issue and pull-request search index for the composer `#` picker.
//!
//! Matches queries against number (exact then prefix), title (case-insensitive substring and
//! multi-token), and body text (case-insensitive substring and multi-token with a bounded
//! single-line snippet excerpt). All ranking runs in fixed stack buffers without heap allocation.

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

/// Maximum ranked results returned from one search.
pub const RESULTS_MAX: usize = 20;
/// Maximum UTF-8 bytes kept in a body match snippet excerpt.
pub const SNIPPET_BYTES_MAX: usize = 96;
/// Maximum whitespace-separated tokens evaluated for a multi-word query.
pub const QUERY_TOKENS_MAX: usize = 8;
/// Maximum items retained in a unified catalog snapshot.
pub const CATALOG_MAX: usize = 256;
/// Maximum body bytes copied into a catalog entry.
pub const CATALOG_BODY_MAX: usize = 4096;

pub const ForgeItemKind = enum(u8) {
    issue,
    pr,

    pub fn label(kind: ForgeItemKind) []const u8 {
        return switch (kind) {
            .issue => "Issue",
            .pr => "PR",
        };
    }
};

pub const ForgeItemState = enum(u8) {
    open,
    draft,
    merged,
    closed,

    pub fn label(state: ForgeItemState) []const u8 {
        return switch (state) {
            .open => "Open",
            .draft => "Draft",
            .merged => "Merged",
            .closed => "Closed",
        };
    }

    pub fn priority(state: ForgeItemState) u8 {
        return switch (state) {
            .open => 3,
            .draft => 2,
            .merged => 1,
            .closed => 0,
        };
    }
};

pub const ForgeSearchItem = struct {
    kind: ForgeItemKind,
    number: u32,
    title: []const u8,
    body: []const u8 = "",
    state: ForgeItemState = .open,
    author: []const u8 = "",
    updated_at: []const u8 = "",
};

pub const MatchField = enum(u8) {
    recent,
    number_exact,
    number_prefix,
    title,
    body,
};

pub const SearchHit = struct {
    index: u32,
    score: i32,
    field: MatchField,
    snippet_bytes: [SNIPPET_BYTES_MAX]u8 = undefined,
    snippet_len: u8 = 0,

    pub fn snippet(hit: *const SearchHit) []const u8 {
        return hit.snippet_bytes[0..hit.snippet_len];
    }
};

const TIER_NUMBER_EXACT: i32 = 100_000;
const TIER_NUMBER_PREFIX: i32 = 80_000;
const TIER_TITLE_EXACT: i32 = 55_000;
const TIER_TITLE_TOKENS: i32 = 45_000;
const TIER_MIXED_TOKENS: i32 = 30_000;
const TIER_BODY_EXACT: i32 = 22_000;
const TIER_BODY_TOKENS: i32 = 15_000;

/// Ranks `items` against `raw_query` and writes up to `@min(out.len, RESULTS_MAX)` best hits
/// into `out`. Empty queries list most recently updated open PRs and issues first.
pub fn search_items(
    items: []const ForgeSearchItem,
    raw_query: []const u8,
    out: []SearchHit,
) []SearchHit {
    const cap = @min(out.len, RESULTS_MAX);
    if (cap == 0 or items.len == 0) return out[0..0];

    const cleaned = clean_query(raw_query);
    var count: usize = 0;

    for (items, 0..) |item, idx| {
        const hit = score_item(item, @intCast(idx), cleaned) orelse continue;
        insert_ranked(out, &count, cap, hit, items);
    }
    return out[0..count];
}

fn insert_ranked(
    out: []SearchHit,
    count: *usize,
    cap: usize,
    candidate: SearchHit,
    items: []const ForgeSearchItem,
) void {
    var pos = count.*;
    while (pos > 0 and hit_beats(candidate, out[pos - 1], items)) {
        if (pos < cap) out[pos] = out[pos - 1];
        pos -= 1;
    }
    if (pos < cap) {
        out[pos] = candidate;
        if (count.* < cap) count.* += 1;
    }
}

fn hit_beats(a: SearchHit, b: SearchHit, items: []const ForgeSearchItem) bool {
    if (a.score != b.score) return a.score > b.score;
    return item_tie_beats(items[a.index], items[b.index]);
}

fn item_tie_beats(a: ForgeSearchItem, b: ForgeSearchItem) bool {
    const pa = a.state.priority();
    const pb = b.state.priority();
    if (pa != pb) return pa > pb;
    const cmp = std.mem.order(u8, a.updated_at, b.updated_at);
    if (cmp != .eq) return cmp == .gt;
    if (a.number != b.number) return a.number > b.number;
    return a.kind == .pr and b.kind == .issue;
}

/// Trims surrounding whitespace and strips one optional leading `#`.
fn clean_query(raw: []const u8) []const u8 {
    var q = std.mem.trim(u8, raw, " \t\r\n");
    if (q.len > 0 and q[0] == '#') {
        q = std.mem.trim(u8, q[1..], " \t\r\n");
    }
    return q;
}

fn is_all_digits(bytes: []const u8) bool {
    if (bytes.len == 0) return false;
    for (bytes) |byte| {
        if (!std.ascii.isDigit(byte)) return false;
    }
    return true;
}

fn score_item(item: ForgeSearchItem, index: u32, query: []const u8) ?SearchHit {
    const state_bonus: i32 = @as(i32, item.state.priority()) * 10;

    if (query.len == 0) {
        return .{
            .index = index,
            .score = @as(i32, item.state.priority()) * 100,
            .field = .recent,
        };
    }

    var num_buf: [16]u8 = undefined;
    const num_str = std.mem.print(&num_buf, "{d}", .{item.number}) catch unreachable;

    // Pure numeric query: exact number > prefix number > title mention > body mention.
    if (is_all_digits(query)) {
        if (std.mem.eql(u8, num_str, query)) {
            return .{
                .index = index,
                .score = TIER_NUMBER_EXACT + state_bonus,
                .field = .number_exact,
            };
        }
        if (std.mem.startsWith(u8, num_str, query)) {
            const extra: i32 = @intCast(num_str.len - query.len);
            return .{
                .index = index,
                .score = TIER_NUMBER_PREFIX - extra * 20 + state_bonus,
                .field = .number_prefix,
            };
        }
    }

    // Tokenize multi-word queries on ASCII whitespace.
    var tokens: [QUERY_TOKENS_MAX][]const u8 = undefined;
    var token_count: usize = 0;
    var it = std.mem.tokenizeAny(u8, query, " \t\r\n");
    while (it.next()) |tok| {
        if (token_count >= QUERY_TOKENS_MAX) break;
        tokens[token_count] = tok;
        token_count += 1;
    }
    if (token_count == 0) return null;

    // Fast path: full contiguous query match in title.
    if (find_ascii_ci(item.title, query)) |pos| {
        const bonus = position_bonus(item.title, pos, query.len);
        return .{
            .index = index,
            .score = TIER_TITLE_EXACT + bonus + state_bonus,
            .field = .title,
        };
    }

    // Multi-token AND match across number, title, and body.
    var num_hits: usize = 0;
    var title_hits: usize = 0;
    var body_hits: usize = 0;
    var first_body_pos: ?usize = null;
    var first_body_len: usize = 0;
    var title_bonus: i32 = 0;

    for (tokens[0..token_count]) |raw_tok| {
        const tok = if (raw_tok.len > 1 and raw_tok[0] == '#') raw_tok[1..] else raw_tok;
        const num_exact = is_all_digits(tok) and std.mem.eql(u8, num_str, tok);
        const num_pref = !num_exact and is_all_digits(tok) and std.mem.startsWith(u8, num_str, tok);
        if (num_exact or num_pref) {
            num_hits += 1;
            title_bonus += if (num_exact) 500 else 200;
            continue;
        }
        if (find_ascii_ci(item.title, tok)) |pos| {
            title_hits += 1;
            title_bonus += position_bonus(item.title, pos, tok.len);
            continue;
        }
        if (find_ascii_ci(item.body, tok)) |pos| {
            body_hits += 1;
            if (first_body_pos == null) {
                first_body_pos = pos;
                first_body_len = tok.len;
            }
            continue;
        }
        return null;
    }

    if (body_hits == 0) {
        return .{
            .index = index,
            .score = TIER_TITLE_TOKENS + @min(title_bonus, 8_000) + state_bonus,
            .field = .title,
        };
    }

    // Contiguous body match scores higher than scattered body tokens.
    const exact_body_pos = find_ascii_ci(item.body, query);
    const snippet_pos = exact_body_pos orelse first_body_pos.?;
    const snippet_match_len = if (exact_body_pos != null) query.len else first_body_len;

    const base_score: i32 = if (title_hits > 0 or num_hits > 0)
        TIER_MIXED_TOKENS + @as(i32, @intCast((title_hits + num_hits) * 500)) +
            @min(title_bonus, 4_000)
    else if (exact_body_pos != null)
        TIER_BODY_EXACT + position_bonus(item.body, exact_body_pos.?, query.len)
    else
        TIER_BODY_TOKENS + @as(i32, @intCast(body_hits * 200));

    var hit: SearchHit = .{
        .index = index,
        .score = base_score + state_bonus,
        .field = .body,
    };
    hit.snippet_len = extract_snippet(
        &hit.snippet_bytes,
        item.body,
        snippet_pos,
        snippet_match_len,
    );

    return hit;
}

fn position_bonus(haystack: []const u8, pos: usize, needle_len: usize) i32 {
    var bonus: i32 = 0;
    if (pos == 0) {
        bonus += 1500;
        if (needle_len == haystack.len) bonus += 1500;
    } else if (!std.ascii.isAlphanumeric(haystack[pos - 1])) {
        bonus += 600;
    }
    const end = pos + needle_len;
    if (end == haystack.len or !std.ascii.isAlphanumeric(haystack[end])) {
        bonus += 400;
    }
    const penalty: i32 = @intCast(@min(pos, 1000));
    return bonus - penalty;
}

/// Case-insensitive ASCII substring search returning the first byte offset in `haystack`.
pub fn find_ascii_ci(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > haystack.len) return null;
    const first = std.ascii.toLower(needle[0]);
    const limit = haystack.len - needle.len + 1;
    var i: usize = 0;
    while (i < limit) : (i += 1) {
        if (std.ascii.toLower(haystack[i]) != first) continue;
        var j: usize = 1;
        while (j < needle.len and
            std.ascii.toLower(haystack[i + j]) == std.ascii.toLower(needle[j])) : (j += 1)
        {}
        if (j == needle.len) return i;
    }
    return null;
}

/// Extracts a bounded, UTF-8-safe, single-line snippet centered around `match_pos` in `body`.
pub fn extract_snippet(
    out: *[SNIPPET_BYTES_MAX]u8,
    body: []const u8,
    match_pos: usize,
    match_len: usize,
) u8 {
    if (body.len == 0) return 0;
    const ellipsis = "…";
    const pos = @min(match_pos, body.len);
    const lead_context: usize = 20;

    var start = pos -| lead_context;
    // Snap forward to a UTF-8 codepoint boundary.
    while (start < body.len and (body[start] & 0xc0) == 0x80) start += 1;
    // If trimming from the left, advance past a partial word when close to `start`.
    if (start > 0 and start < pos) {
        const search_end = @min(pos, start + 12);
        var scan = start;
        while (scan < search_end) : (scan += 1) {
            if (is_ascii_space(body[scan])) {
                while (scan < pos and is_ascii_space(body[scan])) scan += 1;
                start = scan;
                break;
            }
        }
    }
    const need_prefix = start > 0;
    var len: usize = 0;
    if (need_prefix) {
        @memcpy(out[0..ellipsis.len], ellipsis);
        len = ellipsis.len;
    }

    // Reserve room for a possible trailing ellipsis so the match fits cleanly.
    const hard_limit = SNIPPET_BYTES_MAX - ellipsis.len;
    var i = start;
    var prev_space = need_prefix;
    var truncated = false;
    while (i < body.len) {
        const b = body[i];
        if (is_ascii_space(b)) {
            if (!prev_space and len < hard_limit) {
                out[len] = ' ';
                len += 1;
                prev_space = true;
            }
            i += 1;
            continue;
        }
        const seq_len = utf8_seq_len(b);
        const char_end = @min(i + seq_len, body.len);
        const width = char_end - i;
        if (len + width > hard_limit) {
            truncated = true;
            break;
        }
        @memcpy(out[len..][0..width], body[i..char_end]);
        len += width;
        prev_space = false;
        i = char_end;
    }
    // Trim trailing space before adding ellipsis or finishing.
    while (len > 0 and out[len - 1] == ' ') len -= 1;
    if (truncated or (i < body.len and has_non_space(body[i..]))) {
        assert(len + ellipsis.len <= SNIPPET_BYTES_MAX);
        @memcpy(out[len..][0..ellipsis.len], ellipsis);
        len += ellipsis.len;
    }
    _ = match_len;
    return @intCast(len);
}

fn is_ascii_space(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r';
}

fn has_non_space(bytes: []const u8) bool {
    for (bytes) |byte| {
        if (!is_ascii_space(byte)) return true;
    }
    return false;
}

fn utf8_seq_len(lead: u8) usize {
    return std.unicode.utf8ByteSequenceLength(lead) catch 1;
}

/// Owned, bounded catalog of issues and pull requests searchable via `#`.
pub const ForgeCatalog = struct {
    const Span = struct {
        start: u32 = 0,
        len: u32 = 0,
    };

    const StoredItem = struct {
        kind: ForgeItemKind,
        number: u32,
        state: ForgeItemState,
        title: Span,
        body: Span,
        author: Span,
        updated_at: Span,
    };

    entries: std.ArrayList(StoredItem) = .empty,
    store: std.ArrayList(u8) = .empty,

    pub fn deinit(catalog: *ForgeCatalog, gpa: Allocator) void {
        catalog.entries.deinit(gpa);
        catalog.store.deinit(gpa);
        catalog.* = .{};
    }

    pub fn clear(catalog: *ForgeCatalog) void {
        catalog.entries.clearRetainingCapacity();
        catalog.store.clearRetainingCapacity();
    }

    pub fn count(catalog: *const ForgeCatalog) usize {
        return catalog.entries.items.len;
    }

    pub fn get(catalog: *const ForgeCatalog, index: usize) ForgeSearchItem {
        const entry = catalog.entries.items[index];
        return .{
            .kind = entry.kind,
            .number = entry.number,
            .title = catalog.slice(entry.title),
            .body = catalog.slice(entry.body),
            .state = entry.state,
            .author = catalog.slice(entry.author),
            .updated_at = catalog.slice(entry.updated_at),
        };
    }

    pub fn find_by_number(catalog: *const ForgeCatalog, number: u32) ?ForgeSearchItem {
        for (0..catalog.entries.items.len) |i| {
            if (catalog.entries.items[i].number == number) return catalog.get(i);
        }
        return null;
    }

    /// Replaces the entire catalog with `items`.
    pub fn set_items(
        catalog: *ForgeCatalog,
        gpa: Allocator,
        items: []const ForgeSearchItem,
    ) Allocator.Error!void {
        catalog.clear();
        for (items) |item| {
            try catalog.upsert(gpa, item);
        }
    }

    /// Inserts or merges an issue/PR entry by `(kind, number)`, preserving non-empty body,
    /// author, and `updated_at` fields when merging list rows with fetched details.
    pub fn upsert(
        catalog: *ForgeCatalog,
        gpa: Allocator,
        item: ForgeSearchItem,
    ) Allocator.Error!void {
        const clipped_body = clip_utf8(item.body, CATALOG_BODY_MAX);
        for (catalog.entries.items) |*existing| {
            if (existing.kind != item.kind or existing.number != item.number) continue;
            const extra = (if (item.title.len > 0) item.title.len else 0) +
                clipped_body.len + item.author.len + item.updated_at.len;
            try catalog.store.ensureUnusedCapacity(gpa, extra);
            if (item.title.len > 0) existing.title = catalog.keep(item.title);
            if (clipped_body.len > 0) existing.body = catalog.keep(clipped_body);
            if (item.author.len > 0) existing.author = catalog.keep(item.author);
            if (item.updated_at.len > 0) existing.updated_at = catalog.keep(item.updated_at);
            existing.state = item.state;
            return;
        }
        if (catalog.entries.items.len >= CATALOG_MAX) return;
        const needed = item.title.len + clipped_body.len + item.author.len + item.updated_at.len;
        try catalog.entries.ensureUnusedCapacity(gpa, 1);
        try catalog.store.ensureUnusedCapacity(gpa, needed);
        catalog.entries.appendAssumeCapacity(.{
            .kind = item.kind,
            .number = item.number,
            .state = item.state,
            .title = catalog.keep(item.title),
            .body = catalog.keep(clipped_body),
            .author = catalog.keep(item.author),
            .updated_at = catalog.keep(item.updated_at),
        });
    }

    /// Searches all catalog items into `out` without heap allocation.
    pub fn search(
        catalog: *const ForgeCatalog,
        raw_query: []const u8,
        out: []SearchHit,
    ) []SearchHit {
        const cap = @min(out.len, RESULTS_MAX);
        if (cap == 0 or catalog.entries.items.len == 0) return out[0..0];

        const cleaned = clean_query(raw_query);
        var found: usize = 0;

        for (0..catalog.entries.items.len) |idx| {
            const item = catalog.get(idx);
            const hit = score_item(item, @intCast(idx), cleaned) orelse continue;
            var pos = found;
            while (pos > 0 and catalog.hit_beats(hit, out[pos - 1])) {
                if (pos < cap) out[pos] = out[pos - 1];
                pos -= 1;
            }
            if (pos < cap) {
                out[pos] = hit;
                if (found < cap) found += 1;
            }
        }
        return out[0..found];
    }

    fn hit_beats(catalog: *const ForgeCatalog, a: SearchHit, b: SearchHit) bool {
        if (a.score != b.score) return a.score > b.score;
        return item_tie_beats(catalog.get(a.index), catalog.get(b.index));
    }

    fn slice(catalog: *const ForgeCatalog, span: Span) []const u8 {
        return catalog.store.items[span.start..][0..span.len];
    }

    fn keep(catalog: *ForgeCatalog, bytes: []const u8) Span {
        const start: u32 = @intCast(catalog.store.items.len);
        catalog.store.appendSliceAssumeCapacity(bytes);
        return .{ .start = start, .len = @intCast(bytes.len) };
    }
};

fn clip_utf8(bytes: []const u8, max_bytes: usize) []const u8 {
    if (bytes.len <= max_bytes) return bytes;
    var cut = max_bytes;
    while (cut > 0 and (bytes[cut] & 0xc0) == 0x80) cut -= 1;
    return bytes[0..cut];
}

const testing = std.testing;

test "issue_pr: empty query lists most recently updated open PRs and issues first" {
    const items = [_]ForgeSearchItem{
        .{
            .kind = .pr,
            .number = 10,
            .title = "Old merged PR",
            .body = "",
            .state = .merged,
            .author = "alice",
            .updated_at = "2026-12-09T12:00:00Z",
        },
        .{
            .kind = .issue,
            .number = 11,
            .title = "Older open issue",
            .body = "",
            .state = .open,
            .author = "bob",
            .updated_at = "2026-12-08T08:00:00Z",
        },
        .{
            .kind = .pr,
            .number = 12,
            .title = "Newest open PR",
            .body = "",
            .state = .open,
            .author = "carol",
            .updated_at = "2026-12-09T11:30:00Z",
        },
        .{
            .kind = .pr,
            .number = 13,
            .title = "Draft PR",
            .body = "",
            .state = .draft,
            .author = "dave",
            .updated_at = "2026-12-09T13:00:00Z",
        },
        .{
            .kind = .issue,
            .number = 14,
            .title = "Closed issue",
            .body = "",
            .state = .closed,
            .author = "eve",
            .updated_at = "2026-12-09T14:00:00Z",
        },
    };

    var out: [RESULTS_MAX]SearchHit = undefined;
    const hits = search_items(&items, "", &out);
    try testing.expectEqual(@as(usize, 5), hits.len);
    try testing.expectEqual(@as(u32, 12), items[hits[0].index].number);
    try testing.expectEqual(@as(u32, 11), items[hits[1].index].number);
    try testing.expectEqual(@as(u32, 13), items[hits[2].index].number);
    try testing.expectEqual(@as(u32, 10), items[hits[3].index].number);
    try testing.expectEqual(@as(u32, 14), items[hits[4].index].number);

    // Leading `#` alone is treated as an empty query.
    const hash_hits = search_items(&items, "#", &out);
    try testing.expectEqual(@as(usize, 5), hash_hits.len);
    try testing.expectEqual(@as(u32, 12), items[hash_hits[0].index].number);
}

test "issue_pr: ranking orders exact number > number prefix > title > body with snippet" {
    const items = [_]ForgeSearchItem{
        .{
            .kind = .issue,
            .number = 900,
            .title = "Layout cleanup",
            .body = "The vbar_id height mismatches when scrolling past row 42 in the pane.",
            .state = .open,
            .author = "bob",
        },
        .{
            .kind = .pr,
            .number = 420,
            .title = "Fix scroll bar thumb alignment",
            .body = "Adjusts thumb height calculation.",
            .state = .open,
            .author = "carol",
        },
        .{
            .kind = .pr,
            .number = 42,
            .title = "Mention #42 scroll behavior",
            .body = "Tracks viewport offset.",
            .state = .open,
            .author = "alice",
        },
        .{
            .kind = .issue,
            .number = 77,
            .title = "Investigate 42ms frame spike",
            .body = "Happens during drag.",
            .state = .open,
            .author = "dave",
        },
    };

    var out: [RESULTS_MAX]SearchHit = undefined;

    // Exact number `#42` > prefix `420` > title substring `42ms` > body substring `42`.
    const num_hits = search_items(&items, "#42", &out);
    try testing.expectEqual(@as(usize, 4), num_hits.len);
    try testing.expectEqual(@as(u32, 42), items[num_hits[0].index].number);
    try testing.expectEqual(MatchField.number_exact, num_hits[0].field);
    try testing.expectEqual(@as(u32, 420), items[num_hits[1].index].number);
    try testing.expectEqual(MatchField.number_prefix, num_hits[1].field);
    try testing.expectEqual(@as(u32, 77), items[num_hits[2].index].number);
    try testing.expectEqual(MatchField.title, num_hits[2].field);
    try testing.expectEqual(@as(u32, 900), items[num_hits[3].index].number);
    try testing.expectEqual(MatchField.body, num_hits[3].field);
    try testing.expect(std.mem.find(u8, num_hits[3].snippet(), "42") != null);

    // Title match `scroll` outranks body match `scrolling`.
    const scroll_hits = search_items(&items, "SCROLL", &out);
    try testing.expectEqual(@as(usize, 3), scroll_hits.len);
    try testing.expectEqual(MatchField.title, scroll_hits[0].field);
    try testing.expectEqual(MatchField.title, scroll_hits[1].field);
    try testing.expectEqual(@as(u32, 900), items[scroll_hits[2].index].number);
    try testing.expectEqual(MatchField.body, scroll_hits[2].field);

    // Body-only identifier `vbar_id` matches with a short snippet excerpt.
    const body_hits = search_items(&items, "vbar_id", &out);
    try testing.expectEqual(@as(usize, 1), body_hits.len);
    try testing.expectEqual(@as(u32, 900), items[body_hits[0].index].number);
    try testing.expectEqual(MatchField.body, body_hits[0].field);
    try testing.expect(std.mem.find(u8, body_hits[0].snippet(), "vbar_id") != null);
    try testing.expect(body_hits[0].snippet().len <= SNIPPET_BYTES_MAX);

    // Multi-word query `scroll bar` requires all tokens to match and ranks title above body.
    const multi_hits = search_items(&items, "scroll bar", &out);
    try testing.expectEqual(@as(usize, 2), multi_hits.len);
    try testing.expectEqual(@as(u32, 420), items[multi_hits[0].index].number);
    try testing.expectEqual(MatchField.title, multi_hits[0].field);
    try testing.expectEqual(@as(u32, 900), items[multi_hits[1].index].number);
    try testing.expectEqual(MatchField.body, multi_hits[1].field);

    // Multi-word query missing a token returns no match.
    try testing.expectEqual(@as(usize, 0), search_items(&items, "scroll missing_token", &out).len);
}

test "issue_pr: top-K bounding and UTF-8 body snippet normalization" {
    var items: [30]ForgeSearchItem = undefined;
    for (0..30) |i| {
        items[i] = .{
            .kind = if (i % 2 == 0) .pr else .issue,
            .number = @intCast(i + 1),
            .title = "Common prefix item",
            .body = "Line one\n\twith café and vbar_id\nfollowed by extra trailing text " ++
                "that exceeds the bounded snippet length for verification purposes.",
            .state = .open,
            .author = "dev",
        };
    }

    var out: [RESULTS_MAX]SearchHit = undefined;
    const hits = search_items(&items, "vbar_id", &out);
    try testing.expectEqual(RESULTS_MAX, hits.len);
    const snip = hits[0].snippet();
    try testing.expect(snip.len > 0 and snip.len <= SNIPPET_BYTES_MAX);
    try testing.expect(std.unicode.utf8ValidateSlice(snip));
    try testing.expect(std.mem.findScalar(u8, snip, '\n') == null);
    try testing.expect(std.mem.findScalar(u8, snip, '\t') == null);
    try testing.expect(std.mem.find(u8, snip, "vbar_id") != null);
}

test "issue_pr: ForgeCatalog merges row and detail fields without leaks" {
    const gpa = testing.allocator;
    var catalog: ForgeCatalog = .{};
    defer catalog.deinit(gpa);

    try catalog.upsert(gpa, .{
        .kind = .pr,
        .number = 8,
        .title = "Bump deps",
        .state = .open,
        .author = "alice",
        .updated_at = "2026-12-09T10:00:00Z",
    });
    // Detail arrives with body but no updated_at: both are preserved.
    try catalog.upsert(gpa, .{
        .kind = .pr,
        .number = 8,
        .title = "Bump deps",
        .body = "Includes vbar_id fix for scrollbar.",
        .state = .open,
        .author = "alice",
    });
    try catalog.upsert(gpa, .{
        .kind = .issue,
        .number = 15,
        .title = "Crash on scroll bar drag",
        .body = "Stack trace in timeline.",
        .state = .open,
        .author = "bob",
        .updated_at = "2026-12-09T11:00:00Z",
    });

    try testing.expectEqual(@as(usize, 2), catalog.count());
    const merged = catalog.find_by_number(8).?;
    try testing.expectEqualStrings("2026-12-09T10:00:00Z", merged.updated_at);
    try testing.expectEqualStrings("Includes vbar_id fix for scrollbar.", merged.body);

    var hits: [RESULTS_MAX]SearchHit = undefined;
    const body_hits = catalog.search("vbar_id", &hits);
    try testing.expectEqual(@as(usize, 1), body_hits.len);
    try testing.expectEqual(@as(u32, 8), catalog.get(body_hits[0].index).number);
}
