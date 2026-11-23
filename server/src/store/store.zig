//! Opens the server's SQLite files at their one known schema version.
//!
//! - An empty file gets the schema of its kind and its `user_version` in one transaction.
//! - A file at the known version opens as it is.
//! - A read-write open of a file at any other version is refused before any write, with a
//!   message that names the path and both versions; its bytes stay unchanged. There is no
//!   upgrade path.
//! - A read-only open reads a file at any version and writes nothing; `Refusal.newer` says
//!   when a newer ymir wrote it.
//! - Files without a version (consent databases, a worker run's session.db) get each missing
//!   table on open; a table that exists with another definition is refused.
//! - Read-write connections use WAL and synchronous NORMAL; read-only opens create nothing.

const std = @import("std");
const sqlite = @import("sqlite.zig");
pub const schema = @import("schema.zig");

pub const Db = sqlite.Db;
pub const Kind = schema.Kind;

pub const Mode = enum {
    /// Never creates the file or any object; the connection is query only.
    read_only,
    /// Creates the file and its schema when the file is missing or empty.
    read_write,
};

pub const OpenError = sqlite.Error || error{
    /// The file's version is above the known one: a newer writer made it.
    VersionNewer,
    /// The file's version is below the known one, or it has objects but no version.
    VersionOlder,
    /// An object exists with another definition than the known one.
    ObjectMismatch,
};

/// What `open` found: the file's version and, when it refuses a file, why; `message` turns a
/// refusal into the user's text.
pub const Refusal = struct {
    found: u32 = 0,
    known: u32 = 0,
    /// The mismatched object, for `ObjectMismatch`; points into a static schema.
    object: []const u8 = "",

    /// True when a newer ymir wrote the file; a read-only open still reads it.
    pub fn newer(r: Refusal) bool {
        return r.found > r.known;
    }

    /// The user's message for `err` on `path`; written into `buffer`.
    pub fn message(r: Refusal, buffer: []u8, err: OpenError, path: []const u8) []const u8 {
        const result = switch (err) {
            error.VersionNewer => std.fmt.bufPrint(buffer, "{s}: schema version {d} is newer than " ++
                "this ymir knows ({d}); a newer ymir wrote it. Update ymir; the file was not changed.", .{ path, r.found, r.known }),
            error.VersionOlder => std.fmt.bufPrint(buffer, "{s}: schema version {d} is older than " ++
                "this ymir knows ({d}); the file was not changed.", .{ path, r.found, r.known }),
            error.ObjectMismatch => std.fmt.bufPrint(buffer, "{s}: {s} has another definition than " ++
                "this ymir knows; the file was not changed.", .{ path, r.object }),
            else => std.fmt.bufPrint(buffer, "{s}: cannot open the database ({s})", .{ path, @errorName(err) }),
        };
        return result catch buffer[0..0];
    }
};

/// How long a connection waits on another writer's lock before a call fails with Busy.
pub const BUSY_TIMEOUT_MS: u31 = 3000;
const READ_ONLY_BUSY_TIMEOUT_MS: u31 = 50;

/// Opens `path` as a database of `kind`. On a refusal, `refusal` says why.
pub fn open(kind: Kind, path: [:0]const u8, mode: Mode, refusal: *Refusal) OpenError!Db {
    const s = schema.of(kind);
    refusal.* = .{ .known = s.version };
    var db = try Db.open(path, if (mode == .read_only) .read_only else .read_write_create);
    errdefer db.close();
    try db.busy_timeout(if (mode == .read_only) READ_ONLY_BUSY_TIMEOUT_MS else BUSY_TIMEOUT_MS);

    // The version first: a refused file gets no write, not even the journal mode.
    const version = try db.user_version();
    refusal.found = version;
    if (mode == .read_only) {
        // Reads only, so any version is safe to read; the caller checks what it needs.
        try db.exec("PRAGMA query_only = 1");
        return db;
    }
    if (s.versioned) {
        var found = version;
        if (found == 0) {
            // Another connection may commit the schema between two reads: the objects and
            // the version are read again in one statement, so they come from one snapshot.
            const now = try snapshot_state(db);
            if (now.objects == 0) {
                try use_wal(db);
                try create(db, s, refusal);
                return db;
            }
            found = now.version;
            refusal.found = found;
        }
        try check_version(s, found);
        try use_wal(db);
        return db;
    }
    try check_version(s, version);
    // Check every existing object before making any, so a refused file stays unchanged.
    for (s.objects) |object| _ = try ensure_check(db, object, refusal);
    try use_wal(db);
    try db.begin_immediate();
    errdefer db.rollback();
    for (s.objects) |object| try ensure_in(db, object, refusal);
    try db.commit();
    return db;
}

/// Makes `object` when it is missing (a table made on first use); the file's version stays.
/// An existing object with another definition fails with ObjectMismatch.
pub fn ensure(db: Db, object: schema.Object, refusal: *Refusal) OpenError!void {
    if (try ensure_check(db, object, refusal)) return;
    try db.begin_immediate();
    errdefer db.rollback();
    try ensure_in(db, object, refusal);
    try db.commit();
}

fn check_version(s: schema.Schema, version: u32) OpenError!void {
    if (version > s.version) return error.VersionNewer;
    if (version < s.version) return error.VersionOlder;
}

/// The wait between two tries of the WAL switch.
const WAL_RETRY_MS: u31 = 2;

/// While another connection switches the same new file to WAL, the pragma fails with Busy at
/// once: SQLite does not call the busy handler there. So it is tried again for about
/// `BUSY_TIMEOUT_MS`.
fn use_wal(db: Db) OpenError!void {
    const tries_max = BUSY_TIMEOUT_MS / WAL_RETRY_MS;
    for (0..tries_max) |_| {
        if (db.exec("PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL")) |_| {
            return;
        } else |err| switch (err) {
            error.Busy, error.Locked => sqlite.sleep_ms(WAL_RETRY_MS),
            else => |rest| return rest,
        }
    }
    return error.Busy;
}

const SnapshotState = struct { objects: i64, version: u32 };

fn snapshot_state(db: Db) OpenError!SnapshotState {
    var statement = try db.prepare("SELECT (SELECT count(*) FROM sqlite_schema), " ++
        "(SELECT user_version FROM pragma_user_version)");
    defer statement.finalize();
    const has_row = try statement.step();
    std.debug.assert(has_row);
    const version = std.math.cast(u32, statement.column_int(1)) orelse return error.Mismatch;
    return .{ .objects = statement.column_int(0), .version = version };
}

fn object_count(db: Db) OpenError!i64 {
    var statement = try db.prepare("SELECT count(*) FROM sqlite_schema");
    defer statement.finalize();
    _ = try statement.step();
    return statement.column_int(0);
}

/// Makes the whole schema in one transaction. Another process may make the same file at the
/// same time: the emptiness is checked again under the write lock.
fn create(db: Db, s: schema.Schema, refusal: *Refusal) OpenError!void {
    try db.begin_immediate();
    errdefer db.rollback();
    if (try object_count(db) != 0) {
        db.rollback();
        const version = try db.user_version();
        refusal.found = version;
        return check_version(s, version);
    }
    for (s.objects) |object| try db.exec(object.sql);
    try db.set_user_version(s.version);
    try db.commit();
}

/// True when `object` exists with the known definition; false when it is missing.
fn ensure_check(db: Db, object: schema.Object, refusal: *Refusal) OpenError!bool {
    var statement = try db.prepare("SELECT sql FROM sqlite_schema WHERE name = ?1");
    defer statement.finalize();
    try statement.bind_text(1, object.name);
    if (!try statement.step()) return false;
    if (std.mem.eql(u8, statement.column_text(0), object.sql)) return true;
    refusal.object = object.name;
    return error.ObjectMismatch;
}

/// `ensure` inside the caller's transaction.
fn ensure_in(db: Db, object: schema.Object, refusal: *Refusal) OpenError!void {
    if (try ensure_check(db, object, refusal)) return;
    try db.exec(object.sql);
}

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
        return std.fmt.bufPrintSentinel(&t.buffer, ".zig-cache/tmp/{s}/{s}", .{ &t.tmp.sub_path, name }, 0) catch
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
            try testing.expectEqualStrings("CREATE TABLE sqlite_sequence(name,seq)", statement.column_text(1));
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
    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(1 << 24));
    defer testing.allocator.free(bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return digest;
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
        .{ .name = "newer.db", .version = 5, .err = error.VersionNewer, .text = "schema version 5 is newer " ++
            "than this ymir knows (4); a newer ymir wrote it. Update ymir; the file was not changed." },
        .{ .name = "older.db", .version = 3, .err = error.VersionOlder, .text = "schema version 3 is older " ++
            "than this ymir knows (4); the file was not changed." },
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
        try testing.expectError(case.err, open(.session, file_path, .read_write, &refusal));
        var buffer: [512]u8 = undefined;
        const text = refusal.message(&buffer, case.err, file_path);
        try testing.expect(std.mem.startsWith(u8, text, file_path));
        try testing.expectEqualStrings(case.text, text[file_path.len + 2 ..]);
        try testing.expectEqualSlices(u8, &before, &(try file_digest(file_path)));
    }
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
    try testing.expectError(error.FileNotFound, dir.tmp.dir.statFile(testing.io, "missing.db", .{}));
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

test "store: tables made on first use keep the version and their text" {
    var dir: TestDir = .init();
    defer dir.deinit();
    var refusal: Refusal = .{};
    var db = try open(.project, dir.path("project.db"), .read_write, &refusal);
    defer db.close();
    const objects = [_]schema.Object{
        schema.in_place.approval,     schema.in_place.run_result,   schema.in_place.run_test,
        schema.in_place.run_test_run, schema.in_place.plan_profile, schema.in_place.lesson,
    };
    for (objects) |object| {
        try ensure(db, object, &refusal);
        try ensure(db, object, &refusal);
    }
    // FTS5 is optional in SQLite: when it is missing the table is not made.
    ensure(db, schema.in_place.search_fts, &refusal) catch |err| try testing.expectEqual(error.Sqlite, err);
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
            var insert = try conn.prepare("INSERT INTO event (type, author, at, data) VALUES ('t', ?1, ?2, '{}')");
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
        _ = barrier.arrived.fetchAdd(1, .acq_rel);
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
    try use_wal(db);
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
        const path = dir.path(try std.fmt.bufPrint(&name_buffer, "db{d}.db", .{round}));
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
            const key = try std.fmt.bufPrint(&key_buffer, "k{d}", .{i % 20});
            var value_buffer: [48]u8 = undefined;
            {
                var insert = try conn.prepare(
                    "INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)",
                );
                defer insert.finalize();
                try insert.bind_text(1, key);
                try insert.bind_text(
                    2,
                    try std.fmt.bufPrint(&value_buffer, "setting {d} of a session", .{i}),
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
            inserts(conn, i) catch |err| {
                conn.rollback();
                return err;
            };
            if (i % 2 == 0) return conn.commit();
            conn.rollback();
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
            try insert.bind_text(1, try std.fmt.bufPrint(&key_buffer, "k{d}", .{k}));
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
            rows(conn, generation) catch |err| {
                conn.rollback();
                return err;
            };
            try conn.commit();
        }
        fn rows(conn: Db, generation: i64) !void {
            var insert = try conn.prepare("INSERT OR REPLACE INTO kv (key, gen) VALUES (?, ?)");
            defer insert.finalize();
            for (0..keys) |k| {
                var key_buffer: [16]u8 = undefined;
                insert.reset();
                try insert.bind_text(1, try std.fmt.bufPrint(&key_buffer, "k{d}", .{k}));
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
