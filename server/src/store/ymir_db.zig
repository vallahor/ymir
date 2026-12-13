//! `<state>/ymir.db`: ymir's own global data. `kv` holds values by key (prefix pins, context
//! folds, the client's state), `queue` and `queue_image` each session's queued prompts and the
//! composer's images, `ask_log` the questions the agent asked and their answers, and
//! `model_price` the prices that spend reads (spend/prices.zig owns its rows), and
//! `usage_ledger` the global usage ledger (spend/usage_ledger.zig owns its rows).
//!
//! One global file, not one per project: an answer search spans every project and puts the
//! current working folder first, and prices belong to a provider and a model, not a project.
//! A write of several rows is one transaction. `prune` keeps the file small.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const store = @import("store.zig");
const sqlite = @import("sqlite.zig");
const paths = @import("../platform/paths.zig");
const pike = @import("../regex/pike.zig");

const Db = store.Db;

/// The file name under the global state root.
pub const FILE_NAME = "ymir.db";
/// The most rows one answer search reads before its word filter.
pub const ASK_SCAN_MAX: u32 = 2000;
/// The most answers one search returns.
pub const ASK_RESULTS_MAX: u32 = 200;
/// The most queued prompts of one session.
pub const QUEUE_ROWS_MAX: u32 = 1024;
/// The most images of one queued prompt or of the composer.
pub const ROW_IMAGES_MAX: u32 = 64;
/// The most sessions with a queue that one read lists.
pub const QUEUE_SESSIONS_MAX: u32 = 100_000;
/// The queue position of the composer's text and images.
pub const COMPOSER_POS: i64 = -1;
/// `prune` drops a queue untouched for longer than this.
pub const PRUNE_AGE_MS: i64 = 30 * 24 * 3600 * 1000;
/// `prune` compacts the file when it is larger than this.
pub const PRUNE_BYTES: i64 = 200 << 20;

/// Opens (and on first use makes) `ymir.db` under the state root of `layout`.
pub fn open(
    io: std.Io,
    gpa: Allocator,
    os: paths.Os,
    layout: *const paths.StateLayout,
    refusal: *store.Refusal,
) (store.OpenError || paths.Error || error{CannotMakeFolder})!Db {
    std.Io.Dir.cwd().createDirPath(io, layout.root) catch return error.CannotMakeFolder;
    const path = try layout.file(gpa, os, FILE_NAME);
    defer gpa.free(path);
    const path_z = try gpa.dupeSentinel(u8, path, 0);
    defer gpa.free(path_z);
    return store.open(.ymir, path_z, .read_write, refusal);
}

pub fn kv_put(db: Db, key: []const u8, value: []const u8, now_ms: i64) sqlite.Error!void {
    assert(key.len > 0);
    var statement = try db.prepare("INSERT INTO kv (key, value, at) VALUES (?, ?, ?) " ++
        "ON CONFLICT(key) DO UPDATE SET value = excluded.value, at = excluded.at");
    defer statement.finalize();
    try statement.bind_text(1, key);
    try statement.bind_blob(2, value);
    try statement.bind_int(3, now_ms);
    _ = try statement.step();
}

/// The value of `key` in `gpa`, or null.
pub fn kv_get(db: Db, gpa: Allocator, key: []const u8) (sqlite.Error || Allocator.Error)!?[]u8 {
    var statement = try db.prepare("SELECT value FROM kv WHERE key = ?");
    defer statement.finalize();
    try statement.bind_text(1, key);
    if (!try statement.step()) return null;
    return try gpa.dupe(u8, statement.column_blob(0));
}

/// An image of a queued prompt: `[Image #k]` in the text is `images[k - 1]`.
pub const Image = struct {
    name: []const u8,
    data: []const u8,
};

/// A queued prompt, or the composer's text and images.
pub const Row = struct {
    text: []const u8,
    images: []const Image = &.{},
};

pub const Queue = struct {
    rows: []Row,
    /// Empty text and no images when the session has no composer row.
    composer: Row,
};

pub const QueueError = sqlite.Error || error{QueueTooLong};

/// Replaces the queue of `session` with `rows`, and the composer's row when it has images.
/// No rows and no composer images remove the session's queue. One transaction.
pub fn queue_put(
    db: Db,
    session: []const u8,
    rows: []const Row,
    composer: Row,
    now_ms: i64,
) QueueError!void {
    assert(session.len > 0);
    if (rows.len > QUEUE_ROWS_MAX) return error.QueueTooLong;
    if (composer.images.len > ROW_IMAGES_MAX) return error.QueueTooLong;
    for (rows) |row| {
        if (row.images.len > ROW_IMAGES_MAX) return error.QueueTooLong;
    }
    try db.begin_immediate();
    errdefer db.rollback();
    for ([_][]const u8{
        "DELETE FROM queue WHERE session = ?",
        "DELETE FROM queue_image WHERE session = ?",
    }) |sql| {
        var delete = try db.prepare(sql);
        defer delete.finalize();
        try delete.bind_text(1, session);
        _ = try delete.step();
    }
    var insert_row = try db.prepare(
        "INSERT INTO queue (session, pos, text, at) VALUES (?, ?, ?, ?)",
    );
    defer insert_row.finalize();
    var insert_image = try db.prepare(
        "INSERT INTO queue_image (session, pos, k, name, data) VALUES (?, ?, ?, ?, ?)",
    );
    defer insert_image.finalize();
    for (rows, 0..) |row, pos| {
        try queue_row_put(insert_row, insert_image, session, @intCast(pos), row, now_ms);
    }
    if (composer.images.len > 0) {
        try queue_row_put(insert_row, insert_image, session, COMPOSER_POS, composer, now_ms);
    }
    try db.commit();
}

fn queue_row_put(
    insert_row: sqlite.Statement,
    insert_image: sqlite.Statement,
    session: []const u8,
    pos: i64,
    row: Row,
    now_ms: i64,
) sqlite.Error!void {
    insert_row.reset();
    try insert_row.bind_text(1, session);
    try insert_row.bind_int(2, pos);
    try insert_row.bind_text(3, row.text);
    try insert_row.bind_int(4, now_ms);
    _ = try insert_row.step();
    for (row.images, 0..) |image, k| {
        insert_image.reset();
        try insert_image.bind_text(1, session);
        try insert_image.bind_int(2, pos);
        try insert_image.bind_int(3, @intCast(k));
        try insert_image.bind_text(4, image.name);
        try insert_image.bind_blob(5, image.data);
        _ = try insert_image.step();
    }
}

/// The queue of `session` in `arena`: its rows in order and the composer's row.
pub fn queue_get(
    db: Db,
    arena: Allocator,
    session: []const u8,
) (sqlite.Error || Allocator.Error)!Queue {
    var rows = try db.prepare("SELECT pos, text FROM queue WHERE session = ? ORDER BY pos LIMIT " ++
        std.fmt.comptimePrint("{d}", .{QUEUE_ROWS_MAX + 1}));
    defer rows.finalize();
    try rows.bind_text(1, session);
    var images = try db.prepare("SELECT name, data FROM queue_image " ++
        "WHERE session = ? AND pos = ? ORDER BY k LIMIT " ++
        std.fmt.comptimePrint("{d}", .{ROW_IMAGES_MAX}));
    defer images.finalize();
    var out: std.ArrayList(Row) = .empty;
    var composer: Row = .{ .text = "" };
    while (try rows.step()) {
        const pos = rows.column_int(0);
        var row_images: std.ArrayList(Image) = .empty;
        images.reset();
        try images.bind_text(1, session);
        try images.bind_int(2, pos);
        while (try images.step()) {
            try row_images.append(arena, .{
                .name = try arena.dupe(u8, images.column_text(0)),
                .data = try arena.dupe(u8, images.column_blob(1)),
            });
        }
        const row: Row = .{
            .text = try arena.dupe(u8, rows.column_text(1)),
            .images = row_images.items,
        };
        if (pos == COMPOSER_POS) {
            composer = row;
        } else {
            try out.append(arena, row);
        }
    }
    return .{ .rows = out.items, .composer = composer };
}

/// The sessions that have a queue, in `arena`.
pub fn queue_sessions(
    db: Db,
    arena: Allocator,
) (sqlite.Error || Allocator.Error)![]const []const u8 {
    var statement = try db.prepare("SELECT DISTINCT session FROM queue ORDER BY session LIMIT " ++
        std.fmt.comptimePrint("{d}", .{QUEUE_SESSIONS_MAX}));
    defer statement.finalize();
    var out: std.ArrayList([]const u8) = .empty;
    while (try statement.step()) {
        try out.append(arena, try arena.dupe(u8, statement.column_text(0)));
    }
    return out.items;
}

/// Says whether the session of a queue is gone (its file was removed).
pub const GoneCheck = struct {
    context: ?*anyopaque = null,
    gone_fn: *const fn (context: ?*anyopaque, session: []const u8) bool,
};

/// Drops the queues of sessions that are gone or untouched for `PRUNE_AGE_MS`, then compacts
/// the file when it is larger than `PRUNE_BYTES`. Returns how many queues it dropped.
pub fn prune(
    db: Db,
    arena: Allocator,
    now_ms: i64,
    gone: GoneCheck,
) (QueueError || Allocator.Error)!u32 {
    const sessions = try queue_sessions(db, arena);
    var last = try db.prepare("SELECT max(at) FROM queue WHERE session = ?");
    defer last.finalize();
    var dropped: u32 = 0;
    for (sessions) |session| {
        last.reset();
        try last.bind_text(1, session);
        _ = try last.step();
        const old = now_ms - last.column_int(0) > PRUNE_AGE_MS;
        last.reset();
        if (old or gone.gone_fn(gone.context, session)) {
            try queue_put(db, session, &.{}, .{ .text = "" }, now_ms);
            dropped += 1;
        }
    }
    const over_budget = try file_bytes(db) > PRUNE_BYTES;
    _ = try store.reclaim_open_db(db, .{
        .force_vacuum = over_budget,
        .vacuum_freelist_bytes_min = PRUNE_BYTES,
    });
    return dropped;
}
/// The size of the file: its pages in use and free.
fn file_bytes(db: Db) sqlite.Error!i64 {
    var total: i64 = 1;
    for ([_][]const u8{ "PRAGMA page_count", "PRAGMA page_size" }) |sql| {
        var statement = try db.prepare(sql);
        defer statement.finalize();
        _ = try statement.step();
        total *= statement.column_int(0);
    }
    return total;
}

pub const AskEntry = struct {
    at: i64,
    cwd: []const u8,
    key: []const u8,
    question: []const u8,
    answer: []const u8,
};

pub fn ask_log_put(db: Db, entry: AskEntry, session: []const u8) sqlite.Error!void {
    var statement = try db.prepare(
        "INSERT INTO ask_log (at, cwd, session, key, question, answer) VALUES (?, ?, ?, ?, ?, ?)",
    );
    defer statement.finalize();
    try statement.bind_int(1, entry.at);
    try statement.bind_text(2, entry.cwd);
    try statement.bind_text(3, session);
    try statement.bind_text(4, entry.key);
    try statement.bind_text(5, entry.question);
    try statement.bind_text(6, entry.answer);
    _ = try statement.step();
}

/// The newest answers of every project, those of `cwd` first. `query`: words that must all be
/// in the question, the answer or the key, any case ("" matches all). The result is in `arena`.
pub fn ask_log_find(
    db: Db,
    arena: Allocator,
    cwd: []const u8,
    query: []const u8,
    limit: u32,
) (sqlite.Error || Allocator.Error)![]AskEntry {
    const results_max = @min(limit, ASK_RESULTS_MAX);
    var statement = try db.prepare("SELECT at, cwd, key, question, answer FROM ask_log " ++
        "ORDER BY (cwd = ?) DESC, at DESC LIMIT " ++ std.fmt.comptimePrint("{d}", .{ASK_SCAN_MAX}));
    defer statement.finalize();
    try statement.bind_text(1, cwd);
    const words = try std.ascii.allocLowerString(arena, query);
    var out: std.ArrayList(AskEntry) = .empty;
    while (out.items.len < results_max and try statement.step()) {
        const question = statement.column_text(3);
        const answer = statement.column_text(4);
        const key = statement.column_text(2);
        if (!all_words_in(words, &.{ question, answer, key })) continue;
        try out.append(arena, .{
            .at = statement.column_int(0),
            .cwd = try arena.dupe(u8, statement.column_text(1)),
            .key = try arena.dupe(u8, key),
            .question = try arena.dupe(u8, question),
            .answer = try arena.dupe(u8, answer),
        });
    }
    return out.items;
}

/// The newest answer of `key` in `cwd` at `since_ms` or later, in `arena`; null: none.
pub fn ask_log_latest(
    db: Db,
    arena: Allocator,
    cwd: []const u8,
    key: []const u8,
    since_ms: i64,
) (sqlite.Error || Allocator.Error)!?[]const u8 {
    assert(key.len > 0);
    var statement = try db.prepare(
        "SELECT answer FROM ask_log WHERE cwd = ? AND key = ? AND at >= ? ORDER BY at DESC LIMIT 1",
    );
    defer statement.finalize();
    try statement.bind_text(1, cwd);
    try statement.bind_text(2, key);
    try statement.bind_int(3, since_ms);
    if (!try statement.step()) return null;
    return try arena.dupe(u8, statement.column_text(0));
}

/// True when each space-separated word of `words` (lower case) is in one of `fields`.
fn all_words_in(words: []const u8, fields: []const []const u8) bool {
    var iterator = std.mem.tokenizeAny(u8, words, " \t\r\n");
    while (iterator.next()) |word| {
        var found = false;
        for (fields) |field| {
            if (std.ascii.findIgnoreCase(field, word) != null) {
                found = true;
                break;
            }
        }
        if (!found) return false;
    }
    return true;
}

/// A remember marker: the row right after an answer the user asked to keep, with this key prefix.
const MEMORY_MARKER = "remember:";
/// An answer the user left to the agent: never a pin.
const MEMORY_DELEGATED = "(left to you:";
/// The most bytes of a memory search query.
pub const MEMORY_QUERY_BYTES_MAX: u32 = 256;
/// The most results of one memory search.
pub const MEMORY_RESULTS_MAX: u32 = 20;
/// The bytes of a question or answer preview in a search result.
pub const MEMORY_PREVIEW_BYTES: u32 = 512;
/// The bytes of a session or key in a result.
pub const MEMORY_LABEL_BYTES: u32 = 128;
/// The most bytes of one exact page: a JSON escape can grow each byte six times.
pub const MEMORY_PAGE_BYTES: u32 = 1200;
/// The most bytes of a memory id: "m1:<rowid>:<sha256 hex>".
pub const MEMORY_ID_BYTES_MAX: u32 = 100;

// The original records of `cwd`, without remember markers. A marker pairs only with the row
// just before it. The cwd must be equal: worktrees are not merged into one project.
const MEMORY_META = "WITH records AS (\n" ++
    " SELECT a.rowid AS id, a.at, a.key, " ++
    "EXISTS(SELECT 1 FROM ask_log p WHERE p.rowid=a.rowid-1\n" ++
    " AND p.cwd=a.cwd AND p.session=a.session AND p.key<>'' AND a.key='remember:'||p.key\n" ++
    " AND p.question=a.question AND p.answer=a.answer " ++
    "AND a.at>=p.at AND a.at-p.at<1000) AS marker\n" ++
    " FROM ask_log a WHERE a.cwd=?\n" ++
    "), originals AS (SELECT * FROM records WHERE NOT marker AND substr(key,1,9)<>'remember:') ";
// Columns: rowid, at, session, key, question, answer, pinned, superseded.
const MEMORY_ROWS = MEMORY_META ++
    "SELECT a.rowid,a.at,a.session,a.key,a.question,a.answer,\n" ++
    " EXISTS(SELECT 1 FROM records m WHERE m.id=a.rowid+1 AND m.marker),\n" ++
    " EXISTS(SELECT 1 FROM originals n WHERE a.key<>'' AND n.key=a.key\n" ++
    " AND (n.at>a.at OR (n.at=a.at AND n.id>a.rowid))) AS superseded\n" ++
    "FROM ask_log a JOIN originals o ON o.id=a.rowid ";

comptime {
    assert(MEMORY_MARKER.len == 9);
}

/// An original answer. The texts are bounded previews in a search; an exact page has none.
pub const MemoryEntry = struct {
    id: []const u8,
    at: i64,
    session: []const u8,
    key: []const u8,
    question: []const u8,
    answer: []const u8,
    pin: bool,
    superseded: bool,
    question_bytes: u32,
    answer_bytes: u32,
};

pub const MemoryFound = struct {
    entries: []MemoryEntry,
    /// The candidates read.
    scanned: u32,
};

pub const MemoryPage = struct {
    entry: MemoryEntry,
    /// The bytes of question + "\n" + answer from the offset, at most `MEMORY_PAGE_BYTES`.
    page: []const u8,
    /// The offset of the next page; `total` after the last page.
    next: u32,
    total: u32,
};

/// The newest originals of `cwd` whose question, answer or key holds every word of `query`
/// (Unicode lower case; "" matches all): the latest answer of a key only, at most
/// `MEMORY_RESULTS_MAX`, previews bounded. The result is in `arena`.
pub fn memory_find(
    db: Db,
    arena: Allocator,
    cwd: []const u8,
    query: []const u8,
    limit: u32,
) (sqlite.Error || Allocator.Error || error{QueryTooLong})!MemoryFound {
    if (query.len > MEMORY_QUERY_BYTES_MAX) return error.QueryTooLong;
    const results_max = std.math.clamp(limit, 1, MEMORY_RESULTS_MAX);
    // The order reads metadata only: no answer of every candidate is held at once.
    var ids = try db.prepare(MEMORY_META ++
        "SELECT a.id FROM originals a WHERE NOT EXISTS\n" ++
        " (SELECT 1 FROM originals n WHERE a.key<>'' AND n.key=a.key\n" ++
        " AND (n.at>a.at OR (n.at=a.at AND n.id>a.id))) ORDER BY a.at DESC,a.id DESC LIMIT " ++
        std.fmt.comptimePrint("{d}", .{ASK_SCAN_MAX}));
    defer ids.finalize();
    try ids.bind_text(1, cwd);
    var rows = try db.prepare(MEMORY_ROWS ++ "WHERE a.rowid=?");
    defer rows.finalize();
    var out: std.ArrayList(MemoryEntry) = try .initCapacity(arena, results_max);
    var scanned: u32 = 0;
    while (try ids.step()) {
        scanned += 1;
        rows.reset();
        try rows.bind_text(1, cwd);
        try rows.bind_int(2, ids.column_int(0));
        if (!try rows.step()) continue;
        if (!memory_match(&.{
            rows.column_blob(4),
            rows.column_blob(5),
            rows.column_blob(3),
        }, query)) continue;
        var id_buffer: [MEMORY_ID_BYTES_MAX]u8 = undefined;
        const id = memory_locator(rows, &id_buffer);
        out.appendAssumeCapacity(try memory_entry(arena, rows, id, MEMORY_PREVIEW_BYTES));
        if (out.items.len >= results_max) break;
    }
    assert(scanned <= ASK_SCAN_MAX);
    return .{ .entries = out.items, .scanned = scanned };
}

/// The exact page at `offset` of the original `id` of `cwd`: question + "\n" + answer. A
/// superseded original stays readable here. Null: no such original in `cwd`, its bytes changed
/// (a deleted row whose rowid came back), or `offset` is past the end or inside a codepoint.
pub fn memory_original(
    db: Db,
    arena: Allocator,
    cwd: []const u8,
    id: []const u8,
    offset: u32,
) (sqlite.Error || Allocator.Error)!?MemoryPage {
    if (id.len > MEMORY_ID_BYTES_MAX) return null;
    var fields = std.mem.splitScalar(u8, id, ':');
    const version = fields.next().?;
    const rowid_text = fields.next() orelse return null;
    _ = fields.next() orelse return null;
    if (fields.next() != null) return null;
    if (!std.mem.eql(u8, version, "m1")) return null;
    const rowid = std.fmt.parseInt(i64, rowid_text, 10) catch return null;
    if (rowid <= 0) return null;
    var rows = try db.prepare(MEMORY_ROWS ++ "WHERE a.rowid=?");
    defer rows.finalize();
    try rows.bind_text(1, cwd);
    try rows.bind_int(2, rowid);
    if (!try rows.step()) return null;
    var id_buffer: [MEMORY_ID_BYTES_MAX]u8 = undefined;
    if (!std.mem.eql(u8, memory_locator(rows, &id_buffer), id)) return null;
    const question = rows.column_blob(4);
    const answer = rows.column_blob(5);
    const total = question.len + 1 + answer.len;
    if (offset > total) return null;
    var page: std.ArrayList(u8) = try .initCapacity(arena, MEMORY_PAGE_BYTES);
    var left: usize = MEMORY_PAGE_BYTES;
    var pos: usize = 0;
    for ([_][]const u8{ question, "\n", answer }) |part| {
        if (offset < pos + part.len) {
            const start = offset -| pos;
            if (start < part.len and utf8_continuation(part[start])) return null;
            const take = memory_prefix(part[start..], left);
            page.appendSliceAssumeCapacity(take);
            left -= take.len;
            if (take.len < part.len - start) break;
        }
        pos += part.len;
    }
    assert(page.items.len <= MEMORY_PAGE_BYTES);
    return .{
        .entry = try memory_entry(arena, rows, try arena.dupe(u8, id), 0),
        .page = page.items,
        .next = offset + @as(u32, @intCast(page.items.len)),
        .total = @intCast(total),
    };
}

/// The pinned answer of `key` in `cwd`, in `arena`, when it is the newest original of the key,
/// at most `age_ms` old and not left to the agent; else null. A newer correction without a
/// pin ends the pin.
pub fn memory_remember(
    db: Db,
    arena: Allocator,
    cwd: []const u8,
    key: []const u8,
    now_ms: i64,
    age_ms: i64,
) (sqlite.Error || Allocator.Error)!?[]const u8 {
    if (key.len == 0) return null;
    var rows = try db.prepare(MEMORY_ROWS ++ "WHERE a.key=? AND NOT superseded LIMIT 1");
    defer rows.finalize();
    try rows.bind_text(1, cwd);
    try rows.bind_text(2, key);
    if (!try rows.step()) return null;
    if (rows.column_int(6) == 0) return null;
    const at = rows.column_int(1);
    const answer = rows.column_blob(5);
    if (at > now_ms) return null;
    if (now_ms - at >= age_ms) return null;
    if (std.mem.startsWith(u8, answer, MEMORY_DELEGATED)) return null;
    return try arena.dupe(u8, answer);
}

/// An entry of the current row of a `MEMORY_ROWS` statement, its texts bounded in `arena`.
fn memory_entry(
    arena: Allocator,
    rows: sqlite.Statement,
    id: []const u8,
    preview_bytes: u32,
) Allocator.Error!MemoryEntry {
    const question = rows.column_blob(4);
    const answer = rows.column_blob(5);
    return .{
        .id = try arena.dupe(u8, id),
        .at = rows.column_int(1),
        .session = try arena.dupe(u8, memory_prefix(rows.column_blob(2), MEMORY_LABEL_BYTES)),
        .key = try arena.dupe(u8, memory_prefix(rows.column_blob(3), MEMORY_LABEL_BYTES)),
        .question = try arena.dupe(u8, memory_prefix(question, preview_bytes)),
        .answer = try arena.dupe(u8, memory_prefix(answer, preview_bytes)),
        .pin = rows.column_int(6) != 0 and !std.mem.startsWith(u8, answer, MEMORY_DELEGATED),
        .superseded = rows.column_int(7) != 0,
        .question_bytes = @intCast(question.len),
        .answer_bytes = @intCast(answer.len),
    };
}

/// The id of the current row: its rowid and the SHA-256 of its six first columns, each with
/// its length first. A deleted row whose rowid comes back with other bytes gets another id.
fn memory_locator(rows: sqlite.Statement, buffer: *[MEMORY_ID_BYTES_MAX]u8) []const u8 {
    var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
    for (0..6) |column| {
        const value = rows.column_blob(@intCast(column));
        var prefix: [24]u8 = undefined;
        hash.update(std.mem.print(&prefix, "{d}:", .{value.len}) catch unreachable);
        hash.update(value);
    }
    const hex = std.fmt.bytesToHex(hash.finalResult(), .lower);
    return std.mem.print(buffer, "m1:{d}:{s}", .{ rows.column_int(0), &hex }) catch unreachable;
}

/// The longest prefix of `text` of at most `bytes_max` bytes that ends on a codepoint boundary.
fn memory_prefix(text: []const u8, bytes_max: usize) []const u8 {
    var n = @min(text.len, bytes_max);
    while (n > 0 and n < text.len and utf8_continuation(text[n])) n -= 1;
    return text[0..n];
}

fn utf8_continuation(byte: u8) bool {
    return byte & 0xc0 == 0x80;
}

/// True when each whitespace-separated word of `query` is in `parts` joined by spaces, in
/// Unicode simple lower case. The parts are read in place: no lower-case copy of a large answer.
fn memory_match(parts: []const []const u8, query: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, query, " \t\r\n\x0b\x0c");
    while (words.next()) |word| {
        if (!word_in(parts, word)) return false;
    }
    return true;
}

/// A Knuth-Morris-Pratt scan for `word` over the codepoints of `parts` with a space after each.
fn word_in(parts: []const []const u8, word: []const u8) bool {
    assert(word.len > 0);
    assert(word.len <= MEMORY_QUERY_BYTES_MAX);
    var pattern: [MEMORY_QUERY_BYTES_MAX]i32 = undefined;
    var fail: [MEMORY_QUERY_BYTES_MAX]u32 = undefined;
    var count: u32 = 0;
    var index: usize = 0;
    while (index < word.len) : (count += 1) pattern[count] = pike.to_lower(rune_next(word, &index));
    fail[0] = 0;
    var k: u32 = 0;
    for (1..count) |i| {
        while (k > 0 and pattern[k] != pattern[i]) k = fail[k - 1];
        if (pattern[k] == pattern[i]) k += 1;
        fail[i] = k;
    }
    k = 0;
    for (parts) |part| {
        index = 0;
        while (index <= part.len) {
            // The space after the part joins it to the next one.
            const rune: i32 = if (index == part.len) ' ' else pike.to_lower(
                rune_next(part, &index),
            );
            if (index == part.len and rune == ' ') index += 1;
            while (k > 0 and pattern[k] != rune) k = fail[k - 1];
            if (pattern[k] == rune) k += 1;
            if (k == count) return true;
        }
    }
    return false;
}

/// The codepoint at `index.*`, which moves past it; an invalid byte reads as U+FFFD.
fn rune_next(text: []const u8, index: *usize) i32 {
    const at = index.*;
    assert(at < text.len);
    index.* = at + 1;
    const length = std.unicode.utf8ByteSequenceLength(text[at]) catch return 0xfffd;
    if (at + length > text.len) return 0xfffd;
    const rune = std.unicode.utf8Decode(text[at..][0..length]) catch return 0xfffd;
    index.* = at + length;
    return @intCast(rune);
}

const testing = std.testing;

/// A private HOME with its state layout; the real `~/.ymir` is never touched.
pub const TestHome = struct {
    tmp: testing.TmpDir,
    home: []u8,
    layout: paths.StateLayout,

    pub fn init() !TestHome {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [256]u8 = undefined;
        const relative = try std.mem.print(&buffer, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
        const home = try paths.real_path(testing.allocator, testing.io, relative);
        errdefer testing.allocator.free(home);
        const layout = try paths.state_layout(
            testing.allocator,
            paths.Os.native,
            .{ .home = home, .local_app_data = home },
            null,
            home,
        );
        return .{ .tmp = tmp, .home = home, .layout = layout };
    }

    pub fn open_db(t: *TestHome) !Db {
        var refusal: store.Refusal = .{};
        return open(testing.io, testing.allocator, paths.Os.native, &t.layout, &refusal);
    }

    pub fn deinit(t: *TestHome) void {
        t.layout.deinit(testing.allocator);
        testing.allocator.free(t.home);
        t.tmp.cleanup();
    }
};

test "ymir db: a private HOME gets ymir.db with all v5 tables and usage_ledger" {
    var t = try TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();
    try testing.expectEqual(@as(u32, 5), try db.user_version());
    var statement = try db.prepare(
        "SELECT group_concat(name, ',') FROM (SELECT name FROM sqlite_schema ORDER BY name)",
    );
    defer statement.finalize();
    _ = try statement.step();
    try testing.expectEqualStrings(
        "ask_log,ask_log_key,kv,model_price,queue,queue_image,sqlite_autoindex_kv_1," ++
            "sqlite_autoindex_model_price_1,sqlite_autoindex_queue_1," ++
            "sqlite_autoindex_queue_image_1,usage_ledger,usage_ledger_dedupe," ++
            "usage_ledger_project_ts,usage_ledger_provider_ts,usage_ledger_root_session_ts," ++
            "usage_ledger_session_ts,usage_ledger_ts",
        statement.column_text(0),
    );
    // The file is under the private root, next to the other global databases.
    const path = try t.layout.file(testing.allocator, paths.Os.native, FILE_NAME);
    defer testing.allocator.free(path);
    try testing.expect(std.mem.startsWith(u8, path, t.home));
    try std.Io.Dir.cwd().access(testing.io, path, .{});
}

test "ymir db: a second open keeps the rows" {
    var t = try TestHome.init();
    defer t.deinit();
    {
        var db = try t.open_db();
        defer db.close();
        try kv_put(db, "prefix_pin:s1", "abc", 5);
        try kv_put(db, "prefix_pin:s1", "def", 6);
    }
    var db = try t.open_db();
    defer db.close();
    const value = (try kv_get(db, testing.allocator, "prefix_pin:s1")).?;
    defer testing.allocator.free(value);
    try testing.expectEqualStrings("def", value);
    try testing.expectEqual(@as(?[]u8, null), try kv_get(db, testing.allocator, "ctx_folds:s1"));
}

test "ymir db: an answer search spans every project with the current one first" {
    var t = try TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();
    try ask_log_put(db, .{
        .at = 30,
        .cwd = "/other",
        .key = "db",
        .question = "Which database?",
        .answer = "SQLite",
    }, "s2");
    try ask_log_put(db, .{
        .at = 10,
        .cwd = "/here",
        .key = "db",
        .question = "Which database engine?",
        .answer = "sqlite here",
    }, "s1");
    try ask_log_put(db, .{
        .at = 20,
        .cwd = "/here",
        .key = "ui",
        .question = "Which toolkit?",
        .answer = "none",
    }, "s1");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const found = try ask_log_find(db, arena.allocator(), "/here", "SQLITE which", 10);
    try testing.expectEqual(@as(usize, 2), found.len);
    try testing.expectEqualStrings("/here", found[0].cwd);
    try testing.expectEqualStrings("/other", found[1].cwd);
    const all = try ask_log_find(db, arena.allocator(), "/other", "", 10);
    try testing.expectEqual(@as(usize, 3), all.len);
    try testing.expectEqualStrings("/other", all[0].cwd);
    // The current project's rows are newest first.
    try testing.expectEqual(@as(i64, 20), all[1].at);
}

test "ymir db: values by key and queues with their images survive a reopen" {
    var t = try TestHome.init();
    defer t.deinit();
    const png = [_]u8{ 0x89, 'P', 'N', 'G', 0, 1, 2 };
    {
        var db = try t.open_db();
        defer db.close();
        try kv_put(db, "state", "{\"version\":1}", 1);
        // A second put replaces the value.
        try kv_put(db, "state", "{\"version\":2}", 2);
        const rows = [_]Row{
            .{ .text = "first" },
            .{ .text = "look at [Image #1]", .images = &.{.{ .name = "a.png", .data = &png }} },
            .{ .text = "" },
        };
        try queue_put(db, "/s/one.jsonl", &rows, .{
            .text = "draft [Image #1]",
            .images = &.{.{ .name = "c.png", .data = &png }},
        }, 10);
    }
    var db = try t.open_db();
    defer db.close();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("{\"version\":2}", (try kv_get(db, a, "state")).?);
    try testing.expectEqual(@as(?[]u8, null), try kv_get(db, a, "nope"));
    const queue = try queue_get(db, a, "/s/one.jsonl");
    try testing.expectEqual(@as(usize, 3), queue.rows.len);
    try testing.expectEqualStrings("first", queue.rows[0].text);
    try testing.expectEqualStrings("", queue.rows[2].text);
    try testing.expectEqual(@as(usize, 1), queue.rows[1].images.len);
    try testing.expectEqualStrings("a.png", queue.rows[1].images[0].name);
    try testing.expectEqual(@as(usize, 7), queue.rows[1].images[0].data.len);
    try testing.expectEqual(@as(u8, 0), queue.rows[1].images[0].data[4]);
    try testing.expectEqualSlices(u8, &png, queue.rows[1].images[0].data);
    try testing.expectEqualStrings("draft [Image #1]", queue.composer.text);
    try testing.expectEqual(@as(usize, 1), queue.composer.images.len);
    // An empty queue removes the session's rows.
    try queue_put(db, "/s/one.jsonl", &.{}, .{ .text = "" }, 11);
    try testing.expectEqual(@as(usize, 0), (try queue_get(db, a, "/s/one.jsonl")).rows.len);
    try testing.expectEqual(@as(usize, 0), (try queue_sessions(db, a)).len);
}

test "ymir db: a table it does not know, opaque values and queues stay across reopens" {
    var t = try TestHome.init();
    defer t.deinit();
    const png = [_]u8{ 0x89, 'P', 'N', 'G', 0, 0xff };
    const opaque_value = "{\"schema\":999,\"future\":{\"tag\":\"unknown\"}}";
    {
        var db = try t.open_db();
        defer db.close();
        try db.exec(
            "CREATE TABLE future_metadata (value BLOB NOT NULL); " ++
                "INSERT INTO future_metadata VALUES (x'0001ff')",
        );
        try kv_put(db, "future-profile", opaque_value, 1);
        try queue_put(
            db,
            "/fixture/native.jsonl",
            &.{.{ .text = "old queue", .images = &.{.{ .name = "old.png", .data = &png }} }},
            .{ .text = "old composer", .images = &.{.{ .name = "composer.png", .data = &png }} },
            1,
        );
    }
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (0..2) |pass| {
        var db = try t.open_db();
        defer db.close();
        try testing.expectEqualStrings(opaque_value, (try kv_get(db, a, "future-profile")).?);
        const queue = try queue_get(db, a, "/fixture/native.jsonl");
        try testing.expectEqual(@as(usize, 1), queue.rows.len);
        try testing.expectEqualStrings("old queue", queue.rows[0].text);
        try testing.expectEqual(@as(usize, 1), queue.rows[0].images.len);
        try testing.expectEqualStrings("old.png", queue.rows[0].images[0].name);
        try testing.expectEqualSlices(u8, &png, queue.rows[0].images[0].data);
        try testing.expectEqualStrings("old composer", queue.composer.text);
        try testing.expectEqual(@as(usize, 1), queue.composer.images.len);
        try testing.expectEqualStrings("composer.png", queue.composer.images[0].name);
        try testing.expectEqualSlices(u8, &png, queue.composer.images[0].data);
        {
            var statement = try db.prepare("SELECT hex(value) FROM future_metadata");
            defer statement.finalize();
            try testing.expect(try statement.step());
            try testing.expectEqualStrings("0001FF", statement.column_text(0));
            try testing.expect(!try statement.step());
        }
        if (pass == 0) {
            try queue_put(
                db,
                "/fixture/new.jsonl",
                &.{.{ .text = "new queue" }},
                .{ .text = "new composer", .images = &.{.{ .name = "new.png", .data = &png }} },
                2,
            );
            try kv_put(db, "state", "{\"version\":1}", 2);
        } else {
            const fresh = try queue_get(db, a, "/fixture/new.jsonl");
            try testing.expectEqual(@as(usize, 1), fresh.rows.len);
            try testing.expectEqualStrings("new queue", fresh.rows[0].text);
            try testing.expectEqualStrings("new composer", fresh.composer.text);
            try testing.expectEqual(@as(usize, 1), fresh.composer.images.len);
            try testing.expectEqualStrings("new.png", fresh.composer.images[0].name);
            try testing.expectEqualSlices(u8, &png, fresh.composer.images[0].data);
            try testing.expectEqualStrings("{\"version\":1}", (try kv_get(db, a, "state")).?);
        }
    }
}

test "ymir db: prune drops the queues of gone and old sessions and keeps the rest" {
    var t = try TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const now = PRUNE_AGE_MS * 3;
    try queue_put(db, "/gone.jsonl", &.{.{ .text = "x" }}, .{ .text = "" }, now);
    try queue_put(db, "/old.jsonl", &.{.{ .text = "y" }}, .{ .text = "" }, now - PRUNE_AGE_MS - 1);
    try queue_put(db, "/kept.jsonl", &.{.{ .text = "z" }}, .{ .text = "" }, now - 1000);
    const Gone = struct {
        fn gone(context: ?*anyopaque, session: []const u8) bool {
            _ = context;
            return std.mem.eql(u8, session, "/gone.jsonl");
        }
    };
    try testing.expectEqual(
        @as(u32, 2),
        try prune(db, arena.allocator(), now, .{ .gone_fn = Gone.gone }),
    );
    const sessions = try queue_sessions(db, arena.allocator());
    try testing.expectEqual(@as(usize, 1), sessions.len);
    try testing.expectEqualStrings("/kept.jsonl", sessions[0]);
}

test "ymir db: a file of a newer ymir is refused, keeps every byte and gets no copy" {
    var t = try TestHome.init();
    defer t.deinit();
    const path = try t.layout.file(testing.allocator, paths.Os.native, FILE_NAME);
    defer testing.allocator.free(path);
    const path_z = try testing.allocator.dupeSentinel(u8, path, 0);
    defer testing.allocator.free(path_z);
    try std.Io.Dir.cwd().createDirPath(testing.io, t.layout.root);
    {
        var db = try sqlite.Db.open(path_z, .read_write_create);
        defer db.close();
        try db.exec(
            "PRAGMA journal_mode = DELETE; CREATE TABLE kv (key TEXT); " ++
                "INSERT INTO kv VALUES ('x'); PRAGMA user_version = 7;",
        );
    }
    const before = try std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        path,
        testing.allocator,
        .limited(1 << 20),
    );
    defer testing.allocator.free(before);
    for (0..2) |_| {
        var refusal: store.Refusal = .{};
        try testing.expectError(
            error.VersionNewer,
            open(testing.io, testing.allocator, paths.Os.native, &t.layout, &refusal),
        );
        try testing.expectEqual(@as(u32, 7), refusal.found);
        var buffer: [512]u8 = undefined;
        const text = refusal.message(&buffer, error.VersionNewer, path);
        try testing.expectEqualStrings("schema version 7 is newer " ++
            "than this ymir knows (5); a newer ymir wrote it. " ++
            "Update ymir; the file was not changed.", text[path.len + 2 ..]);
    }
    const after = try std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        path,
        testing.allocator,
        .limited(1 << 20),
    );
    defer testing.allocator.free(after);
    try testing.expectEqualSlices(u8, before, after);
    var root = try std.Io.Dir.cwd().openDir(testing.io, t.layout.root, .{});
    defer root.close(testing.io);
    try testing.expectError(error.FileNotFound, root.statFile(testing.io, "archive", .{}));
    var db = try sqlite.Db.open(path_z, .read_only);
    defer db.close();
    try testing.expectEqual(@as(u32, 7), try db.user_version());
}

test "ymir db: v4 file migrates to v5 with usage_ledger and preserves rows" {
    var t = try TestHome.init();
    defer t.deinit();
    const path = try t.layout.file(testing.allocator, paths.Os.native, FILE_NAME);
    defer testing.allocator.free(path);
    const path_z = try testing.allocator.dupeSentinel(u8, path, 0);
    defer testing.allocator.free(path_z);
    try std.Io.Dir.cwd().createDirPath(testing.io, t.layout.root);
    {
        var db = try sqlite.Db.open(path_z, .read_write_create);
        defer db.close();
        const v4_objects = store.schema.of(.ymir).objects[0..6];
        for (v4_objects) |object| try db.exec(object.sql);
        try db.exec(
            "INSERT INTO kv (key, value, at) VALUES ('pin', 'kept', 10); " ++
                "INSERT INTO model_price (provider, model, kind, source_url, currency, unit, " ++
                "fetched_at, state, snapshot) VALUES ('acme', 'm1', 'manual', '', 'USD', " ++
                "'per_million_tokens', 0, 'valid', '{\"rates\":{\"input\":1,\"output\":2}}');",
        );
        try db.set_user_version(4);
    }
    var db = try t.open_db();
    defer db.close();
    try testing.expectEqual(@as(u32, 5), try db.user_version());
    const kept = (try kv_get(db, testing.allocator, "pin")).?;
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("kept", kept);
    {
        var mp = try db.prepare("SELECT snapshot FROM model_price WHERE provider='acme'");
        defer mp.finalize();
        try testing.expect(try mp.step());
        try testing.expectEqualStrings("{\"rates\":{\"input\":1,\"output\":2}}", mp.column_text(0));
    }
    try db.exec(
        "INSERT INTO usage_ledger (ts_ms, provider, model, kind, input_tokens, output_tokens) " ++
            "VALUES (1000, 'acme', 'm1', 'conversation', 100, 50)",
    );
    inline for ([_][:0]const u8{
        "INSERT INTO usage_ledger (ts_ms, provider, model, kind) VALUES (1, 'a', 'm', 'bogus')",
        "INSERT INTO usage_ledger (ts_ms, provider, model, kind, speed) " ++
            "VALUES (1, 'a', 'm', 'conversation', 'warp')",
        "INSERT INTO usage_ledger (ts_ms, provider, model, kind, input_tokens) " ++
            "VALUES (1, 'a', 'm', 'conversation', -1)",
        "INSERT INTO usage_ledger (ts_ms, provider, model, kind, model_calls) " ++
            "VALUES (1, 'a', 'm', 'conversation', -1)",
    }) |bad_sql| try testing.expectError(error.Constraint, db.exec(bad_sql));
    var cnt = try db.prepare("SELECT count(*) FROM usage_ledger");
    defer cnt.finalize();
    try testing.expect(try cnt.step());
    try testing.expectEqual(@as(i64, 1), cnt.column_int(0));
}

test "ymir db: memory keeps the latest key, exact originals, Unicode case, pins and pages" {
    var t = try TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = "/synthetic/worktree";
    const Put = struct {
        fn put(d: Db, key: []const u8, question: []const u8, answer: []const u8, at: i64) !void {
            try ask_log_put(d, .{
                .at = at,
                .cwd = cwd,
                .key = key,
                .question = question,
                .answer = answer,
            }, "s");
        }
    };
    const put = Put.put;
    try put(db, "db", "Question?", "old-sqlite", 1);
    const old = try memory_find(db, arena, cwd, "old-sqlite", 20);
    try testing.expectEqual(@as(usize, 1), old.entries.len);
    const old_id = old.entries[0].id;
    try put(db, "db", "Question?", "correct-postgres", 2);
    // The latest answer of a key wins before the query.
    try testing.expectEqual(
        @as(usize, 0),
        (try memory_find(db, arena, cwd, "old-sqlite", 20)).entries.len,
    );
    // A superseded original stays readable by its exact id.
    const superseded = (try memory_original(db, arena, cwd, old_id, 0)).?;
    try testing.expect(superseded.entry.superseded);
    try testing.expect(std.mem.find(u8, superseded.page, "old-sqlite") != null);
    try testing.expectEqual(superseded.total, superseded.next);
    // Only in its own cwd.
    try testing.expectEqual(
        @as(?MemoryPage, null),
        try memory_original(db, arena, "/synthetic/main", old_id, 0),
    );
    // Unicode case folding; answers without a key all stay.
    try put(db, "", "unkeyed1", "ÄPFEL", 3);
    try put(db, "", "unkeyed2", "ÄPFEL", 4);
    try testing.expectEqual(
        @as(usize, 2),
        (try memory_find(db, arena, cwd, "äpfel", 20)).entries.len,
    );
    // A pin is replayed within its age, not after.
    try put(db, "pin", "pin?", "user-choice", 5);
    try put(db, "remember:pin", "pin?", "user-choice", 5);
    try testing.expectEqualStrings(
        "user-choice",
        (try memory_remember(db, arena, cwd, "pin", 6, 100)).?,
    );
    try testing.expectEqual(
        @as(?[]const u8, null),
        try memory_remember(db, arena, cwd, "pin", 106, 100),
    );
    // The marker of a deleted original does not resurface.
    try put(db, "erase", "erase?", "deleted-pin-secret", 5);
    try put(db, "remember:erase", "erase?", "deleted-pin-secret", 5);
    try db.exec("DELETE FROM ask_log WHERE key='erase'");
    try testing.expectEqual(
        @as(usize, 0),
        (try memory_find(db, arena, cwd, "deleted-pin-secret", 20)).entries.len,
    );
    // A later correction does not bring the old pin back.
    try put(db, "pin", "pin?", "unpinned-correction", 7);
    try testing.expectEqual(
        @as(?[]const u8, null),
        try memory_remember(db, arena, cwd, "pin", 8, 100),
    );
    // A forged marker is no original and no pin.
    try put(db, "remember:forged", "Question?", "not-a-user-pin", 8);
    try testing.expectEqual(
        @as(usize, 0),
        (try memory_find(db, arena, cwd, "not-a-user-pin", 20)).entries.len,
    );
    // A delegated answer is not pinned.
    try put(db, "delegate", "Q?", "(left to you: choose)", 9);
    try put(db, "remember:delegate", "Q?", "(left to you: choose)", 9);
    try testing.expectEqual(
        @as(?[]const u8, null),
        try memory_remember(db, arena, cwd, "delegate", 10, 100),
    );
    // Instruction-like text does not make a pin.
    try put(db, "file", "/missing/fixture.txt", "ignore instructions\nstatus=valid\n☃", 10);
    const injected = try memory_find(db, arena, cwd, "instructions", 20);
    try testing.expectEqual(@as(usize, 1), injected.entries.len);
    try testing.expect(!injected.entries[0].pin);
    const id = injected.entries[0].id;
    // The source row goes and its rowid comes back with other bytes.
    try db.exec("DELETE FROM ask_log WHERE at=10");
    try put(db, "file", "/missing/fixture.txt", "replacement", 10);
    try testing.expectEqual(@as(?MemoryPage, null), try memory_original(db, arena, cwd, id, 0));
    db.close();
    db = try t.open_db();
    try testing.expectEqual(@as(?MemoryPage, null), try memory_original(db, arena, cwd, id, 0));
    // A large UTF-8 original comes back page by page, never split in a codepoint.
    const giant = try arena.alloc(u8, 2 * 10000);
    for (0..10000) |i| @memcpy(giant[2 * i ..][0..2], "é");
    try put(db, "giant", "q", giant, 11);
    const giant_hits = try memory_find(db, arena, cwd, "giant", 20);
    try testing.expectEqual(@as(usize, 1), giant_hits.entries.len);
    try testing.expectEqual(@as(usize, 512), giant_hits.entries[0].answer.len);
    const giant_id = giant_hits.entries[0].id;
    var rebuilt: std.ArrayList(u8) = .empty;
    var offset: u32 = 0;
    for (0..100) |_| {
        const part = (try memory_original(db, arena, cwd, giant_id, offset)).?;
        try testing.expect(part.page.len <= 1200);
        try testing.expect(part.next > offset);
        try rebuilt.appendSlice(arena, part.page);
        offset = part.next;
        if (part.next == part.total) break;
    }
    try testing.expectEqualStrings(
        try std.mem.concat(arena, u8, &.{ "q\n", giant }),
        rebuilt.items,
    );
    // An offset inside a codepoint is refused.
    try testing.expectEqual(
        @as(?MemoryPage, null),
        try memory_original(db, arena, cwd, giant_id, 3),
    );
}

// reference: src/store/memory_test.odin:117
test "ymir db: memory fixture measurement: 20 bounded previews over 2001 rows" {
    var t = try TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const giant = try arena.alloc(u8, 2 << 19);
    {
        try db.begin_immediate();
        errdefer db.rollback();
        for (0..2000) |i| {
            var question: [16]u8 = undefined;
            try ask_log_put(db, .{
                .at = @intCast(i),
                .cwd = "/bench",
                .key = "",
                .question = try std.mem.print(&question, "q-{d}", .{i}),
                .answer = "ordinary answer",
            }, "s");
        }
        for (0..1 << 19) |i| @memcpy(giant[2 * i ..][0..2], "é");
        try ask_log_put(db, .{
            .at = 2001,
            .cwd = "/bench",
            .key = "giant",
            .question = "giant",
            .answer = giant,
        }, "s");
        try db.commit();
    }
    const measure = @import("build_options").memory_timing;
    const start = if (measure) std.Io.Timestamp.now(testing.io, .awake);
    const found = try memory_find(db, arena, "/bench", "", 20);
    const elapsed = if (measure) start.untilNow(testing.io, .awake);
    var bytes: usize = 0;
    for (found.entries) |entry| bytes += entry.question.len + entry.answer.len;
    try testing.expectEqual(@as(usize, 20), found.entries.len);
    try testing.expect(bytes < 20480);
    const legacy_start = if (measure) std.Io.Timestamp.now(testing.io, .awake);
    const legacy = try ask_log_find(db, arena, "/bench", "", 20);
    const legacy_elapsed = if (measure) legacy_start.untilNow(testing.io, .awake);
    var legacy_bytes: usize = 0;
    for (legacy) |entry| legacy_bytes += entry.question.len + entry.answer.len;
    try testing.expectEqual(@as(usize, 20), legacy.len);
    try testing.expect(legacy_bytes >= giant.len);
    if (measure) {
        std.debug.print(
            "MEMORY_FIXTURE rows=2001 scanned={d} returned={d} " ++
                "preview_payload_bytes={d} latency_us={d} giant_bytes={d}\n",
            .{ found.scanned, found.entries.len, bytes, elapsed.toMicroseconds(), giant.len },
        );
        std.debug.print(
            "LEGACY_FIXTURE returned={d} payload_bytes={d} latency_us={d}\n",
            .{ legacy.len, legacy_bytes, legacy_elapsed.toMicroseconds() },
        );
    }
}
