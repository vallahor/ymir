//! The seed of an oracle: the capture of main's last provider request. Main's agent keeps
//! the capture in memory as the newest `agent_message` row of that request (its history is
//! the rows up to it, after the last fold). Main writes the capture's id in a seed file of its
//! own folder in main's session folder and publishes `x-ymir/oracle` with the file's path: the
//! app starts an oracle only from a seed file that exists, and removes the file and its folder
//! after the oracle's import. `session/fork {side: oracle, seed: path}` reads the id and
//! writes the messages of the capture as the oracle's `agent_message` rows and the setting row
//! `x-ymir/oracle`, in one transaction. The oracle's runner reads the setting and its own rows;
//! it never reads the seed again.
//!
//! A consultant with `context=full` is seeded the same way from its caller's whole history
//! (`write_context`): its runner reads the rows as its own history.

const std = @import("std");
const Allocator = std.mem.Allocator;
const sqlite = @import("../store/sqlite.zig");
const codec = @import("../wire/codec.zig");
const transcript = @import("../agent/transcript.zig");
const Message = @import("../providers/types.zig").Message;

/// The setting row of an oracle session: `{seed, source, generation}`.
pub const SETTING_KEY = "x-ymir/oracle";
/// The most bytes of a capture id: `<source>#<generation>@<row>`.
pub const ID_BYTES_MAX = 80;
/// The most bytes of a seed file's path.
pub const SEED_PATH_BYTES_MAX = 1024;
/// The name of a seed file; its folder is `oracle-<generation>` in main's session folder.
pub const SEED_FILE = "seed";

/// A capture of main's history: the generation of the oracle cycle and the newest row of the
/// last request.
pub const Capture = struct {
    generation: u32,
    row: i64,
};

/// The id of capture `capture` of main session `source`, in `buffer`.
pub fn capture_id(buffer: *[ID_BYTES_MAX]u8, source: []const u8, capture: Capture) error{NoSpaceLeft}![]const u8 {
    return std.fmt.bufPrint(buffer, "{s}#{d}@{d}", .{ source, capture.generation, capture.row });
}

/// The capture of id `id` of main session `source`; null: not an id of `source`.
pub fn capture_of(id: []const u8, source: []const u8) ?Capture {
    if (id.len <= source.len + 1 or !std.mem.startsWith(u8, id, source) or id[source.len] != '#') return null;
    const rest = id[source.len + 1 ..];
    const at = std.mem.findScalar(u8, rest, '@') orelse return null;
    const generation = std.fmt.parseInt(u32, rest[0..at], 10) catch return null;
    const row = std.fmt.parseInt(i64, rest[at + 1 ..], 10) catch return null;
    if (generation == 0 or row <= 0) return null;
    return .{ .generation = generation, .row = row };
}

pub const SeedFileError = error{ TooLong, Unwritable };

/// Writes the seed file of capture `capture` of main session `source`:
/// `<session_folder>/oracle-<generation>/seed`, which holds the capture id. Returns its path
/// in `buffer`.
pub fn write_seed_file(io: std.Io, buffer: *[SEED_PATH_BYTES_MAX]u8, session_folder: []const u8, source: []const u8, capture: Capture) SeedFileError![]const u8 {
    var id_buffer: [ID_BYTES_MAX]u8 = undefined;
    const id = capture_id(&id_buffer, source, capture) catch return error.TooLong;
    const separator = std.fs.path.sep;
    const path = std.fmt.bufPrint(buffer, "{s}{c}oracle-{d}{c}" ++ SEED_FILE, .{ session_folder, separator, capture.generation, separator }) catch return error.TooLong;
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, std.fs.path.dirname(path).?) catch return error.Unwritable;
    cwd.writeFile(io, .{ .sub_path = path, .data = id }) catch return error.Unwritable;
    return path;
}

/// The capture that the seed file at `path` names for main session `source`. Null: no such
/// file, or its text is not a capture id of `source`.
pub fn capture_of_file(io: std.Io, path: []const u8, source: []const u8) ?Capture {
    var buffer: [ID_BYTES_MAX]u8 = undefined;
    const id = std.Io.Dir.cwd().readFile(io, path, &buffer) catch return null;
    return capture_of(id, source);
}

pub const WriteError = sqlite.Error || error{ OutOfMemory, BadRow, TooLarge };

/// Writes the messages of capture row `row` of main's history (`main_db`) as the
/// `agent_message` rows of the oracle (`oracle_db`, in its open transaction): `at` = `now_ms`,
/// an answer's `ctx_window` is main's. Rows after the capture are not in it.
pub fn write(arena: Allocator, main_db: sqlite.Db, oracle_db: sqlite.Db, row: i64, now_ms: i64) WriteError!u32 {
    const history = try history_of(arena, main_db, row);
    return insert_messages(arena, oracle_db, history.messages, history.window, now_ms);
}

/// Writes the caller's whole history (`caller_db`) as the `agent_message` rows of a
/// consultant (`consultant_db`, in its open transaction). A trailing assistant message with a
/// tool call that has no result yet (the consult call and its batch) is left out, so the
/// history stays paired.
pub fn write_context(arena: Allocator, caller_db: sqlite.Db, consultant_db: sqlite.Db, now_ms: i64) WriteError!u32 {
    const history = try history_of(arena, caller_db, std.math.maxInt(i64));
    return insert_messages(arena, consultant_db, history.messages[0..paired_end(history.messages)], history.window, now_ms);
}

/// The end of the paired history: before the last assistant message when one of its tool
/// calls has no result after it; else all of `messages`.
pub fn paired_end(messages: []const Message) usize {
    var index = messages.len;
    while (index > 0) {
        index -= 1;
        if (messages[index].role != .assistant) continue;
        for (messages[index].blocks) |block| {
            switch (block) {
                .tool_call => |call| if (!answered(messages[index + 1 ..], call.id)) return index,
                else => {},
            }
        }
        break;
    }
    return messages.len;
}

fn answered(later: []const Message, call_id: []const u8) bool {
    for (later) |message| {
        for (message.blocks) |block| {
            switch (block) {
                .tool_result => |result| if (std.mem.eql(u8, result.call_id, call_id)) return true,
                else => {},
            }
        }
    }
    return false;
}

const History = struct { messages: []const Message, window: i64 };

/// The messages of the history in `db` up to row `row` (after the last fold), and the largest
/// `ctx_window` of the rows read.
fn history_of(arena: Allocator, main_db: sqlite.Db, row: i64) WriteError!History {
    var loader: transcript.Loader = .{ .arena = arena };
    var window: i64 = 0;
    {
        var statement = try main_db.prepare("SELECT n, data, ctx_window FROM agent_message WHERE n <= ?1 ORDER BY n DESC");
        defer statement.finalize();
        try statement.bind_int(1, row);
        // The loader stops at its own row limit; this bound only ends the loop.
        var pass: u32 = 0;
        while (pass <= transcript.ROWS_MAX) : (pass += 1) {
            if (!try statement.step()) break;
            window = @max(window, statement.column_int(2));
            if (!loader.visit().row(statement.column_int(0), statement.column_text(1))) break;
        }
    }
    if (loader.failure) |failure| return failure.err();
    return .{ .messages = (try loader.finish()).messages, .window = window };
}

/// Writes `messages` as rows of `target_db`: `at` = `now_ms`, an answer's `ctx_window` is `window`.
fn insert_messages(arena: Allocator, target_db: sqlite.Db, messages: []const Message, window: i64, now_ms: i64) WriteError!u32 {
    var statement = try target_db.prepare("INSERT INTO agent_message (at, data, ctx_window) VALUES (?1, ?2, ?3)");
    defer statement.finalize();
    var count: u32 = 0;
    for (messages, 0..) |message, index| {
        const apart = message.role == .user and index > 0 and messages[index - 1].role == .user;
        const calls: ?Message = if (index > 0 and messages[index - 1].role == .assistant) messages[index - 1] else null;
        const rows = try transcript.rows_of(arena, message, calls, .{ .apart = apart }, now_ms);
        for (rows) |data| {
            try statement.bind_int(1, now_ms);
            try statement.bind_text(2, data);
            try statement.bind_int(3, if (message.role == .assistant) window else 0);
            _ = try statement.step();
            statement.reset();
            count += 1;
        }
    }
    return count;
}

/// The setting value: `{"seed":<capture id>,"source":<main session id>,"generation":N}`.
pub fn write_setting(w: *std.Io.Writer, seed: []const u8, source: []const u8, generation: u32) std.Io.Writer.Error!void {
    try w.writeAll("{\"seed\":");
    try codec.write_string(w, seed);
    try w.writeAll(",\"source\":");
    try codec.write_string(w, source);
    try w.print(",\"generation\":{d}}}", .{generation});
}

/// What the oracle's runner reports as `oracleImport`. The fields are in name order, the
/// order of the other keys of `x-ymir/state`.
pub const Import = struct {
    /// A fixed reason; never seed content. Empty when `ok`.
    @"error": []const u8 = "",
    generation: i64 = 0,
    ok: bool = false,
    /// The capture id.
    seed: []const u8 = "",
    /// Main's session id.
    source: []const u8 = "",
};

const Setting = struct { seed: []const u8, source: []const u8, generation: i64 = 0 };

/// The oracle setting of a session db, its strings in `arena`. Null: no row, a row that is not
/// valid JSON or has no source: the session is not an oracle.
pub fn setting_of(arena: Allocator, db: sqlite.Db) error{ OutOfMemory, Unreadable }!?Import {
    var statement = db.prepare("SELECT value FROM setting WHERE key = ?1") catch return error.Unreadable;
    defer statement.finalize();
    statement.bind_text(1, SETTING_KEY) catch return error.Unreadable;
    if (!(statement.step() catch return error.Unreadable)) return null;
    const setting = std.json.parseFromSliceLeaky(Setting, arena, statement.column_text(0), .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (setting.source.len == 0) return null;
    return .{ .ok = true, .generation = setting.generation, .seed = setting.seed, .source = setting.source };
}

/// Main's session id when the session db at `path` is an oracle's; null: not an oracle, or
/// the file does not open.
pub fn source_of(arena: Allocator, path: [:0]const u8) ?[]const u8 {
    var db = sqlite.Db.open(path, .read_only) catch return null;
    defer db.close();
    const setting = (setting_of(arena, db) catch return null) orelse return null;
    return setting.source;
}

const testing = std.testing;
const schema = @import("../store/schema.zig");
const MessageLog = @import("message_log.zig").MessageLog;

fn memory_db() !sqlite.Db {
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    errdefer db.close();
    try db.exec(schema.in_place.agent_message.sql);
    try db.exec("CREATE TABLE setting (key TEXT PRIMARY KEY, value TEXT NOT NULL, author TEXT NOT NULL DEFAULT '', at INTEGER NOT NULL)");
    return db;
}

/// Appends one text message to `db`; the newest row.
fn append(arena: Allocator, db: sqlite.Db, role: @import("../providers/types.zig").Role, text: []const u8, window: u64) !i64 {
    var message_log: MessageLog = .{ .db = db };
    const rows = try transcript.rows_of(arena, .{ .role = role, .blocks = &.{.{ .text = text }} }, null, .{}, 1);
    var last: i64 = 0;
    for (rows) |row| last = message_log.log().append_fn.?(&message_log, 1, row, window) orelse return error.NotStored;
    return last;
}

fn put_setting(db: sqlite.Db, value: []const u8) !void {
    var statement = try db.prepare("INSERT OR REPLACE INTO setting (key, value, at) VALUES (?1, ?2, 1)");
    defer statement.finalize();
    try statement.bind_text(1, SETTING_KEY);
    try statement.bind_text(2, value);
    _ = try statement.step();
}

test "oracle seed: a capture id names its source, generation and row; another session's id is refused" {
    var buffer: [ID_BYTES_MAX]u8 = undefined;
    const id = try capture_id(&buffer, "s_main", .{ .generation = 3, .row = 42 });
    try testing.expectEqualStrings("s_main#3@42", id);
    try testing.expectEqual(Capture{ .generation = 3, .row = 42 }, capture_of(id, "s_main").?);
    try testing.expectEqual(@as(?Capture, null), capture_of(id, "s_other"));
    try testing.expectEqual(@as(?Capture, null), capture_of("s_main#0@42", "s_main"));
    try testing.expectEqual(@as(?Capture, null), capture_of("s_main#3", "s_main"));
}

test "oracle seed: a seed file in its own folder of the session folder holds the capture id" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var folder_buffer: [64]u8 = undefined;
    const folder = try std.fmt.bufPrint(&folder_buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var path_buffer: [SEED_PATH_BYTES_MAX]u8 = undefined;
    const path = try write_seed_file(testing.io, &path_buffer, folder, "s_main", .{ .generation = 2, .row = 7 });
    try testing.expect(std.mem.endsWith(u8, path, "oracle-2" ++ [_]u8{std.fs.path.sep} ++ SEED_FILE));
    var text_buffer: [ID_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings("s_main#2@7", try tmp.dir.readFile(testing.io, "oracle-2/" ++ SEED_FILE, &text_buffer));
    try testing.expectEqual(Capture{ .generation = 2, .row = 7 }, capture_of_file(testing.io, path, "s_main").?);
    // Another session's file, or no file: no capture.
    try testing.expectEqual(@as(?Capture, null), capture_of_file(testing.io, path, "s_other"));
    try tmp.dir.deleteFile(testing.io, "oracle-2/" ++ SEED_FILE);
    try testing.expectEqual(@as(?Capture, null), capture_of_file(testing.io, path, "s_main"));
}

test "oracle seed: the oracle's rows are the messages up to the capture row, with main's window" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var main = try memory_db();
    defer main.close();
    _ = try append(arena, main, .user, "which db?", 0);
    _ = try append(arena, main, .assistant, "project.db", 200_000);
    const row = try append(arena, main, .user, "and the port?", 0);
    // After the capture: not in the seed.
    _ = try append(arena, main, .assistant, "half an answer", 200_000);
    var oracle = try memory_db();
    defer oracle.close();
    try testing.expectEqual(@as(u32, 3), try write(arena, main, oracle, row, 9));
    var message_log: MessageLog = .{ .db = oracle };
    var loader: transcript.Loader = .{ .arena = arena };
    try message_log.log().newest_fn.?(&message_log, loader.visit());
    const loaded = try loader.finish();
    try testing.expectEqual(@as(usize, 3), loaded.messages.len);
    try testing.expectEqualStrings("which db?", loaded.messages[0].blocks[0].text);
    try testing.expectEqualStrings("and the port?", loaded.messages[2].blocks[0].text);
    var statement = try oracle.prepare("SELECT at, ctx_window FROM agent_message WHERE n = 2");
    defer statement.finalize();
    try testing.expect(try statement.step());
    try testing.expectEqual(@as(i64, 9), statement.column_int(0));
    try testing.expectEqual(@as(i64, 200_000), statement.column_int(1));
}

test "oracle seed: a consultant's history ends before an assistant call with no result; an answered call stays" {
    const call: Message = .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{ .id = "c1", .name = "read", .args_json = "{}" } }} };
    const result: Message = .{ .role = .user, .blocks = &.{.{ .tool_result = .{ .call_id = "c1", .parts = &.{} } }} };
    const question: Message = .{ .role = .user, .blocks = &.{.{ .text = "q" }} };
    try testing.expectEqual(@as(usize, 1), paired_end(&.{ question, call }));
    try testing.expectEqual(@as(usize, 3), paired_end(&.{ question, call, result }));
    try testing.expectEqual(@as(usize, 1), paired_end(&.{question}));
}

test "oracle seed: the setting is {seed, source, generation}; no row or invalid JSON is not an oracle" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var value: std.Io.Writer.Allocating = .init(arena);
    try write_setting(&value.writer, "s_main#2@7", "s_main", 2);
    try testing.expectEqualStrings("{\"seed\":\"s_main#2@7\",\"source\":\"s_main\",\"generation\":2}", value.written());
    var db = try memory_db();
    defer db.close();
    try testing.expectEqual(@as(?Import, null), try setting_of(arena, db));
    try put_setting(db, "{\"seed\":");
    try testing.expectEqual(@as(?Import, null), try setting_of(arena, db));
    try put_setting(db, value.written());
    const report = (try setting_of(arena, db)).?;
    try testing.expect(report.ok);
    try testing.expectEqualStrings("s_main#2@7", report.seed);
    try testing.expectEqualStrings("s_main", report.source);
    try testing.expectEqual(@as(i64, 2), report.generation);
}
