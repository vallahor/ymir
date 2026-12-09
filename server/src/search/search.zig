//! The project search index: one ranked search over what a model hunts for: lessons (chunked
//! by heading), plan entries and decisions, and subagent final reports.
//!
//! The rows live in project.db (`search_doc`, `search_unit`, and the FTS5 table `search_fts`).
//! The sources of truth stay where they are; each unit (a lesson file, an entry, a run) is
//! copied in when its stamp changes. FTS5 (unicode61, diacritics removed, prefix indexes) ranks
//! a query by BM25 with a title boost, then a rerank. FTS5 is required: every build links a
//! SQLite that has it, and an index without it does not open.

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const sqlite = @import("../store/sqlite.zig");
const store = @import("../store/store.zig");
const schema = @import("../store/schema.zig");

pub const Db = sqlite.Db;
pub const Error = store.OpenError || Allocator.Error || error{
    /// The linked SQLite has no FTS5; `NO_FTS5_TEXT` says it to the user.
    NoFts5,
};

pub const NO_FTS5_TEXT = "the search index needs SQLite with FTS5, and this SQLite has no FTS5";

/// The integer of a source is its value in the `source` column.
pub const Source = enum(u8) {
    lessons = 0,
    /// A source that is gone: an old index's rows of it never match.
    removed = 1,
    plans = 2,
    reports = 3,

    /// The source of a name a caller gives; null for an unknown name.
    pub fn parse(name_text: []const u8) ?Source {
        const found = std.meta.stringToEnum(Source, name_text) orelse return null;
        return switch (found) {
            .removed => null,
            .lessons, .plans, .reports => found,
        };
    }

    pub fn name(source: Source) []const u8 {
        return switch (source) {
            .removed => "",
            .lessons, .plans, .reports => @tagName(source),
        };
    }

    /// The source of a `source` column value; an unknown value is `removed`.
    fn of_column(value: i64) Source {
        return switch (value) {
            0 => .lessons,
            2 => .plans,
            3 => .reports,
            else => .removed,
        };
    }
};

pub const Sources = std.EnumSet(Source);
pub const ALL_SOURCES: Sources = .initMany(&.{ .lessons, .plans, .reports });

/// One chunk of a unit: where it is and what it says.
pub const Doc = struct {
    path: []const u8,
    line: u32,
    title: []const u8,
    body: []const u8,
};

pub const Hit = struct {
    source: Source,
    path: []const u8,
    line: u32,
    title: []const u8,
    snippet: []const u8,
    score: f64,
};

/// How a query ranks.
pub const Rank = struct {
    /// The bm25 weights of the columns title, body, terms (identifier parts) and path (a
    /// lesson's folder and file name words).
    title: f64,
    body: f64,
    terms: f64,
    path: f64,
    /// Rows that hold more distinct query words come first, bm25 second.
    coverage: bool,
    /// The boost when the words stand in query order, next to each other.
    phrase: f64,
    /// The boost of a unit in `prefer`.
    prior: f64,
    /// The boost of prefer's first units: first / (1 + position).
    first: f64,
    /// The candidates read before the rerank.
    pool: u32,
};

pub const TITLE_WEIGHT = 8;
pub const RANK_DEFAULT: Rank = .{
    .title = TITLE_WEIGHT,
    .body = 1,
    .terms = 1,
    .path = 8,
    .coverage = true,
    .phrase = 0,
    .prior = 1,
    .first = 0.5,
    .pool = 200,
};
/// A chunk's body and title are cut here.
pub const BODY_MAX = 16 << 10;
pub const TITLE_MAX = 200;
/// The words of one query that count.
pub const WORDS_MAX = 64;
/// The lines of one chunk of plain text.
pub const CHUNK_LINES = 40;
/// The default and the largest count of hits.
pub const LIMIT_DEFAULT = 8;
pub const LIMIT_MAX = 50;
/// The folder prefix a lesson's path words leave out.
const LESSONS_PREFIX = "docs/lessons/";

pub const Index = struct {
    db: Db,
};

/// The index of `db` (a project.db). Makes the FTS5 table on first use; a table of another
/// definition (an index from before a column) is made again, and rows that are not in it
/// (written by a writer without FTS5) are indexed now.
pub fn prepare(gpa: Allocator, db: Db) Error!Index {
    if (!try has_fts5(db)) return error.NoFts5;
    const index: Index = .{ .db = db };
    var refusal: store.Refusal = .{};
    store.ensure(db, schema.in_place.search_fts, &refusal) catch |err| switch (err) {
        error.ObjectMismatch => {
            try db.exec("DROP TABLE search_fts");
            try store.ensure(db, schema.in_place.search_fts, &refusal);
        },
        else => |rest| return rest,
    };
    if (try count(db, "SELECT count(*) FROM search_doc") != try count(
        db,
        "SELECT count(*) FROM search_fts",
    ))
        try refill(gpa, index);
    return index;
}

pub fn has_fts5(db: Db) sqlite.Error!bool {
    return try count(db, "SELECT sqlite_compileoption_used('ENABLE_FTS5')") == 1;
}

fn count(db: Db, sql: []const u8) sqlite.Error!i64 {
    var statement = try db.prepare(sql);
    defer statement.finalize();
    if (!try statement.step()) return 0;
    return statement.column_int(0);
}

/// Writes every row of search_doc into search_fts again, in one transaction.
fn refill(gpa: Allocator, index: Index) Error!void {
    const db = index.db;
    try db.begin_immediate();
    errdefer db.rollback();
    try db.exec("DELETE FROM search_fts");
    var read = try db.prepare("SELECT id, source, path, title, body FROM search_doc");
    defer read.finalize();
    var insert = try db.prepare(
        "INSERT INTO search_fts (rowid, title, body, terms, path) VALUES (?1, ?2, ?3, ?4, ?5)",
    );
    defer insert.finalize();
    while (try read.step()) {
        try fts_insert(
            gpa,
            insert,
            read.column_int(0),
            Source.of_column(read.column_int(1)),
            read.column_text(2),
            read.column_text(3),
            read.column_text(4),
        );
    }
    try db.commit();
}

fn fts_insert(
    gpa: Allocator,
    insert: sqlite.Statement,
    id: i64,
    source: Source,
    path: []const u8,
    title: []const u8,
    body: []const u8,
) Error!void {
    var terms: std.ArrayList(u8) = .empty;
    defer terms.deinit(gpa);
    try split_terms_into(gpa, &terms, title);
    try split_terms_into(gpa, &terms, body);
    var words: std.ArrayList(u8) = .empty;
    defer words.deinit(gpa);
    try path_words_into(gpa, &words, source, path);
    insert.reset();
    try insert.bind_int(1, id);
    try insert.bind_text(2, title);
    try insert.bind_text(3, body);
    try insert.bind_text(4, terms.items);
    try insert.bind_text(5, words.items);
    _ = try insert.step();
}

/// The stamp a unit was indexed with; null: never. The text is owned by `gpa`.
pub fn unit_stamp(gpa: Allocator, index: Index, source: Source, unit: []const u8) Error!?[]u8 {
    var statement = try index.db.prepare(
        "SELECT stamp FROM search_unit WHERE source = ?1 AND unit = ?2",
    );
    defer statement.finalize();
    try statement.bind_int(1, @backingInt(source));
    try statement.bind_text(2, unit);
    if (!try statement.step()) return null;
    return try gpa.dupe(u8, statement.column_text(0));
}

/// Unit name to stamp, every text in the arena.
pub const Units = std.StringHashMapUnmanaged([]const u8);

/// Every unit of a source with its stamp.
pub fn units(arena: Allocator, index: Index, source: Source) Error!Units {
    var out: Units = .empty;
    var statement = try index.db.prepare("SELECT unit, stamp FROM search_unit WHERE source = ?1");
    defer statement.finalize();
    try statement.bind_int(1, @backingInt(source));
    while (try statement.step()) {
        try out.put(
            arena,
            try arena.dupe(u8, statement.column_text(0)),
            try arena.dupe(u8, statement.column_text(1)),
        );
    }
    return out;
}

/// Replaces a unit's chunks and stamp in one transaction.
pub fn unit_put(
    gpa: Allocator,
    index: Index,
    source: Source,
    unit: []const u8,
    stamp: []const u8,
    docs: []const Doc,
) Error!void {
    assert(source != .removed);
    const db = index.db;
    // The lock of begin_immediate also keeps another thread's insert away from last_insert_rowid.
    try db.begin_immediate();
    errdefer db.rollback();
    try unit_clear(index, source, unit);
    var insert = try db.prepare(
        "INSERT INTO search_doc (source, unit, path, line, title, body) VALUES (?1, ?2, ?3, ?4, " ++
            "?5, ?6)",
    );
    defer insert.finalize();
    var fts = try db.prepare(
        "INSERT INTO search_fts (rowid, title, body, terms, path) VALUES (?1, ?2, ?3, ?4, ?5)",
    );
    defer fts.finalize();
    for (docs) |doc| {
        const title = utf8_prefix(doc.title, TITLE_MAX);
        const body = utf8_prefix(doc.body, BODY_MAX);
        insert.reset();
        try insert.bind_int(1, @backingInt(source));
        try insert.bind_text(2, unit);
        try insert.bind_text(3, doc.path);
        try insert.bind_int(4, doc.line);
        try insert.bind_text(5, title);
        try insert.bind_text(6, body);
        _ = try insert.step();
        try fts_insert(gpa, fts, db.last_insert_rowid(), source, doc.path, title, body);
    }
    var stamp_put = try db.prepare(
        "INSERT OR REPLACE INTO search_unit (source, unit, stamp) VALUES (?1, ?2, ?3)",
    );
    defer stamp_put.finalize();
    try stamp_put.bind_int(1, @backingInt(source));
    try stamp_put.bind_text(2, unit);
    try stamp_put.bind_text(3, stamp);
    _ = try stamp_put.step();
    try db.commit();
}

/// Removes a unit (its source is gone).
pub fn unit_drop(index: Index, source: Source, unit: []const u8) Error!void {
    const db = index.db;
    try db.begin_immediate();
    errdefer db.rollback();
    try unit_clear(index, source, unit);
    var statement = try db.prepare("DELETE FROM search_unit WHERE source = ?1 AND unit = ?2");
    defer statement.finalize();
    try statement.bind_int(1, @backingInt(source));
    try statement.bind_text(2, unit);
    _ = try statement.step();
    try db.commit();
}

fn unit_clear(index: Index, source: Source, unit: []const u8) Error!void {
    try run_unit(
        index.db,
        "DELETE FROM search_fts WHERE rowid IN (SELECT id FROM search_doc WHERE source = ?1 AND " ++
            "unit = ?2)",
        source,
        unit,
    );
    try run_unit(index.db, "DELETE FROM search_doc WHERE source = ?1 AND unit = ?2", source, unit);
}

fn run_unit(db: Db, sql: []const u8, source: Source, unit: []const u8) Error!void {
    var statement = try db.prepare(sql);
    defer statement.finalize();
    try statement.bind_int(1, @backingInt(source));
    try statement.bind_text(2, unit);
    _ = try statement.step();
}

// ---- words --------------------------------------------------------------------------------

fn word_byte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c >= 0x80;
}

/// The end of the next run of word bytes from `start` (where one starts).
fn word_end(text: []const u8, start: usize) usize {
    var end = start;
    while (end < text.len and word_byte(text[end])) end += 1;
    return end;
}

/// The end of the camelCase part of `word` that starts at `start`: a cut at lower to upper,
/// before the last capital of an ACRONYMWord, and at an ASCII letter and digit boundary.
fn camel_end(word: []const u8, start: usize) usize {
    assert(start < word.len);
    var k = start + 1;
    while (k < word.len) : (k += 1) {
        const a = word[k - 1];
        const c = word[k];
        if (std.ascii.isLower(a) and std.ascii.isUpper(c)) return k;
        if (std.ascii.isDigit(a) != std.ascii.isDigit(c) and a < 0x80 and c < 0x80) return k;
        if (k + 1 < word.len and std.ascii.isUpper(a) and std.ascii.isUpper(c) and
            std.ascii.isLower(word[k + 1])) return k;
    }
    return word.len;
}

fn append_lower(gpa: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    try out.ensureUnusedCapacity(gpa, text.len);
    for (text) |c| out.appendAssumeCapacity(std.ascii.toLower(c));
}

/// The identifier parts the tokenizer does not split, lowercased and spaced: camelCase and
/// letter and digit boundaries ("foldBrief" -> "fold brief"). A word of one part adds nothing:
/// unicode61 splits snake_case on '_' itself.
fn split_terms_into(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    text: []const u8,
) Allocator.Error!void {
    var i: usize = 0;
    while (i < text.len) {
        if (!word_byte(text[i])) {
            i += 1;
            continue;
        }
        const end = word_end(text, i);
        const word = text[i..end];
        i = end;
        if (camel_end(word, 0) == word.len) continue;
        var start: usize = 0;
        while (start < word.len) {
            const part_end = camel_end(word, start);
            if (out.items.len > 0) try out.append(gpa, ' ');
            try append_lower(gpa, out, word[start..part_end]);
            start = part_end;
        }
    }
}

/// `split_terms_into` as a new text owned by `gpa`.
pub fn split_terms(gpa: Allocator, text: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try split_terms_into(gpa, &out, text);
    return out.toOwnedSlice(gpa);
}

/// A lesson's folder and file name as words ("docs/lessons/testing/loadOnly-db_open.md" ->
/// "testing load only db open"); the paths of other sources are ids and labels, not words.
fn path_words_into(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    source: Source,
    path: []const u8,
) Allocator.Error!void {
    if (source != .lessons) return;
    var rest = path;
    if (std.mem.cutSuffix(u8, rest, ".md")) |cut| rest = cut;
    if (std.mem.cutPrefix(u8, rest, LESSONS_PREFIX)) |cut| rest = cut;
    var words: Words = .{};
    var i: usize = 0;
    while (i < rest.len) {
        if (!word_byte(rest[i])) {
            i += 1;
            continue;
        }
        const end = word_end(rest, i);
        const word = rest[i..end];
        i = end;
        var start: usize = 0;
        while (start < word.len) {
            const part_end = camel_end(word, start);
            if (words.add(word[start..part_end])) {
                if (out.items.len > 0) try out.append(gpa, ' ');
                try append_lower(gpa, out, word[start..part_end]);
            }
            start = part_end;
        }
    }
}

/// The distinct parts seen, compared without ASCII case; at most WORDS_MAX.
const Words = struct {
    items: [WORDS_MAX][]const u8 = undefined,
    len: u32 = 0,

    /// True when `part` is new and was kept.
    fn add(words: *Words, part: []const u8) bool {
        for (words.items[0..words.len]) |seen| {
            if (std.ascii.eqlIgnoreCase(seen, part)) return false;
        }
        if (words.len == WORDS_MAX) return false;
        words.items[words.len] = part;
        words.len += 1;
        return true;
    }
};

/// The query's words: split like the index (non-word bytes, '_', camelCase), lowercased,
/// each once, at most WORDS_MAX. In the arena.
pub fn query_words(arena: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var words: Words = .{};
    var i: usize = 0;
    while (i < text.len) {
        if (!word_byte(text[i])) {
            i += 1;
            continue;
        }
        const end = word_end(text, i);
        const word = text[i..end];
        var start: usize = 0;
        while (start < word.len) {
            const part_end = camel_end(word, start);
            _ = words.add(word[start..part_end]);
            start = part_end;
        }
        i = end;
    }
    const out = try arena.alloc([]const u8, words.len);
    for (out, words.items[0..words.len]) |*slot, word| slot.* = try std.ascii.allocLowerString(
        arena,
        word,
    );
    return out;
}

/// Every distinct word of `text`, split and lowercased like `query_words`, into `set`; at most
/// `limit` words in all. In the arena.
pub fn add_words(
    arena: Allocator,
    set: *std.StringHashMapUnmanaged(void),
    text: []const u8,
    limit: u32,
) Allocator.Error!void {
    var i: usize = 0;
    while (i < text.len and set.count() < limit) {
        if (!word_byte(text[i])) {
            i += 1;
            continue;
        }
        const end = word_end(text, i);
        const word = text[i..end];
        var start: usize = 0;
        while (start < word.len and set.count() < limit) {
            const part_end = camel_end(word, start);
            const lower = try std.ascii.allocLowerString(arena, word[start..part_end]);
            try set.put(arena, lower, {});
            start = part_end;
        }
        i = end;
    }
}

// ---- query --------------------------------------------------------------------------------

pub const Query = struct {
    text: []const u8,
    /// The sources to search; empty: all.
    in: Sources = .empty,
    limit: u32 = LIMIT_DEFAULT,
    /// Units to rank first, in order (rank.prior, rank.first).
    prefer: []const []const u8 = &.{},
    rank: Rank = RANK_DEFAULT,
};

/// The best hits for the query, best first; every text in the arena.
pub fn query(arena: Allocator, index: Index, q: Query) Error![]Hit {
    const sources = (if (q.in.count() == 0) ALL_SOURCES else q.in).intersectWith(ALL_SOURCES);
    const words = try query_words(arena, q.text);
    if (words.len == 0 or q.limit == 0) return &.{};
    var mask: i64 = 0;
    var it = sources.iterator();
    while (it.next()) |source| mask |= @as(i64, 1) << @as(u6, @intCast(@backingInt(source)));

    const r = q.rank;
    const prefers = q.prefer.len > 0 and (r.prior != 0 or r.first != 0);
    const reranks = r.coverage or r.phrase != 0 or prefers;
    const want = if (reranks) @max(q.limit, r.pool) else q.limit;
    var candidates: std.ArrayList(Candidate) = .empty;
    var seen: std.AutoHashMapUnmanaged(i64, void) = .empty;
    const prefer_json: []const u8 = if (prefers) try std.json.Stringify.valueAlloc(
        arena,
        q.prefer,
        .{},
    ) else "";
    // Every word first, then any; coverage reads any at once and puts rows with more words first.
    const joiners: []const []const u8 = if (r.coverage) &.{" OR "} else &.{ " ", " OR " };
    for (joiners) |joiner| {
        var expression: std.ArrayList(u8) = .empty;
        for (words, 0..) |word, i| {
            if (i > 0) try expression.appendSlice(arena, joiner);
            try expression.print(arena, "\"{s}\"*", .{word});
        }
        try fts_candidates(arena, index, &candidates, &seen, expression.items, mask, want, r, "");
        if (prefer_json.len > 0) try fts_candidates(
            arena,
            index,
            &candidates,
            &seen,
            expression.items,
            mask,
            want,
            r,
            prefer_json,
        );
        if (candidates.items.len > 0) break;
    }
    if (reranks) try rerank(arena, candidates.items, words, r, q.prefer);
    const n = @min(q.limit, candidates.items.len);
    const out = try arena.alloc(Hit, n);
    for (out, candidates.items[0..n]) |*hit, candidate| hit.* = candidate.hit;
    return out;
}

const Candidate = struct {
    hit: Hit,
    id: i64,
    unit: []const u8,
    /// The lowercased title, body and path words, for coverage and phrase.
    text: []const u8,
    covered: u32 = 0,
    score: f64,
};

/// Appends the rows that match `expression` and are not in `seen`, best bm25 first;
/// `prefer_json` limits them to those units.
fn fts_candidates(
    arena: Allocator,
    index: Index,
    candidates: *std.ArrayList(Candidate),
    seen: *std.AutoHashMapUnmanaged(i64, void),
    expression: []const u8,
    mask: i64,
    limit: u32,
    r: Rank,
    prefer_json: []const u8,
) Error!void {
    const only: []const u8 =
        if (prefer_json.len > 0) " AND d.unit IN (SELECT value FROM json_each(?3))" else "";
    const sql = try arena.print(
        \\SELECT d.source, d.path, d.line, d.title, snippet(search_fts, -1, '[', ']', '…', 16),
        \\ CAST(-bm25(search_fts, {d}, {d}, {d}, {d}) * 1000 AS INTEGER), d.id, d.unit, search_fts.body, search_fts.path
        \\ FROM search_fts JOIN search_doc d ON d.id = search_fts.rowid
        \\ WHERE search_fts MATCH ?1 AND ((?2 >> d.source) & 1) = 1{s} ORDER BY bm25(search_fts, {d}, {d}, {d}, {d}), d.id LIMIT ?4
    , .{ r.title, r.body, r.terms, r.path, only, r.title, r.body, r.terms, r.path });
    var statement = try index.db.prepare(sql);
    defer statement.finalize();
    try statement.bind_text(1, expression);
    try statement.bind_int(2, mask);
    if (prefer_json.len > 0) try statement.bind_text(3, prefer_json);
    try statement.bind_int(4, limit);
    while (try statement.step()) {
        const id = statement.column_int(6);
        const entry = try seen.getOrPut(arena, id);
        if (entry.found_existing) continue;
        const score = @as(f64, @floatFromInt(statement.column_int(5))) / 1000;
        const title = try arena.dupe(u8, statement.column_text(3));
        var text: std.ArrayList(u8) = .empty;
        try append_lower(arena, &text, title);
        try text.append(arena, '\n');
        try append_lower(arena, &text, statement.column_text(8));
        try text.append(arena, '\n');
        try append_lower(arena, &text, statement.column_text(9));
        try candidates.append(arena, .{
            .hit = .{
                .source = Source.of_column(statement.column_int(0)),
                .path = try arena.dupe(u8, statement.column_text(1)),
                .line = line_of(statement.column_int(2)),
                .title = title,
                .snippet = try one_line(arena, statement.column_text(4)),
                .score = score,
            },
            .id = id,
            .unit = try arena.dupe(u8, statement.column_text(7)),
            .text = text.items,
            .score = score,
        });
    }
}

fn line_of(value: i64) u32 {
    return std.math.cast(u32, value) orelse 0;
}

fn rerank(
    arena: Allocator,
    candidates: []Candidate,
    words: []const []const u8,
    r: Rank,
    prefer: []const []const u8,
) Allocator.Error!void {
    var top: f64 = 0;
    for (candidates) |candidate| top = @max(top, candidate.score);
    var position: std.StringHashMapUnmanaged(u32) = .empty;
    for (prefer, 0..) |unit, i| {
        const entry = try position.getOrPut(arena, unit);
        if (!entry.found_existing) entry.value_ptr.* = @intCast(i);
    }
    const phrase = try std.mem.join(arena, " ", words);
    for (candidates) |*candidate| {
        for (words) |word| {
            if (std.mem.find(u8, candidate.text, word) != null) candidate.covered += 1;
        }
        var score: f64 = if (top > 0) candidate.score / top else 0;
        if (r.phrase != 0 and words.len > 1 and std.mem.find(
            u8,
            try spaced(arena, candidate.text),
            phrase,
        ) != null) score += r.phrase;
        if (position.get(candidate.unit)) |i| score += r.prior + r.first / @as(
            f64,
            @floatFromInt(1 + i),
        );
        // The hit keeps its bm25 score; the rerank score only orders.
        candidate.score = score;
    }
    std.mem.sort(Candidate, candidates, r.coverage, better);
}

fn better(coverage: bool, a: Candidate, b: Candidate) bool {
    if (coverage and a.covered != b.covered) return a.covered > b.covered;
    if (a.score != b.score) return a.score > b.score;
    return a.id < b.id;
}

/// The words of `text` joined by one space, for the phrase test.
fn spaced(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (!word_byte(text[i])) {
            i += 1;
            continue;
        }
        const end = word_end(text, i);
        if (out.items.len > 0) try out.append(arena, ' ');
        try out.appendSlice(arena, text[i..end]);
        i = end;
    }
    return out.items;
}

const SPACE = " \t\r\n\x0b\x0c";

fn one_line(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const out = try arena.dupe(u8, std.mem.trim(u8, text, SPACE));
    std.mem.replaceScalar(u8, out, '\n', ' ');
    return out;
}

/// The longest prefix of `text` within `max` bytes that ends on a UTF-8 boundary.
fn utf8_prefix(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    while (end > 0 and (text[end] & 0xc0) == 0x80) end -= 1;
    return text[0..end];
}

// ---- chunks -------------------------------------------------------------------------------

/// Markdown by heading: each heading starts a chunk (title: its text, line: its line); the
/// text before the first heading is a chunk titled `fallback`. Headings inside ``` fences do
/// not count. In the arena.
pub fn chunk_markdown(
    arena: Allocator,
    text: []const u8,
    path: []const u8,
    fallback: []const u8,
) Allocator.Error![]Doc {
    var out: std.ArrayList(Doc) = .empty;
    var current: Doc = .{ .path = path, .line = 1, .title = fallback, .body = "" };
    var body: std.ArrayList(u8) = .empty;
    var fence = false;
    var n: u32 = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        // The empty rest after a last newline is no line.
        if (lines.index == null and raw.len == 0) break;
        n += 1;
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, SPACE), "```")) fence = !fence;
        if (!fence and heading(line) != null) {
            if (n > 1 or body.items.len > 0) try flush(arena, &out, current, &body);
            current = .{
                .path = path,
                .line = n,
                .title = std.mem.trim(u8, heading(line).?, SPACE),
                .body = "",
            };
            continue;
        }
        try body.appendSlice(arena, line);
        try body.append(arena, '\n');
    }
    try flush(arena, &out, current, &body);
    return out.items;
}

/// The text of a heading line ("# Title"), or null.
fn heading(line: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, "#")) return null;
    const rest = std.mem.trimStart(u8, line, "#");
    if (rest.len == 0 or rest[0] == ' ' or rest[0] == '\t') return rest;
    return null;
}

fn flush(
    arena: Allocator,
    out: *std.ArrayList(Doc),
    current: Doc,
    body: *std.ArrayList(u8),
) Allocator.Error!void {
    var doc = current;
    doc.body = try arena.dupe(u8, std.mem.trim(u8, body.items, SPACE));
    if (doc.body.len > 0 or doc.title.len > 0) try out.append(arena, doc);
    body.clearRetainingCapacity();
}

/// Plain text in windows of `lines` lines; line numbers are 1-based in the text. The bodies
/// are slices of `text`; the list is in the arena.
pub fn chunk_lines(
    arena: Allocator,
    text: []const u8,
    path: []const u8,
    title: []const u8,
    lines: u32,
) Allocator.Error![]Doc {
    assert(lines > 0);
    var out: std.ArrayList(Doc) = .empty;
    var start: usize = 0;
    var n: u32 = 0;
    var from: u32 = 1;
    for (0..text.len + 1) |i| {
        if (i < text.len and text[i] != '\n') continue;
        n += 1;
        if (n - from + 1 >= lines or i == text.len) {
            const chunk = std.mem.trim(u8, text[start..i], SPACE);
            if (chunk.len > 0) try out.append(
                arena,
                .{ .path = path, .line = from, .title = title, .body = chunk },
            );
            start = @min(i + 1, text.len);
            from = n + 1;
        }
    }
    return out.items;
}

const testing = std.testing;

fn test_db() !Db {
    var refusal: store.Refusal = .{};
    return store.open(.project, ":memory:", .read_write, &refusal);
}

fn has_hit(hits: []const Hit, path: []const u8, line: u32) bool {
    for (hits) |hit| {
        if (std.mem.eql(u8, hit.path, path) and (line == 0 or hit.line == line)) return true;
    }
    return false;
}

fn put_lesson(index: Index, path: []const u8, stem: []const u8, text: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try unit_put(
        testing.allocator,
        index,
        .lessons,
        path,
        "1",
        try chunk_markdown(arena.allocator(), text, path, stem),
    );
}

fn put_report(index: Index, unit: []const u8, body: []const u8) !void {
    const title = try testing.allocator.print("report {s}", .{unit});
    defer testing.allocator.free(title);
    try unit_put(
        testing.allocator,
        index,
        .reports,
        unit,
        "1",
        &.{.{ .path = unit, .line = 1, .title = title, .body = body }},
    );
}

fn search(arena: Allocator, index: Index, text: []const u8, in: []const Source) ![]Hit {
    return query(arena, index, .{ .text = text, .in = .initMany(in) });
}

test "search: the linked SQLite has FTS5, and the index opens with it" {
    var db = try test_db();
    defer db.close();
    try testing.expect(try has_fts5(db));
    _ = try prepare(testing.allocator, db);
    try testing.expectEqual(
        1,
        try count(db, "SELECT count(*) FROM sqlite_schema WHERE name = 'search_fts'"),
    );
}

test "search: a source parses by its name; the removed source and unknown names do not" {
    try testing.expectEqual(Source.lessons, Source.parse("lessons").?);
    try testing.expectEqual(Source.plans, Source.parse("plans").?);
    try testing.expectEqual(Source.reports, Source.parse("reports").?);
    try testing.expectEqual(null, Source.parse("removed"));
    try testing.expectEqual(null, Source.parse("folds"));
    try testing.expectEqualStrings("", Source.removed.name());
}

test "search: markdown chunks start at headings outside fences; the text before is the fallback chunk" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const text = "intro line\n\n# First\nbody one\n```\n# not a heading\n```\n## Second\nbody " ++
        "two\n#nospace\n";
    const docs = try chunk_markdown(arena.allocator(), text, "docs/lessons/a.md", "a");
    try testing.expectEqual(3, docs.len);
    try testing.expectEqualStrings("a", docs[0].title);
    try testing.expectEqual(1, docs[0].line);
    try testing.expectEqualStrings("First", docs[1].title);
    try testing.expectEqual(3, docs[1].line);
    // A heading inside a fence is body.
    try testing.expect(std.mem.find(u8, docs[1].body, "# not a heading") != null);
    try testing.expectEqualStrings("Second", docs[2].title);
    try testing.expectEqual(8, docs[2].line);
    // A '#' without a space is no heading.
    try testing.expect(std.mem.find(u8, docs[2].body, "#nospace") != null);
    // A heading on line 1 leaves no empty fallback chunk.
    const headed = try chunk_markdown(arena.allocator(), "# Only\ntext\n", "b.md", "b");
    try testing.expectEqual(1, headed.len);
    try testing.expectEqualStrings("Only", headed[0].title);
}

test "search: plain text chunks are windows of lines with 1-based first lines" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const docs = try chunk_lines(arena.allocator(), "a\nb\nc\nd\ne", "f1", "fold", 2);
    try testing.expectEqual(3, docs.len);
    try testing.expectEqual(3, docs[1].line);
    try testing.expectEqualStrings("c\nd", docs[1].body);
    try testing.expectEqual(5, docs[2].line);
    // Blank windows make no chunk.
    try testing.expectEqual(0, (try chunk_lines(arena.allocator(), "\n\n  \n", "f2", "t", 2)).len);
}

test "search: identifier terms split camelCase, acronyms and digits; one-part words add nothing" {
    const terms = try split_terms(testing.allocator, "foldBrief HTTPServer x2y plain");
    defer testing.allocator.free(terms);
    try testing.expectEqualStrings("fold brief http server x 2 y", terms);
}

test "search: query words split like the index, lowercased, each once" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const words = try query_words(arena.allocator(), "fold_brief FoldBrief");
    try testing.expectEqual(2, words.len);
    try testing.expectEqualStrings("fold", words[0]);
    try testing.expectEqualStrings("brief", words[1]);
}

test "search: a lesson's path words are its folder and file name words" {
    var words: std.ArrayList(u8) = .empty;
    defer words.deinit(testing.allocator);
    try path_words_into(
        testing.allocator,
        &words,
        .lessons,
        "docs/lessons/testing/loadOnly-db_open.md",
    );
    try testing.expectEqualStrings("testing load only db open", words.items);
    words.clearRetainingCapacity();
    try path_words_into(testing.allocator, &words, .reports, "run yw_1");
    try testing.expectEqualStrings("", words.items);
}

test "search: lessons are found by words, identifiers, titles, diacritics and prefixes" {
    var db = try test_db();
    defer db.close();
    const index = try prepare(testing.allocator, db);
    try put_lesson(
        index,
        "docs/lessons/folds.md",
        "folds",
        "# Fold brief\nA subagent keeps its task across a fold.\n\n" ++
            "# Other\nNothing about it here.\n",
    );
    try put_lesson(
        index,
        "docs/lessons/sub/ranking.md",
        "ranking",
        "# Ranking\nThe body mentions the scheduler once.\n\n# Scheduler\nTitle hit here.\n",
    );
    try put_lesson(
        index,
        "docs/lessons/pt.md",
        "pt",
        "# Configuração\nA função de busca ignora acentuação.\n",
    );
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect(
        has_hit(try search(a, index, "fold brief", &.{}), "docs/lessons/folds.md", 1),
    );
    try testing.expect(
        has_hit(try search(a, index, "foldBrief", &.{}), "docs/lessons/folds.md", 1),
    );
    // A title hit ranks before a body hit.
    const hits = try search(a, index, "scheduler", &.{});
    try testing.expect(hits.len >= 2);
    try testing.expectEqualStrings("Scheduler", hits[0].title);
    try testing.expectEqual(4, hits[0].line);
    try testing.expectEqual(Source.lessons, hits[0].source);
    try testing.expect(
        has_hit(try search(a, index, "configuracao", &.{}), "docs/lessons/pt.md", 1),
    );
    try testing.expect(
        has_hit(try search(a, index, "acentuacao funcao", &.{}), "docs/lessons/pt.md", 1),
    );
    try testing.expect(
        has_hit(try search(a, index, "sched", &.{}), "docs/lessons/sub/ranking.md", 0),
    );
    // The path words match: "ranking" is also the file name.
    try testing.expect(
        has_hit(try search(a, index, "sub", &.{}), "docs/lessons/sub/ranking.md", 0),
    );
    // Only the asked sources.
    try testing.expectEqual(0, (try search(a, index, "fold", &.{.reports})).len);
    // No word, no limit: no hit.
    try testing.expectEqual(0, (try search(a, index, "  ,; ", &.{})).len);
    try testing.expectEqual(0, (try query(a, index, .{ .text = "fold", .limit = 0 })).len);
    // The snippet is one line with the words marked.
    const snippet = (try search(a, index, "subagent", &.{}))[0].snippet;
    try testing.expect(std.mem.find(u8, snippet, "[subagent]") != null);
    try testing.expect(std.mem.findScalar(u8, snippet, '\n') == null);
}

test "search: a unit put again replaces its chunks; a dropped unit leaves the index" {
    var db = try test_db();
    defer db.close();
    const index = try prepare(testing.allocator, db);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try put_lesson(
        index,
        "docs/lessons/folds.md",
        "folds",
        "# Fold brief\nA subagent keeps its task.\n",
    );
    try put_lesson(index, "docs/lessons/pt.md", "pt", "# Configuração\nacentuação\n");
    try put_lesson(
        index,
        "docs/lessons/folds.md",
        "folds",
        "# Fold summary\nA quokka now lives here.\n",
    );
    try testing.expect(has_hit(try search(a, index, "quokka", &.{}), "docs/lessons/folds.md", 1));
    try testing.expectEqual(0, (try search(a, index, "subagent keeps", &.{})).len);
    try unit_drop(index, .lessons, "docs/lessons/pt.md");
    try testing.expectEqual(0, (try search(a, index, "acentuação", &.{})).len);
    const have = try units(a, index, .lessons);
    try testing.expectEqual(1, have.count());
    try testing.expectEqualStrings("1", have.get("docs/lessons/folds.md").?);
    const stamp = (try unit_stamp(testing.allocator, index, .lessons, "docs/lessons/folds.md")).?;
    defer testing.allocator.free(stamp);
    try testing.expectEqualStrings("1", stamp);
    try testing.expectEqual(
        null,
        try unit_stamp(testing.allocator, index, .lessons, "docs/lessons/pt.md"),
    );
    try testing.expectEqual(
        try count(db, "SELECT count(*) FROM search_doc"),
        try count(db, "SELECT count(*) FROM search_fts"),
    );
}

test "search: rows with more query words rank first; preferred units come first, in order" {
    var db = try test_db();
    defer db.close();
    const index = try prepare(testing.allocator, db);
    try put_report(index, "v1", "worktree worktree worktree worktree cleanup");
    try put_report(index, "v2", "a worktree and a branch, plus long filler text here");
    try put_report(index, "v3", "worktree branch");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const hits = try search(a, index, "worktree branch", &.{.reports});
    try testing.expectEqual(3, hits.len);
    try testing.expectEqualStrings("v1", hits[2].path);
    const preferred = try query(
        a,
        index,
        .{ .text = "worktree", .in = .initMany(&.{.reports}), .prefer = &.{ "v1", "v2" } },
    );
    try testing.expectEqual(3, preferred.len);
    try testing.expectEqualStrings("v1", preferred[0].path);
    try testing.expectEqualStrings("v2", preferred[1].path);
    try testing.expectEqualStrings("v3", preferred[2].path);
    // The limit cuts the ranked list.
    try testing.expectEqual(1, (try query(a, index, .{ .text = "worktree", .limit = 1 })).len);
}

test "search: rows missing from the FTS table are indexed when the index opens" {
    var db = try test_db();
    defer db.close();
    try db.exec(
        "INSERT INTO search_doc (source, unit, path, line, title, body) VALUES (3, 'r1', 'run " ++
            "r1', 1, 'report r1', 'the migrationDone flag')",
    );
    const index = try prepare(testing.allocator, db);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expect(
        has_hit(try search(arena.allocator(), index, "migration done", &.{.reports}), "run r1", 1),
    );
}

test "search: an FTS table of another definition is made again" {
    var db = try test_db();
    defer db.close();
    try db.exec("CREATE VIRTUAL TABLE search_fts USING fts5(title, body, terms)");
    try db.exec(
        "INSERT INTO search_doc (source, unit, path, line, title, body) VALUES (3, 'r1', 'run " ++
            "r1', 1, 'report r1', 'quokka')",
    );
    const index = try prepare(testing.allocator, db);
    var statement = try db.prepare("SELECT sql FROM sqlite_schema WHERE name = 'search_fts'");
    defer statement.finalize();
    try testing.expect(try statement.step());
    try testing.expectEqualStrings(schema.in_place.search_fts.sql, statement.column_text(0));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expect(has_hit(try search(arena.allocator(), index, "quokka", &.{}), "run r1", 1));
}

test "search: a chunk's body and title are cut on a UTF-8 boundary" {
    var db = try test_db();
    defer db.close();
    const index = try prepare(testing.allocator, db);
    const body = try testing.allocator.alloc(u8, BODY_MAX + 1);
    defer testing.allocator.free(body);
    @memset(body, 'a');
    // "é" (2 bytes) across the cut.
    body[BODY_MAX - 1] = 0xc3;
    body[BODY_MAX] = 0xa9;
    try unit_put(
        testing.allocator,
        index,
        .reports,
        "r1",
        "1",
        &.{.{ .path = "run r1", .line = 1, .title = "t", .body = body }},
    );
    try testing.expectEqual(
        BODY_MAX - 1,
        try count(db, "SELECT length(CAST(body AS BLOB)) FROM search_doc"),
    );
}

test "search: a removed source's rows never match" {
    var db = try test_db();
    defer db.close();
    try db.exec(
        "INSERT INTO search_doc (source, unit, path, line, title, body) VALUES (1, 'f1', 'fold " ++
            "f1', 1, 'fold', 'quokka')",
    );
    const index = try prepare(testing.allocator, db);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(0, (try search(arena.allocator(), index, "quokka", &.{})).len);
}
