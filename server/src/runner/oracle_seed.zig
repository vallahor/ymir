//! The seed of an oracle: main's history, which the oracle session starts with. Main encodes
//! it when it asks for an oracle; `session/fork {side: oracle, seed}` writes it into the new
//! session's setting row `x-ymir/oracle`; the oracle's runner imports it once into its
//! `agent_message` rows and reports the import as `oracleImport`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const sqlite = @import("../store/sqlite.zig");
const store = @import("../store/store.zig");
const schema = @import("../store/schema.zig");
const codec = @import("../wire/codec.zig");
const transcript = @import("../agent/transcript.zig");
const MessageLog = @import("message_log.zig").MessageLog;
const frame = @import("../wire/frame.zig");

/// The setting row of an oracle session: `{seed, source}`.
pub const SETTING_KEY = "x-ymir/oracle";
pub const SEED_VERSION: u32 = 1;
/// The most bytes of a seed: it goes out in one event line, quoted once more.
pub const SEED_BYTES_MAX: usize = frame.MESSAGE_BYTES_MAX / 4;

const SeedType = enum { session };

const Envelope = struct {
    type: SeedType,
    oracleSeedVersion: u32,
    source: []const u8,
    generation: i64,
    id: []const u8,
    messages: []const []const u8,
};

/// Main's history from its last fold on, up to its newest user row: a turn that runs has
/// rows after it that a request cannot repeat (calls with no results yet). Null: the
/// history gives no seed (a bad row, or more than `SEED_BYTES_MAX`).
pub fn encode(arena: Allocator, db: sqlite.Db, source: []const u8, generation: u32) error{OutOfMemory}!?[]const u8 {
    var message_log: MessageLog = .{ .db = db };
    var loader: transcript.Loader = .{ .arena = arena };
    message_log.log().newest_fn.?(&message_log, loader.visit()) catch return null;
    if (loader.failure) |failure| switch (failure) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadRow, error.TooLarge => return null,
    };
    // The rows are the newest first.
    var first: i64 = if (loader.note) |note| note.n else std.math.maxInt(i64);
    var last: i64 = 0;
    for (loader.rows.items) |stored| {
        first = @min(first, stored.n);
        if (last == 0 and stored.row.kind == .user) last = stored.n;
    }
    if (last == 0) if (loader.note) |note| {
        last = note.n;
    };
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    w.print("{{\"type\":\"session\",\"oracleSeedVersion\":{d},\"source\":", .{SEED_VERSION}) catch return error.OutOfMemory;
    codec.write_string(w, source) catch return error.OutOfMemory;
    w.print(",\"generation\":{d},\"id\":", .{generation}) catch return error.OutOfMemory;
    const id = try std.fmt.allocPrint(arena, "{s}#{d}", .{ source, generation });
    codec.write_string(w, id) catch return error.OutOfMemory;
    w.writeAll(",\"messages\":[") catch return error.OutOfMemory;
    if (last > 0) {
        var statement = db.prepare("SELECT data FROM agent_message WHERE n >= ?1 AND n <= ?2 ORDER BY n") catch return null;
        defer statement.finalize();
        statement.bind_int(1, first) catch return null;
        statement.bind_int(2, last) catch return null;
        var count: u32 = 0;
        while (statement.step() catch return null) : (count += 1) {
            if (count >= transcript.ROWS_MAX) return null;
            if (count > 0) w.writeByte(',') catch return error.OutOfMemory;
            codec.write_string(w, statement.column_text(0)) catch return error.OutOfMemory;
            if (out.written().len > SEED_BYTES_MAX) return null;
        }
    }
    w.writeAll("]}") catch return error.OutOfMemory;
    if (out.written().len > SEED_BYTES_MAX) return null;
    return out.written();
}

/// What the oracle's runner reports as `oracleImport`. The fields are in name order, the
/// order of the other keys of `x-ymir/state`.
pub const Import = struct {
    /// A fixed reason; never seed content. Empty when `ok`.
    @"error": []const u8 = "",
    generation: i64 = 0,
    ok: bool = false,
    /// The seed's id: `<source>#<generation>`.
    seed: []const u8 = "",
    /// Main's session id.
    source: []const u8 = "",
};

pub const Imported = struct {
    report: Import,
    /// The rows went in now: the first open of the oracle.
    fresh: bool = false,
};

const Setting = struct { seed: []const u8 = "", source: []const u8 = "" };

/// The oracle setting row of a session db, its strings in `arena`; null: none (not an oracle).
fn setting_of(arena: Allocator, db: sqlite.Db) error{ OutOfMemory, Unreadable }!?Setting {
    var statement = db.prepare("SELECT value FROM setting WHERE key = ?1") catch return error.Unreadable;
    defer statement.finalize();
    statement.bind_text(1, SETTING_KEY) catch return error.Unreadable;
    if (!(statement.step() catch return error.Unreadable)) return null;
    return std.json.parseFromSliceLeaky(Setting, arena, statement.column_text(0), .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Unreadable,
    };
}

/// Main's session id when the session db at `path` is an oracle's; null: not an oracle, or
/// the file does not open.
pub fn source_of(arena: Allocator, path: [:0]const u8) ?[]const u8 {
    var db = sqlite.Db.open(path, .read_only) catch return null;
    defer db.close();
    const setting = (setting_of(arena, db) catch return null) orelse return null;
    if (setting.source.len == 0) return null;
    return setting.source;
}

/// Imports the seed of an oracle session into its `agent_message` rows, once: a reopened
/// oracle has its rows and does not read the seed again. Null: the session is not an oracle.
/// A failure is the import's `error`.
pub fn import(arena: Allocator, db: sqlite.Db, now_ms: i64) error{OutOfMemory}!?Imported {
    const setting = (setting_of(arena, db) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unreadable => return .{ .report = .{ .@"error" = "the oracle setting is unreadable" } },
    }) orelse return null;
    var imported: Imported = .{ .report = .{ .source = setting.source } };
    const result = &imported.report;
    const envelope = std.json.parseFromSliceLeaky(Envelope, arena, setting.seed, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            result.@"error" = "the seed envelope is invalid";
            return imported;
        },
    };
    if (envelope.oracleSeedVersion != SEED_VERSION) {
        result.@"error" = "the seed version is unknown";
        return imported;
    }
    if (setting.source.len == 0 or !std.mem.eql(u8, envelope.source, setting.source)) {
        result.@"error" = "the seed is of another session";
        return imported;
    }
    result.generation = envelope.generation;
    result.seed = envelope.id;
    imported.fresh = store_messages(db, envelope.messages, now_ms) catch {
        result.@"error" = "the seed was not stored";
        return imported;
    };
    result.ok = true;
    return imported;
}

/// True: the rows went in now; false: the session had rows already.
fn store_messages(db: sqlite.Db, messages: []const []const u8, now_ms: i64) !bool {
    var refusal: store.Refusal = .{};
    try store.ensure(db, schema.in_place.agent_message, &refusal);
    try db.begin_immediate();
    var committed = false;
    defer if (!committed) db.rollback();
    {
        var statement = try db.prepare("SELECT count(*) FROM agent_message");
        defer statement.finalize();
        _ = try statement.step();
        if (statement.column_int(0) > 0) return false;
    }
    var insert = try db.prepare("INSERT INTO agent_message (at, data) VALUES (?1, ?2)");
    defer insert.finalize();
    for (messages) |data| {
        try insert.bind_int(1, now_ms);
        try insert.bind_text(2, data);
        _ = try insert.step();
        insert.reset();
    }
    try db.commit();
    committed = true;
    return true;
}

const testing = std.testing;

fn memory_db() !sqlite.Db {
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    errdefer db.close();
    try db.exec(schema.in_place.agent_message.sql);
    try db.exec("CREATE TABLE setting (key TEXT PRIMARY KEY, value TEXT NOT NULL, author TEXT NOT NULL DEFAULT '', at INTEGER NOT NULL)");
    return db;
}

fn append(arena: Allocator, db: sqlite.Db, role: @import("../providers/types.zig").Role, text: []const u8) !void {
    var message_log: MessageLog = .{ .db = db };
    const rows = try transcript.rows_of(arena, .{ .role = role, .blocks = &.{.{ .text = text }} }, null, .{}, 1);
    for (rows) |row| _ = message_log.log().append_fn.?(&message_log, 1, row, 0);
}

fn set_seed(arena: Allocator, db: sqlite.Db, seed: []const u8, source: []const u8) !void {
    var value: std.Io.Writer.Allocating = .init(arena);
    try value.writer.writeAll("{\"seed\":");
    try codec.write_string(&value.writer, seed);
    try value.writer.writeAll(",\"source\":");
    try codec.write_string(&value.writer, source);
    try value.writer.writeByte('}');
    var statement = try db.prepare("INSERT OR REPLACE INTO setting (key, value, at) VALUES (?1, ?2, 1)");
    defer statement.finalize();
    try statement.bind_text(1, SETTING_KEY);
    try statement.bind_text(2, value.written());
    _ = try statement.step();
}

fn row_count(db: sqlite.Db) !i64 {
    var statement = try db.prepare("SELECT count(*) FROM agent_message");
    defer statement.finalize();
    _ = try statement.step();
    return statement.column_int(0);
}

test "oracle seed: main's history up to its newest user row goes into the oracle once" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var main = try memory_db();
    defer main.close();
    try append(arena, main, .user, "which db?");
    try append(arena, main, .assistant, "project.db");
    try append(arena, main, .user, "and the port?");
    // The running turn's answer: not in the seed.
    try append(arena, main, .assistant, "half an answer");
    const seed = (try encode(arena, main, "s_main", 2)).?;
    try testing.expect(std.mem.find(u8, seed, "half an answer") == null);
    try testing.expect(std.mem.find(u8, seed, "and the port?") != null);

    var oracle = try memory_db();
    defer oracle.close();
    try testing.expectEqual(@as(?Imported, null), try import(arena, oracle, 5));
    try set_seed(arena, oracle, seed, "s_main");
    const imported = (try import(arena, oracle, 5)).?;
    try testing.expect(imported.fresh);
    const first = imported.report;
    try testing.expect(first.ok);
    try testing.expectEqualStrings("", first.@"error");
    try testing.expectEqual(@as(i64, 2), first.generation);
    try testing.expectEqualStrings("s_main#2", first.seed);
    try testing.expectEqualStrings("s_main", first.source);
    try testing.expectEqual(@as(i64, 3), try row_count(oracle));
    // A reopen: the rows are there, the seed is not read again.
    const again = (try import(arena, oracle, 6)).?;
    try testing.expect(again.report.ok);
    try testing.expect(!again.fresh);
    try testing.expectEqual(@as(i64, 3), try row_count(oracle));
    // The oracle's loader reads the imported history.
    var message_log: MessageLog = .{ .db = oracle };
    var loader: transcript.Loader = .{ .arena = arena };
    try message_log.log().newest_fn.?(&message_log, loader.visit());
    const loaded = try loader.finish();
    try testing.expectEqual(@as(usize, 3), loaded.messages.len);
    try testing.expectEqualStrings("which db?", loaded.messages[0].blocks[0].text);
}

test "oracle seed: a bad envelope, an unknown version and another session's seed are refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var oracle = try memory_db();
    defer oracle.close();
    const cases = [_]struct { seed: []const u8, why: []const u8 }{
        .{ .seed = "{}", .why = "the seed envelope is invalid" },
        .{ .seed = "{\"type\":\"other\",\"oracleSeedVersion\":1,\"source\":\"s_main\",\"generation\":1,\"id\":\"x\",\"messages\":[]}", .why = "the seed envelope is invalid" },
        .{ .seed = "{\"type\":\"session\",\"oracleSeedVersion\":9,\"source\":\"s_main\",\"generation\":1,\"id\":\"x\",\"messages\":[]}", .why = "the seed version is unknown" },
        .{ .seed = "{\"type\":\"session\",\"oracleSeedVersion\":1,\"source\":\"s_other\",\"generation\":1,\"id\":\"x\",\"messages\":[]}", .why = "the seed is of another session" },
    };
    for (cases) |case| {
        try set_seed(arena, oracle, case.seed, "s_main");
        const result = (try import(arena, oracle, 5)).?.report;
        try testing.expect(!result.ok);
        try testing.expectEqualStrings(case.why, result.@"error");
    }
    try testing.expectEqual(@as(i64, 0), try row_count(oracle));
}

test "oracle seed: an empty history gives a seed with no messages" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var main = try memory_db();
    defer main.close();
    const seed = (try encode(arena_state.allocator(), main, "s_main", 1)).?;
    try testing.expectEqualStrings("{\"type\":\"session\",\"oracleSeedVersion\":1,\"source\":\"s_main\",\"generation\":1,\"id\":\"s_main#1\",\"messages\":[]}", seed);
}
