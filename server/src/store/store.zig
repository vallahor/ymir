//! Opens the server's SQLite files at their one known schema version.
//!
//! - An empty file gets the schema of its kind and its `user_version` in one transaction.
//! - A file at the known version opens as it is.
//! - A file at any other version is refused before any write, with a message that names the
//!   path and both versions; its bytes stay unchanged. There is no upgrade path.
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

/// What `open` found when it refuses a file; `message` turns it into the user's text.
pub const Refusal = struct {
    found: u32 = 0,
    known: u32 = 0,
    /// The mismatched object, for `ObjectMismatch`; points into a static schema.
    object: []const u8 = "",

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
        try check_version(s, version);
        try db.exec("PRAGMA query_only = 1");
        return db;
    }
    if (s.versioned) {
        if (version == 0 and try object_count(db) == 0) {
            try use_wal(db);
            try create(db, s, refusal);
            return db;
        }
        try check_version(s, version);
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

fn use_wal(db: Db) OpenError!void {
    try db.exec("PRAGMA journal_mode = WAL");
    try db.exec("PRAGMA synchronous = NORMAL");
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
        for ([_]Mode{ .read_write, .read_only }) |mode| {
            var refusal: Refusal = .{};
            try testing.expectError(case.err, open(.session, file_path, mode, &refusal));
            var buffer: [512]u8 = undefined;
            const text = refusal.message(&buffer, case.err, file_path);
            try testing.expect(std.mem.startsWith(u8, text, file_path));
            try testing.expectEqualStrings(case.text, text[file_path.len + 2 ..]);
        }
        try testing.expectEqualSlices(u8, &before, &(try file_digest(file_path)));
    }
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
