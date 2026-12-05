//! The native agent's history rows in session.db `agent_message`: the runner gives the agent
//! this log, so the agent holds no store. A missing table has no rows.

const MessageLog = @This();

const std = @import("std");
const metric = @import("../metric.zig");
const sqlite = @import("../store/sqlite.zig");
const transcript = @import("../agent/transcript.zig");
const schema = @import("../store/schema.zig");

db: sqlite.Db,
/// The table exists. A session file gets `agent_message` at its first append, so a
/// session that never had a message has no table.
has_rows_table: bool = false,
has_request_table: bool = false,

pub fn log(message_log: *MessageLog) transcript.Log {
    return .{
        .context = message_log,
        .append_fn = append,
        .newest_fn = newest,
        .skills_fn = skill_rows,
        .request_sink = .session,
    };
}

pub fn record_request(
    log_store: *MessageLog,
    kind: types.RequestKind,
    time: types.RequestTime,
) void {
    log_store.insert_request(kind, time) catch |err| {
        std.log.warn("message log: provider request was not stored: {t}", .{err});
    };
}

fn insert_request(log_store: *MessageLog, kind: types.RequestKind, time: types.RequestTime) !void {
    const db = log_store.db;
    db.lock();
    defer db.unlock();
    if (!log_store.has_request_table) {
        try db.exec(schema.in_place.provider_request.sql);
        log_store.has_request_table = true;
    }
    var stmt = try db.prepare("INSERT INTO provider_request" ++
        " (kind, request_start_ms, request_end_ms, first_token_ms) VALUES (?,?,?,?)");
    defer stmt.finalize();
    try stmt.bind_text(1, @tagName(kind));
    try stmt.bind_int(2, time.request_start_ms);
    try stmt.bind_int(3, time.request_end_ms);
    if (time.first_token_ms) |ms| try stmt.bind_int(4, ms);
    _ = try stmt.step();
}

fn from(context: ?*anyopaque) *MessageLog {
    return @ptrCast(@alignCast(context.?));
}

/// Null: the row was not stored (a failure is logged).
fn append(context: ?*anyopaque, at_ms: i64, data: []const u8, ctx_window: u64) ?i64 {
    return from(context).insert(at_ms, data, ctx_window) catch |err| {
        std.log.warn("message log: a row was not stored: {t}", .{err});
        return null;
    };
}

fn insert(
    message_log: *MessageLog,
    at_ms: i64,
    data: []const u8,
    ctx_window: u64,
) sqlite.Error!?i64 {
    const db = message_log.db;
    // The runner's line thread writes events on this connection too. Its COMMIT fails while
    // the RETURNING statement below is active (between its step and its finalize), so the
    // connection lock is held until the statement ends.
    db.lock();
    defer db.unlock();
    if (!message_log.has_rows_table) {
        // An existing table stays as it is, so a file with another definition text keeps
        // its rows.
        if (!try has_table(db)) try db.exec(schema.in_place.agent_message.sql);
        message_log.has_rows_table = true;
    }
    var statement = try db.prepare(
        "INSERT INTO agent_message (at, data, ctx_window) VALUES (?, ?, ?) RETURNING n",
    );
    defer statement.finalize();
    try statement.bind_int(1, at_ms);
    try statement.bind_text(2, data);
    try statement.bind_int(3, @intCast(@min(ctx_window, std.math.maxInt(i64))));
    if (!try statement.step()) return null;
    return statement.column_int(0);
}

const SKILL_FILTER =
    \\CASE WHEN json_valid(data) THEN
    \\  coalesce(json_extract(data, '$.role') = 'custom' AND
    \\    json_extract(data, '$.customType') IN ('ymir-skill', 'ymir-skill-off',
    \\      'ymir-skill-select', 'ymir-skill-deselect', 'ymir-skill-drop'), 0)
    \\ELSE 0 END
;

fn skill_rows(context: ?*anyopaque, visit: transcript.Visit) error{LogFailed}!void {
    const SkillSession = @import("skill_session.zig");
    try rows(context, visit, "SELECT n, data FROM agent_message WHERE " ++
        SKILL_FILTER ++ " ORDER BY n", SkillSession.EVENTS_MAX);
}

fn newest(context: ?*anyopaque, visit: transcript.Visit) error{LogFailed}!void {
    try rows(context, visit, "SELECT n, data FROM agent_message WHERE NOT " ++
        SKILL_FILTER ++ " ORDER BY n DESC", transcript.ROWS_MAX);
}

fn rows(context: ?*anyopaque, visit: transcript.Visit, sql: [:0]const u8, limit: u32) error{LogFailed}!void {
    const db = from(context).db;
    db.lock();
    defer db.unlock();
    if (!(has_table(db) catch return error.LogFailed)) return;
    var statement = db.prepare(sql) catch return error.LogFailed;
    defer statement.finalize();
    // The loader stops at its own row limit; this bound only ends the loop.
    var pass: u32 = 0;
    while (pass <= limit) : (pass += 1) {
        const row = statement.step() catch return error.LogFailed;
        if (!row) return;
        if (!visit.row(statement.column_int(0), statement.column_text(1))) return;
    }
}

const SavedCost = struct {
    reported: f64 = 0,
    estimated: f64 = 0,
    known: i64 = 0,
    estimates: i64 = 0,
    unknown: i64 = 0,

    fn valid(cost: SavedCost) bool {
        return std.math.isFinite(cost.reported) and cost.reported >= 0 and
            std.math.isFinite(cost.estimated) and cost.estimated >= 0 and
            cost.known >= 0 and cost.estimates >= 0 and cost.unknown >= 0 and
            (cost.known > 0 or cost.estimates > 0 or cost.unknown > 0);
    }
};

const SavedAnswer = struct {
    input: ?i64 = null,
    output: ?i64 = null,
    cacheRead: ?i64 = null,
    cacheWrite: ?i64 = null,
    costAccounting: ?SavedCost = null,
    cost: ?struct { total: f64 = 0 } = null,

    fn accounting(answer: SavedAnswer) SavedCost {
        if (answer.costAccounting) |cost| return if (cost.valid()) cost else .{ .unknown = 1 };
        // Before costAccounting, only a positive total was known to be reported.
        if (answer.cost) |cost| {
            if (std.math.isFinite(cost.total) and cost.total > 0)
                return .{ .reported = cost.total, .known = 1 };
        }
        return .{ .unknown = 1 };
    }
};

pub const SavedUsage = struct {
    input: i64 = 0,
    output: i64 = 0,
    cache_read: i64 = 0,
    cache_write: i64 = 0,
    has_answers: bool = false,
    cost: SavedCost = .{},

    fn add(usage: *SavedUsage, answer: SavedAnswer) void {
        const input = @max(0, answer.input orelse 0);
        const output = @max(0, answer.output orelse 0);
        const cache_read = @max(0, answer.cacheRead orelse 0);
        const cache_write = @max(0, answer.cacheWrite orelse 0);
        usage.input +|= input;
        usage.output +|= output;
        usage.cache_read +|= cache_read;
        usage.cache_write +|= cache_write;
        usage.has_answers = true;
        const cost = answer.accounting();
        usage.cost.reported += cost.reported;
        usage.cost.estimated += cost.estimated;
        usage.cost.known +|= cost.known;
        usage.cost.estimates +|= cost.estimates;
        usage.cost.unknown +|= cost.unknown;
    }
};

/// Reads saved answer usage in order, including answers that a fold took out of the context.
/// The saved amounts do not change when the model price changes.
pub fn restore_usage(
    gpa: std.mem.Allocator,
    db: sqlite.Db,
) (sqlite.Error || error{ UsageLimit, OutOfMemory })!SavedUsage {
    if (!try has_table(db)) return .{};
    var statement = try db.prepare(
        \\SELECT json_extract(data, '$.usage') FROM agent_message
        \\WHERE CASE WHEN json_valid(data) THEN json_extract(data, '$.role') = 'assistant'
        \\  AND json_type(data, '$.usage') = 'object' ELSE 0 END ORDER BY n
    );
    defer statement.finalize();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var usage: SavedUsage = .{};
    for (0..transcript.ROWS_MAX) |_| {
        if (!try statement.step()) return usage;
        const answer = std.json.parseFromSliceLeaky(
            SavedAnswer,
            arena_state.allocator(),
            statement.column_text(0),
            .{ .ignore_unknown_fields = true },
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                _ = arena_state.reset(.retain_capacity);
                continue;
            },
        };
        usage.add(answer);
        _ = arena_state.reset(.retain_capacity);
    }
    if (try statement.step()) return error.UsageLimit;
    return usage;
}

fn has_table(db: sqlite.Db) sqlite.Error!bool {
    var statement = try db.prepare(
        "SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'agent_message'",
    );
    defer statement.finalize();
    return statement.step();
}

const testing = std.testing;
const types = @import("../providers/types.zig");

fn memory_db(with_table: bool) !sqlite.Db {
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    errdefer db.close();
    if (with_table) try db.exec(schema.in_place.agent_message.sql);
    return db;
}

fn load(arena: std.mem.Allocator, message_log: *MessageLog) !transcript.Assembled {
    var loader: transcript.Loader = .{ .arena = arena };
    try message_log.log().newest_fn.?(message_log, loader.visit());
    if (loader.failure) |failure| return failure.err();
    return loader.finish();
}

test "message log: an empty or a missing table gives an empty history" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for ([_]bool{ true, false }) |with_table| {
        var db = try memory_db(with_table);
        defer db.close();
        var message_log: MessageLog = .{ .db = db };
        const loaded = try load(arena_state.allocator(), &message_log);
        try testing.expectEqual(@as(usize, 0), loaded.messages.len);
    }
}

test "message log: saved usage counts folded answers and ignores other rows" {
    var db = try memory_db(true);
    defer db.close();
    var message_log: MessageLog = .{ .db = db };
    const data = [_][]const u8{
        "{\"role\":\"assistant\",\"content\":[],\"usage\":{\"input\":40,\"cost\":{\"total\":0.5}}}",
        "{\"role\":\"user\",\"content\":[],\"ymirFoldKeep\":3,\"usage\":{\"input\":900}}",
        "{\"role\":\"assistant\",\"content\":[],\"usage\":{\"input\":6,\"output\":2,\"cacheWrite\":9," ++
            "\"cost\":{\"total\":0},\"costAccounting\":{\"reported\":0,\"known\":1}}}",
        "{\"role\":\"assistant\",\"content\":[]}",
    };
    for (data) |row| _ = (try message_log.insert(5, row, 100)) orelse return error.NotStored;
    const saved = try restore_usage(testing.allocator, db);
    try testing.expectEqual(46, saved.input);
    try testing.expectEqual(2, saved.output);
    try testing.expectEqual(9, saved.cache_write);
    try testing.expect(saved.has_answers);
    try testing.expectEqual(0.5, saved.cost.reported);
    try testing.expectEqual(2, saved.cost.known);
    try testing.expectEqual(0, saved.cost.unknown);
}

test "message log: the first append makes a missing table; the rows load again" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var db = try memory_db(false);
    defer db.close();
    var message_log: MessageLog = .{ .db = db };
    const user = try transcript.rows_of(
        arena,
        .{ .role = .user, .blocks = &.{.{ .text = "one" }} },
        null,
        .{},
        5,
    );
    const answer = try transcript.rows_of(
        arena,
        .{ .role = .assistant, .blocks = &.{.{ .text = "a" }} },
        null,
        .{},
        6,
    );
    try testing.expectEqual(
        @as(?i64, 1),
        message_log.log().append_fn.?(&message_log, 5, user[0], 0),
    );
    // A new log on the same file (a reopened session) finds the table.
    var reopened: MessageLog = .{ .db = db };
    try testing.expectEqual(@as(?i64, 2), reopened.log().append_fn.?(&reopened, 6, answer[0], 0));
    const loaded = try load(arena, &reopened);
    try testing.expectEqual(@as(usize, 2), loaded.messages.len);
    try testing.expectEqualStrings("one", loaded.messages[0].blocks[0].text);
    try testing.expectEqual(types.Role.assistant, loaded.messages[1].role);
}

test "message log: rows go in with their window and come back in order; a bad row is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var db = try memory_db(true);
    defer db.close();
    var message_log: MessageLog = .{ .db = db };
    const transcript_log = message_log.log();
    const user = try transcript.rows_of(
        arena,
        .{ .role = .user, .blocks = &.{.{ .text = "one" }} },
        null,
        .{},
        5,
    );
    const answer = try transcript.rows_of(
        arena,
        .{ .role = .assistant, .blocks = &.{.{ .text = "a" }} },
        null,
        .{},
        6,
    );
    try testing.expectEqual(@as(?i64, 1), transcript_log.append_fn.?(&message_log, 5, user[0], 0));
    try testing.expectEqual(
        @as(?i64, 2),
        transcript_log.append_fn.?(&message_log, 6, answer[0], 200_000),
    );
    var statement = try db.prepare("SELECT at, ctx_window FROM agent_message WHERE n = 2");
    defer statement.finalize();
    try testing.expect(try statement.step());
    try testing.expectEqual(@as(i64, 6), statement.column_int(0));
    try testing.expectEqual(@as(i64, 200_000), statement.column_int(1));
    const loaded = try load(arena, &message_log);
    try testing.expectEqual(@as(usize, 2), loaded.messages.len);
    try testing.expectEqualStrings("one", loaded.messages[0].blocks[0].text);
    try testing.expectEqual(types.Role.assistant, loaded.messages[1].role);
    _ = transcript_log.append_fn.?(&message_log, 7, "{\"role\":\"user\",\"content\":42}", 0);
    try testing.expectError(error.BadRow, load(arena, &message_log));
}

/// The rows of the commit race test: enough for many interleavings of the two threads.
const RACE_ROWS: u32 = 4000;

/// The runner's line thread: one event transaction after another on the shared connection.
/// Counts the commits that fail.
fn commit_rounds(db: sqlite.Db, failed: *u32) void {
    for (0..RACE_ROWS) |_| {
        db.begin_immediate() catch {
            failed.* += 1;
            continue;
        };
        db.exec("INSERT INTO scratch DEFAULT VALUES") catch {
            db.rollback();
            failed.* += 1;
            continue;
        };
        db.commit() catch {
            db.rollback();
            failed.* += 1;
        };
    }
}

// no reference test: git -C odin/ymir grep -n "agent_message" a0301b53d -- 'src/*_test.odin'
// has no test of two threads on one connection (the reference agent has its own connection,
// agent_core/session.odin:30).
test "message log: a row insert on the shared connection never fails a commit of another thread" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var db = try memory_db(true);
    defer db.close();
    try db.exec("CREATE TABLE scratch (n INTEGER PRIMARY KEY)");
    var message_log: MessageLog = .{ .db = db };
    const user = try transcript.rows_of(
        arena_state.allocator(),
        .{ .role = .user, .blocks = &.{.{ .text = "one" }} },
        null,
        .{},
        5,
    );
    var failed: u32 = 0;
    const thread = try std.Thread.spawn(.{}, commit_rounds, .{ db, &failed });
    var stored: u32 = 0;
    for (0..RACE_ROWS) |_| {
        if (message_log.log().append_fn.?(&message_log, 5, user[0], 0) != null) stored += 1;
    }
    thread.join();
    try testing.expectEqual(RACE_ROWS, stored);
    try testing.expectEqual(@as(u32, 0), failed);
}

const InsertLockProbe = struct {
    const DatabaseHandle = @FieldType(sqlite.Db, "handle");
    const TraceCallback = *const fn (
        c_uint,
        ?*anyopaque,
        ?*anyopaque,
        ?*anyopaque,
    ) callconv(.c) c_int;
    extern fn sqlite3_trace_v2(DatabaseHandle, c_uint, TraceCallback, *InsertLockProbe) c_int;
    extern fn sqlite3_db_mutex(DatabaseHandle) ?*anyopaque;
    extern fn sqlite3_mutex_try(?*anyopaque) c_int;

    const SQLITE_TRACE_ROW: c_uint = 4;
    const SQLITE_OK: c_int = 0;
    const SQLITE_BUSY: c_int = 5;
    const WAIT_SECONDS_MAX = 5;
    const timeout: std.Io.Timeout = .{
        .duration = .{ .raw = .fromSeconds(WAIT_SECONDS_MAX), .clock = .awake },
    };

    db: sqlite.Db,
    row_active: std.Io.Event = .unset,
    checked: std.Io.Event = .unset,
    wait_failed: bool = false,
    result: c_int = -1,

    fn on_row(_: c_uint, context: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
        const probe: *InsertLockProbe = @ptrCast(@alignCast(context orelse return 0));
        // At RETURNING's row, drop only sqlite3_step's recursive lock and restore it before
        // returning to SQLite. The other thread only probes the mutex; it cannot run SQL here.
        probe.db.unlock();
        defer probe.db.lock();
        probe.row_active.set(testing.io);
        probe.checked.waitTimeout(testing.io, timeout) catch {
            probe.wait_failed = true;
        };
        return 0;
    }

    // The observer tests whether the runner could enter the connection at the RETURNING row.
    fn observe(probe: *InsertLockProbe) void {
        defer probe.checked.set(testing.io);
        probe.row_active.waitTimeout(testing.io, timeout) catch return;
        probe.result = sqlite3_mutex_try(sqlite3_db_mutex(probe.db.handle));
        if (probe.result == SQLITE_OK) probe.db.unlock();
    }
};

// no reference test: git grep -n 'RETURNING' a0301b53d -- 'src/*_test.odin'
test "message log: the connection stays locked at the returning row" {
    var db = try memory_db(true);
    var probe: InsertLockProbe = .{ .db = db };
    defer db.close();
    var message_log: MessageLog = .{ .db = db, .has_rows_table = true };
    const trace = InsertLockProbe.sqlite3_trace_v2;
    try testing.expectEqual(0, trace(
        db.handle,
        InsertLockProbe.SQLITE_TRACE_ROW,
        InsertLockProbe.on_row,
        &probe,
    ));
    {
        const thread = try std.Thread.spawn(.{}, InsertLockProbe.observe, .{&probe});
        defer thread.join();
        const row = try message_log.insert(5, "{\"role\":\"user\",\"content\":[]}", 0);
        try testing.expectEqual(@as(?i64, 1), row);
    }
    try testing.expect(probe.row_active.isSet());
    try testing.expect(!probe.wait_failed);
    try testing.expectEqual(InsertLockProbe.SQLITE_BUSY, probe.result);
}

// no reference test: git grep -n -E "10000.message" a0301b53d -- 'src/*_test.odin'
test "message log: metric: load 10k messages" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var db = try memory_db(true);
    defer db.close();
    var message_log: MessageLog = .{ .db = db };
    const MESSAGES = 10_000;
    // Texts of a typical size: a 300-byte question, a 600-byte answer.
    const question = try arena.alloc(u8, 300);
    @memset(question, 'q');
    const reply = try arena.alloc(u8, 600);
    @memset(reply, 'a');
    const user = try transcript.rows_of(
        arena,
        .{ .role = .user, .blocks = &.{.{ .text = question }} },
        null,
        .{ .apart = true },
        5,
    );
    const answer = try transcript.rows_of(
        arena,
        .{ .role = .assistant, .blocks = &.{.{ .text = reply }} },
        null,
        .{},
        6,
    );
    {
        try db.begin_immediate();
        errdefer db.rollback();
        for (0..MESSAGES / 2) |_| {
            _ = message_log.log().append_fn.?(
                &message_log,
                5,
                user[0],
                0,
            ) orelse return error.NotStored;
            _ = message_log.log().append_fn.?(
                &message_log,
                6,
                answer[0],
                0,
            ) orelse return error.NotStored;
        }
        try db.commit();
    }
    const start = std.Io.Timestamp.now(testing.io, .awake);
    const loaded = try load(arena, &message_log);
    const elapsed = start.durationTo(std.Io.Timestamp.now(testing.io, .awake)).nanoseconds;
    try testing.expectEqual(@as(usize, MESSAGES), loaded.messages.len);
    try metric.line(
        "metric message log load {d} messages: {d:.3} ms",
        .{ MESSAGES, @as(f64, @floatFromInt(elapsed)) / 1e6 },
    );
}

test "message log: restore_usage tolerates null usage fields from proxied backends" {
    var db = try memory_db(true);
    defer db.close();
    var message_log: MessageLog = .{ .db = db };
    const data = [_][]const u8{
        "{\"role\":\"assistant\",\"content\":[],\"usage\":{\"input\":null,\"output\":null," ++
            "\"cacheRead\":null,\"cacheWrite\":null,\"thinking\":null," ++
            "\"costAccounting\":{\"reported\":0,\"estimated\":0,\"known\":1," ++
            "\"estimates\":0,\"unknown\":0},\"cost\":{\"total\":0}}}",
        "{\"role\":\"assistant\",\"content\":[],\"usage\":{\"input\":15,\"output\":7," ++
            "\"cacheRead\":200,\"cacheWrite\":null,\"thinking\":5," ++
            "\"costAccounting\":{\"reported\":0,\"estimated\":0,\"known\":1," ++
            "\"estimates\":0,\"unknown\":0},\"cost\":{\"total\":0}}}",
    };
    for (data) |row| _ = (try message_log.insert(5, row, 100)) orelse return error.NotStored;
    const saved = try restore_usage(testing.allocator, db);
    try testing.expectEqual(@as(i64, 15), saved.input);
    try testing.expectEqual(@as(i64, 7), saved.output);
    try testing.expectEqual(@as(i64, 200), saved.cache_read);
    try testing.expectEqual(@as(i64, 0), saved.cache_write);
    try testing.expectEqual(@as(i64, 2), saved.cost.known);
    try testing.expectEqual(@as(i64, 0), saved.cost.unknown);
}
