//! `<state>/server.db`: the server's own global data. `kv` holds small keyed values (prefix
//! pins, context folds), `ask_log` the questions the agent asked and their answers, and
//! `model_price` the prices that spend reads (spend/prices.zig owns its rows).
//!
//! One global file, not one per project: an answer search spans every project and puts the
//! current working folder first, and prices belong to a provider and a model, not a project.
//! The server never opens the client's ymir.db; nothing from it is imported.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const store = @import("store.zig");
const sqlite = @import("sqlite.zig");
const paths = @import("../platform/paths.zig");

const Db = store.Db;

/// The file name under the global state root.
pub const FILE_NAME = "server.db";
/// The most rows one answer search reads before its word filter.
pub const ASK_SCAN_MAX: u32 = 2000;
/// The most answers one search returns.
pub const ASK_RESULTS_MAX: u32 = 200;

/// Opens (and on first use makes) `server.db` under the state root of `layout`.
pub fn open(io: std.Io, gpa: Allocator, os: paths.Os, layout: *const paths.StateLayout, refusal: *store.Refusal) (store.OpenError || paths.Error || error{CannotMakeFolder})!Db {
    std.Io.Dir.cwd().createDirPath(io, layout.root) catch return error.CannotMakeFolder;
    const path = try layout.file(gpa, os, FILE_NAME);
    defer gpa.free(path);
    const path_z = try gpa.dupeSentinel(u8, path, 0);
    defer gpa.free(path_z);
    return store.open(.server, path_z, .read_write, refusal);
}

pub fn kv_put(db: Db, key: []const u8, value: []const u8, now_ms: i64) sqlite.Error!void {
    assert(key.len > 0);
    var statement = try db.prepare("INSERT INTO kv (key, value, at) VALUES (?, ?, ?) " ++
        "ON CONFLICT(key) DO UPDATE SET value = excluded.value, at = excluded.at");
    defer statement.finalize();
    try statement.bind_text(1, key);
    try statement.bind_blob(2, value);
    try statement.bind_int(3, now_ms);
    _ = try statement.step();
}

/// The value of `key` in `gpa`, or null.
pub fn kv_get(db: Db, gpa: Allocator, key: []const u8) (sqlite.Error || Allocator.Error)!?[]u8 {
    var statement = try db.prepare("SELECT value FROM kv WHERE key = ?");
    defer statement.finalize();
    try statement.bind_text(1, key);
    if (!try statement.step()) return null;
    return try gpa.dupe(u8, statement.column_blob(0));
}

pub const AskEntry = struct {
    at: i64,
    cwd: []const u8,
    key: []const u8,
    question: []const u8,
    answer: []const u8,
};

pub fn ask_log_put(db: Db, entry: AskEntry, session: []const u8) sqlite.Error!void {
    var statement = try db.prepare("INSERT INTO ask_log (at, cwd, session, key, question, answer) VALUES (?, ?, ?, ?, ?, ?)");
    defer statement.finalize();
    try statement.bind_int(1, entry.at);
    try statement.bind_text(2, entry.cwd);
    try statement.bind_text(3, session);
    try statement.bind_text(4, entry.key);
    try statement.bind_text(5, entry.question);
    try statement.bind_text(6, entry.answer);
    _ = try statement.step();
}

/// The newest answers of every project, those of `cwd` first. `query`: words that must all be
/// in the question, the answer or the key, any case ("" matches all). The result is in `arena`.
pub fn ask_log_find(db: Db, arena: Allocator, cwd: []const u8, query: []const u8, limit: u32) (sqlite.Error || Allocator.Error)![]AskEntry {
    const results_max = @min(limit, ASK_RESULTS_MAX);
    var statement = try db.prepare("SELECT at, cwd, key, question, answer FROM ask_log " ++
        "ORDER BY (cwd = ?) DESC, at DESC LIMIT " ++ std.fmt.comptimePrint("{d}", .{ASK_SCAN_MAX}));
    defer statement.finalize();
    try statement.bind_text(1, cwd);
    const words = try std.ascii.allocLowerString(arena, query);
    var out: std.ArrayList(AskEntry) = .empty;
    while (out.items.len < results_max and try statement.step()) {
        const question = statement.column_text(3);
        const answer = statement.column_text(4);
        const key = statement.column_text(2);
        if (!all_words_in(words, &.{ question, answer, key })) continue;
        try out.append(arena, .{
            .at = statement.column_int(0),
            .cwd = try arena.dupe(u8, statement.column_text(1)),
            .key = try arena.dupe(u8, key),
            .question = try arena.dupe(u8, question),
            .answer = try arena.dupe(u8, answer),
        });
    }
    return out.items;
}

/// The newest answer of `key` in `cwd` at `since_ms` or later, in `arena`; null: none.
pub fn ask_log_latest(db: Db, arena: Allocator, cwd: []const u8, key: []const u8, since_ms: i64) (sqlite.Error || Allocator.Error)!?[]const u8 {
    assert(key.len > 0);
    var statement = try db.prepare("SELECT answer FROM ask_log WHERE cwd = ? AND key = ? AND at >= ? ORDER BY at DESC LIMIT 1");
    defer statement.finalize();
    try statement.bind_text(1, cwd);
    try statement.bind_text(2, key);
    try statement.bind_int(3, since_ms);
    if (!try statement.step()) return null;
    return try arena.dupe(u8, statement.column_text(0));
}

/// True when each space-separated word of `words` (lower case) is in one of `fields`.
fn all_words_in(words: []const u8, fields: []const []const u8) bool {
    var iterator = std.mem.tokenizeAny(u8, words, " \t\r\n");
    while (iterator.next()) |word| {
        var found = false;
        for (fields) |field| {
            if (std.ascii.findIgnoreCase(field, word) != null) {
                found = true;
                break;
            }
        }
        if (!found) return false;
    }
    return true;
}

const testing = std.testing;

/// A private HOME with its state layout; the real `~/.ymir-zig` is never touched.
pub const TestHome = struct {
    tmp: testing.TmpDir,
    home: []u8,
    layout: paths.StateLayout,

    pub fn init() !TestHome {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [256]u8 = undefined;
        const relative = try std.fmt.bufPrint(&buffer, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
        const home = try paths.real_path(testing.allocator, testing.io, relative);
        errdefer testing.allocator.free(home);
        const layout = try paths.state_layout(testing.allocator, paths.Os.native, .{ .home = home, .local_app_data = home }, null, home);
        return .{ .tmp = tmp, .home = home, .layout = layout };
    }

    pub fn open_db(t: *TestHome) !Db {
        var refusal: store.Refusal = .{};
        return open(testing.io, testing.allocator, paths.Os.native, &t.layout, &refusal);
    }

    pub fn deinit(t: *TestHome) void {
        t.layout.deinit(testing.allocator);
        testing.allocator.free(t.home);
        t.tmp.cleanup();
    }
};

test "server db: a private HOME gets server.db with kv, ask_log and model_price at version 1" {
    var t = try TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();
    try testing.expectEqual(@as(u32, 1), try db.user_version());
    var statement = try db.prepare("SELECT group_concat(name, ',') FROM (SELECT name FROM sqlite_schema ORDER BY name)");
    defer statement.finalize();
    _ = try statement.step();
    try testing.expectEqualStrings("ask_log,ask_log_key,kv,model_price,sqlite_autoindex_kv_1,sqlite_autoindex_model_price_1", statement.column_text(0));
    // The file is under the private root, next to the other global databases.
    const path = try t.layout.file(testing.allocator, paths.Os.native, FILE_NAME);
    defer testing.allocator.free(path);
    try testing.expect(std.mem.startsWith(u8, path, t.home));
    try std.Io.Dir.cwd().access(testing.io, path, .{});
}

test "server db: a second open keeps the rows" {
    var t = try TestHome.init();
    defer t.deinit();
    {
        var db = try t.open_db();
        defer db.close();
        try kv_put(db, "prefix_pin:s1", "abc", 5);
        try kv_put(db, "prefix_pin:s1", "def", 6);
    }
    var db = try t.open_db();
    defer db.close();
    const value = (try kv_get(db, testing.allocator, "prefix_pin:s1")).?;
    defer testing.allocator.free(value);
    try testing.expectEqualStrings("def", value);
    try testing.expectEqual(@as(?[]u8, null), try kv_get(db, testing.allocator, "ctx_folds:s1"));
}

test "server db: an answer search spans every project with the current one first" {
    var t = try TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();
    try ask_log_put(db, .{ .at = 30, .cwd = "/other", .key = "db", .question = "Which database?", .answer = "SQLite" }, "s2");
    try ask_log_put(db, .{ .at = 10, .cwd = "/here", .key = "db", .question = "Which database engine?", .answer = "sqlite here" }, "s1");
    try ask_log_put(db, .{ .at = 20, .cwd = "/here", .key = "ui", .question = "Which toolkit?", .answer = "none" }, "s1");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const found = try ask_log_find(db, arena.allocator(), "/here", "SQLITE which", 10);
    try testing.expectEqual(@as(usize, 2), found.len);
    try testing.expectEqualStrings("/here", found[0].cwd);
    try testing.expectEqualStrings("/other", found[1].cwd);
    const all = try ask_log_find(db, arena.allocator(), "/other", "", 10);
    try testing.expectEqual(@as(usize, 3), all.len);
    try testing.expectEqualStrings("/other", all[0].cwd);
    // The current project's rows are newest first.
    try testing.expectEqual(@as(i64, 20), all[1].at);
}
