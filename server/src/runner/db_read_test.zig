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
