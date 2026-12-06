//! The server uses the shared database opener and schema.
const std = @import("std");
const assert = std.debug.assert;
const shared = @import("state_db");
pub const schema = shared.schema;
pub const Db = shared.Db;
pub const Kind = shared.Kind;
pub const Mode = shared.Mode;
pub const OpenError = shared.OpenError;
pub const Refusal = shared.Refusal;
pub const BUSY_TIMEOUT_MS = shared.BUSY_TIMEOUT_MS;
pub const open = shared.open;
pub const open_with_timeout = shared.open_with_timeout;
pub const ensure = shared.ensure;

const testing = std.testing;

const TestDir = struct {
    tmp: testing.TmpDir,
    buffer: [256]u8 = undefined,

    fn init() TestDir {
        return .{ .tmp = testing.tmpDir(.{}) };
    }

    fn deinit(t: *TestDir) void {
        t.tmp.cleanup();
    }

    /// A path to `name` inside the folder, relative to the working directory.
    fn path(t: *TestDir, name: []const u8) [:0]const u8 {
        return std.mem.printSentinel(
            &t.buffer,
            ".zig-cache/tmp/{s}/{s}",
            .{ &t.tmp.sub_path, name },
            0,
        ) catch
            unreachable;
    }
};

/// Every schema row in rowid order equals the kind's objects in order, with the
/// AUTOINCREMENT bookkeeping table where SQLite makes it.
fn expect_schema_rows(db: Db, objects: []const schema.Object) !void {
    var statement = try db.prepare("SELECT name, sql FROM sqlite_schema WHERE sql IS NOT NULL " ++
        "AND name NOT LIKE 'sqlite_autoindex_%' ORDER BY rowid");
    defer statement.finalize();
    var sequence_seen = false;
    var index: usize = 0;
    while (try statement.step()) {
        const name = statement.column_text(0);
        if (std.mem.eql(u8, name, "sqlite_sequence")) {
            try testing.expect(!sequence_seen);
            try testing.expect(index > 0);
            try testing.expect(std.mem.find(u8, objects[index - 1].sql, "AUTOINCREMENT") != null);
            try testing.expectEqualStrings(
                "CREATE TABLE sqlite_sequence(name,seq)",
                statement.column_text(1),
            );
            sequence_seen = true;
            continue;
        }
        try testing.expect(index < objects.len);
        try testing.expectEqualStrings(objects[index].name, name);
        try testing.expectEqualStrings(objects[index].sql, statement.column_text(1));
        index += 1;
    }
    try testing.expectEqual(objects.len, index);
}

fn file_digest(path: []const u8) ![32]u8 {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        path,
        testing.allocator,
        .limited(1 << 24),
    );
    defer testing.allocator.free(bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return digest;
}

// no reference test: git grep -n 'RETURNING' a0301b53d -- 'src/*_test.odin'
test "store: a failed commit leaves the connection lock once" {
    var db = try Db.open(":memory:", .read_write_create);
    defer db.close();
    try db.exec("CREATE TABLE scratch (n INTEGER PRIMARY KEY)");
    var refusal: Refusal = .{};
    const object = schema.in_place.agent_message;
    {
        var active = try db.prepare("INSERT INTO scratch DEFAULT VALUES RETURNING n");
        defer active.finalize();
        try testing.expect(try active.step());
        try testing.expectError(error.Busy, ensure(db, object, &refusal));
    }
    try ensure(db, object, &refusal);
    var row = try db.prepare("INSERT INTO agent_message (at, data) VALUES (1, '{}') RETURNING n");
    defer row.finalize();
    try testing.expect(try row.step());
    try testing.expectEqual(1, row.column_int(0));
}

test "store: each schema creates on an empty folder at its version" {
    var dir: TestDir = .init();
    defer dir.deinit();
    inline for (comptime std.enums.values(Kind)) |kind| {
        const s = schema.of(kind);
        var refusal: Refusal = .{};
        var db = try open(kind, dir.path(@tagName(kind) ++ ".db"), .read_write, &refusal);
        defer db.close();
        try testing.expectEqual(s.version, try db.user_version());
        try expect_schema_rows(db, s.objects);
        if (kind == .ymir) {
            var count = try db.prepare("SELECT count(*) FROM kv");
            defer count.finalize();
            try testing.expect(try count.step());
            try testing.expectEqual(0, count.column_int(0));
        }

        var journal = try db.prepare("PRAGMA journal_mode");
        defer journal.finalize();
        _ = try journal.step();
        try testing.expectEqualStrings("wal", journal.column_text(0));
    }
}

test "store: a file at the known version opens again unchanged" {
    var dir: TestDir = .init();
    defer dir.deinit();
    const path = dir.path("project.db");
    var refusal: Refusal = .{};
    {
        var db = try open(.project, path, .read_write, &refusal);
        db.close();
    }
    const before = try file_digest(path);
    {
        var db = try open(.project, path, .read_write, &refusal);
        defer db.close();
        try expect_schema_rows(db, schema.of(.project).objects);
    }
    {
        var db = try open(.project, path, .read_only, &refusal);
        defer db.close();
        try testing.expectError(error.ReadOnly, db.exec("INSERT INTO kv VALUES ('a', 'b')"));
    }
    try testing.expectEqualSlices(u8, &before, &(try file_digest(path)));
}

test "store: a newer and an older file are refused with their text and stay unchanged" {
    var dir: TestDir = .init();
    defer dir.deinit();
    const cases = [_]struct { name: []const u8, version: u32, err: OpenError, text: []const u8 }{
        .{
            .name = "newer.db",
            .version = 4,
            .err = error.VersionNewer,
            .text = "schema version 4 is newer than this ymir knows (3); a newer ymir wrote it. " ++
                "Update ymir; the file was not changed.",
        },
        .{
            .name = "older.db",
            .version = 2,
            .err = error.VersionOlder,
            .text = "schema version 2 is older than this ymir knows (3); the file was not changed.",
        },
    };
    for (cases) |case| {
        const file_path = dir.path(case.name);
        {
            var db = try Db.open(file_path, .read_write_create);
            defer db.close();
            try db.exec("CREATE TABLE meta (k INTEGER)");
            try db.set_user_version(case.version);
        }
        const before = try file_digest(file_path);
        var refusal: Refusal = .{};
        try testing.expectError(case.err, open(.planner, file_path, .read_write, &refusal));
        var buffer: [512]u8 = undefined;
        const text = refusal.message(&buffer, case.err, file_path);
        try testing.expect(std.mem.startsWith(u8, text, file_path));
        try testing.expectEqualStrings(case.text, text[file_path.len + 2 ..]);
        try testing.expectEqualSlices(u8, &before, &(try file_digest(file_path)));
    }
}

// reference: src/project_db/migrate_fixture_test.odin:35
test "store: pre-v6 project.db and pre-v4 session.db migrate forward and preserve rows" {
    var dir: TestDir = .init();
    defer dir.deinit();
    {
        const path = dir.path("project-v3.db");
        {
            var db = try Db.open(path, .read_write_create);
            defer db.close();
            try db.exec(
                \\CREATE TABLE session (id TEXT PRIMARY KEY, kind TEXT NOT NULL, created INTEGER NOT NULL);
                \\INSERT INTO session VALUES ('s_old', 'user', 1);
                \\CREATE TABLE mail (id INTEGER PRIMARY KEY AUTOINCREMENT, at INTEGER NOT NULL,
                \\ sender TEXT NOT NULL, recipient TEXT NOT NULL, text TEXT NOT NULL);
                \\INSERT INTO mail (at, sender, recipient, text) VALUES (1, 'a', 'b', 'hello');
                \\PRAGMA user_version = 3;
            );
        }
        var refusal: Refusal = .{};
        var db = try open(.project, path, .read_write, &refusal);
        defer db.close();
        try testing.expectEqual(6, try db.user_version());
        var row = try db.prepare("SELECT text, delivered, failed, kind IS NULL FROM mail WHERE id = 1");
        defer row.finalize();
        try testing.expect(try row.step());
        try testing.expectEqualStrings("hello", row.column_text(0));
        try testing.expectEqual(0, row.column_int(1));
        try testing.expectEqualStrings("", row.column_text(2));
        try testing.expectEqual(1, row.column_int(3));
        var tc = try db.prepare("SELECT count(*) FROM task_context_task");
        defer tc.finalize();
        try testing.expect(try tc.step());
    }
    {
        const path = dir.path("session-v1.db");
        {
            var db = try Db.open(path, .read_write_create);
            defer db.close();
            try db.exec(
                \\CREATE TABLE meta (k INTEGER PRIMARY KEY, id TEXT NOT NULL);
                \\INSERT INTO meta VALUES (0, 's_old');
                \\CREATE TABLE vault (id INTEGER PRIMARY KEY);
                \\PRAGMA user_version = 1;
            );
        }
        var refusal: Refusal = .{};
        var db = try open(.session, path, .read_write, &refusal);
        defer db.close();
        try testing.expectEqual(4, try db.user_version());
        var meta = try db.prepare("SELECT id FROM meta WHERE k = 0");
        defer meta.finalize();
        try testing.expect(try meta.step());
        try testing.expectEqualStrings("s_old", meta.column_text(0));
        var pe = try db.prepare("SELECT count(*) FROM policy_event");
        defer pe.finalize();
        try testing.expect(try pe.step());
        var vault = try db.prepare("SELECT count(*) FROM sqlite_schema WHERE name = 'vault'");
        defer vault.finalize();
        try testing.expect(try vault.step());
        try testing.expectEqual(0, vault.column_int(0));
    }
}

// no reference test: git grep -n PROJECT_MIGRATIONS a0301b53d -- src/project_db/schema.odin
// The previous project v7 layout was specific to typed mail.
test "project sharing: version 7 with typed mail opens without changing its stamp" {
    var dir: TestDir = .init();
    defer dir.deinit();
    const path = dir.path("project.db");
    {
        var db = try Db.open(path, .read_write_create);
        defer db.close();
        try db.set_user_version(7);
        try db.exec("CREATE TABLE mail (id INTEGER PRIMARY KEY, kind TEXT NOT NULL, " ++
            "priority TEXT NOT NULL, run TEXT, status TEXT, exit INTEGER, " ++
            "tip TEXT, verdict TEXT);" ++
            "INSERT INTO mail (id, kind, priority) VALUES (1, 'message', 'normal')");
    }
    var refusal: Refusal = .{};
    var db = try open(.project, path, .read_write, &refusal);
    defer db.close();
    try testing.expectEqual(7, try db.user_version());
    var mail = try db.prepare("SELECT kind FROM mail WHERE id = 1");
    defer mail.finalize();
    try testing.expect(try mail.step());
    try testing.expectEqualStrings("message", mail.column_text(0));
}

test "store: a newer project file is refused for writing, read read-only, and keeps every byte" {
    var dir: TestDir = .init();
    defer dir.deinit();
    const path = dir.path("project.db");
    {
        var made_refusal: Refusal = .{};
        var made = try open(.project, path, .read_write, &made_refusal);
        made.close();
        // The file is made again by a newer ymir.
        try dir.tmp.dir.deleteFile(testing.io, "project.db");
        for ([_][]const u8{ "project.db-wal", "project.db-shm" }) |name| {
            dir.tmp.dir.deleteFile(testing.io, name) catch |err| switch (err) {
                error.FileNotFound => {},
                else => |rest| return rest,
            };
        }
        var db = try Db.open(path, .read_write_create);
        defer db.close();
        try db.exec("CREATE TABLE future (x TEXT); INSERT INTO future VALUES ('kept'); " ++
            "PRAGMA journal_mode = DELETE; PRAGMA user_version = 99;");
    }
    const before = try file_digest(path);
    var refusal: Refusal = .{};
    try testing.expectError(error.VersionNewer, open(.project, path, .read_write, &refusal));
    try testing.expect(refusal.newer());
    try testing.expectEqualSlices(u8, &before, &(try file_digest(path)));
    try testing.expectError(error.FileNotFound, dir.tmp.dir.statFile(testing.io, "archive", .{}));

    var observed = try open(.project, path, .read_only, &refusal);
    {
        defer observed.close();
        try testing.expect(refusal.newer());
        try testing.expectEqual(@as(u32, 99), refusal.found);
        var count = try observed.prepare("SELECT count(*) FROM future");
        defer count.finalize();
        try testing.expect(try count.step());
        try testing.expectEqual(@as(i64, 1), count.column_int(0));
        try testing.expectError(error.ReadOnly, observed.exec("DELETE FROM future"));
    }
    try testing.expectEqualSlices(u8, &before, &(try file_digest(path)));
    try testing.expectError(error.FileNotFound, dir.tmp.dir.statFile(testing.io, "archive", .{}));
    for ([_][]const u8{ "project.db-wal", "project.db-shm", "project.db-journal" }) |name| {
        try testing.expectError(error.FileNotFound, dir.tmp.dir.statFile(testing.io, name, .{}));
    }

    // host.db the same way.
    const host_path = dir.path("host.db");
    {
        var db = try Db.open(host_path, .read_write_create);
        defer db.close();
        try db.exec("CREATE TABLE future (x TEXT); INSERT INTO future VALUES ('kept'); " ++
            "PRAGMA journal_mode = DELETE; PRAGMA user_version = 99;");
    }
    const host_before = try file_digest(host_path);
    try testing.expectError(error.VersionNewer, open(.host, host_path, .read_write, &refusal));
    try testing.expectEqualSlices(u8, &host_before, &(try file_digest(host_path)));
}

test "store: a file with objects but no version is refused as older" {
    var dir: TestDir = .init();
    defer dir.deinit();
    const path = dir.path("planner.db");
    {
        var db = try Db.open(path, .read_write_create);
        defer db.close();
        try db.exec("CREATE TABLE plan (id INTEGER)");
    }
    var refusal: Refusal = .{};
    try testing.expectError(error.VersionOlder, open(.planner, path, .read_write, &refusal));
    try testing.expectEqual(@as(u32, 0), refusal.found);
    try testing.expectEqual(@as(u32, 3), refusal.known);
}

test "store: a consent table with other columns is refused unchanged" {
    var dir: TestDir = .init();
    defer dir.deinit();
    const path = dir.path("trust.db");
    {
        var db = try Db.open(path, .read_write_create);
        defer db.close();
        try db.exec("CREATE TABLE trusted_root (root TEXT PRIMARY KEY) WITHOUT ROWID");
    }
    const before = try file_digest(path);
    var refusal: Refusal = .{};
    try testing.expectError(error.ObjectMismatch, open(.trust, path, .read_write, &refusal));
    try testing.expectEqualStrings("trusted_root", refusal.object);
    try testing.expectEqualSlices(u8, &before, &(try file_digest(path)));
}

test "store: a read-only open of a missing file creates nothing" {
    var dir: TestDir = .init();
    defer dir.deinit();
    const path = dir.path("missing.db");
    var refusal: Refusal = .{};
    try testing.expectError(error.CantOpen, open(.project, path, .read_only, &refusal));
    try testing.expectError(
        error.FileNotFound,
        dir.tmp.dir.statFile(testing.io, "missing.db", .{}),
    );
}

test "store: a run session file opens again with its tables and no version" {
    var dir: TestDir = .init();
    defer dir.deinit();
    const path = dir.path("run_session.db");
    var refusal: Refusal = .{};
    {
        var db = try open(.run_session, path, .read_write, &refusal);
        defer db.close();
        try db.exec("INSERT INTO setting (key, value, at) VALUES ('mode', '\"auto\"', 1)");
    }
    var db = try open(.run_session, path, .read_write, &refusal);
    defer db.close();
    try testing.expectEqual(@as(u32, 0), try db.user_version());
    try expect_schema_rows(db, schema.of(.run_session).objects);
    var statement = try db.prepare("SELECT count(*) FROM setting");
    defer statement.finalize();
    try testing.expect(try statement.step());
    try testing.expectEqual(@as(i64, 1), statement.column_int(0));
}

// no reference test: git grep -inE 'typed mail|mail_kind' a0301b53d -- 'src/store/*test.odin'
test "store: tables made on first use keep the version and their text" {
    var dir: TestDir = .init();
    defer dir.deinit();
    var refusal: Refusal = .{};
    var db = try open(.project, dir.path("project.db"), .read_write, &refusal);
    defer db.close();
    const objects = [_]schema.Object{
        schema.in_place.approval,           schema.in_place.run_result,
        schema.in_place.run_test,           schema.in_place.run_test_run,
        schema.in_place.plan_profile,       schema.in_place.lesson,
        schema.in_place.run_live,           schema.in_place.branch,
        schema.in_place.branch_disposition, schema.in_place.review,
        schema.in_place.review_lane,        schema.in_place.branch_event,
        schema.in_place.branch_event_run,   schema.in_place.created_path,
        schema.in_place.created_path_run,   schema.in_place.changes_cursor,
        schema.in_place.changes_seen,       schema.in_place.commitment,
        schema.in_place.commitment_state,   schema.in_place.commitment_part,
    };
    for (objects) |object| {
        try ensure(db, object, &refusal);
        try ensure(db, object, &refusal);
    }
    // FTS5 is optional in SQLite: when it is missing the table is not made.
    ensure(
        db,
        schema.in_place.search_fts,
        &refusal,
    ) catch |err| try testing.expectEqual(error.Sqlite, err);
    try testing.expectEqual(@as(u32, 6), try db.user_version());
    var statement = try db.prepare("SELECT sql FROM sqlite_schema WHERE name = ?1");
    defer statement.finalize();
    for (objects) |object| {
        statement.reset();
        try statement.bind_text(1, object.name);
        try testing.expect(try statement.step());
        try testing.expectEqualStrings(object.sql, statement.column_text(0));
    }
}

// no reference test: git grep -inE 'typed mail|mail_kind' a0301b53d -- 'src/store/*test.odin'
test "store: a new project file has the decision table, its index and every object in order" {
    var dir: TestDir = .init();
    defer dir.deinit();
    var refusal: Refusal = .{};
    var db = try open(.project, dir.path("project.db"), .read_write, &refusal);
    defer db.close();
    try testing.expectEqual(@as(u32, 6), try db.user_version());

    var names = try db.prepare("SELECT group_concat(name, ' ') " ++
        "FROM (SELECT name FROM sqlite_schema " ++
        "WHERE name NOT LIKE 'sqlite_%' ORDER BY rowid)");
    defer names.finalize();
    try testing.expect(try names.step());
    try testing.expectEqualStrings(
        "session session_active setting share share_session request reply " ++
            "link claim plan plan_state step plan_link criterion entry " ++
            "entry_step entry_source plan_delete " ++
            "decision decision_key summary run_summary run run_parent run_supervisor " ++
            "mail mail_to mail_reply " ++
            "kv event bell bell_who search_doc search_doc_unit search_unit task_context_task " ++
            "task_context_bundle task_context_record task_context_expiry mail_sender",
        names.column_text(0),
    );

    // name|type|notnull|default|pk for each column, in column order.
    var columns = try db.prepare("SELECT group_concat(name || '|' || " ++
        "type || '|' || \"notnull\" || '|' || " ++
        "ifnull(dflt_value, '') || '|' || pk, ' ') " ++
        "FROM (SELECT * FROM pragma_table_info('decision') ORDER BY cid)");
    defer columns.finalize();
    try testing.expect(try columns.step());
    try testing.expectEqualStrings("id|INTEGER|0||1 at|INTEGER|1||0 " ++
        "session|TEXT|1||0 key|TEXT|1||0 " ++
        "question|TEXT|1||0 answer|TEXT|1||0", columns.column_text(0));

    var index = try db.prepare("SELECT il.\"unique\", il.partial, " ++
        "(SELECT group_concat(name) FROM " ++
        "pragma_index_info('decision_key')) " ++
        "FROM pragma_index_list('decision') il WHERE il.name = 'decision_key'");
    defer index.finalize();
    try testing.expect(try index.step());
    try testing.expectEqual(@as(i64, 0), index.column_int(0));
    try testing.expectEqual(@as(i64, 0), index.column_int(1));
    try testing.expectEqualStrings("key", index.column_text(2));
    try testing.expect(!try index.step());

    // AUTOINCREMENT: an id is never given again after a delete.
    try db.exec("INSERT INTO decision (at, session, key, question, answer) " ++
        "VALUES (1, 's', 'k', 'q', 'a'); " ++
        "DELETE FROM decision; INSERT INTO decision (at, session, key, question, answer) " ++
        "VALUES (2, 's', 'k', 'q', 'a')");
    var ids = try db.prepare("SELECT id FROM decision");
    defer ids.finalize();
    try testing.expect(try ids.step());
    try testing.expectEqual(@as(i64, 2), ids.column_int(0));
}

test "store: two threads write one connection without a crash" {
    var dir: TestDir = .init();
    defer dir.deinit();
    var refusal: Refusal = .{};
    var db = try open(.session, dir.path("session.db"), .read_write, &refusal);
    defer db.close();

    const rounds = 200;
    const Worker = struct {
        fn run(conn: Db, author: []const u8, failed: *std.atomic.Value(bool)) void {
            write(conn, author) catch failed.store(true, .monotonic);
        }
        fn write(conn: Db, author: []const u8) !void {
            var insert = try conn.prepare(
                "INSERT INTO event (type, author, at, data) VALUES ('t', ?1, ?2, '{}')",
            );
            defer insert.finalize();
            var count = try conn.prepare("SELECT count(*) FROM event WHERE author = ?1");
            defer count.finalize();
            for (0..rounds) |i| {
                try conn.begin_immediate();
                errdefer conn.rollback();
                insert.reset();
                try insert.bind_text(1, author);
                try insert.bind_int(2, @intCast(i));
                _ = try insert.step();
                count.reset();
                try count.bind_text(1, author);
                _ = try count.step();
                // Inside the lock no row of the other thread lands, so the count is exact.
                if (count.column_int(0) != i + 1) return error.Interleaved;
                count.reset();
                try conn.commit();
            }
        }
    };
    var failed: std.atomic.Value(bool) = .init(false);
    const a = try std.Thread.spawn(.{}, Worker.run, .{ db, "a", &failed });
    const b = try std.Thread.spawn(.{}, Worker.run, .{ db, "b", &failed });
    a.join();
    b.join();
    try testing.expect(!failed.load(.monotonic));
    var total = try db.prepare("SELECT count(*) FROM event");
    defer total.finalize();
    _ = try total.step();
    try testing.expectEqual(@as(i64, 2 * rounds), total.column_int(0));
}

/// Holds `parties` threads until all arrive, so their work starts at once.
const Barrier = struct {
    arrived: std.atomic.Value(u32) = .init(0),
    parties: u32,

    const SPINS_MAX: u32 = 50_000_000;

    /// False when the others did not arrive within the spin limit.
    fn wait(barrier: *Barrier) bool {
        assert(barrier.parties > 0);
        const previous = barrier.arrived.fetchAdd(1, .acq_rel);
        assert(previous < barrier.parties);
        for (0..SPINS_MAX) |_| {
            if (barrier.arrived.load(.acquire) >= barrier.parties) return true;
            std.atomic.spinLoopHint();
        }
        return false;
    }
};

fn yield_thread() void {
    std.Thread.yield() catch |err| switch (err) {
        // Without a yield the other thread still runs; only the interleaving is coarser.
        error.SystemCannotYield => {},
    };
}

/// A file with WAL and the busy timeout of `open`, and the test's own table.
fn test_db(dir: *TestDir, name: []const u8, sql: [:0]const u8) !Db {
    var db = try Db.open(dir.path(name), .read_write_create);
    errdefer db.close();
    try db.busy_timeout(BUSY_TIMEOUT_MS);
    try db.exec("PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL");
    try db.exec(sql);
    return db;
}

fn count_rows(db: Db, who: []const u8) !i64 {
    var statement = try db.prepare("SELECT count(*) FROM t WHERE who = ?");
    defer statement.finalize();
    try statement.bind_text(1, who);
    try testing.expect(try statement.step());
    return statement.column_int(0);
}

test "store: opens of one new file at once all succeed" {
    var dir: TestDir = .init();
    defer dir.deinit();
    const threads_count = 4;
    const Opener = struct {
        fn run(path: [:0]const u8, barrier: *Barrier, fails: *std.atomic.Value(u32)) void {
            if (!barrier.wait()) {
                _ = fails.fetchAdd(1, .monotonic);
                return;
            }
            var refusal: Refusal = .{};
            var db = open(.ymir, path, .read_write, &refusal) catch {
                _ = fails.fetchAdd(1, .monotonic);
                return;
            };
            db.close();
        }
    };
    var fails: std.atomic.Value(u32) = .init(0);
    for (0..50) |round| {
        var name_buffer: [32]u8 = undefined;
        const path = dir.path(try std.mem.print(&name_buffer, "db{d}.db", .{round}));
        var barrier: Barrier = .{ .parties = threads_count };
        var threads: [threads_count]std.Thread = undefined;
        for (&threads) |*thread| {
            thread.* = try std.Thread.spawn(.{}, Opener.run, .{ path, &barrier, &fails });
        }
        for (threads) |thread| thread.join();
    }
    try testing.expectEqual(@as(u32, 0), fails.load(.monotonic));
}

test "store: two threads write and read one connection without a lock and without a failure" {
    var dir: TestDir = .init();
    defer dir.deinit();
    var db = try test_db(
        &dir,
        "shared.db",
        "CREATE TABLE kv (key TEXT PRIMARY KEY, value TEXT NOT NULL)",
    );
    defer db.close();
    const User = struct {
        fn run(conn: Db, barrier: *Barrier, fails: *std.atomic.Value(u32)) void {
            if (!barrier.wait()) {
                _ = fails.fetchAdd(1, .monotonic);
                return;
            }
            for (0..1500) |i| {
                round(conn, @intCast(i)) catch {
                    _ = fails.fetchAdd(1, .monotonic);
                };
            }
        }
        fn round(conn: Db, i: u32) !void {
            var key_buffer: [16]u8 = undefined;
            const key = try std.mem.print(&key_buffer, "k{d}", .{i % 20});
            var value_buffer: [48]u8 = undefined;
            {
                var insert = try conn.prepare(
                    "INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)",
                );
                defer insert.finalize();
                try insert.bind_text(1, key);
                try insert.bind_text(
                    2,
                    try std.mem.print(&value_buffer, "setting {d} of a session", .{i}),
                );
                _ = try insert.step();
            }
            var scan = try conn.prepare("SELECT key, value FROM kv WHERE key >= ? ORDER BY key");
            defer scan.finalize();
            try scan.bind_text(1, key);
            while (try scan.step()) _ = scan.column_text(1);
        }
    };
    var fails: std.atomic.Value(u32) = .init(0);
    var barrier: Barrier = .{ .parties = 2 };
    const a = try std.Thread.spawn(.{}, User.run, .{ db, &barrier, &fails });
    const b = try std.Thread.spawn(.{}, User.run, .{ db, &barrier, &fails });
    a.join();
    b.join();
    try testing.expectEqual(@as(u32, 0), fails.load(.monotonic));
}

// reference: src/store/open_race_test.odin:120
test "store: a rolled-back transaction on one thread undoes no single write of another" {
    var dir: TestDir = .init();
    defer dir.deinit();
    var db = try test_db(&dir, "tx.db", "CREATE TABLE t (who TEXT NOT NULL, n INTEGER NOT NULL)");
    defer db.close();
    const rounds = 300;
    const Writers = struct {
        /// Transactions of three rows; every odd one is rolled back.
        fn transactions(conn: Db, barrier: *Barrier, fails: *std.atomic.Value(u32)) void {
            if (!barrier.wait()) {
                _ = fails.fetchAdd(1, .monotonic);
                return;
            }
            for (0..rounds) |i| {
                transaction(conn, @intCast(i)) catch {
                    _ = fails.fetchAdd(1, .monotonic);
                };
            }
        }
        fn transaction(conn: Db, i: u32) !void {
            try conn.begin_immediate();
            errdefer conn.rollback();
            try inserts(conn, i);
            if (i % 2 == 0) {
                try conn.commit();
            } else {
                conn.rollback();
            }
        }
        fn inserts(conn: Db, i: u32) !void {
            var insert = try conn.prepare("INSERT INTO t (who, n) VALUES ('tx', ?)");
            defer insert.finalize();
            for (0..3) |k| {
                insert.reset();
                try insert.bind_int(1, @intCast(i * 3 + k));
                _ = try insert.step();
            }
        }
        /// Single writes without a lock.
        fn singles(conn: Db, barrier: *Barrier, fails: *std.atomic.Value(u32)) void {
            if (!barrier.wait()) {
                _ = fails.fetchAdd(1, .monotonic);
                return;
            }
            for (0..3 * rounds) |i| {
                single(conn, @intCast(i)) catch {
                    _ = fails.fetchAdd(1, .monotonic);
                };
            }
        }
        fn single(conn: Db, i: u32) !void {
            var insert = try conn.prepare("INSERT INTO t (who, n) VALUES ('one', ?)");
            defer insert.finalize();
            try insert.bind_int(1, i);
            _ = try insert.step();
        }
    };
    var fails: std.atomic.Value(u32) = .init(0);
    var barrier: Barrier = .{ .parties = 2 };
    const a = try std.Thread.spawn(.{}, Writers.transactions, .{ db, &barrier, &fails });
    const b = try std.Thread.spawn(.{}, Writers.singles, .{ db, &barrier, &fails });
    a.join();
    b.join();
    try testing.expectEqual(@as(u32, 0), fails.load(.monotonic));
    // No single write was undone by the other thread's rollback.
    try testing.expectEqual(@as(i64, 3 * rounds), try count_rows(db, "one"));
    // The rows of the committed transactions.
    try testing.expectEqual(@as(i64, 3 * (rounds / 2)), try count_rows(db, "tx"));
}

// reference: src/store/open_race_test.odin:219
test "store: a read held under the connection lock sees one generation while another thread rewrites the rows" {
    var dir: TestDir = .init();
    defer dir.deinit();
    var db = try test_db(
        &dir,
        "rd.db",
        "CREATE TABLE kv (key TEXT PRIMARY KEY, gen INTEGER NOT NULL)",
    );
    defer db.close();
    const keys = 20;
    {
        var insert = try db.prepare("INSERT INTO kv (key, gen) VALUES (?, 0)");
        defer insert.finalize();
        for (0..keys) |k| {
            var key_buffer: [16]u8 = undefined;
            insert.reset();
            try insert.bind_text(1, try std.mem.print(&key_buffer, "k{d}", .{k}));
            _ = try insert.step();
        }
    }
    const Race = struct {
        conn: Db,
        barrier: Barrier = .{ .parties = 2 },
        stop: std.atomic.Value(bool) = .init(false),
        fails: std.atomic.Value(u32) = .init(0),
        torn: std.atomic.Value(u32) = .init(0),

        /// The writer's bound: a small WAL, checkpointed every 50 generations.
        const generations = 300;
        const scans = 200;

        /// Rewrites every key in one transaction: INSERT OR REPLACE gives each row a new rowid.
        fn writer(race: *@This()) void {
            if (!race.barrier.wait()) {
                _ = race.fails.fetchAdd(1, .monotonic);
                return;
            }
            var generation: i64 = 1;
            while (generation <= generations and !race.stop.load(.acquire)) : (generation += 1) {
                race.conn.lock();
                defer race.conn.unlock();
                rewrite(race.conn, generation) catch {
                    _ = race.fails.fetchAdd(1, .monotonic);
                };
                if (@mod(generation, 50) == 0) {
                    race.conn.exec("PRAGMA wal_checkpoint(TRUNCATE)") catch {
                        _ = race.fails.fetchAdd(1, .monotonic);
                    };
                }
            }
        }
        fn rewrite(conn: Db, generation: i64) !void {
            try conn.begin_immediate();
            errdefer conn.rollback();
            try rows(conn, generation);
            try conn.commit();
        }
        fn rows(conn: Db, generation: i64) !void {
            var insert = try conn.prepare("INSERT OR REPLACE INTO kv (key, gen) VALUES (?, ?)");
            defer insert.finalize();
            for (0..keys) |k| {
                var key_buffer: [16]u8 = undefined;
                insert.reset();
                try insert.bind_text(1, try std.mem.print(&key_buffer, "k{d}", .{k}));
                try insert.bind_int(2, generation);
                _ = try insert.step();
            }
        }
        /// Reads every key in one statement, the connection held around it.
        fn reader(race: *@This()) void {
            defer race.stop.store(true, .release);
            if (!race.barrier.wait()) {
                _ = race.fails.fetchAdd(1, .monotonic);
                return;
            }
            for (0..scans) |_| {
                race.conn.lock();
                defer race.conn.unlock();
                const whole = scan(race.conn) catch {
                    _ = race.fails.fetchAdd(1, .monotonic);
                    continue;
                };
                if (!whole) _ = race.torn.fetchAdd(1, .monotonic);
            }
        }
        /// False when the scan saw two generations, a key twice or a key missing.
        fn scan(conn: Db) !bool {
            var statement = try conn.prepare("SELECT key, gen FROM kv");
            defer statement.finalize();
            var seen: u32 = 0;
            var first: i64 = -1;
            var mixed = false;
            while (try statement.step()) {
                const generation = statement.column_int(1);
                if (first < 0) first = generation;
                if (generation != first) mixed = true;
                seen += 1;
                // Rewritten rows come back with new rowids: a scan that is not held may never end.
                if (seen > keys) break;
                // The other thread runs between the steps of this statement.
                yield_thread();
            }
            return !mixed and seen == keys;
        }
    };
    var race: Race = .{ .conn = db };
    const a = try std.Thread.spawn(.{}, Race.writer, .{&race});
    const b = try std.Thread.spawn(.{}, Race.reader, .{&race});
    a.join();
    b.join();
    try testing.expectEqual(@as(u32, 0), race.fails.load(.monotonic));
    try testing.expectEqual(@as(u32, 0), race.torn.load(.monotonic));
}

test "store: project.db run cost columns migrate old cost to cost_reported" {
    var dir: TestDir = .init();
    defer dir.deinit();
    const path = dir.path("project-old-cost.db");
    {
        var db = try Db.open(path, .read_write_create);
        defer db.close();
        try db.exec(
            \\CREATE TABLE run (id TEXT PRIMARY KEY, parent TEXT NOT NULL,
            \\ name TEXT NOT NULL DEFAULT '', state TEXT NOT NULL,
            \\ created INTEGER NOT NULL, ended INTEGER NOT NULL DEFAULT 0,
            \\ data TEXT NOT NULL, answer TEXT NOT NULL DEFAULT '',
            \\ metadata TEXT, session TEXT NOT NULL DEFAULT '',
            \\ supervisor TEXT NOT NULL DEFAULT '', plan TEXT NOT NULL DEFAULT '',
            \\ step INTEGER NOT NULL DEFAULT 0);
            \\CREATE TABLE mail (id INTEGER PRIMARY KEY AUTOINCREMENT, at INTEGER NOT NULL,
            \\ sender TEXT NOT NULL, recipient TEXT NOT NULL, text TEXT NOT NULL,
            \\ kind TEXT, priority TEXT, run TEXT, status TEXT, exit INTEGER,
            \\ tip TEXT, verdict TEXT);
            \\INSERT INTO run (id, parent, state, created, data)
            \\ VALUES ('yw_old', 'sup:s1', 'done', 1, '{"id":"yw_old","cost":1.25}');
            \\PRAGMA user_version = 6;
        );
    }
    var refusal: Refusal = .{};
    var db = try open(.project, path, .read_write, &refusal);
    defer db.close();
    var stmt = try db.prepare(
        "SELECT cost_reported, cost_estimate, json_extract(data, '$.cost') " ++
            "FROM run WHERE id = 'yw_old'",
    );
    defer stmt.finalize();
    try testing.expect(try stmt.step());
    try testing.expectApproxEqAbs(@as(f64, 1.25), stmt.column_float(0), 1e-9);
    try testing.expect(stmt.column_type(1) == .null);
    try testing.expectApproxEqAbs(@as(f64, 1.25), stmt.column_float(2), 1e-9);
}

test "store: project.db drops legacy net tables once and keeps run and mail rows" {
    var dir: TestDir = .init();
    defer dir.deinit();
    const path = dir.path("project-legacy-nets.db");
    {
        var refusal: Refusal = .{};
        var db = try open(.project, path, .read_write, &refusal);
        defer db.close();
        try db.exec(
            \\CREATE TABLE net_run (id TEXT PRIMARY KEY, name TEXT NOT NULL, owner TEXT NOT NULL,
            \\ state TEXT NOT NULL, started INTEGER NOT NULL, updated INTEGER NOT NULL);
            \\CREATE TABLE net_event (run TEXT NOT NULL, seq INTEGER NOT NULL, at INTEGER NOT NULL,
            \\ kind TEXT NOT NULL, data TEXT NOT NULL, PRIMARY KEY (run, seq)) WITHOUT ROWID;
            \\CREATE TABLE net_claim (run TEXT PRIMARY KEY, holder TEXT NOT NULL,
            \\ claimed INTEGER NOT NULL, expires INTEGER NOT NULL);
            \\INSERT INTO net_run VALUES ('nr_1', 'lane', 's1', 'running', 1, 2);
            \\INSERT INTO net_event VALUES ('nr_1', 1, 1, 'started', '{}');
            \\INSERT INTO net_claim VALUES ('nr_1', 'host_1', 1, 100);
            \\INSERT INTO run (id, parent, state, created, data)
            \\ VALUES ('yw_keep', 'sup:s1', 'done', 10, '{"id":"yw_keep"}');
            \\INSERT INTO mail (at, sender, recipient, text)
            \\ VALUES (11, 'yw_keep', 's1', 'kept mail');
        );
    }
    var refusal: Refusal = .{};
    {
        var db = try open(.project, path, .read_write, &refusal);
        defer db.close();
        for ([_][]const u8{ "net_run", "net_event", "net_claim" }) |table| {
            var stmt = try db.prepare(
                "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = ?1",
            );
            defer stmt.finalize();
            try stmt.bind_text(1, table);
            try testing.expect(try stmt.step());
            try testing.expectEqual(@as(i64, 0), stmt.column_int(0));
        }
        var run_stmt = try db.prepare("SELECT id FROM run WHERE id = 'yw_keep'");
        defer run_stmt.finalize();
        try testing.expect(try run_stmt.step());
        try testing.expectEqualStrings("yw_keep", run_stmt.column_text(0));
        var mail_stmt = try db.prepare("SELECT text FROM mail WHERE sender = 'yw_keep'");
        defer mail_stmt.finalize();
        try testing.expect(try mail_stmt.step());
        try testing.expectEqualStrings("kept mail", mail_stmt.column_text(0));
    }
    // Second open is a no-op and keeps existing rows intact.
    {
        var db = try open(.project, path, .read_write, &refusal);
        defer db.close();
        var run_stmt = try db.prepare("SELECT count(*) FROM run WHERE id = 'yw_keep'");
        defer run_stmt.finalize();
        try testing.expect(try run_stmt.step());
        try testing.expectEqual(@as(i64, 1), run_stmt.column_int(0));
        var mail_stmt = try db.prepare("SELECT count(*) FROM mail WHERE sender = 'yw_keep'");
        defer mail_stmt.finalize();
        try testing.expect(try mail_stmt.step());
        try testing.expectEqual(@as(i64, 1), mail_stmt.column_int(0));
    }
}
