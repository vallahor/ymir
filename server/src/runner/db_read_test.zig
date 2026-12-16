//! Tests of the transcript{} reads of db_read.zig.

const std = @import("std");
const db_read = @import("db_read.zig");
const Query = @import("../subagent/query.zig");
const sqlite = @import("../store/sqlite.zig");
const schema = @import("../store/schema.zig");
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

test "db read: sqlite_master on session and external DBs lists only readable tables and columns" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const io = testing.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    var project = try fixture_db(tmp.dir, arena, "project.db");
    defer project.close();
    try project.exec(
        \\CREATE TABLE run(id TEXT, session TEXT, plan TEXT, answer TEXT);
        \\INSERT INTO run VALUES ('yw_1', 's_1', '', 'ok');
    );
    var session = try fixture_db(tmp.dir, arena, "session.db");
    defer session.close();
    try session.exec(
        \\CREATE TABLE meta(k INTEGER PRIMARY KEY, id TEXT);
        \\INSERT INTO meta VALUES (0, 's_1');
        \\CREATE TABLE agent_message(n INTEGER PRIMARY KEY, at INTEGER, data TEXT);
        \\INSERT INTO agent_message VALUES (1, 10, '{"text":"mentions sqlite_master literal"}');
        \\CREATE TABLE item(id INTEGER PRIMARY KEY, data TEXT);
        \\CREATE TABLE entry(id INTEGER, secret TEXT);
        \\CREATE TABLE vault(id INTEGER, token TEXT);
    );
    var external = try fixture_db(tmp.dir, arena, "app.db");
    defer external.close();
    try external.exec(
        \\CREATE TABLE widgets(id INTEGER PRIMARY KEY, title TEXT, api_key TEXT);
        \\INSERT INTO widgets VALUES (1, 'alpha', 'super-secret');
        \\CREATE TABLE credentials(id INTEGER, password TEXT);
    );
    const place: Query.Place = .{
        .project = project,
        .planner = project,
        .session = session.filename(),
        .caller = .{ .id = "sup:s_1", .session = "s_1", .cwd = root },
    };
    const stop: std.atomic.Value(bool) = .init(false);

    // 1. Own session DB: sqlite_master succeeds and hides disallowed/credential tables.
    const sess_cat = try db_read.db(
        place,
        io,
        arena,
        "{\"name\":\"session\",\"sql\":" ++
            "\"SELECT name, sql FROM sqlite_master WHERE type='table' ORDER BY name\"}",
        &stop,
        null,
        .{},
    );
    try testing.expect(!sess_cat.failed);
    try testing.expect(std.mem.find(u8, sess_cat.text, "agent_message") != null);
    try testing.expect(std.mem.find(u8, sess_cat.text, "item") != null);
    try testing.expect(std.mem.find(u8, sess_cat.text, "entry") == null);
    try testing.expect(std.mem.find(u8, sess_cat.text, "vault") == null);

    // 2. Filtering for hidden tables returns 0 rows.
    const sess_hidden = try db_read.db(
        place,
        io,
        arena,
        "{\"name\":\"session\",\"sql\":" ++
            "\"SELECT name FROM sqlite_master WHERE name IN ('entry','vault')\"}",
        &stop,
        null,
        .{},
    );
    try testing.expect(!sess_hidden.failed);
    try testing.expectEqualStrings("name\n(0 rows)", sess_hidden.text);
    // 3. String literal mentioning sqlite_master queries the real data table,
    // not the catalog workspace.
    const lit = try db_read.db(
        place,
        io,
        arena,
        "{\"name\":\"session\",\"sql\":" ++
            "\"SELECT n FROM agent_message WHERE data LIKE '%sqlite_master%'\"}",
        &stop,
        null,
        .{},
    );
    try testing.expect(!lit.failed);
    try testing.expect(std.mem.find(u8, lit.text, "1") != null);

    // 4. Joining sqlite_master with a data table gives an actionable schema=true refusal.
    const joined = try db_read.db(
        place,
        io,
        arena,
        "{\"name\":\"session\",\"sql\":" ++
            "\"SELECT m.name FROM sqlite_master m JOIN agent_message a ON a.n = 1\"}",
        &stop,
        null,
        .{},
    );
    try testing.expect(joined.failed);
    try testing.expect(std.mem.find(u8, joined.text, "schema=true") != null);

    // 5. Writes referencing sqlite_master stay refused.
    const del = try db_read.db(
        place,
        io,
        arena,
        "{\"name\":\"session\",\"sql\":\"DELETE FROM sqlite_master\"}",
        &stop,
        null,
        .{},
    );
    try testing.expect(del.failed);

    // 6. External DB: sqlite_master lists widgets without api_key column and hides credentials.
    const ext_cat = try db_read.db(
        place,
        io,
        arena,
        "{\"name\":\"app.db\",\"sql\":" ++
            "\"SELECT name, sql FROM sqlite_master WHERE type='table' ORDER BY name\"}",
        &stop,
        null,
        .{},
    );
    try testing.expect(!ext_cat.failed);
    try testing.expect(std.mem.find(u8, ext_cat.text, "widgets") != null);
    try testing.expect(std.mem.find(u8, ext_cat.text, "title") != null);
    try testing.expect(std.mem.find(u8, ext_cat.text, "api_key") == null);
    try testing.expect(std.mem.find(u8, ext_cat.text, "credentials") == null);
}

test "db read: transcript bounds JSON payload below 1 MiB for large escaped messages" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const io = testing.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    var project = try fixture_db(tmp.dir, arena, "project.db");
    defer project.close();
    try project.exec(
        \\CREATE TABLE run(id TEXT, session TEXT, plan TEXT, answer TEXT);
        \\INSERT INTO run VALUES ('yw_1', 's_1', '', 'ok');
    );
    var session = try fixture_db(tmp.dir, arena, "session.db");
    defer session.close();
    try session.exec(
        \\CREATE TABLE meta(k INTEGER PRIMARY KEY, id TEXT);
        \\INSERT INTO meta VALUES (0, 's_1');
        \\CREATE TABLE agent_message(n INTEGER PRIMARY KEY, at INTEGER, data TEXT);
    );
    // Build a 3800-byte payload heavy in quotes/newlines/backslashes so JSON escaping expands it.
    var payload_buf: [3800]u8 = undefined;
    for (&payload_buf, 0..) |*ch, idx| {
        ch.* = switch (idx % 4) {
            0 => '"',
            1 => '\\',
            2 => '\n',
            else => 'a',
        };
    }
    const row_json = try std.json.Stringify.valueAlloc(arena, .{
        .role = "toolResult",
        .content = &[_]struct { type: []const u8, text: []const u8 }{
            .{ .type = "text", .text = &payload_buf },
        },
    }, .{});
    try session.exec("BEGIN");
    var ins = try session.prepare("INSERT INTO agent_message VALUES (?1, ?2, ?3)");
    defer ins.finalize();
    for (1..401) |i| {
        ins.reset();
        try ins.bind_int(1, @intCast(i));
        try ins.bind_int(2, @intCast(i));
        try ins.bind_text(3, row_json);
        _ = try ins.step();
    }
    try session.exec("COMMIT");

    const place: Query.Place = .{
        .project = project,
        .planner = project,
        .session = session.filename(),
        .caller = .{ .id = "sup:s_1", .session = "s_1", .cwd = root },
    };
    const stop: std.atomic.Value(bool) = .init(false);

    const last_res = try db_read.transcript(
        place,
        io,
        arena,
        "{\"id\":\"session\",\"role\":\"toolResult\",\"last\":400,\"limit\":200}",
        &stop,
        null,
        .{},
    );
    try testing.expect(!last_res.failed);
    try testing.expect(last_res.details_json.len <= db_read.TRANSCRIPT_DETAILS_BYTES_MAX);
    try testing.expect(last_res.details_json.len < db_read.VALUE_BYTES_MAX);
    const parsed_last = try std.json.parseFromSliceLeaky(struct {
        items: []const struct { n: i64 },
        more: bool,
    }, arena, last_res.details_json, .{ .ignore_unknown_fields = true });
    try testing.expect(parsed_last.more);
    try testing.expect(parsed_last.items.len > 0);
    try testing.expectEqual(@as(i64, 400), parsed_last.items[parsed_last.items.len - 1].n);

    const fwd_res = try db_read.transcript(
        place,
        io,
        arena,
        "{\"id\":\"session\",\"role\":\"toolResult\",\"limit\":400}",
        &stop,
        null,
        .{},
    );
    try testing.expect(!fwd_res.failed);
    try testing.expect(fwd_res.details_json.len <= db_read.TRANSCRIPT_DETAILS_BYTES_MAX);
    try testing.expect(fwd_res.details_json.len < db_read.VALUE_BYTES_MAX);
    const parsed_fwd = try std.json.parseFromSliceLeaky(struct {
        items: []const struct { n: i64 },
        more: bool,
    }, arena, fwd_res.details_json, .{ .ignore_unknown_fields = true });
    try testing.expect(parsed_fwd.more);
    try testing.expect(parsed_fwd.items.len > 0);
    try testing.expectEqual(@as(i64, 1), parsed_fwd.items[0].n);
}

test "db read: transcript items expose is_error from agent_message isError" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const io = testing.io;

    var project = try fixture_db(tmp.dir, arena, "project.db");
    defer project.close();
    var session = try fixture_db(tmp.dir, arena, "session.db");
    defer session.close();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    try session.exec(
        \\CREATE TABLE meta(k INTEGER PRIMARY KEY, id TEXT);
        \\INSERT INTO meta VALUES (0, 's_1');
        \\CREATE TABLE agent_message(n INTEGER PRIMARY KEY, at INTEGER, data TEXT);
        \\INSERT INTO agent_message VALUES
        \\ (1, 10, '{"role":"toolResult","toolName":"codemode","isError":false,"content":"ok"}'),
        \\ (2, 20, '{"role":"toolResult","toolName":"codemode","isError":true,"content":"boom"}'),
        \\ (3, 30, '{"role":"user","content":"hi"}');
    );
    const place: Query.Place = .{
        .project = project,
        .planner = project,
        .session = session.filename(),
        .caller = .{ .id = "sup:s_1", .session = "s_1", .cwd = root },
    };
    const stop: std.atomic.Value(bool) = .init(false);
    const res = try db_read.transcript(
        place,
        io,
        arena,
        "{\"id\":\"session\",\"limit\":10}",
        &stop,
        null,
        .{},
    );
    try testing.expect(!res.failed);
    const parsed = try std.json.parseFromSliceLeaky(struct {
        items: []const struct { n: i64, is_error: bool },
    }, arena, res.details_json, .{ .ignore_unknown_fields = true });
    try testing.expectEqual(@as(usize, 3), parsed.items.len);
    try testing.expect(!parsed.items[0].is_error);
    try testing.expect(parsed.items[1].is_error);
    try testing.expect(!parsed.items[2].is_error);
}

test "db read: project schema=true omits unreadable tables and of= scopes cross-session SQL" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const io = testing.io;

    try tmp.dir.createDirPath(io, "repo/.ymir/local/sessions/s_one");
    try tmp.dir.createDirPath(io, "repo/.ymir/local/sessions/s_two");
    const root = try tmp.dir.realPathFileAlloc(io, "repo", arena);
    const local = try std.fs.path.join(arena, &.{ root, ".ymir", "local" });

    var project = try sqlite.Db.open(
        try std.fs.path.joinZ(arena, &.{ local, "project.db" }),
        .read_write_create,
    );
    defer project.close();
    for (schema.of(.project).objects) |object| try project.exec(object.sql);
    try project.exec(
        \\INSERT INTO run(id,parent,name,state,created,data,session,plan,step,answer) VALUES
        \\  ('yw_a','sup:s_one','sub-a','done',10,'{}','s_one','',0,'a answer'),
        \\  ('yw_x','sup:s_two','sub-x','done',20,'{}','s_two','',0,'x answer');
        \\INSERT INTO setting(key, value, author, at) VALUES
        \\  ('env', '{"API":"top-secret"}', 'u', 1),
        \\  ('model', '"m/1"', 'u', 1);
    );

    var planner = try sqlite.Db.open(
        try std.fs.path.joinZ(arena, &.{ local, "planner.db" }),
        .read_write_create,
    );
    defer planner.close();
    for (schema.of(.planner).objects) |object| try planner.exec(object.sql);
    try planner.exec(
        \\INSERT INTO plan(id, cwd, session, title, state, created, updated) VALUES
        \\  (1, '/repo', 's_one', 'plan one', 1, 1, 1),
        \\  (2, '/repo', 's_two', 'plan two', 1, 2, 2);
    );

    const s_one_path = try std.fs.path.joinZ(arena, &.{ local, "sessions/s_one/session.db" });
    {
        var s1 = try sqlite.Db.open(s_one_path, .read_write_create);
        defer s1.close();
        try s1.exec(
            \\CREATE TABLE meta(k INTEGER PRIMARY KEY, id TEXT);
            \\INSERT INTO meta VALUES (0, 's_one');
            \\CREATE TABLE agent_message(n INTEGER PRIMARY KEY, at INTEGER, data TEXT);
        );
    }
    const s_two_path = try std.fs.path.joinZ(arena, &.{ local, "sessions/s_two/session.db" });
    {
        var s2 = try sqlite.Db.open(s_two_path, .read_write_create);
        defer s2.close();
        try s2.exec(
            \\CREATE TABLE meta(k INTEGER PRIMARY KEY, id TEXT);
            \\INSERT INTO meta VALUES (0, 's_two');
            \\CREATE TABLE agent_message(n INTEGER PRIMARY KEY, at INTEGER, data TEXT);
            \\INSERT INTO agent_message VALUES (1, 100, '{"role":"user","content":"hi s_two"}');
        );
    }

    const place: Query.Place = .{
        .project = project,
        .planner = planner,
        .session = s_one_path,
        .caller = .{ .id = "sup:s_one", .session = "s_one", .cwd = root },
        .io = io,
        .root = root,
    };
    const stop: std.atomic.Value(bool) = .init(false);

    // 1. project schema=true lists only readable PROJECT_RULES tables, never session/share/etc.
    const proj_schema = try db_read.db(
        place,
        io,
        arena,
        "{\"name\":\"project\",\"schema\":true}",
        &stop,
        null,
        .{},
    );
    try testing.expect(!proj_schema.failed);
    try testing.expect(std.mem.find(u8, proj_schema.text, "run: ") != null);
    try testing.expect(std.mem.find(u8, proj_schema.text, "run_summary: ") != null);
    try testing.expect(std.mem.find(u8, proj_schema.text, "mail: ") != null);
    try testing.expect(std.mem.find(u8, proj_schema.text, "session: ") == null);
    try testing.expect(std.mem.find(u8, proj_schema.text, "share: ") == null);
    try testing.expect(std.mem.find(u8, proj_schema.text, "approval: ") == null);
    try testing.expect(std.mem.find(u8, proj_schema.text, "token_hash") == null);

    // 2. db="project", of="s_two" scopes to s_two's runs and hides env/secrets.
    const cross_proj = try db_read.db(
        place,
        io,
        arena,
        "{\"name\":\"project\",\"of\":\"s_two\",\"sql\":\"SELECT id FROM run ORDER BY id\"}",
        &stop,
        null,
        .{},
    );
    try testing.expect(!cross_proj.failed);
    try testing.expect(std.mem.find(u8, cross_proj.text, "Data of session s_two") != null);
    try testing.expect(std.mem.find(u8, cross_proj.text, "yw_x") != null);
    try testing.expect(std.mem.find(u8, cross_proj.text, "yw_a") == null);

    const cross_set = try db_read.db(
        place,
        io,
        arena,
        "{\"name\":\"project\",\"of\":\"s_two\",\"sql\":\"SELECT key FROM setting ORDER BY key\"}",
        &stop,
        null,
        .{},
    );
    try testing.expect(!cross_set.failed);
    try testing.expect(std.mem.find(u8, cross_set.text, "model") != null);
    try testing.expect(std.mem.find(u8, cross_set.text, "env") == null);

    // 3. db="planner" and db="session" with of="s_two" scope to s_two.
    const cross_plan = try db_read.db(
        place,
        io,
        arena,
        "{\"name\":\"planner\",\"of\":\"s_two\",\"sql\":\"SELECT title FROM plan ORDER BY id\"}",
        &stop,
        null,
        .{},
    );
    try testing.expect(!cross_plan.failed);
    try testing.expect(std.mem.find(u8, cross_plan.text, "Data of session s_two") != null);
    try testing.expect(std.mem.find(u8, cross_plan.text, "plan two") != null);
    try testing.expect(std.mem.find(u8, cross_plan.text, "plan one") == null);

    const cross_sess = try db_read.db(
        place,
        io,
        arena,
        "{\"name\":\"session\",\"of\":\"s_two\",\"sql\":\"SELECT n FROM agent_message\"}",
        &stop,
        null,
        .{},
    );
    try testing.expect(!cross_sess.failed);
    try testing.expect(std.mem.find(u8, cross_sess.text, "Data of session s_two") != null);

    // 4. Locking s_two refuses of="s_two" on project, planner, and session.
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/.ymir/local/sessions/s_two/settings.json",
        .data = "{\"cross_read\":\"locked\"}",
    });
    for ([_][]const u8{
        "{\"name\":\"project\",\"of\":\"s_two\",\"sql\":\"SELECT id FROM run\"}",
        "{\"name\":\"planner\",\"of\":\"s_two\",\"sql\":\"SELECT title FROM plan\"}",
        "{\"name\":\"session\",\"of\":\"s_two\",\"sql\":\"SELECT n FROM agent_message\"}",
    }) |req| {
        const locked = try db_read.db(place, io, arena, req, &stop, null, .{});
        try testing.expect(locked.failed);
        try testing.expect(
            std.mem.find(u8, locked.text, "locked by its session settings (cross_read)") != null,
        );
    }

    // 5. Invalid of= id and of= with non-Ymir db name are refused clearly.
    const bad_id = try db_read.db(
        place,
        io,
        arena,
        "{\"name\":\"project\",\"of\":\"bad\",\"sql\":\"SELECT 1\"}",
        &stop,
        null,
        .{},
    );
    try testing.expect(bad_id.failed);
    try testing.expect(std.mem.find(u8, bad_id.text, "of is a session or run id") != null);

    const bad_db = try db_read.db(
        place,
        io,
        arena,
        "{\"name\":\"other.db\",\"of\":\"s_two\",\"sql\":\"SELECT 1\"}",
        &stop,
        null,
        .{},
    );
    try testing.expect(bad_db.failed);
    try testing.expect(std.mem.find(u8, bad_db.text, "of= applies to db=") != null);
}
