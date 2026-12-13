//! Tests of the transcript{} reads of db_read.zig.

const std = @import("std");
const db_read = @import("db_read.zig");
const Query = @import("../subagent/query.zig");
const sqlite = @import("../store/sqlite.zig");
const assert = std.debug.assert;
const testing = std.testing;

fn fixture_db(dir: std.Io.Dir, arena: std.mem.Allocator, name: []const u8) !sqlite.Db {
    const root = try dir.realPathFileAlloc(testing.io, ".", arena);
    const path = try std.fs.path.join(arena, &.{ root, name });
    return sqlite.Db.open(try arena.dupeSentinel(u8, path, 0), .read_write_create);
}

test "db read: a message over the value limit is named and the other messages are read" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var project = try fixture_db(tmp.dir, arena, "project.db");
    defer project.close();
    var session = try fixture_db(tmp.dir, arena, "session.db");
    defer session.close();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    try project.exec(
        \\CREATE TABLE run(id TEXT, session TEXT, plan TEXT, answer TEXT, password TEXT);
        \\INSERT INTO run VALUES ('yw_1', 's_1', '', 'own answer', '');
    );
    // Message 2 holds 33 bytes of JSON around a content of db_read.VALUE_BYTES_MAX bytes.
    comptime assert(db_read.VALUE_BYTES_MAX == 1048576);
    try session.exec(
        \\CREATE TABLE agent_message(n INTEGER PRIMARY KEY, at INTEGER, data TEXT);
        \\INSERT INTO agent_message VALUES
        \\ (1, 11, '{"role":"user","content":"before"}'),
        \\ (2, 12, '{"role":"assistant","content":"' || printf('%.*c', 1048576, 'x') || '"}'),
        \\ (3, 13, '{"role":"user","content":"after"}');
    );
    const place: Query.Place = .{
        .project = project,
        .planner = project,
        .session = session.filename(),
        .caller = .{ .id = "sup:s_1", .session = "s_1", .cwd = root },
    };
    const stop: std.atomic.Value(bool) = .init(false);
    for ([_][]const u8{ "{}", "{\"last\":2000}", "{\"limit\":2000}" }) |args| {
        const all = try db_read.transcript(place, testing.io, arena, args, &stop, null, .{});
        try testing.expect(!all.failed);
        try testing.expectEqualStrings("#1 user: before\n" ++
            "#2 ?: (not read: 1048609 bytes, over the limit of 1048576 bytes)\n" ++
            "#3 user: after", all.text);
    }
    // Another read over a limit is refused with the limits, not with the error name.
    const refused = try db_read.refusal(arena, "transcript", error.TooBig);
    try testing.expect(refused.failed);
    try testing.expectEqualStrings("transcript: a value over 1048576 bytes, or a table over " ++
        "1000000 rows, is not read; octet_length(col) reads the size of a value", refused.text);
}

test "db read: a transcript count over the row maximum names the maximum" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var project = try fixture_db(tmp.dir, arena, "project.db");
    defer project.close();
    var session = try fixture_db(tmp.dir, arena, "session.db");
    defer session.close();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    try project.exec(
        \\CREATE TABLE run(id TEXT, session TEXT, plan TEXT, answer TEXT, password TEXT);
        \\INSERT INTO run VALUES ('yw_1', 's_1', '', 'own answer', '');
    );
    // One message more than db_read.ROWS_MAX.
    comptime assert(db_read.ROWS_MAX == 2000);
    try session.exec(
        \\CREATE TABLE agent_message(n INTEGER PRIMARY KEY, at INTEGER, data TEXT);
        \\WITH RECURSIVE k(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM k WHERE n<2001)
        \\INSERT INTO agent_message SELECT n, n, '{"role":"user","content":"m'||n||'"}' FROM k;
    );
    const place: Query.Place = .{
        .project = project,
        .planner = project,
        .session = session.filename(),
        .caller = .{ .id = "sup:s_1", .session = "s_1", .cwd = root },
    };
    const stop: std.atomic.Value(bool) = .init(false);
    const limit_args = "{\"limit\":5000}";
    const first = try db_read.transcript(place, testing.io, arena, limit_args, &stop, null, .{});
    try testing.expect(!first.failed);
    try testing.expect(std.mem.startsWith(u8, first.text, "#1 user: m1\n"));
    try testing.expect(std.mem.endsWith(u8, first.text, "\n#2000 user: m2000\n" ++
        "… more (from=2001)\n" ++
        "… limit=5000 is over the maximum of 2000 rows; this call reads at most 2000"));
    const last_args = "{\"last\":5000}";
    const newest = try db_read.transcript(place, testing.io, arena, last_args, &stop, null, .{});
    try testing.expect(!newest.failed);
    try testing.expect(std.mem.startsWith(u8, newest.text, "#2 user: m2\n"));
    try testing.expect(std.mem.endsWith(u8, newest.text, "\n#2001 user: m2001\n" ++
        "… last=5000 is over the maximum of 2000 rows; this call reads at most 2000"));
    // A count over the maximum that the messages do not reach has no note.
    const tail_args = "{\"from\":2000,\"limit\":5000}";
    const all = try db_read.transcript(place, testing.io, arena, tail_args, &stop, null, .{});
    try testing.expect(!all.failed);
    try testing.expectEqualStrings("#2000 user: m2000\n#2001 user: m2001", all.text);
}

test "db read: CTE and recursive CTE succeed while writes, views, and denied tables fail" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);

    var project = try fixture_db(tmp.dir, arena, "project.db");
    defer project.close();
    var session = try fixture_db(tmp.dir, arena, "session.db");
    defer session.close();
    try session.exec(
        \\CREATE TABLE meta(k INTEGER PRIMARY KEY, id TEXT);
        \\INSERT INTO meta VALUES (0, 's_cte');
        \\CREATE TABLE agent_message(id INTEGER PRIMARY KEY, role TEXT, text TEXT);
        \\INSERT INTO agent_message VALUES (1, 'user', 'alpha'), (2, 'assistant', 'beta');
        \\CREATE TABLE share(id INTEGER PRIMARY KEY, secret TEXT);
        \\INSERT INTO share VALUES (1, 'top-secret');
        \\CREATE TABLE vault(id INTEGER PRIMARY KEY, token TEXT);
        \\INSERT INTO vault VALUES (1, 'vault-tok');
        \\CREATE TABLE session(id INTEGER PRIMARY KEY, note TEXT);
        \\INSERT INTO session VALUES (1, 'private-session');
        \\CREATE VIEW leak AS SELECT id, secret FROM share;
    );

    var ext = try fixture_db(tmp.dir, arena, "app.db");
    defer ext.close();
    try ext.exec(
        \\CREATE TABLE items(id INTEGER PRIMARY KEY, label TEXT);
        \\INSERT INTO items VALUES (1, 'one'), (2, 'two');
        \\CREATE TABLE credentials(id INTEGER PRIMARY KEY, token TEXT);
        \\INSERT INTO credentials VALUES (1, 'cred-1');
        \\CREATE VIEW leak AS SELECT id, token FROM credentials;
    );

    const place: Query.Place = .{
        .project = project,
        .planner = project,
        .session = session.filename(),
        .caller = .{ .id = "sup:s_cte", .session = "s_cte", .cwd = root },
    };
    const stop: std.atomic.Value(bool) = .init(false);
    const refusal = "db: only one SELECT (or a read-only PRAGMA such as table_info) runs " ++
        "here; writes, ATTACH and other pragmas are refused";

    // Allowed read-only CTE on session DB.
    const sess_cte = try db_read.db(
        place,
        testing.io,
        arena,
        "{\"name\":\"session\",\"sql\":" ++
            "\"WITH m AS (SELECT id, text FROM agent_message WHERE id=2) SELECT id, text FROM m\"}",
        &stop,
        null,
        .{},
    );
    try testing.expect(!sess_cte.failed);
    try testing.expect(std.mem.find(u8, sess_cte.text, "beta") != null);

    // Allowed recursive CTE on external DB.
    const rec_cte = try db_read.db(
        place,
        testing.io,
        arena,
        "{\"name\":\"app.db\",\"sql\":" ++
            "\"WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<3) " ++
            "SELECT n FROM c\"}",
        &stop,
        null,
        .{},
    );
    try testing.expect(!rec_cte.failed);
    try testing.expect(std.mem.find(u8, rec_cte.text, "3") != null);

    // Disallowed tables inside CTEs (vault, share, session, credentials) stay refused.
    for ([_][2][]const u8{
        .{ "session", "WITH t AS (SELECT id FROM vault) SELECT id FROM t" },
        .{ "session", "WITH t AS (SELECT id FROM share) SELECT id FROM t" },
        .{ "session", "WITH t AS (SELECT id FROM session) SELECT id FROM t" },
        .{ "session", "WITH leak AS (SELECT 1 AS id) SELECT id FROM main.leak" },
        .{ "app.db", "WITH t AS (SELECT id FROM credentials) SELECT id FROM t" },
        .{ "app.db", "WITH leak AS (SELECT 1 AS id) SELECT id FROM main.leak" },
        .{ "app.db", "WITH t AS (SELECT 1) INSERT INTO items VALUES (9, 'bad')" },
        .{ "app.db", "WITH t AS (SELECT 1) DELETE FROM items WHERE id = 1" },
    }) |case| {
        const req = try arena.print("{{\"name\":\"{s}\",\"sql\":\"{s}\"}}", .{ case[0], case[1] });
        const res = try db_read.db(place, testing.io, arena, req, &stop, null, .{});
        try testing.expect(res.failed);
        try testing.expectEqualStrings(refusal, res.text);
    }
}

test "db read: WAL-mode database without -wal or -shm reads cleanly" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "ro");
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    var project = try fixture_db(tmp.dir, arena, "project.db");
    defer project.close();
    const wal_path = try std.fs.path.join(arena, &.{ root, "ro", "wal_only.db" });
    {
        var wdb = try sqlite.Db.open(
            try arena.dupeSentinel(u8, wal_path, 0),
            .read_write_create,
        );
        defer wdb.close();
        try wdb.exec(
            \\PRAGMA journal_mode=WAL;
            \\CREATE TABLE items(id INTEGER PRIMARY KEY, label TEXT);
            \\INSERT INTO items VALUES (1, 'wal-alpha'), (2, 'wal-beta');
            \\PRAGMA wal_checkpoint(TRUNCATE);
        );
    }
    // Remove any sidecar files so only the WAL-header .db file remains.
    for ([_][]const u8{ "ro/wal_only.db-wal", "ro/wal_only.db-shm" }) |sidecar| {
        tmp.dir.deleteFile(io, sidecar) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }

    // Make the database and its folder read-only so SQLite cannot create a new -shm sidecar.
    var ro_file = try tmp.dir.openFile(io, "ro/wal_only.db", .{});
    try ro_file.setPermissions(io, .fromMode(0o444));
    ro_file.close(io);
    var ro_dir = try tmp.dir.openDir(io, "ro", .{});
    try ro_dir.setPermissions(io, .fromMode(0o555));
    defer {
        ro_dir.setPermissions(io, .fromMode(0o755)) catch |err|
            std.log.warn("wal test cleanup dir chmod failed: {t}", .{err});
        if (tmp.dir.openFile(io, "ro/wal_only.db", .{})) |f| {
            f.setPermissions(io, .fromMode(0o644)) catch |err|
                std.log.warn("wal test cleanup file chmod failed: {t}", .{err});
            f.close(io);
        } else |err| std.log.warn("wal test cleanup open failed: {t}", .{err});
        ro_dir.close(io);
    }
    const place: Query.Place = .{
        .project = project,
        .planner = project,
        .session = "",
        .caller = .{ .id = "sup:s_wal", .session = "s_wal", .cwd = root },
    };
    const stop: std.atomic.Value(bool) = .init(false);
    const res = try db_read.db(
        place,
        io,
        arena,
        "{\"name\":\"ro/wal_only.db\",\"sql\":\"SELECT id, label FROM items ORDER BY id\"}",
        &stop,
        null,
        .{},
    );
    try testing.expect(!res.failed);
    try testing.expect(std.mem.find(u8, res.text, "wal-alpha") != null);
    try testing.expect(std.mem.find(u8, res.text, "wal-beta") != null);
}
