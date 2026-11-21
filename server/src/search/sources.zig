//! What the search index holds of the plans and the workers, brought level before a query:
//! the entries and decisions of this project's plans (planner.db), and the final reports of
//! the project's worker runs (project.db). The lesson store keeps the lesson units level.

const std = @import("std");
const Allocator = std.mem.Allocator;
const search = @import("search.zig");
const sqlite = @import("../store/sqlite.zig");
const project = @import("../platform/project.zig");
const planner = @import("../workers/planner.zig");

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

/// Indexes the entries (task, report, review, fix) and decisions of the project's plans.
/// An entry never changes, so each is indexed once; a decision again when its `updated`
/// changes. A deleted plan's units stay: they are found after their plan ended. Returns the
/// units written.
pub fn sync_plans(gpa: Allocator, index: Index, planner_db: Db, filter: *ProjectFilter) Error!u32 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const have = try search.units(arena_state.allocator(), index, .plans);
    var row_state: std.heap.ArenaAllocator = .init(gpa);
    defer row_state.deinit();
    const row = row_state.allocator();
    var written: u32 = 0;
    {
        var statement = try planner_db.prepare("SELECT e.id, e.plan, e.n, e.kind, e.verdict, e.body, p.title, p.cwd FROM entry e JOIN plan p ON p.id = e.plan ORDER BY e.id LIMIT ?1");
        defer statement.finalize();
        try statement.bind_int(1, ROWS_MAX);
        while (try statement.step()) {
            _ = row_state.reset(.retain_capacity);
            const id = statement.column_int(0);
            const unit = try std.fmt.allocPrint(row, "{d}", .{id});
            if (have.contains(unit)) continue;
            if (!try filter.same(statement.column_text(7))) continue;
            const plan = statement.column_int(1);
            const n = statement.column_int(2);
            const kind = std.enums.fromInt(planner.EntryKind, statement.column_int(3)) orelse .task;
            const verdict: []const u8 = switch (std.enums.fromInt(planner.Verdict, statement.column_int(4)) orelse .none) {
                .none => "",
                .approve => " approve",
                .changes => " changes",
            };
            const title = try std.fmt.allocPrint(row, "{s}: step {d} {t}{s}", .{ statement.column_text(6), n, kind, verdict });
            const path = try std.fmt.allocPrint(row, "plan {d} step {d} entry {d}", .{ plan, n, id });
            const docs = try search.chunk_lines(row, statement.column_text(5), path, title, search.CHUNK_LINES);
            try search.unit_put(gpa, index, .plans, unit, "1", docs);
            written += 1;
        }
    }
    var statement = try planner_db.prepare("SELECT d.id, d.plan, d.n, d.what, d.why, d.evidence, d.result, d.updated, p.title, p.cwd FROM decision d JOIN plan p ON p.id = d.plan ORDER BY d.id LIMIT ?1");
    defer statement.finalize();
    try statement.bind_int(1, ROWS_MAX);
    while (try statement.step()) {
        _ = row_state.reset(.retain_capacity);
        const id = statement.column_int(0);
        const unit = try std.fmt.allocPrint(row, "d{d}", .{id});
        const stamp = try std.fmt.allocPrint(row, "{d}", .{statement.column_int(7)});
        if (have.get(unit)) |old| {
            if (std.mem.eql(u8, old, stamp)) continue;
        }
        if (!try filter.same(statement.column_text(9))) continue;
        const plan = statement.column_int(1);
        const n = statement.column_int(2);
        const what = statement.column_text(3);
        const title = try std.fmt.allocPrint(row, "{s}: decision D{d}: {s}", .{ statement.column_text(8), id, what });
        const path = if (n > 0)
            try std.fmt.allocPrint(row, "plan {d} step {d} decision {d}", .{ plan, n, id })
        else
            try std.fmt.allocPrint(row, "plan {d} decision {d}", .{ plan, id });
        const result = statement.column_text(6);
        const body = try std.fmt.allocPrint(row, "{s}\nwhy: {s}\nevidence: {s}\nresult: {s}", .{
            what,
            statement.column_text(4),
            statement.column_text(5),
            if (result.len > 0) result else "(not yet)",
        });
        try search.unit_put(gpa, index, .plans, unit, stamp, try search.chunk_lines(row, body, path, title, search.CHUNK_LINES));
        written += 1;
    }
    return written;
}

/// Indexes the final reports of the project's worker runs (the run rows of `index.db`); a
/// run that ends again (a resume) is indexed again. Returns the units written.
pub fn sync_reports(gpa: Allocator, index: Index) Error!u32 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const have = try search.units(arena, index, .reports);
    // The runs to index first, then their reports: no read stays open across the writes.
    const Due = struct { id: []const u8, stamp: []const u8 };
    var due: std.ArrayList(Due) = .empty;
    {
        var statement = try index.db.prepare("SELECT id, ended FROM run WHERE answer != '' AND length(answer) <= ?1 ORDER BY created, id LIMIT ?2");
        defer statement.finalize();
        try statement.bind_int(1, REPORT_BYTES_MAX);
        try statement.bind_int(2, ROWS_MAX);
        while (try statement.step()) {
            const id = statement.column_text(0);
            const stamp = try std.fmt.allocPrint(arena, "{d}", .{statement.column_int(1)});
            if (have.get(id)) |old| {
                if (std.mem.eql(u8, old, stamp)) continue;
            }
            try due.append(arena, .{ .id = try arena.dupe(u8, id), .stamp = stamp });
        }
    }
    var row_state: std.heap.ArenaAllocator = .init(gpa);
    defer row_state.deinit();
    const row = row_state.allocator();
    var statement = try index.db.prepare("SELECT answer, coalesce(json_extract(data, '$.task'), '') FROM run WHERE id = ?1");
    defer statement.finalize();
    for (due.items) |run| {
        _ = row_state.reset(.retain_capacity);
        statement.reset();
        try statement.bind_text(1, run.id);
        if (!try statement.step()) continue;
        const answer = try row.dupe(u8, statement.column_text(0));
        const title = try std.fmt.allocPrint(row, "report {s}: {s}", .{ run.id, task_line(statement.column_text(1)) });
        const path = try std.fmt.allocPrint(row, "run {s}", .{run.id});
        // The statement stays open no longer than the read: reset before the write.
        statement.reset();
        try search.unit_put(gpa, index, .reports, run.id, run.stamp, try search.chunk_lines(row, answer, path, title, search.CHUNK_LINES));
    }
    return @intCast(due.items.len);
}

/// The first line of a task, trimmed and cut for a title.
fn task_line(task: []const u8) []const u8 {
    var line = std.mem.trim(u8, task, " \t\r\n");
    if (std.mem.findScalar(u8, line, '\n')) |end| line = line[0..end];
    if (line.len <= TASK_TITLE_MAX) return line;
    var end: usize = TASK_TITLE_MAX;
    while (end > 0 and (line[end] & 0xc0) == 0x80) end -= 1;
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
    const insert_plans = try std.fmt.allocPrintSentinel(testing.allocator,
        \\INSERT INTO plan (id, cwd, title, created, updated) VALUES (1, '{s}', 'Index plan', 1, 1), (2, '/no/such/folder', 'Other', 1, 1);
        \\INSERT INTO entry (plan, n, kind, verdict, body, author, created) VALUES (1, 2, 2, 1, 'the quokka review', 'w', 1), (2, 1, 0, 0, 'quokka elsewhere', 'w', 1);
        \\INSERT INTO decision (plan, n, what, why, evidence, author, created, updated) VALUES (1, 0, 'Use quokkas', 'they help', 'a test', 'w', 1, 5);
    , .{folder}, 0);
    defer testing.allocator.free(insert_plans);
    try plans.exec(insert_plans);
    var filter: ProjectFilter = .init(testing.allocator, testing.io, resolved.id);
    defer filter.deinit();
    // The other project's entry is left out.
    try testing.expectEqual(2, try sync_plans(testing.allocator, index, plans, &filter));
    // Nothing changed: nothing is written again.
    try testing.expectEqual(0, try sync_plans(testing.allocator, index, plans, &filter));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const hits = try search.query(arena.allocator(), index, .{ .text = "quokka", .in = .initMany(&.{.plans}) });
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
    try testing.expectEqual(1, try sync_plans(testing.allocator, index, plans, &filter));
    const result_hits = try search.query(arena.allocator(), index, .{ .text = "held", .in = .initMany(&.{.plans}) });
    try testing.expectEqual(1, result_hits.len);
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
    try testing.expectEqual(1, try sync_reports(testing.allocator, index));
    try testing.expectEqual(0, try sync_reports(testing.allocator, index));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const hits = try search.query(arena.allocator(), index, .{ .text = "quokka", .in = .initMany(&.{.reports}) });
    try testing.expectEqual(1, hits.len);
    try testing.expectEqualStrings("run yw_1", hits[0].path);
    try testing.expectEqualStrings("report yw_1: Port the index", hits[0].title);
    try db.exec("UPDATE run SET ended = 20, answer = 'A wombat report.' WHERE id = 'yw_1'");
    try testing.expectEqual(1, try sync_reports(testing.allocator, index));
    try testing.expectEqual(0, (try search.query(arena.allocator(), index, .{ .text = "quokka" })).len);
    try testing.expectEqual(1, (try search.query(arena.allocator(), index, .{ .text = "wombat" })).len);
}
