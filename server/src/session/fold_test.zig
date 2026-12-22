//! Tests of the WAL fold: the rows after a fold are the rows before it.

const std = @import("std");
const testing = std.testing;
const fold = @import("fold.zig");
const session = @import("session.zig");
const sqlite = @import("../store/sqlite.zig");
const store = @import("../store/store.zig");

const ROWS = 300;

pub const Fixture = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    root: []const u8 = "",

    pub fn init(fixture: *Fixture) !void {
        fixture.* = .{ .tmp = testing.tmpDir(.{}), .arena_state = .init(testing.allocator) };
        fixture.root = try fixture.tmp.dir.realPathFileAlloc(
            testing.io,
            ".",
            fixture.arena_state.allocator(),
        );
    }

    pub fn deinit(fixture: *Fixture) void {
        fixture.arena_state.deinit();
        fixture.tmp.cleanup();
    }

    pub fn killed_run(fixture: *Fixture, id: []const u8) ![:0]const u8 {
        return write_killed_run(fixture.arena_state.allocator(), fixture.root, id);
    }

    pub fn disk(fixture: *Fixture, path: []const u8) store.DbDiskBytes {
        return store.db_disk_bytes(testing.io, fixture.arena_state.allocator(), path);
    }
};

/// The files that a killed runner leaves: `ROWS` rows that only the WAL has.
pub fn write_killed_run(arena: std.mem.Allocator, root: []const u8, id: []const u8) ![:0]const u8 {
    const io = testing.io;
    const cwd = std.Io.Dir.cwd();
    const live = try arena.printSentinel("{s}/live-{s}/session.db", .{ root, id }, 0);
    const path = try session.run_db_path(arena, root, id);
    try cwd.createDirPath(io, std.fs.path.dirname(path).?);
    try cwd.createDirPath(io, std.fs.path.dirname(live).?);
    var db: sqlite.Db = try .open(live, .read_write_create);
    defer db.close();
    try db.exec("PRAGMA journal_mode = WAL; PRAGMA wal_autocheckpoint = 0");
    try db.exec("CREATE TABLE event (seq INTEGER PRIMARY KEY, data TEXT NOT NULL)");
    try insert_rows(db, 1, ROWS);
    // The WAL keeps each version of a page, so a fold gives space back.
    try db.exec("UPDATE event SET data = replace(data, '0', 'x')");
    try db.exec("UPDATE event SET data = replace(data, 'x', '0')");
    try cwd.copyFile(live, cwd, path, io, .{});
    const live_wal = try arena.print("{s}-wal", .{live});
    const path_wal = try arena.print("{s}-wal", .{path});
    try cwd.copyFile(live_wal, cwd, path_wal, io, .{});
    const bytes = store.db_disk_bytes(io, arena, path);
    try testing.expect(bytes.main <= 4096);
    try testing.expect(bytes.wal > ROWS * 500);
    return path;
}

fn insert_rows(db: sqlite.Db, first: u32, count: u32) !void {
    var buffer: [256]u8 = undefined;
    const sql = try std.mem.printSentinel(
        &buffer,
        "WITH RECURSIVE n(i) AS (VALUES({d}) UNION ALL SELECT i + 1 FROM n WHERE i < {d}) " ++
            "INSERT INTO event SELECT i, printf('%0500d', i) FROM n",
        .{ first, first + count - 1 },
        0,
    );
    try db.exec(sql);
}

/// The rows as a digest; the database alone gives them when `path` has no WAL.
fn expect_rows(path: [:0]const u8, count: i64) !void {
    var db: sqlite.Db = try .open(path, .read_write);
    defer db.close();
    try expect_rows_of(db, count);
}

fn expect_rows_of(db: sqlite.Db, count: i64) !void {
    var statement = try db.prepare(
        "SELECT count(*), sum(seq), sum(data = printf('%0500d', seq)) FROM event",
    );
    defer statement.finalize();
    try testing.expect(try statement.step());
    try testing.expectEqual(count, statement.column_int(0));
    try testing.expectEqual(@divExact(count * (count + 1), 2), statement.column_int(1));
    try testing.expectEqual(count, statement.column_int(2));
}

test "session fold: rows that only the WAL has go into the database" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const path = try fixture.killed_run("r_1");
    const report = try fold.fold_folder(testing.allocator, testing.io, fixture.root, .runs, .{});
    try testing.expectEqual(@as(u32, 1), report.folded);
    try testing.expectEqual(@as(u32, 0), report.left);
    const after = fixture.disk(path);
    try testing.expectEqual(@as(u64, 0), after.wal);
    try testing.expectEqual(after.total(), report.bytes_after);
    try testing.expect(report.reclaimed() > ROWS * 500);
    // The copy of the database file alone has every row.
    const alone = try fixture.arena_state.allocator().printSentinel("{s}-alone", .{path}, 0);
    const cwd = std.Io.Dir.cwd();
    try cwd.copyFile(path, cwd, alone, testing.io, .{});
    try expect_rows(alone, ROWS);
    const again = try fold.fold_folder(testing.allocator, testing.io, fixture.root, .runs, .{});
    try testing.expectEqual(fold.Report{}, again);
}

test "session fold: a second reader keeps its rows and the WAL; the next fold ends the work" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const path = try fixture.killed_run("r_1");
    {
        var reader: sqlite.Db = try .open(path, .read_write);
        defer reader.close();
        try reader.exec("BEGIN");
        try expect_rows_of(reader, ROWS);
        {
            var writer: sqlite.Db = try .open(path, .read_write);
            defer writer.close();
            try insert_rows(writer, ROWS + 1, ROWS);
        }
        const result = try fold.fold_file(testing.allocator, testing.io, path);
        try testing.expectEqual(fold.Outcome.busy, result.outcome);
        try testing.expect(fixture.disk(path).wal > 0);
        try expect_rows_of(reader, ROWS);
        try reader.exec("COMMIT");
        try expect_rows_of(reader, 2 * ROWS);
    }
    _ = try fold.fold_file(testing.allocator, testing.io, path);
    try testing.expectEqual(@as(u64, 0), fixture.disk(path).wal);
    try expect_rows(path, 2 * ROWS);
}

test "session fold: a held writer lock and an empty database file keep the WAL" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const path = try fixture.killed_run("r_1");
    const gpa = testing.allocator;
    const before = fixture.disk(path);
    {
        var held = try session.lock.WriterLock.acquire(testing.allocator, testing.io, path);
        defer held.release();
        const report = try fold.fold_folder(gpa, testing.io, fixture.root, .runs, .{});
        try testing.expectEqual(fold.Report{ .live = 1 }, report);
        try testing.expectEqual(before, fixture.disk(path));
    }
    // SQLite deletes the WAL of an empty database file at the open: the fold does not open it.
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = "" });
    const result = try fold.fold_file(testing.allocator, testing.io, path);
    try testing.expectEqual(fold.Outcome.failed, result.outcome);
    try testing.expectEqual(before.wal, fixture.disk(path).wal);
}

test "session fold: a round stops at its limits and tells what is left" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    for ([_][]const u8{ "r_1", "r_2", "r_3" }) |id| _ = try fixture.killed_run(id);
    const gpa = testing.allocator;
    const one = try fold.fold_folder(gpa, testing.io, fixture.root, .runs, .{ .databases_max = 1 });
    try testing.expectEqual(@as(u32, 1), one.folded);
    try testing.expectEqual(@as(u32, 2), one.left);
    const two = try fold.fold_folder(gpa, testing.io, fixture.root, .runs, .{ .wal_bytes_max = 1 });
    try testing.expectEqual(@as(u32, 1), two.folded);
    try testing.expectEqual(@as(u32, 1), two.left);
}

test "session fold: the close of a writer folds the WAL while a reader has the file open" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const path = try session.db_path(fixture.arena_state.allocator(), fixture.root, "s_1");
    var writer = try session.Writer.open(testing.allocator, testing.io, path, "s_1", 1);
    var reader: sqlite.Db = try .open(path, .read_write);
    defer reader.close();
    try reader.exec("SELECT count(*) FROM meta");
    try testing.expect(fixture.disk(path).wal > 0);
    writer.close();
    try testing.expectEqual(@as(u64, 0), fixture.disk(path).wal);
}
