//! The seed of an oracle: the capture of main's last provider request. Main's agent keeps
//! the capture in memory as the newest `agent_message` row of that request (its history is
//! the rows up to it, after the last fold: the request as it was built, stubs included).
//!
//! At an ask, main's runner gives the capture a new id (a version 4 UUID) and writes the seed
//! file that the app reads: `<state root>/oracle/.oracle-<uuid>/context.jsonl`, its folder
//! 0700 and the file 0600. The app starts an oracle only from a seed file that exists, and
//! removes the file and its folder after the oracle's import. The file has a `session` line
//! with the capture id, one `message` line per message of the capture and an `oracleSeedEnd`
//! line with the count and a checksum. The runner then sends the host the note
//! `runner/oracle {seed, generation, row}` and publishes `x-ymir/oracle`; `seed` is the path
//! of the seed file in both.
//!
//! The host keeps main's newest capture (its seed path and row) in memory and never reads the
//! file. `session/fork {side: oracle, seed: path}` takes that capture and writes its messages
//! as the oracle's `agent_message` rows and the setting row `x-ymir/oracle`, in one
//! transaction. The oracle's runner reads the setting and its own rows; it never reads the
//! seed again.
//!
//! A consultant with `context=full` is seeded the same way from its caller's whole history
//! (`write_context`): its runner reads the rows as its own history.

const std = @import("std");
const builtin = @import("builtin");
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
/// The most bytes of a seed file's path.
pub const SEED_PATH_BYTES_MAX = 1024;
/// The seed folders are in this folder of the state root.
pub const FOLDER = "oracle";
/// A seed folder's name is this prefix and a UUID.
pub const FOLDER_PREFIX = ".oracle-";
/// The seed file in its folder.
pub const FILE = "context.jsonl";
/// The file is written under this name and then renamed: the app never sees a part.
const PENDING_FILE = "pending";
/// The version of the seed file's lines.
pub const SEED_VERSION = 1;
/// Only the user reads a seed: it holds main's history.
const FOLDER_PERMISSIONS: std.Io.File.Permissions = if (builtin.os.tag == .windows)
    .default_dir
else
    .fromMode(0o700);
const FILE_PERMISSIONS: std.Io.File.Permissions = if (builtin.os.tag == .windows)
    .default_file
else
    .fromMode(0o600);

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

/// The params of the note: the path of the seed file, the generation of the ask and the
/// capture row.
pub const Note = struct {
    seed: []const u8,
    generation: u32,
    row: i64,
};

/// Writes the note of `note`, with its LF.
pub fn write_note(w: *std.Io.Writer, note: Note) codec.EncodeError!void {
    std.debug.assert(note.seed.len > 0 and note.seed.len <= SEED_PATH_BYTES_MAX);
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"method\":\"" ++ NOTE_METHOD ++ "\",\"params\":");
    try codec.encode(w, note);
    try w.writeAll("}\n");
}

pub const WriteError = sqlite.Error || error{ OutOfMemory, BadRow, TooLarge };

/// Writes the messages of capture row `row` of main's history (`main_db`) as the
/// `agent_message` rows of the oracle (`oracle_db`, in its open transaction): `at` = `now_ms`,
/// an answer's `ctx_window` is main's. Rows after the capture are not in it.
pub fn write(
    arena: Allocator,
    main_db: sqlite.Db,
    oracle_db: sqlite.Db,
    row: i64,
    now_ms: i64,
) WriteError!u32 {
    const history = try history_of(arena, main_db, row);
    return insert_rows(
        oracle_db,
        try rows_of_messages(arena, history.messages, now_ms),
        history.window,
        now_ms,
    );
}

/// The rows of capture row `row` of main's history (`main_db`), the ones that `write` stores:
/// one message JSON each, `timestamp` = `at_ms`.
pub fn capture_rows(
    arena: Allocator,
    main_db: sqlite.Db,
    row: i64,
    at_ms: i64,
) WriteError![]const Row {
    const history = try history_of(arena, main_db, row);
    return rows_of_messages(arena, history.messages, at_ms);
}

/// The first line of a seed file.
pub const Header = struct {
    /// Main's session id.
    source: []const u8,
    generation: u32,
    /// The capture id.
    id: []const u8,
    /// The prompt cache key of main's requests.
    cache_key: []const u8,
};

/// Writes the seed file's text into `out` (empty): the `session` line, a `message` line per
/// row and the `oracleSeedEnd` line with the count and the FNV-1a 64 hash of all the bytes
/// before it, in 16 hex digits.
pub fn encode_seed(
    out: *std.Io.Writer.Allocating,
    header: Header,
    rows: []const Row,
) std.Io.Writer.Error!void {
    std.debug.assert(out.written().len == 0);
    std.debug.assert(valid_id(header.id));
    const w = &out.writer;
    try w.writeAll("{\"type\":\"session\",\"oracleSeedVersion\":" ++
        std.fmt.comptimePrint("{d}", .{SEED_VERSION}) ++ ",\"source\":");
    try codec.write_string(w, header.source);
    try w.print(",\"generation\":{d},\"id\":", .{header.generation});
    try codec.write_string(w, header.id);
    try w.writeAll(",\"cacheKey\":");
    try codec.write_string(w, header.cache_key);
    try w.writeAll("}\n");
    for (rows) |row| {
        try w.writeAll("{\"type\":\"message\",\"message\":");
        try w.writeAll(row.data);
        try w.writeAll("}\n");
    }
    const checksum = std.hash.Fnv1a_64.hash(out.written());
    try w.print(
        "{{\"type\":\"oracleSeedEnd\",\"count\":{d},\"checksum\":\"{x:0>16}\"}}\n",
        .{ rows.len, checksum },
    );
}

pub const SeedFileError = error{ TooLong, Unwritable };

/// Writes `bytes` as a new seed file `<state_root>/oracle/.oracle-<folder_id>/context.jsonl`:
/// the folder 0700, the file 0600, written as `pending` and then renamed. Returns the path,
/// in `buffer`. After a failure no part of the folder stays.
pub fn write_seed_file(
    io: std.Io,
    buffer: *[SEED_PATH_BYTES_MAX]u8,
    state_root: []const u8,
    folder_id: Id,
    bytes: []const u8,
) SeedFileError![]const u8 {
    std.debug.assert(state_root.len > 0);
    const separator = std.fs.path.sep;
    const path = std.mem.print(
        buffer,
        "{s}{c}" ++ FOLDER ++ "{c}" ++ FOLDER_PREFIX ++ "{s}{c}" ++ FILE,
        .{ state_root, separator, separator, &folder_id, separator },
    ) catch return error.TooLong;
    const folder = std.fs.path.dirname(path).?;
    var pending_buffer: [SEED_PATH_BYTES_MAX]u8 = undefined;
    const pending = std.mem.print(&pending_buffer, "{s}{c}" ++
        PENDING_FILE, .{ folder, separator }) catch return error.TooLong;
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, std.fs.path.dirname(folder).?) catch return error.Unwritable;
    cwd.createDir(io, folder, FOLDER_PERMISSIONS) catch return error.Unwritable;
    errdefer remove_part(io, folder, .folder);
    const file = cwd.createFile(
        io,
        pending,
        .{ .exclusive = true, .permissions = FILE_PERMISSIONS },
    ) catch return error.Unwritable;
    errdefer remove_part(io, pending, .file);
    {
        defer file.close(io);
        file.writeStreamingAll(io, bytes) catch return error.Unwritable;
    }
    std.Io.Dir.rename(cwd, pending, cwd, path, io) catch return error.Unwritable;
    return path;
}

/// Removes the seed file at `path` and its folder: no fork can take its capture any more. A
/// part that is gone already (the app removes both after its import) is no failure; another
/// failure is logged.
pub fn remove_seed_file(io: std.Io, path: []const u8) void {
    const cwd = std.Io.Dir.cwd();
    cwd.deleteFile(io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => std.log.warn("oracle seed: {s} stays: {t}", .{ path, err }),
    };
    const folder = std.fs.path.dirname(path) orelse return;
    cwd.deleteDir(io, folder) catch |err| switch (err) {
        error.FileNotFound => {},
        else => std.log.warn("oracle seed: {s} stays: {t}", .{ folder, err }),
    };
}

/// Removes a part of a seed folder that a failed write left; a failure is logged.
fn remove_part(io: std.Io, path: []const u8, kind: enum { file, folder }) void {
    const cwd = std.Io.Dir.cwd();
    switch (kind) {
        .file => cwd.deleteFile(io, path) catch |err| std.log.warn(
            "oracle seed: {s} stays: {t}",
            .{ path, err },
        ),
        .folder => cwd.deleteDir(io, path) catch |err| std.log.warn(
            "oracle seed: {s} stays: {t}",
            .{ path, err },
        ),
    }
}

/// Writes the caller's whole history (`caller_db`) as the `agent_message` rows of a
/// consultant (`consultant_db`, in its open transaction). A trailing assistant message with a
/// tool call that has no result yet (the consult call and its batch) is left out, so the
/// history stays paired.
pub fn write_context(
    arena: Allocator,
    caller_db: sqlite.Db,
    consultant_db: sqlite.Db,
    now_ms: i64,
) WriteError!u32 {
    const history = try history_of(arena, caller_db, std.math.maxInt(i64));
    const rows = try rows_of_messages(
        arena,
        history.messages[0..paired_end(history.messages)],
        now_ms,
    );
    return insert_rows(consultant_db, rows, history.window, now_ms);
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
        var statement = try main_db.prepare(
            "SELECT n, data, ctx_window FROM agent_message WHERE n <= ?1 ORDER BY n DESC",
        );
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

/// A row of a seed: one message JSON, and whether it is an answer.
pub const Row = struct { data: []const u8, answer: bool };

/// The rows of `messages`, in `arena`, `timestamp` = `at_ms`.
fn rows_of_messages(
    arena: Allocator,
    messages: []const Message,
    at_ms: i64,
) error{OutOfMemory}![]const Row {
    var rows: std.ArrayList(Row) = .empty;
    for (messages, 0..) |message, index| {
        const apart = message.role == .user and index > 0 and messages[index - 1].role == .user;
        const calls: ?Message = if (index > 0 and
            messages[index - 1].role == .assistant) messages[index - 1] else null;
        for (try transcript.rows_of(arena, message, calls, .{ .apart = apart }, at_ms)) |data| {
            try rows.append(arena, .{ .data = data, .answer = message.role == .assistant });
        }
    }
    return rows.items;
}

/// Writes `rows` into `target_db`: `at` = `now_ms`, an answer's `ctx_window` is `window`.
fn insert_rows(target_db: sqlite.Db, rows: []const Row, window: i64, now_ms: i64) WriteError!u32 {
    var statement = try target_db.prepare(
        "INSERT INTO agent_message (at, data, ctx_window) VALUES (?1, ?2, ?3)",
    );
    defer statement.finalize();
    for (rows) |row| {
        try statement.bind_int(1, now_ms);
        try statement.bind_text(2, row.data);
        try statement.bind_int(3, if (row.answer) window else 0);
        _ = try statement.step();
        statement.reset();
    }
    return @intCast(rows.len);
}

/// The setting value: `{"seed":<seed file path>,"source":<main session id>,"generation":N}`.
pub fn write_setting(
    w: *std.Io.Writer,
    seed: []const u8,
    source: []const u8,
    generation: u32,
) std.Io.Writer.Error!void {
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
    /// The path of the seed file.
    seed: []const u8 = "",
    /// Main's session id.
    source: []const u8 = "",
};

const Setting = struct { seed: []const u8, source: []const u8, generation: i64 = 0 };

/// The oracle setting of a session db, its strings in `arena`. Null: no row, a row that is not
/// valid JSON or has no source: the session is not an oracle.
pub fn setting_of(arena: Allocator, db: sqlite.Db) error{ OutOfMemory, Unreadable }!?Import {
    var statement = db.prepare(
        "SELECT value FROM setting WHERE key = ?1",
    ) catch return error.Unreadable;
    defer statement.finalize();
    statement.bind_text(1, SETTING_KEY) catch return error.Unreadable;
    if (!(statement.step() catch return error.Unreadable)) return null;
    const setting = std.json.parseFromSliceLeaky(
        Setting,
        arena,
        statement.column_text(0),
        .{ .ignore_unknown_fields = true, .allocate = .alloc_always },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (setting.source.len == 0) return null;
    return .{
        .ok = true,
        .generation = setting.generation,
        .seed = setting.seed,
        .source = setting.source,
    };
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
const MessageLog = @import("message_log.zig");

fn memory_db() !sqlite.Db {
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    errdefer db.close();
    try db.exec(schema.in_place.agent_message.sql);
    try db.exec("CREATE TABLE setting (key TEXT PRIMARY KEY, value TEXT NOT NULL, author TEXT " ++
        "NOT NULL DEFAULT '', at INTEGER NOT NULL)");
    return db;
}

/// Appends one text message to `db`; the newest row.
fn append(
    arena: Allocator,
    db: sqlite.Db,
    role: @import("../providers/types.zig").Role,
    text: []const u8,
    window: u64,
) !i64 {
    var message_log: MessageLog = .{ .db = db };
    const rows = try transcript.rows_of(
        arena,
        .{ .role = role, .blocks = &.{.{ .text = text }} },
        null,
        .{},
        1,
    );
    var last: i64 = 0;
    for (rows) |row| last = message_log.log().append_fn.?(
        &message_log,
        1,
        row,
        window,
    ) orelse return error.NotStored;
    return last;
}

fn put_setting(db: sqlite.Db, value: []const u8) !void {
    var statement = try db.prepare(
        "INSERT OR REPLACE INTO setting (key, value, at) VALUES (?1, ?2, 1)",
    );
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

test "oracle seed: the note tells the host the seed file's path, the generation and the row" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try write_note(
        &out.writer,
        .{ .seed = "/s/oracle/.oracle-1/context.jsonl", .generation = 2, .row = 7 },
    );
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"method\":\"runner/oracle\",\"params\"" ++
        ":{\"seed\":\"/s/oracle/.oracle-1/context.jsonl\",\"generation\":2,\"row\":7}}" ++
        "\n", out.written());
}

test "oracle seed: the seed file's lines are the session line, one line per message and the end with the count and checksum" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var main = try memory_db();
    defer main.close();
    _ = try append(arena, main, .user, "which db?", 0);
    const row = try append(arena, main, .assistant, "project.db", 200_000);
    _ = try append(arena, main, .user, "after the capture", 0);
    const rows = try capture_rows(arena, main, row, 5);
    try testing.expectEqual(@as(usize, 2), rows.len);
    const id = capture_id(@splat(0));
    var out: std.Io.Writer.Allocating = .init(arena);
    try encode_seed(
        &out,
        .{ .source = "s_main", .generation = 3, .id = &id, .cache_key = "s_main" },
        rows,
    );
    var lines = std.mem.splitScalar(u8, out.written(), '\n');
    // The session line: the version, main's id, the generation, the capture id, the cache key.
    try testing.expectEqualStrings(
        "{\"type\":\"session\",\"oracleSeedVersion\":1,\"source\":\"s_main\",\"generation\":3,\"" ++
            "id\":\"00000000-0000-4000-8000-000000000000\",\"cacheKey\":\"s_main\"}",
        lines.next().?,
    );
    // One message line per row of the capture, in order; the row after the capture is not in it.
    const first = lines.next().?;
    try testing.expectEqualStrings(try arena.print(
        "{{\"type\":\"message\",\"message\":{s}}}",
        .{rows[0].data},
    ), first);
    try testing.expect(std.mem.find(u8, first, "which db?") != null);
    try testing.expect(std.mem.find(u8, lines.next().?, "project.db") != null);
    // The end: the count and the FNV-1a 64 hash of all the bytes before the end line.
    const end = lines.next().?;
    const before = out.written()[0 .. out.written().len - end.len - 1];
    const expected = try arena.print(
        "{{\"type\":\"oracleSeedEnd\",\"count\":2,\"checksum\":\"{x:0>16}\"}}",
        .{std.hash.Fnv1a_64.hash(before)},
    );
    try testing.expectEqualStrings(expected, end);
    // The file ends with a newline.
    try testing.expectEqualStrings("", lines.next().?);
    try testing.expectEqual(@as(?[]const u8, null), lines.next());
}

test "oracle seed: the seed file is <state root>/oracle/.oracle-<uuid>/context.jsonl, the folder 0700 and the file 0600" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [SEED_PATH_BYTES_MAX]u8 = undefined;
    const root = try std.mem.print(&root_buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const folder_id = comptime capture_id(@splat(0x11));
    var path_buffer: [SEED_PATH_BYTES_MAX]u8 = undefined;
    const path = try write_seed_file(testing.io, &path_buffer, root, folder_id, "seed text\n");
    const expected = try std.fs.path.join(testing.allocator, &.{ root, "oracle", ".oracle-" ++
        folder_id, "context.jsonl" });
    defer testing.allocator.free(expected);
    try testing.expectEqualStrings(expected, path);
    var text_buffer: [32]u8 = undefined;
    const relative = "oracle/.oracle-" ++ folder_id;
    try testing.expectEqualStrings("seed text\n", try tmp.dir.readFile(testing.io, relative ++
        "/context.jsonl", &text_buffer));
    // Only the renamed file is in the folder: no part named pending.
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, relative ++
        "/pending", .{}));
    if (builtin.os.tag != .windows) {
        const folder_stat = try tmp.dir.statFile(testing.io, relative, .{});
        try testing.expectEqual(
            @as(std.posix.mode_t, 0o700),
            folder_stat.permissions.toMode() & 0o777,
        );
        const file_stat = try tmp.dir.statFile(testing.io, relative ++ "/context.jsonl", .{});
        try testing.expectEqual(
            @as(std.posix.mode_t, 0o600),
            file_stat.permissions.toMode() & 0o777,
        );
    }
    // The same folder again: the write fails and leaves the first file.
    try testing.expectError(
        error.Unwritable,
        write_seed_file(testing.io, &path_buffer, root, folder_id, "other\n"),
    );
    try testing.expectEqualStrings("seed text\n", try tmp.dir.readFile(testing.io, relative ++
        "/context.jsonl", &text_buffer));
    // A path over the limit is refused before any write.
    const long_root: [SEED_PATH_BYTES_MAX]u8 = @splat('a');
    try testing.expectError(
        error.TooLong,
        write_seed_file(testing.io, &path_buffer, &long_root, folder_id, "x"),
    );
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
    const call: Message = .{
        .role = .assistant,
        .blocks = &.{.{ .tool_call = .{ .id = "c1", .name = "read", .args_json = "{}" } }},
    };
    const result: Message = .{
        .role = .user,
        .blocks = &.{.{ .tool_result = .{ .call_id = "c1", .parts = &.{} } }},
    };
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
    try testing.expectEqualStrings("{\"seed\":\"" ++ seed ++
        "\",\"source\":\"s_main\",\"generation\":2}", value.written());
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
