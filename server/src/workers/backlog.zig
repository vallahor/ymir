//! The project's backlog in planner.db: the user's questions and the work to do, with the
//! user's answers, so an answer outlives folds and sessions. Each fold summary ends with the
//! approved items and the open questions (`block_lines`), and ask_user on an answered item gives
//! its answer without a card (`answered_in`). Only the user answers, approves or removes an item
//! (the x-ymir/backlog wire methods); the agent adds items and marks them done or blocked. The
//! policy check never reads the backlog: an answer grants no tool permission.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const sqlite = @import("../store/sqlite.zig");
const store = @import("../store/store.zig");
const schema = @import("../store/schema.zig");
const protocol = @import("../wire/protocol.zig");

pub const Db = sqlite.Db;
pub const Item = protocol.BacklogItem;
pub const Kind = protocol.BacklogKind;
pub const State = protocol.BacklogState;
pub const AnswerBy = protocol.BacklogAnswerBy;
pub const Filter = protocol.BacklogFilter;
pub const Verdict = protocol.BacklogVerdict;

pub const Error = store.OpenError || Allocator.Error || error{Mismatch};

/// The most bytes of an item's text and of a `blocked` need.
pub const TEXT_BYTES_MAX = 4096;
pub const ANSWER_BYTES_MAX = 16 << 10;
/// The most bytes of an answer ref, a done ref and a source.
pub const REF_BYTES_MAX = 512;
/// The most items one list gives.
pub const LIST_MAX: u32 = 500;
/// The fold block's caps: items, bytes, and bytes of one item line.
pub const BLOCK_ITEMS_MAX: u32 = 20;
pub const BLOCK_BYTES_MAX: usize = 2048;
pub const BLOCK_LINE_BYTES_MAX: usize = 300;
/// The `#N` ids one ask_user question is read for.
pub const IDS_SCAN_MAX: u32 = 8;

pub const Refusal = enum {
    no_item,
    /// Empty text, or a `blocked` without its need.
    empty_text,
    too_long,

    pub fn text(refusal: Refusal) []const u8 {
        return switch (refusal) {
            .no_item => "no such backlog item",
            .empty_text => "the text is empty",
            .too_long => "the text is too long",
        };
    }
};

pub fn Result(comptime T: type) type {
    return union(enum) { ok: T, refused: Refusal };
}

/// Makes the table on first use; planner.db's version stays.
pub fn ensure(db: Db) store.OpenError!void {
    var refusal: store.Refusal = .{};
    try store.ensure(db, schema.in_place.backlog, &refusal);
    try store.ensure(db, schema.in_place.backlog_project, &refusal);
}

pub const New = struct {
    kind: Kind = .task,
    text: []const u8,
    /// The session or run that adds it.
    source: []const u8 = "",
};

/// A new `open` item; its id.
pub fn add(db: Db, project: []const u8, new: New, now_ms: i64) Error!Result(i64) {
    const text = std.mem.trim(u8, new.text, " \t\r\n");
    if (text.len == 0) return .{ .refused = .empty_text };
    if (text.len > TEXT_BYTES_MAX or
        new.source.len > REF_BYTES_MAX) return .{ .refused = .too_long };
    try ensure(db);
    var statement = try db.prepare("INSERT INTO backlog (project, kind, text, source, created, " ++
        "updated) VALUES (?1, ?2, ?3, ?4, ?5, ?5)");
    defer statement.finalize();
    try statement.bind_text(1, project);
    try statement.bind_text(2, @tagName(new.kind));
    try statement.bind_text(3, text);
    try statement.bind_text(4, new.source);
    try statement.bind_int(5, now_ms);
    _ = try statement.step();
    return .{ .ok = db.last_insert_rowid() };
}

pub const Answer = struct {
    verdict: Verdict,
    /// The answer verbatim; may be empty (an approve with no text).
    text: []const u8 = "",
    ref: []const u8 = "",
    by: AnswerBy = .user,
};

/// The user's answer: the item becomes approved or rejected with the answer.
pub fn answer(db: Db, project: []const u8, id: i64, given: Answer, now_ms: i64) Error!Result(void) {
    if (given.text.len > ANSWER_BYTES_MAX or
        given.ref.len > REF_BYTES_MAX) return .{ .refused = .too_long };
    try ensure(db);
    var statement = try db.prepare("UPDATE backlog SET state = ?1, answer = ?2, answer_ref = " ++
        "?3, answer_by = ?4, updated = ?5 WHERE id = ?6 AND project = ?7");
    defer statement.finalize();
    try statement.bind_text(1, @tagName(given.verdict));
    try statement.bind_text(2, given.text);
    try statement.bind_text(3, given.ref);
    try statement.bind_text(4, @tagName(given.by));
    try statement.bind_int(5, now_ms);
    try statement.bind_int(6, id);
    try statement.bind_text(7, project);
    _ = try statement.step();
    if (db.changes() == 0) return .{ .refused = .no_item };
    return .{ .ok = {} };
}

pub const Change = union(enum) {
    /// The new text.
    edit: []const u8,
    /// The commit, step or run that did it; may be empty.
    done: []const u8,
    /// What outside input is missing.
    blocked: []const u8,
    /// Open again: the answer, the need and the done ref go.
    open,
};

pub fn set(db: Db, project: []const u8, id: i64, change: Change, now_ms: i64) Error!Result(void) {
    const value = switch (change) {
        .edit, .blocked => |text| std.mem.trim(u8, text, " \t\r\n"),
        .done => |ref| ref,
        .open => "",
    };
    switch (change) {
        .edit, .blocked => {
            if (value.len == 0) return .{ .refused = .empty_text };
            if (value.len > TEXT_BYTES_MAX) return .{ .refused = .too_long };
        },
        .done => if (value.len > REF_BYTES_MAX) return .{ .refused = .too_long },
        .open => {},
    }
    try ensure(db);
    const sql = switch (change) {
        .edit => "UPDATE backlog SET text = ?1, updated = ?2 WHERE id = ?3 AND project = ?4",
        .done => "UPDATE backlog SET state = 'done', done_ref = ?1, need = '', updated = ?2 " ++
            "WHERE id = ?3 AND project = ?4",
        .blocked => "UPDATE backlog SET state = 'blocked', need = ?1, updated = ?2 WHERE id = " ++
            "?3 AND project = ?4",
        .open => "UPDATE backlog SET state = 'open', answer = ?1, answer_ref = ?1, answer_by = " ++
            "?1, need = ?1, done_ref = ?1, updated = ?2 WHERE id = ?3 AND project = ?4",
    };
    var statement = try db.prepare(sql);
    defer statement.finalize();
    try statement.bind_text(1, value);
    try statement.bind_int(2, now_ms);
    try statement.bind_int(3, id);
    try statement.bind_text(4, project);
    _ = try statement.step();
    if (db.changes() == 0) return .{ .refused = .no_item };
    return .{ .ok = {} };
}

pub const Clear = union(enum) {
    /// The `done` and `rejected` items.
    finished,
    state: State,
    id: i64,
    /// Every item of the project; the caller asks the user to confirm first.
    all,
};

/// Removes items; the count removed. A removed id is never given again (AUTOINCREMENT).
pub fn clear(db: Db, project: []const u8, what: Clear) Error!i64 {
    try ensure(db);
    const sql = switch (what) {
        .finished => "DELETE FROM backlog WHERE project = ?1 AND state IN ('done', 'rejected')",
        .state => "DELETE FROM backlog WHERE project = ?1 AND state = ?2",
        .id => "DELETE FROM backlog WHERE project = ?1 AND id = ?2",
        .all => "DELETE FROM backlog WHERE project = ?1",
    };
    var statement = try db.prepare(sql);
    defer statement.finalize();
    try statement.bind_text(1, project);
    switch (what) {
        .state => |state| try statement.bind_text(2, @tagName(state)),
        .id => |id| try statement.bind_int(2, id),
        .finished, .all => {},
    }
    _ = try statement.step();
    return db.changes();
}

const COLUMNS = "id, kind, text, state, answer, answer_ref, answer_by, need, done_ref, source, " ++
    "created, updated";

fn item_of(arena: Allocator, statement: sqlite.Statement) Error!Item {
    const by = statement.column_text(6);
    return .{
        .id = statement.column_int(0),
        .kind = std.meta.stringToEnum(Kind, statement.column_text(1)) orelse return error.Mismatch,
        .text = try arena.dupe(u8, statement.column_text(2)),
        .state = std.meta.stringToEnum(
            State,
            statement.column_text(3),
        ) orelse return error.Mismatch,
        .answer = try arena.dupe(u8, statement.column_text(4)),
        .answer_ref = try arena.dupe(u8, statement.column_text(5)),
        .answer_by = if (by.len == 0)
            null
        else
            std.meta.stringToEnum(AnswerBy, by) orelse return error.Mismatch,
        .need = try arena.dupe(u8, statement.column_text(7)),
        .done_ref = try arena.dupe(u8, statement.column_text(8)),
        .source = try arena.dupe(u8, statement.column_text(9)),
        .created = statement.column_int(10),
        .updated = statement.column_int(11),
    };
}

/// One item in full; null: the project has no such item.
pub fn get(db: Db, arena: Allocator, project: []const u8, id: i64) Error!?Item {
    try ensure(db);
    var statement = try db.prepare("SELECT " ++ COLUMNS ++
        " FROM backlog WHERE id = ?1 AND project = ?2");
    defer statement.finalize();
    try statement.bind_int(1, id);
    try statement.bind_text(2, project);
    if (!try statement.step()) return null;
    return try item_of(arena, statement);
}

/// The items of one state, or all; null: the `open` and `approved` ones. Newest first.
pub fn list(
    db: Db,
    arena: Allocator,
    project: []const u8,
    filter: ?Filter,
    limit: u32,
) Error![]Item {
    assert(limit <= LIST_MAX);
    try ensure(db);
    // The states as ",a,b,"; empty: every state.
    const states = if (filter) |one| switch (one) {
        .all => "",
        inline else => |tag| "," ++ @tagName(tag) ++ ",",
    } else ",open,approved,";
    var statement = try db.prepare("SELECT " ++ COLUMNS ++ " FROM backlog WHERE project = ?1 " ++
        "AND (?2 = '' OR instr(?2, ',' || state || ',') > 0) ORDER BY id DESC LIMIT ?3");
    defer statement.finalize();
    try statement.bind_text(1, project);
    try statement.bind_text(2, states);
    try statement.bind_int(3, limit);
    var items: std.ArrayList(Item) = .empty;
    while (try statement.step()) try items.append(arena, try item_of(arena, statement));
    return items.items;
}

/// The first `#N` of `text` whose item has the user's verdict (approved or rejected); null:
/// none. At most IDS_SCAN_MAX ids are read.
pub fn answered_in(db: Db, arena: Allocator, project: []const u8, text: []const u8) Error!?Item {
    var scanned: u32 = 0;
    var at: usize = 0;
    while (scanned < IDS_SCAN_MAX) {
        const hash = std.mem.findScalarPos(u8, text, at, '#') orelse return null;
        var end = hash + 1;
        while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
        at = end;
        if (end == hash + 1) continue;
        scanned += 1;
        const id = std.fmt.parseInt(i64, text[hash + 1 .. end], 10) catch continue;
        const item = try get(db, arena, project, id) orelse continue;
        switch (item.state) {
            .approved, .rejected => return item,
            .open, .done, .blocked => {},
        }
    }
    return null;
}

/// The lines a fold summary ends with: each `approved` item with its answer, then each `open`
/// question, at most BLOCK_ITEMS_MAX lines or BLOCK_BYTES_MAX bytes; the rest of the open and
/// approved items is one "N more" line. "" when the project has no open or approved item.
pub fn block_lines(db: Db, arena: Allocator, project: []const u8) Error![]const u8 {
    try ensure(db);
    const pending: i64 = pending: {
        var statement = try db.prepare(
            "SELECT count(*) FROM backlog WHERE project = ?1 AND state IN ('open', 'approved')",
        );
        defer statement.finalize();
        try statement.bind_text(1, project);
        _ = try statement.step();
        break :pending statement.column_int(0);
    };
    if (pending == 0) return "";
    var statement = try db.prepare("SELECT " ++ COLUMNS ++ " FROM backlog WHERE project = ?1 " ++
        "AND (state = 'approved' OR (state = 'open' AND kind = 'question')) ORDER BY state = " ++
        "'open', id LIMIT ?2");
    defer statement.finalize();
    try statement.bind_text(1, project);
    try statement.bind_int(2, BLOCK_ITEMS_MAX);
    var items: std.ArrayList(Item) = .empty;
    while (try statement.step()) try items.append(arena, try item_of(arena, statement));
    return format_block(arena, items.items, @intCast(pending));
}

/// The block's lines of `items` (approved first, then open questions); `pending` counts the
/// open and approved items, shown or not.
pub fn format_block(
    arena: Allocator,
    items: []const Item,
    pending: u32,
) Allocator.Error![]const u8 {
    assert(items.len <= pending);
    if (pending == 0) return "";
    var out: std.ArrayList(u8) = .empty;
    var line: std.ArrayList(u8) = .empty;
    var shown: u32 = 0;
    for (items[0..@min(items.len, BLOCK_ITEMS_MAX)]) |item| {
        line.clearRetainingCapacity();
        try line.print(arena, "#{d} ", .{item.id});
        switch (item.state) {
            .approved => {
                try line.appendSlice(arena, "approved: ");
                try append_flat(arena, &line, item.text);
                if (item.answer.len > 0) {
                    try line.appendSlice(arena, "; answer: ");
                    try append_flat(arena, &line, item.answer);
                }
            },
            else => {
                try line.appendSlice(arena, "open question: ");
                try append_flat(arena, &line, item.text);
            },
        }
        const cut = cut_line(line.items);
        if (out.items.len + cut.len + 1 > BLOCK_BYTES_MAX) break;
        if (out.items.len > 0) try out.append(arena, '\n');
        try out.appendSlice(arena, cut);
        if (cut.len < line.items.len) try out.appendSlice(arena, "…");
        shown += 1;
    }
    if (pending > shown) {
        if (out.items.len > 0) try out.append(arena, '\n');
        try out.print(arena, "{d} more: query{{from=\"backlog\"}}", .{pending - shown});
    }
    return out.items;
}

/// The one line a running agent gets after the user changed `item`.
pub fn notice_line(
    arena: Allocator,
    change: protocol.BacklogChange,
    item: Item,
) Allocator.Error![]const u8 {
    var line: std.ArrayList(u8) = .empty;
    switch (change) {
        .added => try line.print(
            arena,
            "[ymir backlog] The user added #{d} ({t}): ",
            .{ item.id, item.kind },
        ),
        .answered => try line.print(
            arena,
            "[ymir backlog] The user answered #{d} ({t}): ",
            .{ item.id, item.state },
        ),
        .set, .cleared => try line.print(
            arena,
            "[ymir backlog] The user set #{d} to {t}: ",
            .{ item.id, item.state },
        ),
    }
    try append_flat(arena, &line, item.text);
    if (change == .answered and item.answer.len > 0) {
        try line.appendSlice(arena, "; answer: ");
        try append_flat(arena, &line, item.answer);
    }
    return line.items;
}

/// `text` on one line: each run of line breaks and tabs is one space.
fn append_flat(arena: Allocator, line: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    var words = std.mem.tokenizeAny(u8, text, "\r\n\t");
    var first = true;
    while (words.next()) |word| {
        if (!first) try line.append(arena, ' ');
        try line.appendSlice(arena, word);
        first = false;
    }
}

/// The line cut to BLOCK_LINE_BYTES_MAX bytes (with room for the cut mark), never inside a
/// UTF-8 sequence.
fn cut_line(line: []const u8) []const u8 {
    if (line.len <= BLOCK_LINE_BYTES_MAX) return line;
    var end: usize = BLOCK_LINE_BYTES_MAX - "…".len;
    var step: u8 = 0;
    while (step < 3 and end > 0 and line[end] & 0xC0 == 0x80) : (step += 1) end -= 1;
    return line[0..end];
}

const testing = std.testing;

const TestDb = struct {
    tmp: testing.TmpDir,
    db: Db,
    path_buffer: [256]u8 = undefined,

    fn init() !TestDb {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [256]u8 = undefined;
        const path = try std.mem.printSentinel(
            &buffer,
            ".zig-cache/tmp/{s}/planner.db",
            .{&tmp.sub_path},
            0,
        );
        var refusal: store.Refusal = .{};
        return .{ .tmp = tmp, .db = try store.open(.planner, path, .read_write, &refusal) };
    }

    /// A second connection to the same file, as another session or a restarted host opens it.
    fn reopen(t: *TestDb) !Db {
        const path = try std.mem.printSentinel(
            &t.path_buffer,
            ".zig-cache/tmp/{s}/planner.db",
            .{&t.tmp.sub_path},
            0,
        );
        var refusal: store.Refusal = .{};
        return store.open(.planner, path, .read_write, &refusal);
    }

    fn deinit(t: *TestDb) void {
        t.db.close();
        t.tmp.cleanup();
    }
};

test "backlog: backlog_project indexes project, state and id in order" {
    var t = try TestDb.init();
    defer t.deinit();
    try ensure(t.db);
    var object = try t.db.prepare(
        \\SELECT 1 FROM sqlite_master
        \\WHERE type='index' AND name='backlog_project' AND tbl_name='backlog'
    );
    defer object.finalize();
    try testing.expect(try object.step());
    var columns = try t.db.prepare(
        "SELECT name FROM pragma_index_info('backlog_project') ORDER BY seqno",
    );
    defer columns.finalize();
    for ([_][]const u8{ "project", "state", "id" }) |name| {
        try testing.expect(try columns.step());
        try testing.expectEqualStrings(name, columns.column_text(0));
    }
    try testing.expect(!try columns.step());
}

test "backlog: add, answer, done, blocked, edit and open; an unknown id and empty text are refused" {
    var t = try TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const question = (try add(
        t.db,
        "p1",
        .{ .kind = .question, .text = " Use SQLite?\n", .source = "s_1" },
        100,
    )).ok;
    const task = (try add(t.db, "p1", .{ .text = "Write the docs" }, 101)).ok;
    try testing.expectEqual(
        Refusal.empty_text,
        (try add(t.db, "p1", .{ .text = " \n" }, 102)).refused,
    );
    // The answer: approved with its text, ref and author.
    try testing.expect((try answer(
        t.db,
        "p1",
        question,
        .{ .verdict = .approved, .text = "yes, do it", .ref = "s_1:4" },
        200,
    )) == .ok);
    const answered = (try get(t.db, arena, "p1", question)).?;
    try testing.expectEqualStrings("Use SQLite?", answered.text);
    try testing.expectEqual(State.approved, answered.state);
    try testing.expectEqualStrings("yes, do it", answered.answer);
    try testing.expectEqualStrings("s_1:4", answered.answer_ref);
    try testing.expectEqual(AnswerBy.user, answered.answer_by.?);
    try testing.expectEqualStrings("s_1", answered.source);
    try testing.expectEqual(@as(i64, 100), answered.created);
    try testing.expectEqual(@as(i64, 200), answered.updated);
    // Done with its ref, blocked with its need; blocked needs the need.
    try testing.expect((try set(t.db, "p1", task, .{ .done = "abc123" }, 300)) == .ok);
    try testing.expectEqualStrings("abc123", (try get(t.db, arena, "p1", task)).?.done_ref);
    try testing.expectEqual(
        Refusal.empty_text,
        (try set(t.db, "p1", task, .{ .blocked = "" }, 301)).refused,
    );
    try testing.expect((try set(t.db, "p1", task, .{ .blocked = "an API key" }, 302)) == .ok);
    const blocked = (try get(t.db, arena, "p1", task)).?;
    try testing.expectEqual(State.blocked, blocked.state);
    try testing.expectEqualStrings("an API key", blocked.need);
    try testing.expect((try set(t.db, "p1", task, .{ .edit = "Write the user docs" }, 303)) == .ok);
    try testing.expectEqualStrings(
        "Write the user docs",
        (try get(t.db, arena, "p1", task)).?.text,
    );
    // Open again clears the answer.
    try testing.expect((try set(t.db, "p1", question, .open, 400)) == .ok);
    const reopened = (try get(t.db, arena, "p1", question)).?;
    try testing.expectEqual(State.open, reopened.state);
    try testing.expectEqualStrings("", reopened.answer);
    try testing.expect(reopened.answer_by == null);
    // An unknown id, and an id of another project.
    try testing.expectEqual(
        Refusal.no_item,
        (try answer(t.db, "p1", 99, .{ .verdict = .rejected }, 500)).refused,
    );
    try testing.expectEqual(Refusal.no_item, (try set(t.db, "p2", task, .open, 500)).refused);
    try testing.expect(try get(t.db, arena, "p2", task) == null);
}

test "backlog: list filters, clear forms, ids are not reused, and a second connection sees the same rows" {
    var t = try TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ids: [5]i64 = undefined;
    for (&ids, 0..) |*id, n| id.* = (try add(
        t.db,
        "p1",
        .{ .text = try arena.print("item {d}", .{n}) },
        @intCast(n),
    )).ok;
    _ = try add(t.db, "p2", .{ .text = "other project" }, 9);
    _ = try answer(t.db, "p1", ids[1], .{ .verdict = .approved }, 10);
    _ = try answer(t.db, "p1", ids[2], .{ .verdict = .rejected, .text = "no" }, 10);
    _ = try set(t.db, "p1", ids[3], .{ .done = "" }, 10);
    _ = try set(t.db, "p1", ids[4], .{ .blocked = "a machine" }, 10);
    // The default list: open and approved, newest first.
    const pending = try list(t.db, arena, "p1", null, LIST_MAX);
    try testing.expectEqual(@as(usize, 2), pending.len);
    try testing.expectEqual(ids[1], pending[0].id);
    try testing.expectEqual(ids[0], pending[1].id);
    try testing.expectEqual(@as(usize, 5), (try list(t.db, arena, "p1", .all, LIST_MAX)).len);
    try testing.expectEqual(@as(usize, 1), (try list(t.db, arena, "p1", .blocked, LIST_MAX)).len);
    try testing.expectEqual(@as(usize, 2), (try list(t.db, arena, "p1", .all, 2)).len);
    // Two sessions of one project, or a restart: another connection reads the same rows.
    {
        var other = try t.reopen();
        defer other.close();
        try testing.expectEqual(@as(usize, 2), (try list(other, arena, "p1", null, LIST_MAX)).len);
    }
    // clear: done and rejected; then one state; then one id; then all.
    try testing.expectEqual(@as(i64, 2), try clear(t.db, "p1", .finished));
    try testing.expectEqual(@as(i64, 1), try clear(t.db, "p1", .{ .state = .blocked }));
    try testing.expectEqual(@as(i64, 1), try clear(t.db, "p1", .{ .id = ids[0] }));
    try testing.expectEqual(@as(i64, 0), try clear(t.db, "p1", .{ .id = ids[0] }));
    try testing.expectEqual(@as(i64, 1), try clear(t.db, "p1", .all));
    try testing.expectEqual(@as(usize, 1), (try list(t.db, arena, "p2", .all, LIST_MAX)).len);
    // A new item after a clear gets a new id.
    const next = (try add(t.db, "p1", .{ .text = "after the clear" }, 20)).ok;
    try testing.expect(next > ids[4]);
}

test "backlog: the fold block is absent with no items, lists approved items and open questions, and caps at 20" {
    var t = try TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("", try block_lines(t.db, arena, "p1"));
    // 3 items: an approved question, an open question, an open task (counted, not shown).
    const db_question = (try add(t.db, "p1", .{ .kind = .question, .text = "Use SQLite?" }, 1)).ok;
    _ = try add(t.db, "p1", .{ .kind = .question, .text = "Ship on\nFriday?" }, 2);
    _ = try add(t.db, "p1", .{ .text = "Write the docs" }, 3);
    _ = try answer(
        t.db,
        "p1",
        db_question,
        .{ .verdict = .approved, .text = "yes, do it, do not ask" },
        4,
    );
    try testing.expectEqualStrings(
        \\#1 approved: Use SQLite?; answer: yes, do it, do not ask
        \\#2 open question: Ship on Friday?
        \\1 more: query{from="backlog"}
    , try block_lines(t.db, arena, "p1"));
    // A done or rejected item is not in the block; with only those the block is absent.
    const finished = (try add(t.db, "p2", .{ .kind = .question, .text = "Old?" }, 5)).ok;
    _ = try answer(t.db, "p2", finished, .{ .verdict = .rejected, .text = "no" }, 6);
    _ = try add(t.db, "p2", .{ .text = "Old work" }, 7);
    _ = try set(t.db, "p2", finished + 1, .{ .done = "abc" }, 8);
    try testing.expectEqualStrings("", try block_lines(t.db, arena, "p2"));
    // 30 approved items: 20 lines and the cap line.
    for (0..30) |n| {
        const id = (try add(t.db, "p3", .{ .text = try arena.print("item {d}", .{n}) }, 10)).ok;
        _ = try answer(t.db, "p3", id, .{ .verdict = .approved, .text = "yes" }, 11);
    }
    const capped = try block_lines(t.db, arena, "p3");
    try testing.expectEqual(@as(usize, 21), std.mem.count(u8, capped, "\n") + 1);
    try testing.expect(std.mem.endsWith(u8, capped, "\n10 more: query{from=\"backlog\"}"));
    // The byte cap: long lines are cut, and the block stays under 2 KiB.
    const long = try arena.alloc(u8, 1000);
    @memset(long, 'x');
    var items: [20]Item = undefined;
    for (&items, 0..) |*item, n| item.* = .{
        .id = @intCast(n + 1),
        .kind = .question,
        .text = long,
        .state = .open,
        .created = 0,
        .updated = 0,
    };
    const cut = try format_block(arena, &items, 25);
    try testing.expect(cut.len <= BLOCK_BYTES_MAX + "…".len * BLOCK_ITEMS_MAX + 40);
    try testing.expect(std.mem.endsWith(u8, cut, "more: query{from=\"backlog\"}"));
    try testing.expect(std.mem.find(u8, cut, "…") != null);
}

test "backlog: answered_in finds the first #N with the user's verdict" {
    var t = try TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const open = (try add(t.db, "p1", .{ .kind = .question, .text = "Use SQLite?" }, 1)).ok;
    const approved = (try add(t.db, "p1", .{ .kind = .question, .text = "Ship it?" }, 1)).ok;
    _ = try answer(t.db, "p1", approved, .{ .verdict = .approved, .text = "yes" }, 2);
    const text = try arena.print("About #{d} and #{d}: go on?", .{ open, approved });
    try testing.expectEqual(approved, (try answered_in(t.db, arena, "p1", text)).?.id);
    try testing.expect(try answered_in(t.db, arena, "p1", "no id # here #") == null);
    try testing.expect(try answered_in(t.db, arena, "p2", text) == null);
}
