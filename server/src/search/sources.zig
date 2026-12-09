//! What the search index holds of the plans and the subagents, brought level before a query:
//! the entries and decisions of this project's plans (planner.db), and the final reports of
//! the project's subagent runs (project.db). The lesson store keeps the lesson units level.
//!
//! Each sync reads only the rows after its mark: where the last scan stopped, kept as JSON
//! in project.db's kv. A missing mark (or another planner.db) means a full scan.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const search = @import("search.zig");
const sqlite = @import("../store/sqlite.zig");
const project = @import("../platform/project.zig");
const planner = @import("../subagent/planner.zig");

const Db = sqlite.Db;
const Index = search.Index;
pub const Error = search.Error;

/// The rows one sync reads at most from one table.
pub const ROWS_MAX: u32 = 1 << 20;
/// A report longer than this is not indexed.
pub const REPORT_BYTES_MAX = 1 << 20;
/// The bytes of a report title's task line.
const TASK_TITLE_MAX = 120;
/// The folders a filter remembers; past this, each check resolves again.
const FOLDERS_MAX = 256;
/// The kv keys of the marks.
const PLANS_KEY = "search.plans";
const REPORTS_KEY = "search.reports";
/// The rows of one order key that a mark lists. Past this, the others are read again at the
/// next sync, and their unit stamps skip them.
const MARK_IDS_MAX = 64;

/// What one sync did: the units written and the rows read.
pub const Synced = struct { written: u32 = 0, scanned: u32 = 0 };

/// Where the last plan scan stopped. An entry never changes, so a new one has a higher id. A
/// decision's `updated` grows at each change (max(updated + 1, now)), so a new or changed
/// decision sorts after (updated, the ids at updated). The last entry and decision with their
/// creation times tell whether planner.db is still the same file.
const PlanMark = struct {
    entry: i64 = 0,
    entry_created: i64 = 0,
    decision: i64 = 0,
    decision_created: i64 = 0,
    updated: i64 = 0,
    updated_ids: []const i64 = &.{},
};

/// Where the last report scan stopped: a run that ends (again) gets a newer `ended`. A row
/// write that failed and was retried later keeps its older `ended`: the tally of the rows up to
/// the mark tells it.
const ReportMark = struct {
    ended: i64 = 0,
    ended_ids: []const []const u8 = &.{},
    tally: Tally = .{},
};

/// The run rows with 0 < ended < a mark (a row at the mark is read by the mark's ids), and a
/// checksum of their `ended` (each value below TALLY_MODULUS: no overflow below 2^32 rows).
const Tally = struct { count: i64 = 0, sum: i64 = 0 };
const TALLY_MODULUS = 2147483647;

fn ended_tally(db: Db, ended: i64) Error!Tally {
    var statement = try db.prepare(
        "SELECT count(*), coalesce(sum(ended % " ++ std.fmt.comptimePrint(
            "{d}",
            .{TALLY_MODULUS},
        ) ++ "), 0) FROM run WHERE ended > 0 AND ended < ?1",
    );
    defer statement.finalize();
    try statement.bind_int(1, ended);
    if (!try statement.step()) return .{};
    return .{ .count = statement.column_int(0), .sum = statement.column_int(1) };
}

/// The mark at `key`; the zero mark (a full scan) when there is none or it is no mark.
fn mark_get(comptime Mark: type, arena: Allocator, db: Db, key: []const u8) Error!Mark {
    var statement = try db.prepare("SELECT value FROM kv WHERE key = ?1");
    defer statement.finalize();
    try statement.bind_text(1, key);
    if (!try statement.step()) return .{};
    return std.json.parseFromSliceLeaky(
        Mark,
        arena,
        statement.column_text(0),
        .{ .allocate = .alloc_always, .ignore_unknown_fields = true },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{},
    };
}

fn mark_put(comptime Mark: type, arena: Allocator, db: Db, key: []const u8, mark: Mark) Error!void {
    var statement = try db.prepare("INSERT OR REPLACE INTO kv (key, value) VALUES (?1, ?2)");
    defer statement.finalize();
    try statement.bind_text(1, key);
    try statement.bind_text(2, try std.json.Stringify.valueAlloc(arena, mark, .{}));
    _ = try statement.step();
}

/// planner.db is the file of `mark`: no AUTOINCREMENT sequence went back, and each marked row,
/// while it exists, has its marked creation time.
fn same_planner(planner_db: Db, mark: PlanMark) Error!bool {
    if (!try same_row(planner_db, "entry", mark.entry, mark.entry_created)) return false;
    return same_row(planner_db, "decision", mark.decision, mark.decision_created);
}

fn same_row(planner_db: Db, comptime table: []const u8, id: i64, created: i64) Error!bool {
    if (id == 0) return true;
    {
        var statement = try planner_db.prepare(
            "SELECT seq FROM sqlite_sequence WHERE name = '" ++ table ++ "'",
        );
        defer statement.finalize();
        const sequence = if (try statement.step()) statement.column_int(0) else 0;
        if (sequence < id) return false;
    }
    var statement = try planner_db.prepare("SELECT created FROM " ++ table ++ " WHERE id = ?1");
    defer statement.finalize();
    try statement.bind_int(1, id);
    if (!try statement.step()) return true;
    return statement.column_int(0) == created;
}

/// The unit has this stamp in the index already.
fn indexed(
    scratch: Allocator,
    index: Index,
    source: search.Source,
    unit: []const u8,
    stamp: []const u8,
) Error!bool {
    const old = try search.unit_stamp(scratch, index, source, unit) orelse return false;
    return std.mem.eql(u8, old, stamp);
}

/// Tells whether a plan's folder belongs to the project; one resolve per folder.
pub const ProjectFilter = struct {
    gpa: Allocator,
    io: std.Io,
    id: [project.ID_LEN]u8,
    /// Folder (owned) to its answer.
    seen: std.StringHashMapUnmanaged(bool) = .empty,

    pub fn init(gpa: Allocator, io: std.Io, id: [project.ID_LEN]u8) ProjectFilter {
        return .{ .gpa = gpa, .io = io, .id = id };
    }

    pub fn deinit(filter: *ProjectFilter) void {
        var keys = filter.seen.keyIterator();
        while (keys.next()) |key| filter.gpa.free(key.*);
        filter.seen.deinit(filter.gpa);
        filter.* = undefined;
    }

    fn same(filter: *ProjectFilter, folder: []const u8) Allocator.Error!bool {
        if (folder.len == 0) return false;
        if (filter.seen.get(folder)) |answer| return answer;
        const answer = if (project.resolve(filter.gpa, filter.io, folder, false)) |resolved| blk: {
            var owned = resolved;
            defer owned.deinit(filter.gpa);
            break :blk std.mem.eql(u8, &owned.id, &filter.id);
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => false,
        };
        if (filter.seen.count() < FOLDERS_MAX) {
            const key = try filter.gpa.dupe(u8, folder);
            errdefer filter.gpa.free(key);
            try filter.seen.put(filter.gpa, key, answer);
        }
        return answer;
    }
};

/// Indexes the entries (task, report, review, fix) and decisions of the project's plans that
/// came after the mark. An entry never changes, so each is indexed once (its stamp is its
/// creation time); a decision again when its `updated` changes. A deleted plan's units stay:
/// they are found after their plan ended.
pub fn sync_plans(
    gpa: Allocator,
    index: Index,
    planner_db: Db,
    filter: *ProjectFilter,
) Error!Synced {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var mark = try mark_get(PlanMark, arena, index.db, PLANS_KEY);
    if (!try same_planner(planner_db, mark)) mark = .{};
    var at_ids: std.ArrayList(i64) = try .initCapacity(arena, MARK_IDS_MAX);
    at_ids.appendSliceAssumeCapacity(mark.updated_ids[0..@min(mark.updated_ids.len, MARK_IDS_MAX)]);
    var row_state: std.heap.ArenaAllocator = .init(gpa);
    defer row_state.deinit();
    const row = row_state.allocator();
    var synced: Synced = .{};
    {
        var statement = try planner_db.prepare(
            "SELECT e.id, e.plan, e.n, e.kind, e.verdict, e.body, p.title, p.cwd, e.created " ++
                "FROM entry e JOIN plan p ON p.id = e.plan WHERE e.id > ?1 ORDER BY e.id LIMIT ?2",
        );
        defer statement.finalize();
        try statement.bind_int(1, mark.entry);
        try statement.bind_int(2, ROWS_MAX);
        while (try statement.step()) {
            _ = row_state.reset(.retain_capacity);
            synced.scanned += 1;
            const id = statement.column_int(0);
            mark.entry = id;
            mark.entry_created = statement.column_int(8);
            const unit = try row.print("{d}", .{id});
            const stamp = try row.print("{d}", .{mark.entry_created});
            if (try indexed(row, index, .plans, unit, stamp)) continue;
            if (!try filter.same(statement.column_text(7))) continue;
            const plan = statement.column_int(1);
            const n = statement.column_int(2);
            const kind = std.enums.fromInt(planner.EntryKind, statement.column_int(3)) orelse .task;
            const verdict: []const u8 = switch (std.enums.fromInt(
                planner.Verdict,
                statement.column_int(4),
            ) orelse .none) {
                .none => "",
                .approve => " approve",
                .changes => " changes",
            };
            const title = try row.print(
                "{s}: step {d} {t}{s}",
                .{ statement.column_text(6), n, kind, verdict },
            );
            const path = try row.print("plan {d} step {d} entry {d}", .{ plan, n, id });
            const docs = try search.chunk_lines(
                row,
                statement.column_text(5),
                path,
                title,
                search.CHUNK_LINES,
            );
            try search.unit_put(gpa, index, .plans, unit, stamp, docs);
            synced.written += 1;
        }
    }
    var statement = try planner_db.prepare(
        "SELECT d.id, d.plan, d.n, d.what, d.why, d.evidence, d.result, d.updated, p.title, " ++
            "p.cwd, d.created FROM decision d JOIN plan p ON p.id = d.plan WHERE d.updated > ?1 " ++
            "OR (d.updated = ?1 AND d.id NOT IN (SELECT value FROM json_each(?2))) ORDER BY " ++
            "d.updated, d.id LIMIT ?3",
    );
    defer statement.finalize();
    try statement.bind_int(1, mark.updated);
    try statement.bind_text(2, try std.json.Stringify.valueAlloc(arena, at_ids.items, .{}));
    try statement.bind_int(3, ROWS_MAX);
    while (try statement.step()) {
        _ = row_state.reset(.retain_capacity);
        synced.scanned += 1;
        const id = statement.column_int(0);
        const updated = statement.column_int(7);
        if (updated != mark.updated) {
            mark.updated = updated;
            at_ids.clearRetainingCapacity();
        }
        if (at_ids.items.len < MARK_IDS_MAX) at_ids.appendAssumeCapacity(id);
        if (id > mark.decision) {
            mark.decision = id;
            mark.decision_created = statement.column_int(10);
        }
        const unit = try row.print("d{d}", .{id});
        const stamp = try row.print("{d}", .{updated});
        if (try indexed(row, index, .plans, unit, stamp)) continue;
        if (!try filter.same(statement.column_text(9))) continue;
        const plan = statement.column_int(1);
        const n = statement.column_int(2);
        const what = statement.column_text(3);
        const title = try row.print(
            "{s}: decision D{d}: {s}",
            .{ statement.column_text(8), id, what },
        );
        const path = if (n > 0)
            try row.print("plan {d} step {d} decision {d}", .{ plan, n, id })
        else
            try row.print("plan {d} decision {d}", .{ plan, id });
        const result = statement.column_text(6);
        const body = try row.print("{s}\nwhy: {s}\nevidence: {s}\nresult: {s}", .{
            what,
            statement.column_text(4),
            statement.column_text(5),
            if (result.len > 0) result else "(not yet)",
        });
        try search.unit_put(
            gpa,
            index,
            .plans,
            unit,
            stamp,
            try search.chunk_lines(row, body, path, title, search.CHUNK_LINES),
        );
        synced.written += 1;
    }
    mark.updated_ids = at_ids.items;
    if (synced.scanned > 0) try mark_put(PlanMark, arena, index.db, PLANS_KEY, mark);
    return synced;
}

/// Indexes the final reports of the project's subagent runs (the run rows of `index.db`) that
/// ended after the mark; a run that ends again (a resume) is indexed again.
pub fn sync_reports(gpa: Allocator, index: Index) Error!Synced {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var mark = try mark_get(ReportMark, arena, index.db, REPORTS_KEY);
    // A row written late ended before the mark: this sync reads every row again, and the unit
    // stamps skip the indexed ones.
    const marked_tally = mark.tally;
    if (mark.ended > 0 and !std.meta.eql(
        try ended_tally(index.db, mark.ended),
        marked_tally,
    )) mark = .{};
    var at_ids: std.ArrayList([]const u8) = try .initCapacity(arena, MARK_IDS_MAX);
    at_ids.appendSliceAssumeCapacity(mark.ended_ids[0..@min(mark.ended_ids.len, MARK_IDS_MAX)]);
    var synced: Synced = .{};
    // The runs to index first, then their reports: no read stays open across the writes.
    const Due = struct { id: []const u8, stamp: []const u8 };
    var due: std.ArrayList(Due) = .empty;
    {
        var statement = try index.db.prepare(
            "SELECT id, ended FROM run WHERE answer != '' AND length(answer) <= ?1 AND (ended > " ++
                "?2 OR (ended = ?2 AND id NOT IN (SELECT value FROM json_each(?3)))) ORDER BY " ++
                "ended, id LIMIT ?4",
        );
        defer statement.finalize();
        try statement.bind_int(1, REPORT_BYTES_MAX);
        try statement.bind_int(2, mark.ended);
        try statement.bind_text(3, try std.json.Stringify.valueAlloc(arena, at_ids.items, .{}));
        try statement.bind_int(4, ROWS_MAX);
        while (try statement.step()) {
            synced.scanned += 1;
            const id = try arena.dupe(u8, statement.column_text(0));
            const ended = statement.column_int(1);
            if (ended != mark.ended) {
                mark.ended = ended;
                at_ids.clearRetainingCapacity();
            }
            if (at_ids.items.len < MARK_IDS_MAX) at_ids.appendAssumeCapacity(id);
            const stamp = try arena.print("{d}", .{ended});
            if (try indexed(arena, index, .reports, id, stamp)) continue;
            try due.append(arena, .{ .id = id, .stamp = stamp });
        }
    }
    mark.ended_ids = at_ids.items;
    var row_state: std.heap.ArenaAllocator = .init(gpa);
    defer row_state.deinit();
    const row = row_state.allocator();
    var statement = try index.db.prepare(
        "SELECT answer, coalesce(json_extract(data, '$.task'), '') FROM run WHERE id = ?1",
    );
    defer statement.finalize();
    for (due.items) |run| {
        _ = row_state.reset(.retain_capacity);
        statement.reset();
        try statement.bind_text(1, run.id);
        if (!try statement.step()) continue;
        const answer = try row.dupe(u8, statement.column_text(0));
        const title = try row.print(
            "report {s}: {s}",
            .{ run.id, task_line(statement.column_text(1)) },
        );
        const path = try row.print("run {s}", .{run.id});
        // The statement stays open no longer than the read: reset before the write.
        statement.reset();
        try search.unit_put(
            gpa,
            index,
            .reports,
            run.id,
            run.stamp,
            try search.chunk_lines(row, answer, path, title, search.CHUNK_LINES),
        );
        synced.written += 1;
    }
    mark.tally = try ended_tally(index.db, mark.ended);
    if (synced.scanned > 0 or !std.meta.eql(mark.tally, marked_tally)) try mark_put(
        ReportMark,
        arena,
        index.db,
        REPORTS_KEY,
        mark,
    );
    return synced;
}

/// The first line of a task, trimmed and cut for a title.
fn task_line(task: []const u8) []const u8 {
    var line = std.mem.trim(u8, task, " \t\r\n");
    if (std.mem.findScalar(u8, line, '\n')) |end| line = line[0..end];
    if (line.len <= TASK_TITLE_MAX) return line;
    var end: usize = TASK_TITLE_MAX;
    while (end > 0 and (line[end] & 0xc0) == 0x80) end -= 1;
    assert(end <= TASK_TITLE_MAX);
    return line[0..end];
}

const testing = std.testing;
const store = @import("../store/store.zig");

fn open(kind: store.Kind) !Db {
    var refusal: store.Refusal = .{};
    return store.open(kind, ":memory:", .read_write, &refusal);
}

test "search sources: the entries and decisions of this project's plans are indexed once" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, ".git");
    const folder = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(folder);
    var resolved = try project.resolve(testing.allocator, testing.io, folder, true);
    defer resolved.deinit(testing.allocator);
    var db = try open(.project);
    defer db.close();
    var plans = try open(.planner);
    defer plans.close();
    const index = try search.prepare(testing.allocator, db);
    const insert_plans = try testing.allocator.printSentinel(
        \\INSERT INTO plan (id, cwd, title, created, updated) VALUES (1, '{s}', 'Index plan', 1, 1), (2, '/no/such/folder', 'Other', 1, 1);
        \\INSERT INTO entry (plan, n, kind, verdict, body, author, created) VALUES (1, 2, 2, 1, 'the quokka review', 'w', 1), (2, 1, 0, 0, 'quokka elsewhere', 'w', 1);
        \\INSERT INTO decision (plan, n, what, why, evidence, author, created, updated) VALUES (1, 0, 'Use quokkas', 'they help', 'a test', 'w', 1, 5);
    , .{folder}, 0);
    defer testing.allocator.free(insert_plans);
    try plans.exec(insert_plans);
    var filter: ProjectFilter = .init(testing.allocator, testing.io, resolved.id);
    defer filter.deinit();
    // The other project's entry is read and left out.
    try testing.expectEqual(
        Synced{ .written = 2, .scanned = 3 },
        try sync_plans(testing.allocator, index, plans, &filter),
    );
    // Nothing changed: no row is read again.
    try testing.expectEqual(Synced{}, try sync_plans(testing.allocator, index, plans, &filter));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const hits = try search.query(
        arena.allocator(),
        index,
        .{ .text = "quokka", .in = .initMany(&.{.plans}) },
    );
    try testing.expectEqual(2, hits.len);
    var entry_seen = false;
    var decision_seen = false;
    for (hits) |hit| {
        if (std.mem.eql(u8, hit.path, "plan 1 step 2 entry 1")) {
            entry_seen = true;
            try testing.expectEqualStrings("Index plan: step 2 review approve", hit.title);
        }
        if (std.mem.eql(u8, hit.path, "plan 1 decision 1")) {
            decision_seen = true;
            try testing.expectEqualStrings("Index plan: decision D1: Use quokkas", hit.title);
        }
    }
    try testing.expect(entry_seen);
    try testing.expect(decision_seen);
    // A decision whose result changed is indexed again.
    try plans.exec("UPDATE decision SET result = 'it held', updated = 6");
    try testing.expectEqual(
        Synced{ .written = 1, .scanned = 1 },
        try sync_plans(testing.allocator, index, plans, &filter),
    );
    const result_hits = try search.query(
        arena.allocator(),
        index,
        .{ .text = "held", .in = .initMany(&.{.plans}) },
    );
    try testing.expectEqual(1, result_hits.len);
    // A new entry and a decision with the marked `updated` are the only rows read.
    try plans.exec(
        \\INSERT INTO entry (plan, n, kind, verdict, body, author, created) VALUES (1, 3, 0, 0, 'a wombat task', 'w', 2);
        \\INSERT INTO decision (plan, n, what, why, evidence, author, created, updated) VALUES (1, 0, 'Keep wombats', 'they dig', 'a test', 'w', 6, 6);
    );
    try testing.expectEqual(
        Synced{ .written = 2, .scanned = 2 },
        try sync_plans(testing.allocator, index, plans, &filter),
    );
    try testing.expectEqual(Synced{}, try sync_plans(testing.allocator, index, plans, &filter));
}

test "search sources: another planner.db is scanned whole" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, ".git");
    const folder = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(folder);
    var resolved = try project.resolve(testing.allocator, testing.io, folder, true);
    defer resolved.deinit(testing.allocator);
    var db = try open(.project);
    defer db.close();
    const index = try search.prepare(testing.allocator, db);
    var filter: ProjectFilter = .init(testing.allocator, testing.io, resolved.id);
    defer filter.deinit();
    const insert = try testing.allocator.printSentinel(
        \\INSERT INTO plan (id, cwd, title, created, updated) VALUES (1, '{s}', 'Index plan', 1, 1);
        \\INSERT INTO entry (plan, n, kind, verdict, body, author, created) VALUES (1, 1, 0, 0, 'the quokka task', 'w', 1);
    , .{folder}, 0);
    defer testing.allocator.free(insert);
    var first = try open(.planner);
    defer first.close();
    try first.exec(insert);
    try testing.expectEqual(
        Synced{ .written = 1, .scanned = 1 },
        try sync_plans(testing.allocator, index, first, &filter),
    );
    // The same ids in a new file: its entry has another creation time, so the mark is not
    // this file's.
    var second = try open(.planner);
    defer second.close();
    try second.exec(insert);
    try second.exec("UPDATE entry SET body = 'the wombat task', created = 9");
    try testing.expectEqual(
        Synced{ .written = 1, .scanned = 1 },
        try sync_plans(testing.allocator, index, second, &filter),
    );
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(
        1,
        (try search.query(arena.allocator(), index, .{ .text = "wombat" })).len,
    );
}

test "search sources: a run's report is indexed, and again when the run ends again" {
    var db = try open(.project);
    defer db.close();
    const index = try search.prepare(testing.allocator, db);
    try db.exec(
        \\INSERT INTO run (id, parent, state, created, ended, data, answer) VALUES
        \\ ('yw_1', 'sup:s', 'done', 1, 10, '{"task":"  Port the index\nmore lines"}', 'The quokka report.'),
        \\ ('yw_2', 'sup:s', 'running', 2, 0, '{}', '')
    );
    try testing.expectEqual(
        Synced{ .written = 1, .scanned = 1 },
        try sync_reports(testing.allocator, index),
    );
    // Nothing ended since: no row is read again.
    try testing.expectEqual(Synced{}, try sync_reports(testing.allocator, index));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const hits = try search.query(
        arena.allocator(),
        index,
        .{ .text = "quokka", .in = .initMany(&.{.reports}) },
    );
    try testing.expectEqual(1, hits.len);
    try testing.expectEqualStrings("run yw_1", hits[0].path);
    try testing.expectEqualStrings("report yw_1: Port the index", hits[0].title);
    try db.exec("UPDATE run SET ended = 20, answer = 'A wombat report.' WHERE id = 'yw_1'");
    try testing.expectEqual(
        Synced{ .written = 1, .scanned = 1 },
        try sync_reports(testing.allocator, index),
    );
    // A run that ends at the marked time is read; the marked one is not.
    try db.exec(
        "UPDATE run SET state = 'done', ended = 20, answer = 'An emu report.' WHERE id = 'yw_2'",
    );
    try testing.expectEqual(
        Synced{ .written = 1, .scanned = 1 },
        try sync_reports(testing.allocator, index),
    );
    try testing.expectEqual(Synced{}, try sync_reports(testing.allocator, index));
    // A row write that failed is retried later with its older ended time: the tally up to the
    // mark changed, so every row is read again and only the late one is written.
    try db.exec(
        "INSERT INTO run (id, parent, state, created, ended, data, answer) VALUES ('yw_3', " ++
            "'sup:s', 'done', 3, 15, '{}', 'A koala report.')",
    );
    try testing.expectEqual(
        Synced{ .written = 1, .scanned = 3 },
        try sync_reports(testing.allocator, index),
    );
    try testing.expectEqual(Synced{}, try sync_reports(testing.allocator, index));
    try testing.expectEqual(
        1,
        (try search.query(arena.allocator(), index, .{ .text = "koala" })).len,
    );
    try testing.expectEqual(
        0,
        (try search.query(arena.allocator(), index, .{ .text = "quokka" })).len,
    );
    try testing.expectEqual(
        1,
        (try search.query(arena.allocator(), index, .{ .text = "wombat" })).len,
    );
}
