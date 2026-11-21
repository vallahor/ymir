//! The seed of an oracle: the capture of main's last provider request. Main's agent keeps
//! the capture in memory as the newest `agent_message` row of that request (its history is
//! the rows up to it, after the last fold: the request as it was built, stubs included). At
//! an ask, main's runner gives the capture a new id (a version 4 UUID), sends the host the
//! note `runner/oracle {seed, generation, row}` and then publishes `x-ymir/oracle` with the id
//! as `seed`. The host keeps main's newest capture in memory; no file holds a seed.
//! `session/fork {side: oracle, seed: id}` takes that capture and writes its messages as the
//! oracle's `agent_message` rows and the setting row `x-ymir/oracle`, in one transaction. The
//! oracle's runner reads the setting and its own rows; it never reads the seed again.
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
/// The bytes of a capture id: the text of a UUID.
pub const ID_BYTES = 36;
pub const Id = [ID_BYTES]u8;

/// A capture of main's history: the generation of the oracle cycle and the newest row of the
/// last request.
pub const Capture = struct {
    generation: u32,
    row: i64,
};

/// The id of a new capture: the text of a version 4 UUID made from `random`.
pub fn capture_id(random: [16]u8) Id {
    var bytes = random;
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    const hex = "0123456789abcdef";
    var id: Id = undefined;
    var at: usize = 0;
    for (bytes, 0..) |byte, index| {
        if (index == 4 or index == 6 or index == 8 or index == 10) {
            id[at] = '-';
            at += 1;
        }
        id[at] = hex[byte >> 4];
        id[at + 1] = hex[byte & 0x0f];
        at += 2;
    }
    std.debug.assert(at == ID_BYTES);
    return id;
}

/// True when `text` has the form of a capture id: UUID text in lowercase hex.
pub fn valid_id(text: []const u8) bool {
    if (text.len != ID_BYTES) return false;
    for (text, 0..) |char, index| {
        const dash = index == 8 or index == 13 or index == 18 or index == 23;
        if (dash) {
            if (char != '-') return false;
        } else switch (char) {
            '0'...'9', 'a'...'f' => {},
            else => return false,
        }
    }
    return true;
}

/// The method of the note that tells the host of a new capture of main. Only the host reads
/// it; the clients get `x-ymir/oracle`.
pub const NOTE_METHOD = "runner/oracle";

/// The params of the note: the capture id, the generation of the ask and the capture row.
pub const Note = struct {
    seed: []const u8,
    generation: u32,
    row: i64,
};

/// Writes the note of `note`, with its LF.
pub fn write_note(w: *std.Io.Writer, note: Note) codec.EncodeError!void {
    std.debug.assert(valid_id(note.seed));
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"method\":\"" ++ NOTE_METHOD ++ "\",\"params\":");
    try codec.encode(w, note);
    try w.writeAll("}\n");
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

test "oracle seed: a capture id is the text of a version 4 UUID" {
    const zeros = capture_id(@splat(0));
    try testing.expectEqualStrings("00000000-0000-4000-8000-000000000000", &zeros);
    const ones = capture_id(@splat(0xff));
    try testing.expectEqualStrings("ffffffff-ffff-4fff-bfff-ffffffffffff", &ones);
    try testing.expect(valid_id(&ones));
    // Not the form of an id: another length, an upper-case digit, a dash out of place.
    try testing.expect(!valid_id("s_main#3@42"));
    try testing.expect(!valid_id("FFFFFFFF-ffff-4fff-bfff-ffffffffffff"));
    try testing.expect(!valid_id("ffffffff0ffff-4fff-bfff-ffffffffffff"));
}

test "oracle seed: the note tells the host the capture id, the generation and the row" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const seed = capture_id(@splat(0));
    try write_note(&out.writer, .{ .seed = &seed, .generation = 2, .row = 7 });
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"method\":\"runner/oracle\",\"params\":{\"seed\":\"00000000-0000-4000-8000-000000000000\",\"generation\":2,\"row\":7}}\n", out.written());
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
    const seed = "00000000-0000-4000-8000-000000000000";
    try write_setting(&value.writer, seed, "s_main", 2);
    try testing.expectEqualStrings("{\"seed\":\"" ++ seed ++ "\",\"source\":\"s_main\",\"generation\":2}", value.written());
    var db = try memory_db();
    defer db.close();
    try testing.expectEqual(@as(?Import, null), try setting_of(arena, db));
    try put_setting(db, "{\"seed\":");
    try testing.expectEqual(@as(?Import, null), try setting_of(arena, db));
    try put_setting(db, value.written());
    const report = (try setting_of(arena, db)).?;
    try testing.expect(report.ok);
    try testing.expectEqualStrings(seed, report.seed);
    try testing.expectEqualStrings("s_main", report.source);
    try testing.expectEqual(@as(i64, 2), report.generation);
}
